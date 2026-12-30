//! Tells the app when a call app starts and ends a call, while meetings are on. Windows reads the microphone keys of the privacy
//! settings in the registry and waits for the registry's change notice, so it does not poll. Linux reads `pw-dump` every 3 seconds.
//! Neither runs while the feature is off: the thread exists only between `start` and `stop`.
//!
//! The reading only ever sees which program holds the microphone. It opens no audio device and records nothing.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::Instant;
#[cfg(not(windows))]
use std::time::Duration;

use ironpet_shell_core::call_apps::{app_by_id, CallApp};
use ironpet_shell_core::call_detector::{CallDetector, CallEvent};

pub struct Watch {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
    #[cfg(windows)]
    wake: windows_sys::Win32::Foundation::HANDLE,
}

impl Watch {
    /// Starts watching. `on_event` runs on the watcher's thread with the app of a call that began or ended. `ignored` is read on every
    /// pass, so a change of the user's list applies without a restart.
    pub fn start(ignored: Arc<dyn Fn() -> Vec<String> + Send + Sync>, on_event: impl Fn(&'static CallApp, bool) + Send + 'static) -> Watch {
        let stop = Arc::new(AtomicBool::new(false));
        #[cfg(windows)]
        let (wake, wake_for_thread) = {
            // SAFETY: a plain manual-reset event, closed in `Drop` after the thread ended.
            let event = unsafe { windows_sys::Win32::System::Threading::CreateEventW(std::ptr::null(), 1, 0, std::ptr::null()) };
            (event, event as isize)
        };
        let flag = stop.clone();
        let thread = std::thread::spawn(move || {
            let mut detector = CallDetector::new();
            let started = Instant::now();
            let own_pid = std::process::id();
            loop {
                if flag.load(Ordering::SeqCst) {
                    break;
                }
                let holding: Vec<&'static CallApp> = holders(own_pid, &ignored());
                let ids: Vec<&str> = holding.iter().map(|a| a.id).collect();
                for event in detector.tick(started.elapsed().as_secs_f64(), &ids) {
                    let (id, began) = match &event {
                        CallEvent::Started(id) => (id.as_str(), true),
                        CallEvent::Ended(id) => (id.as_str(), false),
                    };
                    if let Some(app) = app_by_id(id) {
                        on_event(app, began);
                    }
                }
                // With nobody on the microphone the thread sleeps until the registry changes (Windows), or for one poll (Linux).
                let busy = !ids.is_empty() || !detector.active().is_empty();
                #[cfg(windows)]
                windows_impl::wait(wake_for_thread, &flag, busy);
                #[cfg(not(windows))]
                {
                    let _ = busy;
                    sleep_unless_stopped(&flag, Duration::from_secs(ironpet_shell_core::call_detector::LINUX_POLL_SECS));
                }
            }
        });
        Watch {
            stop,
            thread: Some(thread),
            #[cfg(windows)]
            wake,
        }
    }

    pub fn stop(mut self) {
        self.shutdown();
    }

    fn shutdown(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        #[cfg(windows)]
        // SAFETY: the event is valid until `Drop` closes it.
        unsafe {
            windows_sys::Win32::System::Threading::SetEvent(self.wake);
        }
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

impl Drop for Watch {
    fn drop(&mut self) {
        self.shutdown();
        #[cfg(windows)]
        // SAFETY: the thread has ended, so nothing waits on the event.
        unsafe {
            windows_sys::Win32::Foundation::CloseHandle(self.wake);
        }
    }
}

#[cfg(not(windows))]
fn sleep_unless_stopped(stop: &AtomicBool, total: Duration) {
    let until = Instant::now() + total;
    while Instant::now() < until && !stop.load(Ordering::SeqCst) {
        std::thread::sleep(Duration::from_millis(100));
    }
}

/// The apps that hold the microphone now.
fn holders(own_pid: u32, ignored: &[String]) -> Vec<&'static CallApp> {
    #[cfg(windows)]
    {
        let _ = own_pid;
        windows_impl::in_use(ignored)
    }
    #[cfg(target_os = "linux")]
    {
        use ironpet_shell_core::linux_capture::{read_streams, Tools};
        read_streams(&Tools::default()).map(|streams| ironpet_shell_core::call_apps::mic_holders(&streams, own_pid, ignored)).unwrap_or_default()
    }
    #[cfg(not(any(windows, target_os = "linux")))]
    {
        let _ = (own_pid, ignored);
        Vec::new()
    }
}

#[cfg(windows)]
mod windows_impl {
    use std::sync::atomic::{AtomicBool, Ordering};

    use ironpet_shell_core::call_apps::{app_for_program, program_of_consent_key, CallApp};
    use ironpet_shell_core::call_detector::consent_in_use;
    use windows_sys::Win32::Foundation::{ERROR_SUCCESS, HANDLE, WAIT_OBJECT_0};
    use windows_sys::Win32::System::Registry::{
        RegCloseKey, RegEnumKeyExW, RegNotifyChangeKeyValue, RegOpenKeyExW, RegQueryValueExW, HKEY, HKEY_CURRENT_USER, KEY_NOTIFY, KEY_READ, REG_NOTIFY_CHANGE_LAST_SET,
        REG_NOTIFY_CHANGE_NAME,
    };
    use windows_sys::Win32::System::Threading::{CreateEventW, ResetEvent, WaitForMultipleObjects};

    const MICROPHONE: &str = r"SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone";

    fn wide(text: &str) -> Vec<u16> {
        text.encode_utf16().chain(std::iter::once(0)).collect()
    }

    fn open(parent: HKEY, path: &str, access: u32) -> Option<HKEY> {
        let mut key: HKEY = std::ptr::null_mut();
        // SAFETY: `path` is NUL-terminated and `key` is a local out parameter.
        (unsafe { RegOpenKeyExW(parent, wide(path).as_ptr(), 0, access, &mut key) } == ERROR_SUCCESS).then_some(key)
    }

    fn subkeys(key: HKEY) -> Vec<String> {
        let mut names = Vec::new();
        for index in 0.. {
            let mut buffer = [0u16; 512];
            let mut length = buffer.len() as u32;
            // SAFETY: the buffer and its length describe the same memory.
            let status = unsafe { RegEnumKeyExW(key, index, buffer.as_mut_ptr(), &mut length, std::ptr::null(), std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut()) };
            if status != ERROR_SUCCESS {
                break;
            }
            names.push(String::from_utf16_lossy(&buffer[..length as usize]));
        }
        names
    }

    fn qword(key: HKEY, name: &str) -> u64 {
        let (mut value, mut size, mut kind) = (0u64, 8u32, 0u32);
        // SAFETY: `value` has the 8 bytes a REG_QWORD needs.
        let status = unsafe { RegQueryValueExW(key, wide(name).as_ptr(), std::ptr::null(), &mut kind, &mut value as *mut u64 as *mut u8, &mut size) };
        if status == ERROR_SUCCESS {
            value
        } else {
            0
        }
    }

    /// The Windows build number, from the registry (`GetVersionEx` reports an older one to a program without a manifest). 0 when unread.
    pub fn build_number() -> u32 {
        use windows_sys::Win32::System::Registry::HKEY_LOCAL_MACHINE;
        let Some(key) = open(HKEY_LOCAL_MACHINE, r"SOFTWARE\Microsoft\Windows NT\CurrentVersion", KEY_READ) else { return 0 };
        let mut buffer = [0u16; 32];
        let mut size = (buffer.len() * 2) as u32;
        let mut kind = 0u32;
        // SAFETY: the buffer and its size in bytes describe the same memory.
        let status = unsafe { RegQueryValueExW(key, wide("CurrentBuildNumber").as_ptr(), std::ptr::null(), &mut kind, buffer.as_mut_ptr() as *mut u8, &mut size) };
        // SAFETY: a key opened above.
        unsafe { RegCloseKey(key) };
        if status != ERROR_SUCCESS {
            return 0;
        }
        let length = (size as usize / 2).min(buffer.len());
        String::from_utf16_lossy(&buffer[..length]).trim_end_matches('\0').trim().parse().unwrap_or(0)
    }

    /// The call apps whose entry in the microphone key says the microphone is in use.
    pub fn in_use(ignored: &[String]) -> Vec<&'static CallApp> {
        let mut found: Vec<&CallApp> = Vec::new();
        let Some(root) = open(HKEY_CURRENT_USER, MICROPHONE, KEY_READ) else { return found };
        let mut leaves: Vec<(HKEY, String)> = Vec::new();
        for name in subkeys(root) {
            if name == "NonPackaged" {
                if let Some(non_packaged) = open(root, &name, KEY_READ) {
                    for child in subkeys(non_packaged) {
                        if let Some(leaf) = open(non_packaged, &child, KEY_READ) {
                            leaves.push((leaf, child));
                        }
                    }
                    // SAFETY: a key opened above.
                    unsafe { RegCloseKey(non_packaged) };
                }
            } else if let Some(leaf) = open(root, &name, KEY_READ) {
                leaves.push((leaf, name));
            }
        }
        for (leaf, name) in leaves {
            if consent_in_use(qword(leaf, "LastUsedTimeStart"), qword(leaf, "LastUsedTimeStop")) {
                if let Some(app) = app_for_program(&program_of_consent_key(&name), ignored) {
                    if !found.iter().any(|a| a.id == app.id) {
                        found.push(app);
                    }
                }
            }
            // SAFETY: a key opened above.
            unsafe { RegCloseKey(leaf) };
        }
        // SAFETY: a key opened above.
        unsafe { RegCloseKey(root) };
        found
    }

    /// Waits for the registry to change, `wake` to be set, or a second to pass while an app holds the microphone (the detector's
    /// debounce needs the time to pass). With nobody on the microphone it waits for a change, a minute at most.
    pub fn wait(wake: isize, stop: &AtomicBool, busy: bool) {
        let Some(key) = open(HKEY_CURRENT_USER, MICROPHONE, KEY_NOTIFY) else {
            std::thread::sleep(std::time::Duration::from_secs(5));
            return;
        };
        // SAFETY: an automatic-reset event closed below; the key stays open until the wait ends.
        let changed: HANDLE = unsafe { CreateEventW(std::ptr::null(), 1, 0, std::ptr::null()) };
        // SAFETY: `key` and `changed` are valid; the notice is asynchronous and signals `changed`.
        let armed = unsafe { RegNotifyChangeKeyValue(key, 1, REG_NOTIFY_CHANGE_LAST_SET | REG_NOTIFY_CHANGE_NAME, changed, 1) } == ERROR_SUCCESS;
        if armed && !stop.load(Ordering::SeqCst) {
            let handles = [changed, wake as HANDLE];
            let timeout = if busy { 1_000 } else { 60_000 };
            // SAFETY: two valid handles.
            let result = unsafe { WaitForMultipleObjects(2, handles.as_ptr(), 0, timeout) };
            let _ = result == WAIT_OBJECT_0;
        } else {
            std::thread::sleep(std::time::Duration::from_secs(1));
        }
        // SAFETY: closed once, after the wait.
        unsafe {
            ResetEvent(changed);
            windows_sys::Win32::Foundation::CloseHandle(changed);
            RegCloseKey(key);
        }
    }
}

/// The Windows build number, 0 when it cannot be read.
#[cfg(windows)]
pub fn windows_build() -> u32 {
    windows_impl::build_number()
}

/// The call apps that hold the microphone now, for the source picker: the app of a running call is the one to record.
pub fn mic_holders_now(own_pid: u32, ignored: &[String]) -> Vec<&'static CallApp> {
    holders(own_pid, ignored)
}
