//! Reaches Calendar and Reminders for the five tools of "Calendar and Reminders": one `CalendarSource`, on macOS only. shell-core decides
//! what a call may do (the switch, the checks, the dates, the answers) and this module only talks to EventKit.
//!
//! - macOS: EventKit through `objc2-event-kit`, behind Privacy & Security, Calendars and Reminders.
//! - Windows and Linux: nothing. There is no source, so the tools are not listed and the Permissions page has no block for them.

use std::sync::Arc;

use ironpet_shell_core::device_tools::calendar::CalendarSource;

#[cfg(target_os = "macos")]
pub mod macos;

/// The source for this system, or None where ironpet has no Calendar and Reminders to use (Windows, Linux).
pub fn system_source() -> Option<Arc<dyn CalendarSource>> {
    #[cfg(target_os = "macos")]
    {
        Some(Arc::new(macos::MacCalendar::new()))
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
}

/// Reads whether this program may use Calendar events, for the Permissions page. Only a Mac has the setting.
pub fn calendars_probe() -> Option<fn() -> ironpet_shell_core::device_tools::calendar::Access> {
    #[cfg(target_os = "macos")]
    {
        Some(macos::calendars_access)
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
}

/// The same for Reminders.
pub fn reminders_probe() -> Option<fn() -> ironpet_shell_core::device_tools::calendar::Access> {
    #[cfg(target_os = "macos")]
    {
        Some(macos::reminders_access)
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
}
