//! Types text into the app that has the cursor: the text goes on the clipboard, Ctrl+V is sent, and the clipboard is put back. Only
//! Windows lets another program send keys this way without extra permissions. Elsewhere the text stays on the clipboard.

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

#[cfg(not(windows))]
fn send_paste() -> bool {
    false
}
