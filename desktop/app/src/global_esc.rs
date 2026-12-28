//! Whether Esc is held anywhere on the computer, whichever app has the keyboard. The spoken conversation and the reply draft end on it, as the
//! Mac app's global Esc does. It reads the keyboard state, so it needs no permission and takes no key from the app in front. Linux has no
//! such query that works on Wayland, so Esc there ends a conversation only while the chat window has the keyboard.

#[cfg(target_os = "macos")]
#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    fn CGEventSourceKeyState(state_id: i32, key: u16) -> bool;
}

#[cfg(target_os = "macos")]
pub fn down() -> bool {
    const HID_SYSTEM_STATE: i32 = 1;
    const KEY_ESCAPE: u16 = 53;
    // SAFETY: a plain query of the keyboard state with a valid state id and key code.
    unsafe { CGEventSourceKeyState(HID_SYSTEM_STATE, KEY_ESCAPE) }
}

#[cfg(windows)]
pub fn down() -> bool {
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{GetAsyncKeyState, VK_ESCAPE};
    // SAFETY: a plain query of the keyboard state. The high bit says the key is down now.
    unsafe { GetAsyncKeyState(i32::from(VK_ESCAPE)) < 0 }
}

#[cfg(not(any(target_os = "macos", windows)))]
pub fn down() -> bool {
    false
}
