//! Registers the global hotkey with the operating system. What a hotkey setting means is decided in shell-core. On Linux an X11
//! session grabs the keys, a Wayland session binds them through the XDG GlobalShortcuts portal (`hotkey/portal.rs`), and any other
//! session has none.

#[cfg(target_os = "linux")]
mod portal;

use std::str::FromStr;

use global_hotkey::hotkey::{Code, HotKey, Modifiers};
use global_hotkey::{GlobalHotKeyEvent, GlobalHotKeyManager, HotKeyState};
use ironpet_shell_core::desktop_settings::DesktopSettings;
use ironpet_shell_core::hotkey::{hotkey_from_setting, Hotkey};
use ironpet_shell_core::shortcuts::{Press, Shortcut};

/// The setting: `--hotkey <combo>`, else `IRONPET_HOTKEY`, else none.
pub fn setting() -> Option<String> {
    let args: Vec<String> = std::env::args().collect();
    args.iter()
        .position(|a| a == "--hotkey")
        .and_then(|i| args.get(i + 1).cloned())
        .or_else(|| std::env::var("IRONPET_HOTKEY").ok())
}

fn to_hotkey(hotkey: &Hotkey) -> Option<HotKey> {
    let mut mods = Modifiers::empty();
    mods.set(Modifiers::CONTROL, hotkey.ctrl);
    mods.set(Modifiers::ALT, hotkey.alt);
    mods.set(Modifiers::SHIFT, hotkey.shift);
    mods.set(Modifiers::META, hotkey.meta);
    Some(HotKey::new(Some(mods), Code::from_str(&hotkey.code).ok()?))
}

/// What a registered combination did.
pub enum Pressed {
    /// The chat hotkey.
    Chat,
    /// A shortcut of the Voice page went down or up.
    Voice(Press),
}

/// Every combination to register: `None` is the chat hotkey, the rest are the shortcuts of the Voice and Meetings pages that are on.
/// A bad chat setting uses the default and says so on stderr.
fn requests(chat: Option<&str>, settings: &DesktopSettings) -> Vec<(Option<Shortcut>, Hotkey)> {
    let (hotkey, note) = hotkey_from_setting(chat);
    if let Some(note) = note {
        eprintln!("ironpet: {note}");
    }
    let mut out = vec![(None, hotkey)];
    out.extend(Shortcut::ALL.into_iter().filter_map(|s| s.hotkey(settings).map(|h| (Some(s), h))));
    out
}

fn name_of(shortcut: Option<Shortcut>) -> &'static str {
    shortcut.map_or("the hotkey", Shortcut::title)
}

/// Keeps the registrations alive. Dropping it releases every combination. One registration holds the chat hotkey and the shortcuts of
/// the Voice page, and one poll drains the OS queue, which is shared by all of them.
pub struct GlobalHotkey {
    inner: Inner,
}

enum Inner {
    /// The operating system holds the keys: Windows, macOS and X11.
    Grab(Grab),
    /// The XDG GlobalShortcuts portal holds them.
    #[cfg(target_os = "linux")]
    Portal(portal::Portal),
    /// This desktop has no way to register them.
    #[cfg(target_os = "linux")]
    None,
}

impl GlobalHotkey {
    /// Registers the chat hotkey from `chat` and the Voice page's shortcuts from the settings. A bad setting uses the default, and a
    /// combination another app already holds leaves that one without a hotkey. Both are said on stderr.
    pub fn register(chat: Option<&str>, settings: &DesktopSettings) -> Option<Self> {
        let requests = requests(chat, settings);
        #[cfg(target_os = "linux")]
        {
            use ironpet_shell_core::shortcut_backend::{choose, Backend, Session};
            let session = Session::current();
            // Whether the portal answers is found on its own thread. A Wayland session never falls back to the X11 grab.
            let inner = match choose(session, true) {
                Backend::X11Grab => match Grab::register(requests) {
                    Some(grab) => {
                        crate::shortcut_status::set(Backend::X11Grab, Vec::new(), Default::default());
                        Inner::Grab(grab)
                    }
                    None => {
                        // The X server refused the connection, so Settings says the shortcuts are not available.
                        crate::shortcut_status::set(Backend::Unavailable, Vec::new(), Default::default());
                        Inner::None
                    }
                },
                Backend::Portal => Inner::Portal(portal::Portal::start(requests)),
                Backend::Unavailable => {
                    eprintln!("ironpet: no global shortcuts on this desktop, it is not an X11 or Wayland session");
                    crate::shortcut_status::set(Backend::Unavailable, Vec::new(), Default::default());
                    Inner::None
                }
            };
            Some(Self { inner })
        }
        #[cfg(not(target_os = "linux"))]
        {
            Some(Self { inner: Inner::Grab(Grab::register(requests)?) })
        }
    }

    /// The presses since the last call, in order.
    pub fn poll(&self) -> Vec<Pressed> {
        match &self.inner {
            Inner::Grab(grab) => grab.poll(),
            #[cfg(target_os = "linux")]
            Inner::Portal(portal) => portal.poll(),
            #[cfg(target_os = "linux")]
            Inner::None => Vec::new(),
        }
    }
}

/// The global-hotkey registrations of one set of combinations.
struct Grab {
    _manager: GlobalHotKeyManager,
    chat: Option<u32>,
    shortcuts: Vec<(u32, Shortcut)>,
}

impl Grab {
    fn register(requests: Vec<(Option<Shortcut>, Hotkey)>) -> Option<Self> {
        let manager = GlobalHotKeyManager::new().map_err(|e| eprintln!("ironpet: no global hotkey: {e}")).ok()?;
        let mut me = Self { _manager: manager, chat: None, shortcuts: Vec::new() };
        for (shortcut, hotkey) in requests {
            if let Some(id) = me.add(&hotkey, name_of(shortcut)) {
                match shortcut {
                    None => me.chat = Some(id),
                    Some(shortcut) => me.shortcuts.push((id, shortcut)),
                }
            }
        }
        Some(me)
    }

    fn add(&self, hotkey: &Hotkey, what: &str) -> Option<u32> {
        let hot = to_hotkey(hotkey)?;
        match self._manager.register(hot) {
            Ok(()) => Some(hot.id()),
            Err(e) => {
                eprintln!("ironpet: cannot register {what}, another app may hold it: {e}");
                None
            }
        }
    }

    fn poll(&self) -> Vec<Pressed> {
        let mut out = Vec::new();
        while let Ok(event) = GlobalHotKeyEvent::receiver().try_recv() {
            let down = event.state() == HotKeyState::Pressed;
            if Some(event.id) == self.chat {
                if down {
                    out.push(Pressed::Chat);
                }
            } else if let Some((_, shortcut)) = self.shortcuts.iter().find(|(id, _)| *id == event.id) {
                out.push(Pressed::Voice(Press { shortcut: *shortcut, down }));
            }
        }
        out
    }
}
