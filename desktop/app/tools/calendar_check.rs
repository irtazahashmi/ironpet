//! A dev-only check of the Calendar and Reminders tools against the real apps. Built only with the `calendar-check` feature, which no
//! release build turns on. It is not part of the app: the release builds the `ironpet` binary without the feature, so this target is
//! skipped, and `desktop/release/package.sh` copies `ironpet.exe` only.
//!
//! It runs the same code a channel call reaches: `CalendarGroup`'s `Handler::call` with the macOS source, with a switch file of its own in
//! a temporary folder.
//!
//! - `status` prints what macOS says about Calendar events and Reminders.
//! - `request calendar|reminders [seconds]` asks macOS and waits for the person's answer.
//! - `call <tool> <json>` runs one tool and prints the answer.
//! - `cleanup <title>` deletes the events and reminders with exactly that title, which the check added.
//!
//! Start it with a parent that is not a terminal (`launchctl submit`), or macOS asks for the terminal app and not for this binary.

#[cfg(target_os = "macos")]
#[path = "../src/calendar/macos.rs"]
mod macos;

#[cfg(target_os = "macos")]
fn main() {
    use std::sync::Arc;

    use ironpet_shell_core::device_tools::calendar::{Access, CalendarApp, CalendarGroup, CalendarSource};
    use ironpet_shell_core::device_tools::groups::Group;
    use ironpet_shell_core::device_tools::host::{Answer, Context, Handler};
    use ironpet_shell_core::device_tools::log::Log;
    use ironpet_shell_core::device_tools::switch::SwitchStore;

    let args: Vec<String> = std::env::args().skip(1).collect();
    let source = Arc::new(macos::MacCalendar::new());
    let show = |access: Access| format!("{access:?}");
    println!("pid {}", std::process::id());
    println!("status events={} reminders={}", show(source.permission(CalendarApp::Calendar)), show(source.permission(CalendarApp::Reminders)));
    match args.first().map(String::as_str) {
        Some("status") => {}
        Some("request") => {
            let app = match args.get(1).map(String::as_str) {
                Some("calendar") => CalendarApp::Calendar,
                Some("reminders") => CalendarApp::Reminders,
                _ => return println!("request takes calendar or reminders"),
            };
            let wait = args.get(2).and_then(|s| s.parse().ok()).unwrap_or(300);
            match source.request_and_wait(app, std::time::Duration::from_secs(wait)) {
                Some((granted, error)) => println!("completion granted={granted} error={error:?}"),
                None => println!("no answer within {wait} seconds"),
            }
            println!("status after events={} reminders={}", show(source.permission(CalendarApp::Calendar)), show(source.permission(CalendarApp::Reminders)));
        }
        Some("cleanup") => {
            let Some(title) = args.get(1) else { return println!("cleanup takes a title") };
            let (events, reminders, notes) = source.delete_titled(title);
            println!("deleted events={events} reminders={reminders} problems={notes:?}");
        }
        Some("call") => {
            let (Some(tool), Some(json)) = (args.get(1), args.get(2)) else { return println!("call takes a tool and a JSON object") };
            let arguments = match serde_json::from_str::<serde_json::Value>(json) {
                Ok(serde_json::Value::Object(map)) => map,
                _ => return println!("the arguments are not a JSON object"),
            };
            let dir = std::env::temp_dir().join(format!("ironpet-calendar-check-{}", std::process::id()));
            let switch = SwitchStore::for_group(&dir, Group::Calendar);
            switch.set("check:dev:-", true).expect("write the switch");
            let log = Arc::new(Log::in_dir(&dir));
            let context = Context { key: "check:dev:-".into(), server_label: "calendar check".into(), device_name: "this Mac".into() };
            let group = CalendarGroup::new(switch, log, context, Some(source.clone() as Arc<dyn CalendarSource>));
            match group.call(tool, &arguments, Some("calendar-check")) {
                Answer::Result { text, is_error } => println!("is_error={is_error}\n{text}"),
                other => println!("{other:?}"),
            }
            let _ = std::fs::remove_dir_all(&dir);
        }
        _ => println!("usage: status | request calendar|reminders [seconds] | call <tool> <json> | cleanup <title>"),
    }
}

#[cfg(not(target_os = "macos"))]
fn main() {
    println!("the calendar check runs on macOS only");
}
