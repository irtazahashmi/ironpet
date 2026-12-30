//! The test-only script driver of the end-to-end check on two computers. It is compiled only with the `e2e-hooks` feature, which no
//! normal or release build turns on. With `IRONPET_E2E_SCRIPT=<file>` the app runs one command per line on its main thread. Pages open
//! through the same view methods a click on the sidebar calls. A change or a message goes through the app's own `Client`, the one built
//! from the stored pairing with its pinned transport, and the same calls the views make. The driver moves no pointer and sends no
//! key to the system, so the paste keystroke itself is not exercised. `keys` hands keystrokes to GPUI's own dispatch. It never prints the token.
//!
//! Commands, one per line:
//! - `open main|<page>|settings.<tab>` shows a page. Pages: chat, agents, alerts, notifications, tasks, transcripts, memory, screen,
//!   actions, timeline, dashboards, automations, settings. Tabs: general, shortcuts, permissions, memory, inbox, prompts,
//!   writing-style, automations, integrations, connections, voice, meetings, usage, screen, devices.
//! - `connect <link>` types the link in Settings, Devices, Connect to another server, and presses Connect.
//! - `send <text>` sends a chat message. `set-setting <json>` patches the settings. `save-prompt first|<id> <text>` saves a prompt.
//!   `new-automation <json>` creates an automation. `read-prompts` reads the prompts. The answer or the error goes into the next dump.
//! - `tools-switch on|off` sets "Commands and files", and `tools-switch <group id> on|off` sets that group (`commands`, `notifications`, `screen`,
//!   `connections`, `desktop`), through the handler the Settings toggle calls. `dump-tool-log` writes the log rows, the state of the tool channel
//!   and the local servers into `tool-log.json`.
//! - `meeting-switch on|off` flips "Record meetings on this computer" as the Meetings page does. `meeting-start [room]` presses Start (the notice
//!   already confirmed) and `meeting-stop` presses Stop in the pill. With `IRONPET_E2E_AUDIO=<folder>` the recording reads `mic.wav` and
//!   `them.wav` from that folder, made-up audio, in place of the microphone and the app's audio.
//! - `unpair` tells the server to forget this app and deletes the stored pairing and its token item. The answer goes into the next dump.
//! - `add-local-server <json>` adds a local-command server under Connections, On this computer, through the function the form's Save
//!   calls (the person's own action, for the check on two computers). The JSON is the form's draft: `name`, `command`, `arguments`,
//!   `environment`.
//! - `check-updates` runs "Check for Updates..." (Linux and Windows, with the updater running). On macOS it asks Sparkle for a check in the
//!   background, with no window, and Sparkle downloads the update. `wait-update-ready <seconds>` waits until Settings, General, Updates
//!   shows "Restart to update" (macOS: Sparkle has an update that waits for a restart) or the time is up. `restart-to-update` presses
//!   that button and waits for the app to restart. `dump-updates` writes `updates.json`: the version, the state line, the button and the
//!   release link (macOS: `version`, `off` and `ready`, the version of the downloaded update).
//! - `screen-history on|off` sets the "On this computer" switch of Settings, Screen, and `dump-screen-history [name]` writes its state into
//!   `<name>.json`. `show-screen <json>` writes the made-up window (`app_id`, `app_name`, `title`, `url`, `lines`, `secure_lines`). With `IRONPET_E2E_SCREEN=<file>` the app reads that file as the window in front, in place of Accessibility.
//! - `keys <keystroke>...` sends keystrokes (a single character is typed text; `space` is the space bar) to the main window through GPUI's own dispatch, for example `keys tab tab enter`. It
//!   sends nothing to the system. The Inbox page is the one the steps are written for: Tab walks its controls and Enter or Space
//!   presses the one that has the focus. The dump's `inbox` object shows what the page holds afterwards.
//! - `voice-switch on|off` flips "Use the voice agent on this computer" as the Settings, Desktop agent page does. `voice-say <words>` is the
//!   shortcut followed by a spoken request, with the words typed in place of the recording: it applies the same decision as the shortcut
//!   (`voice_agent_here::decide`), and when it says to go on, posts `listening` and `start` with the words. Nothing opens the microphone.
//!   `dump-voice [name]` writes `<name>.json` (default `voice`): the decision, the note, the owner, the look, the card and the marks the app
//!   draws, at this computer's display positions, and how many rows the tool log has.
//! - `synthetic-input move|scroll|key|esc` posts one made-up input event of the user's kind, not marked as ironpet's own, so the input watch
//!   sees it as the user's: `move` moves the pointer 30 points right and back, twice, over about 1.2 s, `scroll` scrolls one line, `key` presses F13 and `esc` presses Esc.
//!   `dump-voice` also tells whether the input watch runs, and whether it hears keys.
//! - `wait <seconds>`, `wait-file <path>`, `snapshot <name>`, `dump [name]`, `quit`, `quit-and-stop`.
//!
//! `snapshot` and `dump` write into `IRONPET_E2E_OUT`, or next to the script when that is not set.

use std::cell::RefCell;
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::Arc;
use std::time::Duration;

use gpui::{App, Entity};
use ironpet_shell_core::client::Client;
use ironpet_shell_core::device_tools::groups::Group;
use ironpet_shell_core::nav::NavItem;
use ironpet_shell_core::notify::Target;
use ironpet_shell_core::pairing::PairingStore;
use ironpet_shell_core::secret::sha256_hex;
use ironpet_shell_core::setup::SettingsTab;
use serde_json::{json, Value};

use crate::state::AppState;
use crate::windows::{open_target, Windows};

/// What the last `voice-say` decided and answered, for `dump-voice`.
static VOICE_LAST: std::sync::Mutex<Option<Value>> = std::sync::Mutex::new(None);

/// Where the app is before its script starts, for the message of the start watchdog.
static PHASE: std::sync::Mutex<&'static str> = std::sync::Mutex::new("starting");
static SCRIPT_STARTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Seconds the script gets to start (pairing included) before the app exits. `IRONPET_E2E_START_SECONDS` changes it.
const START_SECONDS: u64 = 120;

pub fn set_phase(phase: &'static str) {
    *PHASE.lock().unwrap_or_else(|e| e.into_inner()) = phase;
}

/// The line the app prints when the script did not start in time, or `None` while there is still time or the script runs.
fn stalled(started: bool, phase: &str, waited: u64, limit: u64) -> Option<String> {
    (!started && waited >= limit)
        .then(|| format!("ironpet e2e: the script did not start within {limit} s. The app was {phase}. It exits so the run does not hang."))
}

/// A start link that did not work: with a script the app has nothing to run on, so it says why and exits with 3. Without this the
/// app would sit in its Connect window until the run stops it.
pub fn pairing_refused(reason: &str) -> ! {
    eprintln!("ironpet e2e: the pairing did not work, so the script cannot run: {reason}");
    std::process::exit(3);
}

/// With a script, ends the app with 4 when the script has not started within the start time. Called first in `main`.
pub fn watch_start() {
    if std::env::var_os("IRONPET_E2E_SCRIPT").is_none() {
        return;
    }
    let limit = std::env::var("IRONPET_E2E_START_SECONDS").ok().and_then(|v| v.parse().ok()).unwrap_or(START_SECONDS);
    std::thread::spawn(move || {
        let began = std::time::Instant::now();
        loop {
            std::thread::sleep(Duration::from_secs(1));
            let phase = *PHASE.lock().unwrap_or_else(|e| e.into_inner());
            let started = SCRIPT_STARTED.load(std::sync::atomic::Ordering::SeqCst);
            if let Some(line) = stalled(started, phase, began.elapsed().as_secs(), limit) {
                eprintln!("{line}");
                std::process::exit(4);
            }
            if started {
                return;
            }
        }
    });
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum SyntheticKind {
    Move,
    Scroll,
    Key,
    Esc,
}

/// Posts one event with no own-event marker, as the user's hardware would. Needs the permission Desktop control already asks for.
#[cfg(target_os = "macos")]
fn post_synthetic(kind: SyntheticKind) -> Result<(), String> {
    use core_graphics::event::{CGEvent, CGEventTapLocation, CGEventType, CGMouseButton, ScrollEventUnit};
    use core_graphics::event_source::{CGEventSource, CGEventSourceStateID};
    use core_graphics::geometry::CGPoint;
    let source = || CGEventSource::new(CGEventSourceStateID::HIDSystemState).map_err(|()| "no event source".to_string());
    let here = CGEvent::new(source()?).map_err(|()| "no pointer position".to_string())?.location();
    let key = |code: u16| -> Result<(), String> {
        for down in [true, false] {
            CGEvent::new_keyboard_event(source()?, code, down).map_err(|()| "no key event".to_string())?.post(CGEventTapLocation::HID);
        }
        Ok(())
    };
    match kind {
        SyntheticKind::Move => {
            // Four moves of 30 points, 0.3 s apart, ending where the pointer was. The watch posts at most one move per 0.25 s and the
            // server pauses at 40 points in all.
            for point in [CGPoint::new(here.x + 30.0, here.y), here, CGPoint::new(here.x + 30.0, here.y), here] {
                let moved = CGEvent::new_mouse_event(source()?, CGEventType::MouseMoved, point, CGMouseButton::Left).map_err(|()| "no mouse event".to_string())?;
                moved.post(CGEventTapLocation::HID);
                std::thread::sleep(Duration::from_millis(300));
            }
            Ok(())
        }
        SyntheticKind::Scroll => {
            let scroll = CGEvent::new_scroll_event(source()?, ScrollEventUnit::LINE, 1, 1, 0, 0).map_err(|()| "no scroll event".to_string())?;
            scroll.post(CGEventTapLocation::HID);
            Ok(())
        }
        SyntheticKind::Key => key(105),
        SyntheticKind::Esc => key(53),
    }
}

#[cfg(not(target_os = "macos"))]
fn post_synthetic(_kind: SyntheticKind) -> Result<(), String> {
    Err("synthetic-input is for the Mac".into())
}

#[derive(Clone, Debug, PartialEq)]
pub enum Command {
    /// Shows an item, or with no item the Settings dialog, on a tab if one is named.
    Open(Option<NavItem>, Option<SettingsTab>),
    Connect(String),
    /// On the first-start screen: picks "Run IronPet on this computer" and presses Continue.
    ChooseLocal,
    /// On the first-start screen: opens the link field, enters the link and presses Connect.
    ChoiceLink(String),
    /// In Settings, Devices, Server: presses "Run IronPet on this computer".
    RunHere,
    Send(String),
    SetSetting(Value),
    SavePrompt(String, String),
    NewAutomation(Value),
    ReadPrompts,
    ToolsSwitch(Group, bool),
    ScreenHistory(bool),
    DumpScreenHistory(Option<String>),
    ShowScreen(Value),
    AddLocalServer(Value),
    DumpToolLog,
    CheckUpdates,
    WaitUpdateReady(f64),
    RestartToUpdate,
    DumpUpdates,
    /// `meeting-switch on|off`, `meeting-start [room]`, `meeting-stop`: the switch, the Start button and the pill's Stop button.
    MeetingSwitch(bool),
    MeetingStart(bool),
    MeetingStop,
    /// Keystrokes for the main window, such as `tab` or `enter`.
    Keys(Vec<gpui::Keystroke>),
    /// `voice-switch on|off`, `voice-say <words>`, `dump-voice [name]`: the voice agent with a server on another computer.
    VoiceSwitch(bool),
    VoiceSay(String),
    DumpVoice(Option<String>),
    /// `require-window <app> <text>`: reads the app's front window as the agent's tools do and exits with 5 and the reason unless
    /// the text is in it.
    RequireWindow(String, String),
    /// `synthetic-input move|scroll|key|esc`: one event the input watch takes for the user's.
    SyntheticInput(SyntheticKind),
    Wait(f64),
    WaitFile(PathBuf),
    Snapshot(String),
    /// The file is `<name>.json`, or `<the last snapshot's name>.json` when no name is given.
    Dump(Option<String>),
    /// Tells the server to forget this app, then deletes the stored pairing and its token item, as Settings, Unpair does.
    Unpair,
    /// "Quit and stop the server", as the app menu item does: the server and the front stop, then the app quits.
    QuitAndStop,
    Quit,
}

const PAGES: [(&str, NavItem); 13] = [
    ("main", NavItem::Chat),
    ("chat", NavItem::Chat),
    ("agents", NavItem::Agents),
    ("alerts", NavItem::Alerts),
    ("notifications", NavItem::Notifications),
    ("tasks", NavItem::Tasks),
    ("transcripts", NavItem::Transcripts),
    ("memory", NavItem::Memory),
    ("screen", NavItem::Screen),
    ("actions", NavItem::Actions),
    ("timeline", NavItem::Timeline),
    ("dashboards", NavItem::Dashboards),
    ("automations", NavItem::Automations),
];

const TABS: [(&str, SettingsTab); 17] = [
    ("general", SettingsTab::General),
    ("shortcuts", SettingsTab::Shortcuts),
    ("permissions", SettingsTab::Permissions),
    ("memory", SettingsTab::Memory),
    ("inbox", SettingsTab::Inbox),
    ("prompts", SettingsTab::Prompts),
    ("writing-style", SettingsTab::WritingStyle),
    ("automations", SettingsTab::Automations),
    ("integrations", SettingsTab::Integrations),
    ("connections", SettingsTab::Connections),
    ("api-keys", SettingsTab::ApiKeys),
    ("voice", SettingsTab::Voice),
    ("models", SettingsTab::Models),
    ("meetings", SettingsTab::Meetings),
    ("usage", SettingsTab::Usage),
    ("screen", SettingsTab::Screen),
    ("devices", SettingsTab::Devices),
];

fn parse_open(rest: &str) -> Option<Command> {
    if rest == "settings" {
        return Some(Command::Open(None, None));
    }
    if let Some(tab) = rest.strip_prefix("settings.") {
        return TABS.iter().find(|(name, _)| *name == tab).map(|(_, tab)| Command::Open(None, Some(*tab)));
    }
    PAGES.iter().find(|(name, _)| *name == rest).map(|(_, item)| Command::Open(Some(*item), None))
}

/// Reads a script: one command per line. Blank lines and lines that start with `#` are skipped.
pub fn parse(text: &str) -> Result<Vec<Command>, String> {
    let mut commands = Vec::new();
    for (index, raw) in text.lines().enumerate() {
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let at = |message: &str| format!("line {}: {message}", index + 1);
        let (word, rest) = match line.split_once(char::is_whitespace) {
            Some((word, rest)) => (word, rest.trim()),
            None => (line, ""),
        };
        let json_of = |rest: &str| serde_json::from_str::<Value>(rest).map_err(|e| at(&format!("the JSON does not parse: {e}")));
        let command = match word {
            "open" => parse_open(rest).ok_or_else(|| at(&format!("cannot open {rest:?}")))?,
            "connect" if !rest.is_empty() => Command::Connect(rest.to_string()),
            "run-here" if rest.is_empty() => Command::RunHere,
            "choice-link" if !rest.is_empty() => Command::ChoiceLink(rest.to_string()),
            "choose-local" if rest.is_empty() => Command::ChooseLocal,
            "send" if !rest.is_empty() => Command::Send(rest.to_string()),
            "set-setting" => Command::SetSetting(json_of(rest)?),
            "new-automation" => Command::NewAutomation(json_of(rest)?),
            "save-prompt" => match rest.split_once(char::is_whitespace) {
                Some((id, text)) if !text.trim().is_empty() => Command::SavePrompt(id.to_string(), text.trim().to_string()),
                _ => return Err(at("save-prompt takes an id (or first) and a text")),
            },
            "read-prompts" if rest.is_empty() => Command::ReadPrompts,
            "tools-switch" => {
                let (group, state) = match rest.split_once(char::is_whitespace) {
                    Some((id, state)) => (Group::from_id(id), state.trim()),
                    None => (Some(Group::Commands), rest),
                };
                match (group, state) {
                    (Some(group), "on" | "off") => Command::ToolsSwitch(group, state == "on"),
                    _ => return Err(at("tools-switch takes on or off, after an optional group id (commands, notifications, screen, connections, desktop, calendar)")),
                }
            }
            "screen-history" if matches!(rest, "on" | "off") => Command::ScreenHistory(rest == "on"),
            "dump-screen-history" if !rest.contains(['/', '\\']) && !rest.contains(char::is_whitespace) => Command::DumpScreenHistory((!rest.is_empty()).then(|| rest.to_string())),
            "show-screen" => Command::ShowScreen(json_of(rest)?),
            "add-local-server" => Command::AddLocalServer(json_of(rest)?),
            "dump-tool-log" if rest.is_empty() => Command::DumpToolLog,
            "check-updates" if rest.is_empty() => Command::CheckUpdates,
            "wait-update-ready" => {
                Command::WaitUpdateReady(rest.parse::<f64>().ok().filter(|s| *s > 0.0).ok_or_else(|| at("wait-update-ready takes a number of seconds"))?)
            }
            "restart-to-update" if rest.is_empty() => Command::RestartToUpdate,
            "dump-updates" if rest.is_empty() => Command::DumpUpdates,
            "meeting-switch" if matches!(rest, "on" | "off") => Command::MeetingSwitch(rest == "on"),
            "meeting-start" if matches!(rest, "" | "room") => Command::MeetingStart(rest == "room"),
            "meeting-stop" if rest.is_empty() => Command::MeetingStop,
            "keys" if !rest.is_empty() => {
                // Test-only: the few words of a script live as long as the run, and the parser wants them for good.
                let mut keys = Vec::new();
                for word in rest.split_whitespace() {
                    let word: &'static str = Box::leak(word.to_string().into_boxed_str());
                    // A modifier with no key after it ("ctrl-") is a mistake in the script, not the minus key.
                    if word.len() > 1 && word.ends_with('-') {
                        return Err(at(&format!("the keystroke {word:?} has no key after the modifier")));
                    }
                    let mut stroke = gpui::Keystroke::parse(word).map_err(|_| at(&format!("cannot read the keystroke {word:?}")))?;
                    // A single character with no modifier is typed text, so a text field receives it.
                    if stroke.key.chars().count() == 1 && !stroke.modifiers.modified() {
                        stroke.key_char = Some(stroke.key.clone());
                    }
                    if stroke.key == "space" && !stroke.modifiers.modified() {
                        stroke.key_char = Some(" ".into());
                    }
                    keys.push(stroke);
                }
                Command::Keys(keys)
            }
            "voice-switch" if matches!(rest, "on" | "off") => Command::VoiceSwitch(rest == "on"),
            "voice-say" if !rest.is_empty() => Command::VoiceSay(rest.to_string()),
            "require-window" if rest.split_once(' ').is_some_and(|(app, text)| !app.is_empty() && !text.trim().is_empty()) => {
                let (app, text) = rest.split_once(' ').unwrap_or_default();
                Command::RequireWindow(app.to_string(), text.trim().to_string())
            }
            "dump-voice" if !rest.contains(['/', '\\']) && !rest.contains(char::is_whitespace) => Command::DumpVoice((!rest.is_empty()).then(|| rest.to_string())),
            "synthetic-input" => Command::SyntheticInput(match rest {
                "move" => SyntheticKind::Move,
                "scroll" => SyntheticKind::Scroll,
                "key" => SyntheticKind::Key,
                "esc" => SyntheticKind::Esc,
                _ => return Err(at("synthetic-input takes move, scroll, key or esc")),
            }),
            "wait" => Command::Wait(rest.parse::<f64>().ok().filter(|s| *s >= 0.0).ok_or_else(|| at("wait takes a number of seconds"))?),
            "wait-file" if !rest.is_empty() => Command::WaitFile(PathBuf::from(rest)),
            "snapshot" if !rest.is_empty() && !rest.contains(['/', '\\']) => Command::Snapshot(rest.to_string()),
            "dump" if !rest.contains(['/', '\\']) && !rest.contains(char::is_whitespace) => Command::Dump((!rest.is_empty()).then(|| rest.to_string())),
            "unpair" if rest.is_empty() => Command::Unpair,
            "quit" if rest.is_empty() => Command::Quit,
            "quit-and-stop" if rest.is_empty() => Command::QuitAndStop,
            _ => return Err(at(&format!("cannot read {line:?}"))),
        };
        commands.push(command);
    }
    Ok(commands)
}

/// Whether Settings shows an enabled "Restart to update" (Linux and Windows), or Sparkle has downloaded an update that waits for a
/// restart (macOS).
fn update_ready() -> bool {
    matches!(
        crate::updates::view(),
        crate::updates::View::SelfUpdate { button: Some((_, true)), .. } | crate::updates::View::Sparkle { ready: Some(_), .. }
    )
}

/// `check-updates`: on macOS Sparkle checks in the background, because "Check for Updates..." would open its window and wait for a click.
fn check_updates() {
    #[cfg(target_os = "macos")]
    crate::updates::check_in_background();
    #[cfg(not(target_os = "macos"))]
    crate::updates::check_now();
}

/// What a call through the client answered, for the dump.
fn outcome<T>(name: &str, result: Result<T, ironpet_shell_core::client::ClientError>) -> Value {
    match result {
        Ok(_) => json!({"call": name, "ok": true}),
        Err(e) => json!({"call": name, "ok": false, "error": e.to_string(), "unauthorized": e.is_unauthorized()}),
    }
}

fn run_call(client: &Client, command: &Command) -> Value {
    match command {
        Command::Send(text) => outcome("send", client.send_message(text, &ironpet_shell_core::chat::new_client_id(), &[], None)),
        Command::SetSetting(patch) => outcome("set-setting", client.patch_settings(patch)),
        Command::NewAutomation(body) => outcome("new-automation", client.create_automation(body)),
        Command::ReadPrompts => outcome("read-prompts", client.prompts()),
        Command::SavePrompt(id, text) => {
            let id = if id == "first" {
                match client.prompts().ok().and_then(|p| p.first().map(|p| p.id.clone())) {
                    Some(id) => id,
                    None => return json!({"call": "save-prompt", "ok": false, "error": "no prompt to save"}),
                }
            } else {
                id.clone()
            };
            let mut answer = outcome("save-prompt", client.save_prompt(&id, text));
            answer["id"] = json!(id);
            answer
        }
        _ => json!({}),
    }
}

/// Reads the first window of `app` the way the agent's tools do (the system's window list, then its Accessibility tree) and checks that
/// `needle` is in the text of its elements. The answer says what was found, or why it cannot be read.
fn require_window(app: &str, needle: &str) -> Result<String, String> {
    use ironpet_shell_core::device_tools::desktop::source::{Budget, Node, Root};
    use ironpet_shell_core::device_tools::screen::ScreenPermission;
    let source = crate::desktop_control::system_source().ok_or("this computer has no desktop control")?;
    if source.permission() != ScreenPermission::Allowed {
        return Err("Accessibility is not allowed for this app. Allow it in System Settings, Privacy & Security, Accessibility.".into());
    }
    let windows = source.windows().map_err(|e| format!("the window list failed: {e:?}"))?;
    let of_app: Vec<_> = windows.iter().filter(|w| w.app.eq_ignore_ascii_case(app)).collect();
    let Some(window) = of_app.first() else {
        let apps: Vec<String> = windows.iter().map(|w| w.app.clone()).collect::<std::collections::BTreeSet<_>>().into_iter().collect();
        return Err(format!("{app} has no window on screen. Apps with windows: {}", apps.join(", ")));
    };
    let tree = source
        .tree(&Root::Window((*window).clone()), 12, &Budget::new(3000, Duration::from_secs(5)))
        .map_err(|e| format!("{app} has {} window(s) on screen but its window cannot be read: {e:?}", of_app.len()))?;
    fn has(node: &Node, needle: &str) -> bool {
        [node.name.as_deref(), node.value.as_deref()].into_iter().flatten().any(|t| t.contains(needle)) || node.children.iter().any(|c| has(c, needle))
    }
    if has(&tree, needle) {
        Ok(format!("{app}: {} window(s) on screen, the first one shows the text", of_app.len()))
    } else {
        Err(format!("{app} has {} window(s) on screen but the first one does not show \"{needle}\"", of_app.len()))
    }
}

/// An e2e build never touches the person's keychain. On macOS it needs `IRONPET_DESKTOP_KEYCHAIN`, the path of a throwaway keychain
/// file, and it turns the keychain's prompts off. Called first in `main`.
pub fn require_throwaway_keychain() {
    #[cfg(target_os = "macos")]
    {
        let set = std::env::var_os(ironpet_shell_core::secret::keychain::KEYCHAIN_ENV).is_some_and(|v| !v.is_empty());
        if !set {
            eprintln!("ironpet e2e: set IRONPET_DESKTOP_KEYCHAIN to the path of a throwaway keychain file. This build never uses your keychain.");
            std::process::exit(2);
        }
        ironpet_shell_core::secret::keychain::disable_user_interaction_for_good();
    }
}

/// Starts the script named by `IRONPET_E2E_SCRIPT`, if any.
pub fn start(cx: &mut App, state: Entity<AppState>, windows: Rc<RefCell<Windows>>) {
    let Some(script) = std::env::var_os("IRONPET_E2E_SCRIPT").map(PathBuf::from) else {
        return;
    };
    SCRIPT_STARTED.store(true, std::sync::atomic::Ordering::SeqCst);
    let commands = match std::fs::read_to_string(&script).map_err(|e| e.to_string()).and_then(|t| parse(&t)) {
        Ok(commands) => commands,
        Err(e) => {
            eprintln!("ironpet e2e: {e}");
            std::process::exit(2);
        }
    };
    let out = std::env::var_os("IRONPET_E2E_OUT")
        .map(PathBuf::from)
        .unwrap_or_else(|| script.parent().map(|p| p.to_path_buf()).unwrap_or_default());
    cx.spawn(async move |cx| {
        let mut last = String::from("dump");
        let mut calls: Vec<Value> = Vec::new();
        for command in commands {
            // The text of a message or a prompt stays out of the log line.
            eprintln!("ironpet e2e: {}", format!("{command:?}").chars().take(60).collect::<String>());
            match command {
                Command::Open(item, tab) => {
                    let _ = cx.update(|cx| open_target(cx, &state, &windows, Target::Chat));
                    cx.background_executor().timer(Duration::from_millis(1500)).await;
                    let handle = windows.borrow().main;
                    if let Some(handle) = handle {
                        let _ = cx.update(|cx| handle.update(cx, |view, window, cx| view.e2e_open(item, tab, window, cx)));
                    }
                    cx.background_executor().timer(Duration::from_millis(1500)).await;
                }
                Command::RunHere => {
                    let handle = windows.borrow().main;
                    if let Some(handle) = handle {
                        let _ = cx.update(|cx| handle.update(cx, |view, _, cx| view.e2e_settings().update(cx, |settings, cx| settings.e2e_run_here(cx))));
                    }
                }
                Command::ChoiceLink(link) => {
                    let _ = cx.update(|cx| crate::server_choice_view::e2e_use_link(cx, &link));
                }
                Command::ChooseLocal => {
                    let _ = cx.update(|cx| crate::server_choice_view::e2e_choose_local(cx));
                }
                Command::Connect(link) => {
                    let handle = windows.borrow().main;
                    if let Some(handle) = handle {
                        let _ = cx.update(|cx| {
                            handle.update(cx, |view, _, cx| view.e2e_settings().update(cx, |settings, cx| settings.e2e_connect(&link, cx)))
                        });
                    } else {
                        eprintln!("ironpet e2e: connect needs open settings.devices first");
                    }
                }
                Command::Send(_) | Command::SetSetting(_) | Command::NewAutomation(_) | Command::SavePrompt(..) | Command::ReadPrompts => {
                    let client: Option<Arc<Client>> = cx.update(|cx| state.read(cx).setup.as_ref().map(|s| s.client.clone()));
                    let Some(client) = client else {
                        calls.push(json!({"ok": false, "error": "the app has no server"}));
                        continue;
                    };
                    let answer = cx.background_executor().spawn(async move { run_call(&client, &command) }).await;
                    calls.push(answer);
                    // The server limits requests per device, and the views read the lists again on an event. Give both a moment.
                    cx.background_executor().timer(Duration::from_millis(1500)).await;
                }
                Command::ToolsSwitch(group, on) => {
                    // The same function the Permissions toggle calls.
                    if let Err(e) = ironpet_shell_core::device_tools::service::global().set_switch(group, on) {
                        eprintln!("ironpet e2e: cannot set the switch: {e}");
                    }
                }
                Command::MeetingSwitch(on) => {
                    let handle = windows.borrow().main;
                    if let Some(handle) = handle {
                        let _ = cx.update(|cx| handle.update(cx, |view, _, cx| view.e2e_settings().update(cx, |s, cx| s.e2e_meeting_switch(on, cx))));
                    } else {
                        eprintln!("ironpet e2e: meeting-switch needs open settings.meetings first");
                    }
                }
                Command::MeetingStart(room) => {
                    let handle = windows.borrow().main;
                    if let Some(handle) = handle {
                        let _ = cx.update(|cx| handle.update(cx, |view, _, cx| view.e2e_settings().update(cx, |s, cx| s.e2e_meeting_start(room, cx))));
                    } else {
                        eprintln!("ironpet e2e: meeting-start needs open settings.meetings first");
                    }
                    cx.background_executor().timer(Duration::from_millis(1500)).await;
                }
                Command::MeetingStop => {
                    // What the pill's Stop button does for a recording on this computer.
                    cx.background_executor().spawn(async { crate::meeting_client::stop() }).await;
                }
                Command::VoiceSwitch(on) => {
                    // What the Settings toggle writes: the switch file of the current pairing.
                    let key = ironpet_shell_core::device_tools::service::global().pairing_key();
                    match (key, ironpet_shell_core::voice_agent_here::default_store()) {
                        (Some(key), Some(store)) => {
                            if let Err(e) = store.set(&key, on) {
                                eprintln!("ironpet e2e: cannot set the voice agent switch: {e}");
                            }
                        }
                        _ => eprintln!("ironpet e2e: voice-switch needs a pairing"),
                    }
                }
                Command::VoiceSay(words) => {
                    let setup = cx.update(|cx| state.read(cx).setup.clone());
                    let Some(setup) = setup else {
                        eprintln!("ironpet e2e: voice-say needs a pairing");
                        continue;
                    };
                    let decision = setup.voice_agent_decision();
                    let note = ironpet_shell_core::voice_agent_here::note(decision, &setup.host_name);
                    let mut answer = Value::Null;
                    if note.is_none() {
                        let client = setup.client.clone();
                        let sent = cx
                            .background_executor()
                            .spawn(async move { client.desktop_agent_listening().and_then(|()| client.desktop_agent_start_text(&words)) })
                            .await;
                        answer = match sent {
                            Ok(()) => json!("started"),
                            Err(e) => json!(e.to_string()),
                        };
                    }
                    *VOICE_LAST.lock().unwrap() = Some(json!({ "decision": format!("{decision:?}"), "note": note, "answer": answer }));
                }
                Command::RequireWindow(app, text) => {
                    let found = cx.background_executor().spawn(async move { require_window(&app, &text) }).await;
                    let (ok, detail) = match &found {
                        Ok(detail) => (true, detail.clone()),
                        Err(reason) => (false, reason.clone()),
                    };
                    let json = json!({"ok": ok, "detail": detail});
                    let _ = std::fs::write(out.join("window-check.json"), serde_json::to_vec_pretty(&json).unwrap_or_default());
                    if ok {
                        eprintln!("ironpet e2e: window check passed: {detail}");
                    } else {
                        eprintln!("ironpet e2e: window check failed, so the script stops: {detail}");
                        std::process::exit(5);
                    }
                }
                Command::DumpVoice(name) => {
                    let (view, tools) = cx.update(|cx| {
                        let rows = ironpet_shell_core::device_tools::service::global().snapshot(1000).rows;
                        (state.read(cx).desktop_agent.view().clone(), rows.into_iter().map(|r| r.tool).collect::<Vec<_>>())
                    });
                    let rows = tools.len();
                    let rect = |r: &ironpet_shell_core::desktop_agent::Rect| json!({"x": r.x, "y": r.y, "width": r.width, "height": r.height});
                    let json = json!({
                        "last": VOICE_LAST.lock().unwrap().clone(),
                        "owner": view.owner, "look": format!("{:?}", view.look), "mode": format!("{:?}", view.mode), "title": view.title,
                        "card": view.card.as_ref().map(|c| c.text.clone()),
                        "card_kind": view.card.as_ref().map(|c| c.kind.clone()),
                        "card_buttons": view.card.as_ref().map(|c| c.buttons.iter().map(|b| b.title.clone()).collect::<Vec<_>>()),
                        "target": view.target.as_ref().map(|t| json!({"shape": t.shape, "frame": t.frame.as_ref().map(rect), "label": t.label})),
                        "ink": view.ink.as_ref().map(|i| json!({"window": i.window.as_ref().map(rect), "shapes": i.shapes.iter().map(|s| json!({"rect": s.rect.as_ref().map(rect), "label": s.label})).collect::<Vec<_>>()})),
                        "tool_log_rows": rows,
                        "tool_log_tools": tools,
                        "input_watch": crate::desktop_agent::input_tap::running(),
                        "input_watch_hears_keys": crate::desktop_agent::input_tap::hears_keys(),
                    });
                    let path = out.join(format!("{}.json", name.as_deref().unwrap_or("voice")));
                    match std::fs::write(&path, serde_json::to_vec_pretty(&json).unwrap_or_default()) {
                        Ok(()) => eprintln!("ironpet e2e: wrote {}", path.display()),
                        Err(e) => eprintln!("ironpet e2e: cannot write {}: {e}", path.display()),
                    }
                }
                Command::SyntheticInput(kind) => {
                    if let Err(e) = cx.background_executor().spawn(async move { post_synthetic(kind) }).await {
                        eprintln!("ironpet e2e: synthetic-input failed: {e}");
                    }
                }
                Command::ScreenHistory(on) => {
                    // The same function the Settings, Screen switch calls.
                    if let Err(e) = ironpet_shell_core::screen_history::service::global().set_switch(on) {
                        eprintln!("ironpet e2e: cannot set the screen history switch: {e}");
                    }
                }
                Command::ShowScreen(window) => {
                    // The made-up window the screen history reads in place of Accessibility.
                    match std::env::var_os("IRONPET_E2E_SCREEN") {
                        Some(path) => {
                            if let Err(e) = std::fs::write(&path, serde_json::to_vec(&window).unwrap_or_default()) {
                                eprintln!("ironpet e2e: cannot write the made-up screen: {e}");
                            }
                        }
                        None => eprintln!("ironpet e2e: show-screen needs IRONPET_E2E_SCREEN"),
                    }
                }
                Command::DumpScreenHistory(name) => {
                    let snapshot = ironpet_shell_core::screen_history::service::global().snapshot();
                    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
                    let json = json!({
                        "server": snapshot.server, "offered": snapshot.offered, "on": snapshot.on, "state": snapshot.decision_label,
                        "waiting": snapshot.stats.waiting, "dropped": snapshot.stats.dropped, "sent": snapshot.stats.sent,
                        "last_error": snapshot.stats.last_error, "same_computer_reads": snapshot.same_computer_reads,
                        "spans_waiting": snapshot.stats.spans_waiting, "unreadable": snapshot.stats.unreadable_apps(now),
                    });
                    let path = out.join(format!("{}.json", name.as_deref().unwrap_or("screen-history")));
                    match std::fs::write(&path, serde_json::to_vec_pretty(&json).unwrap_or_default()) {
                        Ok(()) => eprintln!("ironpet e2e: wrote {}", path.display()),
                        Err(e) => eprintln!("ironpet e2e: cannot write {}: {e}", path.display()),
                    }
                }
                Command::AddLocalServer(draft) => {
                    // The same function the form's Save calls.
                    if let Err(e) = ironpet_shell_core::device_tools::service::global().local_save(&draft) {
                        eprintln!("ironpet e2e: cannot add the local server: {e}");
                    }
                }
                Command::DumpToolLog => {
                    let snapshot = ironpet_shell_core::device_tools::service::global().snapshot(100);
                    // The Screen Recording row as the Permissions page draws it on this system, from the real probes.
                    let page = ironpet_shell_core::permissions::Permissions::new(
                        ironpet_shell_core::permissions::Kind::current(),
                        ironpet_shell_core::permissions::SystemStatus {
                            accessibility_probe: crate::paste::accessibility_probe(),
                            screen_recording_probe: crate::screen_capture::screen_recording_probe(),
                            calendars_probe: crate::calendar::calendars_probe(),
                            reminders_probe: crate::calendar::reminders_probe(),
                        },
                    )
                    .page();
                    let screen_recording_row = page.rows.iter().find(|r| r.label == "Screen Recording").and_then(|r| r.status).map(|s| s.text());
                    let json = json!({
                        "screen": {
                            "unavailable": snapshot.screen.unavailable,
                            "permission": format!("{:?}", snapshot.screen.permission),
                            "windows": snapshot.screen.windows,
                            "screen_recording_row": screen_recording_row,
                        },
                        "desktop_permission": format!("{:?}", snapshot.desktop.permission),
                        "desktop_unavailable": snapshot.desktop.unavailable,
                        "availability": format!("{:?}", snapshot.availability),
                        "channel": format!("{:?}", snapshot.channel),
                        "switches": snapshot.switches.iter().map(|(group, on)| (group.id().to_string(), json!(on))).collect::<serde_json::Map<_, _>>(),
                        "public_certificate": snapshot.public_certificate,
                        "local_servers": ironpet_shell_core::device_tools::service::global()
                            .local_snapshot()
                            .servers
                            .iter()
                            .map(|s| json!({"name": s.name, "enabled": s.enabled, "state": s.state_text, "tools": s.tools}))
                            .collect::<Vec<_>>(),
                        "rows": snapshot.rows,
                    });
                    let path = out.join("tool-log.json");
                    match std::fs::write(&path, serde_json::to_vec_pretty(&json).unwrap_or_default()) {
                        Ok(()) => eprintln!("ironpet e2e: wrote {}", path.display()),
                        Err(e) => eprintln!("ironpet e2e: cannot write {}: {e}", path.display()),
                    }
                }
                Command::CheckUpdates => check_updates(),
                Command::WaitUpdateReady(seconds) => {
                    let mut left = seconds;
                    while left > 0.0 && !update_ready() {
                        cx.background_executor().timer(Duration::from_millis(500)).await;
                        left -= 0.5;
                    }
                    eprintln!("ironpet e2e: update ready: {}", update_ready());
                }
                Command::RestartToUpdate => {
                    crate::updates::install_now();
                    // The updater installs, stops the server, starts the new version and quits this app. If this app is still here after
                    // a minute, the log says what the updater shows, so a run that did not restart names its reason.
                    cx.background_executor().timer(Duration::from_secs(60)).await;
                    if let crate::updates::View::SelfUpdate { line, .. } = crate::updates::view() {
                        eprintln!("ironpet e2e: still running 60 s after restart-to-update; the updater shows: {line}");
                    }
                    cx.background_executor().timer(Duration::from_secs(540)).await;
                    return;
                }
                Command::DumpUpdates => {
                    let json = match crate::updates::view() {
                        crate::updates::View::SelfUpdate { version, line, button, page } => {
                            json!({"version": version, "line": line, "button": button.map(|(text, enabled)| json!({"text": text, "enabled": enabled})), "page": page})
                        }
                        crate::updates::View::Sparkle { version, off, ready } => json!({"version": version, "off": off, "ready": ready}),
                        _ => json!({"error": "the updater does not run"}),
                    };
                    let path = out.join("updates.json");
                    match std::fs::write(&path, serde_json::to_vec_pretty(&json).unwrap_or_default()) {
                        Ok(()) => eprintln!("ironpet e2e: wrote {}", path.display()),
                        Err(e) => eprintln!("ironpet e2e: cannot write {}: {e}", path.display()),
                    }
                }
                Command::Keys(keys) => {
                    let handle = windows.borrow().main;
                    for stroke in keys {
                        if let Some(handle) = handle {
                            let _ = cx.update(|cx| gpui::AnyWindowHandle::from(handle).update(cx, |_, window, cx| window.dispatch_keystroke(stroke, cx)));
                        }
                        cx.background_executor().timer(Duration::from_millis(300)).await;
                    }
                }
                Command::Wait(seconds) => cx.background_executor().timer(Duration::from_secs_f64(seconds)).await,
                Command::WaitFile(path) => {
                    while !path.exists() {
                        cx.background_executor().timer(Duration::from_millis(200)).await;
                    }
                }
                Command::Snapshot(name) => {
                    last = name.clone();
                    // Before the app is open, the first-start window is the one to draw.
                    let handle = windows.borrow().main.map(gpui::AnyWindowHandle::from).or_else(crate::server_choice_view::current);
                    let image = handle
                        .and_then(|h| {
                            cx.update(|cx| {
                                // Not `WindowHandle::update`: that holds the main view, which the draw needs.
                                h.update(cx, |_, window, cx| {
                                    // A window that is covered, or whose session is not active, is not redrawn by the system. Draw
                                    // the frame now, so the picture shows the page the last command opened.
                                    let arena = window.draw(cx);
                                    arena.clear(cx);
                                    window.render_to_image()
                                })
                                .ok()
                                .and_then(|r| r.ok())
                            })
                        });
                    match image {
                        Some(image) => match image.save(out.join(format!("{name}.png"))) {
                            Ok(()) => eprintln!("ironpet e2e: wrote {name}.png"),
                            Err(e) => eprintln!("ironpet e2e: cannot write {name}.png: {e}"),
                        },
                        None => eprintln!("ironpet e2e: no picture of the main window for {name}"),
                    }
                }
                Command::Dump(named) => {
                    if let Some(name) = named {
                        last = name;
                    }
                    let handle = windows.borrow().main;
                    let notice = cx.update(|cx| state.read(cx).connection_notice());
                    let (rows, note) = handle
                        .and_then(|h| cx.update(|cx| h.update(cx, |view, _, cx| view.e2e_settings().update(cx, |s, cx| s.e2e_server_rows(cx))).ok()))
                        .unwrap_or_default();
                    // No token goes into the file.
                    let pairing = PairingStore::default_path().map(PairingStore::system).and_then(|s| s.load().ok().flatten());
                    let client: Option<Arc<Client>> = cx.update(|cx| state.read(cx).setup.as_ref().map(|s| s.client.clone()));
                    // What the server shows this app, read the way the pages read it.
                    let lists = match client {
                        Some(client) => cx
                            .background_executor()
                            .spawn(async move {
                                let chat = client.chat(None, None).ok().map(|c| c.items.iter().rev().take(6).filter_map(|i| i.text.clone()).collect::<Vec<_>>());
                                json!({
                                    "pet": client.pet().ok().map(|p| p.name),
                                    "tasks": client.tasks().ok().map(|t| t.len()),
                                    "automations": client.automations().ok().map(|a| a.len()),
                                    "memory_pages": client.memory().ok().map(|m| m.len()),
                                    "chat_newest_first": chat,
                                })
                            })
                            .await,
                        None => Value::Null,
                    };
                    let json = json!({
                        "name": last,
                        "connection_notice": notice,
                        "server_rows": rows.iter().map(|(l, v)| json!({"label": l, "value": v})).collect::<Vec<_>>(),
                        "connect_note": note,
                        "pairing": pairing.as_ref().map(|p| json!({"base_url": p.base_url, "host_name": p.host_name, "token_sha256": sha256_hex(&p.token)})),
                        // Whether the token's bytes are in the pairing file or its .tmp file, which they must not be.
                        "token_in_files": pairing.as_ref().map(|p| {
                            let path = PairingStore::default_path().unwrap_or_default();
                            [path.clone(), path.with_extension("tmp")]
                                .iter()
                                .any(|f| std::fs::read(f).is_ok_and(|b| b.windows(p.token.len().max(1)).any(|w| w == p.token.as_bytes())))
                        }),
                        "token_keeping": PairingStore::default_path().map(PairingStore::system).map(|s| s.token_keeping().description()),
                        "lists": lists,
                        "meeting": handle
                            .and_then(|h| cx.update(|cx| h.update(cx, |view, _, cx| view.e2e_settings().update(cx, |s, cx| s.e2e_meeting_state(cx))).ok()))
                            .unwrap_or(Value::Null),
                        // The control that has the keyboard focus, as the accessibility tree names it, so a script can check where Tab went.
                        "focused": handle
                            .and_then(|h| cx.update(|cx| h.update(cx, |_, window, _| window.debug_a11y_tree_json()).ok().flatten()))
                            .map(|text| match serde_json::from_str::<Value>(&text) {
                                Ok(tree) => {
                                    let node = tree["gpui_focus"].as_str().map(|id| tree["nodes"][id].clone()).unwrap_or(Value::Null);
                                    json!({"role": node["role"], "label": node["label"], "node": node})
                                }
                                Err(e) => json!({"error": e.to_string()}),
                            })
                            .unwrap_or_else(|| json!({"error": "the window has no accessibility tree yet"})),
                        "inbox": cx.update(|cx| {
                            let model = &state.read(cx).tasks;
                            json!({
                                "grouping": state.read(cx).inbox_grouping().key(),
                                "open": model.open_count(),
                                "shown": model.shown().iter().map(|t| json!({"title": t.title, "ticked": model.is_ticked(&t.id), "due": t.due})).collect::<Vec<_>>(),
                                "needs_you": model.needs_you().map(|rows| rows.iter().map(|r| r.title.clone()).collect::<Vec<_>>()),
                                "resolved_today": model.resolved_today().map(|rows| rows.iter().map(|r| r.title.clone()).collect::<Vec<_>>()),
                                "error": model.error(),
                            })
                        }),
                        "calls": std::mem::take(&mut calls),
                    });
                    let path = out.join(format!("{last}.json"));
                    match std::fs::write(&path, serde_json::to_vec_pretty(&json).unwrap_or_default()) {
                        Ok(()) => eprintln!("ironpet e2e: wrote {}", path.display()),
                        Err(e) => eprintln!("ironpet e2e: cannot write {}: {e}", path.display()),
                    }
                }
                Command::Unpair => {
                    let client: Option<Arc<Client>> = cx.update(|cx| state.read(cx).setup.as_ref().map(|s| s.client.clone()));
                    let answer = cx
                        .background_executor()
                        .spawn(async move {
                            let Some(client) = client else {
                                return json!({"call": "unpair", "ok": false, "error": "the app has no server"});
                            };
                            if let Err(e) = client.unpair() {
                                return json!({"call": "unpair", "ok": false, "error": e.to_string()});
                            }
                            match PairingStore::default_path().map(PairingStore::system) {
                                Some(store) => match store.clear() {
                                    Ok(()) => json!({"call": "unpair", "ok": true}),
                                    Err(e) => json!({"call": "unpair", "ok": true, "token_item": format!("still in the store: {e}")}),
                                },
                                None => json!({"call": "unpair", "ok": false, "error": "no pairing file folder"}),
                            }
                        })
                        .await;
                    calls.push(answer);
                }
                Command::QuitAndStop => {
                    let _ = cx.update(|cx| crate::server_boot::quit_and_stop(cx));
                    return;
                }
                Command::Quit => {
                    let _ = cx.update(|cx| cx.quit());
                    return;
                }
            }
        }
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_script_that_does_not_start_in_time_says_where_the_app_was() {
        assert_eq!(stalled(true, "starting", 500, 120), None);
        assert_eq!(stalled(false, "starting", 119, 120), None);
        let line = stalled(false, "waiting for the host to allow this device", 120, 120).unwrap();
        assert!(line.contains("did not start within 120 s") && line.contains("waiting for the host to allow this device"), "{line}");
    }

    #[test]
    fn a_script_reads_one_command_per_line() {
        let script = "# the server goes down\nopen main\n\nopen settings.devices\nopen automations\nconnect ironpet://pair?u=https%3A%2F%2Fx&c=1&f=2\nsend hello there\nset-setting {\"a\": {\"b\": 1}}\nsave-prompt first New text here\nnew-automation {\"name\": \"x\"}\nread-prompts\ntools-switch on\ntools-switch off\ntools-switch notifications on\ntools-switch screen on\ntools-switch connections on\ntools-switch desktop on\nscreen-history on\nshow-screen {\"app_id\": \"a\"}\ndump-screen-history named\ndump-screen-history\nadd-local-server {\"name\": \"Files\", \"command\": \"python3\"}\ndump-tool-log\nchoose-local\nrun-here\ncheck-updates\nwait-update-ready 90\nrestart-to-update\ndump-updates\nmeeting-switch on\nmeeting-start room\nmeeting-start\nmeeting-stop\nkeys tab enter shift-tab\nrequire-window TextEdit marmot note\nwait 1.5\nwait-file /tmp/go\nsnapshot s8-down\ndump\ndump named-dump\nunpair\nquit-and-stop\nquit\n";
        assert_eq!(
            parse(script).unwrap(),
            vec![
                Command::Open(Some(NavItem::Chat), None),
                Command::Open(None, Some(SettingsTab::Devices)),
                Command::Open(Some(NavItem::Automations), None),
                Command::Connect("ironpet://pair?u=https%3A%2F%2Fx&c=1&f=2".into()),
                Command::Send("hello there".into()),
                Command::SetSetting(json!({"a": {"b": 1}})),
                Command::SavePrompt("first".into(), "New text here".into()),
                Command::NewAutomation(json!({"name": "x"})),
                Command::ReadPrompts,
                Command::ToolsSwitch(Group::Commands, true),
                Command::ToolsSwitch(Group::Commands, false),
                Command::ToolsSwitch(Group::Notifications, true),
                Command::ToolsSwitch(Group::Screen, true),
                Command::ToolsSwitch(Group::Connections, true),
                Command::ToolsSwitch(Group::Desktop, true),
                Command::ScreenHistory(true),
                Command::ShowScreen(json!({"app_id": "a"})),
                Command::DumpScreenHistory(Some("named".into())),
                Command::DumpScreenHistory(None),
                Command::AddLocalServer(json!({"name": "Files", "command": "python3"})),
                Command::DumpToolLog,
                Command::ChooseLocal,
                Command::RunHere,
                Command::CheckUpdates,
                Command::WaitUpdateReady(90.0),
                Command::RestartToUpdate,
                Command::DumpUpdates,
                Command::MeetingSwitch(true),
                Command::MeetingStart(true),
                Command::MeetingStart(false),
                Command::MeetingStop,
                Command::Keys(["tab", "enter", "shift-tab"].map(|k| gpui::Keystroke::parse(k).unwrap()).to_vec()),
                Command::RequireWindow("TextEdit".into(), "marmot note".into()),
                Command::Wait(1.5),
                Command::WaitFile("/tmp/go".into()),
                Command::Snapshot("s8-down".into()),
                Command::Dump(None),
                Command::Dump(Some("named-dump".into())),
                Command::Unpair,
                Command::QuitAndStop,
                Command::Quit,
            ]
        );
    }

    #[test]
    fn the_voice_agent_commands_read() {
        let commands = parse("voice-switch on\nvoice-switch off\nvoice-say open the Notes app\ndump-voice\ndump-voice after-say\n").unwrap();
        assert_eq!(
            commands,
            vec![
                Command::VoiceSwitch(true),
                Command::VoiceSwitch(false),
                Command::VoiceSay("open the Notes app".into()),
                Command::DumpVoice(None),
                Command::DumpVoice(Some("after-say".into())),
            ]
        );
        assert!(parse("voice-say").is_err() && parse("voice-switch maybe").is_err() && parse("dump-voice a/b").is_err());
    }

    #[test]
    fn the_synthetic_input_commands_read() {
        assert_eq!(
            parse("synthetic-input move\nsynthetic-input scroll\nsynthetic-input key\nsynthetic-input esc\n").unwrap(),
            vec![
                Command::SyntheticInput(SyntheticKind::Move),
                Command::SyntheticInput(SyntheticKind::Scroll),
                Command::SyntheticInput(SyntheticKind::Key),
                Command::SyntheticInput(SyntheticKind::Esc),
            ]
        );
        assert!(parse("synthetic-input click").is_err() && parse("synthetic-input").is_err());
    }

    #[test]
    fn a_bad_line_names_its_number() {
        for (text, line) in [
            ("open nowhere", 1),
            ("open settings.nothing", 1),
            ("open main\nwait soon", 2),
            ("snapshot", 1),
            ("snapshot ../x", 1),
            ("connect", 1),
            ("send", 1),
            ("set-setting {oops", 1),
            ("save-prompt first", 1),
            ("fly", 1),
            ("tools-switch maybe", 1),
            ("meeting-switch maybe", 1),
            ("meeting-start now", 1),
            ("tools-switch weather on", 1),
            ("add-local-server {oops", 1),
            ("tools-switch notifications maybe", 1),
            ("dump-tool-log now", 1),
            ("check-updates now", 1),
            ("wait-update-ready", 1),
            ("wait-update-ready 0", 1),
            ("restart-to-update now", 1),
            ("keys", 1),
            ("keys ctrl-", 1),
            ("dump now now", 1),
            ("dump ../x", 1),
        ] {
            let error = parse(text).unwrap_err();
            assert!(error.starts_with(&format!("line {line}:")), "{text:?}: {error}");
        }
    }
}
