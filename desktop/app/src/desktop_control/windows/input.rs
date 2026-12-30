//! The pointer, drags, system keys and the displays, on Windows. The events come from `input_plan`, which a fake sink tests on any
//! system. This file turns them into `SendInput` calls and reads the displays.
//!
use std::mem::{size_of, zeroed};
use std::ptr::{null, null_mut};
use std::sync::Mutex;
use std::time::Duration;

use ironpet_shell_core::desktop_coords::{Display, PxRect};
use ironpet_shell_core::device_tools::desktop::{Cancel, Point, SourceError};
use windows_sys::core::BOOL;
use windows_sys::Win32::Foundation::{LPARAM, POINT, RECT, TRUE};
use windows_sys::Win32::Graphics::Gdi::{EnumDisplayMonitors, GetMonitorInfoW, HDC, HMONITOR, MONITORINFO};
use windows_sys::Win32::System::Threading::GetCurrentProcessId;
use windows_sys::Win32::UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
    INPUT, KEYEVENTF_KEYUP, MOUSEEVENTF_ABSOLUTE, MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MOVE, MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP,
    MOUSEEVENTF_VIRTUALDESK,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    GetAncestor, GetCursorPos, GetSystemMetrics, SetCursorPos, WindowFromPoint, GA_ROOT, MONITORINFOF_PRIMARY, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN,
    SM_YVIRTUALSCREEN,
};

use super::{blocked, foreground, key_input, mouse_input, pid_of_window, send};
use crate::desktop_control::input_plan::{self, Button, Event, InputSink};
use crate::screen_capture::aware;

/// Sends events with `SendInput`: absolute moves over the virtual desktop, buttons and keys.
pub(super) struct SendInputSink;

fn to_input(event: &Event) -> INPUT {
    match *event {
        Event::MoveTo { x, y } => mouse_input(x, y, 0, MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK),
        Event::Down(Button::Left) => mouse_input(0, 0, 0, MOUSEEVENTF_LEFTDOWN),
        Event::Up(Button::Left) => mouse_input(0, 0, 0, MOUSEEVENTF_LEFTUP),
        Event::Down(Button::Right) => mouse_input(0, 0, 0, MOUSEEVENTF_RIGHTDOWN),
        Event::Up(Button::Right) => mouse_input(0, 0, 0, MOUSEEVENTF_RIGHTUP),
        Event::Key { vk, up } => key_input(vk, 0, if up { KEYEVENTF_KEYUP } else { 0 }),
    }
}

impl InputSink for SendInputSink {
    fn send(&mut self, events: &[Event]) -> Result<(), SourceError> {
        let inputs: Vec<INPUT> = events.iter().map(to_input).collect();
        send(&inputs)
    }

    fn pause(&mut self, time: Duration) {
        std::thread::sleep(time);
    }
}

/// The displays in physical pixels of the virtual screen with their scale, the primary one first (the order of the screen tool's list).
pub(super) fn displays() -> Vec<Display> {
    unsafe extern "system" fn each(monitor: HMONITOR, _: HDC, _: *mut RECT, data: LPARAM) -> BOOL {
        // SAFETY: `data` is the `Vec` that `displays` passes, alive for the whole enumeration.
        let found = unsafe { &mut *(data as *mut Vec<(bool, Display)>) };
        // SAFETY: an all-zero MONITORINFO with its size set is what the call expects.
        let mut info: MONITORINFO = unsafe { zeroed() };
        info.cbSize = size_of::<MONITORINFO>() as u32;
        // SAFETY: `info` is valid for the call.
        if unsafe { GetMonitorInfoW(monitor, &mut info) } != 0 {
            let (mut dpi_x, mut dpi_y) = (96u32, 96u32);
            // SAFETY: both out pointers are valid. A failure keeps 96, which is 100 %.
            let ok = unsafe { GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut dpi_x, &mut dpi_y) } == 0;
            let scale = if ok { f64::from(dpi_x) / 96.0 } else { 1.0 };
            let r = info.rcMonitor;
            let frame = PxRect::new(f64::from(r.left), f64::from(r.top), f64::from(r.right - r.left), f64::from(r.bottom - r.top));
            found.push((info.dwFlags & MONITORINFOF_PRIMARY != 0, Display::new(frame, scale)));
        }
        TRUE
    }
    aware();
    let mut found: Vec<(bool, Display)> = Vec::new();
    // SAFETY: the callback only reads `found`, which outlives the call.
    unsafe { EnumDisplayMonitors(null_mut(), null(), Some(each), &mut found as *mut _ as LPARAM) };
    found.sort_by_key(|(primary, _)| !*primary);
    found.into_iter().map(|(_, display)| display).collect()
}

/// The virtual screen: what `MOUSEEVENTF_VIRTUALDESK` positions are relative to.
pub(super) fn virtual_screen() -> Result<PxRect, SourceError> {
    aware();
    // SAFETY: documented calls with metrics ids.
    let (x, y, w, h) = unsafe { (GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN), GetSystemMetrics(SM_CXVIRTUALSCREEN), GetSystemMetrics(SM_CYVIRTUALSCREEN)) };
    if w <= 1 || h <= 1 {
        return Err(SourceError::failed("Windows reports no screen. This session may have no desktop."));
    }
    Ok(PxRect::new(f64::from(x), f64::from(y), f64::from(w), f64::from(h)))
}

/// The refusals every pointer action shares: the window under the point is ironpet's own or runs as administrator, or the secure
/// desktop is up.
fn check_target(point: Point) -> Result<(), SourceError> {
    aware();
    // SAFETY: documented calls with a point and a window handle.
    let pid = unsafe {
        let hwnd = WindowFromPoint(POINT { x: point.x.round() as i32, y: point.y.round() as i32 });
        if hwnd.is_null() {
            None
        } else {
            let root = GetAncestor(hwnd, GA_ROOT);
            Some(pid_of_window(if root.is_null() { hwnd } else { root }))
        }
    };
    if let Some(pid) = pid {
        // SAFETY: a documented call with no arguments.
        if pid == unsafe { GetCurrentProcessId() } {
            return Err(SourceError::OwnWindow);
        }
        if blocked(pid) {
            return Err(SourceError::Elevated);
        }
    }
    if foreground().is_none() {
        return Err(SourceError::SecureDesktop);
    }
    Ok(())
}

/// Runs `action` and puts the pointer back where it was, as `send_mouse` does for a click.
fn keeping_pointer<T>(action: impl FnOnce() -> Result<T, SourceError>) -> Result<T, SourceError> {
    let mut original = POINT { x: 0, y: 0 };
    // SAFETY: `original` is a valid out pointer.
    let have_original = unsafe { GetCursorPos(&mut original) } != 0;
    let result = action();
    if have_original {
        std::thread::sleep(Duration::from_millis(40));
        // SAFETY: a documented call.
        unsafe { SetCursorPos(original.x, original.y) };
    }
    result
}

/// Where the pointer was before the first `move_pointer` of a run, and where the last one left it.
static MOVED: Mutex<Option<((i32, i32), (i32, i32))>> = Mutex::new(None);

pub(super) fn cursor() -> Option<(i32, i32)> {
    let mut at = POINT { x: 0, y: 0 };
    // SAFETY: `at` is a valid out pointer.
    (unsafe { GetCursorPos(&mut at) } != 0).then_some((at.x, at.y))
}

/// Whether the pointer is where the agent left it, give or take what a display's rounding does. A user who moved it is somewhere else.
fn still_there(left: (i32, i32), now: (i32, i32)) -> bool {
    (left.0 - now.0).abs() <= 3 && (left.1 - now.1).abs() <= 3
}

/// Moves the pointer to `point` (physical pixels) and leaves it there, so the app under it sees a hover. The first move of a run
/// remembers where the pointer was.
pub(super) fn move_pointer(point: Point, cancel: &Cancel) -> Result<String, SourceError> {
    cancel.check()?;
    check_target(point)?;
    let before = cursor();
    input_plan::pointer_move(&mut SendInputSink, virtual_screen()?, point.x, point.y)?;
    if let Some(here) = cursor() {
        let mut moved = MOVED.lock().unwrap_or_else(|e| e.into_inner());
        match (moved.as_mut(), before) {
            (Some((_, left)), _) => *left = here,
            (None, Some(original)) => *moved = Some((original, here)),
            (None, None) => {}
        }
    }
    Ok("moved".into())
}

/// Puts the pointer back where the first `move_pointer` found it, unless the user moved it since. Does nothing when nothing was moved.
pub(super) fn restore_pointer() {
    let moved = MOVED.lock().unwrap_or_else(|e| e.into_inner()).take();
    if let (Some((original, left)), Some(now)) = (moved, cursor()) {
        if still_there(left, now) {
            // SAFETY: a documented call.
            unsafe { SetCursorPos(original.0, original.1) };
        }
    }
}

/// Presses and releases Esc, which closes one level of an open menu.
pub(super) fn press_escape() {
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::VK_ESCAPE;
    let _ = send(&[key_input(VK_ESCAPE, 0, 0), key_input(VK_ESCAPE, 0, KEYEVENTF_KEYUP)]);
}

/// Presses the left button at the first point, moves along the path and lets go at the last. The pointer goes back afterwards.
pub(super) fn drag_along(path: &[Point], cancel: &Cancel) -> Result<String, SourceError> {
    cancel.check()?;
    let (Some(first), Some(last)) = (path.first(), path.last()) else {
        return Err(SourceError::failed("A drag needs a path of at least two points."));
    };
    check_target(*first)?;
    check_target(*last)?;
    let screen = virtual_screen()?;
    let points: Vec<(f64, f64)> = path.iter().map(|p| (p.x, p.y)).collect();
    keeping_pointer(|| input_plan::drag(&mut SendInputSink, screen, &points, cancel))?;
    Ok("dragged".into())
}

/// Right-clicks at `point`, the way to a context menu when the element has no `ShowContextMenu`. The pointer goes back afterwards.
pub(super) fn right_click_at(point: Point, cancel: &Cancel) -> Result<String, SourceError> {
    cancel.check()?;
    check_target(point)?;
    let screen = virtual_screen()?;
    keeping_pointer(|| input_plan::right_click(&mut SendInputSink, screen, point.x, point.y, cancel))?;
    Ok("right-clicked".into())
}

/// Presses a system key (`volume_up`, `mute`, `play_pause`, `mission_control` as Win+Tab, `spotlight` as Win+S and the others of
/// `input_plan::SYSTEM_KEYS`). Needs no front app, but not the secure desktop.
pub(super) fn press_system_key(name: &str, count: u32) -> Result<String, SourceError> {
    if foreground().is_none() {
        return Err(SourceError::SecureDesktop);
    }
    input_plan::system_key(&mut SendInputSink, name, count)
}

#[cfg(test)]
mod tests {
    use super::still_there;

    #[test]
    fn a_pointer_a_few_pixels_off_is_still_where_the_agent_left_it_and_one_far_off_is_not() {
        assert!(still_there((100, 100), (100, 100)));
        assert!(still_there((100, 100), (102, 98)));
        assert!(!still_there((100, 100), (110, 100)));
        assert!(!still_there((100, 100), (100, 120)));
    }
}
