//! The pet window must show nothing but the sprite. On macOS, GPUI makes every window a titled panel, even one without a titlebar,
//! so AppKit draws a rounded frame with a border and a shadow around it, and its titlebar region takes mouse clicks. This strips
//! the frame after the window opens. Windows has no such frame, and the other platforms do nothing. The module also sets whether
//! the pet floats above other windows (`set_on_top`): the panel level on macOS, `SetWindowPos` on Windows, nothing on Linux.

/// `NSWindowStyleMask` bits.
const TITLED: usize = 1 << 0;
const FULL_SIZE_CONTENT_VIEW: usize = 1 << 15;

/// The style mask of the pet window: the one GPUI chose, without the titlebar and the frame it brings. The panel stays
/// non-activating, so clicking the pet does not take focus from the person's editor.
pub fn pet_style_mask(current: usize) -> usize {
    current & !(TITLED | FULL_SIZE_CONTENT_VIEW)
}

#[cfg(target_os = "macos")]
pub fn strip_frame(window: &gpui::Window) {
    use objc2::msg_send;
    use objc2::runtime::{AnyObject, Bool};
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    let Ok(handle) = HasWindowHandle::window_handle(window) else {
        return;
    };
    let RawWindowHandle::AppKit(appkit) = handle.as_raw() else {
        return;
    };
    // SAFETY: the handle holds the window's NSView, alive while `window` is borrowed, and this runs on the main thread.
    unsafe {
        let view = appkit.ns_view.as_ptr() as *mut AnyObject;
        let panel: *mut AnyObject = msg_send![view, window];
        if panel.is_null() {
            return;
        }
        let mask: usize = msg_send![panel, styleMask];
        let _: () = msg_send![panel, setStyleMask: pet_style_mask(mask)];
        let _: () = msg_send![panel, setHasShadow: Bool::NO];
        let _: () = msg_send![panel, setOpaque: Bool::NO];
    }
}

/// Makes the window ignore the mouse, so every click goes to the app under it. The reply draft overlay sits on another app's field.
#[cfg(target_os = "macos")]
pub fn click_through(window: &gpui::Window) {
    use objc2::msg_send;
    use objc2::runtime::{AnyObject, Bool};
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    let Ok(handle) = HasWindowHandle::window_handle(window) else {
        return;
    };
    let RawWindowHandle::AppKit(appkit) = handle.as_raw() else {
        return;
    };
    // SAFETY: the handle holds the window's NSView, alive while `window` is borrowed, and this runs on the main thread.
    unsafe {
        let view = appkit.ns_view.as_ptr() as *mut AnyObject;
        let panel: *mut AnyObject = msg_send![view, window];
        if !panel.is_null() {
            let _: () = msg_send![panel, setIgnoresMouseEvents: Bool::YES];
        }
    }
}

/// Windows: the window is never made the active one, and with `ring` set only that many points along its edge take the mouse, so a click in
/// the middle goes to the app under the border. The reply draft overlay sits on another app's field and must not take its focus.
#[cfg(windows)]
pub fn no_activate_ring(window: &gpui::Window, ring: Option<f32>) {
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};
    use windows_sys::Win32::Foundation::RECT;
    use windows_sys::Win32::Graphics::Gdi::{CombineRgn, CreateRectRgn, DeleteObject, SetWindowRgn, RGN_DIFF};
    use windows_sys::Win32::UI::HiDpi::GetDpiForWindow;
    use windows_sys::Win32::UI::WindowsAndMessaging::{GetWindowLongW, GetWindowRect, SetWindowLongW, GWL_EXSTYLE, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW};

    let Ok(handle) = HasWindowHandle::window_handle(window) else {
        return;
    };
    let RawWindowHandle::Win32(win32) = handle.as_raw() else {
        return;
    };
    let hwnd = win32.hwnd.get() as windows_sys::Win32::Foundation::HWND;
    // SAFETY: the handle is of a window of this process, alive while `window` is borrowed, and this runs on its thread.
    unsafe {
        let style = GetWindowLongW(hwnd, GWL_EXSTYLE);
        SetWindowLongW(hwnd, GWL_EXSTYLE, style | (WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW) as i32);
        let Some(ring) = ring else { return };
        let dpi = GetDpiForWindow(hwnd);
        let thickness = ((ring * if dpi == 0 { 96 } else { dpi } as f32 / 96.0).ceil() as i32).max(1);
        let mut rect: RECT = std::mem::zeroed();
        if GetWindowRect(hwnd, &mut rect) == 0 {
            return;
        }
        let (width, height) = (rect.right - rect.left, rect.bottom - rect.top);
        if width <= 2 * thickness || height <= 2 * thickness {
            return;
        }
        let outer = CreateRectRgn(0, 0, width, height);
        let inner = CreateRectRgn(thickness, thickness, width - thickness, height - thickness);
        CombineRgn(outer, outer, inner, RGN_DIFF);
        DeleteObject(inner);
        // The system owns `outer` after this call succeeds.
        if SetWindowRgn(hwnd, outer, 1) == 0 {
            DeleteObject(outer);
        }
    }
}

#[cfg(not(target_os = "macos"))]
pub fn strip_frame(_window: &gpui::Window) {}

/// The systems the pet's stacking differs on. Linux window managers decide it, so the app leaves it alone there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Platform {
    Mac,
    Windows,
    Other,
}

impl Platform {
    pub const fn current() -> Self {
        if cfg!(target_os = "macos") {
            Self::Mac
        } else if cfg!(windows) {
            Self::Windows
        } else {
            Self::Other
        }
    }
}

/// `NSPopUpWindowLevel`, the level GPUI gives a pop-up window, and `NSNormalWindowLevel`.
const MAC_POP_UP_LEVEL: isize = 101;
const MAC_NORMAL_LEVEL: isize = 0;

/// The macOS window level the pet panel gets: above the other windows, or level with them.
pub fn mac_level(keep_on_top: bool) -> isize {
    if keep_on_top {
        MAC_POP_UP_LEVEL
    } else {
        MAC_NORMAL_LEVEL
    }
}

/// How the adapter stacks the pet window on `platform`. None means it changes nothing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stacking {
    /// macOS: `setLevel:` with this value.
    MacLevel(isize),
    /// Windows: `SetWindowPos` with `HWND_TOPMOST` (true) or `HWND_NOTOPMOST` (false).
    Topmost(bool),
}

pub fn stacking(keep_on_top: bool, platform: Platform) -> Option<Stacking> {
    match platform {
        Platform::Mac => Some(Stacking::MacLevel(mac_level(keep_on_top))),
        Platform::Windows => Some(Stacking::Topmost(keep_on_top)),
        Platform::Other => None,
    }
}

/// How Settings shows the "Keep pet always on top" row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OnTopRow {
    /// Not offered: the system decides.
    Hidden,
    /// Offered, and greyed out while the pet is hidden.
    Disabled,
    Enabled,
}

pub fn on_top_row(platform: Platform, pet_shown: bool) -> OnTopRow {
    match (platform, pet_shown) {
        (Platform::Other, _) => OnTopRow::Hidden,
        (_, false) => OnTopRow::Disabled,
        (_, true) => OnTopRow::Enabled,
    }
}

/// Moves and resizes the open pet window in place, to `bounds` in GPUI's coordinates (points, origin at the top left). Returns false
/// where the system has no such call here (Linux, and GPUI's test platform), and the caller opens the window again instead.
pub fn set_frame(window: &gpui::Window, bounds: gpui::Bounds<gpui::Pixels>) -> bool {
    apply_frame(window, bounds)
}

/// AppKit's origin is the bottom left of the screen and its y grows upward, GPUI's is the top left. Given the window's screen as
/// (x, y, height) this gives the AppKit frame origin for GPUI's `origin` and the window's `height`, as GPUI's own `bounds` reads it.
pub fn appkit_origin(origin: (f64, f64), height: f64, screen: (f64, f64, f64)) -> (f64, f64) {
    let (screen_x, screen_y, screen_height) = screen;
    (origin.0 + screen_x, screen_height - height - (origin.1 - screen_y))
}

#[cfg(target_os = "macos")]
#[repr(C)]
#[derive(Clone, Copy)]
struct Point64 {
    x: f64,
    y: f64,
}
#[cfg(target_os = "macos")]
#[repr(C)]
#[derive(Clone, Copy)]
struct Size64 {
    width: f64,
    height: f64,
}
#[cfg(target_os = "macos")]
#[repr(C)]
#[derive(Clone, Copy)]
struct Rect64 {
    origin: Point64,
    size: Size64,
}
#[cfg(target_os = "macos")]
unsafe impl objc2::Encode for Point64 {
    const ENCODING: objc2::Encoding = objc2::Encoding::Struct("CGPoint", &[objc2::Encoding::Double, objc2::Encoding::Double]);
}
#[cfg(target_os = "macos")]
unsafe impl objc2::Encode for Size64 {
    const ENCODING: objc2::Encoding = objc2::Encoding::Struct("CGSize", &[objc2::Encoding::Double, objc2::Encoding::Double]);
}
#[cfg(target_os = "macos")]
unsafe impl objc2::Encode for Rect64 {
    const ENCODING: objc2::Encoding = objc2::Encoding::Struct("CGRect", &[Point64::ENCODING, Size64::ENCODING]);
}

#[cfg(target_os = "macos")]
fn apply_frame(window: &gpui::Window, bounds: gpui::Bounds<gpui::Pixels>) -> bool {
    use objc2::msg_send;
    use objc2::runtime::{AnyObject, Bool};
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    let Ok(handle) = HasWindowHandle::window_handle(window) else {
        return false;
    };
    let RawWindowHandle::AppKit(appkit) = handle.as_raw() else {
        return false;
    };
    let (x, y) = (f32::from(bounds.origin.x) as f64, f32::from(bounds.origin.y) as f64);
    let (width, height) = (f32::from(bounds.size.width) as f64, f32::from(bounds.size.height) as f64);
    // SAFETY: the handle holds the window's NSView, alive while `window` is borrowed, and this runs on the main thread.
    unsafe {
        let view = appkit.ns_view.as_ptr() as *mut AnyObject;
        let panel: *mut AnyObject = msg_send![view, window];
        if panel.is_null() {
            return false;
        }
        let screen: *mut AnyObject = msg_send![panel, screen];
        if screen.is_null() {
            return false;
        }
        let screen_frame: Rect64 = msg_send![screen, frame];
        let (left, bottom) = appkit_origin((x, y), height, (screen_frame.origin.x, screen_frame.origin.y, screen_frame.size.height));
        let frame = Rect64 { origin: Point64 { x: left, y: bottom }, size: Size64 { width, height } };
        let _: () = msg_send![panel, setFrame: frame, display: Bool::YES];
    }
    true
}

/// Windows: `SetWindowPos` takes device pixels, and GPUI's bounds are points, so they are scaled by the window's DPI.
#[cfg(windows)]
fn apply_frame(window: &gpui::Window, bounds: gpui::Bounds<gpui::Pixels>) -> bool {
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};
    use windows_sys::Win32::UI::HiDpi::GetDpiForWindow;
    use windows_sys::Win32::UI::WindowsAndMessaging::{SetWindowPos, SWP_NOACTIVATE, SWP_NOZORDER};

    let Ok(handle) = HasWindowHandle::window_handle(window) else {
        return false;
    };
    let RawWindowHandle::Win32(win32) = handle.as_raw() else {
        return false;
    };
    let hwnd = win32.hwnd.get() as windows_sys::Win32::Foundation::HWND;
    // SAFETY: the handle is of a window of this process, alive while `window` is borrowed, and this runs on its thread.
    unsafe {
        let dpi = GetDpiForWindow(hwnd);
        let scale = if dpi == 0 { 1.0 } else { dpi as f32 / 96.0 };
        let px = |v: gpui::Pixels| (f32::from(v) * scale).round() as i32;
        SetWindowPos(hwnd, std::ptr::null_mut(), px(bounds.origin.x), px(bounds.origin.y), px(bounds.size.width), px(bounds.size.height), SWP_NOZORDER | SWP_NOACTIVATE) != 0
    }
}

#[cfg(not(any(target_os = "macos", windows)))]
fn apply_frame(_window: &gpui::Window, _bounds: gpui::Bounds<gpui::Pixels>) -> bool {
    false
}

/// Puts the pet window above the other windows or level with them.
pub fn set_on_top(window: &gpui::Window, keep_on_top: bool) {
    let Some(stacking) = stacking(keep_on_top, Platform::current()) else {
        return;
    };
    apply_stacking(window, stacking);
}

#[cfg(target_os = "macos")]
fn apply_stacking(window: &gpui::Window, stacking: Stacking) {
    use objc2::msg_send;
    use objc2::runtime::AnyObject;
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    let Stacking::MacLevel(level) = stacking else {
        return;
    };
    let Ok(handle) = HasWindowHandle::window_handle(window) else {
        return;
    };
    let RawWindowHandle::AppKit(appkit) = handle.as_raw() else {
        return;
    };
    // SAFETY: the handle holds the window's NSView, alive while `window` is borrowed, and this runs on the main thread.
    unsafe {
        let view = appkit.ns_view.as_ptr() as *mut AnyObject;
        let panel: *mut AnyObject = msg_send![view, window];
        if !panel.is_null() {
            let _: () = msg_send![panel, setLevel: level];
        }
    }
}

#[cfg(windows)]
fn apply_stacking(window: &gpui::Window, stacking: Stacking) {
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};
    use windows_sys::Win32::UI::WindowsAndMessaging::{SetWindowPos, HWND_NOTOPMOST, HWND_TOPMOST, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE};

    let Stacking::Topmost(topmost) = stacking else {
        return;
    };
    let Ok(handle) = HasWindowHandle::window_handle(window) else {
        return;
    };
    let RawWindowHandle::Win32(win32) = handle.as_raw() else {
        return;
    };
    // SAFETY: the handle holds the window's HWND, alive while `window` is borrowed. The call only changes the z-order: it does not
    // move, resize or activate the window.
    unsafe {
        SetWindowPos(
            win32.hwnd.get() as _,
            if topmost { HWND_TOPMOST } else { HWND_NOTOPMOST },
            0,
            0,
            0,
            0,
            SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
        );
    }
}

#[cfg(not(any(target_os = "macos", windows)))]
fn apply_stacking(_window: &gpui::Window, _stacking: Stacking) {}

#[cfg(test)]
mod tests {
    #[test]
    fn appkit_origin_flips_the_y_axis_so_the_window_keeps_its_place() {
        use super::appkit_origin;
        // A 1440 x 900 screen at the origin: a 240 high window with its top at 100 has its bottom at 900 - 240 - 100 from the bottom.
        assert_eq!(appkit_origin((300.0, 100.0), 240.0, (0.0, 0.0, 900.0)), (300.0, 560.0));
        // A window at the very top sits against the top edge, and one at the very bottom against the bottom edge.
        assert_eq!(appkit_origin((0.0, 0.0), 240.0, (0.0, 0.0, 900.0)).1, 660.0);
        assert_eq!(appkit_origin((0.0, 660.0), 240.0, (0.0, 0.0, 900.0)).1, 0.0);
        // GPUI reads a window on a second screen as (frame.x - screen.x, frame.y' + screen.y), so the inverse adds and subtracts them.
        assert_eq!(appkit_origin((100.0, 50.0), 240.0, (1440.0, 0.0, 1080.0)), (1540.0, 790.0));
    }

    use super::*;

    #[test]
    fn the_pet_is_stacked_per_platform_and_left_alone_on_linux() {
        assert_eq!(stacking(true, Platform::Mac), Some(Stacking::MacLevel(101)));
        assert_eq!(stacking(false, Platform::Mac), Some(Stacking::MacLevel(0)));
        assert_eq!(stacking(true, Platform::Windows), Some(Stacking::Topmost(true)));
        assert_eq!(stacking(false, Platform::Windows), Some(Stacking::Topmost(false)));
        assert_eq!(stacking(true, Platform::Other), None);
        assert_eq!(stacking(false, Platform::Other), None);
    }

    #[test]
    fn the_on_top_row_is_hidden_on_linux_and_disabled_while_the_pet_is_hidden() {
        assert_eq!(on_top_row(Platform::Mac, true), OnTopRow::Enabled);
        assert_eq!(on_top_row(Platform::Windows, true), OnTopRow::Enabled);
        assert_eq!(on_top_row(Platform::Mac, false), OnTopRow::Disabled);
        assert_eq!(on_top_row(Platform::Windows, false), OnTopRow::Disabled);
        assert_eq!(on_top_row(Platform::Other, true), OnTopRow::Hidden);
        assert_eq!(on_top_row(Platform::Other, false), OnTopRow::Hidden);
    }

    #[test]
    fn the_frame_bits_go_and_the_panel_bits_stay() {
        let non_activating_panel = 1 << 7;
        let gpui_choice = TITLED | FULL_SIZE_CONTENT_VIEW | non_activating_panel;
        assert_eq!(pet_style_mask(gpui_choice), non_activating_panel);
    }
}
