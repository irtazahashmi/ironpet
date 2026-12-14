//! Registers the global hotkey with the operating system. What a hotkey setting means is decided in shell-core.

use std::str::FromStr;

use global_hotkey::hotkey::{Code, HotKey, Modifiers};
use global_hotkey::{GlobalHotKeyEvent, GlobalHotKeyManager, HotKeyState};
use ironpet_shell_core::hotkey::{hotkey_from_setting, Hotkey};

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

/// Keeps the registration alive. Dropping it releases the hotkey.
pub struct GlobalHotkey {
    _manager: GlobalHotKeyManager,
    id: u32,
}

impl GlobalHotkey {
    /// Registers the hotkey from the setting. A bad setting uses the default, and a combination another app already holds leaves the
    /// app without a hotkey. Both are said on stderr.
    pub fn register(setting: Option<&str>) -> Option<Self> {
        let (hotkey, note) = hotkey_from_setting(setting);
        if let Some(note) = note {
            eprintln!("ironpet: {note}");
        }
        let hot = to_hotkey(&hotkey)?;
        let manager = GlobalHotKeyManager::new()
            .map_err(|e| eprintln!("ironpet: no global hotkey: {e}"))
            .ok()?;
        if let Err(e) = manager.register(hot) {
            eprintln!("ironpet: cannot register the hotkey, another app may hold it: {e}");
            return None;
        }
        Some(Self {
            _manager: manager,
            id: hot.id(),
        })
    }

    /// True once for each press of the hotkey since the last call.
    pub fn pressed(&self) -> bool {
        let mut pressed = false;
        while let Ok(event) = GlobalHotKeyEvent::receiver().try_recv() {
            pressed |= event.id == self.id && event.state() == HotKeyState::Pressed;
        }
        pressed
    }
}
