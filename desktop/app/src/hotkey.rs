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

/// Every combination to register: the chat hotkey from `chat`, else from the settings, then the other shortcuts that are on. An empty
/// chat setting is off and registers nothing. A bad chat setting uses the default and says so on stderr.
fn requests(chat: Option<&str>, settings: &DesktopSettings) -> Vec<(Shortcut, Hotkey)> {
    let (hotkey, note) = hotkey_from_setting(chat.or(settings.hotkey.as_deref()));
    if let Some(note) = note {
        eprintln!("ironpet: {note}");
    }
    let mut out: Vec<(Shortcut, Hotkey)> = hotkey.map(|h| (Shortcut::OpenChat, h)).into_iter().collect();
    out.extend(Shortcut::offered_all().filter(|s| *s != Shortcut::OpenChat).filter_map(|s| s.hotkey(settings).map(|h| (s, h))));
    out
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
    /// Registers the chat hotkey from `chat` (else the settings) and the other shortcuts from the settings. A bad setting uses the default, and a
    /// combination another app already holds leaves that one without a hotkey. Both are said on stderr.
    pub fn register(chat: Option<&str>, settings: &DesktopSettings) -> Option<Self> {
        let requests = requests(chat, settings);
        // A new registration forgets the combinations the last one could not take.
        crate::shortcut_status::set_failed(Vec::new());
        #[cfg(target_os = "linux")]
        {
            use ironpet_shell_core::shortcut_backend::{choose, Backend, Session};
            let session = Session::current();
            // Whether the portal answers is found on its own thread. A Wayland session never falls back to the X11 grab.
            let inner = match choose(session, true) {
                Backend::X11Grab => match Grab::register(requests) {
                    Some(grab) => {
                        crate::shortcut_status::set_failed(grab.failed.clone());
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
            let grab = Grab::register(requests)?;
            crate::shortcut_status::set_failed(grab.failed.clone());
            Some(Self { inner: Inner::Grab(grab) })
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

/// Presses the operating system reported since the last `poll`. The handler below fills it and wakes the main loop, so the loop does not
/// look for presses on a timer.
static EVENTS: std::sync::Mutex<Vec<GlobalHotKeyEvent>> = std::sync::Mutex::new(Vec::new());

/// The global-hotkey registrations of one set of combinations.
struct Grab {
    _manager: GlobalHotKeyManager,
    chat: Option<u32>,
    shortcuts: Vec<(u32, Shortcut)>,
    /// The shortcuts the system refused, by portal id, so Settings can say another app holds the combination.
    failed: Vec<&'static str>,
}

impl Grab {
    fn register(requests: Vec<(Shortcut, Hotkey)>) -> Option<Self> {
        let manager = GlobalHotKeyManager::new().map_err(|e| eprintln!("ironpet: no global hotkey: {e}")).ok()?;
        // The library keeps the first handler for good, which is all that is needed: it only queues the press and rings.
        GlobalHotKeyEvent::set_event_handler(Some(|event| {
            EVENTS.lock().unwrap_or_else(|e| e.into_inner()).push(event);
            crate::signal::ring();
        }));
        let mut me = Self { _manager: manager, chat: None, shortcuts: Vec::new(), failed: Vec::new() };
        for (shortcut, hotkey) in requests {
            match me.add(&hotkey, shortcut.title()) {
                Some(id) => match shortcut {
                    Shortcut::OpenChat => me.chat = Some(id),
                    _ => me.shortcuts.push((id, shortcut)),
                },
                None => me.failed.push(ironpet_shell_core::shortcut_backend::portal_id(shortcut)),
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
        let events: Vec<GlobalHotKeyEvent> = std::mem::take(&mut *EVENTS.lock().unwrap_or_else(|e| e.into_inner()));
        for event in events {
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

#[cfg(test)]
mod tests {
    use super::*;

    fn shortcuts(requests: &[(Shortcut, Hotkey)]) -> Vec<Shortcut> {
        requests.iter().map(|(s, _)| *s).collect()
    }

    /// The Mac registers the two screen pictures before the reply draft, and the desktop agent last. Copy version and the meeting are
    /// off by default everywhere.
    fn on_this_system(list: Vec<Shortcut>) -> Vec<Shortcut> {
        if cfg!(target_os = "macos") {
            let mut out = vec![Shortcut::CaptureWindow, Shortcut::CaptureRegion, Shortcut::ReplyDraft];
            out.extend(list);
            out.push(Shortcut::DesktopAgent);
            out
        } else if cfg!(windows) {
            // Windows registers the reply draft right after the chat shortcut, and the desktop agent last.
            let mut out = vec![Shortcut::ReplyDraft];
            out.extend(list);
            out.push(Shortcut::DesktopAgent);
            out
        } else {
            list
        }
    }

    #[test]
    fn the_defaults_register_the_chat_and_the_voice_shortcuts_but_not_the_meeting() {
        let requests = requests(None, &DesktopSettings::default());
        let mut expected = on_this_system(vec![Shortcut::Voice, Shortcut::Dictation, Shortcut::Spoken]);
        expected.insert(0, Shortcut::OpenChat);
        assert_eq!(shortcuts(&requests), expected);
        assert!(!shortcuts(&requests).contains(&Shortcut::CopyVersion));
    }

    #[test]
    fn open_chat_off_registers_no_chat_entry() {
        let settings = DesktopSettings { hotkey: Some(String::new()), ..DesktopSettings::default() };
        let expected = on_this_system(vec![Shortcut::Voice, Shortcut::Dictation, Shortcut::Spoken]);
        assert_eq!(shortcuts(&requests(None, &settings)), expected);
    }

    #[test]
    fn the_flag_wins_over_the_saved_chat_setting_and_a_bad_one_uses_the_default() {
        let settings = DesktopSettings { hotkey: Some("Ctrl+Alt+K".into()), ..DesktopSettings::default() };
        let chat = |requests: Vec<(Shortcut, Hotkey)>| requests.into_iter().find(|(s, _)| *s == Shortcut::OpenChat).map(|(_, h)| h);
        assert_eq!(chat(requests(Some("Ctrl+Alt+J"), &settings)), Hotkey::parse("Ctrl+Alt+J").ok());
        assert_eq!(chat(requests(None, &settings)), Hotkey::parse("Ctrl+Alt+K").ok());
        assert_eq!(chat(requests(Some("nonsense"), &settings)), Some(Hotkey::default_hotkey()));
    }
}
