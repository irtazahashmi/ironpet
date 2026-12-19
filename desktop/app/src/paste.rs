//! Types text into the app that has the cursor: the text goes on the clipboard, Ctrl+V (Command+V on a Mac) is sent, and the
//! clipboard is put back. Where the system does not allow it, the text stays on the clipboard.

use gpui::{App, ClipboardItem};

/// What happened to the text.
#[derive(Debug, PartialEq, Eq)]
pub enum Typed {
    /// Ctrl+V was sent and the clipboard will hold what it did before.
    Pasted,
    /// The text is on the clipboard for the person to paste.
    OnClipboard,
}

/// Puts `text` where the cursor is. The previous clipboard text returns after the paste has been read.
pub fn type_text(text: &str, cx: &mut App) -> Typed {
    let previous = cx.read_from_clipboard().and_then(|item| item.text());
    cx.write_to_clipboard(ClipboardItem::new_string(text.to_string()));
    if !send_paste() {
        return Typed::OnClipboard;
    }
    if let Some(previous) = previous {
        cx.spawn(async move |cx| {
            cx.background_executor().timer(std::time::Duration::from_millis(600)).await;
            cx.update(|cx| cx.write_to_clipboard(ClipboardItem::new_string(previous)));
        })
        .detach();
    }
    Typed::Pasted
}

#[cfg(windows)]
fn send_paste() -> bool {
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYEVENTF_KEYUP, VK_CONTROL};
    const V: u16 = 0x56;
    let key = |code: u16, up: bool| INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 { ki: KEYBDINPUT { wVk: code, wScan: 0, dwFlags: if up { KEYEVENTF_KEYUP } else { 0 }, time: 0, dwExtraInfo: 0 } },
    };
    let inputs = [key(VK_CONTROL, false), key(V, false), key(V, true), key(VK_CONTROL, true)];
    // SAFETY: `inputs` is a valid array of INPUT structs and the size passed is the size of one.
    let sent = unsafe { SendInput(inputs.len() as u32, inputs.as_ptr(), std::mem::size_of::<INPUT>() as i32) };
    sent == inputs.len() as u32
}

/// macOS sends Command+V with CGEvent. A program may post keys only after the person allows it under Privacy & Security,
/// Accessibility, so without that the text stays on the clipboard.
#[cfg(target_os = "macos")]
fn send_paste() -> bool {
    use std::ffi::c_void;
    #[link(name = "ApplicationServices", kind = "framework")]
    extern "C" {
        fn AXIsProcessTrusted() -> bool;
    }
    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGEventCreateKeyboardEvent(source: *const c_void, key: u16, down: bool) -> *mut c_void;
        fn CGEventSetFlags(event: *mut c_void, flags: u64);
        fn CGEventPost(tap: u32, event: *mut c_void);
    }
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFRelease(object: *const c_void);
    }
    const KEY_V: u16 = 9;
    const COMMAND: u64 = 0x0010_0000;
    const HID_EVENT_TAP: u32 = 0;
    // SAFETY: the calls are the documented CoreGraphics and ApplicationServices functions with valid arguments. Each event made by
    // `CGEventCreateKeyboardEvent` is checked for null, posted and released once.
    unsafe {
        if !AXIsProcessTrusted() {
            return false;
        }
        for down in [true, false] {
            let event = CGEventCreateKeyboardEvent(std::ptr::null(), KEY_V, down);
            if event.is_null() {
                return false;
            }
            CGEventSetFlags(event, COMMAND);
            CGEventPost(HID_EVENT_TAP, event);
            CFRelease(event);
        }
    }
    true
}

/// X11 sends Ctrl+V with `xdotool`, which uses the XTest extension. Wayland lets no program send keys to another, so the text stays
/// on the clipboard there, and so it does without `xdotool`.
#[cfg(all(unix, not(target_os = "macos")))]
fn send_paste() -> bool {
    if wayland() {
        return false;
    }
    std::process::Command::new("xdotool")
        .args(["key", "--clearmodifiers", "ctrl+v"])
        .status()
        .is_ok_and(|status| status.success())
}

#[cfg(all(unix, not(target_os = "macos")))]
fn wayland() -> bool {
    std::env::var("XDG_SESSION_TYPE").is_ok_and(|t| t == "wayland") || std::env::var_os("WAYLAND_DISPLAY").is_some_and(|d| !d.is_empty())
}

#[cfg(not(any(windows, unix)))]
fn send_paste() -> bool {
    false
}

/// Reads whether this program may post keys, for the Permissions page. Only a Mac asks for that.
pub fn accessibility_probe() -> Option<fn() -> bool> {
    #[cfg(target_os = "macos")]
    {
        #[link(name = "ApplicationServices", kind = "framework")]
        extern "C" {
            fn AXIsProcessTrusted() -> bool;
        }
        fn trusted() -> bool {
            // SAFETY: a documented ApplicationServices call with no arguments.
            unsafe { AXIsProcessTrusted() }
        }
        Some(trusted)
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
}

/// Opens a system Settings page by its address: `ms-settings:` on Windows, the System Settings pane on a Mac.
pub fn open_system_settings(url: &str) {
    #[cfg(windows)]
    // Not `cmd /C start`, as in `open_in_browser`: cmd would read `&` and `%VAR%` in an address as commands.
    let _ = std::process::Command::new("rundll32")
        .args(["url.dll,FileProtocolHandler", url])
        .spawn();
    #[cfg(target_os = "macos")]
    let _ = std::process::Command::new("open").arg(url).spawn();
    #[cfg(not(any(windows, target_os = "macos")))]
    let _ = url;
}

/// What the Dictation row of Settings says about pasting on this system, or `None` where it needs no remark.
pub fn row_note() -> Option<&'static str> {
    #[cfg(windows)]
    {
        None
    }
    #[cfg(target_os = "macos")]
    {
        Some("The text is pasted with Command+V. That needs ironpet under System Settings, Privacy & Security, Accessibility. Without it the text stays on the clipboard.")
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        Some(if wayland() {
            "On Wayland no program can type into another, so the dictated text stays on the clipboard. Paste it where you want it."
        } else {
            "The text is pasted with Ctrl+V through xdotool. Without xdotool it stays on the clipboard."
        })
    }
    #[cfg(not(any(windows, unix)))]
    {
        None
    }
}
