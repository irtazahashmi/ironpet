//! Takes the pictures behind the `screen_capture` tool: one `ScreenSource` for each system. shell-core decides what a call may do (the
//! switch, the window match, the JPEG size) and this module only reads pixels.
//!
//! - macOS: CoreGraphics (`CGDisplayCreateImage`, `CGWindowListCreateImage`), behind Screen Recording. `CGPreflightScreenCaptureAccess`
//!   reads the permission and `CGRequestScreenCaptureAccess` shows the system's dialog.
//! - Windows: GDI. A display is a `BitBlt` of its rectangle and a window is `PrintWindow` with `PW_RENDERFULLCONTENT`.
//! - Linux on X11: `GetImage` of the root window (displays from RandR) and of a window's rectangle, with the windows from
//!   `_NET_CLIENT_LIST_STACKING`.
//! - Linux on Wayland: the desktop portal's Screenshot interface, not interactive. It may ask the person the first time.

use std::sync::Arc;

use image::RgbaImage;
use ironpet_shell_core::device_tools::screen::ScreenSource;

#[cfg(target_os = "macos")]
pub(crate) mod macos;
#[cfg(windows)]
mod windows;
/// The window list helpers the desktop tools share with the screen tool (Windows).
#[cfg(windows)]
pub(crate) use windows::{app_name, aware, capture_display_image, cloaked, display_index_of_window, print_window};
#[cfg(all(unix, not(target_os = "macos")))]
mod linux;

/// The source for this system.
pub fn system_source() -> Arc<dyn ScreenSource> {
    #[cfg(target_os = "macos")]
    {
        Arc::new(macos::MacScreen)
    }
    #[cfg(windows)]
    {
        Arc::new(windows::WindowsScreen)
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        Arc::new(linux::LinuxScreen::new())
    }
}

/// The windows of the system list with their process, layer and bounds, for the desktop tools (macOS).
#[cfg(target_os = "macos")]
pub(crate) fn macos_window_records() -> Result<Vec<macos::WindowRecord>, String> {
    macos::window_records()
}

/// A CoreGraphics image as an opaque RGBA picture (macOS).
#[cfg(target_os = "macos")]
pub(crate) fn macos_to_rgba(image: &core_graphics::image::CGImage) -> Result<RgbaImage, String> {
    macos::to_rgba(image)
}

/// Reads whether this program may record the screen, for the Permissions page. Only a Mac asks for that.
pub fn screen_recording_probe() -> Option<fn() -> bool> {
    #[cfg(target_os = "macos")]
    {
        Some(macos::allowed)
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
}

/// Pixels in blue, green, red, alpha order (rows `stride` bytes apart, as GDI, X11 and CoreGraphics give them) as an opaque RGBA
/// picture. The alpha byte of the source is not trusted: GDI leaves it at 0.
#[allow(dead_code)]
pub(crate) fn bgra_to_rgba(bytes: &[u8], width: usize, height: usize, stride: usize) -> Result<RgbaImage, String> {
    if width == 0 || height == 0 {
        return Err("the picture is empty".into());
    }
    if stride < width * 4 || bytes.len() < stride * (height - 1) + width * 4 {
        return Err("the system gave less picture data than its size says".into());
    }
    let mut out = Vec::with_capacity(width * height * 4);
    for row in 0..height {
        let line = &bytes[row * stride..row * stride + width * 4];
        for pixel in line.chunks_exact(4) {
            out.extend_from_slice(&[pixel[2], pixel[1], pixel[0], 255]);
        }
    }
    RgbaImage::from_raw(width as u32, height as u32, out).ok_or_else(|| "the picture has a size that does not fit".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blue_green_red_pixels_become_opaque_rgba_and_the_row_padding_is_skipped() {
        // Two pixels of two rows, 12 bytes a row (4 bytes of padding), alpha 0 as GDI leaves it.
        let bytes = [
            10, 20, 30, 0, 40, 50, 60, 0, 99, 99, 99, 99, //
            70, 80, 90, 0, 100, 110, 120, 0, 99, 99, 99, 99,
        ];
        let image = bgra_to_rgba(&bytes, 2, 2, 12).unwrap();
        assert_eq!(image.dimensions(), (2, 2));
        assert_eq!(image.as_raw().as_slice(), [30, 20, 10, 255, 60, 50, 40, 255, 90, 80, 70, 255, 120, 110, 100, 255]);
    }

    #[test]
    fn short_data_and_empty_pictures_are_errors() {
        assert!(bgra_to_rgba(&[0; 8], 2, 2, 8).is_err());
        assert!(bgra_to_rgba(&[], 0, 0, 0).is_err());
        assert!(bgra_to_rgba(&[0; 8], 2, 1, 4).is_err(), "a stride below one row");
        assert!(bgra_to_rgba(&[0; 8], 2, 1, 8).is_ok());
    }
}
