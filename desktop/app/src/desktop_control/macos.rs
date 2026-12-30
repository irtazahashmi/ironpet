//! macOS: the Accessibility API (`AXUIElement`), declared by hand and linked from ApplicationServices as `paste.rs` does, over
//! `core-foundation` types. Keys and the pointer are `CGEvent`s posted to the HID tap after the app was brought to the front.
//!
//! - Every element a read returns is kept (retained) under a handle until `release`.
//! - Each app element gets a 2 second messaging timeout, so an app that does not answer fails the call instead of holding it.
//! - A call never reads or acts on ironpet's own process: an element of it answers `OwnWindow`.
//! - A password field (`AXSecureTextField`) is listed with no value, and its value is never read back.

use std::collections::HashMap;
use std::ffi::c_void;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use core_foundation::array::{CFArray, CFArrayRef};
use core_foundation::base::{CFGetTypeID, CFType, CFTypeRef, TCFType};
use core_foundation::boolean::CFBoolean;
use core_foundation::dictionary::{CFDictionary, CFDictionaryRef};
use core_foundation::number::CFNumber;
use core_foundation::string::{CFString, CFStringRef};
use core_graphics::display::CGDisplay;
use core_graphics::event::{CGEvent, CGEventFlags, CGEventTapLocation, CGEventType, CGMouseButton, EventField, ScrollEventUnit};
use core_graphics::event_source::{CGEventSource, CGEventSourceStateID};
use core_graphics::geometry::{CGPoint, CGSize};
use ironpet_shell_core::device_tools::desktop::keys::{self, KeyStroke, Modifiers};
use ironpet_shell_core::device_tools::desktop::typing;
use ironpet_shell_core::device_tools::desktop::{
    Budget, Cancel, DesktopSource, DesktopSupport, DesktopWindow, Direction, MenuBarEntry, MouseButton, MouseKind, Node, OpenedMenu, Point, Rect, Root, Shot, ShotTarget,
    SourceError, SystemKey, TypeMethod, Typed,
};
use ironpet_shell_core::device_tools::screen::ScreenPermission;

pub mod history;
mod picture;

type AXError = i32;

const AX_INVALID_ELEMENT: AXError = -25202;
const AX_CANNOT_COMPLETE: AXError = -25204;
const AX_API_DISABLED: AXError = -25211;
const AX_ACTION_UNSUPPORTED: AXError = -25206;
const AX_VALUE_CGPOINT: u32 = 1;
const AX_VALUE_CGSIZE: u32 = 2;
/// How long one Accessibility call waits for an app.
const MESSAGING_TIMEOUT: f32 = 2.0;
/// How long `bring_to_front` waits for the app to come up.
const FRONT_WAIT: Duration = Duration::from_millis(1500);

#[link(name = "ApplicationServices", kind = "framework")]
extern "C" {
    fn AXIsProcessTrusted() -> bool;
    fn AXIsProcessTrustedWithOptions(options: CFDictionaryRef) -> bool;
    static kAXTrustedCheckOptionPrompt: CFStringRef;
    fn AXUIElementCreateApplication(pid: i32) -> CFTypeRef;
    fn AXUIElementCreateSystemWide() -> CFTypeRef;
    fn AXUIElementCopyAttributeValue(element: CFTypeRef, attribute: CFStringRef, value: *mut CFTypeRef) -> AXError;
    fn AXUIElementSetAttributeValue(element: CFTypeRef, attribute: CFStringRef, value: CFTypeRef) -> AXError;
    fn AXUIElementPerformAction(element: CFTypeRef, action: CFStringRef) -> AXError;
    fn AXUIElementCopyActionNames(element: CFTypeRef, names: *mut CFArrayRef) -> AXError;
    fn AXUIElementIsAttributeSettable(element: CFTypeRef, attribute: CFStringRef, settable: *mut bool) -> AXError;
    fn AXUIElementSetMessagingTimeout(element: CFTypeRef, timeout: f32) -> AXError;
    fn AXUIElementGetPid(element: CFTypeRef, pid: *mut i32) -> AXError;
    fn AXUIElementCopyElementAtPosition(application: CFTypeRef, x: f32, y: f32, element: *mut CFTypeRef) -> AXError;
    fn AXValueGetValue(value: CFTypeRef, kind: u32, out: *mut c_void) -> bool;
}

/// Whether this program may use Accessibility. Read on every list, so it must stay cheap.
pub fn allowed() -> bool {
    // SAFETY: a documented ApplicationServices call with no arguments.
    unsafe { AXIsProcessTrusted() }
}

/// An element kept by a handle.
struct Retained(CFType);

// SAFETY: an AXUIElementRef is an immutable Core Foundation object that the Accessibility API allows on any thread.
unsafe impl Send for Retained {}
unsafe impl Sync for Retained {}

pub struct MacDesktop {
    next: AtomicU64,
    elements: Mutex<HashMap<u64, Retained>>,
    /// Where a hover found the pointer, so the end of the run can put it back.
    pointer: Mutex<ironpet_shell_core::device_tools::desktop::picture::PointerMemory>,
    /// The items of the last menu bar list, and the menu the last open one showed.
    menu_items: Mutex<Vec<picture::MenuItem>>,
    open_menu: Mutex<Option<Retained>>,
}

fn failed(error: AXError) -> SourceError {
    match error {
        AX_INVALID_ELEMENT => SourceError::Gone,
        AX_API_DISABLED => SourceError::failed("Accessibility is not allowed for ironpet. Someone at this computer has to allow it in System Settings, Privacy & Security, Accessibility."),
        AX_CANNOT_COMPLETE => SourceError::failed("The app did not answer macOS in time, so nothing was done. It may be busy or showing a dialog."),
        AX_ACTION_UNSUPPORTED => SourceError::failed("The element does not support that."),
        other => SourceError::failed(format!("macOS Accessibility answered with error {other}.")),
    }
}

fn name(s: &str) -> CFString {
    CFString::new(s)
}

/// One attribute of an element. `Ok(None)` for an attribute the element has no value for.
fn attribute(element: &CFType, attribute: &str) -> Result<Option<CFType>, AXError> {
    let mut value: CFTypeRef = std::ptr::null();
    // SAFETY: the element and the name are live CF objects and `value` is a valid out pointer.
    let error = unsafe { AXUIElementCopyAttributeValue(element.as_CFTypeRef(), name(attribute).as_concrete_TypeRef(), &mut value) };
    match error {
        0 if !value.is_null() => Ok(Some(unsafe { CFType::wrap_under_create_rule(value) })),
        0 | -25212 | -25205 | -25201 => Ok(None),
        other => Err(other),
    }
}

fn text(element: &CFType, attribute_name: &str) -> Option<String> {
    attribute(element, attribute_name).ok().flatten().and_then(|v| v.downcast::<CFString>()).map(|s| s.to_string())
}

fn point_of(value: &CFType) -> Option<CGPoint> {
    let mut point = CGPoint::new(0.0, 0.0);
    // SAFETY: the value is an AXValue and `point` is a CGPoint.
    unsafe { AXValueGetValue(value.as_CFTypeRef(), AX_VALUE_CGPOINT, &mut point as *mut _ as *mut c_void) }.then_some(point)
}

fn size_of(value: &CFType) -> Option<CGSize> {
    let mut size = CGSize::new(0.0, 0.0);
    // SAFETY: the value is an AXValue and `size` is a CGSize.
    unsafe { AXValueGetValue(value.as_CFTypeRef(), AX_VALUE_CGSIZE, &mut size as *mut _ as *mut c_void) }.then_some(size)
}

fn frame_of(element: &CFType) -> Option<Rect> {
    let point = point_of(&attribute(element, "AXPosition").ok()??)?;
    let size = size_of(&attribute(element, "AXSize").ok()??)?;
    Some(Rect::new(point.x, point.y, size.width, size.height))
}

fn children_of(element: &CFType) -> Vec<CFType> {
    let Some(value) = attribute(element, "AXChildren").ok().flatten() else { return Vec::new() };
    array(&value)
}

fn array(value: &CFType) -> Vec<CFType> {
    // SAFETY: the type id is checked before the value is read as an array.
    if unsafe { CFGetTypeID(value.as_CFTypeRef()) } != CFArray::<CFType>::type_id() {
        return Vec::new();
    }
    // SAFETY: as above.
    let array = unsafe { CFArray::<CFType>::wrap_under_get_rule(value.as_CFTypeRef() as CFArrayRef) };
    array.iter().map(|item| (*item).clone()).collect()
}

fn pid_of(element: &CFType) -> Option<u32> {
    let mut pid = 0i32;
    // SAFETY: the element is a live AXUIElement and `pid` a valid out pointer.
    (unsafe { AXUIElementGetPid(element.as_CFTypeRef(), &mut pid) } == 0).then_some(pid as u32)
}

fn set(element: &CFType, attribute: &str, value: &CFType) -> Result<(), AXError> {
    // SAFETY: all three are live CF objects.
    match unsafe { AXUIElementSetAttributeValue(element.as_CFTypeRef(), name(attribute).as_concrete_TypeRef(), value.as_CFTypeRef()) } {
        0 => Ok(()),
        error => Err(error),
    }
}

fn settable(element: &CFType, attribute: &str) -> bool {
    let mut yes = false;
    // SAFETY: as above, with a valid out pointer.
    unsafe { AXUIElementIsAttributeSettable(element.as_CFTypeRef(), name(attribute).as_concrete_TypeRef(), &mut yes) == 0 && yes }
}

fn actions(element: &CFType) -> Vec<String> {
    let mut names: CFArrayRef = std::ptr::null();
    // SAFETY: a valid out pointer.
    if unsafe { AXUIElementCopyActionNames(element.as_CFTypeRef(), &mut names) } != 0 || names.is_null() {
        return Vec::new();
    }
    // SAFETY: the call gave a retained array of strings.
    let array = unsafe { CFArray::<CFString>::wrap_under_create_rule(names) };
    array.iter().map(|s| s.to_string()).collect()
}

fn perform(element: &CFType, action: &str) -> Result<(), AXError> {
    // SAFETY: both are live CF objects.
    match unsafe { AXUIElementPerformAction(element.as_CFTypeRef(), name(action).as_concrete_TypeRef()) } {
        0 => Ok(()),
        error => Err(error),
    }
}

fn app_element(pid: u32) -> CFType {
    // SAFETY: the call returns a retained element.
    let element = unsafe { CFType::wrap_under_create_rule(AXUIElementCreateApplication(pid as i32)) };
    // SAFETY: a live element.
    unsafe { AXUIElementSetMessagingTimeout(element.as_CFTypeRef(), MESSAGING_TIMEOUT) };
    element
}

fn system_wide() -> CFType {
    // SAFETY: the call returns a retained element.
    let element = unsafe { CFType::wrap_under_create_rule(AXUIElementCreateSystemWide()) };
    // SAFETY: a live element.
    unsafe { AXUIElementSetMessagingTimeout(element.as_CFTypeRef(), MESSAGING_TIMEOUT) };
    element
}

fn value_text(value: &CFType) -> Option<String> {
    if let Some(s) = value.downcast::<CFString>() {
        return Some(s.to_string());
    }
    if let Some(n) = value.downcast::<CFNumber>() {
        return n.to_i64().map(|i| i.to_string()).or_else(|| n.to_f64().map(|f| f.to_string()));
    }
    value.downcast::<CFBoolean>().map(|b| bool::from(b).to_string())
}

fn is_secure(role: &str, subrole: Option<&str>) -> bool {
    subrole == Some("AXSecureTextField") || (role == "AXSecureTextField")
}

impl MacDesktop {
    pub fn new() -> Self {
        // The system-wide element sets the timeout of every app that has none of its own.
        let _ = system_wide();
        Self { next: AtomicU64::new(1), elements: Mutex::new(HashMap::new()), pointer: Mutex::default(), menu_items: Mutex::default(), open_menu: Mutex::default() }
    }

    fn store(&self, element: &CFType) -> u64 {
        let handle = self.next.fetch_add(1, Ordering::SeqCst);
        self.elements.lock().unwrap_or_else(|e| e.into_inner()).insert(handle, Retained(element.clone()));
        handle
    }

    fn element(&self, handle: u64) -> Result<CFType, SourceError> {
        let element = self.elements.lock().unwrap_or_else(|e| e.into_inner()).get(&handle).map(|r| r.0.clone()).ok_or(SourceError::Gone)?;
        // An element of ironpet itself is never touched.
        if pid_of(&element) == Some(std::process::id()) {
            return Err(SourceError::OwnWindow);
        }
        if let Some(pid) = pid_of(&element) {
            let _ = app_element(pid);
        }
        Ok(element)
    }

    /// The Accessibility element of a listed window: by its frame and title among the app's windows.
    fn window_element(&self, window: &DesktopWindow) -> Result<CFType, SourceError> {
        let app = app_element(window.pid);
        let windows = attribute(&app, "AXWindows").map_err(failed)?.map(|v| array(&v)).unwrap_or_default();
        let close = |element: &CFType| frame_of(element).is_some_and(|f| (f.x - window.frame.x).abs() < 3.0 && (f.y - window.frame.y).abs() < 3.0 && (f.width - window.frame.width).abs() < 3.0 && (f.height - window.frame.height).abs() < 3.0);
        let titled = |element: &CFType| text(element, "AXTitle").unwrap_or_default() == window.title;
        // The system's window list also holds windows that Accessibility does not list (a panel's helper window, a window a moment before
        // it moves). When no window matches and the app has exactly one, that one is the window the person sees.
        let sole = (windows.len() == 1).then(|| windows[0].clone());
        windows
            .iter()
            .find(|w| close(w) && titled(w))
            .or_else(|| windows.iter().find(|w| close(w)))
            .or_else(|| windows.iter().find(|w| !window.title.is_empty() && titled(w)))
            .cloned()
            .or(sole)
            .ok_or_else(|| {
                // Not `Gone`: that says the window closed and asks for a new snapshot, which does not help when the window is open.
                SourceError::failed(format!(
                    "{} shows a window on screen that Accessibility does not list among its {} window(s). Its elements cannot be read.",
                    window.app,
                    windows.len()
                ))
            })
    }

    /// The page address of a browser window (`AXDocument` of the window), for screen history. `None` for a window with none.
    pub fn window_url(&self, window: &DesktopWindow) -> Option<String> {
        let element = self.window_element(window).ok()?;
        text(&element, "AXDocument").filter(|u| !u.is_empty())
    }

    fn read(&self, element: &CFType, depth: usize, budget: &Budget, created: &mut Vec<u64>) -> Node {
        let role = text(element, "AXRole").unwrap_or_else(|| "AXUnknown".into());
        let subrole = text(element, "AXSubrole");
        let secure = is_secure(&role, subrole.as_deref());
        let name = text(element, "AXTitle").filter(|t| !t.trim().is_empty()).or_else(|| text(element, "AXDescription").filter(|t| !t.trim().is_empty()));
        let value = if secure { None } else { attribute(element, "AXValue").ok().flatten().and_then(|v| value_text(&v)) };
        let enabled = attribute(element, "AXEnabled").ok().flatten().and_then(|v| v.downcast::<CFBoolean>()).is_none_or(bool::from);
        let focused = attribute(element, "AXFocused").ok().flatten().and_then(|v| v.downcast::<CFBoolean>()).is_some_and(bool::from);
        let handle = self.store(element);
        created.push(handle);
        let kids = children_of(element);
        let mut node = Node { handle, role, subrole, name, value, secure, enabled, focused, frame: frame_of(element), children: Vec::new(), child_count: kids.len() };
        if depth > 1 {
            for kid in &kids {
                if !budget.take() {
                    break;
                }
                node.children.push(self.read(kid, depth - 1, budget, created));
            }
        }
        node
    }

    /// Brings the app of `pid` to the front. True when it is in front.
    fn front(&self, pid: u32) -> bool {
        let app = app_element(pid);
        let _ = set(&app, "AXFrontmost", &CFBoolean::true_value().as_CFType());
        let deadline = Instant::now() + FRONT_WAIT;
        loop {
            if self.frontmost_pid() == Some(pid) {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    fn key_flags(modifiers: &Modifiers) -> CGEventFlags {
        let mut flags = CGEventFlags::CGEventFlagNull;
        if modifiers.cmd {
            flags |= CGEventFlags::CGEventFlagCommand;
        }
        if modifiers.shift {
            flags |= CGEventFlags::CGEventFlagShift;
        }
        if modifiers.alt {
            flags |= CGEventFlags::CGEventFlagAlternate;
        }
        if modifiers.ctrl {
            flags |= CGEventFlags::CGEventFlagControl;
        }
        flags
    }

    pub(super) fn source() -> Result<CGEventSource, SourceError> {
        CGEventSource::new(CGEventSourceStateID::HIDSystemState).map_err(|()| SourceError::failed("macOS gave ironpet no way to send input."))
    }

    /// Refuses to send input while ironpet itself is in front.
    fn not_own_front(&self) -> Result<(), SourceError> {
        if self.frontmost_pid() == Some(std::process::id()) {
            return Err(SourceError::OwnWindow);
        }
        Ok(())
    }

    /// Types `text` as key events carrying Unicode strings, to the app in front.
    fn type_events(&self, text: &str, pid: u32, cancel: &Cancel) -> Result<(), SourceError> {
        self.not_own_front()?;
        typing::send_in_runs(
            text,
            cancel,
            // Something else may have come to the front while the text went in. The text stays with the app it was meant for.
            || {
                self.not_own_front()?;
                if self.frontmost_pid() == Some(pid) {
                    Ok(())
                } else {
                    Err(SourceError::NotInFront)
                }
            },
            |run| {
                // Both events are made before the first is sent, so a key that went down always goes up.
                let make = |down: bool| CGEvent::new_keyboard_event(Self::source()?, 0, down).map_err(|()| SourceError::failed("macOS would not make a key event."));
                let (down, up) = (make(true)?, make(false)?);
                down.set_string_from_utf16_unchecked(run);
                post_event(&down);
                post_event(&up);
                std::thread::sleep(Duration::from_millis(8));
                Ok(())
            },
        )
        .map(|_| ())
    }
}

impl Default for MacDesktop {
    fn default() -> Self {
        Self::new()
    }
}

impl DesktopSource for MacDesktop {
    fn support(&self) -> DesktopSupport {
        DesktopSupport::Available
    }

    fn permission(&self) -> ScreenPermission {
        if allowed() {
            ScreenPermission::Allowed
        } else {
            ScreenPermission::NotAllowed
        }
    }

    fn request(&self) {
        let key = unsafe { CFString::wrap_under_get_rule(kAXTrustedCheckOptionPrompt) };
        let options = CFDictionary::from_CFType_pairs(&[(key.as_CFType(), CFBoolean::true_value().as_CFType())]);
        // SAFETY: a dictionary with the one documented option.
        unsafe { AXIsProcessTrustedWithOptions(options.as_concrete_TypeRef()) };
    }

    fn own_pid(&self) -> u32 {
        std::process::id()
    }

    fn windows(&self) -> Result<Vec<DesktopWindow>, SourceError> {
        let records = crate::screen_capture::macos_window_records().map_err(SourceError::Failed)?;
        let mut seen_apps: Vec<u32> = Vec::new();
        let mut bundles: HashMap<u32, String> = HashMap::new();
        let mut out = Vec::new();
        for r in records {
            // The ordinary windows. An untitled one counts only when it is big enough to be a dialog or a document.
            if r.layer != 0 || r.alpha <= 0.0 || (r.title.trim().is_empty() && (r.bounds.2 < 40.0 || r.bounds.3 < 40.0)) {
                continue;
            }
            let focused = !seen_apps.contains(&r.pid);
            seen_apps.push(r.pid);
            let bundle_id = bundles.entry(r.pid).or_insert_with(|| history::bundle_id(r.pid).unwrap_or_default()).clone();
            out.push(DesktopWindow { app: r.app, title: r.title, id: r.id, pid: r.pid, focused, frame: Rect::new(r.bounds.0, r.bounds.1, r.bounds.2, r.bounds.3), bundle_id });
        }
        Ok(out)
    }

    fn frontmost_pid(&self) -> Option<u32> {
        let app = attribute(&system_wide(), "AXFocusedApplication").ok().flatten()?;
        pid_of(&app)
    }

    fn window_at(&self, point: Point) -> Option<u32> {
        let records = crate::screen_capture::macos_window_records().ok()?;
        records
            .into_iter()
            .filter(|r| r.alpha > 0.0 && r.layer >= 0)
            .find(|r| Rect::new(r.bounds.0, r.bounds.1, r.bounds.2, r.bounds.3).contains(point))
            .map(|r| r.pid)
    }

    fn tree(&self, root: &Root, depth: usize, budget: &Budget) -> Result<Node, SourceError> {
        let element = match root {
            Root::Window(window) => {
                if window.pid == std::process::id() {
                    return Err(SourceError::OwnWindow);
                }
                self.window_element(window)?
            }
            Root::Handle(handle) => self.element(*handle)?,
        };
        let mut created = Vec::new();
        budget.take();
        let node = self.read(&element, depth.max(1), budget, &mut created);
        Ok(node)
    }

    fn frame(&self, handle: u64) -> Result<Rect, SourceError> {
        let element = self.element(handle)?;
        frame_of(&element).ok_or_else(|| SourceError::failed("This element has no position on screen."))
    }

    fn press(&self, handle: u64, cancel: &Cancel) -> Result<String, SourceError> {
        cancel.check()?;
        let element = self.element(handle)?;
        let names = actions(&element);
        let action = if names.iter().any(|n| n == "AXPress") { Some("AXPress".to_string()) } else { names.first().cloned() };
        let Some(action) = action else {
            return Err(SourceError::failed("This element cannot be pressed: it supports no action."));
        };
        perform(&element, &action).map_err(failed)?;
        Ok(action)
    }

    fn set_value(&self, handle: u64, value: &str, cancel: &Cancel) -> Result<(), SourceError> {
        cancel.check()?;
        let element = self.element(handle)?;
        if !settable(&element, "AXValue") {
            return Err(SourceError::failed("This element's value cannot be set. Use desktop_type for a text field, or press it."));
        }
        // A slider or a stepper takes a number.
        let current = attribute(&element, "AXValue").ok().flatten();
        let new: CFType = match (current.as_ref().and_then(|c| c.downcast::<CFNumber>()), value.trim().parse::<f64>()) {
            (Some(_), Ok(number)) => CFNumber::from(number).as_CFType(),
            _ => CFString::new(value).as_CFType(),
        };
        set(&element, "AXValue", &new).map_err(failed)
    }

    fn type_text(&self, handle: u64, text_to_type: &str, cancel: &Cancel) -> Result<Typed, SourceError> {
        cancel.check()?;
        let element = self.element(handle)?;
        let role = text(&element, "AXRole").unwrap_or_default();
        let secure = is_secure(&role, text(&element, "AXSubrole").as_deref());
        let _ = set(&element, "AXFocused", &CFBoolean::true_value().as_CFType());
        let read = |el: &CFType| -> Option<String> {
            if secure {
                None
            } else {
                attribute(el, "AXValue").ok().flatten().and_then(|v| v.downcast::<CFString>()).map(|s| s.to_string())
            }
        };
        let before = read(&element);
        let mut method = TypeMethod::Caret;
        let mut done = false;
        cancel.check()?;
        if settable(&element, "AXSelectedText") && set(&element, "AXSelectedText", &CFString::new(text_to_type).as_CFType()).is_ok() {
            std::thread::sleep(Duration::from_millis(80));
            // A write that was accepted and cannot be checked, or that leaves a value already holding the text, is not repeated as key events.
            done = typing::write_took_effect(secure, &before, &read(&element), text_to_type);
        }
        cancel.check()?;
        if !done && !secure && settable(&element, "AXValue") {
            if let Some(old) = &before {
                if set(&element, "AXValue", &CFString::new(&format!("{old}{text_to_type}")).as_CFType()).is_ok() {
                    method = TypeMethod::AppendedValue;
                    done = typing::write_took_effect(secure, &before, &read(&element), text_to_type);
                }
            }
        }
        if !done {
            // The element ignored both writes (a web page, for one): the text goes in as key events, to the app in front.
            let pid = pid_of(&element).ok_or(SourceError::Gone)?;
            if !self.front(pid) {
                return Err(SourceError::NotInFront);
            }
            let _ = set(&element, "AXFocused", &CFBoolean::true_value().as_CFType());
            self.type_events(text_to_type, pid, cancel)?;
            std::thread::sleep(Duration::from_millis(80));
            method = TypeMethod::KeyEvents;
        }
        Ok(Typed { method, before, after: read(&element) })
    }

    fn focus(&self, handle: u64, cancel: &Cancel) -> Result<String, SourceError> {
        cancel.check()?;
        let element = self.element(handle)?;
        let role = text(&element, "AXRole").unwrap_or_default();
        if role == "AXWindow" {
            let pid = pid_of(&element).ok_or(SourceError::Gone)?;
            let _ = set(&app_element(pid), "AXFrontmost", &CFBoolean::true_value().as_CFType());
            perform(&element, "AXRaise").map_err(failed)?;
            return Ok("Raised".into());
        }
        set(&element, "AXFocused", &CFBoolean::true_value().as_CFType()).map_err(|e| match e {
            AX_ACTION_UNSUPPORTED | -25205 | -25200 => SourceError::failed("This element cannot take the keyboard focus."),
            other => failed(other),
        })?;
        Ok("Focused".into())
    }

    fn bring_to_front(&self, window: &DesktopWindow) -> Result<(), SourceError> {
        if window.pid == std::process::id() {
            return Err(SourceError::OwnWindow);
        }
        if let Ok(element) = self.window_element(window) {
            let _ = perform(&element, "AXRaise");
        }
        if self.front(window.pid) {
            Ok(())
        } else {
            Err(SourceError::NotInFront)
        }
    }

    fn send_key(&self, stroke: &KeyStroke, cancel: &Cancel) -> Result<String, SourceError> {
        self.not_own_front()?;
        let code = keys::mac_code(&stroke.key).ok_or_else(|| SourceError::failed("That key has no code on this keyboard layout."))?;
        let flags = Self::key_flags(&stroke.modifiers) | CGEventFlags::CGEventFlagNonCoalesced;
        // Both events are made first, so a key that went down always goes up.
        let make = |down: bool| CGEvent::new_keyboard_event(Self::source()?, code, down).map_err(|()| SourceError::failed("macOS would not make a key event."));
        let (down, up) = (make(true)?, make(false)?);
        down.set_flags(flags);
        up.set_flags(flags);
        cancel.check()?;
        post_event(&down);
        std::thread::sleep(Duration::from_millis(12));
        post_event(&up);
        std::thread::sleep(Duration::from_millis(12));
        Ok("sent".into())
    }

    fn send_mouse(&self, point: Point, kind: &MouseKind, cancel: &Cancel) -> Result<String, SourceError> {
        cancel.check()?;
        if self.window_at(point) == Some(std::process::id()) {
            return Err(SourceError::OwnWindow);
        }
        let target = CGPoint::new(point.x, point.y);
        let original = CGEvent::new(Self::source()?).map(|e| e.location()).ok();
        let mouse = |kind: CGEventType, button: CGMouseButton| -> Result<CGEvent, SourceError> {
            CGEvent::new_mouse_event(Self::source()?, kind, target, button).map_err(|()| SourceError::failed("macOS would not make a mouse event."))
        };
        // Every event is made before the pointer moves, so a button that went down always goes up.
        let moved = mouse(CGEventType::MouseMoved, CGMouseButton::Left)?;
        let mut clicks = Vec::new();
        let mut scroll = None;
        match kind {
            MouseKind::Click { button, count, modifiers } => {
                let (down, up, b) = match button {
                    MouseButton::Left => (CGEventType::LeftMouseDown, CGEventType::LeftMouseUp, CGMouseButton::Left),
                    MouseButton::Right => (CGEventType::RightMouseDown, CGEventType::RightMouseUp, CGMouseButton::Right),
                };
                for n in 1..=*count {
                    let pair = [mouse(down, b)?, mouse(up, b)?];
                    for event in &pair {
                        event.set_integer_value_field(EventField::MOUSE_EVENT_CLICK_STATE, n as i64);
                        event.set_flags(Self::key_flags(modifiers));
                    }
                    clicks.push(pair);
                }
            }
            MouseKind::Scroll { direction, lines } => {
                let lines = *lines as i32;
                let (vertical, horizontal) = match direction {
                    Direction::Up => (lines, 0),
                    Direction::Down => (-lines, 0),
                    Direction::Left => (0, lines),
                    Direction::Right => (0, -lines),
                };
                scroll = Some(CGEvent::new_scroll_event(Self::source()?, ScrollEventUnit::LINE, 2, vertical, horizontal, 0).map_err(|()| SourceError::failed("macOS would not make a scroll event."))?);
            }
        }
        cancel.check()?;
        post_event(&moved);
        std::thread::sleep(Duration::from_millis(40));
        let mut stopped = false;
        // The first down is checked inside `click_sequence`, and a down that went is always followed by its up.
        if !clicks.is_empty() {
            let post = |event: &CGEvent| {
                post_event(&event);
                std::thread::sleep(Duration::from_millis(15));
                Ok(())
            };
            let mut next_down = 0;
            let mut next_up = 0;
            let made = typing::click_sequence(
                clicks.len() as u8,
                cancel,
                || {
                    let result = post(&clicks[next_down][0]);
                    next_down += 1;
                    result
                },
                || {
                    let result = post(&clicks[next_up][1]);
                    next_up += 1;
                    result
                },
            );
            stopped = made.is_err();
        }
        if let Some(event) = scroll {
            if cancel.is_set() {
                stopped = true;
            } else {
                post_event(&event);
                std::thread::sleep(Duration::from_millis(60));
            }
        }
        if let Some(original) = original {
            let _ = CGDisplay::warp_mouse_cursor_position(original);
        }
        if stopped {
            return Err(SourceError::Cancelled);
        }
        Ok("sent".into())
    }

    fn open_app(&self, name: &str) -> Result<String, SourceError> {
        if name.starts_with('-') || name.chars().any(char::is_control) {
            return Err(SourceError::failed("That is not an app name."));
        }
        let output = std::process::Command::new("/usr/bin/open").arg("-a").arg(name).output().map_err(|e| SourceError::failed(format!("macOS would not run open: {e}")))?;
        if output.status.success() {
            Ok(format!("Opened {name}."))
        } else {
            Err(SourceError::failed(format!("No app named {name} could be opened on this computer.")))
        }
    }

    fn open_url(&self, url: &str, browser: Option<&str>) -> Result<String, SourceError> {
        let mut command = std::process::Command::new("/usr/bin/open");
        if let Some(browser) = browser {
            if browser.starts_with('-') || browser.chars().any(char::is_control) {
                return Err(SourceError::failed("That is not a browser name."));
            }
            command.arg("-a").arg(browser);
        }
        let output = command.arg(url).output().map_err(|e| SourceError::failed(format!("macOS would not run open: {e}")))?;
        if output.status.success() {
            Ok("Opened the address.".to_string())
        } else {
            Err(SourceError::failed("macOS could not open the address in that browser."))
        }
    }

    fn displays(&self) -> Vec<Rect> {
        CGDisplay::active_displays()
            .unwrap_or_default()
            .into_iter()
            .map(|id| {
                let bounds = CGDisplay::new(id).bounds();
                Rect::new(bounds.origin.x, bounds.origin.y, bounds.size.width, bounds.size.height)
            })
            .collect()
    }

    fn bundle_id(&self, pid: u32) -> String {
        history::bundle_id(pid).unwrap_or_default()
    }

    fn window_url(&self, window: &DesktopWindow) -> Option<String> {
        MacDesktop::window_url(self, window)
    }

    fn focused_secure(&self) -> bool {
        let Some(focused) = attribute(&system_wide(), "AXFocusedUIElement").ok().flatten() else { return false };
        is_secure(&text(&focused, "AXRole").unwrap_or_default(), text(&focused, "AXSubrole").as_deref())
    }

    fn picture_permission(&self) -> ScreenPermission {
        if crate::screen_capture::screen_recording_probe().is_some_and(|probe| probe()) { ScreenPermission::Allowed } else { ScreenPermission::NotAllowed }
    }

    fn request_picture_permission(&self) {
        core_graphics::access::ScreenCaptureAccess.request();
    }

    fn capture(&self, target: &ShotTarget, nominal: bool) -> Result<Shot, SourceError> {
        picture::capture(self, target, nominal)
    }

    fn move_pointer(&self, point: Point, cancel: &Cancel) -> Result<String, SourceError> {
        picture::move_pointer(self, point, cancel)
    }

    fn restore_pointer(&self) {
        picture::restore_pointer(self);
    }

    fn drag(&self, path: &[Point], cancel: &Cancel) -> Result<String, SourceError> {
        picture::drag(path, cancel)
    }

    fn system_key(&self, key: SystemKey, count: u32, cancel: &Cancel) -> Result<String, SourceError> {
        picture::system_key(key, count, cancel)
    }

    fn output_volume(&self) -> Option<(f64, bool)> {
        picture::output_volume()
    }

    fn show_menu(&self, handle: u64, cancel: &Cancel) -> Result<String, SourceError> {
        let element = self.element(handle)?;
        cancel.check()?;
        if perform(&element, "AXShowMenu").is_ok() {
            return Ok("Opened the menu of".into());
        }
        let frame = frame_of(&element).ok_or_else(|| SourceError::failed("The element has no place on screen."))?;
        let kind = MouseKind::Click { button: MouseButton::Right, count: 1, modifiers: Modifiers::default() };
        self.send_mouse(frame.center(), &kind, cancel)?;
        Ok("Right clicked".into())
    }

    fn menu_bar(&self) -> Result<Vec<MenuBarEntry>, SourceError> {
        if !allowed() {
            return Err(SourceError::failed("Accessibility is not allowed for ironpet. Someone at this computer has to allow it in System Settings, Privacy & Security, Accessibility."));
        }
        let own = std::process::id();
        let privacy = ironpet_shell_core::screen_history::privacy::Privacy::new(&[]);
        let denied = |pid: u32, app: &str| privacy.check_app(&history::bundle_id(pid).unwrap_or_default(), app).is_some();
        let records = crate::screen_capture::macos_window_records().map_err(SourceError::Failed)?;
        let mut items: Vec<picture::MenuItem> = Vec::new();
        let title_of = |item: &CFType| text(item, "AXTitle").filter(|t| !t.trim().is_empty()).or_else(|| text(item, "AXDescription").filter(|t| !t.trim().is_empty())).or_else(|| text(item, "AXHelp").filter(|t| !t.trim().is_empty()));
        if let Some(pid) = self.frontmost_pid().filter(|p| *p != own) {
            let app_name = records.iter().find(|r| r.pid == pid).map(|r| r.app.clone()).unwrap_or_default();
            if !denied(pid, &app_name) {
                if let Some(bar) = attribute(&app_element(pid), "AXMenuBar").ok().flatten() {
                    for child in children_of(&bar) {
                        let name = text(&child, "AXTitle").unwrap_or_default();
                        if !name.trim().is_empty() {
                            items.push(picture::MenuItem { element: Retained(child), app: app_name.clone(), name, pid });
                        }
                    }
                }
            }
        }
        // The status items: the apps that own a window on the status layer. Each app that does not answer costs its messaging timeout, so
        // the scan stops after a time budget.
        let app_menus = items.len();
        let started = Instant::now();
        let mut seen: Vec<u32> = Vec::new();
        for record in records.iter().filter(|r| r.layer == 25 && r.pid != own) {
            if seen.contains(&record.pid) || started.elapsed() > Duration::from_secs(3) || denied(record.pid, &record.app) {
                continue;
            }
            seen.push(record.pid);
            let Some(extras) = attribute(&app_element(record.pid), "AXExtrasMenuBar").ok().flatten() else { continue };
            for child in children_of(&extras) {
                if let Some(name) = title_of(&child) {
                    items.push(picture::MenuItem { element: Retained(child), app: record.app.clone(), name, pid: record.pid });
                }
            }
        }
        let entries = items.iter().enumerate().map(|(n, i)| MenuBarEntry { pid: i.pid, app: i.app.clone(), name: i.name.clone(), status_item: n >= app_menus }).collect();
        *self.menu_items.lock().unwrap_or_else(|e| e.into_inner()) = items;
        Ok(entries)
    }

    fn open_menu_bar_item(&self, index: usize, depth: usize, budget: &Budget, cancel: &Cancel) -> Result<OpenedMenu, SourceError> {
        let (element, app, name, pid) = {
            let items = self.menu_items.lock().unwrap_or_else(|e| e.into_inner());
            let item = items.get(index).ok_or_else(|| SourceError::failed("Take a new list of the menu bar first."))?;
            (item.element.0.clone(), item.app.clone(), item.name.clone(), item.pid)
        };
        cancel.check()?;
        // SAFETY: a live element.
        unsafe { AXUIElementSetMessagingTimeout(element.as_CFTypeRef(), 0.5) };
        // AXPress on a menu bar item can block while its menu is open, so a timeout counts as open.
        let _ = perform(&element, "AXPress");
        let mut menu = None;
        for _ in 0..5 {
            std::thread::sleep(Duration::from_millis(100));
            menu = children_of(&element).into_iter().find(|c| text(c, "AXRole").as_deref() == Some("AXMenu"));
            if menu.is_some() {
                break;
            }
        }
        let mut created = Vec::new();
        if let Some(menu) = menu {
            let tree = self.read(&menu, depth, budget, &mut created);
            let frame = frame_of(&menu);
            *self.open_menu.lock().unwrap_or_else(|e| e.into_inner()) = Some(Retained(menu));
            return Ok(OpenedMenu { app, pid, name, frame, tree });
        }
        // No menu: the item opened a window (a popover). Read that app's front window.
        let window = self.windows()?.into_iter().find(|w| w.pid == pid).ok_or_else(|| SourceError::failed("The item opened no menu and no window."))?;
        let tree = self.tree(&Root::Window(window.clone()), depth, budget)?;
        Ok(OpenedMenu { app, pid, name, frame: Some(window.frame), tree })
    }

    fn close_menu(&self, cancel: &Cancel) {
        let menu = self.open_menu.lock().unwrap_or_else(|e| e.into_inner()).take();
        let Some(Retained(menu)) = menu else { return };
        // One Esc closes one level, so it repeats for open submenus, and stops when the menu is gone.
        for _ in 0..4 {
            if cancel.is_set() || attribute(&menu, "AXRole").ok().flatten().is_none() {
                return;
            }
            picture::press_escape();
            std::thread::sleep(Duration::from_millis(80));
        }
    }

    fn element_at(&self, point: Point) -> Result<Option<(u32, Node)>, SourceError> {
        let mut found: CFTypeRef = std::ptr::null();
        // SAFETY: the system-wide element is live and `found` is a valid out pointer.
        let error = unsafe { AXUIElementCopyElementAtPosition(system_wide().as_CFTypeRef(), point.x as f32, point.y as f32, &mut found) };
        if error != 0 || found.is_null() {
            return if error == 0 || error == -25212 { Ok(None) } else { Err(failed(error)) };
        }
        // SAFETY: the call gave a retained element.
        let element = unsafe { CFType::wrap_under_create_rule(found) };
        let Some(pid) = pid_of(&element) else { return Ok(None) };
        let budget = Budget::new(1, Duration::from_secs(1));
        let mut created = Vec::new();
        let node = self.read(&element, 1, &budget, &mut created);
        Ok(Some((pid, node)))
    }

    fn release(&self, handles: &[u64]) {
        let mut elements = self.elements.lock().unwrap_or_else(|e| e.into_inner());
        for handle in handles {
            elements.remove(handle);
        }
    }
}

/// Puts the own-event marker in the event's user-data field, so the input watch tells ironpet's own events from the user's
/// (`ironpet_shell_core::input_watch::OWN_EVENT_MARKER`, `DesktopInputGuard.ownEventMarker` on the server).
fn mark_own(event: &CGEvent) {
    event.set_integer_value_field(EventField::EVENT_SOURCE_USER_DATA, ironpet_shell_core::input_watch::OWN_EVENT_MARKER);
}

/// The one place this file posts a key, a click, a scroll or a pointer move: marked, then to the HID tap. Posting an event any other way
/// would make the user's input watch take it for the user's own and pause the run.
pub(super) fn post_event(event: &CGEvent) {
    mark_own(event);
    event.post(CGEventTapLocation::HID);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_event_this_file_makes_carries_the_own_event_marker_when_posted() {
        // Made from the same source as the posts, and marked by the one function that posts. Making an event needs no permission.
        let source = MacDesktop::source().expect("an event source");
        let events = [
            CGEvent::new_keyboard_event(source.clone(), 0, true).unwrap(),
            CGEvent::new_keyboard_event(source.clone(), 0, false).unwrap(),
            CGEvent::new_mouse_event(source.clone(), CGEventType::MouseMoved, CGPoint::new(1.0, 1.0), CGMouseButton::Left).unwrap(),
            CGEvent::new_mouse_event(source.clone(), CGEventType::LeftMouseDown, CGPoint::new(1.0, 1.0), CGMouseButton::Left).unwrap(),
            CGEvent::new_mouse_event(source.clone(), CGEventType::RightMouseUp, CGPoint::new(1.0, 1.0), CGMouseButton::Right).unwrap(),
            CGEvent::new_scroll_event(source, ScrollEventUnit::LINE, 2, 1, 0, 0).unwrap(),
        ];
        for event in &events {
            assert_eq!(event.get_integer_value_field(EventField::EVENT_SOURCE_USER_DATA), 0, "an event starts unmarked");
            mark_own(event);
            assert_eq!(event.get_integer_value_field(EventField::EVENT_SOURCE_USER_DATA), 0x4952_4F4E);
        }
    }

    #[test]
    fn no_event_is_posted_except_through_the_marking_function() {
        let main = include_str!("macos.rs");
        let code = main.split("#[cfg(test)]").next().unwrap();
        let direct: Vec<&str> = code.lines().filter(|l| l.contains(".post(") && !l.trim_start().starts_with("//")).collect();
        assert_eq!(direct, ["    event.post(CGEventTapLocation::HID);"], "only post_event posts: {direct:?}");
        // The picture steps (pointer move, drag, system keys, Esc to close a menu) post events too.
        let picture: Vec<&str> = include_str!("macos/picture.rs").lines().filter(|l| l.contains(".post(") && !l.trim_start().starts_with("//")).collect();
        assert!(picture.is_empty(), "picture.rs posts through post_event only: {picture:?}");
    }

    fn find<'a>(node: &'a Node, role: &str, name: &str) -> Option<&'a Node> {
        if node.role == role && node.name.as_deref() == Some(name) {
            return Some(node);
        }
        node.children.iter().find_map(|c| find(c, role, name))
    }

    /// The window list needs no permission. Prints counts only.
    #[test]
    #[ignore = "reads the windows of the session the test runs in"]
    fn the_window_list_reads_and_marks_one_focused_window_per_app() {
        let windows = MacDesktop::new().windows().expect("the window list reads");
        let apps: std::collections::HashSet<u32> = windows.iter().map(|w| w.pid).collect();
        let focused = windows.iter().filter(|w| w.focused).count();
        println!("{} windows of {} apps, {} marked focused", windows.len(), apps.len(), focused);
        assert_eq!(focused, apps.len(), "one window of each app is marked focused");
    }

    /// Opens a dialog of its own with `osascript`, reads it and presses its OK button. It runs only when this test program already has
    /// Accessibility: the test never asks for it and never grants it. Only the dialog this test opened is touched.
    #[test]
    #[ignore = "needs Accessibility for the test program, which the test never asks for"]
    fn the_real_source_reads_a_dialog_the_test_opened_and_presses_its_button() {
        if !allowed() {
            println!("SKIPPED: this test program has no Accessibility permission");
            return;
        }
        let text = format!("ironpet-desktop-test-{}", std::process::id());
        let script = format!("display dialog \"{text}\" buttons {{\"Cancel\", \"OK\"}} default button \"OK\" giving up after 40");
        let mut child = std::process::Command::new("osascript").args(["-e", &script]).stdout(std::process::Stdio::piped()).spawn().expect("osascript starts");
        let source = MacDesktop::new();
        let mut found = None;
        for _ in 0..40 {
            found = source.windows().ok().and_then(|all| all.into_iter().find(|w| w.pid == child.id()));
            if found.is_some() {
                break;
            }
            std::thread::sleep(Duration::from_millis(250));
        }
        let Some(window) = found else {
            let _ = child.kill();
            panic!("the dialog never appeared in the window list");
        };
        let tree = source.tree(&Root::Window(window.clone()), 6, &Budget::new(500, Duration::from_secs(10))).expect("the dialog's tree reads");
        let button = find(&tree, "AXButton", "OK").expect("the OK button is in the outline");
        println!("dialog outline root {} with {} children", tree.role, tree.children.len());
        let action = source.press(button.handle, &Cancel::new()).expect("the button presses");
        println!("pressed with {action}");
        let output = child.wait_with_output().unwrap();
        let said = String::from_utf8_lossy(&output.stdout);
        assert!(said.contains("button returned:OK"), "osascript saw the press: {said}");
    }
}
