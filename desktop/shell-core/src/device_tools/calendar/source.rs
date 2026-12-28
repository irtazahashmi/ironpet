//! What the Calendar and Reminders tools need from the system, as one trait. The macOS app implements it over EventKit, a test has a
//! fake. Times are UTC seconds. Every call may block.

/// Which app of the pair a call needs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CalendarApp {
    Calendar,
    Reminders,
}

impl CalendarApp {
    /// The app's name in the texts an agent reads.
    pub fn title(self) -> &'static str {
        match self {
            Self::Calendar => "Calendar",
            Self::Reminders => "Reminders",
        }
    }

    /// The name of the pane under System Settings, Privacy & Security.
    pub fn pane(self) -> &'static str {
        match self {
            Self::Calendar => "Calendars",
            Self::Reminders => "Reminders",
        }
    }
}

/// What the system says about ironpet's access to one app.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Access {
    /// macOS was never asked, or the answer is still open.
    #[default]
    NotDetermined,
    Denied,
    /// A profile or Screen Time blocks it, and the person cannot change that here.
    Restricted,
    Allowed,
}

/// Whether this computer has Calendar and Reminders for ironpet to use.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CalendarSupport {
    Available,
    /// Nothing, for the reason in the text. The tools are not listed and the Permissions page shows the reason.
    Unavailable(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Event {
    pub id: String,
    pub title: String,
    /// UTC seconds. An all-day event starts at the start of its first day in this computer's zone.
    pub start: i64,
    pub end: i64,
    pub all_day: bool,
    pub location: Option<String>,
    pub notes: Option<String>,
    pub calendar: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EventDraft {
    pub title: String,
    pub start: i64,
    /// For an all-day event, the start of the day after its last day.
    pub end: i64,
    pub all_day: bool,
    pub location: Option<String>,
    pub notes: Option<String>,
    /// The calendar's name, or None for the app's default calendar.
    pub calendar: Option<String>,
}

/// A due date: a day, with a time and its zone when the reminder has a time.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Due {
    pub year: i32,
    pub month: u32,
    pub day: u32,
    pub hour: Option<u32>,
    pub minute: Option<u32>,
    /// The zone's name, for a due date with a time.
    pub time_zone: Option<String>,
}

impl Due {
    pub fn has_time(&self) -> bool {
        self.hour.is_some()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Reminder {
    pub id: String,
    pub title: String,
    pub due: Option<Due>,
    pub completed: bool,
    pub list: String,
    pub notes: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReminderDraft {
    pub title: String,
    pub due: Option<Due>,
    /// The moment of the alarm, set only for a due date with a time.
    pub alarm: Option<i64>,
    pub notes: Option<String>,
    /// The list's name, or None for the app's default list.
    pub list: Option<String>,
}

/// Reads and changes the Calendar and Reminders data of this computer. All of it is blocking and returns a sentence an agent can act
/// on as its error.
pub trait CalendarSource: Send + Sync {
    /// Whether this computer has them. Cheap: it may be read on every list.
    fn support(&self) -> CalendarSupport;
    /// What the system says about `app`. Cheap. Every read and write checks it first.
    fn permission(&self, app: CalendarApp) -> Access;
    /// Asks the system for access to `app`, which shows its prompt. It does not wait for the answer. Only called while `permission`
    /// is `NotDetermined`.
    fn request(&self, app: CalendarApp);
    /// The name of this computer's time zone, such as `Europe/Berlin`.
    fn time_zone_name(&self) -> String;
    /// The events that overlap `from` to `to`, in any calendar.
    fn events(&self, from: i64, to: i64) -> Result<Vec<Event>, String>;
    /// The names of the calendars an event can be added to.
    fn calendars(&self) -> Result<Vec<String>, String>;
    fn add_event(&self, draft: &EventDraft) -> Result<Event, String>;
    /// The names of the lists a reminder can be added to.
    fn reminder_lists(&self) -> Result<Vec<String>, String>;
    /// The reminders of `list` (every list when None). Completed ones only when `include_completed`.
    fn reminders(&self, include_completed: bool, list: Option<&str>) -> Result<Vec<Reminder>, String>;
    fn add_reminder(&self, draft: &ReminderDraft) -> Result<Reminder, String>;
    fn complete_reminder(&self, id: &str) -> Result<Reminder, String>;
}
