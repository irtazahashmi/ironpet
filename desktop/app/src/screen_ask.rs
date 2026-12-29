//! "Ask about front window" and "Ask about a region" (macOS): a global shortcut takes a picture on this computer and attaches it to the
//! chat, with nothing sent. The picture is taken here, never on the server, so it shows the computer in use whichever computer the
//! server runs on. It reaches the server only as an upload of the attached file, as the attach button does.
//!
//! The capture, and `screencapture -i` which waits for the person, run off the main thread. The chat opens and the file attaches on the
//! main thread afterwards. The choices are pure functions, tested without a screen.

use std::cell::RefCell;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, Ordering};

use gpui::{App, Entity};
use ironpet_shell_core::device_tools::screen::WindowInfo;
use ironpet_shell_core::notify::Target;

use crate::screen_capture::macos::{self, WindowRecord};
use crate::state::{AppState, ChatRequest};
use crate::windows::{open_target, Windows};

/// How many pictures stay in the folder, as on the Mac.
const KEEP: usize = 30;

/// True while a picture is being taken.
static BUSY: AtomicBool = AtomicBool::new(false);

/// What a press came to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Asked {
    /// A picture was taken: attach it.
    Attach(PathBuf),
    /// The person cancelled, or the system gave no picture. Nothing happens.
    Nothing,
    /// Screen Recording is not allowed. The chat opens with a notice and a button.
    NeedsPermission,
}

/// The outcome of a capture: `file` is the picture when one exists.
pub fn outcome(permission_allowed: bool, file: Option<PathBuf>) -> Asked {
    if !permission_allowed {
        return Asked::NeedsPermission;
    }
    match file {
        Some(file) => Asked::Attach(file),
        None => Asked::Nothing,
    }
}

/// The window to picture: the first of the list (frontmost first) that is an ordinary window (layer 0) with a size and does not belong
/// to ironpet, so ironpet's own chat and pet are never the picture.
pub fn front_window(records: &[WindowRecord], own_pid: u32) -> Option<u64> {
    records.iter().find(|r| r.layer == 0 && r.bounds.2 > 0.0 && r.bounds.3 > 0.0 && r.pid != own_pid).map(|r| r.id)
}

/// The arguments of the region capture: interactive, without the shutter sound, into `file`.
pub fn region_args(file: &Path) -> Vec<String> {
    vec!["-i".into(), "-x".into(), file.to_string_lossy().into_owned()]
}

/// Where the pictures go: the temp folder, as the Mac keeps them out of the data folder.
pub fn screenshots_dir() -> PathBuf {
    std::env::temp_dir().join("ironpet-screenshots")
}

fn new_file(dir: &Path) -> PathBuf {
    dir.join(format!("screen-{}.png", chrono::Local::now().format("%Y-%m-%dT%H-%M-%S-%3f")))
}

/// Deletes the oldest pictures so `keep` stay. The names sort by time.
pub fn prune(dir: &Path, keep: usize) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    let mut files: Vec<PathBuf> = entries.filter_map(|e| e.ok()).map(|e| e.path()).filter(|p| p.extension().is_some_and(|x| x == "png")).collect();
    files.sort();
    files.reverse();
    for old in files.into_iter().skip(keep) {
        let _ = std::fs::remove_file(old);
    }
}

/// Takes the picture. Runs off the main thread.
fn run(region: bool, own_pid: u32, allowed: bool) -> Asked {
    if !allowed {
        return outcome(false, None);
    }
    let dir = screenshots_dir();
    if std::fs::create_dir_all(&dir).is_err() {
        return Asked::Nothing;
    }
    // One less than KEEP, so the new picture makes KEEP.
    prune(&dir, KEEP - 1);
    let file = new_file(&dir);
    let taken = if region { capture_region(&file) } else { capture_front_window(&file, own_pid) };
    outcome(true, taken.then_some(file).filter(|f| f.exists()))
}

fn capture_region(file: &Path) -> bool {
    // Give the windows a moment to leave the screen before the selection starts.
    std::thread::sleep(std::time::Duration::from_millis(250));
    // Blocks until the person has chosen an area or pressed Esc. A cancelled selection writes no file.
    std::process::Command::new("/usr/sbin/screencapture").args(region_args(file)).status().is_ok_and(|s| s.success())
}

fn capture_front_window(file: &Path, own_pid: u32) -> bool {
    let Ok(records) = macos::window_records() else { return false };
    let Some(id) = front_window(&records, own_pid) else { return false };
    let Some(record) = records.iter().find(|r| r.id == id) else { return false };
    let window = WindowInfo { app: record.app.clone(), title: record.title.clone(), id };
    let source = crate::screen_capture::system_source();
    match source.capture_window(&window) {
        Ok(image) => image.save_with_format(file, image::ImageFormat::Png).is_ok(),
        Err(e) => {
            eprintln!("ironpet: Ask about front window: {e}");
            false
        }
    }
}

/// Hides every window of the app, or shows them again without making the app active, so a region picture holds no ironpet window and
/// the app that had the focus keeps it.
fn set_windows_hidden(hidden: bool) {
    use objc2::msg_send;
    use objc2::runtime::{AnyClass, AnyObject};
    // SAFETY: NSApplication is linked by GPUI, `sharedApplication` always answers, and this runs on the main thread.
    unsafe {
        let Some(class) = AnyClass::get(c"NSApplication") else { return };
        let app: *mut AnyObject = msg_send![class, sharedApplication];
        if app.is_null() {
            return;
        }
        if hidden {
            let _: () = msg_send![app, hide: std::ptr::null_mut::<AnyObject>()];
        } else {
            let _: () = msg_send![app, unhideWithoutActivation];
        }
    }
}

/// A press of one of the two shortcuts. Takes the picture off the main thread, then opens the chat and queues the request for it.
pub fn press(cx: &mut App, state: &Entity<AppState>, windows: &Rc<RefCell<Windows>>, region: bool) {
    // A second press while a capture runs (a region selection waits for the person) would start a second selection and unhide too early.
    if BUSY.swap(true, Ordering::SeqCst) {
        return;
    }
    let allowed = macos::allowed();
    if !allowed {
        // Shows the system's dialog the first time. Later it does nothing, and the notice's button opens the page.
        core_graphics::access::ScreenCaptureAccess.request();
    }
    let hide = region && allowed;
    if hide {
        set_windows_hidden(true);
    }
    let (state, windows) = (state.clone(), windows.clone());
    let own_pid = std::process::id();
    cx.spawn(async move |cx| {
        let asked = cx.background_executor().spawn(async move { run(region, own_pid, allowed) }).await;
        cx.update(|cx| {
            BUSY.store(false, Ordering::SeqCst);
            if hide {
                set_windows_hidden(false);
            }
            let request = match asked {
                Asked::Attach(file) => ChatRequest::Attach(file),
                Asked::NeedsPermission => ChatRequest::ScreenPermission,
                Asked::Nothing => return,
            };
            state.update(cx, |s, cx| {
                s.chat_requests.push(request);
                cx.notify();
            });
            open_target(cx, &state, &windows, Target::Chat);
        });
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use super::*;

    fn record(id: u64, pid: u32, layer: i64, size: (f64, f64)) -> WindowRecord {
        WindowRecord { app: "App".into(), title: String::new(), id, pid, layer, alpha: 1.0, bounds: (0.0, 0.0, size.0, size.1) }
    }

    #[test]
    fn the_front_window_is_the_first_ordinary_one_with_a_size_that_is_not_ironpets() {
        let own = 7;
        let records = [
            record(1, own, 0, (400.0, 300.0)),   // ironpet's chat, in front
            record(2, 50, 25, (1440.0, 24.0)),   // the menu bar, another layer
            record(3, 50, 0, (0.0, 0.0)),        // no size
            record(4, 60, 0, (800.0, 600.0)),    // the one to take
            record(5, 70, 0, (800.0, 600.0)),
        ];
        assert_eq!(front_window(&records, own), Some(4));
        assert_eq!(front_window(&records[..3], own), None);
        assert_eq!(front_window(&[], own), None);
    }

    #[test]
    fn a_picture_attaches_and_nothing_is_sent_or_opened_without_one() {
        let file = PathBuf::from("/tmp/screen.png");
        assert_eq!(outcome(true, Some(file.clone())), Asked::Attach(file.clone()));
        // Esc on the selection: no file, so no attach request and no chat.
        assert_eq!(outcome(true, None), Asked::Nothing);
        // No permission: no capture result is used, whatever a file says.
        assert_eq!(outcome(false, Some(file)), Asked::NeedsPermission);
        assert_eq!(outcome(false, None), Asked::NeedsPermission);
    }

    #[test]
    fn the_region_runs_screencapture_interactively_and_quiet_into_the_file() {
        let file = screenshots_dir().join("screen-x.png");
        let args = region_args(&file);
        assert_eq!(args[..2], ["-i", "-x"]);
        assert_eq!(args[2], file.to_string_lossy());
        assert!(file.starts_with(std::env::temp_dir().join("ironpet-screenshots")));
        assert_eq!(new_file(&screenshots_dir()).extension().and_then(|e| e.to_str()), Some("png"));
    }

    #[test]
    fn only_the_newest_pictures_stay() {
        let dir = tempfile::tempdir().unwrap();
        for n in 0..35 {
            std::fs::write(dir.path().join(format!("screen-{n:02}.png")), b"x").unwrap();
        }
        std::fs::write(dir.path().join("notes.txt"), b"x").unwrap();
        prune(dir.path(), KEEP);
        let mut left: Vec<String> = std::fs::read_dir(dir.path()).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into_owned()).collect();
        left.sort();
        assert_eq!(left.iter().filter(|n| n.ends_with(".png")).count(), KEEP);
        assert!(left.contains(&"screen-34.png".to_string()) && !left.contains(&"screen-00.png".to_string()));
        assert!(left.contains(&"notes.txt".to_string()));
    }
}
