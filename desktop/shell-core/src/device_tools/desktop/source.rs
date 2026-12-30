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
#[derive(Debug, Clone, PartialEq, Default)]
pub struct DesktopWindow {
    pub app: String,
    pub title: String,
    /// The system's number for the window, which only the source that made it reads.
    pub id: u64,
    pub pid: u32,
    /// The app's focused window.
    pub focused: bool,
    pub frame: Rect,
    /// The app's bundle id where the system has one. Empty otherwise: the privacy rules then go by the app's name.
    pub bundle_id: String,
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

    // The calls of the voice agent of a server on another computer. A system that cannot answers with the default.

    /// The bundle id of the app of a process. Empty when the system has none.
    fn bundle_id(&self, _pid: u32) -> String {
        String::new()
    }
    /// The page address of a browser window, or None when it is not readable.
    fn window_url(&self, _window: &DesktopWindow) -> Option<String> {
        None
    }
    /// Whether the element with the keyboard focus is a password field. Keys and typed text go to it, so they are refused while it is.
    fn focused_secure(&self) -> bool {
        false
    }

    /// Whether the system lets ironpet take a picture of the screen (Screen Recording on a Mac). `Unknown` for a system with no setting.
    fn picture_permission(&self) -> ScreenPermission {
        ScreenPermission::NotAllowed
    }
    /// Asks the system for the permission to take pictures, which shows its dialog. Only called while `picture_permission` is `NotAllowed`.
    fn request_picture_permission(&self) {}
    /// A picture of the screen without ironpet's own windows (the flame, its label, the outline, the ink and the cards). `nominal` asks
    /// for one pixel to a point, which is enough for a grey print and cheaper.
    fn capture(&self, _target: &ShotTarget, _nominal: bool) -> Result<Shot, SourceError> {
        Err(SourceError::failed(NOT_SUPPORTED))
    }
    /// Moves the pointer to `point` and leaves it there. The first move of a run remembers where the pointer was.
    fn move_pointer(&self, _point: Point, _cancel: &Cancel) -> Result<String, SourceError> {
        Err(SourceError::failed(NOT_SUPPORTED))
    }
    /// Puts the pointer back where `move_pointer` found it, unless the user moved it since. Does nothing when nothing was moved.
    fn restore_pointer(&self) {}
    /// Presses the left button at the first point, moves along the rest and lets go at the last one. A button that went down always goes up.
    fn drag(&self, _path: &[Point], _cancel: &Cancel) -> Result<String, SourceError> {
        Err(SourceError::failed(NOT_SUPPORTED))
    }
    /// Presses a system key (volume, media, Spotlight, Mission Control, the app switcher) `count` times for the keys that repeat.
    fn system_key(&self, _key: SystemKey, _count: u32, _cancel: &Cancel) -> Result<String, SourceError> {
        Err(SourceError::failed(NOT_SUPPORTED))
    }
    /// The output volume, 0 to 1, and whether it is muted. None when the system does not say.
    fn output_volume(&self) -> Option<(f64, bool)> {
        None
    }
    /// Opens the context menu of an element (the ShowMenu action, else a right click at its centre).
    fn show_menu(&self, _handle: u64, _cancel: &Cancel) -> Result<String, SourceError> {
        Err(SourceError::failed(NOT_SUPPORTED))
    }
    /// The menus of the front app and the status items of the menu bar.
    fn menu_bar(&self) -> Result<Vec<MenuBarEntry>, SourceError> {
        Err(SourceError::failed(NOT_SUPPORTED))
    }
    /// Opens the menu bar item `index` of the last `menu_bar` list and reads its menu (or the popover it opened) down `depth` levels.
    fn open_menu_bar_item(&self, _index: usize, _depth: usize, _budget: &Budget, _cancel: &Cancel) -> Result<OpenedMenu, SourceError> {
        Err(SourceError::failed(NOT_SUPPORTED))
    }
    /// Closes the menu `open_menu_bar_item` opened, with Esc, when it is still open.
    fn close_menu(&self, _cancel: &Cancel) {}
    /// The element at a point of the screen, with the process it belongs to. None when nothing is there.
    fn element_at(&self, _point: Point) -> Result<Option<(u32, Node)>, SourceError> {
        Err(SourceError::failed(NOT_SUPPORTED))
    }
}

pub const NOT_SUPPORTED: &str = "This computer cannot do that yet.";

/// What a picture is of.
#[derive(Debug, Clone, PartialEq)]
pub enum ShotTarget {
    /// The display that holds the front window, else the one with the pointer, else the main one.
    Front,
    /// Display `n`, counted from 1.
    Display(usize),
    /// One window, as the system draws it, even when other windows cover it.
    Window { app: Option<String>, title: Option<String> },
    /// A part of a display, in points, at the display's own resolution.
    Region(Rect),
}

/// One picture and where it sits on the screen.
pub struct Shot {
    pub image: image::RgbaImage,
    /// The part of the screen the picture shows, in points.
    pub frame: Rect,
    /// The display it was taken from, in points.
    pub display: Rect,
    /// 1 based, in the order of `displays`.
    pub display_number: usize,
    pub display_count: usize,
    pub pointer: Option<Point>,
}

/// One item of the menu bar: a menu of the front app, or a status item of an app or of the system.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MenuBarEntry {
    pub pid: u32,
    pub app: String,
    pub name: String,
    pub status_item: bool,
}

/// A menu bar item that was opened, and what it showed.
pub struct OpenedMenu {
    pub app: String,
    pub pid: u32,
    pub name: String,
    pub frame: Option<Rect>,
    /// The menu, or the popover's window when the item opened one. Handles stay alive until `release`.
    pub tree: Node,
}

/// A key that goes to the whole system, not to one app.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SystemKey {
    VolumeUp,
    VolumeDown,
    Mute,
    BrightnessUp,
    BrightnessDown,
    PlayPause,
    NextTrack,
    PreviousTrack,
    AppSwitcher,
    Spotlight,
    MissionControl,
}

impl SystemKey {
    pub const ALL: [SystemKey; 11] = [
        SystemKey::VolumeUp,
        SystemKey::VolumeDown,
        SystemKey::Mute,
        SystemKey::BrightnessUp,
        SystemKey::BrightnessDown,
        SystemKey::PlayPause,
        SystemKey::NextTrack,
        SystemKey::PreviousTrack,
        SystemKey::AppSwitcher,
        SystemKey::Spotlight,
        SystemKey::MissionControl,
    ];

    pub fn name(self) -> &'static str {
        match self {
            SystemKey::VolumeUp => "volume_up",
            SystemKey::VolumeDown => "volume_down",
            SystemKey::Mute => "mute",
            SystemKey::BrightnessUp => "brightness_up",
            SystemKey::BrightnessDown => "brightness_down",
            SystemKey::PlayPause => "play_pause",
            SystemKey::NextTrack => "next_track",
            SystemKey::PreviousTrack => "previous_track",
            SystemKey::AppSwitcher => "app_switcher",
            SystemKey::Spotlight => "spotlight",
            SystemKey::MissionControl => "mission_control",
        }
    }

    /// "Volume Down" and "volume-down" are `volume_down`.
    pub fn parse(raw: &str) -> Option<SystemKey> {
        let name = raw.trim().to_lowercase().replace(['-', ' '], "_");
        Self::ALL.into_iter().find(|k| k.name() == name)
    }

    /// Volume and brightness repeat with `count`. The others press once.
    pub fn repeats(self) -> bool {
        matches!(self, SystemKey::VolumeUp | SystemKey::VolumeDown | SystemKey::BrightnessUp | SystemKey::BrightnessDown)
    }

    pub fn presses(self, count: Option<i64>) -> u32 {
        if self.repeats() {
            count.unwrap_or(1).clamp(1, 16) as u32
        } else {
            1
        }
    }

    pub fn reads_volume(self) -> bool {
        matches!(self, SystemKey::VolumeUp | SystemKey::VolumeDown | SystemKey::Mute)
    }

    pub fn spoken(self) -> &'static str {
        match self {
            SystemKey::VolumeUp => "volume up",
            SystemKey::VolumeDown => "volume down",
            SystemKey::Mute => "mute",
            SystemKey::BrightnessUp => "brightness up",
            SystemKey::BrightnessDown => "brightness down",
            SystemKey::PlayPause => "play or pause",
            SystemKey::NextTrack => "next track",
            SystemKey::PreviousTrack => "previous track",
            SystemKey::AppSwitcher => "the app switcher",
            SystemKey::Spotlight => "Spotlight",
            SystemKey::MissionControl => "Mission Control",
        }
    }

    /// What the system gets: a media key by its NX key code, or a key code with the modifiers held.
    pub fn event(self) -> SystemEvent {
        match self {
            SystemKey::VolumeUp => SystemEvent::Media(0),
            SystemKey::VolumeDown => SystemEvent::Media(1),
            SystemKey::BrightnessUp => SystemEvent::Media(2),
            SystemKey::BrightnessDown => SystemEvent::Media(3),
            SystemKey::Mute => SystemEvent::Media(7),
            SystemKey::PlayPause => SystemEvent::Media(16),
            SystemKey::NextTrack => SystemEvent::Media(17),
            SystemKey::PreviousTrack => SystemEvent::Media(18),
            SystemKey::Spotlight => SystemEvent::Key { code: 49, command: true },
            SystemKey::MissionControl => SystemEvent::Key { code: 160, command: false },
            SystemKey::AppSwitcher => SystemEvent::Key { code: 48, command: true },
        }
    }
}

/// The event a system key posts.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SystemEvent {
    /// A media or brightness key (`NSSystemDefined`, subtype 8), by its NX key code.
    Media(u16),
    /// A key code, with Command held.
    Key { code: u16, command: bool },
}
