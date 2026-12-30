//! What the desktop tools need from the system, as one trait. The app has one implementation for each system (Accessibility on a
//! Mac, UI Automation on Windows), a test has a fake. Every call may block for seconds. Nothing here knows which tool asked.

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use super::keys::KeyStroke;
use crate::device_tools::screen::ScreenPermission;

/// A rectangle in the system's screen space: points on a Mac, physical pixels on Windows, the origin at the top left of the main display.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    pub fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self { x, y, width, height }
    }

    pub fn center(&self) -> Point {
        Point { x: self.x + self.width / 2.0, y: self.y + self.height / 2.0 }
    }

    pub fn contains(&self, point: Point) -> bool {
        point.x >= self.x && point.y >= self.y && point.x < self.x + self.width && point.y < self.y + self.height
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

/// Whether this computer lets ironpet read and operate other apps.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DesktopSupport {
    Available,
    /// Nothing, for the reason in the text. The tools are not listed and the Permissions page shows the reason.
    Unavailable(String),
}

/// One window of an app, as the system lists them: the top of the stack first.
#[derive(Debug, Clone, PartialEq)]
pub struct DesktopWindow {
    pub app: String,
    pub title: String,
    /// The system's number for the window, which only the source that made it reads.
    pub id: u64,
    pub pid: u32,
    /// The app's focused window.
    pub focused: bool,
    pub frame: Rect,
}

/// Where a read starts.
#[derive(Debug, Clone)]
pub enum Root {
    Window(DesktopWindow),
    /// An element the source gave out before, by its handle.
    Handle(u64),
}

/// One element of an app. A source gives each element a handle that it keeps alive until `release`.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct Node {
    pub handle: u64,
    /// The system's own name for the role: `AXButton` on a Mac, the control type (`Button`) on Windows.
    pub role: String,
    pub subrole: Option<String>,
    pub name: Option<String>,
    /// The value. None for a password field, whatever it holds.
    pub value: Option<String>,
    /// A password field: its value is never read.
    pub secure: bool,
    pub enabled: bool,
    pub focused: bool,
    pub frame: Option<Rect>,
    /// The children that were read. Fewer than `child_count` when the depth ran out or the budget did.
    pub children: Vec<Node>,
    pub child_count: usize,
}

/// How much one read may walk: a number of elements and a time. It guards memory and time, it is not a policy.
pub struct Budget {
    max_elements: usize,
    deadline: Instant,
    used: AtomicUsize,
    stopped: AtomicBool,
}

impl Budget {
    pub fn new(max_elements: usize, time: Duration) -> Self {
        Self { max_elements, deadline: Instant::now() + time, used: AtomicUsize::new(0), stopped: AtomicBool::new(false) }
    }

    /// Counts one element. False when the walk has to stop, which is remembered.
    pub fn take(&self) -> bool {
        if self.stopped.load(Ordering::SeqCst) {
            return false;
        }
        if self.used.load(Ordering::SeqCst) >= self.max_elements || Instant::now() >= self.deadline {
            self.stopped.store(true, Ordering::SeqCst);
            return false;
        }
        self.used.fetch_add(1, Ordering::SeqCst);
        true
    }

    pub fn used(&self) -> usize {
        self.used.load(Ordering::SeqCst)
    }

    pub fn stopped(&self) -> bool {
        self.stopped.load(Ordering::SeqCst)
    }
}

/// Tells a running call to stop. A call sets it when the agent was told it timed out, and the service sets it when Desktop control goes
/// off or the channel closes. A source checks it before each input it injects (each pointer move and button-down, each key combo, each
/// chunk of typed text) and sends nothing more once it is set. It always finishes a button-down it started with the button-up.
#[derive(Debug, Default, Clone)]
pub struct Cancel {
    state: std::sync::Arc<CancelState>,
}

#[derive(Debug, Default)]
struct CancelState {
    set: AtomicBool,
    reason: Mutex<String>,
}

impl Cancel {
    pub fn new() -> Self {
        Self::default()
    }

    /// Sets it. The first reason stays.
    pub fn stop(&self, reason: &str) {
        let mut held = self.state.reason.lock().unwrap_or_else(|e| e.into_inner());
        if !self.state.set.load(Ordering::SeqCst) {
            *held = reason.to_string();
            self.state.set.store(true, Ordering::SeqCst);
        }
    }

    pub fn is_set(&self) -> bool {
        self.state.set.load(Ordering::SeqCst)
    }

    /// The reason, which is already in place whenever `is_set` is true.
    pub fn reason(&self) -> String {
        self.state.reason.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// `Err(Cancelled)` once it is set, for a check before an input.
    pub fn check(&self) -> Result<(), SourceError> {
        if self.is_set() {
            Err(SourceError::Cancelled)
        } else {
            Ok(())
        }
    }
}

/// Why the system did not do what a tool asked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SourceError {
    /// The element no longer exists, or the system no longer knows the handle.
    Gone,
    /// The target belongs to a process that runs with more rights than ironpet (Windows, administrator).
    Elevated,
    /// Windows shows a screen no program can operate (a UAC prompt, the lock screen).
    SecureDesktop,
    /// The app could not be brought to the front, or the front window is not the one that was asked for.
    NotInFront,
    /// The element is part of ironpet's own windows.
    OwnWindow,
    /// The call was told to stop (see `Cancel`) and sent nothing more.
    Cancelled,
    /// Anything else, as a sentence the agent can act on.
    Failed(String),
}

impl SourceError {
    pub fn failed(text: impl Into<String>) -> Self {
        Self::Failed(text.into())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MouseButton {
    Left,
    Right,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Direction {
    Up,
    Down,
    Left,
    Right,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MouseKind {
    Click { button: MouseButton, count: u8, modifiers: super::keys::Modifiers },
    Scroll { direction: Direction, lines: u32 },
}

/// How a text got into an element, and what the element held before and after, so the tool can tell whether it landed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TypeMethod {
    /// Replaced the selection at the caret through the system's own text interface.
    Caret,
    /// Set the whole value to the old text plus the new.
    AppendedValue,
    /// Sent as key events.
    KeyEvents,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Typed {
    pub method: TypeMethod,
    /// The value before, or None when it cannot be read (a password field, an element with no value).
    pub before: Option<String>,
    pub after: Option<String>,
}

/// Reads and operates the apps of this computer. All of it is blocking.
pub trait DesktopSource: Send + Sync {
    /// Whether this computer can do it at all. Cheap: it may be read on every list.
    fn support(&self) -> DesktopSupport;
    /// Whether the system lets ironpet do it. Only macOS has a setting that says so. Cheap.
    fn permission(&self) -> ScreenPermission;
    /// Asks the system for the permission, which shows its dialog. Only called while `permission` is `NotAllowed`.
    fn request(&self);
    /// The process id of ironpet itself.
    fn own_pid(&self) -> u32;
    /// Every window, ironpet's own included (the caller leaves them out), the top of the stack first.
    fn windows(&self) -> Result<Vec<DesktopWindow>, SourceError>;
    /// The process id of the app in front.
    fn frontmost_pid(&self) -> Option<u32>;
    /// The process id of the topmost window at a point of the screen.
    fn window_at(&self, point: Point) -> Option<u32>;
    /// Reads `root` down `depth` levels (1 is the root alone) and at most what `budget` allows.
    fn tree(&self, root: &Root, depth: usize, budget: &Budget) -> Result<Node, SourceError>;
    /// Where an element is now.
    fn frame(&self, handle: u64) -> Result<Rect, SourceError>;
    /// Presses an element. The answer says what was done.
    fn press(&self, handle: u64, cancel: &Cancel) -> Result<String, SourceError>;
    fn set_value(&self, handle: u64, text: &str, cancel: &Cancel) -> Result<(), SourceError>;
    /// Focuses the element and puts `text` at its caret.
    fn type_text(&self, handle: u64, text: &str, cancel: &Cancel) -> Result<Typed, SourceError>;
    /// Gives an element the keyboard focus, or raises a window. The answer says what was done.
    fn focus(&self, handle: u64, cancel: &Cancel) -> Result<String, SourceError>;
    /// Brings the app of `window` to the front with that window on top, and checks that it is in front.
    fn bring_to_front(&self, window: &DesktopWindow) -> Result<(), SourceError>;
    /// Presses a key or a combo in the app in front.
    fn send_key(&self, stroke: &KeyStroke, cancel: &Cancel) -> Result<String, SourceError>;
    /// Moves the pointer to `point`, does what `kind` says, and puts the pointer back.
    fn send_mouse(&self, point: Point, kind: &MouseKind, cancel: &Cancel) -> Result<String, SourceError>;
    /// Lets go of the elements behind these handles.
    fn release(&self, handles: &[u64]);
    /// Opens an app by name, or brings it to the front when it runs. The answer says what happened. A system that cannot says so.
    fn open_app(&self, _name: &str) -> Result<String, SourceError> {
        Err(SourceError::failed("This computer cannot open an app by name."))
    }
    /// Opens a web address in `browser` (an app name), or in the default browser.
    fn open_url(&self, _url: &str, _browser: Option<&str>) -> Result<String, SourceError> {
        Err(SourceError::failed("This computer cannot open a web address."))
    }
    /// The frames of the displays, in the same space as every other frame here. Empty when the system cannot say.
    fn displays(&self) -> Vec<Rect> {
        Vec::new()
    }
}
