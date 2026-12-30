//! The macOS reader of screen history. It walks the focused window of the app in front through the same Accessibility code the desktop
//! tools use, with a budget of 6000 elements and 0.2 s as the server's own reader has. A password field comes back with no value.
//! The key, scroll and click ages come from `CGEventSourceSecondsSinceLastEventType`, which needs no extra permission and reads no key.

use std::ffi::c_void;
use std::sync::Arc;
use std::time::Duration;

use core_foundation::base::{CFType, TCFType};
use core_foundation::boolean::CFBoolean;
use core_foundation::dictionary::CFDictionaryRef;
use core_foundation::string::{CFString, CFStringRef};
use ironpet_shell_core::device_tools::desktop::{Budget, DesktopSource, DesktopWindow, Node, Root};
use ironpet_shell_core::device_tools::screen::ScreenPermission;
use ironpet_shell_core::screen_history::{FrontApp, InputAges, ScreenNode, ScreenSource, WindowRead};

use super::MacDesktop;

#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    fn CGEventSourceSecondsSinceLastEventType(state: i32, event_type: u32) -> f64;
    fn CGSessionCopyCurrentDictionary() -> CFDictionaryRef;
}

#[link(name = "IOKit", kind = "framework")]
extern "C" {
    fn IOPSCopyPowerSourcesInfo() -> *const c_void;
    fn IOPSGetProvidingPowerSourceType(snapshot: *const c_void) -> CFStringRef;
}

extern "C" {
    fn CFRelease(value: *const c_void);
}

const COMBINED_SESSION_STATE: i32 = 0;
const KEY_DOWN: u32 = 10;
const SCROLL_WHEEL: u32 = 22;
const LEFT_MOUSE_DOWN: u32 = 1;

/// How deep one window is read.
const DEPTH: usize = 60;

pub struct MacScreenSource {
    desktop: Arc<MacDesktop>,
    /// The front window as last listed. One tick asks for the app, the title and the text, and listing windows is the costly call.
    front: std::sync::Mutex<Option<(std::time::Instant, Option<DesktopWindow>)>>,
}

/// How long a listing of the front window is reused.
const FRONT_REUSE: Duration = Duration::from_millis(900);

impl MacScreenSource {
    pub fn new() -> Self {
        Self { desktop: Arc::new(MacDesktop::new()), front: std::sync::Mutex::new(None) }
    }

    fn front_window(&self) -> Option<DesktopWindow> {
        let mut cache = self.front.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((at, window)) = cache.as_ref() {
            if at.elapsed() < FRONT_REUSE {
                return window.clone();
            }
        }
        let window = self.list_front_window();
        *cache = Some((std::time::Instant::now(), window.clone()));
        window
    }

    fn list_front_window(&self) -> Option<DesktopWindow> {
        let pid = self.desktop.frontmost_pid()?;
        if pid == std::process::id() {
            return None;
        }
        self.desktop.windows().ok()?.into_iter().find(|w| w.pid == pid && w.focused)
    }
}

impl Default for MacScreenSource {
    fn default() -> Self {
        Self::new()
    }
}

pub(super) fn bundle_id(pid: u32) -> Option<String> {
    use objc2::msg_send;
    use objc2::runtime::AnyObject;
    use objc2_foundation::NSString;

    // SAFETY: plain queries of a running application and its bundle id, whose result is an NSString that lives while the app object does.
    unsafe {
        let app: *mut AnyObject = msg_send![objc2::class!(NSRunningApplication), runningApplicationWithProcessIdentifier: pid as i32];
        if app.is_null() {
            return None;
        }
        let id: *mut NSString = msg_send![app, bundleIdentifier];
        if id.is_null() {
            return None;
        }
        Some((*id).to_string())
    }
}

fn convert(node: &Node) -> ScreenNode {
    let strip = |role: &str| role.strip_prefix("AX").unwrap_or(role).to_string();
    ScreenNode {
        role: strip(&node.role),
        subrole: node.subrole.as_deref().map(strip),
        title: node.name.clone(),
        value: if node.secure { None } else { node.value.clone() },
        description: None,
        url: None,
        hidden: false,
        secure: node.secure,
        children: node.children.iter().map(convert).collect(),
    }
}

impl ScreenSource for MacScreenSource {
    fn trusted(&self) -> bool {
        self.desktop.permission() == ScreenPermission::Allowed
    }

    fn locked(&self) -> bool {
        // SAFETY: the call returns a retained dictionary or null, which is released here.
        unsafe {
            let dictionary = CGSessionCopyCurrentDictionary();
            if dictionary.is_null() {
                return false;
            }
            let dictionary = core_foundation::dictionary::CFDictionary::<CFString, CFType>::wrap_under_create_rule(dictionary);
            let key = CFString::new("CGSSessionScreenIsLocked");
            dictionary.find(&key).and_then(|v| v.downcast::<CFBoolean>()).is_some_and(bool::from)
        }
    }

    fn frontmost(&self) -> Option<FrontApp> {
        let window = self.front_window()?;
        let bundle = bundle_id(window.pid).unwrap_or_default();
        if bundle.is_empty() {
            return None;
        }
        Some(FrontApp { bundle_id: bundle, name: window.app })
    }

    fn front_title(&self) -> Option<String> {
        self.front_window().map(|w| w.title)
    }

    fn input_ages(&self) -> InputAges {
        // SAFETY: a documented query with plain arguments.
        let age = |kind: u32| Some(unsafe { CGEventSourceSecondsSinceLastEventType(COMBINED_SESSION_STATE, kind) });
        InputAges { key: age(KEY_DOWN), scroll: age(SCROLL_WHEEL), click: age(LEFT_MOUSE_DOWN) }
    }

    fn read_focused_window(&self, app: &FrontApp) -> Option<WindowRead> {
        let window = self.front_window()?;
        let budget = Budget::new(6000, Duration::from_millis(200));
        let tree = self.desktop.tree(&Root::Window(window.clone()), DEPTH, &budget).ok()?;
        let root = convert(&tree);
        // The handles of the read stay alive until released.
        self.desktop.release(&collect_handles(&tree));
        let url = self.desktop.window_url(&window);
        Some(WindowRead { app: app.clone(), title: Some(window.title), url, root })
    }
}

fn collect_handles(node: &Node) -> Vec<u64> {
    let mut out = vec![node.handle];
    for child in &node.children {
        out.extend(collect_handles(child));
    }
    out
}

/// `(on battery, Low Power Mode)`.
pub fn power_state() -> (bool, bool) {
    use objc2::msg_send;
    use objc2::runtime::{AnyObject, Bool};

    // SAFETY: IOKit returns a retained snapshot that is released here, and the process info is a shared object.
    let on_battery = unsafe {
        let info = IOPSCopyPowerSourcesInfo();
        if info.is_null() {
            false
        } else {
            let kind = IOPSGetProvidingPowerSourceType(info);
            let battery = !kind.is_null() && CFString::wrap_under_get_rule(kind).to_string() == "Battery Power";
            CFRelease(info);
            battery
        }
    };
    // SAFETY: a plain query of the shared process info.
    let low = unsafe {
        let info: *mut AnyObject = msg_send![objc2::class!(NSProcessInfo), processInfo];
        if info.is_null() {
            false
        } else {
            let on: Bool = msg_send![info, isLowPowerModeEnabled];
            on.as_bool()
        }
    };
    (on_battery, low)
}
