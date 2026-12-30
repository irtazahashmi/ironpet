//! The pictures the agent asks for: a display, a window or a part of a screen. `BitBlt` from the screen leaves out ironpet's own
//! windows, because the helper sets `WDA_EXCLUDEFROMCAPTURE` on them. The JPEG steps are the screen tool's, so a frame stays under the
//! channel's limit.

use ironpet_shell_core::desktop_coords::{Display, PxRect};
use ironpet_shell_core::device_tools::desktop::{Point, Rect, Shot, ShotTarget, SourceError};
use ironpet_shell_core::device_tools::desktop::picture::pick_display;
use windows_sys::Win32::Foundation::{HWND, RECT};
use windows_sys::Win32::UI::WindowsAndMessaging::GetWindowRect;

use super::{foreground, frame_of_window, input};
use crate::screen_capture::{aware, capture_display_image, display_index_of_window, print_window};

fn grab(index: usize) -> Result<image::RgbaImage, SourceError> {
    capture_display_image(index).map_err(SourceError::failed)
}

/// The display that holds the most of the front window, else the one with the pointer, else the primary one (the shared rule).
fn front_display(displays: &[Display], pointer: Option<Point>) -> usize {
    let rects: Vec<Rect> = displays.iter().map(|d| rect_of(&d.frame_px)).collect();
    let front = foreground().map(frame_of_window);
    pick_display(&rects, front, pointer)
}

/// The part of `outer` that `inner` covers, or None when they do not meet. Both in the same space.
fn overlap(inner: &PxRect, outer: &PxRect) -> Option<PxRect> {
    let (left, top) = (inner.x.max(outer.x), inner.y.max(outer.y));
    let (right, bottom) = ((inner.x + inner.width).min(outer.x + outer.width), (inner.y + inner.height).min(outer.y + outer.height));
    (right > left && bottom > top).then(|| PxRect::new(left, top, right - left, bottom - top))
}

fn rect_of(frame: &PxRect) -> Rect {
    Rect::new(frame.x, frame.y, frame.width, frame.height)
}

/// A picture for the agent, in physical pixels with one image pixel to one unit of every frame, on whichever display holds it.
/// `window` is the window a `Window` target found.
pub(super) fn shot(target: &ShotTarget, window: Option<HWND>) -> Result<Shot, SourceError> {
    aware();
    let displays = input::displays();
    if displays.is_empty() {
        return Err(SourceError::failed("Windows reports no display. This session may have no desktop."));
    }
    let count = displays.len();
    let pointer = input::cursor().map(|(x, y)| Point { x: f64::from(x), y: f64::from(y) });
    let on_display = |index: usize, image: image::RgbaImage, frame: PxRect| Shot {
        image,
        frame: rect_of(&frame),
        display: rect_of(&displays[index].frame_px),
        display_number: index + 1,
        display_count: count,
        pointer,
    };
    match target {
        ShotTarget::Front | ShotTarget::Display(_) => {
            let index = match target {
                ShotTarget::Display(n) => {
                    if *n == 0 || *n > count {
                        return Err(SourceError::failed(format!("There is no display {n}. This computer has {count}.")));
                    }
                    n - 1
                }
                _ => front_display(&displays, pointer).min(count - 1),
            };
            let image = grab(index)?;
            Ok(on_display(index, image, displays[index].frame_px))
        }
        ShotTarget::Region(region) => {
            let wanted = PxRect::new(region.x, region.y, region.width, region.height);
            let (cx, cy) = wanted.center();
            let index = displays.iter().position(|d| d.frame_px.contains(cx, cy)).or_else(|| displays.iter().position(|d| overlap(&wanted, &d.frame_px).is_some())).unwrap_or(0);
            let frame = overlap(&wanted, &displays[index].frame_px).ok_or_else(|| SourceError::failed("That part of the screen is on no display."))?;
            let image = grab(index)?;
            let origin = displays[index].frame_px;
            let (x, y) = ((frame.x - origin.x).round().max(0.0) as u32, (frame.y - origin.y).round().max(0.0) as u32);
            let (w, h) = ((frame.width.round() as u32).min(image.width().saturating_sub(x)), (frame.height.round() as u32).min(image.height().saturating_sub(y)));
            if w == 0 || h == 0 {
                return Err(SourceError::failed("That part of the screen is empty."));
            }
            let cropped = image::imageops::crop_imm(&image, x, y, w, h).to_image();
            Ok(on_display(index, cropped, PxRect::new(frame.x, frame.y, f64::from(w), f64::from(h))))
        }
        ShotTarget::Window { .. } => {
            let hwnd = window.ok_or_else(|| SourceError::failed("No window matches."))?;
            let image = print_window(hwnd).map_err(SourceError::failed)?;
            // SAFETY: an all-zero RECT is valid and the call fills it.
            let mut rect: RECT = unsafe { std::mem::zeroed() };
            // SAFETY: `rect` is valid for the call.
            let known = unsafe { GetWindowRect(hwnd, &mut rect) } != 0;
            let frame = if known {
                PxRect::new(f64::from(rect.left), f64::from(rect.top), f64::from(image.width()), f64::from(image.height()))
            } else {
                PxRect::new(0.0, 0.0, f64::from(image.width()), f64::from(image.height()))
            };
            let index = display_index_of_window(hwnd).unwrap_or(0).min(count - 1);
            Ok(on_display(index, image, frame))
        }
    }
}
