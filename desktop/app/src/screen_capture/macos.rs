//! macOS: CoreGraphics through the `core-graphics` crate that GPUI already uses. `CGDisplayCreateImage` and `CGWindowListCreateImage`
//! are called through its bindings, not through the macOS SDK headers (which mark them obsoleted in favour of ScreenCaptureKit), and
//! they still answer on the macOS that is installed here. A macOS that removes them gives an error result, never a crash.

use core_foundation::base::{CFType, TCFType};
use core_foundation::number::CFNumber;
use core_foundation::string::{CFString, CFStringRef};
use core_graphics::access::ScreenCaptureAccess;
use core_graphics::display::CGDisplay;
use core_graphics::geometry::{CGPoint, CGRect, CGSize};
use core_graphics::window::{
    copy_window_info, create_image, kCGNullWindowID, kCGWindowImageBestResolution, kCGWindowImageBoundsIgnoreFraming, kCGWindowLayer,
    kCGWindowListExcludeDesktopElements, kCGWindowListOptionIncludingWindow, kCGWindowListOptionOnScreenOnly, kCGWindowName,
    kCGWindowNumber, kCGWindowOwnerName,
};
use image::RgbaImage;
use ironpet_shell_core::device_tools::screen::{DisplayInfo, ScreenPermission, ScreenSource, Support, WindowInfo};

pub struct MacScreen;

/// Whether the system lets this program record the screen.
pub fn allowed() -> bool {
    ScreenCaptureAccess.preflight()
}

/// The displays, the main one first.
fn display_ids() -> Result<Vec<u32>, String> {
    let mut ids = CGDisplay::active_displays().map_err(|e| format!("macOS did not list the displays (error {e})"))?;
    let main = CGDisplay::main().id;
    ids.sort_by_key(|id| u32::from(*id != main));
    Ok(ids)
}

/// A CoreGraphics image as an opaque RGBA picture. Display and window images are 8 bits a channel in blue, green, red, alpha order.
fn to_rgba(image: &core_graphics::image::CGImage) -> Result<RgbaImage, String> {
    if image.bits_per_pixel() != 32 || image.bits_per_component() != 8 {
        return Err(format!("macOS gave a picture of {} bits a pixel, which ironpet cannot read", image.bits_per_pixel()));
    }
    let data = image.data();
    super::bgra_to_rgba(data.bytes(), image.width(), image.height(), image.bytes_per_row())
}

fn string(dictionary: &core_foundation::dictionary::CFDictionary<CFString, CFType>, key: CFStringRef) -> Option<String> {
    // SAFETY: the key is one of CoreGraphics' own constant strings.
    let key = unsafe { CFString::wrap_under_get_rule(key) };
    dictionary.find(&key).and_then(|value| value.downcast::<CFString>()).map(|s| s.to_string())
}

fn number(dictionary: &core_foundation::dictionary::CFDictionary<CFString, CFType>, key: CFStringRef) -> Option<i64> {
    // SAFETY: as above.
    let key = unsafe { CFString::wrap_under_get_rule(key) };
    dictionary.find(&key).and_then(|value| value.downcast::<CFNumber>()).and_then(|n| n.to_i64())
}

impl ScreenSource for MacScreen {
    fn support(&self) -> Support {
        Support::Full
    }

    fn permission(&self) -> ScreenPermission {
        if allowed() {
            ScreenPermission::Allowed
        } else {
            ScreenPermission::NotAllowed
        }
    }

    fn request(&self) {
        ScreenCaptureAccess.request();
    }

    fn displays(&self) -> Result<Vec<DisplayInfo>, String> {
        Ok(display_ids()?
            .into_iter()
            .map(|id| {
                let bounds = CGDisplay::new(id).bounds();
                DisplayInfo { width: bounds.size.width as u32, height: bounds.size.height as u32 }
            })
            .collect())
    }

    /// The windows on screen with a title, the frontmost first. Layer 0 is the ordinary windows: the menu bar, the Dock and
    /// overlays have other layers.
    fn windows(&self) -> Result<Vec<WindowInfo>, String> {
        let list = copy_window_info(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID)
            .ok_or_else(|| "macOS did not list the windows".to_string())?;
        let mut out = Vec::new();
        for item in list.iter() {
            // SAFETY: each item of the list is a dictionary.
            let dictionary = unsafe { core_foundation::dictionary::CFDictionary::<CFString, CFType>::wrap_under_get_rule(*item as _) };
            if number(&dictionary, unsafe { kCGWindowLayer }) != Some(0) {
                continue;
            }
            let (Some(app), Some(id)) = (string(&dictionary, unsafe { kCGWindowOwnerName }), number(&dictionary, unsafe { kCGWindowNumber })) else {
                continue;
            };
            let title = string(&dictionary, unsafe { kCGWindowName }).unwrap_or_default();
            if title.trim().is_empty() {
                continue;
            }
            out.push(WindowInfo { app, title, id: id as u64 });
        }
        Ok(out)
    }

    fn capture_display(&self, index: usize) -> Result<RgbaImage, String> {
        let id = *display_ids()?.get(index).ok_or_else(|| "that display is gone".to_string())?;
        let image = CGDisplay::new(id).image().ok_or_else(|| "macOS gave no picture of the display. Screen Recording may have been taken away.".to_string())?;
        to_rgba(&image)
    }

    /// The window alone, as macOS draws it, even when other windows cover it.
    fn capture_window(&self, window: &WindowInfo) -> Result<RgbaImage, String> {
        // CGRectNull: the bounds are the window's own.
        let null = CGRect::new(&CGPoint::new(f64::INFINITY, f64::INFINITY), &CGSize::new(0.0, 0.0));
        let image = create_image(null, kCGWindowListOptionIncludingWindow, window.id as u32, kCGWindowImageBoundsIgnoreFraming | kCGWindowImageBestResolution)
            .ok_or_else(|| "macOS gave no picture of the window. It may have closed.".to_string())?;
        to_rgba(&image)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Takes a picture of the main display with the real source. It needs a logged-in desktop session and Screen Recording already
    /// allowed for the program that runs the test (a terminal). It grants nothing: without the permission it fails and says so.
    #[test]
    #[ignore = "needs a logged-in desktop session with Screen Recording allowed for the terminal, see the module comment"]
    fn the_real_source_captures_the_main_display_as_a_jpeg_that_decodes() {
        let source = MacScreen;
        assert!(allowed(), "Screen Recording is not allowed for the program that runs this test. Nothing was captured and nothing was granted.");
        let displays = source.displays().unwrap();
        assert!(!displays.is_empty());
        let image = source.capture_display(0).unwrap();
        assert!(image.width() > 0 && image.height() > 0);
        let sent = ironpet_shell_core::device_tools::screen::encode(&image).unwrap();
        assert!(sent.jpeg.len() <= ironpet_shell_core::device_tools::screen::MAX_JPEG_BYTES);
        let decoded = image::load_from_memory_with_format(&sent.jpeg, image::ImageFormat::Jpeg).unwrap();
        assert_eq!((decoded.width(), decoded.height()), (sent.width, sent.height));
        // One window, when a titled one is open: the window alone, with a size.
        if let Some(window) = source.windows().unwrap().first() {
            let shot = source.capture_window(window).unwrap();
            assert!(shot.width() > 0 && shot.height() > 0);
            println!("first window {}x{}", shot.width(), shot.height());
        }
        println!("main display {}x{}, sent {}x{}, {} bytes, windows listed: {}", image.width(), image.height(), sent.width, sent.height, sent.jpeg.len(), source.windows().map(|w| w.len()).unwrap_or(0));
    }
}
