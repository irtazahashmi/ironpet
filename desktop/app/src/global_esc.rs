//! Whether the key that ends a spoken conversation or a reply draft is held anywhere on the computer, whichever app has the keyboard. The
//! key is the Mac app's `listening.cancelSpokenMessage` or `listening.cancelReplyDraft` row, Esc by default (see
//! `ironpet_shell_core::watched_key` for the names that can be watched). It reads the keyboard state, so it needs no permission and takes no
//! key from the app in front. Linux has no such query that works on Wayland, so there the key ends a conversation only while the chat window
//! has the keyboard.

use ironpet_shell_core::watched_key::{Choice, WatchedKey};

#[cfg(target_os = "macos")]
#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    fn CGEventSourceKeyState(state_id: i32, key: u16) -> bool;
}

#[cfg(target_os = "macos")]
fn code_down(code: u16) -> bool {
    const HID_SYSTEM_STATE: i32 = 1;
    // SAFETY: a plain query of the keyboard state with a valid state id and key code.
    unsafe { CGEventSourceKeyState(HID_SYSTEM_STATE, code) }
}

/// Whether `key` and its modifiers are held now. The left or the right modifier key counts.
#[cfg(target_os = "macos")]
fn held(key: &WatchedKey) -> bool {
    use ironpet_shell_core::watched_key::mac_code;
    let Some(code) = mac_code(key.key) else { return false };
    let modifier = |wanted: bool, codes: [u16; 2]| !wanted || codes.iter().any(|c| code_down(*c));
    modifier(key.cmd, [55, 54]) && modifier(key.shift, [56, 60]) && modifier(key.opt, [58, 61]) && modifier(key.ctrl, [59, 62]) && code_down(code)
}

#[cfg(windows)]
fn held(key: &WatchedKey) -> bool {
    use ironpet_shell_core::watched_key::windows_code;
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::GetAsyncKeyState;
    // SAFETY: a plain query of the keyboard state. The high bit says the key is down now.
    let code_down = |code: u16| unsafe { GetAsyncKeyState(i32::from(code)) < 0 };
    let Some(code) = windows_code(key.key) else { return false };
    let modifier = |wanted: bool, codes: &[u16]| !wanted || codes.iter().any(|c| code_down(*c));
    modifier(key.cmd, &[0x5B, 0x5C]) && modifier(key.shift, &[0x10]) && modifier(key.opt, &[0x12]) && modifier(key.ctrl, &[0x11]) && code_down(code)
}

#[cfg(not(any(target_os = "macos", windows)))]
fn held(_key: &WatchedKey) -> bool {
    false
}

/// Whether the chosen key is held. False when the row is off.
pub fn down(choice: &Choice) -> bool {
    match choice {
        Choice::Off => false,
        Choice::Key(key) => held(key),
    }
}
