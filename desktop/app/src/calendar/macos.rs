//! macOS: EventKit through `objc2-event-kit`.
//!
//! - Every read and write checks the status first, and only `request` asks. A new `EKEventStore` is made for each operation, after that
//!   check, so a grant that arrives later is seen without a restart.
//! - Only full access reads. `.writeOnly` events access cannot read, so it counts as not granted.
//! - EventKit's reminder fetch answers in a completion block. It is waited for at most `FETCH_WAIT`, and the answer is an error and not
//!   a hang when it does not come.
//! - A reminder with a time in its due date gets an alarm at that time.

// The dev-only calendar check includes this file and uses only part of it.
#![allow(dead_code)]

use std::sync::mpsc;
use std::time::Duration;

use block2::RcBlock;
use ironpet_shell_core::device_tools::calendar::{
    Access, CalendarApp, CalendarSource, CalendarSupport, Due, Event, EventDraft, Reminder, ReminderDraft,
};
use objc2::rc::Retained;
use objc2::runtime::Bool;
use objc2_event_kit::{EKAlarm, EKAuthorizationStatus, EKCalendar, EKEntityType, EKEvent, EKEventStore, EKReminder, EKSpan};
use objc2_foundation::{NSArray, NSDate, NSDateComponents, NSError, NSString, NSTimeZone};

/// How long a reminder fetch may take before the call gives an error.
const FETCH_WAIT: Duration = Duration::from_secs(20);
/// `NSDateComponentUndefined`.
const UNDEFINED: isize = isize::MAX;

fn entity(app: CalendarApp) -> EKEntityType {
    match app {
        CalendarApp::Calendar => EKEntityType::Event,
        CalendarApp::Reminders => EKEntityType::Reminder,
    }
}

fn access_of(app: CalendarApp) -> Access {
    // SAFETY: a class method that reads the status and has no other effect.
    let status = unsafe { EKEventStore::authorizationStatusForEntityType(entity(app)) };
    if status == EKAuthorizationStatus::FullAccess {
        Access::Allowed
    } else if status == EKAuthorizationStatus::NotDetermined {
        Access::NotDetermined
    } else if status == EKAuthorizationStatus::Restricted {
        Access::Restricted
    } else {
        Access::Denied
    }
}

/// What macOS says about Calendar events, for the Permissions page.
pub fn calendars_access() -> Access {
    access_of(CalendarApp::Calendar)
}

/// What macOS says about Reminders, for the Permissions page.
pub fn reminders_access() -> Access {
    access_of(CalendarApp::Reminders)
}

fn ns(text: &str) -> Retained<NSString> {
    NSString::from_str(text)
}

fn date(utc: i64) -> Retained<NSDate> {
    NSDate::dateWithTimeIntervalSince1970(utc as f64)
}

fn seconds(date: &NSDate) -> i64 {
    date.timeIntervalSince1970().floor() as i64
}

fn error_text(error: &NSError) -> String {
    error.localizedDescription().to_string()
}

pub struct MacCalendar;

impl MacCalendar {
    pub fn new() -> Self {
        Self
    }

    fn require(&self, app: CalendarApp) -> Result<(), String> {
        match access_of(app) {
            Access::Allowed => Ok(()),
            _ => Err(format!(
                "macOS does not allow ironpet to use {}. Allow it in System Settings, Privacy & Security, {}.",
                app.title(),
                app.pane()
            )),
        }
    }

    /// Asks macOS and waits for the answer: the granted flag and the error text. For the dev check, which has no other way to know
    /// when the person answered. `request` does not wait.
    pub fn request_and_wait(&self, app: CalendarApp, wait: Duration) -> Option<(bool, String)> {
        let (tx, rx) = mpsc::channel::<(bool, String)>();
        self.ask(app, move |granted, error| {
            let _ = tx.send((granted, error));
        });
        rx.recv_timeout(wait).ok()
    }

    fn ask(&self, app: CalendarApp, done: impl Fn(bool, String) + 'static) {
        let store = unsafe { EKEventStore::new() };
        let selector = match app {
            CalendarApp::Calendar => objc2::sel!(requestFullAccessToEventsWithCompletion:),
            CalendarApp::Reminders => objc2::sel!(requestFullAccessToRemindersWithCompletion:),
        };
        // SAFETY: a plain `respondsToSelector:` message. The full-access calls exist from macOS 14, and older systems would raise.
        let known: bool = unsafe { objc2::msg_send![&*store, respondsToSelector: selector] };
        if !known {
            done(false, "Calendar and Reminders access needs macOS 14 or later.".to_string());
            return;
        }
        let block = RcBlock::new(move |granted: Bool, error: *mut NSError| {
            // SAFETY: EventKit passes nil or a valid NSError for the length of the call.
            let message = unsafe { error.as_ref() }.map(error_text).unwrap_or_default();
            done(granted.as_bool(), message);
        });
        let handler = &*block as *const _ as *mut _;
        // SAFETY: the handler is a valid block. EventKit copies it before the call returns, so dropping ours afterwards is sound.
        unsafe {
            match app {
                CalendarApp::Calendar => store.requestFullAccessToEventsWithCompletion(handler),
                CalendarApp::Reminders => store.requestFullAccessToRemindersWithCompletion(handler),
            }
        }
        // The store has to live until the answer: the prompt belongs to it.
        std::mem::forget(store);
    }

    fn event_value(event: &EKEvent) -> Event {
        // SAFETY: plain property reads of a live object.
        unsafe {
            Event {
                id: event.eventIdentifier().unwrap_or_else(|| event.calendarItemIdentifier()).to_string(),
                title: event.title().to_string(),
                start: seconds(&event.startDate()),
                end: seconds(&event.endDate()),
                all_day: event.isAllDay(),
                location: event.location().map(|l| l.to_string()).filter(|l| !l.is_empty()),
                notes: event.notes().map(|n| n.to_string()).filter(|n| !n.is_empty()),
                calendar: event.calendar().map(|c| c.title().to_string()).unwrap_or_default(),
            }
        }
    }

    fn reminder_value(reminder: &EKReminder) -> Reminder {
        // SAFETY: plain property reads of a live object.
        unsafe {
            Reminder {
                id: reminder.calendarItemIdentifier().to_string(),
                title: reminder.title().to_string(),
                due: reminder.dueDateComponents().and_then(|c| due_of(&c)),
                completed: reminder.isCompleted(),
                list: reminder.calendar().map(|c| c.title().to_string()).unwrap_or_default(),
                notes: reminder.notes().map(|n| n.to_string()).filter(|n| !n.is_empty()),
            }
        }
    }
}

impl MacCalendar {
    /// Dev check only: deletes the events and reminders whose title is exactly `title` (events from a year back to two years ahead) and
    /// returns how many of each it removed. An app that is not allowed is skipped.
    pub fn delete_titled(&self, title: &str) -> (usize, usize, Vec<String>) {
        let (mut events, mut reminders, mut notes) = (0, 0, Vec::new());
        // SAFETY: a new store, reads, and removal of objects this store returned.
        unsafe {
            if self.require(CalendarApp::Calendar).is_ok() {
                let store = EKEventStore::new();
                let now = seconds(&NSDate::date());
                let predicate = store.predicateForEventsWithStartDate_endDate_calendars(&date(now - 366 * 86_400), &date(now + 731 * 86_400), None);
                for event in store.eventsMatchingPredicate(&predicate).iter() {
                    if event.title().to_string() == title {
                        match store.removeEvent_span_error(&event, EKSpan::ThisEvent) {
                            Ok(()) => events += 1,
                            Err(e) => notes.push(format!("event: {}", error_text(&e))),
                        }
                    }
                }
            }
            if self.require(CalendarApp::Reminders).is_ok() {
                let store = EKEventStore::new();
                let predicate = store.predicateForRemindersInCalendars(None);
                let (tx, rx) = mpsc::channel::<Vec<Retained<EKReminder>>>();
                let block = RcBlock::new(move |found: *mut NSArray<EKReminder>| {
                    let _ = tx.send(found.as_ref().map(|all| all.iter().collect()).unwrap_or_default());
                });
                store.fetchRemindersMatchingPredicate_completion(&predicate, &block);
                if let Ok(all) = rx.recv_timeout(FETCH_WAIT) {
                    for reminder in all {
                        if reminder.title().to_string() == title {
                            match store.removeReminder_commit_error(&reminder, true) {
                                Ok(()) => reminders += 1,
                                Err(e) => notes.push(format!("reminder: {}", error_text(&e))),
                            }
                        }
                    }
                }
            }
        }
        (events, reminders, notes)
    }
}

impl Default for MacCalendar {
    fn default() -> Self {
        Self::new()
    }
}

fn due_of(components: &NSDateComponents) -> Option<Due> {
    {
        let (year, month, day) = (components.year(), components.month(), components.day());
        if year == UNDEFINED || month == UNDEFINED || day == UNDEFINED {
            return None;
        }
        let hour = components.hour();
        let has_time = hour != UNDEFINED;
        let minute = components.minute();
        Some(Due {
            year: year as i32,
            month: month as u32,
            day: day as u32,
            hour: has_time.then_some(hour as u32),
            minute: has_time.then_some(if minute == UNDEFINED { 0 } else { minute as u32 }),
            time_zone: if has_time { components.timeZone().map(|z| z.name().to_string()) } else { None },
        })
    }
}

fn components_of(due: &Due) -> Retained<NSDateComponents> {
    {
        let components = NSDateComponents::new();
        components.setYear(due.year as isize);
        components.setMonth(due.month as isize);
        components.setDay(due.day as isize);
        if let Some(hour) = due.hour {
            components.setHour(hour as isize);
            components.setMinute(due.minute.unwrap_or(0) as isize);
            if let Some(zone) = due.time_zone.as_deref().and_then(|name| NSTimeZone::timeZoneWithName(&ns(name))) {
                components.setTimeZone(Some(&zone));
            }
        }
        components
    }
}

/// The calendar to use: the named one, else the default, else the first that can be changed.
fn choose(calendars: &[Retained<EKCalendar>], name: Option<&str>, default_id: Option<String>) -> Option<usize> {
    // SAFETY: reads a title.
    let titles: Vec<String> = calendars.iter().map(|c| unsafe { c.title() }.to_string()).collect();
    if let Some(name) = name {
        return titles.iter().position(|t| t.to_lowercase() == name.to_lowercase());
    }
    if let Some(id) = default_id {
        // SAFETY: reads an identifier. Two accounts can hold calendars with one title, so the default is matched by identifier.
        if let Some(index) = calendars.iter().position(|c| unsafe { c.calendarIdentifier() }.to_string() == id) {
            return Some(index);
        }
    }
    (!titles.is_empty()).then_some(0)
}

fn writable(store: &EKEventStore, kind: EKEntityType) -> Vec<Retained<EKCalendar>> {
    // SAFETY: reads the store's calendars.
    unsafe { store.calendarsForEntityType(kind) }.iter().filter(|c| unsafe { c.allowsContentModifications() }).collect()
}

impl CalendarSource for MacCalendar {
    fn support(&self) -> CalendarSupport {
        CalendarSupport::Available
    }

    fn permission(&self, app: CalendarApp) -> Access {
        access_of(app)
    }

    fn request(&self, app: CalendarApp) {
        self.ask(app, |_, _| {});
    }

    fn time_zone_name(&self) -> String {
        NSTimeZone::localTimeZone().name().to_string()
    }

    fn events(&self, from: i64, to: i64) -> Result<Vec<Event>, String> {
        self.require(CalendarApp::Calendar)?;
        // SAFETY: a new store after the check, and reads.
        unsafe {
            let store = EKEventStore::new();
            let predicate = store.predicateForEventsWithStartDate_endDate_calendars(&date(from), &date(to), None);
            Ok(store.eventsMatchingPredicate(&predicate).iter().map(|e| Self::event_value(&e)).collect())
        }
    }

    fn calendars(&self) -> Result<Vec<String>, String> {
        self.require(CalendarApp::Calendar)?;
        let store = unsafe { EKEventStore::new() };
        Ok(writable(&store, EKEntityType::Event).iter().map(|c| unsafe { c.title() }.to_string()).collect())
    }

    fn add_event(&self, draft: &EventDraft) -> Result<Event, String> {
        self.require(CalendarApp::Calendar)?;
        // SAFETY: a new store after the check, new objects and their setters.
        unsafe {
            let store = EKEventStore::new();
            let calendars = writable(&store, EKEntityType::Event);
            let default_id = store.defaultCalendarForNewEvents().map(|c| c.calendarIdentifier().to_string());
            let index = choose(&calendars, draft.calendar.as_deref(), default_id).ok_or("There is no calendar to add the event to.")?;
            let event = EKEvent::eventWithEventStore(&store);
            event.setTitle(Some(&ns(&draft.title)));
            // An all-day draft ends at the start of the day after its last day, and EventKit wants a moment on the last day.
            let end = if draft.all_day { draft.end.saturating_sub(1).max(draft.start) } else { draft.end };
            event.setStartDate(Some(&date(draft.start)));
            event.setEndDate(Some(&date(end)));
            event.setAllDay(draft.all_day);
            event.setLocation(draft.location.as_deref().map(ns).as_deref());
            event.setNotes(draft.notes.as_deref().map(ns).as_deref());
            event.setCalendar(Some(&calendars[index]));
            store.saveEvent_span_error(&event, EKSpan::ThisEvent).map_err(|e| format!("Calendar did not save the event: {}", error_text(&e)))?;
            Ok(Self::event_value(&event))
        }
    }

    fn reminder_lists(&self) -> Result<Vec<String>, String> {
        self.require(CalendarApp::Reminders)?;
        let store = unsafe { EKEventStore::new() };
        Ok(writable(&store, EKEntityType::Reminder).iter().map(|c| unsafe { c.title() }.to_string()).collect())
    }

    fn reminders(&self, include_completed: bool, list: Option<&str>) -> Result<Vec<Reminder>, String> {
        self.require(CalendarApp::Reminders)?;
        // SAFETY: a new store after the check. The reminders are turned into plain values inside the completion block, which may run on
        // any thread, so no EventKit object leaves it.
        unsafe {
            let store = EKEventStore::new();
            let lists = list.map(|name| {
                let found: Vec<Retained<EKCalendar>> =
                    store.calendarsForEntityType(EKEntityType::Reminder).iter().filter(|c| c.title().to_string().to_lowercase() == name.to_lowercase()).collect();
                NSArray::from_retained_slice(&found)
            });
            let predicate = if include_completed {
                store.predicateForRemindersInCalendars(lists.as_deref())
            } else {
                store.predicateForIncompleteRemindersWithDueDateStarting_ending_calendars(None, None, lists.as_deref())
            };
            let (tx, rx) = mpsc::channel::<Vec<Reminder>>();
            let block = RcBlock::new(move |found: *mut NSArray<EKReminder>| {
                let values = found.as_ref().map(|all| all.iter().map(|r| Self::reminder_value(&r)).collect()).unwrap_or_default();
                let _ = tx.send(values);
            });
            let fetch = store.fetchRemindersMatchingPredicate_completion(&predicate, &block);
            match rx.recv_timeout(FETCH_WAIT) {
                Ok(values) => Ok(values),
                Err(_) => {
                    store.cancelFetchRequest(&fetch);
                    Err(format!("Reminders did not answer within {} seconds.", FETCH_WAIT.as_secs()))
                }
            }
        }
    }

    fn add_reminder(&self, draft: &ReminderDraft) -> Result<Reminder, String> {
        self.require(CalendarApp::Reminders)?;
        // SAFETY: a new store after the check, new objects and their setters.
        unsafe {
            let store = EKEventStore::new();
            let lists = writable(&store, EKEntityType::Reminder);
            let default_id = store.defaultCalendarForNewReminders().map(|c| c.calendarIdentifier().to_string());
            let index = choose(&lists, draft.list.as_deref(), default_id).ok_or("There is no list to add the reminder to.")?;
            let reminder = EKReminder::reminderWithEventStore(&store);
            reminder.setTitle(Some(&ns(&draft.title)));
            reminder.setNotes(draft.notes.as_deref().map(ns).as_deref());
            reminder.setCalendar(Some(&lists[index]));
            if let Some(due) = &draft.due {
                reminder.setDueDateComponents(Some(&components_of(due)));
            }
            if let (Some(alarm), Some(true)) = (draft.alarm, draft.due.as_ref().map(Due::has_time)) {
                reminder.addAlarm(&EKAlarm::alarmWithAbsoluteDate(&date(alarm)));
            }
            store.saveReminder_commit_error(&reminder, true).map_err(|e| format!("Reminders did not save the reminder: {}", error_text(&e)))?;
            Ok(Self::reminder_value(&reminder))
        }
    }

    fn complete_reminder(&self, id: &str) -> Result<Reminder, String> {
        self.require(CalendarApp::Reminders)?;
        // SAFETY: a new store after the check, a lookup and a setter.
        unsafe {
            let store = EKEventStore::new();
            let reminder = store
                .calendarItemWithIdentifier(&ns(id))
                .and_then(|item| item.downcast::<EKReminder>().ok())
                .ok_or("There is no reminder with that id. Take the id from reminders_list.")?;
            reminder.setCompleted(true);
            store.saveReminder_commit_error(&reminder, true).map_err(|e| format!("Reminders did not save the change: {}", error_text(&e)))?;
            Ok(Self::reminder_value(&reminder))
        }
    }
}
