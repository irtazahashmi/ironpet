//! Reply drafts on Windows: the `ReplyTarget` of `ironpet_shell_core::reply_compose` over UI Automation. It runs on the same worker thread
//! as the desktop tools, so ironpet's own process and programs it has no rights over are refused the same way.
//!
//! - The focused field is read with the Value pattern, or the Text pattern for a rich editor. A password field (`IsPassword`) is reported
//!   as secure and nothing else of it is read.
//! - The window's text is read once, with a cache request, as `UiaNode`s. `uia_roles::to_wire` turns them into the tree the server reads.
//! - Writing tries the Value pattern for a whole field, then typing for a selection, then Ctrl+V, and the clipboard last. Text with a line
//!   break or any other control character is never typed: the Return key would send a chat message. It goes in by paste.
//! - A paste puts the clipboard back as it was when it held text.

use std::sync::OnceLock;
use std::time::{Duration, Instant};

use ironpet_shell_core::device_tools::desktop::Cancel;
use ironpet_shell_core::reply_compose::{self as rc, App as ReplyApp, Field, Focus, ReplyTarget, WindowText};
use ironpet_shell_core::uia_roles::{self, UiaNode};
use windows::core::Interface;
use windows::Win32::UI::Accessibility::*;
use windows_sys::Win32::System::DataExchange::{CloseClipboard, EmptyClipboard, GetClipboardData, IsClipboardFormatAvailable, OpenClipboard, SetClipboardData};
use windows_sys::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
use windows_sys::Win32::UI::HiDpi::GetDpiForWindow;

use super::{
    app_name, blocked, failure, foreground, input_allowed, key_input, pid_of_window, send, send_unicode, uia_hwnd, SourceError, Uia, WindowsDesktop, GetCurrentProcessId, GetWindowTextW,
    HWND, KEYEVENTF_KEYUP, VK_CONTROL,
};

const CF_UNICODETEXT: u32 = 13;
const VK_A: u16 = 0x41;
const VK_V: u16 = 0x56;
/// The longest the window read may take. A window that is slower than this is read as far as it got.
const READ_BUDGET: Duration = Duration::from_secs(10);
const CONTROL_EDIT: i32 = 50_004;
const CONTROL_DOCUMENT: i32 = 50_030;

fn desktop() -> &'static WindowsDesktop {
    static DESKTOP: OnceLock<WindowsDesktop> = OnceLock::new();
    DESKTOP.get_or_init(WindowsDesktop::new)
}

/// The reply draft's view of the computer.
pub struct WindowsReplyTarget;

fn title_of(hwnd: HWND) -> Option<String> {
    let mut title = [0u16; 512];
    // SAFETY: the buffer holds the length passed.
    let length = unsafe { GetWindowTextW(hwnd, title.as_mut_ptr(), title.len() as i32) };
    (length > 0).then(|| String::from_utf16_lossy(&title[..length as usize]))
}

/// Physical pixels per point of the monitor a window is on.
fn scale_of(hwnd: HWND) -> f64 {
    // SAFETY: a documented call on a window handle.
    let dpi = unsafe { GetDpiForWindow(hwnd) };
    if dpi == 0 { 1.0 } else { f64::from(dpi) / 96.0 }
}

fn cut(text: String) -> String {
    if text.chars().count() > uia_roles::MAX_TEXT { text.chars().take(uia_roles::MAX_TEXT).collect() } else { text }
}

/// Whether `text` may be typed as key events: no line break, tab or other control character, so no key but a letter is pressed.
fn typeable(text: &str) -> bool {
    !text.is_empty() && text.chars().all(|c| !c.is_control())
}

impl Uia {
    /// The focused field, or why there is none.
    fn reply_focus(&mut self, front_pid: u32) -> Result<Focus, SourceError> {
        // SAFETY: documented calls on this thread's automation object and on the element it returns.
        unsafe {
            let element = self.automation.GetFocusedElement().map_err(failure)?;
            if element.CurrentProcessId().map_err(failure)? as u32 != front_pid {
                return Ok(Focus::None);
            }
            if element.CurrentIsPassword().map(|b| b.as_bool()).unwrap_or(false) {
                return Ok(Focus::Secure);
            }
            let control = element.CurrentControlType().map_err(failure)?.0;
            if control != CONTROL_EDIT && control != CONTROL_DOCUMENT {
                return Ok(Focus::None);
            }
            let value = element.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId).ok();
            let text_pattern = element.GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId).ok();
            // A page or a read-only box is not a field to write.
            if value.as_ref().is_some_and(|p| p.CurrentIsReadOnly().map(|b| b.as_bool()).unwrap_or(false)) || (value.is_none() && text_pattern.is_none()) {
                return Ok(Focus::None);
            }
            let mut text = value.as_ref().and_then(|p| p.CurrentValue().ok()).map(|v| v.to_string());
            let mut selection = String::new();
            if let Some(pattern) = &text_pattern {
                if text.is_none() {
                    text = pattern.DocumentRange().ok().and_then(|r| r.GetText(uia_roles::MAX_TEXT as i32 + 1).ok()).map(|v| v.to_string());
                }
                if let Ok(ranges) = pattern.GetSelection() {
                    if ranges.Length().unwrap_or(0) > 0 {
                        if let Ok(range) = ranges.GetElement(0) {
                            selection = range.GetText(uia_roles::MAX_TEXT as i32 + 1).map(|v| v.to_string()).unwrap_or_default();
                        }
                    }
                }
            }
            let text = text.unwrap_or_default();
            let scale = foreground().map(scale_of).unwrap_or(1.0);
            let rect = element.CurrentBoundingRectangle().ok();
            let (frame, height) = match rect {
                Some(r) if r.right > r.left && r.bottom > r.top => (
                    Some(rc::points(f64::from(r.left), f64::from(r.top), f64::from(r.right - r.left), f64::from(r.bottom - r.top), scale)),
                    Some(f64::from(r.bottom - r.top) / scale),
                ),
                _ => (None, None),
            };
            let role = if control == CONTROL_DOCUMENT || height.is_none_or(|h| h > uia_roles::SINGLE_LINE_DIP) { "TextArea" } else { "TextField" };
            let name = |s: windows::core::BSTR| Some(s.to_string()).filter(|s| !s.trim().is_empty());
            let id = match &self.reply {
                Some((old, id)) if self.automation.CompareElements(old, &element).map(|b| b.as_bool()).unwrap_or(false) => *id,
                _ => {
                    self.reply_next += 1;
                    self.reply = Some((element.clone(), self.reply_next));
                    self.reply_next
                }
            };
            Ok(Focus::Field(Field {
                element: id,
                text: cut(text),
                selection: cut(selection),
                frame,
                role: role.into(),
                label: element.CurrentName().ok().and_then(name),
                placeholder: None,
                help: element.CurrentHelpText().ok().and_then(name),
            }))
        }
    }

    /// The element of a field this thread read, when it is still the one the flow means.
    fn reply_element(&self, field: &Field) -> Option<IUIAutomationElement> {
        self.reply.as_ref().filter(|(_, id)| *id == field.element).map(|(element, _)| element.clone())
    }

    fn reply_tree(&self, hwnd: HWND) -> Result<UiaNode, SourceError> {
        // SAFETY: documented calls on this thread's automation object.
        unsafe {
            let cache = self.automation.CreateCacheRequest().map_err(failure)?;
            for property in [
                UIA_NamePropertyId,
                UIA_ControlTypePropertyId,
                UIA_IsPasswordPropertyId,
                UIA_BoundingRectanglePropertyId,
                UIA_HasKeyboardFocusPropertyId,
                UIA_AriaRolePropertyId,
                UIA_LiveSettingPropertyId,
            ] {
                cache.AddProperty(property).map_err(failure)?;
            }
            cache.AddPattern(UIA_ValuePatternId).map_err(failure)?;
            let root = self.automation.ElementFromHandleBuildCache(uia_hwnd(hwnd), &cache).map_err(failure)?;
            let mut left = uia_roles::MAX_NODES;
            Ok(self.reply_node(&root, &cache, scale_of(hwnd), uia_roles::MAX_DEPTH, &mut left, Instant::now()))
        }
    }

    fn reply_node(&self, element: &IUIAutomationElement, cache: &IUIAutomationCacheRequest, scale: f64, depth: usize, left: &mut usize, started: Instant) -> UiaNode {
        // SAFETY: the element was fetched with `cache`, which holds these properties and the Value pattern.
        let mut node = unsafe {
            let secure = element.CachedIsPassword().map(|b| b.as_bool()).unwrap_or(false);
            let nonempty = |s: windows::core::BSTR| Some(s.to_string()).filter(|s| !s.trim().is_empty());
            let value = if secure {
                None
            } else {
                element.GetCachedPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId).ok().and_then(|p| p.CachedValue().ok()).and_then(nonempty).map(cut)
            };
            let live = element.cast::<IUIAutomationElement6>().ok().and_then(|e| e.CachedLiveSetting().ok()).and_then(|l| match l.0 {
                1 => Some("polite".to_string()),
                2 => Some("assertive".to_string()),
                _ => None,
            });
            UiaNode {
                control: super::control_type_name(element.CachedControlType().map(|c| c.0).unwrap_or(0)),
                name: if secure { None } else { element.CachedName().ok().and_then(nonempty).map(cut) },
                value,
                secure,
                focused: element.CachedHasKeyboardFocus().map(|b| b.as_bool()).unwrap_or(false),
                height_dip: element.CachedBoundingRectangle().ok().map(|r| f64::from(r.bottom - r.top) / scale),
                aria_role: element.CachedAriaRole().ok().and_then(nonempty),
                live,
                children: Vec::new(),
            }
        };
        if depth <= 1 || started.elapsed() > READ_BUDGET {
            return node;
        }
        // SAFETY: a live element, and a condition and cache request of this thread.
        if let Ok(kids) = unsafe { element.FindAllBuildCache(TreeScope_Children, &self.every, cache) } {
            for i in 0..unsafe { kids.Length() }.unwrap_or(0) {
                if *left == 0 {
                    break;
                }
                *left -= 1;
                if let Ok(kid) = unsafe { kids.GetElement(i) } {
                    node.children.push(self.reply_node(&kid, cache, scale, depth - 1, left, started));
                }
            }
        }
        node
    }
}

// MARK: Clipboard

/// Opens the clipboard, trying a few times because another program may hold it for a moment.
fn open_clipboard() -> bool {
    for _ in 0..10 {
        // SAFETY: a documented call. A null owner is allowed.
        if unsafe { OpenClipboard(std::ptr::null_mut()) } != 0 {
            return true;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    false
}

/// The text on the clipboard. `Some(None)` when it holds something else, `None` when it cannot be opened.
fn clipboard_text() -> Option<Option<String>> {
    if !open_clipboard() {
        return None;
    }
    // SAFETY: the clipboard is open until `CloseClipboard`. The handle is read under a lock and the lock is released.
    let text = unsafe {
        if IsClipboardFormatAvailable(CF_UNICODETEXT) == 0 {
            None
        } else {
            let handle = GetClipboardData(CF_UNICODETEXT);
            if handle.is_null() {
                None
            } else {
                let pointer = GlobalLock(handle) as *const u16;
                if pointer.is_null() {
                    None
                } else {
                    let mut length = 0;
                    while *pointer.add(length) != 0 {
                        length += 1;
                    }
                    let text = String::from_utf16_lossy(std::slice::from_raw_parts(pointer, length));
                    GlobalUnlock(handle);
                    Some(text)
                }
            }
        }
    };
    // SAFETY: the clipboard was opened above.
    unsafe { CloseClipboard() };
    Some(text)
}

/// Puts `text` on the clipboard, or empties it for `None`.
fn set_clipboard(text: Option<&str>) -> bool {
    if !open_clipboard() {
        return false;
    }
    // SAFETY: the clipboard is open until `CloseClipboard`. The block is moved to the clipboard, which owns it after a successful call.
    let ok = unsafe {
        EmptyClipboard();
        match text {
            None => true,
            Some(text) => {
                let units: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
                let bytes = units.len() * 2;
                let block = GlobalAlloc(GMEM_MOVEABLE, bytes);
                if block.is_null() {
                    false
                } else {
                    let target = GlobalLock(block) as *mut u16;
                    if target.is_null() {
                        false
                    } else {
                        std::ptr::copy_nonoverlapping(units.as_ptr(), target, units.len());
                        GlobalUnlock(block);
                        !SetClipboardData(CF_UNICODETEXT, block).is_null()
                    }
                }
            }
        }
    };
    // SAFETY: the clipboard was opened above.
    unsafe { CloseClipboard() };
    ok
}

fn chord(key: u16) -> Vec<windows_sys::Win32::UI::Input::KeyboardAndMouse::INPUT> {
    vec![key_input(VK_CONTROL, 0, 0), key_input(key, 0, 0), key_input(key, 0, KEYEVENTF_KEYUP), key_input(VK_CONTROL, 0, KEYEVENTF_KEYUP)]
}

impl ReplyTarget for WindowsReplyTarget {
    fn front_app(&self) -> Option<ReplyApp> {
        let hwnd = foreground()?;
        let pid = pid_of_window(hwnd);
        // SAFETY: a documented call with no arguments.
        if pid == unsafe { GetCurrentProcessId() } || blocked(pid) {
            return None;
        }
        let id = app_name(hwnd);
        Some(ReplyApp { name: id.clone(), id, window: hwnd as usize as u64, title: title_of(hwnd) })
    }

    fn focus(&self) -> Focus {
        let Some(front) = foreground() else { return Focus::None };
        let pid = pid_of_window(front);
        desktop().run(move |uia| uia.reply_focus(pid)).unwrap_or(Focus::None)
    }

    fn read_window(&self, app: &ReplyApp) -> Option<WindowText> {
        let window = app.window as usize;
        let root = desktop().run(move |uia| uia.reply_tree(window as HWND)).ok()?;
        let wire = uia_roles::to_wire(&root);
        Some(WindowText { tree: wire.tree, url: wire.url, picture: None })
    }

    fn read_picture(&self, app: &ReplyApp) -> Option<Vec<String>> {
        // The same limits as the screen history's picture: never a browser (its page is in the tree) or a private window. The reply
        // flow already refused a denied app, the never capture list and a window with a password field.
        let id = if app.id.to_lowercase().ends_with(".exe") { app.id.clone() } else { format!("{}.exe", app.id) };
        if !super::history::may_read_picture(&id, app.title.as_deref().unwrap_or("")) {
            return None;
        }
        super::history::picture_lines(app.window as usize as HWND)
    }

    fn write_whole(&self, field: &Field, text: &str) -> bool {
        let field = field.clone();
        let text = text.to_string();
        desktop()
            .run(move |uia| {
                let element = uia.reply_element(&field).ok_or(SourceError::Gone)?;
                // SAFETY: a live element and the pattern asked for by its own id.
                unsafe {
                    let pattern = element.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId).map_err(failure)?;
                    if pattern.CurrentIsReadOnly().map(|b| b.as_bool()).unwrap_or(true) {
                        return Err(SourceError::failed("read-only"));
                    }
                    pattern.SetValue(&windows::core::BSTR::from(text.as_str())).map_err(failure)
                }
            })
            .is_ok()
    }

    fn write_selection(&self, field: &Field, text: &str) -> bool {
        if !typeable(text) {
            return false;
        }
        let field = field.clone();
        let text = text.to_string();
        desktop()
            .run(move |uia| {
                uia.reply_element(&field).ok_or(SourceError::Gone)?;
                let front = foreground().ok_or(SourceError::SecureDesktop)?;
                send_unicode(&text, pid_of_window(front), &Cancel::new())
            })
            .is_ok()
    }

    fn paste(&self, text: &str, select_all: bool) -> bool {
        if input_allowed(None).is_err() {
            return false;
        }
        let Some(previous) = clipboard_text() else { return false };
        if !set_clipboard(Some(text)) {
            return false;
        }
        let mut keys = Vec::new();
        if select_all {
            keys.extend(chord(VK_A));
        }
        keys.extend(chord(VK_V));
        let sent = send(&keys).is_ok();
        // The program reads the clipboard when it handles the key. Putting it back sooner would paste the old text.
        std::thread::sleep(Duration::from_millis(300));
        set_clipboard(previous.as_deref());
        sent
    }

    fn copy(&self, text: &str) -> bool {
        set_clipboard(Some(text))
    }
}
