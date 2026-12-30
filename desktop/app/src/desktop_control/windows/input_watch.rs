//! Watches the user's own mouse and keyboard with the two low-level hooks, for the voice agent to pause when the user takes over and to
//! stop on Esc twice. It runs only while it is started: the caller starts it while a run is active or ink shows, and stops it after.
//!
//! A low-level hook needs a thread with a message loop, and Windows removes a hook whose callback takes longer than
//! `LowLevelHooksTimeout`. So the callbacks only copy the fields of the event into a channel. A second thread decides what the event
//! means (`InputFilter`, which drops injected events, so the agent's own input never pauses it) and calls `on_input`.
//!
//! `desktop_agent::input_tap` starts it and relays what `on_input` gets to the input route.
#![allow(dead_code)]

use std::ptr::null_mut;
use std::sync::mpsc::{channel, Sender};
use std::sync::Mutex;
use std::thread::JoinHandle;

use ironpet_shell_core::device_tools::desktop::SourceError;
use ironpet_shell_core::windows_input::{InputFilter, RawEvent, UserInput};
use windows_sys::Win32::Foundation::{LPARAM, LRESULT, WPARAM};
use windows_sys::Win32::System::Threading::GetCurrentThreadId;
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CallNextHookEx, GetMessageW, PeekMessageW, PostThreadMessageW, PM_NOREMOVE, SetWindowsHookExW, UnhookWindowsHookEx, KBDLLHOOKSTRUCT, MSG, MSLLHOOKSTRUCT, WH_KEYBOARD_LL, WH_MOUSE_LL, WM_QUIT,
};

/// Where the hook callbacks put events. None while no watch runs. A callback never waits for this lock.
static SINK: Mutex<Option<Sender<RawEvent>>> = Mutex::new(None);

fn post(event: RawEvent) {
    if let Ok(guard) = SINK.try_lock() {
        if let Some(sink) = guard.as_ref() {
            let _ = sink.send(event);
        }
    }
}

unsafe extern "system" fn keyboard_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code >= 0 && lparam != 0 {
        // SAFETY: for `WH_KEYBOARD_LL` with a non-negative code, `lparam` points to a KBDLLHOOKSTRUCT valid for this call.
        let data = unsafe { &*(lparam as *const KBDLLHOOKSTRUCT) };
        post(RawEvent::Keyboard { message: wparam as u32, vk: data.vkCode, flags: data.flags });
    }
    // SAFETY: passes the event on, as a hook must.
    unsafe { CallNextHookEx(null_mut(), code, wparam, lparam) }
}

unsafe extern "system" fn mouse_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code >= 0 && lparam != 0 {
        // SAFETY: for `WH_MOUSE_LL` with a non-negative code, `lparam` points to an MSLLHOOKSTRUCT valid for this call.
        let data = unsafe { &*(lparam as *const MSLLHOOKSTRUCT) };
        post(RawEvent::Mouse { message: wparam as u32, x: data.pt.x, y: data.pt.y, flags: data.flags });
    }
    // SAFETY: passes the event on, as a hook must.
    unsafe { CallNextHookEx(null_mut(), code, wparam, lparam) }
}

/// A running watch. Dropping it, or `stop`, removes the hooks and ends both threads.
pub(crate) struct InputWatch {
    hook_thread: u32,
    threads: Vec<JoinHandle<()>>,
}

impl InputWatch {
    /// Starts the hooks. `on_input` runs on its own thread for each event of the user's.
    pub(crate) fn start(on_input: impl Fn(UserInput) + Send + 'static) -> Result<Self, SourceError> {
        let (events, received) = channel::<RawEvent>();
        {
            let mut sink = SINK.lock().unwrap_or_else(|e| e.into_inner());
            if sink.is_some() {
                return Err(SourceError::failed("The input watch is already running."));
            }
            *sink = Some(events);
        }
        let (ready_tx, ready_rx) = channel::<Result<u32, String>>();
        let hooks = std::thread::Builder::new().name("ironpet-input-hooks".into()).spawn(move || {
            // SAFETY: both hooks are installed on this thread, which runs the message loop they need, and are removed before it ends.
            unsafe {
                let keyboard = SetWindowsHookExW(WH_KEYBOARD_LL, Some(keyboard_proc), null_mut(), 0);
                let mouse = SetWindowsHookExW(WH_MOUSE_LL, Some(mouse_proc), null_mut(), 0);
                if keyboard.is_null() || mouse.is_null() {
                    if !keyboard.is_null() {
                        UnhookWindowsHookEx(keyboard);
                    }
                    if !mouse.is_null() {
                        UnhookWindowsHookEx(mouse);
                    }
                    let _ = ready_tx.send(Err("Windows did not accept the input hooks.".into()));
                    return;
                }
                let mut message: MSG = std::mem::zeroed();
                // A thread has no message queue until it first asks for a message. Without one, a quick `stop` could not post `WM_QUIT`.
                PeekMessageW(&mut message, null_mut(), 0, 0, PM_NOREMOVE);
                let _ = ready_tx.send(Ok(GetCurrentThreadId()));
                while GetMessageW(&mut message, null_mut(), 0, 0) > 0 {}
                UnhookWindowsHookEx(keyboard);
                UnhookWindowsHookEx(mouse);
            }
        });
        let fail = |text: String| {
            *SINK.lock().unwrap_or_else(|e| e.into_inner()) = None;
            Err(SourceError::failed(text))
        };
        let hooks = match hooks {
            Ok(handle) => handle,
            Err(error) => return fail(format!("The input watch could not start: {error}.")),
        };
        let hook_thread = match ready_rx.recv() {
            Ok(Ok(id)) => id,
            Ok(Err(text)) => {
                let _ = hooks.join();
                return fail(text);
            }
            Err(_) => return fail("The input watch stopped before it started.".into()),
        };
        let filter = std::thread::Builder::new().name("ironpet-input-filter".into()).spawn(move || {
            let mut filter = InputFilter::new();
            while let Ok(event) = received.recv() {
                if let Some(input) = filter.filter(event) {
                    on_input(input);
                }
            }
        });
        let Ok(filter) = filter else {
            // SAFETY: the thread id is the hook thread's, which is running its message loop.
            unsafe { PostThreadMessageW(hook_thread, WM_QUIT, 0, 0) };
            let _ = hooks.join();
            return fail("The input watch could not start its filter.".into());
        };
        Ok(Self { hook_thread, threads: vec![hooks, filter] })
    }

    /// Removes the hooks and waits for both threads.
    pub(crate) fn stop(mut self) {
        self.shut_down();
    }

    fn shut_down(&mut self) {
        if self.threads.is_empty() {
            return;
        }
        // SAFETY: `WM_QUIT` ends the message loop of the hook thread, which then removes its hooks.
        unsafe { PostThreadMessageW(self.hook_thread, WM_QUIT, 0, 0) };
        // Dropping the sink closes the channel, which ends the filter thread.
        *SINK.lock().unwrap_or_else(|e| e.into_inner()) = None;
        for thread in self.threads.drain(..) {
            let _ = thread.join();
        }
    }
}

impl Drop for InputWatch {
    fn drop(&mut self) {
        self.shut_down();
    }
}
