//! macOS: the calls only the voice agent of a server on another computer makes. A picture of the screen without ironpet's own windows,
//! a pointer that hovers and drags, the system keys, and the menu bar. What each one decides (which display, which windows, where the
//! pointer goes back to) is in `ironpet_shell_core::device_tools::desktop::picture`, with its tests. This file talks to the system.

use std::ffi::c_void;
use std::time::Duration;

use core_foundation::array::CFArray;

use core_graphics::display::CGDisplay;
use core_graphics::event::{CGEvent, CGEventFlags, CGEventTapLocation, CGEventType, CGMouseButton};
use core_graphics::geometry::{CGPoint, CGRect, CGSize};
use core_graphics::window::{
    create_image, create_image_from_array, kCGWindowImageBestResolution, kCGWindowImageBoundsIgnoreFraming,
    kCGWindowImageNominalResolution, kCGWindowListOptionIncludingWindow,
};
use ironpet_shell_core::device_tools::desktop::picture::{self, ListedWindow};
use ironpet_shell_core::device_tools::desktop::{Cancel, Point, Rect, Shot, ShotTarget, SourceError, SystemEvent, SystemKey};
use ironpet_shell_core::device_tools::screen::{pick_window, WindowInfo};
use objc2::encode::{Encode, Encoding};

use super::{MacDesktop, Retained};
use ironpet_shell_core::device_tools::desktop::DesktopSource;

// SAFETY (all three structs): the layouts and encodings are those of CGPoint and CGEventRef, which AppKit's methods take and give.
#[repr(C)]
#[derive(Clone, Copy)]
struct NsPoint {
    x: f64,
    y: f64,
}

unsafe impl Encode for NsPoint {
    const ENCODING: Encoding = Encoding::Struct("CGPoint", &[Encoding::Double, Encoding::Double]);
}

#[repr(transparent)]
#[derive(Clone, Copy)]
struct CgEventRef(*const c_void);

unsafe impl Encode for CgEventRef {
    const ENCODING: Encoding = Encoding::Pointer(&Encoding::Struct("__CGEvent", &[]));
}

#[link(name = "AppKit", kind = "framework")]
extern "C" {}

extern "C" {
    fn CGEventPost(tap: u32, event: *mut c_void);
}

const HID_TAP: u32 = 0;
const KEY_ESCAPE: u16 = 53;
const KEY_COMMAND: u16 = 55;

fn display_frames() -> Vec<Rect> {
    CGDisplay::active_displays()
        .unwrap_or_default()
        .into_iter()
        .map(|id| {
            let b = CGDisplay::new(id).bounds();
            Rect::new(b.origin.x, b.origin.y, b.size.width, b.size.height)
        })
        .collect()
}

pub(super) fn pointer_location() -> Option<Point> {
    let source = MacDesktop::source().ok()?;
    let at = CGEvent::new(source).ok()?.location();
    Some(Point { x: at.x, y: at.y })
}

/// Every window on screen of any layer, the front first, with the app's bundle id, for choosing what a picture is made of.
fn listed_windows() -> Result<Vec<(ListedWindow, Rect)>, SourceError> {
    let records = crate::screen_capture::macos_window_records().map_err(SourceError::Failed)?;
    Ok(records
        .into_iter()
        .filter(|r| r.alpha > 0.0)
        .map(|r| {
            (ListedWindow { id: r.id, pid: r.pid, app: r.app, title: r.title }, Rect::new(r.bounds.0, r.bounds.1, r.bounds.2, r.bounds.3))
        })
        .collect())
}

fn id_array(ids: &[u64]) -> CFArray {
    // The system takes the window numbers themselves as the array's values, with no callbacks, as Apple's own examples build it.
    let raw: Vec<*const c_void> = ids.iter().map(|id| *id as usize as *const c_void).collect();
    CFArray::from_copyable(&raw)
}

pub(super) fn capture(desktop: &MacDesktop, target: &ShotTarget, nominal: bool) -> Result<Shot, SourceError> {
    let frames = display_frames();
    if frames.is_empty() {
        return Err(SourceError::failed("There is no display to take a picture of."));
    }
    let pointer = pointer_location();
    let own = std::process::id();
    let resolution = if nominal { kCGWindowImageNominalResolution } else { kCGWindowImageBestResolution };
    let all = listed_windows()?;
    let list: Vec<ListedWindow> = all.iter().map(|(w, _)| w.clone()).collect();
    let ids = picture::windows_for_picture(&list, own);
    let front_frame = || {
        let pid = desktop.frontmost_pid().filter(|p| *p != own)?;
        all.iter().find(|(w, _)| w.pid == pid && w.id != 0).map(|(_, f)| *f)
    };
    let image_of = |bounds: Rect, only: &[u64]| -> Result<image::RgbaImage, SourceError> {
        let rect = CGRect::new(&CGPoint::new(bounds.x, bounds.y), &CGSize::new(bounds.width, bounds.height));
        let image = create_image_from_array(rect, id_array(only), resolution)
            .ok_or_else(|| SourceError::failed("macOS gave no picture of the screen. Screen Recording may have been taken away."))?;
        crate::screen_capture::macos_to_rgba(&image).map_err(SourceError::Failed)
    };
    let (display_index, frame, image) = match target {
        ShotTarget::Front | ShotTarget::Display(_) => {
            let index = match target {
                ShotTarget::Display(n) if *n >= 1 && *n <= frames.len() => n - 1,
                ShotTarget::Display(n) => {
                    return Err(SourceError::failed(format!("There is no display {n}. This computer has {} display{}, counted from 1.", frames.len(), if frames.len() == 1 { "" } else { "s" })))
                }
                _ => picture::pick_display(&frames, front_frame(), pointer),
            };
            (index, frames[index], image_of(frames[index], &ids)?)
        }
        ShotTarget::Region(rect) => {
            let centre = rect.center();
            let index = frames.iter().position(|f| f.contains(centre)).ok_or_else(|| SourceError::failed("That region is not on a display."))?;
            let display = frames[index];
            let x0 = rect.x.max(display.x);
            let y0 = rect.y.max(display.y);
            let x1 = (rect.x + rect.width).min(display.x + display.width);
            let y1 = (rect.y + rect.height).min(display.y + display.height);
            if x1 - x0 < 1.0 || y1 - y0 < 1.0 {
                return Err(SourceError::failed("That region is not on a display."));
            }
            let clipped = Rect::new(x0, y0, x1 - x0, y1 - y0);
            (index, clipped, image_of(clipped, &ids)?)
        }
        ShotTarget::Window { app, title } => {
            let titled: Vec<(WindowInfo, Rect)> = all
                .iter()
                .filter(|(w, f)| w.pid != own && !w.title.trim().is_empty() && f.width > 0.0)
                .map(|(w, f)| (WindowInfo { app: w.app.clone(), title: w.title.clone(), id: w.id }, *f))
                .collect();
            let infos: Vec<WindowInfo> = titled.iter().map(|(w, _)| w.clone()).collect();
            let chosen = pick_window(&infos, app.as_deref(), title.as_deref()).map_err(SourceError::Failed)?;
            let frame = titled.iter().find(|(w, _)| w.id == chosen.id).map(|(_, f)| *f).unwrap_or_default();
            let null = CGRect::new(&CGPoint::new(f64::INFINITY, f64::INFINITY), &CGSize::new(0.0, 0.0));
            let image = create_image(null, kCGWindowListOptionIncludingWindow, chosen.id as u32, kCGWindowImageBoundsIgnoreFraming | resolution)
                .ok_or_else(|| SourceError::failed("macOS gave no picture of the window. It may have closed."))?;
            let image = crate::screen_capture::macos_to_rgba(&image).map_err(SourceError::Failed)?;
            let index = picture::pick_display(&frames, Some(frame), pointer);
            (index, frame, image)
        }
    };
    Ok(Shot { image, frame, display: frames[display_index], display_number: display_index + 1, display_count: frames.len(), pointer })
}

fn mouse(kind: CGEventType, at: Point, button: CGMouseButton) -> Result<CGEvent, SourceError> {
    CGEvent::new_mouse_event(MacDesktop::source()?, kind, CGPoint::new(at.x, at.y), button).map_err(|()| SourceError::failed("macOS would not make a mouse event."))
}

pub(super) fn move_pointer(desktop: &MacDesktop, point: Point, cancel: &Cancel) -> Result<String, SourceError> {
    cancel.check()?;
    let before = pointer_location();
    let moved = mouse(CGEventType::MouseMoved, point, CGMouseButton::Left)?;
    moved.post(CGEventTapLocation::HID);
    // A second small step so a tooltip or a hover state that waits for movement inside the element sees one.
    std::thread::sleep(Duration::from_millis(30));
    let nudge = mouse(CGEventType::MouseMoved, Point { x: point.x + 1.0, y: point.y }, CGMouseButton::Left)?;
    nudge.post(CGEventTapLocation::HID);
    std::thread::sleep(Duration::from_millis(30));
    let back = mouse(CGEventType::MouseMoved, point, CGMouseButton::Left)?;
    back.post(CGEventTapLocation::HID);
    if let Some(before) = before {
        desktop.pointer.lock().unwrap_or_else(|e| e.into_inner()).moved(before, point);
    }
    Ok("moved".into())
}

pub(super) fn restore_pointer(desktop: &MacDesktop) {
    let Some(now) = pointer_location() else { return };
    let target = desktop.pointer.lock().unwrap_or_else(|e| e.into_inner()).restore(now);
    if let Some(original) = target {
        let _ = CGDisplay::warp_mouse_cursor_position(CGPoint::new(original.x, original.y));
    }
}

/// The points of a drag with steps of at most 24 points between them, so an app that follows the pointer sees it move.
fn dense(path: &[Point]) -> Vec<Point> {
    let mut out = vec![path[0]];
    for pair in path.windows(2) {
        let (a, b) = (pair[0], pair[1]);
        let distance = ((b.x - a.x).powi(2) + (b.y - a.y).powi(2)).sqrt();
        let steps = (distance / 24.0).ceil().max(1.0) as usize;
        for i in 1..=steps {
            let t = i as f64 / steps as f64;
            out.push(Point { x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t });
        }
    }
    out
}

pub(super) fn drag(path: &[Point], cancel: &Cancel) -> Result<String, SourceError> {
    cancel.check()?;
    let route = dense(path);
    let original = pointer_location();
    let (first, last) = (route[0], route[route.len() - 1]);
    // Every event is made before anything is sent, so a button that went down always goes up.
    let moved = mouse(CGEventType::MouseMoved, first, CGMouseButton::Left)?;
    let down = mouse(CGEventType::LeftMouseDown, first, CGMouseButton::Left)?;
    let drags: Vec<CGEvent> = route[1..].iter().map(|p| mouse(CGEventType::LeftMouseDragged, *p, CGMouseButton::Left)).collect::<Result<_, _>>()?;
    let up = mouse(CGEventType::LeftMouseUp, last, CGMouseButton::Left)?;
    cancel.check()?;
    moved.post(CGEventTapLocation::HID);
    std::thread::sleep(Duration::from_millis(40));
    down.post(CGEventTapLocation::HID);
    std::thread::sleep(Duration::from_millis(80));
    let mut stopped = false;
    for event in &drags {
        if cancel.is_set() {
            stopped = true;
            break;
        }
        event.post(CGEventTapLocation::HID);
        std::thread::sleep(Duration::from_millis(8));
    }
    std::thread::sleep(Duration::from_millis(60));
    up.post(CGEventTapLocation::HID);
    std::thread::sleep(Duration::from_millis(30));
    if let Some(original) = original {
        let _ = CGDisplay::warp_mouse_cursor_position(CGPoint::new(original.x, original.y));
    }
    if stopped {
        return Err(SourceError::Cancelled);
    }
    Ok("sent".into())
}

fn post_media(code: u16, down: bool) -> bool {
    use objc2::msg_send;
    use objc2::runtime::AnyObject;
    let phase: isize = if down { 0xa } else { 0xb };
    let data1: isize = ((code as isize) << 16) | (phase << 8);
    let flags: usize = (phase << 8) as usize;
    objc2::rc::autoreleasepool(|_| {
        // SAFETY: `+[NSEvent otherEventWithType:...]` with the system-defined type (14) and subtype 8 makes the event a media key makes,
        // and `-[NSEvent CGEvent]` gives its CoreGraphics event, which lives while the NSEvent does (the pool). The argument types are
        // those of the method.
        unsafe {
            let event: *mut AnyObject = msg_send![
                objc2::class!(NSEvent),
                otherEventWithType: 14usize,
                location: NsPoint { x: 0.0, y: 0.0 },
                modifierFlags: flags,
                timestamp: 0.0f64,
                windowNumber: 0isize,
                context: std::ptr::null_mut::<AnyObject>(),
                subtype: 8i16,
                data1: data1,
                data2: -1isize
            ];
            if event.is_null() {
                return false;
            }
            let cg: CgEventRef = msg_send![event, CGEvent];
            if cg.0.is_null() {
                return false;
            }
            CGEventPost(HID_TAP, cg.0 as *mut c_void);
            true
        }
    })
}

fn post_key(code: u16, command: bool) -> Result<(), SourceError> {
    let flags = if command { CGEventFlags::CGEventFlagCommand } else { CGEventFlags::CGEventFlagNull };
    let make = |code: u16, down: bool| CGEvent::new_keyboard_event(MacDesktop::source()?, code, down).map_err(|()| SourceError::failed("macOS would not make a key event."));
    let mut events = Vec::new();
    if command {
        let press = make(KEY_COMMAND, true)?;
        press.set_type(CGEventType::FlagsChanged);
        press.set_flags(flags);
        events.push(press);
    }
    let (down, up) = (make(code, true)?, make(code, false)?);
    down.set_flags(flags);
    up.set_flags(flags);
    events.push(down);
    events.push(up);
    if command {
        let release = make(KEY_COMMAND, false)?;
        release.set_type(CGEventType::FlagsChanged);
        release.set_flags(CGEventFlags::CGEventFlagNull);
        events.push(release);
    }
    for event in &events {
        event.post(CGEventTapLocation::HID);
        std::thread::sleep(Duration::from_millis(12));
    }
    Ok(())
}

pub(super) fn system_key(key: SystemKey, count: u32, cancel: &Cancel) -> Result<String, SourceError> {
    for _ in 0..key.presses(Some(count as i64)) {
        cancel.check()?;
        match key.event() {
            SystemEvent::Media(code) => {
                if !(post_media(code, true) && post_media(code, false)) {
                    return Err(SourceError::failed("The system key could not be sent."));
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            SystemEvent::Key { code, command } => post_key(code, command)?,
        }
    }
    Ok("sent".into())
}

pub(super) fn press_escape() {
    let _ = post_key(KEY_ESCAPE, false);
}

/// The output volume and the mute state from the system's own volume settings. None when the device does not report them.
pub(super) fn output_volume() -> Option<(f64, bool)> {
    let (sender, receiver) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let output = std::process::Command::new("/usr/bin/osascript").args(["-e", "get volume settings"]).output();
        let _ = sender.send(output);
    });
    let output = receiver.recv_timeout(Duration::from_secs(3)).ok()?.ok()?;
    parse_volume(&String::from_utf8_lossy(&output.stdout))
}

pub(super) fn parse_volume(settings: &str) -> Option<(f64, bool)> {
    let field = |name: &str| settings.split(',').find_map(|part| part.trim().strip_prefix(name)).map(|v| v.trim().to_string());
    let level: f64 = field("output volume:")?.parse().ok()?;
    let muted = field("output muted:").is_some_and(|m| m == "true");
    Some((level / 100.0, muted))
}

/// Keeps a CF object of an element together with what the menu bar list said about it.
pub(super) struct MenuItem {
    pub element: Retained,
    pub app: String,
    pub name: String,
    pub pid: u32,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_volume_settings_of_the_system_are_read_as_a_level_and_a_mute_state() {
        assert_eq!(parse_volume("output volume:50, input volume:75, alert volume:100, output muted:false\n"), Some((0.5, false)));
        assert_eq!(parse_volume("output volume:0, input volume:75, alert volume:100, output muted:true"), Some((0.0, true)));
        assert_eq!(parse_volume("output volume:missing value, input volume:75, alert volume:100, output muted:missing value"), None);
    }

    #[test]
    fn a_drag_between_two_points_is_cut_into_steps_of_at_most_24_points() {
        let route = dense(&[Point { x: 0.0, y: 0.0 }, Point { x: 100.0, y: 0.0 }]);
        assert_eq!(route.len(), 6);
        assert_eq!((route[0].x, route[5].x), (0.0, 100.0));
        assert!(route.windows(2).all(|p| (p[1].x - p[0].x).abs() <= 24.0));
    }
}
