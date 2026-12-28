//! The screen tool, `screen_capture`. With "Screen" on, a server's agent gets a picture of one display of this computer, or of one window,
//! as an MCP image block. This module holds the tool and its rules. The app takes the picture itself through the `ScreenSource` trait,
//! one implementation for each system.
//!
//! - The switch file is read on every list and every call. Nothing here writes it.
//! - A picture shows whatever is on the screen, passwords and messages included. ironpet blurs and filters nothing.
//! - The picture is a JPEG of at most 675,000 bytes, so its base64 and the frame around it stay under the channel's 1 MiB. The longest
//!   side is at most 1920 px. A bigger JPEG is tried again at quality 70, 60 and 50, and then at three quarters of the size, down to a
//!   longest side of 640 px.
//! - The log row has the tool and "display 1" or "window <app>: <title>", never the picture.

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::Engine;
use image::codecs::jpeg::JpegEncoder;
use image::imageops::{self, FilterType};
use image::{ExtendedColorType, ImageEncoder, RgbImage, RgbaImage};
use serde_json::{json, Map, Value};

use super::groups::Group;
use super::host::{os_name, Answer, Context, Handler};
use super::log::{Log, Row};
use super::switch::SwitchStore;
use super::text;
use crate::setup::Platform;

pub const SCREEN_CAPTURE: &str = "screen_capture";
/// The most bytes of the JPEG. Its base64 is 4/3 of that, 900,000 characters, and the frame's JSON around it is a few hundred bytes.
pub const MAX_JPEG_BYTES: usize = 675_000;
/// The longest side of the first picture, in pixels.
pub const MAX_SIDE: u32 = 1920;
/// The longest side of the last try, in pixels.
pub const MIN_SIDE: u32 = 640;
/// The JPEG qualities tried at each size, best first.
pub const QUALITIES: [u8; 4] = [80, 70, 60, 50];
/// The windows an error lists.
pub const MAX_LISTED_WINDOWS: usize = 20;
/// How long a call waits for the system to give a picture. A portal may ask the person at the computer first.
pub const CAPTURE_TIMEOUT: Duration = Duration::from_secs(60);
/// A call that finds this many earlier ones still waiting for the system answers at once and starts nothing more.
const MAX_STUCK: usize = 2;
/// The most characters of a system error in a result.
const MAX_ERROR_CHARS: usize = 200;

/// Whether the system lets ironpet capture the screen. Only macOS has a setting that says so.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ScreenPermission {
    Allowed,
    NotAllowed,
    /// This system has no setting to read (Windows, X11) or asks at the first capture (a Wayland portal).
    #[default]
    Unknown,
}

/// What this computer can capture.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Support {
    /// A display or one window.
    Full,
    /// A display only. Wayland has no common way for one app to pick another's window.
    DisplayOnly,
    /// Nothing, for the reason in the text. The tool is not listed and the Permissions page shows the reason.
    Unavailable(String),
}

/// The platform decision for Linux: X11 captures displays and windows, Wayland captures a display through the desktop portal, and
/// Wayland with no portal that answers captures nothing.
pub fn linux_support(wayland: bool, portal_answers: bool) -> Support {
    match (wayland, portal_answers) {
        (false, _) => Support::Full,
        (true, true) => Support::DisplayOnly,
        (true, false) => Support::Unavailable(
            "This computer runs Wayland and no desktop portal answered, so ironpet has no way to take a screen picture. Install xdg-desktop-portal and the portal of your desktop, then restart ironpet.".into(),
        ),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DisplayInfo {
    pub width: u32,
    pub height: u32,
}

/// One open window. `id` is the system's number for it, which only the `ScreenSource` that made it reads.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WindowInfo {
    pub app: String,
    pub title: String,
    pub id: u64,
}

/// Takes pictures of this computer. The app has one for each system, a test has a fake. Every call may block for seconds.
pub trait ScreenSource: Send + Sync {
    /// What this computer can capture. Cheap: it may be read on every list.
    fn support(&self) -> Support;
    /// Whether the system lets ironpet capture. Cheap.
    fn permission(&self) -> ScreenPermission;
    /// Asks the system for the permission, which shows its dialog. Only called while `permission` is `NotAllowed`.
    fn request(&self);
    /// The displays, the main one first.
    fn displays(&self) -> Result<Vec<DisplayInfo>, String>;
    /// The open windows with a title, the frontmost first.
    fn windows(&self) -> Result<Vec<WindowInfo>, String>;
    /// The picture of display `index`, counted from 0.
    fn capture_display(&self, index: usize) -> Result<RgbaImage, String>;
    fn capture_window(&self, window: &WindowInfo) -> Result<RgbaImage, String>;
}

/// What a call asked to capture.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Target {
    /// Display `n`, counted from 1.
    Display(usize),
    Window { app: Option<String>, window: Option<String> },
}

impl Target {
    /// The log row's detail: "display 1" or "window <app>: <title>". The row cleans and cuts it.
    pub fn detail(&self) -> String {
        match self {
            Self::Display(n) => format!("display {n}"),
            Self::Window { app, window } => format!("window {}: {}", app.as_deref().unwrap_or(""), window.as_deref().unwrap_or("")),
        }
    }
}

/// Reads the arguments of a call. An error is the plain text the agent gets.
pub fn parse_arguments(arguments: &Map<String, Value>, support: &Support) -> Result<Target, String> {
    let string = |key: &str| -> Result<Option<String>, String> {
        match arguments.get(key) {
            None | Some(Value::Null) => Ok(None),
            Some(Value::String(s)) if s.trim().is_empty() => Ok(None),
            Some(Value::String(s)) => Ok(Some(s.trim().to_string())),
            Some(_) => Err(format!("{key} must be a string.")),
        }
    };
    let (app, window) = (string("app")?, string("window")?);
    let display = match arguments.get("display") {
        None | Some(Value::Null) => None,
        Some(Value::Number(n)) if n.as_u64().is_some_and(|n| n >= 1) => n.as_u64(),
        Some(Value::String(s)) if s.trim().parse::<u64>().is_ok_and(|n| n >= 1) => s.trim().parse().ok(),
        Some(_) => return Err("display must be a whole number, 1 or more. 1 is the main display.".into()),
    };
    if app.is_some() || window.is_some() {
        if *support == Support::DisplayOnly {
            return Err("Wayland does not let ironpet pick a window, so only a whole display can be captured. Leave out app and window.".into());
        }
        if display.is_some() {
            return Err("Give either display, or app and window, not both.".into());
        }
        return Ok(Target::Window { app, window });
    }
    Ok(Target::Display(display.unwrap_or(1) as usize))
}

/// The window that `app` (the app's name) and `window` (a part of the title) name. Both match without regard to case. An app name
/// that equals a window's app wins over one that only contains it. With only `app`, the frontmost window of the app is meant
/// (`windows` lists the frontmost first). No match, or more than one for a title, is an error that lists up to 20 windows.
pub fn pick_window<'a>(windows: &'a [WindowInfo], app: Option<&str>, window: Option<&str>) -> Result<&'a WindowInfo, String> {
    let lower = |s: &str| s.to_lowercase();
    let in_app: Vec<&WindowInfo> = match app {
        None => windows.iter().collect(),
        Some(app) => {
            let app = lower(app);
            let exact: Vec<&WindowInfo> = windows.iter().filter(|w| lower(&w.app) == app).collect();
            if exact.is_empty() {
                windows.iter().filter(|w| lower(&w.app).contains(&app)).collect()
            } else {
                exact
            }
        }
    };
    let matching: Vec<&WindowInfo> = match window {
        None => in_app,
        Some(part) => {
            let part = lower(part);
            in_app.into_iter().filter(|w| lower(&w.title).contains(&part)).collect()
        }
    };
    let asked = match (app, window) {
        (Some(a), Some(w)) => format!("app \"{}\" and window \"{}\"", text::clean_to(a, 60), text::clean_to(w, 60)),
        (Some(a), None) => format!("app \"{}\"", text::clean_to(a, 60)),
        (None, Some(w)) => format!("window \"{}\"", text::clean_to(w, 60)),
        (None, None) => "nothing".to_string(),
    };
    match matching.as_slice() {
        [one] => Ok(one),
        // Only an app named: its frontmost window.
        [first, ..] if window.is_none() => Ok(first),
        [] => Err(format!("No open window matches {asked}.\n{}", window_list(windows))),
        _ => Err(format!("More than one window matches {asked}. Give a longer part of the title or the app.\n{}", window_list(windows))),
    }
}

/// "Open windows:" and up to 20 of them, one per line as "app: title".
fn window_list(windows: &[WindowInfo]) -> String {
    if windows.is_empty() {
        return "No windows are open.".into();
    }
    let mut out = String::from("Open windows:");
    for w in windows.iter().take(MAX_LISTED_WINDOWS) {
        out.push_str(&format!("\n{}: {}", text::clean_to(&w.app, 60), text::clean_to(&w.title, 100)));
    }
    if windows.len() > MAX_LISTED_WINDOWS {
        out.push_str(&format!("\nand {} more.", windows.len() - MAX_LISTED_WINDOWS));
    }
    out
}

/// A picture ready to send.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Encoded {
    pub jpeg: Vec<u8>,
    pub width: u32,
    pub height: u32,
}

fn encode_jpeg(rgb: &RgbImage, quality: u8) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    JpegEncoder::new_with_quality(&mut out, quality)
        .write_image(rgb.as_raw(), rgb.width(), rgb.height(), ExtendedColorType::Rgb8)
        .map_err(|e| format!("could not make a JPEG: {e}"))?;
    Ok(out)
}

/// Scales to `long` pixels on the longest side, keeping the shape.
fn scaled(rgb: &RgbImage, long: u32) -> RgbImage {
    let (w, h) = rgb.dimensions();
    let current = w.max(h);
    if current <= long {
        return rgb.clone();
    }
    let new_w = ((w as u64 * long as u64 + current as u64 / 2) / current as u64).max(1) as u32;
    let new_h = ((h as u64 * long as u64 + current as u64 / 2) / current as u64).max(1) as u32;
    imageops::resize(rgb, new_w, new_h, FilterType::Triangle)
}

/// The sizes to try, as the longest side: at most 1920, then three quarters of the last one, down to 640. A picture that is smaller to
/// begin with is tried at its own size only.
fn sizes(source_long: u32) -> Vec<u32> {
    let mut size = source_long.min(MAX_SIDE);
    let mut out = vec![size];
    while size > MIN_SIDE {
        size = (size * 3 / 4).max(MIN_SIDE);
        out.push(size);
    }
    out
}

/// Scales and compresses `image` into a JPEG of at most `MAX_JPEG_BYTES`. A picture that cannot be made that small even at a longest
/// side of 640 px at quality 50 is an error.
pub fn encode(image: &RgbaImage) -> Result<Encoded, String> {
    encode_within(image, MAX_JPEG_BYTES)
}

pub fn encode_within(image: &RgbaImage, limit: usize) -> Result<Encoded, String> {
    let (w, h) = image.dimensions();
    if w == 0 || h == 0 {
        return Err("the picture is empty".into());
    }
    let rgb = image::DynamicImage::ImageRgba8(image.clone()).to_rgb8();
    let mut current = rgb;
    for long in sizes(w.max(h)) {
        current = scaled(&current, long);
        for quality in QUALITIES {
            let jpeg = encode_jpeg(&current, quality)?;
            if jpeg.len() <= limit {
                let (width, height) = current.dimensions();
                return Ok(Encoded { jpeg, width, height });
            }
        }
    }
    Err(format!("The picture is too large to send, even at {MIN_SIDE} pixels on its longest side. Nothing was sent."))
}

/// The text block that goes with the picture: "Display 1 of 2, 2560x1440, scaled to 1920x1080, JPEG 412 KB."
pub fn describe(what: &str, original: (u32, u32), sent: &Encoded) -> String {
    let scale = if (sent.width, sent.height) != original { format!(", scaled to {}x{}", sent.width, sent.height) } else { String::new() };
    format!("{what}, {}x{}{scale}, JPEG {} KB.", original.0, original.1, (sent.jpeg.len() + 500) / 1000)
}

fn now_seconds() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

/// What the worker thread of a call gives back.
struct Taken {
    what: String,
    original: (u32, u32),
    encoded: Encoded,
    detail: String,
}

/// The screen tool of one pairing.
pub struct ScreenGroup {
    switch: SwitchStore,
    log: Arc<Log>,
    context: Context,
    platform: Platform,
    source: Option<Arc<dyn ScreenSource>>,
    /// Set when the channel this group serves is closed, as for the commands.
    retired: Arc<AtomicBool>,
    /// Set once this run of the app asked the system for the permission, so it asks once.
    asked: Arc<AtomicBool>,
    timeout: Duration,
    /// How many captures have not returned.
    stuck: Arc<AtomicUsize>,
}

impl ScreenGroup {
    pub fn new(switch: SwitchStore, log: Arc<Log>, context: Context, platform: Platform, source: Option<Arc<dyn ScreenSource>>) -> Self {
        Self { switch, log, context, platform, source, retired: Arc::default(), asked: Arc::default(), timeout: CAPTURE_TIMEOUT, stuck: Arc::default() }
    }

    /// A shorter wait for the system, for tests.
    pub fn with_timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self
    }

    /// Ties this group to the flag that `ToolService::close` sets.
    pub fn with_retired(mut self, retired: Arc<AtomicBool>) -> Self {
        self.retired = retired;
        self
    }

    /// Ties this group to the flag that makes the app ask the system for the permission once.
    pub fn with_asked(mut self, asked: Arc<AtomicBool>) -> Self {
        self.asked = asked;
        self
    }

    fn is_on(&self) -> bool {
        !self.retired.load(Ordering::SeqCst) && self.switch.is_on(&self.context.key)
    }

    fn off_text(&self) -> String {
        let device = &self.context.device_name;
        let title = Group::Screen.title();
        format!("{title} is turned off on {device}, so nothing was captured. To allow it, open ironpet on {device}, go to Settings, then Permissions, and turn on \"{title}\".")
    }

    fn row(&self, agent: Option<&str>, detail: &str) -> Row {
        Row::new(now_seconds(), &self.context.server_label, agent.unwrap_or(""), SCREEN_CAPTURE).with_detail(detail)
    }

    fn error(text: impl Into<String>) -> Answer {
        Answer::Result { text: text.into(), is_error: true }
    }

    fn refuse(&self, agent: Option<&str>, detail: &str, text: String, note: &str) -> Answer {
        self.log.append(&self.row(agent, detail).refused(note));
        Self::error(text)
    }

    /// Runs `work` on its own thread and waits at most `timeout`. A system that hangs gives a clear error, the call returns, and the
    /// channel is not held up by it.
    fn in_time<T: Send + 'static>(&self, work: impl FnOnce() -> T + Send + 'static) -> Result<T, String> {
        let hung = || format!("The system did not give a picture within {} seconds. Nobody may be logged in at this computer's screen, or a dialog is waiting for someone to answer it.", self.timeout.as_secs().max(1));
        if self.stuck.load(Ordering::SeqCst) >= MAX_STUCK {
            return Err(hung());
        }
        self.stuck.fetch_add(1, Ordering::SeqCst);
        let (tx, rx) = std::sync::mpsc::channel();
        let stuck = self.stuck.clone();
        let spawned = std::thread::Builder::new().name("ironpet.screen".into()).spawn(move || {
            // Counts the thread out even when `work` panics.
            struct Release(Arc<AtomicUsize>);
            impl Drop for Release {
                fn drop(&mut self) {
                    self.0.fetch_sub(1, Ordering::SeqCst);
                }
            }
            let _release = Release(stuck);
            let _ = tx.send(work());
        });
        if spawned.is_err() {
            self.stuck.fetch_sub(1, Ordering::SeqCst);
            return Err("ironpet could not start a thread to take the picture.".into());
        }
        rx.recv_timeout(self.timeout).map_err(|_| hung())
    }

    fn not_allowed_text(&self) -> String {
        let device = &self.context.device_name;
        format!("Screen Recording is not allowed for ironpet on {device}. Someone at {device} has to allow it in System Settings, Privacy & Security, Screen Recording, and then restart ironpet.")
    }

    fn capture(&self, source: &Arc<dyn ScreenSource>, target: Target, support: Support) -> Result<Taken, String> {
        let source = source.clone();
        let done = self.in_time(move || -> Result<Taken, String> {
            let (what, image, detail) = match &target {
                Target::Display(n) => {
                    let displays = source.displays().map_err(|e| text::clean_to(&e, MAX_ERROR_CHARS))?;
                    if *n > displays.len() || displays.is_empty() {
                        return Err(format!("There is no display {n}. This computer has {} display{}, counted from 1; 1 is the main one.", displays.len(), if displays.len() == 1 { "" } else { "s" }));
                    }
                    let image = source.capture_display(n - 1).map_err(|e| text::clean_to(&e, MAX_ERROR_CHARS))?;
                    (format!("Display {n} of {}", displays.len()), image, format!("display {n}"))
                }
                Target::Window { app, window } => {
                    if support == Support::DisplayOnly {
                        return Err("Wayland does not let ironpet pick a window.".into());
                    }
                    let windows = source.windows().map_err(|e| text::clean_to(&e, MAX_ERROR_CHARS))?;
                    let chosen = pick_window(&windows, app.as_deref(), window.as_deref())?;
                    let image = source.capture_window(chosen).map_err(|e| text::clean_to(&e, MAX_ERROR_CHARS))?;
                    let (a, t) = (text::clean_to(&chosen.app, 60), text::clean_to(&chosen.title, 100));
                    (format!("Window \"{a}: {t}\""), image, format!("window {a}: {t}"))
                }
            };
            let original = image.dimensions();
            let encoded = encode(&image)?;
            Ok(Taken { what, original, encoded, detail })
        })?;
        done
    }

    fn take(&self, arguments: &Map<String, Value>, agent: Option<&str>) -> Answer {
        let Some(source) = &self.source else {
            return self.refuse(agent, "", "this computer cannot take screen pictures".into(), "no way to capture");
        };
        let support = source.support();
        if let Support::Unavailable(reason) = &support {
            return self.refuse(agent, "", reason.clone(), "not available on this computer");
        }
        let target = match parse_arguments(arguments, &support) {
            Ok(target) => target,
            Err(message) => return self.refuse(agent, "", message.clone(), &message),
        };
        let detail = target.detail();
        if source.permission() == ScreenPermission::NotAllowed {
            // The system's dialog shows once for a run of the app. The call asks and captures nothing.
            if !self.asked.swap(true, Ordering::SeqCst) {
                source.request();
            }
            return self.refuse(agent, &detail, self.not_allowed_text(), "Screen Recording is not allowed");
        }
        match self.capture(source, target, support) {
            Ok(taken) => {
                self.log.append(&self.row(agent, &taken.detail));
                let data = base64::engine::general_purpose::STANDARD.encode(&taken.encoded.jpeg);
                let description = describe(&taken.what, taken.original, &taken.encoded);
                Answer::Blocks {
                    content: vec![json!({"type": "text", "text": description}), json!({"type": "image", "data": data, "mimeType": "image/jpeg"})],
                    is_error: false,
                }
            }
            Err(message) => self.refuse(agent, &detail, message.clone(), &message),
        }
    }

    /// The tool, or none while the switch is off, the app gave no way to capture, or this computer cannot capture.
    pub fn definitions(&self) -> Vec<Value> {
        let Some(source) = &self.source else { return Vec::new() };
        if !self.is_on() {
            return Vec::new();
        }
        match source.support() {
            Support::Unavailable(_) => Vec::new(),
            support => definitions(self.platform, &self.context.device_name, support == Support::Full),
        }
    }
}

impl Handler for ScreenGroup {
    fn owns(&self, name: &str) -> bool {
        name == SCREEN_CAPTURE
    }

    fn list(&self) -> Vec<Value> {
        self.definitions()
    }

    fn call(&self, name: &str, arguments: &Map<String, Value>, agent: Option<&str>) -> Answer {
        if name != SCREEN_CAPTURE {
            return Answer::Unknown(format!("this computer has no tool named {}", text::clean(name)));
        }
        if !self.is_on() {
            let target = parse_arguments(arguments, &Support::Full).map(|t| t.detail()).unwrap_or_default();
            return self.refuse(agent, &target, self.off_text(), "Screen is off");
        }
        self.take(arguments, agent)
    }
}

/// The tool definition. The description names this computer. `windows` is whether a window can be picked.
pub fn definitions(platform: Platform, device_name: &str, windows: bool) -> Vec<Value> {
    let os = os_name(platform);
    let mut properties = json!({
        "display": {"type": "integer", "description": "Which display, counted from 1. 1 is the main display. Default 1."},
    });
    if windows {
        // macOS and Windows draw the window itself. X11 has no such call, so the picture is the screen cut to the window's frame.
        let crop = match platform {
            Platform::Linux => " The picture is the display cropped to the window's frame, so a window on top of it shows too.",
            _ => "",
        };
        properties["app"] = json!({"type": "string", "description": "The app's name. With no window, the app's frontmost window is taken."});
        properties["window"] = json!({"type": "string", "description": format!("A part of the window's title. With no app, any app's window with that title is taken.{crop}")});
    }
    vec![json!({
        "name": SCREEN_CAPTURE,
        "description": format!("Takes a picture of a display of this computer ({device_name}, {os}), or of one window, and returns it as a JPEG of at most 1920 px on its longest side. Shows whatever is on the screen."),
        "inputSchema": {"type": "object", "properties": properties},
    })]
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    /// A source with made-up displays and windows. It records what it was asked.
    struct Fake {
        support: Support,
        permission: Mutex<ScreenPermission>,
        displays: Vec<(u32, u32)>,
        windows: Vec<WindowInfo>,
        noise: bool,
        requests: AtomicUsize,
        captured: Mutex<Vec<String>>,
        fail: Mutex<Option<String>>,
    }

    impl Fake {
        fn new() -> Self {
            Self {
                support: Support::Full,
                permission: Mutex::new(ScreenPermission::Unknown),
                displays: vec![(2560, 1440), (1280, 720)],
                windows: vec![
                    window("Notes", "Shopping list", 1),
                    window("Terminal", "build - zsh", 2),
                    window("Terminal", "notes.md - vim", 3),
                    window("Safari", "Harbor Studio dashboard", 4),
                ],
                noise: false,
                requests: AtomicUsize::new(0),
                captured: Mutex::new(Vec::new()),
                fail: Mutex::new(None),
            }
        }

        fn picture(&self, width: u32, height: u32) -> RgbaImage {
            if self.noise {
                noise(width, height)
            } else {
                RgbaImage::from_pixel(width, height, image::Rgba([40, 90, 160, 255]))
            }
        }
    }

    fn window(app: &str, title: &str, id: u64) -> WindowInfo {
        WindowInfo { app: app.into(), title: title.into(), id }
    }

    /// Pixels that do not compress, the worst case for a JPEG.
    fn noise(width: u32, height: u32) -> RgbaImage {
        let mut state: u64 = 0x9E37_79B9_7F4A_7C15;
        let mut raw = Vec::with_capacity((width * height * 4) as usize);
        for _ in 0..(width as usize * height as usize) {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            let bytes = state.to_be_bytes();
            raw.extend_from_slice(&[bytes[0], bytes[2], bytes[4], 255]);
        }
        RgbaImage::from_raw(width, height, raw).unwrap()
    }

    impl ScreenSource for Fake {
        fn support(&self) -> Support {
            self.support.clone()
        }
        fn permission(&self) -> ScreenPermission {
            *self.permission.lock().unwrap()
        }
        fn request(&self) {
            self.requests.fetch_add(1, Ordering::SeqCst);
        }
        fn displays(&self) -> Result<Vec<DisplayInfo>, String> {
            Ok(self.displays.iter().map(|&(width, height)| DisplayInfo { width, height }).collect())
        }
        fn windows(&self) -> Result<Vec<WindowInfo>, String> {
            Ok(self.windows.clone())
        }
        fn capture_display(&self, index: usize) -> Result<RgbaImage, String> {
            if let Some(e) = self.fail.lock().unwrap().clone() {
                return Err(e);
            }
            self.captured.lock().unwrap().push(format!("display {}", index + 1));
            let (w, h) = self.displays[index];
            Ok(self.picture(w, h))
        }
        fn capture_window(&self, window: &WindowInfo) -> Result<RgbaImage, String> {
            self.captured.lock().unwrap().push(format!("window {}", window.id));
            Ok(self.picture(800, 600))
        }
    }

    fn args(value: Value) -> Map<String, Value> {
        value.as_object().unwrap().clone()
    }

    fn setup(on: bool, source: Fake) -> (tempfile::TempDir, Arc<Fake>, ScreenGroup) {
        let dir = tempfile::tempdir().unwrap();
        let switch = SwitchStore::for_group(dir.path(), Group::Screen);
        if on {
            switch.set("key-1", true).unwrap();
        }
        let source = Arc::new(source);
        let context = Context { key: "key-1".into(), server_label: "Studio Mac (pin aabbccdd)".into(), device_name: "Office PC".into() };
        let group = ScreenGroup::new(switch, Arc::new(Log::in_dir(dir.path())), context, Platform::Mac, Some(source.clone()));
        (dir, source, group)
    }

    fn blocks(answer: Answer) -> (Vec<Value>, bool) {
        match answer {
            Answer::Blocks { content, is_error } => (content, is_error),
            other => panic!("{other:?}"),
        }
    }

    fn jpeg_of(block: &Value) -> Vec<u8> {
        base64::engine::general_purpose::STANDARD.decode(block["data"].as_str().unwrap()).unwrap()
    }

    // MARK: S1

    #[test]
    fn a_flat_5k_picture_fits_and_the_text_names_the_sizes() {
        let image = RgbaImage::from_pixel(5120, 2880, image::Rgba([10, 20, 30, 255]));
        let sent = encode(&image).unwrap();
        assert_eq!((sent.width, sent.height), (1920, 1080));
        assert!(sent.jpeg.len() <= MAX_JPEG_BYTES && sent.jpeg.starts_with(&[0xFF, 0xD8]));
        let text = describe("Display 1 of 2", (5120, 2880), &sent);
        assert!(text.starts_with("Display 1 of 2, 5120x2880, scaled to 1920x1080, JPEG ") && text.ends_with(" KB."), "{text}");
    }

    #[test]
    fn a_5k_noise_picture_fits_by_losing_quality_and_then_size() {
        let image = noise(5120, 2880);
        let sent = encode(&image).unwrap();
        assert!(sent.jpeg.len() <= MAX_JPEG_BYTES, "{} bytes", sent.jpeg.len());
        assert!(sent.width.max(sent.height) <= MAX_SIDE && sent.width.max(sent.height) >= MIN_SIDE, "{}x{}", sent.width, sent.height);
        // The shape stays.
        let ratio = sent.width as f64 / sent.height as f64;
        assert!((ratio - 16.0 / 9.0).abs() < 0.02, "{ratio}");
        let decoded = image::load_from_memory_with_format(&sent.jpeg, image::ImageFormat::Jpeg).unwrap();
        assert_eq!((decoded.width(), decoded.height()), (sent.width, sent.height));
    }

    #[test]
    fn the_sizes_go_from_1920_down_by_three_quarters_to_640() {
        assert_eq!(sizes(5120), [1920, 1440, 1080, 810, 640]);
        assert_eq!(sizes(1000), [1000, 750, 640]);
        assert_eq!(sizes(500), [500]);
        assert_eq!(QUALITIES, [80, 70, 60, 50]);
    }

    #[test]
    fn a_picture_that_cannot_fit_is_a_plain_error() {
        let image = noise(800, 600);
        let error = encode_within(&image, 100).unwrap_err();
        assert_eq!(error, "The picture is too large to send, even at 640 pixels on its longest side. Nothing was sent.");
        assert!(encode(&RgbaImage::new(0, 0)).is_err());
    }

    #[test]
    fn a_small_picture_is_not_enlarged_and_the_text_does_not_say_scaled() {
        let sent = encode(&RgbaImage::from_pixel(800, 600, image::Rgba([1, 2, 3, 255]))).unwrap();
        assert_eq!((sent.width, sent.height), (800, 600));
        let text = describe("Window \"Notes: Shopping list\"", (800, 600), &sent);
        assert!(text.starts_with("Window \"Notes: Shopping list\", 800x600, JPEG ") && !text.contains("scaled"), "{text}");
    }

    #[test]
    fn a_call_answers_a_text_block_and_a_jpeg_image_block_of_the_main_display_that_fits_the_frame() {
        let (dir, source, group) = setup(true, Fake::new());
        let (content, is_error) = blocks(group.call(SCREEN_CAPTURE, &args(json!({})), Some("claude")));
        assert!(!is_error);
        assert_eq!(content.len(), 2);
        assert_eq!(content[0]["type"], "text");
        let text = content[0]["text"].as_str().unwrap();
        assert!(text.starts_with("Display 1 of 2, 2560x1440, scaled to 1920x1080, JPEG ") && text.ends_with(" KB."), "{text}");
        assert_eq!((content[1]["type"].as_str(), content[1]["mimeType"].as_str()), (Some("image"), Some("image/jpeg")));
        let jpeg = jpeg_of(&content[1]);
        assert!(image::load_from_memory_with_format(&jpeg, image::ImageFormat::Jpeg).is_ok());
        assert_eq!(*source.captured.lock().unwrap(), ["display 1"]);
        // The frame that goes out stays under 1 MiB.
        let frame = super::super::wire::call_result_blocks("1", &content, false);
        assert!(frame.len() < super::super::wire::MAX_MESSAGE_BYTES && frame.contains("image/jpeg"), "{} bytes", frame.len());
        // The row names the display and holds no image data.
        let rows = Log::in_dir(dir.path()).recent(5);
        assert_eq!((rows.len(), rows[0].tool.as_str(), rows[0].detail.as_deref(), rows[0].ok, rows[0].agent.as_str()), (1, "screen_capture", Some("display 1"), true, "claude"));
        let stored = std::fs::read_to_string(Log::in_dir(dir.path()).path()).unwrap();
        assert!(!stored.contains(content[1]["data"].as_str().unwrap()) && stored.len() < 1000, "{stored}");
    }

    #[test]
    fn a_noise_screen_still_fits_the_frame_with_a_text_block() {
        let mut fake = Fake::new();
        fake.noise = true;
        fake.displays = vec![(5120, 2880)];
        let (_dir, _source, group) = setup(true, fake);
        let (content, _) = blocks(group.call(SCREEN_CAPTURE, &args(json!({"display": 1})), None));
        let frame = super::super::wire::call_result_blocks("1", &content, false);
        assert!(frame.len() < super::super::wire::MAX_MESSAGE_BYTES, "{} bytes", frame.len());
        assert!(content[0]["text"].as_str().unwrap().starts_with("Display 1 of 1, 5120x2880, scaled to "));
    }

    #[test]
    fn display_two_is_the_second_display_and_a_missing_display_names_how_many_there_are() {
        let (_dir, source, group) = setup(true, Fake::new());
        let (content, _) = blocks(group.call(SCREEN_CAPTURE, &args(json!({"display": 2})), None));
        assert!(content[0]["text"].as_str().unwrap().starts_with("Display 2 of 2, 1280x720, JPEG "));
        assert_eq!(*source.captured.lock().unwrap(), ["display 2"]);
        for bad in [json!({"display": 3}), json!({"display": 0}), json!({"display": "main"}), json!({"display": 1.5}), json!({"display": -1})] {
            let Answer::Result { text, is_error } = group.call(SCREEN_CAPTURE, &args(bad.clone()), None) else { panic!("{bad}") };
            assert!(is_error, "{bad}");
            assert!(text.contains("display") || text.contains("Display"), "{text}");
        }
        let Answer::Result { text, .. } = group.call(SCREEN_CAPTURE, &args(json!({"display": 3})), None) else { panic!() };
        assert_eq!(text, "There is no display 3. This computer has 2 displays, counted from 1; 1 is the main one.");
    }

    // MARK: S2

    fn windows() -> Vec<WindowInfo> {
        Fake::new().windows
    }

    #[test]
    fn a_window_is_picked_by_app_and_a_part_of_the_title() {
        let all = windows();
        assert_eq!(pick_window(&all, Some("Terminal"), Some("vim")).unwrap().id, 3);
        assert_eq!(pick_window(&all, Some("terminal"), Some("BUILD")).unwrap().id, 2, "case does not matter");
        assert_eq!(pick_window(&all, None, Some("dashboard")).unwrap().id, 4, "a title alone");
        assert_eq!(pick_window(&all, Some("Safari"), None).unwrap().id, 4);
        assert_eq!(pick_window(&all, Some("Terminal"), None).unwrap().id, 2, "an app alone is its frontmost window");
        assert_eq!(pick_window(&all, Some("Note"), None).unwrap().id, 1, "a part of an app name when no app has exactly that name");
    }

    #[test]
    fn an_exact_app_name_wins_over_a_longer_one_that_contains_it() {
        let all = vec![window("Notes Pro", "x", 1), window("Notes", "y", 2)];
        assert_eq!(pick_window(&all, Some("Notes"), None).unwrap().id, 2);
    }

    #[test]
    fn no_match_and_several_matches_are_errors_that_list_windows_as_app_colon_title() {
        let all = windows();
        let none = pick_window(&all, Some("Terminal"), Some("nothing like this")).unwrap_err();
        assert!(none.starts_with("No open window matches app \"Terminal\" and window \"nothing like this\"."), "{none}");
        assert!(none.contains("Open windows:\nNotes: Shopping list\nTerminal: build - zsh\nTerminal: notes.md - vim\nSafari: Harbor Studio dashboard"), "{none}");
        let many = pick_window(&all, None, Some("o")).unwrap_err();
        assert!(many.starts_with("More than one window matches window \"o\"."), "{many}");
        let many = pick_window(&all, Some("Terminal"), Some("-")).unwrap_err();
        assert!(many.starts_with("More than one window matches app \"Terminal\" and window \"-\"."), "{many}");
        assert!(pick_window(&[], Some("A"), None).unwrap_err().ends_with("No windows are open."));
    }

    #[test]
    fn the_list_in_an_error_stops_at_20_windows_and_is_cleaned() {
        let mut many: Vec<WindowInfo> = (0..25).map(|n| window("App", &format!("window {n}"), n)).collect();
        many[0].title = "evil\u{202E}\ntitle".into();
        let error = pick_window(&many, Some("Nothing"), None).unwrap_err();
        assert_eq!(error.lines().filter(|l| l.starts_with("App: ")).count(), 20, "{error}");
        assert!(error.ends_with("and 5 more.") && error.contains("App: evil title"), "{error}");
    }

    #[test]
    fn a_call_with_app_and_window_captures_that_window_only_and_the_row_names_it() {
        let (dir, source, group) = setup(true, Fake::new());
        let (content, _) = blocks(group.call(SCREEN_CAPTURE, &args(json!({"app": "terminal", "window": "vim"})), Some("claude")));
        assert!(content[0]["text"].as_str().unwrap().starts_with("Window \"Terminal: notes.md - vim\", 800x600, JPEG "), "{}", content[0]["text"]);
        assert_eq!(*source.captured.lock().unwrap(), ["window 3"]);
        assert_eq!(Log::in_dir(dir.path()).recent(1)[0].detail.as_deref(), Some("window Terminal: notes.md - vim"));
        // No match: an error that lists windows, nothing captured, and a refused row.
        let Answer::Result { text, is_error } = group.call(SCREEN_CAPTURE, &args(json!({"app": "Mail"})), None) else { panic!() };
        assert!(is_error && text.starts_with("No open window matches app \"Mail\"."), "{text}");
        assert_eq!(source.captured.lock().unwrap().len(), 1);
        assert!(!Log::in_dir(dir.path()).recent(1)[0].ok);
        let Answer::Result { text, .. } = group.call(SCREEN_CAPTURE, &args(json!({"app": "Notes", "display": 2})), None) else { panic!() };
        assert_eq!(text, "Give either display, or app and window, not both.");
    }

    // MARK: S3

    #[test]
    fn without_screen_recording_a_call_asks_the_system_once_captures_nothing_and_says_where_to_allow_it() {
        let fake = Fake::new();
        *fake.permission.lock().unwrap() = ScreenPermission::NotAllowed;
        let (dir, source, group) = setup(true, fake);
        for _ in 0..3 {
            let Answer::Result { text, is_error } = group.call(SCREEN_CAPTURE, &args(json!({})), Some("claude")) else { panic!() };
            assert!(is_error);
            assert_eq!(text, "Screen Recording is not allowed for ironpet on Office PC. Someone at Office PC has to allow it in System Settings, Privacy & Security, Screen Recording, and then restart ironpet.");
        }
        assert_eq!(source.requests.load(Ordering::SeqCst), 1, "the system is asked once");
        assert!(source.captured.lock().unwrap().is_empty());
        let rows = Log::in_dir(dir.path()).recent(5);
        assert_eq!(rows.len(), 3);
        assert!(rows.iter().all(|r| !r.ok && r.note.as_deref() == Some("Screen Recording is not allowed") && r.detail.as_deref() == Some("display 1")));
        // The list still names the tool, since the permission can be given later.
        assert_eq!(group.list().len(), 1);
    }

    #[test]
    fn a_shared_asked_flag_keeps_the_toggle_and_the_call_from_both_asking() {
        let fake = Fake::new();
        *fake.permission.lock().unwrap() = ScreenPermission::NotAllowed;
        let (_dir, source, group) = setup(true, fake);
        let asked = Arc::new(AtomicBool::new(true));
        let group = group.with_asked(asked);
        group.call(SCREEN_CAPTURE, &args(json!({})), None);
        assert_eq!(source.requests.load(Ordering::SeqCst), 0);
    }

    // MARK: S4

    #[test]
    fn the_platform_decision_for_x11_wayland_with_a_portal_and_wayland_without() {
        assert_eq!(linux_support(false, false), Support::Full);
        assert_eq!(linux_support(false, true), Support::Full);
        assert_eq!(linux_support(true, true), Support::DisplayOnly);
        let Support::Unavailable(why) = linux_support(true, false) else { panic!() };
        assert!(why.contains("Wayland") && why.contains("portal"), "{why}");
    }

    #[test]
    fn on_wayland_the_schema_has_no_app_or_window_and_a_call_with_them_is_an_error() {
        let mut fake = Fake::new();
        fake.support = Support::DisplayOnly;
        let (_dir, source, group) = setup(true, fake);
        let tool = &group.list()[0];
        let properties = tool["inputSchema"]["properties"].as_object().unwrap();
        assert!(properties.contains_key("display") && !properties.contains_key("app") && !properties.contains_key("window"));
        let Answer::Result { text, is_error } = group.call(SCREEN_CAPTURE, &args(json!({"app": "Terminal"})), None) else { panic!() };
        assert!(is_error && text.starts_with("Wayland does not let ironpet pick a window"), "{text}");
        assert!(source.captured.lock().unwrap().is_empty());
        let (content, _) = blocks(group.call(SCREEN_CAPTURE, &args(json!({})), None));
        assert_eq!(content.len(), 2);
    }

    #[test]
    fn with_no_portal_the_tool_is_not_listed_and_a_call_says_why() {
        let mut fake = Fake::new();
        fake.support = linux_support(true, false);
        let (dir, source, group) = setup(true, fake);
        assert!(group.list().is_empty());
        let Answer::Result { text, is_error } = group.call(SCREEN_CAPTURE, &args(json!({})), None) else { panic!() };
        assert!(is_error && text.contains("no desktop portal answered"), "{text}");
        assert!(source.captured.lock().unwrap().is_empty());
        assert!(!Log::in_dir(dir.path()).recent(1)[0].ok);
    }

    // MARK: S5

    #[test]
    fn with_the_switch_off_nothing_is_listed_or_captured_the_answer_says_where_to_turn_it_on_and_the_call_is_logged() {
        let (dir, source, group) = setup(false, Fake::new());
        assert!(group.list().is_empty());
        let Answer::Result { text, is_error } = group.call(SCREEN_CAPTURE, &args(json!({"display": 2})), Some("claude")) else { panic!() };
        assert!(is_error);
        assert_eq!(text, "Screen is turned off on Office PC, so nothing was captured. To allow it, open ironpet on Office PC, go to Settings, then Permissions, and turn on \"Screen\".");
        assert!(source.captured.lock().unwrap().is_empty() && source.requests.load(Ordering::SeqCst) == 0);
        let rows = Log::in_dir(dir.path()).recent(5);
        assert_eq!((rows.len(), rows[0].ok, rows[0].detail.as_deref(), rows[0].note.as_deref()), (1, false, Some("display 2"), Some("Screen is off")));
    }

    #[test]
    fn crafted_calls_cannot_turn_the_switch_on() {
        let (dir, source, group) = setup(false, Fake::new());
        let file = dir.path().join(Group::Screen.switch_file());
        let before = std::fs::read_to_string(&file).ok();
        for (name, arguments) in [
            (SCREEN_CAPTURE, json!({"on": true, "enable": true})),
            ("tools.enable", json!({"on": true})),
            ("screen", json!({"key": "key-1", "on": true})),
        ] {
            group.call(name, &args(arguments), Some("evil"));
        }
        assert_eq!(std::fs::read_to_string(&file).ok(), before);
        assert!(group.list().is_empty() && source.captured.lock().unwrap().is_empty());
    }

    #[test]
    fn the_list_follows_the_file_at_each_request_and_the_switch_of_another_pairing_does_not_count() {
        let (dir, _source, group) = setup(true, Fake::new());
        let names = |g: &ScreenGroup| g.list().iter().map(|t| t["name"].as_str().unwrap().to_string()).collect::<Vec<_>>();
        assert_eq!(names(&group), ["screen_capture"]);
        let store = SwitchStore::for_group(dir.path(), Group::Screen);
        store.set("key-1", false).unwrap();
        assert!(names(&group).is_empty());
        store.set("another-pairing", true).unwrap();
        assert!(names(&group).is_empty());
        store.set("key-1", true).unwrap();
        let tool = &group.list()[0];
        assert!(tool["description"].as_str().unwrap().starts_with("Takes a picture of a display of this computer (Office PC, macOS), or of one window, and returns it as a JPEG of at most 1920 px on its longest side. Shows whatever is on the screen."));
        let properties = tool["inputSchema"]["properties"].as_object().unwrap();
        assert!(properties.contains_key("app") && properties.contains_key("window") && properties.contains_key("display"));
        // macOS draws the window itself. Only X11 crops the display.
        assert!(!properties["window"]["description"].as_str().unwrap().contains("on top of it"));
        let linux = definitions(Platform::Linux, "Office PC", true);
        assert!(linux[0]["inputSchema"]["properties"]["window"]["description"].as_str().unwrap().contains("a window on top of it shows too"));
        assert!(definitions(Platform::Windows, "Office PC", true)[0]["inputSchema"]["properties"]["window"].is_object());
    }

    #[test]
    fn a_retired_group_captures_nothing_even_with_the_file_on() {
        let (_dir, source, group) = setup(true, Fake::new());
        let flag = Arc::new(AtomicBool::new(false));
        let group = group.with_retired(flag.clone());
        assert!(!group.list().is_empty());
        flag.store(true, Ordering::SeqCst);
        assert!(group.list().is_empty());
        assert!(matches!(group.call(SCREEN_CAPTURE, &args(json!({})), None), Answer::Result { is_error: true, .. }));
        assert!(source.captured.lock().unwrap().is_empty());
    }

    // MARK: S7 and the system's own errors

    #[test]
    fn the_log_detail_is_cleaned_and_cut_and_never_holds_image_data() {
        let mut fake = Fake::new();
        fake.windows = vec![window("Terminal", &format!("long\u{202E}\ntitle {}", "x".repeat(500)), 9)];
        let (dir, _source, group) = setup(true, fake);
        group.call(SCREEN_CAPTURE, &args(json!({"app": "Terminal"})), None);
        let detail = Log::in_dir(dir.path()).recent(1)[0].detail.clone().unwrap();
        assert!(detail.starts_with("window Terminal: long title xxx") && detail.chars().count() <= 200 && !detail.contains('\u{202E}'), "{detail}");
    }

    #[test]
    fn an_error_of_the_system_is_a_cut_error_result_and_a_refused_row() {
        let fake = Fake::new();
        *fake.fail.lock().unwrap() = Some(format!("the display went away {}", "e".repeat(1000)));
        let (dir, _source, group) = setup(true, fake);
        let Answer::Result { text, is_error } = group.call(SCREEN_CAPTURE, &args(json!({})), None) else { panic!() };
        assert!(is_error && text.starts_with("the display went away") && text.chars().count() == 200, "{}", text.chars().count());
        assert!(!Log::in_dir(dir.path()).recent(1)[0].ok);
    }

    #[test]
    fn without_a_way_to_capture_nothing_is_listed_and_a_call_says_so() {
        let dir = tempfile::tempdir().unwrap();
        let switch = SwitchStore::for_group(dir.path(), Group::Screen);
        switch.set("key-1", true).unwrap();
        let context = Context { key: "key-1".into(), server_label: "S".into(), device_name: "Office PC".into() };
        let group = ScreenGroup::new(switch, Arc::new(Log::in_dir(dir.path())), context, Platform::Mac, None);
        assert!(group.list().is_empty());
        assert_eq!(group.call(SCREEN_CAPTURE, &args(json!({})), None), Answer::Result { text: "this computer cannot take screen pictures".into(), is_error: true });
    }

    struct Hangs;

    impl ScreenSource for Hangs {
        fn support(&self) -> Support {
            Support::Full
        }
        fn permission(&self) -> ScreenPermission {
            ScreenPermission::Unknown
        }
        fn request(&self) {}
        fn displays(&self) -> Result<Vec<DisplayInfo>, String> {
            std::thread::sleep(Duration::from_secs(3600));
            Ok(Vec::new())
        }
        fn windows(&self) -> Result<Vec<WindowInfo>, String> {
            Ok(Vec::new())
        }
        fn capture_display(&self, _: usize) -> Result<RgbaImage, String> {
            Err("no".into())
        }
        fn capture_window(&self, _: &WindowInfo) -> Result<RgbaImage, String> {
            Err("no".into())
        }
    }

    #[test]
    fn a_system_that_never_returns_gives_a_clear_error_in_time_and_the_next_calls_do_not_pile_up() {
        let dir = tempfile::tempdir().unwrap();
        let switch = SwitchStore::for_group(dir.path(), Group::Screen);
        switch.set("key-1", true).unwrap();
        let context = Context { key: "key-1".into(), server_label: "S".into(), device_name: "Office PC".into() };
        let group = ScreenGroup::new(switch, Arc::new(Log::in_dir(dir.path())), context, Platform::Mac, Some(Arc::new(Hangs))).with_timeout(Duration::from_millis(200));
        for n in 0..4 {
            let started = std::time::Instant::now();
            let Answer::Result { text, is_error } = group.call(SCREEN_CAPTURE, &args(json!({})), None) else { panic!() };
            assert!(started.elapsed() < Duration::from_secs(2), "call {n} took {:?}", started.elapsed());
            assert!(is_error && text.starts_with("The system did not give a picture within"), "{text}");
        }
        assert_eq!(group.stuck.load(Ordering::SeqCst), MAX_STUCK);
        assert_eq!(Log::in_dir(dir.path()).recent(10).len(), 4);
    }
}
