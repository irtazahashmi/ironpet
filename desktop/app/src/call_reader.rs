//! Reads the names in a call window while a recording runs, once a second, and keeps the speaker timeline for `complete`. Windows reads
//! UI Automation, Linux reads AT-SPI (`shell-core::atspi_reader`). Only Teams and Meet in a browser can be read: Zoom shows who speaks
//! only by a coloured frame, so its calls are named by voice. What a read keeps is names and classes, never other text
//! (`shell-core::call_window::keep_*`).

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use ironpet_shell_core::call_apps::CallApp;
use ironpet_shell_core::call_roster::SpeakerTimeline;
#[cfg(not(windows))]
use ironpet_shell_core::call_roster::CallNode;
use ironpet_shell_core::call_window::{self, Sampler, READ_EVERY_SECS};

/// A running sampler. The timeline fills while it runs and is taken when the recording ends.
pub struct Reader {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
    sampler: Arc<Mutex<Sampler>>,
}

impl Reader {
    /// Starts reading the windows of `app`, or returns None when this app cannot be read (Zoom, an unknown app) so no thread runs.
    pub fn start(app: &'static CallApp) -> Option<Reader> {
        if !call_window::readable(app) {
            return None;
        }
        let stop = Arc::new(AtomicBool::new(false));
        let sampler = Arc::new(Mutex::new(Sampler::new()));
        let (flag, shared) = (stop.clone(), sampler.clone());
        let thread = std::thread::spawn(move || {
            let mut source = Source::new();
            let started = Instant::now();
            while !flag.load(Ordering::SeqCst) {
                let windows = source.windows_of(app);
                let roster = call_window::roster(app, &windows);
                shared.lock().unwrap().sample(started.elapsed().as_secs_f64(), roster.as_ref());
                let until = Instant::now() + Duration::from_secs(READ_EVERY_SECS);
                while Instant::now() < until && !flag.load(Ordering::SeqCst) {
                    std::thread::sleep(Duration::from_millis(100));
                }
            }
        });
        Some(Reader { stop, thread: Some(thread), sampler })
    }

    /// Stops reading and returns the timeline.
    pub fn finish(mut self) -> SpeakerTimeline {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
        std::mem::take(&mut self.sampler.lock().unwrap().timeline)
    }
}

impl Drop for Reader {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

#[cfg(target_os = "linux")]
struct Source(Option<ironpet_shell_core::atspi_reader::Reader>);

#[cfg(target_os = "linux")]
impl Source {
    fn new() -> Self {
        Source(ironpet_shell_core::atspi_reader::Reader::connect().ok())
    }

    fn windows_of(&mut self, app: &CallApp) -> Vec<CallNode> {
        // A bus that was not there at the start may be there later (the accessibility service starts with the first app that asks).
        if self.0.is_none() {
            self.0 = ironpet_shell_core::atspi_reader::Reader::connect().ok();
        }
        self.0.as_ref().map(|r| r.windows_of(app)).unwrap_or_default()
    }
}

#[cfg(windows)]
use windows_uia::Source;

#[cfg(not(any(windows, target_os = "linux")))]
struct Source;

#[cfg(not(any(windows, target_os = "linux")))]
impl Source {
    fn new() -> Self {
        Source
    }

    fn windows_of(&mut self, _app: &CallApp) -> Vec<CallNode> {
        Vec::new()
    }
}

#[cfg(windows)]
mod windows_uia {
    use std::time::Instant;

    use ironpet_shell_core::call_apps::{program_name, CallApp};
    use ironpet_shell_core::call_roster::CallNode;
    use ironpet_shell_core::call_window::{keep_classes, keep_title, keep_value, opens_tile, MAX_ELEMENTS, READ_BUDGET_MS};
    use windows::core::Interface;
    use windows::Win32::Foundation::HWND as UiaHwnd;
    use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED};
    use windows::Win32::UI::Accessibility::*;
    use windows_sys::Win32::Foundation::{CloseHandle, HWND, LPARAM, TRUE};
    use windows_sys::Win32::System::Threading::{OpenProcess, QueryFullProcessImageNameW, PROCESS_QUERY_LIMITED_INFORMATION};
    use windows_sys::Win32::UI::WindowsAndMessaging::{EnumWindows, GetWindowThreadProcessId, IsWindowVisible};

    /// One UI Automation client, on the thread that reads. COM is started on that thread.
    pub struct Source {
        automation: Option<IUIAutomation>,
        cache: Option<IUIAutomationCacheRequest>,
        every: Option<IUIAutomationCondition>,
    }

    const TIMEOUT_MS: u32 = 1_500;

    impl Source {
        pub fn new() -> Self {
            // SAFETY: COM is started once for this thread, which owns every interface made here.
            unsafe {
                let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
                let automation: Option<IUIAutomation> = CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER).ok();
                let (mut cache, mut every) = (None, None);
                if let Some(a) = &automation {
                    if let Ok(two) = a.cast::<IUIAutomation2>() {
                        let _ = two.SetConnectionTimeout(TIMEOUT_MS);
                        let _ = two.SetTransactionTimeout(TIMEOUT_MS);
                    }
                    cache = a.CreateCacheRequest().ok();
                    if let Some(c) = &cache {
                        for property in [UIA_NamePropertyId, UIA_ControlTypePropertyId, UIA_ClassNamePropertyId, UIA_BoundingRectanglePropertyId] {
                            let _ = c.AddProperty(property);
                        }
                    }
                    every = a.CreateTrueCondition().ok();
                }
                Source { automation, cache, every }
            }
        }

        pub fn windows_of(&mut self, app: &CallApp) -> Vec<CallNode> {
            let (Some(automation), Some(cache), Some(every)) = (&self.automation, &self.cache, &self.every) else { return Vec::new() };
            let started = Instant::now();
            let mut budget = MAX_ELEMENTS;
            let mut windows = Vec::new();
            for hwnd in top_windows_of(app) {
                // SAFETY: a window handle taken from the window list a moment ago. A window that closed since answers an error.
                let Ok(root) = (unsafe { automation.ElementFromHandleBuildCache(UiaHwnd(hwnd as *mut _), cache) }) else { continue };
                if let Some(node) = read(&root, cache, every, 60, false, &mut budget, started) {
                    windows.push(node);
                }
            }
            windows
        }
    }

    fn read(
        element: &IUIAutomationElement,
        cache: &IUIAutomationCacheRequest,
        every: &IUIAutomationCondition,
        depth: usize,
        in_tile: bool,
        budget: &mut usize,
        started: Instant,
    ) -> Option<CallNode> {
        if *budget == 0 || depth == 0 || started.elapsed().as_millis() as u64 > READ_BUDGET_MS * 4 {
            return None;
        }
        *budget -= 1;
        // SAFETY: the element was fetched with the cache request that holds these properties.
        let (name, control, class, rect) = unsafe {
            (
                element.CachedName().map(|n| n.to_string()).unwrap_or_default(),
                element.CachedControlType().map(|c| c.0).unwrap_or(0),
                element.CachedClassName().map(|n| n.to_string()).unwrap_or_default(),
                element.CachedBoundingRectangle().ok(),
            )
        };
        let role = role_name(control);
        let mut node = CallNode::new(role);
        node.dom_classes = keep_classes(&class);
        let title = keep_title(&name).then(|| name.clone());
        let in_tile = in_tile || opens_tile(title.as_deref(), &node.dom_classes);
        if in_tile {
            node.value = keep_value(role, &name);
        }
        node.title = title;
        if let Some(r) = rect {
            (node.x, node.y, node.width, node.height) = (r.left as f64, r.top as f64, (r.right - r.left) as f64, (r.bottom - r.top) as f64);
        }
        // SAFETY: a live element and a condition and cache request of this thread.
        if let Ok(kids) = unsafe { element.FindAllBuildCache(TreeScope_Children, every, cache) } {
            let count = unsafe { kids.Length() }.unwrap_or(0);
            for i in 0..count {
                if let Ok(kid) = unsafe { kids.GetElement(i) } {
                    if let Some(read) = read(&kid, cache, every, depth - 1, in_tile, budget, started) {
                        node.children.push(read);
                    }
                }
            }
        }
        Some(node)
    }

    /// UI Automation control types, as the roster parsers name them.
    fn role_name(control_type: i32) -> &'static str {
        match control_type {
            50011 => "MenuItem",
            50020 => "StaticText",
            50030 => "WebArea",
            50032 => "Window",
            50006 => "Image",
            _ => "Group",
        }
    }

    /// The visible top-level windows of the processes that run one of the app's programs.
    fn top_windows_of(app: &CallApp) -> Vec<isize> {
        struct Search<'a> {
            app: &'a CallApp,
            found: Vec<isize>,
        }
        unsafe extern "system" fn each(hwnd: HWND, lparam: LPARAM) -> i32 {
            // SAFETY: `lparam` is the address of the `Search` below, alive for the whole `EnumWindows` call.
            let search = &mut *(lparam as *mut Search);
            if IsWindowVisible(hwnd) != 0 {
                let mut pid = 0u32;
                GetWindowThreadProcessId(hwnd, &mut pid);
                if exe_of(pid).is_some_and(|exe| search.app.programs.contains(&exe.as_str())) {
                    search.found.push(hwnd as isize);
                }
            }
            TRUE
        }
        let mut search = Search { app, found: Vec::new() };
        // SAFETY: `search` outlives the call, which runs the callback synchronously.
        unsafe { EnumWindows(Some(each), &mut search as *mut Search as LPARAM) };
        search.found
    }

    fn exe_of(pid: u32) -> Option<String> {
        // SAFETY: a limited-rights handle that is closed below, and a buffer with its length.
        unsafe {
            let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
            if process.is_null() {
                return None;
            }
            let mut buffer = [0u16; 1024];
            let mut length = buffer.len() as u32;
            let ok = QueryFullProcessImageNameW(process, 0, buffer.as_mut_ptr(), &mut length) != 0;
            CloseHandle(process);
            ok.then(|| program_name(&String::from_utf16_lossy(&buffer[..length as usize])))
        }
    }
}
