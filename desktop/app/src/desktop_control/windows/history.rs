//! The Windows reader of screen history. It reads the window in front through the UI Automation worker the desktop tools use, with a
//! budget of 5000 elements and 1.5 s, and only when the scheduler asks for a capture. The per-second questions (which app is in front,
//! its title, how long ago the last input was, whether the session is locked) are plain Win32 calls that walk no tree.
//!
//! - The app id is the lowercase executable file name (`msedge.exe`) and its name is the product name from the file's version info.
//! - A password field comes back marked secure with no value. An administrator program that ironpet may not read comes back with no
//!   text, so Settings lists it as not readable.
//! - When a window gives no text and the server's Screen capture setting allows reading pictures, one picture of that window is taken
//!   with `PrintWindow` and read by `Windows.Media.Ocr`. The picture lives in memory for the call and is never written. A browser, a
//!   private window and a window with a password field are never read this way.
//! - The input age is `GetLastInputInfo`, which is one age for the keyboard and the pointer together, and reads no key.

use std::collections::HashMap;
use std::ptr::null_mut;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use ironpet_shell_core::device_tools::desktop::{Budget, DesktopSource, DesktopWindow, Node, Root};
use ironpet_shell_core::screen_history::privacy::Privacy;
use ironpet_shell_core::screen_history::{text, FrontApp, InputAges, ScreenNode, ScreenSource, WindowRead};
use ironpet_shell_core::uia_screen;
use windows_sys::Win32::Foundation::{CloseHandle, HWND};
use windows_sys::Win32::Storage::FileSystem::{GetFileVersionInfoSizeW, GetFileVersionInfoW, VerQueryValueW};
use windows_sys::Win32::System::Power::{GetSystemPowerStatus, SYSTEM_POWER_STATUS};
use windows_sys::Win32::System::StationsAndDesktops::{CloseDesktop, OpenInputDesktop, DESKTOP_SWITCHDESKTOP};
use windows_sys::Win32::System::SystemInformation::GetTickCount;
use windows_sys::Win32::System::Threading::{GetCurrentProcessId, OpenProcess, QueryFullProcessImageNameW, PROCESS_QUERY_LIMITED_INFORMATION};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{GetLastInputInfo, LASTINPUTINFO};
use windows_sys::Win32::UI::WindowsAndMessaging::{GetForegroundWindow, GetWindowTextW};

use super::{frame_of_window, pid_of_window, WindowsDesktop};
use crate::screen_capture::aware;

/// How deep one window is read, and how much.
pub(super) const DEPTH: usize = 40;
pub(super) const ELEMENTS: usize = 5000;
pub(super) const TIME: Duration = Duration::from_millis(1500);

pub struct WindowsScreenSource {
    desktop: Arc<WindowsDesktop>,
    /// The server's Screen capture setting "read images": the picture fallback.
    ocr: AtomicBool,
    /// The front app of the last pass, by process id, so the process is asked about once per app and not once per second.
    front: Mutex<Option<(u32, FrontApp)>>,
    /// Product names by executable path.
    products: Mutex<HashMap<String, String>>,
}

impl WindowsScreenSource {
    pub fn new() -> Self {
        Self { desktop: Arc::new(WindowsDesktop::new()), ocr: AtomicBool::new(false), front: Mutex::new(None), products: Mutex::new(HashMap::new()) }
    }

    /// The window in front, unless it is ironpet's own or there is none (the secure desktop has none).
    fn front_window() -> Option<(HWND, u32)> {
        // SAFETY: a documented call with no arguments.
        let hwnd = unsafe { GetForegroundWindow() };
        if hwnd.is_null() {
            return None;
        }
        let pid = pid_of_window(hwnd);
        // SAFETY: a documented call with no arguments.
        (pid != 0 && pid != unsafe { GetCurrentProcessId() }).then_some((hwnd, pid))
    }

    fn app_of(&self, pid: u32) -> Option<FrontApp> {
        {
            let cache = self.front.lock().unwrap_or_else(|e| e.into_inner());
            if let Some((cached, app)) = cache.as_ref() {
                if *cached == pid {
                    return Some(app.clone());
                }
            }
        }
        let path = process_path(pid)?;
        let file = path.rsplit(['\\', '/']).next().unwrap_or(&path).to_string();
        let id = file.to_lowercase();
        let name = {
            let mut products = self.products.lock().unwrap_or_else(|e| e.into_inner());
            products.entry(path.clone()).or_insert_with(|| file_description(&path).unwrap_or_else(|| id.strip_suffix(".exe").unwrap_or(&id).to_string())).clone()
        };
        let app = FrontApp { bundle_id: id, name };
        *self.front.lock().unwrap_or_else(|e| e.into_inner()) = Some((pid, app.clone()));
        Some(app)
    }
}

impl Default for WindowsScreenSource {
    fn default() -> Self {
        Self::new()
    }
}

/// The id the privacy lists know a program by: its file name, lowercase, with the `.exe`.
pub(super) fn bundle_id(pid: u32) -> Option<String> {
    let path = process_path(pid)?;
    Some(path.rsplit(['\\', '/']).next().unwrap_or(&path).to_lowercase())
}

fn process_path(pid: u32) -> Option<String> {
    // SAFETY: a documented call. A process that cannot be opened gives a null handle.
    let process = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if process.is_null() {
        return None;
    }
    let mut buffer = [0u16; 1040];
    let mut length = buffer.len() as u32;
    // SAFETY: `buffer` holds `length` units.
    let ok = unsafe { QueryFullProcessImageNameW(process, 0, buffer.as_mut_ptr(), &mut length) };
    // SAFETY: the handle was opened above.
    unsafe { CloseHandle(process) };
    (ok != 0).then(|| String::from_utf16_lossy(&buffer[..length as usize]))
}

fn wide(text: &str) -> Vec<u16> {
    text.encode_utf16().chain([0]).collect()
}

/// The product name of an executable (`FileDescription` of its version info), such as "Microsoft Edge".
fn file_description(path: &str) -> Option<String> {
    let path = wide(path);
    // SAFETY: documented calls on a NUL-terminated path and a buffer of the size the first call gave.
    unsafe {
        let size = GetFileVersionInfoSizeW(path.as_ptr(), null_mut());
        if size == 0 {
            return None;
        }
        let mut data = vec![0u8; size as usize];
        if GetFileVersionInfoW(path.as_ptr(), 0, size, data.as_mut_ptr().cast()) == 0 {
            return None;
        }
        let mut pointer: *mut core::ffi::c_void = null_mut();
        let mut length = 0u32;
        if VerQueryValueW(data.as_ptr().cast(), wide("\\VarFileInfo\\Translation").as_ptr(), &mut pointer, &mut length) == 0 || length < 4 || pointer.is_null() {
            return None;
        }
        let pair = std::slice::from_raw_parts(pointer as *const u16, 2);
        let key = wide(&format!("\\StringFileInfo\\{:04x}{:04x}\\FileDescription", pair[0], pair[1]));
        if VerQueryValueW(data.as_ptr().cast(), key.as_ptr(), &mut pointer, &mut length) == 0 || length == 0 || pointer.is_null() {
            return None;
        }
        let units = std::slice::from_raw_parts(pointer as *const u16, length as usize);
        let text = String::from_utf16_lossy(units);
        let text = text.trim_end_matches('\0').trim().to_string();
        (!text.is_empty()).then_some(text)
    }
}

fn window_title(hwnd: HWND) -> String {
    let mut title = [0u16; 512];
    // SAFETY: `title` holds 512 units.
    let length = unsafe { GetWindowTextW(hwnd, title.as_mut_ptr(), title.len() as i32) };
    if length > 0 {
        String::from_utf16_lossy(&title[..length as usize])
    } else {
        String::new()
    }
}

fn has_secure_field(node: &Node) -> bool {
    node.secure || node.children.iter().any(has_secure_field)
}

pub(super) fn handles(node: &Node) -> Vec<u64> {
    let mut out = vec![node.handle];
    for child in &node.children {
        out.extend(handles(child));
    }
    out
}

impl ScreenSource for WindowsScreenSource {
    fn trusted(&self) -> bool {
        // Windows asks for no permission for UI Automation.
        true
    }

    fn set_options(&self, ocr: bool) {
        self.ocr.store(ocr, Ordering::SeqCst);
    }

    fn locked(&self) -> bool {
        // The lock screen and the sign-in screen run on a desktop that a normal program cannot open.
        // SAFETY: a documented call. The desktop handle is closed below.
        let desktop = unsafe { OpenInputDesktop(0, 0, DESKTOP_SWITCHDESKTOP) };
        if desktop.is_null() {
            return true;
        }
        // SAFETY: the handle was opened above.
        unsafe { CloseDesktop(desktop) };
        false
    }

    fn frontmost(&self) -> Option<FrontApp> {
        let (_, pid) = Self::front_window()?;
        self.app_of(pid)
    }

    fn front_title(&self) -> Option<String> {
        let (hwnd, _) = Self::front_window()?;
        Some(window_title(hwnd))
    }

    fn input_ages(&self) -> InputAges {
        let mut info = LASTINPUTINFO { cbSize: std::mem::size_of::<LASTINPUTINFO>() as u32, dwTime: 0 };
        // SAFETY: `info` is valid for the call, and the tick count is a plain query.
        let (ok, now) = unsafe { (GetLastInputInfo(&mut info), GetTickCount()) };
        if ok == 0 {
            return InputAges::default();
        }
        // One age for the keyboard and the pointer together. It reads no key.
        InputAges { key: Some(now.wrapping_sub(info.dwTime) as f64 / 1000.0), scroll: None, click: None }
    }

    fn read_focused_window(&self, app: &FrontApp) -> Option<WindowRead> {
        aware();
        let (hwnd, pid) = Self::front_window()?;
        if self.app_of(pid).as_ref() != Some(app) {
            // Another app came to the front since the pass began.
            return None;
        }
        let title = window_title(hwnd);
        let window = DesktopWindow { app: app.name.clone(), title: title.clone(), id: hwnd as usize as u64, pid, focused: true, frame: frame_of_window(hwnd), ..Default::default() };
        let budget = Budget::new(ELEMENTS, TIME);
        let tree = match self.desktop.tree(&Root::Window(window), DEPTH, &budget) {
            Ok(tree) => tree,
            // A program that runs as administrator, or one that does not answer: the window is listed as not readable.
            Err(_) => return Some(WindowRead { app: app.clone(), title: Some(title), url: None, root: ScreenNode::new("Window") }),
        };
        self.desktop.release(&handles(&tree));
        let url = uia_screen::page_address(&tree);
        let mut root = uia_screen::to_screen_node(&tree);
        if text::read(&root).lines.is_empty() && self.ocr.load(Ordering::SeqCst) && !has_secure_field(&tree) && may_read_picture(&app.bundle_id, &title) {
            if let Some(lines) = picture_lines(hwnd) {
                root = ScreenNode::new("Window").with_children(lines.iter().map(|l| ScreenNode::with_value("StaticText", l)).collect());
            }
        }
        Some(WindowRead { app: app.clone(), title: Some(title), url, root })
    }
}

/// A browser is never read from a picture (its address and private state are in the tree, not the picture), and neither is a private
/// window.
pub(super) fn may_read_picture(app_id: &str, title: &str) -> bool {
    use ironpet_shell_core::screen_history::privacy::BROWSERS;
    !BROWSERS.contains(&app_id.to_lowercase().as_str()) && !Privacy::is_private_window(app_id, Some(title))
}

/// One picture of the window, read to lines of text and dropped. `None` when the picture or the engine fails.
pub(super) fn picture_lines(hwnd: HWND) -> Option<Vec<String>> {
    let image = crate::screen_capture::print_window(hwnd).ok()?;
    ocr_lines(&image)
}

fn ocr_lines(image: &image::RgbaImage) -> Option<Vec<String>> {
    use windows::Graphics::Imaging::{BitmapPixelFormat, SoftwareBitmap};
    use windows::Media::Ocr::OcrEngine;
    use windows::Storage::Streams::DataWriter;
    use windows::Win32::System::Com::{CoInitializeEx, COINIT_MULTITHREADED};

    // SAFETY: COM starts once for this thread. It was started already when the call says so, which is fine.
    unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
    }
    let engine = OcrEngine::TryCreateFromUserProfileLanguages().ok()?;
    let limit = OcrEngine::MaxImageDimension().ok()?;
    let scaled;
    let image = if image.width() > limit || image.height() > limit {
        let factor = limit as f32 / image.width().max(image.height()) as f32;
        scaled = image::imageops::resize(image, ((image.width() as f32 * factor) as u32).max(1), ((image.height() as f32 * factor) as u32).max(1), image::imageops::FilterType::Triangle);
        &scaled
    } else {
        image
    };
    let bgra: Vec<u8> = image.pixels().flat_map(|p| [p[2], p[1], p[0], p[3]]).collect();
    let writer = DataWriter::new().ok()?;
    writer.WriteBytes(&bgra).ok()?;
    let buffer = writer.DetachBuffer().ok()?;
    let bitmap = SoftwareBitmap::CreateCopyFromBuffer(&buffer, BitmapPixelFormat::Bgra8, image.width() as i32, image.height() as i32).ok()?;
    let result = engine.RecognizeAsync(&bitmap).ok()?.join().ok()?;
    let lines = result.Lines().ok()?;
    Some(lines.into_iter().filter_map(|line| line.Text().ok()).map(|t| t.to_string()).filter(|t| !t.trim().is_empty()).collect())
}

/// `(on battery, battery saver)`.
pub fn power_state() -> (bool, bool) {
    // SAFETY: an all-zero struct is valid and the call fills it.
    let mut status: SYSTEM_POWER_STATUS = unsafe { std::mem::zeroed() };
    // SAFETY: `status` is valid for the call.
    if unsafe { GetSystemPowerStatus(&mut status) } == 0 {
        return (false, false);
    }
    // ACLineStatus: 0 offline (on battery), 1 online, 255 unknown. SystemStatusFlag bit 0 is battery saver.
    (status.ACLineStatus == 0, status.SystemStatusFlag & 1 != 0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_picture_is_read_only_for_an_app_that_is_not_a_browser_or_a_private_window() {
        assert!(may_read_picture("paint.exe", "Untitled - Paint"));
        assert!(!may_read_picture("msedge.exe", "Trip"));
        assert!(!may_read_picture("my-browser.exe", "Shopping - InPrivate"), "a private window is never read from a picture");
    }

    #[test]
    fn a_secure_field_anywhere_in_the_tree_is_found() {
        let secret = Node { secure: true, ..Node::default() };
        let tree = Node { children: vec![Node { children: vec![secret], ..Node::default() }], ..Node::default() };
        assert!(has_secure_field(&tree));
        assert!(!has_secure_field(&Node::default()));
    }

    /// Opens a WinForms form of its own with made-up text and a password box, makes it the window in front, and reads it through
    /// the real source. It needs a logged-in desktop session, so it runs on the Windows CI machine and not on a build server.
    #[test]
    #[ignore = "needs a logged-in desktop session, see the module comment"]
    fn the_real_source_reads_a_form_the_test_opened_and_never_its_password() {
        let title = format!("ironpet-history-test-{}", std::process::id());
        let script = format!(
            "Add-Type -AssemblyName System.Windows.Forms; \
             $f = New-Object System.Windows.Forms.Form; $f.Text = '{title}'; $f.Width = 420; $f.Height = 240; $f.TopMost = $true; \
             $l = New-Object System.Windows.Forms.Label; $l.Text = 'Hotel Aurora 184 EUR per night'; $l.AutoSize = $true; $l.Left = 10; $l.Top = 10; $f.Controls.Add($l); \
             $p = New-Object System.Windows.Forms.TextBox; $p.Left = 10; $p.Top = 110; $p.Width = 200; $p.UseSystemPasswordChar = $true; $p.Text = 'made-up-secret'; $f.Controls.Add($p); \
             $k = New-Object System.Windows.Forms.Timer; $k.Interval = 40000; $k.Add_Tick({{ $f.Close() }}); $k.Start(); \
             $f.Add_Shown({{ $f.Activate() }}); [System.Windows.Forms.Application]::Run($f)"
        );
        let mut child = std::process::Command::new("powershell").args(["-NoProfile", "-STA", "-Command", &script]).spawn().expect("PowerShell starts");
        let source = WindowsScreenSource::new();
        let mut read = None;
        for _ in 0..40 {
            std::thread::sleep(Duration::from_millis(250));
            if source.front_title().as_deref() == Some(title.as_str()) {
                if let Some(app) = source.frontmost() {
                    read = source.read_focused_window(&app).map(|r| (app, r));
                    break;
                }
            }
        }
        let _ = child.kill();
        let _ = child.wait();
        let (app, read) = read.expect("the test form came to the front and was read");
        assert_eq!(app.bundle_id, "powershell.exe");
        assert_eq!(read.title.as_deref(), Some(title.as_str()));
        let words = text::read(&read.root);
        assert!(words.lines.iter().any(|l| l == "Hotel Aurora 184 EUR per night"), "{:?}", words.lines);
        assert!(!format!("{read:?}").contains("made-up-secret"), "a password box is never read");
        assert!(source.input_ages().key.is_some());
        assert!(!source.locked());
    }
}
