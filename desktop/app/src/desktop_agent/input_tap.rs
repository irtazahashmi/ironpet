//! The user's own mouse and keyboard on this computer while a voice agent run of this device acts on it (see
//! `ironpet_shell_core::input_watch`). On the Mac it is a listen-only event tap on its own thread: it sees every key press, click,
//! scroll and pointer move, takes no event from the app in front and changes none. It sends the debounced events to the server.
//!
//! A tap that listens to keys needs Input Monitoring. Without it macOS refuses the tap, and the watch listens to the mouse only (the
//! click, the scroll and the pointer). Esc is still read from the keyboard state by the app's own Esc poll, which needs no permission.
//! The tap exists only while the watch decision says so, and its thread ends with it.

use std::sync::atomic::{AtomicBool, Ordering};

use ironpet_shell_core::input_watch::Sender;

static RUNNING: AtomicBool = AtomicBool::new(false);
static HEARS_KEYS: AtomicBool = AtomicBool::new(false);

/// Whether a watch runs now. For the end-to-end check's dump.
#[cfg(feature = "e2e-hooks")]
pub fn running() -> bool {
    RUNNING.load(Ordering::Relaxed)
}

/// Whether the running watch hears the keyboard, which needs Input Monitoring.
#[cfg(feature = "e2e-hooks")]
pub fn hears_keys() -> bool {
    RUNNING.load(Ordering::Relaxed) && HEARS_KEYS.load(Ordering::Relaxed)
}

/// A running watch. Dropping it stops the tap and ends its thread.
pub struct InputWatch {
    /// Held for its `Drop`, which stops the tap.
    #[cfg(target_os = "macos")]
    _tap: mac::Tap,
    #[cfg(windows)]
    _hooks: win::Hooks,
}

impl Drop for InputWatch {
    fn drop(&mut self) {
        RUNNING.store(false, Ordering::Relaxed);
    }
}

impl InputWatch {
    /// Starts the tap. `Err` when macOS refuses even a mouse tap, or on a platform without a watch yet.
    pub fn start(sender: Sender) -> Result<InputWatch, String> {
        #[cfg(target_os = "macos")]
        {
            let (tap, hears_keys) = mac::Tap::start(sender)?;
            HEARS_KEYS.store(hears_keys, Ordering::Relaxed);
            RUNNING.store(true, Ordering::Relaxed);
            Ok(InputWatch { _tap: tap })
        }
        #[cfg(windows)]
        {
            let hooks = win::Hooks::start(sender)?;
            HEARS_KEYS.store(true, Ordering::Relaxed);
            RUNNING.store(true, Ordering::Relaxed);
            Ok(InputWatch { _hooks: hooks })
        }
        #[cfg(not(any(target_os = "macos", windows)))]
        {
            let _ = sender;
            Err("This computer has no input watch yet.".into())
        }
    }
}

/// The Windows watch: the two low-level hooks of `desktop_control`, whose filter drops this app's own injected input, feed the same
/// relay the Mac's tap does. Esc, a click, a key and a scroll post at once. A pointer move posts at most once per 250 ms.
#[cfg(windows)]
mod win {
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant};

    use ironpet_shell_core::input_watch::{Relay, Sender};

    use crate::desktop_control::UserInputWatch;

    pub struct Hooks {
        hooks: Option<UserInputWatch>,
        flusher: Option<std::thread::JoinHandle<()>>,
        stopping: Arc<AtomicBool>,
    }

    impl Hooks {
        pub fn start(sender: Sender) -> Result<Hooks, String> {
            let began = Instant::now();
            let sender = Arc::new(sender);
            let relay = Arc::new(Mutex::new(Relay::new()));
            let stopping = Arc::new(AtomicBool::new(false));
            let hooks = {
                let (sender, relay) = (sender.clone(), relay.clone());
                UserInputWatch::start(move |input| {
                    // The hooks' filter already dropped what ironpet injected, so no event here carries the own-event marker.
                    let posted = relay.lock().ok().and_then(|mut relay| relay.feed(input.raw(), 0, began.elapsed()));
                    if let Some(posted) = posted {
                        sender.send(posted);
                    }
                })
                .map_err(|e| match e {
                    ironpet_shell_core::device_tools::desktop::SourceError::Failed(text) => text,
                    other => format!("The input watch did not start: {other:?}"),
                })?
            };
            // The end of a quick pointer move is held back for up to 250 ms. This posts it when no further event comes.
            let flusher = {
                let stopping = stopping.clone();
                std::thread::Builder::new()
                    .name("input-watch-flush".into())
                    .spawn(move || {
                        while !stopping.load(Ordering::Relaxed) {
                            std::thread::sleep(Duration::from_millis(50));
                            let posted = relay.lock().ok().and_then(|mut relay| relay.flush(began.elapsed()));
                            if let Some(posted) = posted {
                                sender.send(posted);
                            }
                        }
                    })
                    .ok()
            };
            Ok(Hooks { hooks: Some(hooks), flusher, stopping })
        }
    }

    impl Drop for Hooks {
        fn drop(&mut self) {
            self.stopping.store(true, Ordering::Relaxed);
            // Removing the hooks first means no event arrives while the flusher ends.
            drop(self.hooks.take());
            if let Some(flusher) = self.flusher.take() {
                let _ = flusher.join();
            }
        }
    }
}

#[cfg(target_os = "macos")]
mod mac {
    use std::cell::Cell;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant};

    use core_foundation::runloop::{kCFRunLoopCommonModes, CFRunLoop};
    use core_graphics::event::{CGEvent, CGEventTap, CGEventTapLocation, CGEventTapOptions, CGEventTapPlacement, CGEventType, EventField};
    use core_graphics::geometry::CGPoint;
    use ironpet_shell_core::input_watch::{is_own_event, Raw, Relay, Sender};

    /// The key code of Esc on a Mac keyboard.
    const ESCAPE_CODE: i64 = 53;

    pub struct Tap {
        run_loop: CFRunLoop,
        thread: Option<std::thread::JoinHandle<()>>,
        flusher: Option<std::thread::JoinHandle<()>>,
        stopping: Arc<AtomicBool>,
    }

    impl Drop for Tap {
        fn drop(&mut self) {
            self.stopping.store(true, Ordering::Relaxed);
            // `stop` does nothing before the loop has started to run, so it is repeated until the tap thread ends.
            if let Some(thread) = self.thread.take() {
                while !thread.is_finished() {
                    self.run_loop.stop();
                    std::thread::sleep(Duration::from_millis(5));
                }
                let _ = thread.join();
            }
            if let Some(flusher) = self.flusher.take() {
                let _ = flusher.join();
            }
        }
    }

    /// What one tap event means as the user's input. `None` for an event no one needs.
    pub(super) fn raw_of(kind: CGEventType, code: i64, autorepeat: bool, distance: f64) -> Option<Raw> {
        match kind {
            CGEventType::KeyDown if code == ESCAPE_CODE => (!autorepeat).then_some(Raw::Escape),
            CGEventType::KeyDown => Some(Raw::Key),
            CGEventType::LeftMouseDown | CGEventType::RightMouseDown => Some(Raw::MouseDown),
            CGEventType::ScrollWheel => Some(Raw::Scroll),
            CGEventType::MouseMoved => Some(Raw::MouseMoved(distance)),
            _ => None,
        }
    }

    extern "C" {
        fn CGEventTapEnable(tap: *const std::ffi::c_void, enable: bool);
        /// Whether Input Monitoring is granted. Unlike making a key tap, it never shows the macOS prompt.
        fn CGPreflightListenEventAccess() -> bool;
    }

    impl Tap {
        pub fn start(sender: Sender) -> Result<(Tap, bool), String> {
            let (ready_tx, ready_rx) = std::sync::mpsc::channel::<Result<(CFRunLoop, bool), String>>();
            let began = Instant::now();
            let sender = Arc::new(sender);
            let relay = Arc::new(Mutex::new(Relay::new()));
            let stopping = Arc::new(AtomicBool::new(false));
            let thread = {
                let (sender, relay) = (sender.clone(), relay.clone());
                std::thread::Builder::new()
                    .name("input-watch-tap".into())
                    .spawn(move || run(sender, relay, began, ready_tx))
                    .map_err(|e| format!("The input watch could not start: {e}"))?
            };
            // The end of a quick pointer move is held back for up to 250 ms. This posts it when no further event comes.
            let flusher = {
                let (sender, relay, stopping) = (sender, relay, stopping.clone());
                std::thread::Builder::new().name("input-watch-flush".into()).spawn(move || {
                    while !stopping.load(Ordering::Relaxed) {
                        std::thread::sleep(Duration::from_millis(50));
                        let posted = relay.lock().ok().and_then(|mut relay| relay.flush(began.elapsed()));
                        if let Some(posted) = posted {
                            sender.send(posted);
                        }
                    }
                }).ok()
            };
            match ready_rx.recv() {
                Ok(Ok((run_loop, hears_keys))) => Ok((Tap { run_loop, thread: Some(thread), flusher, stopping }, hears_keys)),
                Ok(Err(why)) => {
                    stopping.store(true, Ordering::Relaxed);
                    let _ = thread.join();
                    if let Some(flusher) = flusher {
                        let _ = flusher.join();
                    }
                    Err(why)
                }
                Err(_) => {
                    stopping.store(true, Ordering::Relaxed);
                    if let Some(flusher) = flusher {
                        let _ = flusher.join();
                    }
                    Err("The input watch ended before it started.".into())
                }
            }
        }
    }

    fn run(sender: Arc<Sender>, relay: Arc<Mutex<Relay>>, began: Instant, ready: std::sync::mpsc::Sender<Result<(CFRunLoop, bool), String>>) {
        let last = Cell::new(None::<CGPoint>);
        let port = Cell::new(std::ptr::null::<std::ffi::c_void>());
        let callback = |_proxy, kind: CGEventType, event: &CGEvent| {
            if matches!(kind, CGEventType::TapDisabledByTimeout | CGEventType::TapDisabledByUserInput) {
                let tap = port.get();
                if !tap.is_null() {
                    // SAFETY: the port is the tap this callback belongs to, and it lives while the callback runs.
                    unsafe { CGEventTapEnable(tap, true) };
                }
                return None;
            }
            let user = event.get_integer_value_field(EventField::EVENT_SOURCE_USER_DATA);
            let is_key = matches!(kind, CGEventType::KeyDown);
            let code = if is_key { event.get_integer_value_field(EventField::KEYBOARD_EVENT_KEYCODE) } else { 0 };
            let autorepeat = is_key && event.get_integer_value_field(EventField::KEYBOARD_EVENT_AUTOREPEAT) != 0;
            let mut distance = 0.0;
            if matches!(kind, CGEventType::MouseMoved) {
                if is_own_event(user) {
                    last.set(None);
                } else {
                    let here = event.location();
                    if let Some(before) = last.get() {
                        distance = (here.x - before.x).hypot(here.y - before.y);
                    }
                    last.set(Some(here));
                }
            }
            if let Some(raw) = raw_of(kind, code, autorepeat, distance) {
                let posted = relay.lock().ok().and_then(|mut relay| relay.feed(raw, user, began.elapsed()));
                if let Some(posted) = posted {
                    sender.send(posted);
                }
            }
            // A listen-only tap changes nothing.
            None
        };
        let mouse = [CGEventType::LeftMouseDown, CGEventType::RightMouseDown, CGEventType::ScrollWheel, CGEventType::MouseMoved];
        let with_keys = [&[CGEventType::KeyDown][..], &mouse[..]].concat();
        let make = |events: Vec<CGEventType>| CGEventTap::new(CGEventTapLocation::Session, CGEventTapPlacement::HeadInsertEventTap, CGEventTapOptions::ListenOnly, events, callback);
        // Keys need Input Monitoring. Making a key tap without it would show the macOS prompt in the middle of a run, so the grant is
        // checked first (no prompt) and a tap without keys is made when it is missing. The Permissions page is where it is allowed.
        // SAFETY: a plain query of the permission.
        let keys_allowed = unsafe { CGPreflightListenEventAccess() };
        let made = if keys_allowed { make(with_keys).map(|tap| (tap, true)).or_else(|()| make(mouse.to_vec()).map(|tap| (tap, false))) } else { make(mouse.to_vec()).map(|tap| (tap, false)) };
        let Ok((tap, hears_keys)) = made else {
            let _ = ready.send(Err("macOS refused the input watch.".into()));
            return;
        };
        let Ok(source) = tap.mach_port.create_runloop_source(0) else {
            let _ = ready.send(Err("The input watch has no run loop source.".into()));
            return;
        };
        let run_loop = CFRunLoop::get_current();
        // SAFETY: the common modes constant is a static CFString.
        run_loop.add_source(&source, unsafe { kCFRunLoopCommonModes });
        {
            use core_foundation::base::TCFType;
            port.set(tap.mach_port.as_concrete_TypeRef() as *const std::ffi::c_void);
        }
        tap.enable();
        let _ = ready.send(Ok((run_loop, hears_keys)));
        CFRunLoop::run_current();
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn a_tap_event_becomes_the_users_input() {
            assert_eq!(raw_of(CGEventType::KeyDown, 53, false, 0.0), Some(Raw::Escape));
            assert_eq!(raw_of(CGEventType::KeyDown, 53, true, 0.0), None, "a held Esc is not a second press");
            assert_eq!(raw_of(CGEventType::KeyDown, 0, true, 0.0), Some(Raw::Key));
            assert_eq!(raw_of(CGEventType::LeftMouseDown, 0, false, 0.0), Some(Raw::MouseDown));
            assert_eq!(raw_of(CGEventType::RightMouseDown, 0, false, 0.0), Some(Raw::MouseDown));
            assert_eq!(raw_of(CGEventType::ScrollWheel, 0, false, 0.0), Some(Raw::Scroll));
            assert_eq!(raw_of(CGEventType::MouseMoved, 0, false, 12.0), Some(Raw::MouseMoved(12.0)));
            assert_eq!(raw_of(CGEventType::LeftMouseUp, 0, false, 0.0), None);
        }
    }
}
