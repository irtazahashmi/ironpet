//! Reads and operates the apps of this computer for the desktop tools: one `DesktopSource` for each system. shell-core decides what a
//! call may do (the switch, the refs, the window match, ironpet's own windows) and this module only talks to the system.
//!
//! - macOS: Accessibility (`AXUIElement`), behind Privacy & Security, Accessibility. Keys and the pointer go through `CGEvent`.
//! - Windows: UI Automation on one worker thread, and `SendInput` for keys and the pointer.
//! - Linux: nothing for the desktop tools, and the Permissions page says so. Screen history has its own reader (`linux`), which reads
//!   through AT-SPI.

use std::sync::Arc;

use ironpet_shell_core::device_tools::desktop::DesktopSource;

// The events of a Windows pointer move, drag, system key and context menu, with a fake sink to test them. Built on every system in tests.
#[cfg(any(windows, test))]
mod input_plan;
#[cfg(any(windows, test))]
mod launch;
#[cfg(target_os = "macos")]
mod macos;
#[cfg(target_os = "linux")]
pub(crate) mod linux;
#[cfg(windows)]
pub(crate) mod windows;

#[cfg(windows)]
pub(crate) use self::windows::displays;
#[cfg(windows)]
pub(crate) use self::windows::input_watch::InputWatch as UserInputWatch;

/// The source for this system, or None where ironpet cannot read or operate other apps (Linux).
pub fn system_source() -> Option<Arc<dyn DesktopSource>> {
    #[cfg(target_os = "macos")]
    {
        Some(Arc::new(macos::MacDesktop::new()))
    }
    #[cfg(windows)]
    {
        Some(Arc::new(windows::WindowsDesktop::new()))
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        None
    }
}

/// The macOS source of screen history: Accessibility over the same `MacDesktop` reads, and the system calls for the lock screen, the key,
/// scroll and click ages, and the power state.
#[cfg(target_os = "macos")]
pub fn screen_history_source() -> Arc<dyn ironpet_shell_core::screen_history::ScreenSource + Send + Sync> {
    Arc::new(macos::history::MacScreenSource::new())
}

/// `(on battery, Low Power Mode)`.
#[cfg(target_os = "macos")]
pub fn power_state() -> (bool, bool) {
    macos::history::power_state()
}

/// The Windows source of screen history: UI Automation over the same worker the desktop tools use, and plain Win32 calls for the
/// front window, the lock screen and the idle time.
#[cfg(windows)]
pub fn screen_history_source() -> Arc<dyn ironpet_shell_core::screen_history::ScreenSource + Send + Sync> {
    Arc::new(windows::history::WindowsScreenSource::new())
}

/// `(on battery, battery saver)`.
#[cfg(windows)]
pub fn power_state() -> (bool, bool) {
    windows::history::power_state()
}

/// The Linux source of screen history: AT-SPI, with X11 or the bus's own events for the window in front.
#[cfg(target_os = "linux")]
pub fn screen_history_source() -> Arc<dyn ironpet_shell_core::screen_history::ScreenSource + Send + Sync> {
    linux::screen_history_source()
}

/// `(on battery, battery saver)`.
#[cfg(target_os = "linux")]
pub fn power_state() -> (bool, bool) {
    linux::power_state()
}
