//! Windows: GDI. A display is a `BitBlt` of its rectangle from the screen, a window is `PrintWindow` with `PW_RENDERFULLCONTENT`, which
//! asks the window to draw itself, so a window that other windows cover is still whole. A session with no desktop (a service, an ssh
//! login) gives an error from GDI, which the result carries.

use std::ffi::c_void;
use std::mem::{size_of, zeroed};
use std::ptr::{null, null_mut};

use image::RgbaImage;
use ironpet_shell_core::device_tools::screen::{DisplayInfo, ScreenPermission, ScreenSource, Support, WindowInfo};
use windows_sys::core::BOOL;
use windows_sys::Win32::Foundation::{CloseHandle, HWND, LPARAM, RECT, TRUE};
use windows_sys::Win32::Graphics::Dwm::{DwmGetWindowAttribute, DWMWA_CLOAKED};
use windows_sys::Win32::Graphics::Gdi::{
    BitBlt, CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, EnumDisplayMonitors, GetDC, GetMonitorInfoW, ReleaseDC, SelectObject, BITMAPINFO,
    BITMAPINFOHEADER, BI_RGB, CAPTUREBLT, DIB_RGB_COLORS, HDC, HMONITOR, MONITORINFO, SRCCOPY,
};
use windows_sys::Win32::Storage::Xps::{PrintWindow, PRINT_WINDOW_FLAGS};
use windows_sys::Win32::System::Threading::{OpenProcess, QueryFullProcessImageNameW, PROCESS_QUERY_LIMITED_INFORMATION};
use windows_sys::Win32::UI::HiDpi::{SetThreadDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    EnumWindows, GetWindowLongW, GetWindowRect, GetWindowTextW, GetWindowThreadProcessId, IsIconic, IsWindowVisible, GWL_EXSTYLE, MONITORINFOF_PRIMARY, WS_EX_TOOLWINDOW,
};

/// `PW_RENDERFULLCONTENT`: draws what DWM shows, including a hardware-accelerated window.
const PW_RENDERFULLCONTENT: PRINT_WINDOW_FLAGS = 2;

pub struct WindowsScreen;

/// This thread reads true pixel coordinates, not the scaled ones of a program that is not DPI aware.
pub(crate) fn aware() {
    // SAFETY: a documented call on the calling thread.
    unsafe { SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
}

/// The rectangles of the displays, the primary one first.
fn monitors() -> Vec<RECT> {
    unsafe extern "system" fn each(monitor: HMONITOR, _: HDC, _: *mut RECT, data: LPARAM) -> BOOL {
        // SAFETY: `data` is the `Vec` that `monitors` passes, alive for the whole enumeration.
        let found = unsafe { &mut *(data as *mut Vec<(bool, RECT)>) };
        // SAFETY: an all-zero MONITORINFO with its size set is what the call expects.
        let mut info: MONITORINFO = unsafe { zeroed() };
        info.cbSize = size_of::<MONITORINFO>() as u32;
        // SAFETY: `info` is valid for the call.
        if unsafe { GetMonitorInfoW(monitor, &mut info) } != 0 {
            found.push((info.dwFlags & MONITORINFOF_PRIMARY != 0, info.rcMonitor));
        }
        TRUE
    }
    aware();
    let mut found: Vec<(bool, RECT)> = Vec::new();
    // SAFETY: the callback only reads `found`, which outlives the call.
    unsafe { EnumDisplayMonitors(null_mut(), null(), Some(each), &mut found as *mut _ as LPARAM) };
    found.sort_by_key(|(primary, _)| !*primary);
    found.into_iter().map(|(_, rect)| rect).collect()
}

/// A picture of display `index` of the screen tool's list (the primary one first), as the screen tool takes it. `BitBlt` from the screen
/// does not include a window that has `WDA_EXCLUDEFROMCAPTURE`, so the helper's own windows are not in it.
pub(crate) fn capture_display_image(index: usize) -> Result<RgbaImage, String> {
    WindowsScreen.capture_display(index)
}

/// The position in the screen tool's display list of the display that holds most of the window.
pub(crate) fn display_index_of_window(hwnd: HWND) -> Option<usize> {
    aware();
    // SAFETY: an all-zero RECT is valid and the call fills it.
    let mut rect: RECT = unsafe { zeroed() };
    // SAFETY: `rect` is valid for the call.
    if unsafe { GetWindowRect(hwnd, &mut rect) } == 0 {
        return None;
    }
    let (cx, cy) = ((rect.left + rect.right) / 2, (rect.top + rect.bottom) / 2);
    let all = monitors();
    all.iter()
        .position(|m| cx >= m.left && cx < m.right && cy >= m.top && cy < m.bottom)
        .or_else(|| (!all.is_empty()).then_some(0))
}

/// A memory bitmap of `width` x `height` with its pixels, as blue, green, red, unused.
struct Canvas {
    dc: HDC,
    bitmap: *mut c_void,
    old: *mut c_void,
    bits: *mut c_void,
    width: i32,
    height: i32,
}

impl Canvas {
    fn new(screen: HDC, width: i32, height: i32) -> Result<Self, String> {
        if width <= 0 || height <= 0 {
            return Err("the area to capture is empty".into());
        }
        // SAFETY: an all-zero BITMAPINFO with the header filled in describes a top-down 32-bit bitmap.
        let mut info: BITMAPINFO = unsafe { zeroed() };
        info.bmiHeader = BITMAPINFOHEADER {
            biSize: size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: width,
            biHeight: -height,
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB,
            ..unsafe { zeroed() }
        };
        let mut bits: *mut c_void = null_mut();
        // SAFETY: `info` and `bits` are valid for the call.
        let bitmap = unsafe { CreateDIBSection(screen, &info, DIB_RGB_COLORS, &mut bits, null_mut(), 0) };
        if bitmap.is_null() || bits.is_null() {
            return Err("Windows could not make a bitmap for the picture".into());
        }
        // SAFETY: `screen` is a live device context.
        let dc = unsafe { CreateCompatibleDC(screen) };
        if dc.is_null() {
            // SAFETY: the bitmap was made above.
            unsafe { DeleteObject(bitmap) };
            return Err("Windows could not make a device context for the picture".into());
        }
        // SAFETY: both handles are live.
        let old = unsafe { SelectObject(dc, bitmap) };
        Ok(Self { dc, bitmap, old, bits, width, height })
    }

    fn into_image(self) -> Result<RgbaImage, String> {
        let (w, h) = (self.width as usize, self.height as usize);
        // SAFETY: the DIB section holds `w * h * 4` bytes that live as long as the bitmap, which `self` owns.
        let bytes = unsafe { std::slice::from_raw_parts(self.bits as *const u8, w * h * 4) };
        super::bgra_to_rgba(bytes, w, h, w * 4)
    }
}

impl Drop for Canvas {
    fn drop(&mut self) {
        // SAFETY: the handles were made in `new` and are released once.
        unsafe {
            SelectObject(self.dc, self.old);
            DeleteDC(self.dc);
            DeleteObject(self.bitmap);
        }
    }
}

/// The program's name for a window: the file name of its process without `.exe`, such as `chrome` or `Code`.
pub(crate) fn app_name(hwnd: HWND) -> String {
    let mut pid = 0u32;
    // SAFETY: `pid` is valid for the call.
    unsafe { GetWindowThreadProcessId(hwnd, &mut pid) };
    // SAFETY: a documented call. A process that cannot be opened (elevated) gives a null handle.
    let process = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if process.is_null() {
        return "unknown".into();
    }
    let mut buffer = [0u16; 520];
    let mut length = buffer.len() as u32;
    // SAFETY: `buffer` holds `length` units.
    let ok = unsafe { QueryFullProcessImageNameW(process, 0, buffer.as_mut_ptr(), &mut length) };
    // SAFETY: the handle was opened above.
    unsafe { CloseHandle(process) };
    if ok == 0 {
        return "unknown".into();
    }
    let path = String::from_utf16_lossy(&buffer[..length as usize]);
    let file = path.rsplit(['\\', '/']).next().unwrap_or(&path);
    file.strip_suffix(".exe").or_else(|| file.strip_suffix(".EXE")).unwrap_or(file).to_string()
}

pub(crate) fn cloaked(hwnd: HWND) -> bool {
    let mut value = 0u32;
    // SAFETY: `value` is a 4-byte out buffer, as DWMWA_CLOAKED needs.
    unsafe { DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED as u32, &mut value as *mut _ as *mut c_void, 4) == 0 && value != 0 }
}

impl ScreenSource for WindowsScreen {
    fn support(&self) -> Support {
        Support::Full
    }

    fn permission(&self) -> ScreenPermission {
        ScreenPermission::Unknown
    }

    fn request(&self) {}

    fn displays(&self) -> Result<Vec<DisplayInfo>, String> {
        let list = monitors();
        if list.is_empty() {
            return Err("Windows lists no display. This session may have no desktop.".into());
        }
        Ok(list.iter().map(|r| DisplayInfo { width: (r.right - r.left) as u32, height: (r.bottom - r.top) as u32 }).collect())
    }

    /// The visible windows with a title, in the order Windows gives them: the top of the stack first.
    fn windows(&self) -> Result<Vec<WindowInfo>, String> {
        unsafe extern "system" fn each(hwnd: HWND, data: LPARAM) -> BOOL {
            // SAFETY: `data` is the `Vec` that `windows` passes, alive for the whole enumeration.
            let found = unsafe { &mut *(data as *mut Vec<WindowInfo>) };
            // SAFETY: documented calls on a window handle.
            unsafe {
                if IsWindowVisible(hwnd) == 0 || IsIconic(hwnd) != 0 || cloaked(hwnd) || GetWindowLongW(hwnd, GWL_EXSTYLE) as u32 & WS_EX_TOOLWINDOW != 0 {
                    return TRUE;
                }
            }
            let mut title = [0u16; 512];
            // SAFETY: `title` holds 512 units.
            let length = unsafe { GetWindowTextW(hwnd, title.as_mut_ptr(), title.len() as i32) };
            if length > 0 {
                let title = String::from_utf16_lossy(&title[..length as usize]);
                found.push(WindowInfo { app: app_name(hwnd), title, id: hwnd as usize as u64 });
            }
            TRUE
        }
        aware();
        let mut found: Vec<WindowInfo> = Vec::new();
        // SAFETY: the callback only reads `found`, which outlives the call.
        if unsafe { EnumWindows(Some(each), &mut found as *mut _ as LPARAM) } == 0 {
            return Err("Windows did not list the windows. This session may have no desktop.".into());
        }
        Ok(found)
    }

    fn capture_display(&self, index: usize) -> Result<RgbaImage, String> {
        let rect = *monitors().get(index).ok_or_else(|| "that display is gone".to_string())?;
        let (width, height) = (rect.right - rect.left, rect.bottom - rect.top);
        // SAFETY: the null window is the whole screen. The context is released below.
        let screen = unsafe { GetDC(null_mut()) };
        if screen.is_null() {
            return Err("Windows gave no screen to read. This session may have no desktop.".into());
        }
        let result = Canvas::new(screen, width, height).and_then(|canvas| {
            // SAFETY: both contexts are live. CAPTUREBLT includes layered windows.
            let copied = unsafe { BitBlt(canvas.dc, 0, 0, width, height, screen, rect.left, rect.top, SRCCOPY | CAPTUREBLT) };
            if copied == 0 {
                return Err("Windows could not copy the screen. This session may have no desktop.".to_string());
            }
            canvas.into_image()
        });
        // SAFETY: `screen` came from GetDC above.
        unsafe { ReleaseDC(null_mut(), screen) };
        result
    }

    fn capture_window(&self, window: &WindowInfo) -> Result<RgbaImage, String> {
        print_window(window.id as usize as HWND)
    }
}

/// A picture of one window, drawn by the window itself. The screen history's picture fallback uses it too.
pub(crate) fn print_window(hwnd: HWND) -> Result<RgbaImage, String> {
    aware();
    // SAFETY: an all-zero RECT is valid and the call fills it.
    let mut rect: RECT = unsafe { zeroed() };
    // SAFETY: `rect` is valid for the call.
    if unsafe { GetWindowRect(hwnd, &mut rect) } == 0 {
        return Err("the window is gone".into());
    }
    let (width, height) = (rect.right - rect.left, rect.bottom - rect.top);
    // SAFETY: the null window is the whole screen, only used to make a compatible bitmap.
    let screen = unsafe { GetDC(null_mut()) };
    if screen.is_null() {
        return Err("Windows gave no screen to read. This session may have no desktop.".into());
    }
    let result = Canvas::new(screen, width, height).and_then(|canvas| {
        // SAFETY: both handles are live.
        if unsafe { PrintWindow(hwnd, canvas.dc, PW_RENDERFULLCONTENT) } == 0 {
            return Err("the window would not draw itself for the picture".to_string());
        }
        canvas.into_image()
    });
    // SAFETY: `screen` came from GetDC above.
    unsafe { ReleaseDC(null_mut(), screen) };
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Takes a picture of the primary display with the real source. It needs a logged-in desktop session.
    #[test]
    #[ignore = "needs a logged-in desktop session, see the module comment"]
    fn the_real_source_captures_the_primary_display_as_a_jpeg_that_decodes() {
        let source = WindowsScreen;
        let displays = source.displays().expect("a desktop session lists displays");
        assert!(!displays.is_empty());
        let image = source.capture_display(0).unwrap();
        assert!(image.width() > 0 && image.height() > 0);
        let sent = ironpet_shell_core::device_tools::screen::encode(&image).unwrap();
        assert!(sent.jpeg.len() <= ironpet_shell_core::device_tools::screen::MAX_JPEG_BYTES);
        let decoded = image::load_from_memory_with_format(&sent.jpeg, image::ImageFormat::Jpeg).unwrap();
        assert_eq!((decoded.width(), decoded.height()), (sent.width, sent.height));
        println!("primary display {}x{}, sent {}x{}, {} bytes", image.width(), image.height(), sent.width, sent.height, sent.jpeg.len());
        if let Some(window) = source.windows().unwrap().first() {
            let shot = source.capture_window(window).unwrap();
            println!("first window {}: {}x{}", window.app, shot.width(), shot.height());
        }
    }
}
