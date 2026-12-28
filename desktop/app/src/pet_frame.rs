//! The pet window must show nothing but the sprite. On macOS, GPUI makes every window a titled panel, even one without a titlebar,
//! so AppKit draws a rounded frame with a border and a shadow around it, and its titlebar region takes mouse clicks. This strips
//! the frame after the window opens. Windows has no such frame, and the other platforms do nothing.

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

#[cfg(not(target_os = "macos"))]
pub fn strip_frame(_window: &gpui::Window) {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_frame_bits_go_and_the_panel_bits_stay() {
        let non_activating_panel = 1 << 7;
        let gpui_choice = TITLED | FULL_SIZE_CONTENT_VIEW | non_activating_panel;
        assert_eq!(pet_style_mask(gpui_choice), non_activating_panel);
    }
}
