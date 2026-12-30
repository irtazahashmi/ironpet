//! Windows: UI Automation for reading and acting on elements, `SendInput` for keys and the pointer, and the window list the screen tool
//! already reads.
//!
//! - All UI Automation work runs on one worker thread, started with `CoInitializeEx(COINIT_MULTITHREADED)`, per-monitor DPI aware, with
//!   connection and transaction timeouts of 2 seconds. It never runs on the GPUI thread: an agent reading ironpet's own process from
//!   its UI thread would deadlock, and ironpet's own windows are refused anyway.
//! - Elements a read returns are kept on that thread under handles until `release`.
//! - A program that runs as administrator while ironpet does not is refused (`Elevated`), and so is the secure desktop.
//! - A password field (`IsPassword`) is listed with no value, and its value is never read back.
//! - Coordinates are physical pixels. The pointer moves with `MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK` over the virtual screen.

use std::collections::HashMap;
use std::ffi::c_void;
use std::mem::{size_of, zeroed};
use std::sync::mpsc::{channel, Sender};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use ironpet_shell_core::device_tools::desktop::keys::{self, Key, KeyStroke, Modifiers};
use ironpet_shell_core::device_tools::desktop::typing;
use ironpet_shell_core::device_tools::desktop::{
    Budget, Cancel, DesktopSource, DesktopSupport, DesktopWindow, Direction, MenuBarEntry, MouseButton, MouseKind, Node, OpenedMenu, Point, Rect, Root, Shot, ShotTarget,
    SourceError, SystemKey, TypeMethod, Typed,
};
use ironpet_shell_core::device_tools::screen::ScreenPermission;
use windows::core::{Interface, BSTR};
use windows::Win32::Foundation::HWND as UiaHwnd;
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED};
use windows::Win32::UI::Accessibility::*;
use windows_sys::Win32::Foundation::{CloseHandle, HWND, LPARAM, POINT, RECT, TRUE};
use windows_sys::Win32::Graphics::Dwm::{DwmGetWindowAttribute, DWMWA_EXTENDED_FRAME_BOUNDS};
use windows_sys::Win32::Security::{GetTokenInformation, TokenElevation, TOKEN_ELEVATION, TOKEN_QUERY};
use windows_sys::Win32::System::Threading::{GetCurrentProcess, GetCurrentProcessId, OpenProcess, OpenProcessToken, PROCESS_QUERY_LIMITED_INFORMATION};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
    SendInput, VkKeyScanW, INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBDINPUT, KEYEVENTF_EXTENDEDKEY, KEYEVENTF_KEYUP, KEYEVENTF_UNICODE, MOUSEEVENTF_ABSOLUTE,
    MOUSEEVENTF_HWHEEL, MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MOVE, MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_VIRTUALDESK,
    MOUSEEVENTF_WHEEL, MOUSEINPUT, VK_CONTROL, VK_LWIN, VK_MENU, VK_RETURN, VK_SHIFT,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    EnumWindows, GetAncestor, GetCursorPos, GetForegroundWindow, GetSystemMetrics, GetWindowLongW, GetWindowRect, GetWindowTextW, GetWindowThreadProcessId, IsIconic, IsWindowVisible,
    SetCursorPos, SetForegroundWindow, ShowWindow, WindowFromPoint, GA_ROOT, GWL_EXSTYLE, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN,
    SW_RESTORE, WS_EX_TOOLWINDOW,
};

use crate::desktop_control::launch;
use crate::screen_capture::{app_name, aware, cloaked};

mod reply;
pub use reply::WindowsReplyTarget;
pub(crate) mod history;
// The voice agent's building blocks. `input_plan` (the events, tested on any system) is in `desktop_control`.
mod audio;
mod input;
pub(crate) mod input_watch;
mod picture;
mod uia;

/// Runs a PowerShell script that reads its inputs from environment variables, with no window, and waits for it.
fn run_powershell(script: &str, env: &[(&str, &str)]) -> Result<(), String> {
    use std::os::windows::process::CommandExt;
    let mut command = std::process::Command::new("powershell.exe");
    command.args(["-NoProfile", "-NonInteractive", "-Command", script]).creation_flags(0x0800_0000);
    for (name, value) in env {
        command.env(name, value);
    }
    let output = command.output().map_err(|e| format!("PowerShell did not start: {e}"))?;
    if output.status.success() { Ok(()) } else { Err("PowerShell found nothing to open.".into()) }
}

/// How long one UI Automation call waits for an app.
const TIMEOUT_MS: u32 = 2_000;
/// How long `bring_to_front` waits for Windows to put the app in front.
const FRONT_WAIT: Duration = Duration::from_millis(1_500);

type Job = Box<dyn FnOnce(&mut Option<Uia>) + Send>;

pub struct WindowsDesktop {
    jobs: Mutex<Sender<Job>>,
}

fn hwnd_of(id: u64) -> HWND {
    id as usize as HWND
}

fn uia_hwnd(hwnd: HWND) -> UiaHwnd {
    UiaHwnd(hwnd)
}

/// A UI Automation error as the answer to an agent.
fn failure(error: windows::core::Error) -> SourceError {
    match error.code().0 as u32 {
        0x8004_0201 => SourceError::Gone,
        0x8007_0005 => SourceError::failed("Windows refused access to that element."),
        0x8013_1505 => SourceError::failed("The app did not answer UI Automation within 2 seconds, so nothing was done. It may be busy or showing a dialog."),
        0x8004_0204 => SourceError::failed("The element does not support that."),
        code => SourceError::failed(format!("Windows UI Automation answered with error 0x{code:08X}.")),
    }
}

fn self_elevated() -> bool {
    static ELEVATED: OnceLock<bool> = OnceLock::new();
    *ELEVATED.get_or_init(|| token_elevated(unsafe { GetCurrentProcess() }).unwrap_or(false))
}

/// Whether the process behind `process` (a handle that allows `PROCESS_QUERY_LIMITED_INFORMATION`) runs elevated. None when its token
/// cannot be read.
fn token_elevated(process: *mut c_void) -> Option<bool> {
    let mut token: *mut c_void = std::ptr::null_mut();
    // SAFETY: `token` is a valid out pointer. The token is closed below.
    if unsafe { OpenProcessToken(process, TOKEN_QUERY, &mut token) } == 0 {
        return None;
    }
    // SAFETY: an all-zero TOKEN_ELEVATION is valid and the call fills it.
    let mut elevation: TOKEN_ELEVATION = unsafe { zeroed() };
    let mut returned = 0u32;
    // SAFETY: the buffer is a TOKEN_ELEVATION and its size is passed.
    let ok = unsafe { GetTokenInformation(token, TokenElevation, &mut elevation as *mut _ as *mut c_void, size_of::<TOKEN_ELEVATION>() as u32, &mut returned) };
    // SAFETY: the token was opened above.
    unsafe { CloseHandle(token) };
    (ok != 0).then_some(elevation.TokenIsElevated != 0)
}

/// Whether the program with this process id runs with more rights than ironpet, so Windows keeps ironpet out of it.
fn blocked(pid: u32) -> bool {
    if pid == unsafe { GetCurrentProcessId() } || self_elevated() {
        return false;
    }
    // SAFETY: a documented call. A process that cannot be opened is one ironpet has no rights over.
    let process = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if process.is_null() {
        return true;
    }
    let elevated = token_elevated(process);
    // SAFETY: the handle was opened above.
    unsafe { CloseHandle(process) };
    elevated.unwrap_or(true)
}

fn pid_of_window(hwnd: HWND) -> u32 {
    let mut pid = 0u32;
    // SAFETY: `pid` is valid for the call.
    unsafe { GetWindowThreadProcessId(hwnd, &mut pid) };
    pid
}

fn foreground() -> Option<HWND> {
    // SAFETY: a documented call with no arguments.
    let hwnd = unsafe { GetForegroundWindow() };
    (!hwnd.is_null()).then_some(hwnd)
}

fn foreground_pid() -> Option<u32> {
    foreground().map(pid_of_window)
}

fn frame_of_window(hwnd: HWND) -> Rect {
    // SAFETY: an all-zero RECT is valid and the call fills it.
    let mut rect: RECT = unsafe { zeroed() };
    // SAFETY: the buffer is a RECT of the size passed.
    let ok = unsafe { DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS as u32, &mut rect as *mut _ as *mut c_void, size_of::<RECT>() as u32) } == 0;
    if !ok {
        // SAFETY: `rect` is valid for the call.
        unsafe { GetWindowRect(hwnd, &mut rect) };
    }
    Rect::new(rect.left as f64, rect.top as f64, (rect.right - rect.left) as f64, (rect.bottom - rect.top) as f64)
}

/// The name of a UI Automation control type, as the outline's vocabulary expects it.
fn control_type_name(id: i32) -> String {
    let names = [
        "Button", "Calendar", "CheckBox", "ComboBox", "Edit", "Hyperlink", "Image", "ListItem", "List", "Menu", "MenuBar", "MenuItem", "ProgressBar", "RadioButton", "ScrollBar",
        "Slider", "Spinner", "StatusBar", "Tab", "TabItem", "Text", "ToolBar", "ToolTip", "Tree", "TreeItem", "Custom", "Group", "Thumb", "DataGrid", "DataItem", "Document",
        "SplitButton", "Window", "Pane", "Header", "HeaderItem", "Table", "TitleBar", "Separator", "SemanticZoom", "AppBar",
    ];
    usize::try_from(id - 50_000).ok().and_then(|i| names.get(i)).map_or_else(|| format!("Control{id}"), |n| (*n).to_string())
}

// MARK: UI Automation, on the worker thread

struct Uia {
    automation: IUIAutomation,
    cache: IUIAutomationCacheRequest,
    count_cache: IUIAutomationCacheRequest,
    every: IUIAutomationCondition,
    elements: HashMap<u64, (IUIAutomationElement, isize)>,
    next: u64,
    /// The field a reply draft read and the number it was given, so the same field gets the same number on the next read.
    reply: Option<(IUIAutomationElement, u64)>,
    reply_next: u64,
    /// The items of the last menu bar list, and the menu the last `open_menu_item` opened.
    menu_items: Vec<uia::MenuItemRef>,
    open_menu: Option<IUIAutomationElement>,
}

impl Uia {
    fn new() -> Option<Self> {
        aware();
        // SAFETY: COM is started once for this thread, which owns every interface made here.
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
            let automation: IUIAutomation = CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER).ok()?;
            if let Ok(two) = automation.cast::<IUIAutomation2>() {
                let _ = two.SetConnectionTimeout(TIMEOUT_MS);
                let _ = two.SetTransactionTimeout(TIMEOUT_MS);
            }
            let cache = automation.CreateCacheRequest().ok()?;
            for property in [UIA_NamePropertyId, UIA_ControlTypePropertyId, UIA_IsPasswordPropertyId, UIA_BoundingRectanglePropertyId, UIA_IsEnabledPropertyId, UIA_HasKeyboardFocusPropertyId] {
                cache.AddProperty(property).ok()?;
            }
            cache.AddPattern(UIA_ValuePatternId).ok()?;
            let count_cache = automation.CreateCacheRequest().ok()?;
            count_cache.AddProperty(UIA_ControlTypePropertyId).ok()?;
            let every = automation.CreateTrueCondition().ok()?;
            Some(Self { automation, cache, count_cache, every, elements: HashMap::new(), next: 1, reply: None, reply_next: 0, menu_items: Vec::new(), open_menu: None })
        }
    }

    fn store(&mut self, element: &IUIAutomationElement, root: isize) -> u64 {
        let handle = self.next;
        self.next += 1;
        self.elements.insert(handle, (element.clone(), root));
        handle
    }

    fn element(&self, handle: u64) -> Result<(IUIAutomationElement, isize), SourceError> {
        let (element, root) = self.elements.get(&handle).cloned().ok_or(SourceError::Gone)?;
        // SAFETY: a live interface. A gone element answers an error.
        let pid = unsafe { element.CurrentProcessId() }.map_err(failure)? as u32;
        if pid == unsafe { GetCurrentProcessId() } {
            return Err(SourceError::OwnWindow);
        }
        if blocked(pid) {
            return Err(SourceError::Elevated);
        }
        Ok((element, root))
    }

    fn read(&mut self, element: &IUIAutomationElement, root: isize, depth: usize, budget: &Budget) -> Node {
        // SAFETY: the element was fetched with the cache request that holds these properties.
        let (name, control, secure, rect, enabled, focused) = unsafe {
            (
                element.CachedName().ok().map(|n| n.to_string()).filter(|n| !n.trim().is_empty()),
                element.CachedControlType().map(|c| c.0).unwrap_or(0),
                element.CachedIsPassword().map(|b| b.as_bool()).unwrap_or(false),
                element.CachedBoundingRectangle().ok(),
                element.CachedIsEnabled().map(|b| b.as_bool()).unwrap_or(true),
                element.CachedHasKeyboardFocus().map(|b| b.as_bool()).unwrap_or(false),
            )
        };
        // SAFETY: the pattern was cached with the element.
        let value = if secure {
            None
        } else {
            unsafe { element.GetCachedPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId).ok().and_then(|p| p.CachedValue().ok()).map(|v| v.to_string()) }
        };
        let handle = self.store(element, root);
        let frame = rect.map(|r| Rect::new(r.left as f64, r.top as f64, (r.right - r.left) as f64, (r.bottom - r.top) as f64));
        let mut node = Node { handle, role: control_type_name(control), subrole: None, name, value, secure, enabled, focused, frame, children: Vec::new(), child_count: 0 };
        if depth > 1 {
            // SAFETY: a live element and a condition and cache request of this thread.
            if let Ok(kids) = unsafe { element.FindAllBuildCache(TreeScope_Children, &self.every, &self.cache) } {
                let count = unsafe { kids.Length() }.unwrap_or(0);
                node.child_count = count as usize;
                for i in 0..count {
                    if !budget.take() {
                        break;
                    }
                    if let Ok(kid) = unsafe { kids.GetElement(i) } {
                        node.children.push(self.read(&kid, root, depth - 1, budget));
                    }
                }
            }
        } else if let Ok(kids) = unsafe { element.FindAllBuildCache(TreeScope_Children, &self.every, &self.count_cache) } {
            node.child_count = unsafe { kids.Length() }.unwrap_or(0) as usize;
        }
        node
    }

    fn window_element(&self, hwnd: HWND) -> Result<IUIAutomationElement, SourceError> {
        // SAFETY: a documented call on a window handle.
        unsafe { self.automation.ElementFromHandleBuildCache(uia_hwnd(hwnd), &self.cache) }.map_err(failure)
    }

    /// Which patterns an element supports, for the error of a press that has nothing to press.
    fn supported(element: &IUIAutomationElement) -> String {
        let patterns = [
            ("Invoke", UIA_InvokePatternId),
            ("Toggle", UIA_TogglePatternId),
            ("SelectionItem", UIA_SelectionItemPatternId),
            ("ExpandCollapse", UIA_ExpandCollapsePatternId),
            ("Value", UIA_ValuePatternId),
            ("RangeValue", UIA_RangeValuePatternId),
            ("Scroll", UIA_ScrollPatternId),
            ("Text", UIA_TextPatternId),
            ("Window", UIA_WindowPatternId),
            ("LegacyIAccessible", UIA_LegacyIAccessiblePatternId),
        ];
        // SAFETY: a live element.
        let found: Vec<&str> = patterns.iter().filter(|(_, id)| unsafe { element.GetCurrentPattern(*id) }.is_ok()).map(|(name, _)| *name).collect();
        if found.is_empty() { "nothing".to_string() } else { found.join(", ") }
    }

    fn press(&self, handle: u64) -> Result<String, SourceError> {
        let (element, _) = self.element(handle)?;
        // SAFETY: a live element, and patterns asked for by their own ids.
        unsafe {
            if let Ok(p) = element.GetCurrentPatternAs::<IUIAutomationInvokePattern>(UIA_InvokePatternId) {
                return p.Invoke().map(|()| "Invoke".into()).map_err(failure);
            }
            if let Ok(p) = element.GetCurrentPatternAs::<IUIAutomationTogglePattern>(UIA_TogglePatternId) {
                return p.Toggle().map(|()| "Toggle".into()).map_err(failure);
            }
            if let Ok(p) = element.GetCurrentPatternAs::<IUIAutomationSelectionItemPattern>(UIA_SelectionItemPatternId) {
                return p.Select().map(|()| "Select".into()).map_err(failure);
            }
            if let Ok(p) = element.GetCurrentPatternAs::<IUIAutomationExpandCollapsePattern>(UIA_ExpandCollapsePatternId) {
                let collapsed = p.CurrentExpandCollapseState().is_ok_and(|s| s == ExpandCollapseState_Collapsed);
                return if collapsed { p.Expand().map(|()| "Expand".into()) } else { p.Collapse().map(|()| "Collapse".into()) }.map_err(failure);
            }
            if let Ok(p) = element.GetCurrentPatternAs::<IUIAutomationLegacyIAccessiblePattern>(UIA_LegacyIAccessiblePatternId) {
                if p.DoDefaultAction().is_ok() {
                    return Ok("default action".into());
                }
            }
        }
        Err(SourceError::failed(format!("This element cannot be pressed. It supports: {}.", Self::supported(&element))))
    }

    fn set_value(&self, handle: u64, text: &str) -> Result<(), SourceError> {
        let (element, _) = self.element(handle)?;
        // SAFETY: a live element, and patterns asked for by their own ids.
        unsafe {
            if let Ok(p) = element.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId) {
                if p.CurrentIsReadOnly().map(|b| b.as_bool()).unwrap_or(false) {
                    return Err(SourceError::failed("This element is read-only: its value cannot be set."));
                }
                return p.SetValue(&BSTR::from(text)).map_err(failure);
            }
            if let Ok(p) = element.GetCurrentPatternAs::<IUIAutomationRangeValuePattern>(UIA_RangeValuePatternId) {
                let number: f64 = text.trim().parse().map_err(|_| SourceError::failed("This element takes a number. Give the value as a number."))?;
                return p.SetValue(number).map_err(failure);
            }
        }
        Err(SourceError::failed(format!("This element's value cannot be set. It supports: {}.", Self::supported(&element))))
    }

    fn value_of(element: &IUIAutomationElement) -> Option<String> {
        // SAFETY: a live element.
        unsafe { element.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId).ok().and_then(|p| p.CurrentValue().ok()).map(|v| v.to_string()) }
    }

    fn type_text(&self, handle: u64, text: &str, cancel: &Cancel) -> Result<Typed, SourceError> {
        cancel.check()?;
        let (element, root) = self.element(handle)?;
        // SAFETY: a live element.
        let secure = unsafe { element.CurrentIsPassword() }.map(|b| b.as_bool()).unwrap_or(false);
        let read = |el: &IUIAutomationElement| if secure { None } else { Self::value_of(el) };
        let before = read(&element);
        self.front(root)?;
        // SAFETY: a live element.
        let _ = unsafe { element.SetFocus() };
        send_unicode(text, pid_of_window(root as HWND), cancel)?;
        std::thread::sleep(Duration::from_millis(80));
        let mut after = read(&element);
        let mut method = TypeMethod::KeyEvents;
        if typing::append_is_needed(secure, &before, &after, text) {
            if let Some(old) = &before {
                // The element ignored the keys: set the whole value, the old text and the new one.
                cancel.check()?;
                if self.set_value(handle, &format!("{old}{text}")).is_ok() {
                    method = TypeMethod::AppendedValue;
                    after = read(&element);
                }
            }
        }
        Ok(Typed { method, before, after })
    }

    fn focus(&self, handle: u64) -> Result<String, SourceError> {
        let (element, root) = self.element(handle)?;
        // SAFETY: a live element.
        let control = unsafe { element.CurrentControlType() }.map(|c| c.0).unwrap_or(0);
        if control == UIA_WindowControlTypeId.0 {
            self.front(root)?;
            return Ok("Raised".into());
        }
        // SAFETY: a live element.
        unsafe { element.SetFocus() }.map_err(|e| match e.code().0 as u32 {
            0x8004_0204 | 0x8000_4001 => SourceError::failed("This element cannot take the keyboard focus."),
            _ => failure(e),
        })?;
        Ok("Focused".into())
    }

    /// Brings the top-level window `root` to the front and checks that it is in front.
    fn front(&self, root: isize) -> Result<(), SourceError> {
        let hwnd = root as HWND;
        let pid = pid_of_window(hwnd);
        if pid == unsafe { GetCurrentProcessId() } {
            return Err(SourceError::OwnWindow);
        }
        if blocked(pid) {
            return Err(SourceError::Elevated);
        }
        if foreground().is_none() {
            return Err(SourceError::SecureDesktop);
        }
        if foreground_pid() != Some(pid) {
            if let Ok(element) = self.window_element(hwnd) {
                // SAFETY: a live element.
                let _ = unsafe { element.SetFocus() };
            }
            if foreground_pid() != Some(pid) {
                // SAFETY: documented calls on a window handle.
                unsafe {
                    if IsIconic(hwnd) != 0 {
                        ShowWindow(hwnd, SW_RESTORE);
                    }
                    SetForegroundWindow(hwnd);
                }
            }
        }
        let deadline = Instant::now() + FRONT_WAIT;
        loop {
            if foreground_pid() == Some(pid) {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(SourceError::NotInFront);
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }
}

// MARK: Input

fn key_input(vk: u16, scan: u16, flags: u32) -> INPUT {
    INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: KEYBDINPUT { wVk: vk, wScan: scan, dwFlags: flags, time: 0, dwExtraInfo: 0 } } }
}

fn mouse_input(dx: i32, dy: i32, data: u32, flags: u32) -> INPUT {
    INPUT { r#type: INPUT_MOUSE, Anonymous: INPUT_0 { mi: MOUSEINPUT { dx, dy, mouseData: data, dwFlags: flags, time: 0, dwExtraInfo: 0 } } }
}

fn send(inputs: &[INPUT]) -> Result<(), SourceError> {
    // SAFETY: `inputs` is a valid array of INPUT structs and the size passed is the size of one.
    let sent = unsafe { SendInput(inputs.len() as u32, inputs.as_ptr(), size_of::<INPUT>() as i32) };
    if sent == inputs.len() as u32 {
        Ok(())
    } else {
        Err(SourceError::failed("Windows did not accept the input. A program that runs as administrator, or the secure desktop, may have it."))
    }
}

/// The input goes to the program in front. Nothing goes while ironpet, a program ironpet has no rights over, or the secure desktop is.
fn input_allowed(expected: Option<u32>) -> Result<(), SourceError> {
    let Some(front) = foreground() else { return Err(SourceError::SecureDesktop) };
    let pid = pid_of_window(front);
    if pid == unsafe { GetCurrentProcessId() } {
        return Err(SourceError::OwnWindow);
    }
    if blocked(pid) {
        return Err(SourceError::Elevated);
    }
    // Text that was meant for one app never goes to another that came to the front while it was typed.
    if expected.is_some_and(|expected| expected != pid) {
        return Err(SourceError::NotInFront);
    }
    Ok(())
}

/// Types `text` as Unicode key events, sixteen units at a time, and never splits a surrogate pair. A line break is the Return key. Before
/// each run it checks that the call was not told to stop and that the program in front is still one it may type into. A run goes in one
/// `SendInput` call, so a key that went down goes up.
fn send_unicode(text: &str, expected: u32, cancel: &Cancel) -> Result<(), SourceError> {
    typing::send_in_runs(text, cancel, || input_allowed(Some(expected)), |run| {
        let mut events = Vec::new();
        for unit in run {
            if *unit == '\n' as u16 {
                events.push(key_input(VK_RETURN, 0, 0));
                events.push(key_input(VK_RETURN, 0, KEYEVENTF_KEYUP));
            } else {
                events.push(key_input(0, *unit, KEYEVENTF_UNICODE));
                events.push(key_input(0, *unit, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP));
            }
        }
        send(&events)?;
        std::thread::sleep(Duration::from_millis(2));
        Ok(())
    })
    .map(|_| ())
}

fn is_extended(key: &Key) -> bool {
    matches!(key, Key::Named("left" | "right" | "up" | "down" | "home" | "end" | "pageup" | "pagedown" | "forwarddelete"))
}

fn modifier_keys(modifiers: &Modifiers) -> Vec<u16> {
    let mut out = Vec::new();
    if modifiers.ctrl {
        out.push(VK_CONTROL);
    }
    if modifiers.shift {
        out.push(VK_SHIFT);
    }
    if modifiers.alt {
        out.push(VK_MENU);
    }
    if modifiers.win {
        out.push(VK_LWIN);
    }
    out
}

impl WindowsDesktop {
    pub fn new() -> Self {
        let (tx, rx) = channel::<Job>();
        let _ = std::thread::Builder::new().name("ironpet.uia".into()).spawn(move || {
            let mut uia = Uia::new();
            for job in rx {
                job(&mut uia);
            }
        });
        Self { jobs: Mutex::new(tx) }
    }

    /// Runs `work` on the UI Automation thread and waits for it.
    fn run<T: Send + 'static>(&self, work: impl FnOnce(&mut Uia) -> Result<T, SourceError> + Send + 'static) -> Result<T, SourceError> {
        let (tx, rx) = channel();
        let job: Job = Box::new(move |uia| {
            let result = match uia {
                Some(uia) => work(uia),
                None => Err(SourceError::failed("Windows UI Automation did not start on this computer.")),
            };
            let _ = tx.send(result);
        });
        self.jobs.lock().unwrap_or_else(|e| e.into_inner()).send(job).map_err(|_| SourceError::failed("the UI Automation thread has stopped"))?;
        rx.recv().map_err(|_| SourceError::failed("the UI Automation thread stopped before it answered"))?
    }
}

impl Default for WindowsDesktop {
    fn default() -> Self {
        Self::new()
    }
}

impl DesktopSource for WindowsDesktop {
    fn support(&self) -> DesktopSupport {
        DesktopSupport::Available
    }

    fn permission(&self) -> ScreenPermission {
        ScreenPermission::Unknown
    }

    fn request(&self) {}

    fn own_pid(&self) -> u32 {
        // SAFETY: a documented call with no arguments.
        unsafe { GetCurrentProcessId() }
    }

    fn windows(&self) -> Result<Vec<DesktopWindow>, SourceError> {
        unsafe extern "system" fn each(hwnd: HWND, data: LPARAM) -> i32 {
            // SAFETY: `data` is the `Vec` that `windows` passes, alive for the whole enumeration.
            let found = unsafe { &mut *(data as *mut Vec<DesktopWindow>) };
            // SAFETY: documented calls on a window handle.
            unsafe {
                if IsWindowVisible(hwnd) == 0 || IsIconic(hwnd) != 0 || cloaked(hwnd) || GetWindowLongW(hwnd, GWL_EXSTYLE) as u32 & WS_EX_TOOLWINDOW != 0 {
                    return TRUE;
                }
            }
            let mut title = [0u16; 512];
            // SAFETY: `title` holds 512 units.
            let length = unsafe { GetWindowTextW(hwnd, title.as_mut_ptr(), title.len() as i32) };
            let title = if length > 0 { String::from_utf16_lossy(&title[..length as usize]) } else { String::new() };
            let frame = frame_of_window(hwnd);
            // An untitled window counts only when it is big enough to be a dialog or a document.
            if title.trim().is_empty() && (frame.width < 40.0 || frame.height < 40.0) {
                return TRUE;
            }
            let pid = pid_of_window(hwnd);
            let focused = !found.iter().any(|w| w.pid == pid);
            found.push(DesktopWindow { app: app_name(hwnd), title, id: hwnd as usize as u64, pid, focused, frame, ..Default::default() });
            TRUE
        }
        aware();
        let mut found: Vec<DesktopWindow> = Vec::new();
        // SAFETY: the callback only reads `found`, which outlives the call.
        if unsafe { EnumWindows(Some(each), &mut found as *mut _ as LPARAM) } == 0 {
            return Err(SourceError::failed("Windows did not list the windows. This session may have no desktop."));
        }
        Ok(found)
    }

    fn frontmost_pid(&self) -> Option<u32> {
        foreground_pid()
    }

    fn window_at(&self, point: Point) -> Option<u32> {
        aware();
        // SAFETY: documented calls with a point and a window handle.
        let hwnd = unsafe { WindowFromPoint(POINT { x: point.x.round() as i32, y: point.y.round() as i32 }) };
        if hwnd.is_null() {
            return None;
        }
        let root = unsafe { GetAncestor(hwnd, GA_ROOT) };
        Some(pid_of_window(if root.is_null() { hwnd } else { root }))
    }

    fn tree(&self, root: &Root, depth: usize, budget: &Budget) -> Result<Node, SourceError> {
        // `Budget` is only read and written through atomics, so the worker thread may use it for the call: it is waited for.
        let budget_ptr = budget as *const Budget as usize;
        let root = root.clone();
        self.run(move |uia| {
            // SAFETY: the caller waits for this job, so the budget outlives it.
            let budget = unsafe { &*(budget_ptr as *const Budget) };
            let (element, hwnd) = match &root {
                Root::Window(window) => {
                    if window.pid == unsafe { GetCurrentProcessId() } {
                        return Err(SourceError::OwnWindow);
                    }
                    if blocked(window.pid) {
                        return Err(SourceError::Elevated);
                    }
                    let hwnd = hwnd_of(window.id);
                    (uia.window_element(hwnd)?, hwnd as isize)
                }
                Root::Handle(handle) => uia.element(*handle)?,
            };
            budget.take();
            Ok(uia.read(&element, hwnd, depth.max(1), budget))
        })
    }

    fn frame(&self, handle: u64) -> Result<Rect, SourceError> {
        self.run(move |uia| {
            let (element, _) = uia.element(handle)?;
            // SAFETY: a live element.
            let r = unsafe { element.CurrentBoundingRectangle() }.map_err(failure)?;
            Ok(Rect::new(r.left as f64, r.top as f64, (r.right - r.left) as f64, (r.bottom - r.top) as f64))
        })
    }

    fn press(&self, handle: u64, cancel: &Cancel) -> Result<String, SourceError> {
        // The check runs on the UI Automation thread, right before the call: the job may have waited behind a stuck one.
        let cancel = cancel.clone();
        self.run(move |uia| cancel.check().and_then(|()| uia.press(handle)))
    }

    fn set_value(&self, handle: u64, text: &str, cancel: &Cancel) -> Result<(), SourceError> {
        let text = text.to_string();
        let cancel = cancel.clone();
        self.run(move |uia| cancel.check().and_then(|()| uia.set_value(handle, &text)))
    }

    fn type_text(&self, handle: u64, text: &str, cancel: &Cancel) -> Result<Typed, SourceError> {
        let text = text.to_string();
        // The job gets its own handle on the flag, so nothing here borrows from the calling thread.
        let cancel = cancel.clone();
        self.run(move |uia| uia.type_text(handle, &text, &cancel))
    }

    fn focus(&self, handle: u64, cancel: &Cancel) -> Result<String, SourceError> {
        let cancel = cancel.clone();
        self.run(move |uia| cancel.check().and_then(|()| uia.focus(handle)))
    }

    fn bring_to_front(&self, window: &DesktopWindow) -> Result<(), SourceError> {
        let id = window.id;
        self.run(move |uia| uia.front(hwnd_of(id) as isize))
    }

    fn send_key(&self, stroke: &KeyStroke, cancel: &Cancel) -> Result<String, SourceError> {
        aware();
        cancel.check()?;
        input_allowed(None)?;
        let (mut vk, mut modifiers) = (keys::windows_vk(&stroke.key), stroke.modifiers);
        if vk.is_none() {
            if let Key::Char(c) = stroke.key {
                // Punctuation depends on the keyboard layout.
                // SAFETY: a documented call with one UTF-16 unit.
                let scanned = unsafe { VkKeyScanW(c as u16) };
                if scanned == -1 {
                    return Err(SourceError::failed(format!("This keyboard layout has no key for \"{c}\".")));
                }
                vk = Some((scanned & 0xFF) as u16);
                let state = (scanned >> 8) & 0xFF;
                modifiers.shift |= state & 1 != 0;
                modifiers.ctrl |= state & 2 != 0;
                modifiers.alt |= state & 4 != 0;
            }
        }
        let vk = vk.ok_or_else(|| SourceError::failed("That key has no code."))?;
        let extended = if is_extended(&stroke.key) { KEYEVENTF_EXTENDEDKEY } else { 0 };
        let mut events = Vec::new();
        let held = modifier_keys(&modifiers);
        for m in &held {
            events.push(key_input(*m, 0, 0));
        }
        events.push(key_input(vk, 0, extended));
        events.push(key_input(vk, 0, extended | KEYEVENTF_KEYUP));
        for m in held.iter().rev() {
            events.push(key_input(*m, 0, KEYEVENTF_KEYUP));
        }
        // One call, so a key that goes down goes up, and the check is the last thing before it.
        cancel.check()?;
        send(&events)?;
        Ok("sent".into())
    }

    fn send_mouse(&self, point: Point, kind: &MouseKind, cancel: &Cancel) -> Result<String, SourceError> {
        aware();
        cancel.check()?;
        let target_pid = self.window_at(point);
        if target_pid == Some(unsafe { GetCurrentProcessId() }) {
            return Err(SourceError::OwnWindow);
        }
        if let Some(pid) = target_pid {
            if blocked(pid) {
                return Err(SourceError::Elevated);
            }
        }
        if foreground().is_none() {
            return Err(SourceError::SecureDesktop);
        }
        // SAFETY: documented calls with out pointers and metrics ids.
        let (vx, vy, vw, vh) = unsafe { (GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN), GetSystemMetrics(SM_CXVIRTUALSCREEN), GetSystemMetrics(SM_CYVIRTUALSCREEN)) };
        if vw <= 1 || vh <= 1 {
            return Err(SourceError::failed("Windows reports no screen. This session may have no desktop."));
        }
        let absolute = |x: f64, y: f64| (((x.round() as i64 - vx as i64) * 65_535 / (vw as i64 - 1)) as i32, ((y.round() as i64 - vy as i64) * 65_535 / (vh as i64 - 1)) as i32);
        let (ax, ay) = absolute(point.x, point.y);
        let mut original = POINT { x: 0, y: 0 };
        // SAFETY: `original` is a valid out pointer.
        let have_original = unsafe { GetCursorPos(&mut original) } != 0;
        let moved = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
        send(&[mouse_input(ax, ay, 0, moved)])?;
        std::thread::sleep(Duration::from_millis(40));
        // Checked before the button goes down. A click goes in one `SendInput` call, so its button-up always follows its button-down.
        let result = if cancel.is_set() {
            Err(SourceError::Cancelled)
        } else {
            match kind {
            MouseKind::Click { button, count, modifiers } => {
                let (down, up) = match button {
                    MouseButton::Left => (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP),
                    MouseButton::Right => (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP),
                };
                let held = modifier_keys(modifiers);
                let mut events: Vec<INPUT> = held.iter().map(|m| key_input(*m, 0, 0)).collect();
                for _ in 0..*count {
                    events.push(mouse_input(0, 0, 0, down));
                    events.push(mouse_input(0, 0, 0, up));
                }
                events.extend(held.iter().rev().map(|m| key_input(*m, 0, KEYEVENTF_KEYUP)));
                send(&events)
            }
            MouseKind::Scroll { direction, lines } => {
                let amount = (*lines as i32) * 120;
                let (flag, data) = match direction {
                    Direction::Up => (MOUSEEVENTF_WHEEL, amount),
                    Direction::Down => (MOUSEEVENTF_WHEEL, -amount),
                    Direction::Right => (MOUSEEVENTF_HWHEEL, amount),
                    Direction::Left => (MOUSEEVENTF_HWHEEL, -amount),
                };
                send(&[mouse_input(0, 0, data as u32, flag)])
            }
            }
        };
        std::thread::sleep(Duration::from_millis(40));
        if have_original {
            // SAFETY: a documented call.
            unsafe { SetCursorPos(original.x, original.y) };
        }
        result.map(|()| "sent".into())
    }

    fn open_app(&self, name: &str) -> Result<String, SourceError> {
        let name = launch::app_name(name).map_err(SourceError::failed)?;
        run_powershell(launch::OPEN_APP_SCRIPT, &[(launch::APP_VAR, &name)]).map_err(|_| SourceError::failed(format!("No app named {name} could be opened on this computer.")))?;
        Ok(format!("Opened {name}."))
    }

    fn open_url(&self, url: &str, browser: Option<&str>) -> Result<String, SourceError> {
        let url = url.trim();
        if !launch::address_ok(url) {
            return Err(SourceError::failed("That is not a web address."));
        }
        match browser {
            Some(browser) => {
                let browser = launch::browser_name(browser).map_err(SourceError::failed)?;
                run_powershell(launch::OPEN_URL_IN_SCRIPT, &[(launch::BROWSER_VAR, &browser), (launch::URL_VAR, url)])
                    .map_err(|_| SourceError::failed("Windows could not open the address in that browser."))?;
            }
            None => {
                run_powershell(launch::OPEN_URL_SCRIPT, &[(launch::URL_VAR, url)]).map_err(|_| SourceError::failed("Windows could not open the address."))?;
            }
        }
        Ok("Opened the address.".to_string())
    }

    fn displays(&self) -> Vec<Rect> {
        input::displays().iter().map(|d| Rect::new(d.frame_px.x, d.frame_px.y, d.frame_px.width, d.frame_px.height)).collect()
    }

    fn bundle_id(&self, pid: u32) -> String {
        history::bundle_id(pid).unwrap_or_default()
    }

    fn window_url(&self, window: &DesktopWindow) -> Option<String> {
        let budget = Budget::new(history::ELEMENTS, history::TIME);
        let tree = self.tree(&Root::Window(window.clone()), history::DEPTH, &budget).ok()?;
        self.release(&history::handles(&tree));
        ironpet_shell_core::uia_screen::page_address(&tree)
    }

    fn focused_secure(&self) -> bool {
        self.run(|uia| Ok(uia.focused_secure())).unwrap_or(false)
    }

    fn picture_permission(&self) -> ScreenPermission {
        // Windows has no setting for pictures of the screen.
        ScreenPermission::Allowed
    }

    fn capture(&self, target: &ShotTarget, _nominal: bool) -> Result<Shot, SourceError> {
        let window = match target {
            ShotTarget::Window { app, title } => {
                let wanted_app = app.as_ref().map(|a| a.to_lowercase());
                let wanted_title = title.as_ref().map(|t| t.to_lowercase());
                let found = self.windows()?.into_iter().find(|w| {
                    wanted_app.as_ref().is_none_or(|a| w.app.to_lowercase().contains(a)) && wanted_title.as_ref().is_none_or(|t| w.title.to_lowercase().contains(t))
                });
                Some(hwnd_of(found.ok_or_else(|| SourceError::failed("No window matches."))?.id))
            }
            _ => None,
        };
        picture::shot(target, window)
    }

    fn move_pointer(&self, point: Point, cancel: &Cancel) -> Result<String, SourceError> {
        input::move_pointer(point, cancel)
    }

    fn restore_pointer(&self) {
        input::restore_pointer();
    }

    fn drag(&self, path: &[Point], cancel: &Cancel) -> Result<String, SourceError> {
        input::drag_along(path, cancel)
    }

    fn system_key(&self, key: SystemKey, count: u32, cancel: &Cancel) -> Result<String, SourceError> {
        cancel.check()?;
        input::press_system_key(key.name(), count)
    }

    fn output_volume(&self) -> Option<(f64, bool)> {
        self.run(|_| Ok(audio::output_volume())).ok().flatten()
    }

    fn show_menu(&self, handle: u64, cancel: &Cancel) -> Result<String, SourceError> {
        let cancel = cancel.clone();
        self.run(move |uia| uia.show_menu(handle, &cancel))
    }

    fn menu_bar(&self) -> Result<Vec<MenuBarEntry>, SourceError> {
        let hwnd = foreground().ok_or(SourceError::SecureDesktop)?;
        let pid = pid_of_window(hwnd);
        if pid == unsafe { GetCurrentProcessId() } {
            return Ok(Vec::new());
        }
        if blocked(pid) {
            return Err(SourceError::Elevated);
        }
        let app = app_name(hwnd);
        let window = hwnd as usize as u64;
        self.run(move |uia| uia.list_menu_bar(hwnd_of(window), app, pid))
    }

    fn open_menu_bar_item(&self, index: usize, depth: usize, budget: &Budget, cancel: &Cancel) -> Result<OpenedMenu, SourceError> {
        let budget_ptr = budget as *const Budget as usize;
        let cancel = cancel.clone();
        self.run(move |uia| {
            // SAFETY: the caller waits for this job, so the budget outlives it.
            let budget = unsafe { &*(budget_ptr as *const Budget) };
            uia.open_menu_item(index, depth, budget, &cancel)
        })
    }

    fn close_menu(&self, cancel: &Cancel) {
        let cancel = cancel.clone();
        let _ = self.run(move |uia| {
            uia.close_open_menu(&cancel);
            Ok(())
        });
    }

    fn element_at(&self, point: Point) -> Result<Option<(u32, Node)>, SourceError> {
        self.run(move |uia| uia.element_at(point))
    }

    fn release(&self, handles: &[u64]) {
        let handles = handles.to_vec();
        let job: Job = Box::new(move |uia| {
            if let Some(uia) = uia {
                for handle in handles {
                    uia.elements.remove(&handle);
                }
            }
        });
        let _ = self.jobs.lock().unwrap_or_else(|e| e.into_inner()).send(job);
    }
}

/// The displays with their scale, for the helper's windows to place themselves. The primary one is first.
pub(crate) fn displays() -> Vec<ironpet_shell_core::desktop_coords::Display> {
    input::displays()
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironpet_shell_core::device_tools::desktop::{Budget, Root};

    /// UI Automation starts on its worker thread, builds its cache requests and reads the desktop root, whatever the session.
    #[test]
    #[ignore = "reads the desktop root of the session the test runs in"]
    fn the_worker_starts_ui_automation_and_reads_the_desktop_root() {
        let source = WindowsDesktop::new();
        let tree = source
            .run(|uia| {
                // SAFETY: a documented call on the root of this session's tree.
                let root = unsafe { uia.automation.GetRootElementBuildCache(&uia.cache) }.map_err(failure)?;
                let node = uia.read(&root, 0, 2, &Budget::new(50, Duration::from_secs(5)));
                Ok((node.role, node.children.len(), node.child_count))
            })
            .expect("UI Automation starts and reads its root");
        println!("desktop root: {} with {} children read of {}", tree.0, tree.1, tree.2);
    }

    /// Opens a WinForms form of its own with PowerShell, reads it, presses its button, types into its box and closes it. It needs a logged-in
    /// desktop session: UI Automation has nothing to read without one. Only the window this test opened is touched.
    #[test]
    #[ignore = "needs a logged-in desktop session, see the module comment"]
    fn the_real_source_reads_presses_and_types_in_a_form_the_test_opened() {
        let title = format!("ironpet-desktop-test-{}", std::process::id());
        let script = format!(
            "Add-Type -AssemblyName System.Windows.Forms; \
             $f = New-Object System.Windows.Forms.Form; $f.Text = '{title}'; $f.Width = 420; $f.Height = 240; $f.TopMost = $true; \
             $l = New-Object System.Windows.Forms.Label; $l.Text = 'idle'; $l.Left = 10; $l.Top = 10; $f.Controls.Add($l); \
             $b = New-Object System.Windows.Forms.Button; $b.Text = 'Press me'; $b.Left = 10; $b.Top = 40; $b.Add_Click({{ $l.Text = 'pressed' }}); $f.Controls.Add($b); \
             $t = New-Object System.Windows.Forms.TextBox; $t.Left = 10; $t.Top = 80; $t.Width = 200; $f.Controls.Add($t); \
             $p = New-Object System.Windows.Forms.TextBox; $p.Left = 10; $p.Top = 110; $p.Width = 200; $p.UseSystemPasswordChar = $true; $p.Text = 'hunter2'; $f.Controls.Add($p); \
             $k = New-Object System.Windows.Forms.Timer; $k.Interval = 40000; $k.Add_Tick({{ $f.Close() }}); $k.Start(); \
             $f.Add_Shown({{ $f.Activate() }}); [System.Windows.Forms.Application]::Run($f)"
        );
        let mut child = std::process::Command::new("powershell").args(["-NoProfile", "-STA", "-Command", &script]).spawn().expect("PowerShell starts");
        let source = WindowsDesktop::new();
        let mut window = None;
        for _ in 0..40 {
            window = source.windows().ok().and_then(|all| all.into_iter().find(|w| w.title == title));
            if window.is_some() {
                break;
            }
            std::thread::sleep(Duration::from_millis(250));
        }
        let Some(window) = window else {
            let _ = child.kill();
            panic!("the test form never appeared in the window list: this session has no desktop");
        };
        let walk = |depth: usize| source.tree(&Root::Window(window.clone()), depth, &Budget::new(500, Duration::from_secs(10)));
        let tree = walk(6).expect("the form's tree reads");
        fn find<'a>(node: &'a Node, role: &str, name: &str) -> Option<&'a Node> {
            if node.role == role && node.name.as_deref() == Some(name) {
                return Some(node);
            }
            node.children.iter().find_map(|c| find(c, role, name))
        }
        fn first<'a>(node: &'a Node, role: &str, secure: bool) -> Option<&'a Node> {
            if node.role == role && node.secure == secure {
                return Some(node);
            }
            node.children.iter().find_map(|c| first(c, role, secure))
        }
        let button = find(&tree, "Button", "Press me").expect("the button is in the outline");
        let plain = first(&tree, "Edit", false).expect("the text box is in the outline");
        let password = first(&tree, "Edit", true).expect("the password box is in the outline");
        assert!(password.value.is_none(), "a password box shows no value");
        println!("outline has {} nodes, button handle {}", tree.children.len(), button.handle);
        source.bring_to_front(&window).expect("the form comes to the front");
        assert_eq!(source.frontmost_pid(), Some(window.pid));
        source.press(button.handle, &Cancel::new()).expect("the button presses");
        let typed = source.type_text(plain.handle, "hello", &Cancel::new()).expect("the box takes text");
        println!("typed with {:?}, after {:?}", typed.method, typed.after);
        assert!(typed.after.as_deref().is_some_and(|a| a.contains("hello")));
        let after = walk(6).unwrap();
        assert!(find(&after, "Text", "pressed").is_some(), "the label says the button was pressed");
        let _ = child.kill();
    }
}
