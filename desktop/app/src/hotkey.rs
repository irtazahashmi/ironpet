//! Registers the global hotkey with the operating system. What a hotkey setting means is decided in shell-core.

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

/// Keeps the registrations alive. Dropping it releases every combination. One manager holds the chat hotkey and the shortcuts of the
/// Voice page, and one poll drains the OS queue, which is shared by all of them.
pub struct GlobalHotkey {
    _manager: GlobalHotKeyManager,
    chat: Option<u32>,
    shortcuts: Vec<(u32, Shortcut)>,
}

impl GlobalHotkey {
    /// Registers the chat hotkey from `chat` and the Voice page's shortcuts from the settings. A bad setting uses the default, and a
    /// combination another app already holds leaves that one without a hotkey. Both are said on stderr.
    pub fn register(chat: Option<&str>, settings: &DesktopSettings) -> Option<Self> {
        let (hotkey, note) = hotkey_from_setting(chat);
        if let Some(note) = note {
            eprintln!("ironpet: {note}");
        }
        let manager = GlobalHotKeyManager::new().map_err(|e| eprintln!("ironpet: no global hotkey: {e}")).ok()?;
        let mut me = Self { _manager: manager, chat: None, shortcuts: Vec::new() };
        me.chat = me.add(&hotkey, "the hotkey");
        for shortcut in Shortcut::ALL {
            if let Some(hotkey) = shortcut.hotkey(settings) {
                if let Some(id) = me.add(&hotkey, shortcut.title()) {
                    me.shortcuts.push((id, shortcut));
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

    /// The presses since the last call, in order.
    pub fn poll(&self) -> Vec<Pressed> {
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
