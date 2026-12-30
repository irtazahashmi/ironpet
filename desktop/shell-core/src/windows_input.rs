//! The user's own input on Windows, told apart from the input the agent injects. Foundation-only and pure, so the tests run on every
//! system. The hook thread of the desktop app (`WH_MOUSE_LL` and `WH_KEYBOARD_LL`) copies each event's fields into a `RawEvent` and sends it
//! down a channel, and this filter decides what it means. The hook callback does nothing else, because Windows removes a low-level hook
//! whose callback runs longer than `LowLevelHooksTimeout`.
//!
//! What leaves the filter is the kind of event and, for a move, how far the pointer went. Never the key, the character or the position.

/// `LLMHF_INJECTED`: the mouse event came from `SendInput` or a similar call, not from a device.
pub const LLMHF_INJECTED: u32 = 0x01;
/// `LLMHF_LOWER_IL_INJECTED`: injected by a process of a lower integrity level.
pub const LLMHF_LOWER_IL_INJECTED: u32 = 0x02;
/// `LLKHF_INJECTED`.
pub const LLKHF_INJECTED: u32 = 0x10;
/// `LLKHF_LOWER_IL_INJECTED`.
pub const LLKHF_LOWER_IL_INJECTED: u32 = 0x02;

pub const VK_ESCAPE: u32 = 0x1B;
/// The code the Mac's `DesktopInputGuard.escapeCode` calls Esc. The input route sends Esc as a `key` event with this code.
pub const ESCAPE_CODE: u16 = 53;

pub const WM_KEYDOWN: u32 = 0x0100;
pub const WM_KEYUP: u32 = 0x0101;
pub const WM_SYSKEYUP: u32 = 0x0105;
pub const WM_SYSKEYDOWN: u32 = 0x0104;
pub const WM_MOUSEMOVE: u32 = 0x0200;
pub const WM_LBUTTONDOWN: u32 = 0x0201;
pub const WM_RBUTTONDOWN: u32 = 0x0204;
pub const WM_MBUTTONDOWN: u32 = 0x0207;
pub const WM_MOUSEWHEEL: u32 = 0x020A;
pub const WM_XBUTTONDOWN: u32 = 0x020B;
pub const WM_MOUSEHWHEEL: u32 = 0x020E;

/// What an agent reads when the target runs as administrator and ironpet does not (`SourceError::Elevated`). The server's
/// `DeviceDesktopScreen.elevatedEnding` ends the request on this ending.
pub fn elevated_message(app: &str) -> String {
    format!("{app} runs as administrator, so ironpet cannot operate it.")
}

/// One event as the hook callback saw it. `flags` is `KBDLLHOOKSTRUCT.flags` or `MSLLHOOKSTRUCT.flags`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RawEvent {
    Keyboard { message: u32, vk: u32, flags: u32 },
    Mouse { message: u32, x: i32, y: i32, flags: u32 },
}

/// What the user did, as the desktop agent's run cares about it.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum UserInput {
    /// Any key but Esc.
    Key,
    /// Esc, as `DesktopInputGuard.escapeCode`.
    Escape,
    MouseDown,
    Scroll,
    /// The pointer went this far (pixels) since the last move the filter saw.
    MouseMoved { distance: f64 },
}

impl UserInput {
    /// What the platform neutral relay of `input_watch` takes. A move's distance is in physical pixels.
    pub fn raw(&self) -> crate::input_watch::Raw {
        use crate::input_watch::Raw;
        match *self {
            Self::Key => Raw::Key,
            Self::Escape => Raw::Escape,
            Self::MouseDown => Raw::MouseDown,
            Self::Scroll => Raw::Scroll,
            Self::MouseMoved { distance } => Raw::MouseMoved(distance),
        }
    }

    /// The key code of the event for the guard, which only ever knows Esc.
    pub fn code(&self) -> Option<u16> {
        matches!(self, Self::Escape).then_some(ESCAPE_CODE)
    }
}

/// Keeps the last pointer position, so a move reports a distance.
#[derive(Debug, Default)]
pub struct InputFilter {
    last: Option<(i32, i32)>,
    /// Esc went down and has not come up. A held key repeats its key-down, and a repeat is no second press.
    escape_down: bool,
}

impl InputFilter {
    pub fn new() -> Self {
        Self::default()
    }

    /// Forget the pointer position. Call it when the watch starts, so the first move does not report the way from an old spot.
    pub fn reset(&mut self) {
        self.last = None;
        self.escape_down = false;
    }

    /// What the event means for a run, or none for an injected event, a key release and anything the run does not care about.
    pub fn filter(&mut self, event: RawEvent) -> Option<UserInput> {
        match event {
            RawEvent::Keyboard { message, vk, flags } => {
                if flags & (LLKHF_INJECTED | LLKHF_LOWER_IL_INJECTED) != 0 {
                    return None;
                }
                if vk == VK_ESCAPE && (message == WM_KEYUP || message == WM_SYSKEYUP) {
                    self.escape_down = false;
                    return None;
                }
                if message != WM_KEYDOWN && message != WM_SYSKEYDOWN {
                    return None;
                }
                if vk == VK_ESCAPE {
                    return if std::mem::replace(&mut self.escape_down, true) { None } else { Some(UserInput::Escape) };
                }
                Some(UserInput::Key)
            }
            RawEvent::Mouse { message, x, y, flags } => {
                if flags & (LLMHF_INJECTED | LLMHF_LOWER_IL_INJECTED) != 0 {
                    // The agent's own pointer move is no reason to take the pointer's old spot, so the next real move starts from the new one.
                    if message == WM_MOUSEMOVE {
                        self.last = Some((x, y));
                    }
                    return None;
                }
                match message {
                    WM_MOUSEMOVE => {
                        let from = self.last.replace((x, y))?;
                        let (dx, dy) = (f64::from(x - from.0), f64::from(y - from.1));
                        let distance = (dx * dx + dy * dy).sqrt();
                        (distance > 0.0).then_some(UserInput::MouseMoved { distance })
                    }
                    WM_LBUTTONDOWN | WM_RBUTTONDOWN | WM_MBUTTONDOWN | WM_XBUTTONDOWN => Some(UserInput::MouseDown),
                    WM_MOUSEWHEEL | WM_MOUSEHWHEEL => Some(UserInput::Scroll),
                    _ => None,
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key(message: u32, vk: u32, flags: u32) -> RawEvent {
        RawEvent::Keyboard { message, vk, flags }
    }

    fn mouse(message: u32, x: i32, y: i32, flags: u32) -> RawEvent {
        RawEvent::Mouse { message, x, y, flags }
    }

    #[test]
    fn a_key_the_user_presses_passes_and_a_release_does_not() {
        let mut filter = InputFilter::new();
        assert_eq!(filter.filter(key(WM_KEYDOWN, 0x41, 0)), Some(UserInput::Key));
        assert_eq!(filter.filter(key(WM_SYSKEYDOWN, 0x12, 0x20)), Some(UserInput::Key), "Alt combinations are key presses too");
        assert_eq!(filter.filter(key(0x0101, 0x41, 0x80)), None, "WM_KEYUP");
    }

    #[test]
    fn a_key_the_agent_injected_is_dropped_whatever_the_integrity_level() {
        let mut filter = InputFilter::new();
        assert_eq!(filter.filter(key(WM_KEYDOWN, 0x41, LLKHF_INJECTED)), None);
        assert_eq!(filter.filter(key(WM_KEYDOWN, 0x41, LLKHF_LOWER_IL_INJECTED)), None);
        assert_eq!(filter.filter(key(WM_KEYDOWN, VK_ESCAPE, LLKHF_INJECTED)), None, "an injected Esc never stops the run");
    }

    #[test]
    fn esc_maps_to_the_guards_escape_code_and_no_other_key_has_a_code() {
        let mut filter = InputFilter::new();
        let esc = filter.filter(key(WM_KEYDOWN, VK_ESCAPE, 0)).unwrap();
        assert_eq!(esc, UserInput::Escape);
        assert_eq!(esc.code(), Some(53));
        assert_eq!(UserInput::Key.code(), None);
        assert_eq!(UserInput::Scroll.code(), None);
    }

    #[test]
    fn a_held_esc_is_one_press_until_it_comes_up() {
        let mut filter = InputFilter::new();
        assert_eq!(filter.filter(key(WM_KEYDOWN, VK_ESCAPE, 0)), Some(UserInput::Escape));
        assert_eq!(filter.filter(key(WM_KEYDOWN, VK_ESCAPE, 0)), None, "the key repeat of a held Esc");
        assert_eq!(filter.filter(key(WM_KEYUP, VK_ESCAPE, 0x80)), None);
        assert_eq!(filter.filter(key(WM_KEYDOWN, VK_ESCAPE, 0)), Some(UserInput::Escape), "a second press after the release");
    }

    #[test]
    fn a_user_input_becomes_what_the_relay_takes() {
        use crate::input_watch::Raw;
        assert_eq!(UserInput::Escape.raw(), Raw::Escape);
        assert_eq!(UserInput::Key.raw(), Raw::Key);
        assert_eq!(UserInput::MouseMoved { distance: 7.0 }.raw(), Raw::MouseMoved(7.0));
    }

    #[test]
    fn a_click_and_a_wheel_pass_and_an_injected_one_is_dropped() {
        let mut filter = InputFilter::new();
        for message in [WM_LBUTTONDOWN, WM_RBUTTONDOWN, WM_MBUTTONDOWN, WM_XBUTTONDOWN] {
            assert_eq!(filter.filter(mouse(message, 5, 5, 0)), Some(UserInput::MouseDown), "{message:#x}");
            assert_eq!(filter.filter(mouse(message, 5, 5, LLMHF_INJECTED)), None);
            assert_eq!(filter.filter(mouse(message, 5, 5, LLMHF_LOWER_IL_INJECTED)), None);
        }
        for message in [WM_MOUSEWHEEL, WM_MOUSEHWHEEL] {
            assert_eq!(filter.filter(mouse(message, 5, 5, 0)), Some(UserInput::Scroll));
            assert_eq!(filter.filter(mouse(message, 5, 5, LLMHF_INJECTED)), None);
        }
        assert_eq!(filter.filter(mouse(0x0202, 5, 5, 0)), None, "a button release is nothing");
    }

    #[test]
    fn a_move_reports_how_far_the_pointer_went_since_the_last_one() {
        let mut filter = InputFilter::new();
        assert_eq!(filter.filter(mouse(WM_MOUSEMOVE, 100, 100, 0)), None, "the first move has no start");
        assert_eq!(filter.filter(mouse(WM_MOUSEMOVE, 103, 104, 0)), Some(UserInput::MouseMoved { distance: 5.0 }));
        assert_eq!(filter.filter(mouse(WM_MOUSEMOVE, 103, 104, 0)), None, "no distance, no event");
        filter.reset();
        assert_eq!(filter.filter(mouse(WM_MOUSEMOVE, 900, 900, 0)), None, "after a reset the way from the old spot is not reported");
    }

    #[test]
    fn the_agents_own_move_is_dropped_and_the_pointer_start_follows_it() {
        let mut filter = InputFilter::new();
        filter.filter(mouse(WM_MOUSEMOVE, 0, 0, 0));
        assert_eq!(filter.filter(mouse(WM_MOUSEMOVE, 500, 500, LLMHF_INJECTED)), None);
        // The user then nudges the pointer 3 pixels: the distance is from the agent's spot, not from the old one.
        assert_eq!(filter.filter(mouse(WM_MOUSEMOVE, 503, 500, 0)), Some(UserInput::MouseMoved { distance: 3.0 }));
    }

    #[test]
    fn the_administrator_text_names_the_app() {
        assert_eq!(elevated_message("Registry Editor"), "Registry Editor runs as administrator, so ironpet cannot operate it.");
        // The server ends a request on this ending (`DeviceDesktopScreen.elevatedEnding`).
        assert!(elevated_message("x").ends_with(" runs as administrator, so ironpet cannot operate it."));
    }
}
