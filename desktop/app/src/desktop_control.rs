//! Reads and operates the apps of this computer for the desktop tools: one `DesktopSource` for each system. shell-core decides what a
//! call may do (the switch, the refs, the window match, ironpet's own windows) and this module only talks to the system.
//!
//! - macOS: Accessibility (`AXUIElement`), behind Privacy & Security, Accessibility. Keys and the pointer go through `CGEvent`.
//! - Windows: UI Automation on one worker thread, and `SendInput` for keys and the pointer.
//! - Linux: nothing. There is no source, and the Permissions page says so.

use std::sync::Arc;

use ironpet_shell_core::device_tools::desktop::DesktopSource;

#[cfg(target_os = "macos")]
mod macos;
#[cfg(windows)]
pub(crate) mod windows;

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
