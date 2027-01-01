//! Keys and the pointer for the desktop tools on Linux.
//!
//! - X11: XTest. The keyboard and the pointer both work. A pointer call puts the pointer back where it found it.
//! - Wayland with a RemoteDesktop portal (GNOME, KDE Plasma 6): the keyboard only, through the portal's `NotifyKeyboardKeysym`. The
//!   portal asks the person at the computer once. A restore token keeps the grant across restarts.
//! - Wayland with no portal (Sway, Hyprland, others): nothing is sent, and the refusal names the missing portal.
//! - The pointer on Wayland: refused everywhere. A session has no way to aim it without a ScreenCast stream.
//!
//! `Session` and `keyboard` and `pointer` hold the choice as pure functions, so the tests need no display.

use std::path::PathBuf;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use ashpd::desktop::remote_desktop::{DeviceType, KeyState, RemoteDesktop, SelectDevicesOptions};
use ashpd::desktop::{PersistMode, Session as PortalSession};
use futures_lite::future::block_on;
use ironpet_shell_core::device_tools::desktop::keys::{Key, KeyStroke, Modifiers};
use ironpet_shell_core::device_tools::desktop::source::{Cancel, Direction, MouseButton, MouseKind, Point, SourceError};
use x11rb::connection::Connection as _;
use x11rb::protocol::xproto::ConnectionExt as _;
use x11rb::protocol::xtest::ConnectionExt as _;
use x11rb::rust_connection::RustConnection;

/// The display server of this session, and whether it has the RemoteDesktop portal. Decides how input is sent.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Session {
    X11,
    Wayland { portal: bool },
}

/// How input reaches the desktop.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Backend {
    XTest,
    Portal,
}

pub const WAYLAND_POINTER: &str = "Wayland does not let ironpet aim the pointer, so it cannot click or scroll there. Use desktop_press on a ref instead.";
pub const NO_PORTAL: &str = "This Wayland desktop has no RemoteDesktop portal, so ironpet cannot press keys here. Use desktop_press or desktop_type on a ref instead.";

impl Session {
    /// Where keys go, or why they cannot.
    pub fn keyboard(self) -> Result<Backend, &'static str> {
        match self {
            Session::X11 => Ok(Backend::XTest),
            Session::Wayland { portal: true } => Ok(Backend::Portal),
            Session::Wayland { portal: false } => Err(NO_PORTAL),
        }
    }

    /// Where clicks and scrolling go, or why they cannot.
    pub fn pointer(self) -> Result<Backend, &'static str> {
        match self {
            Session::X11 => Ok(Backend::XTest),
            Session::Wayland { .. } => Err(WAYLAND_POINTER),
        }
    }
}

// MARK: Keys

const SHIFT_L: u32 = 0xffe1;
const CONTROL_L: u32 = 0xffe3;
const ALT_L: u32 = 0xffe9;
const SUPER_L: u32 = 0xffeb;

/// The X11 keysym of a key.
pub fn keysym(key: &Key) -> Option<u32> {
    match key {
        Key::Char(c) => Some(u32::from(*c)),
        Key::Named(name) => Some(match *name {
            "return" => 0xff0d,
            "tab" => 0xff09,
            "space" => 0x20,
            "delete" => 0xff08,
            "escape" => 0xff1b,
            "forwarddelete" => 0xffff,
            "home" => 0xff50,
            "left" => 0xff51,
            "up" => 0xff52,
            "right" => 0xff53,
            "down" => 0xff54,
            "pageup" => 0xff55,
            "pagedown" => 0xff56,
            "end" => 0xff57,
            other => 0xffbe + other.strip_prefix('f')?.parse::<u32>().ok()?.checked_sub(1)?,
        }),
    }
}

/// The keysyms of the modifiers held, in the order they go down.
pub fn modifier_keysyms(modifiers: &Modifiers) -> Vec<u32> {
    let mut out = Vec::new();
    for (on, sym) in [(modifiers.ctrl, CONTROL_L), (modifiers.shift, SHIFT_L), (modifiers.alt, ALT_L), (modifiers.win, SUPER_L)] {
        if on {
            out.push(sym);
        }
    }
    out
}

/// The events of one key press: the modifiers down, the key down and up, the modifiers up in the reverse order.
pub fn key_plan(stroke: &KeyStroke) -> Result<Vec<(u32, bool)>, SourceError> {
    let sym = keysym(&stroke.key).ok_or_else(|| SourceError::failed(format!("ironpet has no key code for \"{}\" on Linux.", stroke.label)))?;
    let modifiers = modifier_keysyms(&stroke.modifiers);
    let mut plan: Vec<(u32, bool)> = modifiers.iter().map(|m| (*m, true)).collect();
    plan.push((sym, true));
    plan.push((sym, false));
    plan.extend(modifiers.iter().rev().map(|m| (*m, false)));
    Ok(plan)
}

// MARK: XTest

const KEY_PRESS: u8 = 2;
const KEY_RELEASE: u8 = 3;
const BUTTON_PRESS: u8 = 4;
const BUTTON_RELEASE: u8 = 5;
const MOTION_NOTIFY: u8 = 6;

/// One short-lived connection to the X server that sends XTest events.
pub struct XInput {
    conn: RustConnection,
    root: u32,
    min_keycode: u8,
    per_keycode: usize,
    map: Vec<u32>,
}

impl XInput {
    pub fn connect() -> Result<Self, SourceError> {
        let (conn, number) = RustConnection::connect(None).map_err(|_| SourceError::failed("ironpet cannot reach the X server."))?;
        if conn.xtest_get_version(2, 2).ok().and_then(|c| c.reply().ok()).is_none() {
            return Err(SourceError::failed("This X server has no XTest extension, so ironpet cannot send keys or clicks."));
        }
        let setup = conn.setup();
        let (root, min, max) = (setup.roots[number].root, setup.min_keycode, setup.max_keycode);
        let mapping = conn
            .get_keyboard_mapping(min, max - min + 1)
            .ok()
            .and_then(|c| c.reply().ok())
            .ok_or_else(|| SourceError::failed("ironpet cannot read the keyboard layout."))?;
        Ok(Self { conn, root, min_keycode: min, per_keycode: usize::from(mapping.keysyms_per_keycode).max(1), map: mapping.keysyms })
    }

    /// The keycode of a keysym, and whether Shift has to be held with it. The unshifted column wins.
    pub fn keycode(&self, sym: u32) -> Option<(u8, bool)> {
        let mut shifted = None;
        for (index, chunk) in self.map.chunks(self.per_keycode).enumerate() {
            let code = self.min_keycode.checked_add(u8::try_from(index).ok()?)?;
            if chunk.first() == Some(&sym) {
                return Some((code, false));
            }
            if shifted.is_none() && chunk.get(1) == Some(&sym) {
                shifted = Some((code, true));
            }
        }
        shifted
    }

    fn fake(&self, kind: u8, detail: u8, x: i16, y: i16) -> Result<(), SourceError> {
        self.conn.xtest_fake_input(kind, detail, 0, self.root, x, y, 0).map_err(|e| SourceError::failed(format!("The X server refused the input: {e}.")))?;
        Ok(())
    }

    fn flush(&self) {
        let _ = self.conn.flush();
        // A round trip makes the server handle everything sent so far.
        let _ = self.conn.get_input_focus().ok().and_then(|c| c.reply().ok());
    }

    fn key(&self, sym: u32, down: bool) -> Result<(), SourceError> {
        let (code, shift) = self.keycode(sym).ok_or_else(|| SourceError::failed("This keyboard layout has no key for that."))?;
        let shift_code = if shift { self.keycode(SHIFT_L).map(|(c, _)| c) } else { None };
        if down {
            if let Some(s) = shift_code {
                self.fake(KEY_PRESS, s, 0, 0)?;
            }
            self.fake(KEY_PRESS, code, 0, 0)
        } else {
            self.fake(KEY_RELEASE, code, 0, 0)?;
            if let Some(s) = shift_code {
                self.fake(KEY_RELEASE, s, 0, 0)?;
            }
            Ok(())
        }
    }

    /// Sends a key plan. Cancel is checked before each event that is not a release. Keys that went down always come back up.
    pub fn send_keys(&self, plan: &[(u32, bool)], cancel: &Cancel) -> Result<(), SourceError> {
        let mut down: Vec<u32> = Vec::new();
        let mut result = Ok(());
        for (sym, is_down) in plan {
            if *is_down {
                if let Err(e) = cancel.check() {
                    result = Err(e);
                    break;
                }
                if let Err(e) = self.key(*sym, true) {
                    result = Err(e);
                    break;
                }
                down.push(*sym);
            } else {
                let _ = self.key(*sym, false);
                if let Some(i) = down.iter().rposition(|s| s == sym) {
                    down.remove(i);
                }
            }
        }
        for sym in down.into_iter().rev() {
            let _ = self.key(sym, false);
        }
        self.flush();
        result
    }

    pub fn pointer_position(&self) -> Option<(i16, i16)> {
        let reply = self.conn.query_pointer(self.root).ok()?.reply().ok()?;
        Some((reply.root_x, reply.root_y))
    }

    fn move_to(&self, x: i16, y: i16) -> Result<(), SourceError> {
        self.fake(MOTION_NOTIFY, 0, x, y)
    }

    fn button(&self, number: u8, down: bool) -> Result<(), SourceError> {
        self.fake(if down { BUTTON_PRESS } else { BUTTON_RELEASE }, number, 0, 0)
    }

    /// Moves to `point`, does what `kind` says, and puts the pointer back. A button that went down goes up.
    pub fn send_mouse(&self, point: Point, kind: &MouseKind, cancel: &Cancel) -> Result<String, SourceError> {
        cancel.check()?;
        let before = self.pointer_position();
        let target = (point.x.round().clamp(0.0, f64::from(i16::MAX)) as i16, point.y.round().clamp(0.0, f64::from(i16::MAX)) as i16);
        let mut result = self.mouse_events(target, kind, cancel);
        if let Some((x, y)) = before {
            if self.move_to(x, y).is_err() && result.is_ok() {
                result = Err(SourceError::failed("ironpet could not put the pointer back."));
            }
        }
        self.flush();
        result
    }

    fn mouse_events(&self, target: (i16, i16), kind: &MouseKind, cancel: &Cancel) -> Result<String, SourceError> {
        self.move_to(target.0, target.1)?;
        match kind {
            MouseKind::Click { button, count, modifiers } => {
                let number = match button {
                    MouseButton::Left => 1,
                    MouseButton::Right => 3,
                };
                let held = modifier_keysyms(modifiers);
                let mut pressed: Vec<u32> = Vec::new();
                let mut result = Ok(());
                for sym in &held {
                    if let Err(e) = cancel.check().and_then(|()| self.key(*sym, true)) {
                        result = Err(e);
                        break;
                    }
                    pressed.push(*sym);
                }
                if result.is_ok() {
                    for _ in 0..(*count).max(1) {
                        if let Err(e) = cancel.check() {
                            result = Err(e);
                            break;
                        }
                        if let Err(e) = self.button(number, true) {
                            result = Err(e);
                            break;
                        }
                        // The button-up always follows its button-down.
                        if let Err(e) = self.button(number, false) {
                            result = Err(e);
                            break;
                        }
                    }
                }
                for sym in pressed.into_iter().rev() {
                    let _ = self.key(sym, false);
                }
                result.map(|()| "Clicked.".to_string())
            }
            MouseKind::Scroll { direction, lines } => {
                let number = match direction {
                    Direction::Up => 4,
                    Direction::Down => 5,
                    Direction::Left => 6,
                    Direction::Right => 7,
                };
                for _ in 0..(*lines).max(1) {
                    cancel.check()?;
                    self.button(number, true)?;
                    self.button(number, false)?;
                }
                Ok("Scrolled.".to_string())
            }
        }
    }
}

// MARK: The RemoteDesktop portal

/// Where the restore token of the RemoteDesktop portal is kept, so a restart does not ask again.
pub struct TokenStore {
    path: PathBuf,
}

impl TokenStore {
    pub fn new(path: PathBuf) -> Self {
        Self { path }
    }

    /// `<data folder>/remote-desktop-token`.
    pub fn default_path() -> Option<PathBuf> {
        Some(ironpet_shell_core::bundled_server::data_folder()?.join("remote-desktop-token"))
    }

    pub fn load(&self) -> Option<String> {
        std::fs::read_to_string(&self.path).ok().map(|t| t.trim().to_string()).filter(|t| !t.is_empty())
    }

    pub fn save(&self, token: &str) {
        if let Some(parent) = self.path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        #[cfg(unix)]
        let file = {
            use std::os::unix::fs::OpenOptionsExt;
            std::fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&self.path)
        };
        #[cfg(not(unix))]
        let file = std::fs::File::create(&self.path);
        if let Ok(mut file) = file {
            use std::io::Write;
            let _ = file.write_all(token.as_bytes());
        }
    }

    pub fn clear(&self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

/// Why the portal did not give a session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StartError {
    /// The portal did not accept the restore token. It is dropped and a new session is asked for.
    TokenRefused,
    /// The person said no, or the prompt was closed.
    Denied,
    Other(String),
}

/// What the restore logic needs from the portal, so a test can fake it.
pub trait Portal {
    /// Starts a keyboard session with `token`, asking the person when the token is missing or not enough. Returns the token to keep.
    fn start(&self, token: Option<&str>) -> Result<Option<String>, StartError>;
}

pub const DENIED: &str = "ironpet was not allowed to press keys on this computer. Allow it in the Remote Desktop prompt on that computer, then try again.";

/// Opens a session: with the stored token first, and when the portal refuses it, with none. The token that comes back is stored.
/// Without a store (no app data folder) the grant lasts for the app's run and no token is written.
pub fn open_session(portal: &dyn Portal, store: Option<&TokenStore>) -> Result<(), String> {
    if let Some(token) = store.and_then(TokenStore::load) {
        match portal.start(Some(&token)) {
            Ok(new) => {
                if let (Some(new), Some(store)) = (new, store) {
                    store.save(&new);
                }
                return Ok(());
            }
            Err(StartError::TokenRefused) => {
                if let Some(store) = store {
                    store.clear();
                }
            }
            Err(StartError::Denied) => return Err(DENIED.to_string()),
            Err(StartError::Other(e)) => return Err(e),
        }
    }
    match portal.start(None) {
        Ok(new) => {
            if let (Some(new), Some(store)) = (new, store) {
                store.save(&new);
            }
            Ok(())
        }
        Err(StartError::Denied) => Err(DENIED.to_string()),
        Err(StartError::TokenRefused) => Err("The Remote Desktop portal refused the session.".to_string()),
        Err(StartError::Other(e)) => Err(e),
    }
}

/// The real portal. It keeps the session open after a start.
struct AshpdPortal {
    live: Mutex<Option<(RemoteDesktop, PortalSession<RemoteDesktop>)>>,
}

impl Portal for AshpdPortal {
    fn start(&self, token: Option<&str>) -> Result<Option<String>, StartError> {
        block_on(async {
            let rd = RemoteDesktop::new().await.map_err(|e| StartError::Other(e.to_string()))?;
            let session = rd.create_session(Default::default()).await.map_err(|e| StartError::Other(e.to_string()))?;
            let options = SelectDevicesOptions::default().set_devices(DeviceType::KEYBOARD).set_persist_mode(PersistMode::ExplicitlyRevoked).set_restore_token(token);
            let selected = match rd.select_devices(&session, options).await {
                Ok(request) => request.response(),
                Err(e) => return Err(StartError::Other(e.to_string())),
            };
            if let Err(e) = selected {
                let _ = session.close().await;
                return Err(if token.is_some() { StartError::TokenRefused } else { StartError::Other(e.to_string()) });
            }
            let started = match rd.start(&session, None, Default::default()).await {
                Ok(request) => request.response(),
                Err(e) => return Err(StartError::Other(e.to_string())),
            };
            match started {
                Ok(devices) => {
                    if !devices.devices().contains(DeviceType::KEYBOARD) {
                        let _ = session.close().await;
                        return Err(StartError::Denied);
                    }
                    let new = devices.restore_token().map(str::to_string);
                    *self.live.lock().unwrap_or_else(|e| e.into_inner()) = Some((rd, session));
                    Ok(new)
                }
                Err(ashpd::Error::Response(_)) => {
                    let _ = session.close().await;
                    Err(StartError::Denied)
                }
                Err(e) => {
                    let _ = session.close().await;
                    Err(StartError::Other(e.to_string()))
                }
            }
        })
    }
}

#[derive(Default)]
struct PortalState {
    granted: bool,
    starting: bool,
    last_error: Option<String>,
}

/// The keyboard of a Wayland session, through the RemoteDesktop portal. A session starts only when `start` is called: from the
/// Settings toggle, or from the first `desktop_key`. Never at app start.
pub struct PortalKeyboard {
    state: Mutex<PortalState>,
    changed: Condvar,
    portal: AshpdPortal,
    store: Option<TokenStore>,
    present: Mutex<Option<(Instant, bool)>>,
}

/// How long `desktop_key` waits for the person to answer the prompt. It stays under the 30 s a call has.
const PROMPT_WAIT: Duration = Duration::from_secs(25);

impl PortalKeyboard {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(PortalState::default()),
            changed: Condvar::new(),
            portal: AshpdPortal { live: Mutex::new(None) },
            store: TokenStore::default_path().map(TokenStore::new),
            present: Mutex::new(None),
        })
    }

    /// Whether the desktop has a RemoteDesktop portal. Asked again after 30 s.
    pub fn present(&self) -> bool {
        let mut cache = self.present.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((at, value)) = *cache {
            if at.elapsed() < Duration::from_secs(30) {
                return value;
            }
        }
        let value = block_on(async { RemoteDesktop::new().await.is_ok() });
        *cache = Some((Instant::now(), value));
        value
    }

    /// Starts a session in the background when there is none. The prompt shows on this computer.
    pub fn start(self: &Arc<Self>) {
        {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            if state.granted || state.starting {
                return;
            }
            state.starting = true;
            state.last_error = None;
        }
        let me = self.clone();
        let spawned = std::thread::Builder::new().name("remote-desktop-portal".into()).spawn(move || {
            let result = open_session(&me.portal, me.store.as_ref());
            let mut state = me.state.lock().unwrap_or_else(|e| e.into_inner());
            state.starting = false;
            match result {
                Ok(()) => state.granted = true,
                Err(e) => state.last_error = Some(e),
            }
            me.changed.notify_all();
        });
        if spawned.is_err() {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            state.starting = false;
            state.last_error = Some("ironpet could not start the Remote Desktop session.".into());
        }
    }

    /// Waits for a granted session, for at most `PROMPT_WAIT`.
    fn wait(&self) -> Result<(), String> {
        let deadline = Instant::now() + PROMPT_WAIT;
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            if state.granted {
                return Ok(());
            }
            if !state.starting {
                return Err(state.last_error.clone().unwrap_or_else(|| DENIED.to_string()));
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Err("ironpet is waiting for a Remote Desktop permission on this computer. Allow it in the prompt on that computer, then try again.".into());
            }
            state = self.changed.wait_timeout(state, left).unwrap_or_else(|e| e.into_inner()).0;
        }
    }

    /// Sends a key plan as keysym events. Cancel is checked before each key that goes down.
    pub fn send_keys(self: &Arc<Self>, plan: &[(u32, bool)], cancel: &Cancel) -> Result<(), SourceError> {
        self.start();
        self.wait().map_err(SourceError::failed)?;
        let live = self.portal.live.lock().unwrap_or_else(|e| e.into_inner());
        let Some((rd, session)) = live.as_ref() else {
            self.state.lock().unwrap_or_else(|e| e.into_inner()).granted = false;
            return Err(SourceError::failed("The Remote Desktop session ended. Try again."));
        };
        let mut down: Vec<u32> = Vec::new();
        let mut result = Ok(());
        block_on(async {
            for (sym, is_down) in plan {
                if *is_down {
                    if let Err(e) = cancel.check() {
                        result = Err(e);
                        break;
                    }
                }
                let state = if *is_down { KeyState::Pressed } else { KeyState::Released };
                match rd.notify_keyboard_keysym(session, *sym as i32, state, Default::default()).await {
                    Ok(()) if *is_down => down.push(*sym),
                    Ok(()) => {
                        if let Some(i) = down.iter().rposition(|s| s == sym) {
                            down.remove(i);
                        }
                    }
                    Err(e) => {
                        result = Err(SourceError::failed(format!("The Remote Desktop portal refused the key: {e}.")));
                        break;
                    }
                }
            }
            for sym in down.iter().rev() {
                let _ = rd.notify_keyboard_keysym(session, *sym as i32, KeyState::Released, Default::default()).await;
            }
        });
        if result.is_err() {
            // A session the portal closed gives an error on every key, so the next call asks for a new one.
            if !matches!(result, Err(SourceError::Cancelled)) {
                drop(live);
                self.state.lock().unwrap_or_else(|e| e.into_inner()).granted = false;
            }
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironpet_shell_core::device_tools::desktop::keys;
    use ironpet_shell_core::setup::Platform;
    use std::cell::RefCell;

    #[test]
    fn x11_sends_keys_and_clicks_through_xtest() {
        assert_eq!(Session::X11.keyboard(), Ok(Backend::XTest));
        assert_eq!(Session::X11.pointer(), Ok(Backend::XTest));
    }

    #[test]
    fn wayland_with_a_portal_sends_keys_through_it_and_refuses_the_pointer_with_no_backend() {
        let session = Session::Wayland { portal: true };
        assert_eq!(session.keyboard(), Ok(Backend::Portal));
        assert_eq!(session.pointer(), Err(WAYLAND_POINTER));
        assert_eq!(WAYLAND_POINTER, "Wayland does not let ironpet aim the pointer, so it cannot click or scroll there. Use desktop_press on a ref instead.");
    }

    #[test]
    fn wayland_with_no_portal_refuses_keys_naming_the_portal_and_the_pointer_too() {
        let session = Session::Wayland { portal: false };
        assert_eq!(session.keyboard(), Err(NO_PORTAL));
        assert!(NO_PORTAL.contains("RemoteDesktop portal"));
        assert_eq!(session.pointer(), Err(WAYLAND_POINTER));
    }

    #[test]
    fn a_stroke_becomes_modifiers_down_the_key_down_and_up_and_the_modifiers_up_in_reverse() {
        let stroke = keys::parse("ctrl+shift+t", Platform::Linux).unwrap();
        assert_eq!(
            key_plan(&stroke).unwrap(),
            [(CONTROL_L, true), (SHIFT_L, true), (0x74, true), (0x74, false), (SHIFT_L, false), (CONTROL_L, false)]
        );
        let plain = keys::parse("return", Platform::Linux).unwrap();
        assert_eq!(key_plan(&plain).unwrap(), [(0xff0d, true), (0xff0d, false)]);
    }

    #[test]
    fn the_named_keys_map_to_their_x11_keysyms() {
        for (name, sym) in [("tab", 0xff09), ("escape", 0xff1b), ("delete", 0xff08), ("forwarddelete", 0xffff), ("space", 0x20), ("left", 0xff51), ("pagedown", 0xff56), ("f1", 0xffbe), ("f12", 0xffc9)] {
            assert_eq!(keysym(&keys::parse(name, Platform::Linux).unwrap().key), Some(sym), "{name}");
        }
        assert_eq!(keysym(&Key::Char('a')), Some(0x61));
        assert_eq!(keysym(&Key::Char(';')), Some(0x3b));
        assert_eq!(modifier_keysyms(&keys::parse("alt+super+x", Platform::Linux).unwrap().modifiers), [ALT_L, SUPER_L]);
    }

    struct FakePortal {
        /// What each `start` answers, in order.
        answers: RefCell<Vec<Result<Option<String>, StartError>>>,
        asked_with: RefCell<Vec<Option<String>>>,
    }

    impl FakePortal {
        fn new(answers: Vec<Result<Option<String>, StartError>>) -> Self {
            Self { answers: RefCell::new(answers), asked_with: RefCell::new(Vec::new()) }
        }
    }

    impl Portal for FakePortal {
        fn start(&self, token: Option<&str>) -> Result<Option<String>, StartError> {
            self.asked_with.borrow_mut().push(token.map(str::to_string));
            self.answers.borrow_mut().remove(0)
        }
    }

    fn store() -> (tempfile::TempDir, TokenStore) {
        let dir = tempfile::tempdir().unwrap();
        let store = TokenStore::new(dir.path().join("remote-desktop-token"));
        (dir, store)
    }

    #[test]
    fn the_token_store_saves_loads_and_clears() {
        let (_dir, store) = store();
        assert_eq!(store.load(), None);
        store.save("abc-123");
        assert_eq!(store.load().as_deref(), Some("abc-123"));
        store.save("def");
        assert_eq!(store.load().as_deref(), Some("def"));
        store.clear();
        assert_eq!(store.load(), None);
    }

    #[test]
    fn a_first_grant_asks_with_no_token_and_keeps_the_token_the_portal_gives() {
        let (_dir, store) = store();
        let portal = FakePortal::new(vec![Ok(Some("t1".into()))]);
        open_session(&portal, Some(&store)).unwrap();
        assert_eq!(*portal.asked_with.borrow(), [None]);
        assert_eq!(store.load().as_deref(), Some("t1"));
    }

    #[test]
    fn after_a_restart_the_stored_token_is_sent_and_the_next_token_replaces_it() {
        let (_dir, store) = store();
        store.save("t1");
        let portal = FakePortal::new(vec![Ok(Some("t2".into()))]);
        open_session(&portal, Some(&store)).unwrap();
        assert_eq!(*portal.asked_with.borrow(), [Some("t1".to_string())]);
        assert_eq!(store.load().as_deref(), Some("t2"));
        // A portal that gives no new token leaves the stored one alone.
        let portal = FakePortal::new(vec![Ok(None)]);
        open_session(&portal, Some(&store)).unwrap();
        assert_eq!(store.load().as_deref(), Some("t2"));
    }

    #[test]
    fn a_token_the_portal_refuses_is_dropped_and_a_new_session_is_asked_for() {
        let (_dir, store) = store();
        store.save("old");
        let portal = FakePortal::new(vec![Err(StartError::TokenRefused), Ok(Some("fresh".into()))]);
        open_session(&portal, Some(&store)).unwrap();
        assert_eq!(*portal.asked_with.borrow(), [Some("old".to_string()), None]);
        assert_eq!(store.load().as_deref(), Some("fresh"));
    }

    #[test]
    fn a_refused_prompt_is_an_error_that_says_to_allow_it_on_that_computer() {
        let (_dir, store) = store();
        let portal = FakePortal::new(vec![Err(StartError::Denied)]);
        let error = open_session(&portal, Some(&store)).unwrap_err();
        assert!(error.contains("Allow it in the Remote Desktop prompt on that computer"), "{error}");
        assert_eq!(store.load(), None);
        // A refusal with a stored token keeps the token and does not ask a second time.
        store.save("kept");
        let portal = FakePortal::new(vec![Err(StartError::Denied)]);
        assert!(open_session(&portal, Some(&store)).is_err());
        assert_eq!(portal.asked_with.borrow().len(), 1);
        assert_eq!(store.load().as_deref(), Some("kept"));
    }
}
