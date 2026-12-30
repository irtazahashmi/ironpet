//! Which programs count as a call on Windows and Linux, how a running program maps to one of them, and what `pw-dump` says about the
//! audio streams of a Linux desktop. Pure logic: the registry watcher, the `pw-dump` run and the capture are in the app.
//!
//! The table follows the Mac's `AudioApps` and `CallApps`: meeting apps first, then the browsers (a Meet call is in one).

use serde_json::Value;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Meeting,
    Browser,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CallApp {
    /// A stable id, kept in settings as the last chosen app.
    pub id: &'static str,
    pub name: &'static str,
    pub kind: Kind,
    /// The names its processes go by, lower case, without a path or `.exe`. A Windows registry key, a Windows process and a Linux
    /// `application.process.binary` all reduce to one of these.
    pub programs: &'static [&'static str],
}

/// Meeting apps first, then browsers, each in the order they are preselected.
pub const APPS: &[CallApp] = &[
    CallApp { id: "zoom", name: "Zoom", kind: Kind::Meeting, programs: &["zoom", "zoom.us", "zoom_linux", "zoomlauncher"] },
    CallApp { id: "teams", name: "Microsoft Teams", kind: Kind::Meeting, programs: &["ms-teams", "msteams", "teams", "teams-for-linux", "microsoft teams"] },
    CallApp { id: "webex", name: "Webex", kind: Kind::Meeting, programs: &["webex", "webexmta", "ciscocollabhost", "atmgr"] },
    CallApp { id: "slack", name: "Slack", kind: Kind::Meeting, programs: &["slack"] },
    CallApp { id: "whatsapp", name: "WhatsApp", kind: Kind::Meeting, programs: &["whatsapp", "whatsapp.root"] },
    CallApp { id: "chrome", name: "Google Chrome", kind: Kind::Browser, programs: &["chrome", "google-chrome", "google-chrome-stable", "google chrome"] },
    CallApp { id: "edge", name: "Microsoft Edge", kind: Kind::Browser, programs: &["msedge", "microsoft-edge", "microsoft-edge-stable", "microsoft edge"] },
    CallApp { id: "firefox", name: "Firefox", kind: Kind::Browser, programs: &["firefox", "firefox-esr"] },
    CallApp { id: "chromium", name: "Chromium", kind: Kind::Browser, programs: &["chromium", "chromium-browser"] },
    CallApp { id: "brave", name: "Brave", kind: Kind::Browser, programs: &["brave", "brave-browser", "brave browser"] },
];

/// Programs that never count as a call: this app and its helper, voice assistants and dictation tools.
const IGNORED: &[&str] = &["ironpet", "ironpet-desktop", "ironpet-speech", "ironpethost", "wispr flow", "wisprflow", "speech-dispatcher", "voxd", "nerd-dictation"];

/// Reduces a path, a process name or a registry key's program part to the name the table uses: the file name, lower case, without
/// `.exe`.
pub fn program_name(raw: &str) -> String {
    let file = raw.rsplit(['/', '\\', '#']).next().unwrap_or(raw);
    let lower = file.trim().to_lowercase();
    lower.strip_suffix(".exe").map(str::to_string).unwrap_or(lower)
}

/// The Windows `ConsentStore` key of a program that used the microphone: a classic program is `C:#Program Files#Zoom#bin#Zoom.exe`,
/// a packaged one is `MSTeams_8wekyb3d8bbwe`. Returns the name to look up in the table.
pub fn program_of_consent_key(key: &str) -> String {
    if key.contains('#') || key.contains('\\') || key.contains('/') {
        return program_name(key);
    }
    // A packaged app: `<Name>_<publisher id>`.
    program_name(key.split('_').next().unwrap_or(key))
}

/// The app a program belongs to, or None for an unknown program, this app, a voice assistant or a name in `ignored` (the user's list:
/// program name prefixes, matched without regard to case).
pub fn app_for_program(raw: &str, ignored: &[String]) -> Option<&'static CallApp> {
    let name = program_name(raw);
    if name.is_empty() || IGNORED.iter().any(|i| name == *i) {
        return None;
    }
    if ignored.iter().any(|i| !i.is_empty() && name.starts_with(&i.to_lowercase())) {
        return None;
    }
    APPS.iter().find(|app| app.programs.contains(&name.as_str()))
}

pub fn app_by_id(id: &str) -> Option<&'static CallApp> {
    APPS.iter().find(|a| a.id == id)
}

/// Orders apps for the source picker: meeting apps, then browsers, then by name. Unknown ids sort last.
pub fn picker_order(running: &[&'static CallApp]) -> Vec<&'static CallApp> {
    let mut apps: Vec<&CallApp> = running.to_vec();
    apps.dedup_by_key(|a| a.id);
    apps.sort_by_key(|a| APPS.iter().position(|x| x.id == a.id).unwrap_or(APPS.len()));
    apps
}

/// Which app the picker starts on: a running meeting app, then the choice from last time if it still runs, then a running browser, then
/// all system audio. `remembered` is `all`, `room` or an app id.
pub fn preselect(running: &[&'static CallApp], remembered: &str) -> Preselected {
    if remembered == "room" {
        return Preselected::Room;
    }
    if let Some(app) = APPS.iter().filter(|a| a.kind == Kind::Meeting).find(|a| running.iter().any(|r| r.id == a.id)) {
        return Preselected::App(app);
    }
    if remembered == "all" {
        return Preselected::AllSystemAudio;
    }
    if let Some(app) = running.iter().find(|a| a.id == remembered) {
        return Preselected::App(app);
    }
    if let Some(app) = APPS.iter().filter(|a| a.kind == Kind::Browser).find(|a| running.iter().any(|r| r.id == a.id)) {
        return Preselected::App(app);
    }
    Preselected::AllSystemAudio
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Preselected {
    App(&'static CallApp),
    AllSystemAudio,
    Room,
}

// pw-dump

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Direction {
    /// A stream that records (a program using the microphone, or a recorder of the sound card).
    Input,
    /// A stream that plays (a program's sound).
    Output,
}

/// One audio stream of a program, from `pw-dump`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AudioStream {
    pub node_id: u64,
    /// `object.serial`, which `pw-record --target` accepts.
    pub serial: u64,
    pub direction: Direction,
    /// The program's file name as PipeWire reports it (`application.process.binary`), or its `application.name` when it has none.
    pub program: String,
    pub pid: Option<u32>,
    pub running: bool,
    /// An input stream that records what a sound card plays (another recorder), not a microphone.
    pub records_sink: bool,
}

/// A number that PipeWire writes as a number or as text.
fn number(value: &Value) -> Option<u64> {
    value.as_u64().or_else(|| value.as_str().and_then(|s| s.parse().ok()))
}

/// Reads the output of `pw-dump`. Errors when the text is not a JSON array of objects, which is what a missing or broken PipeWire gives.
pub fn parse_pw_dump(json: &str) -> Result<Vec<AudioStream>, String> {
    let value: Value = serde_json::from_str(json).map_err(|e| format!("pw-dump gave no JSON: {e}"))?;
    let objects = value.as_array().ok_or("pw-dump gave no list")?;
    let mut streams = Vec::new();
    for object in objects {
        if object["type"] != "PipeWire:Interface:Node" {
            continue;
        }
        let props = &object["info"]["props"];
        let direction = match props["media.class"].as_str() {
            Some("Stream/Input/Audio") => Direction::Input,
            Some("Stream/Output/Audio") => Direction::Output,
            _ => continue,
        };
        let text = |key: &str| props[key].as_str().filter(|s| !s.is_empty()).map(str::to_string);
        let Some(program) = text("application.process.binary").or_else(|| text("application.name")) else { continue };
        let flag = |key: &str| match &props[key] {
            Value::Bool(b) => *b,
            Value::String(s) => s == "true",
            _ => false,
        };
        streams.push(AudioStream {
            node_id: object["id"].as_u64().unwrap_or(0),
            serial: number(&props["object.serial"]).or_else(|| object["id"].as_u64()).unwrap_or(0),
            direction,
            program,
            pid: number(&props["application.process.id"]).map(|p| p as u32),
            running: object["info"]["state"].as_str() == Some("running"),
            records_sink: flag("stream.capture.sink"),
        });
    }
    Ok(streams)
}

/// The apps that hold the microphone now: a running input stream that records a microphone, of a program in the table, not this app.
pub fn mic_holders(streams: &[AudioStream], own_pid: u32, ignored: &[String]) -> Vec<&'static CallApp> {
    let mut found: Vec<&CallApp> = Vec::new();
    for s in streams {
        if s.direction != Direction::Input || !s.running || s.records_sink || s.pid == Some(own_pid) {
            continue;
        }
        if let Some(app) = app_for_program(&s.program, ignored) {
            if !found.iter().any(|a| a.id == app.id) {
                found.push(app);
            }
        }
    }
    found
}

/// The output streams of an app that can be recorded on their own, running ones first.
pub fn output_streams<'a>(streams: &'a [AudioStream], app: &CallApp) -> Vec<&'a AudioStream> {
    let mut found: Vec<&AudioStream> = streams
        .iter()
        .filter(|s| s.direction == Direction::Output && app.programs.contains(&program_name(&s.program).as_str()))
        .collect();
    found.sort_by_key(|s| !s.running);
    found
}

/// Programs that run now and belong to the table, for the picker.
pub fn apps_with_streams(streams: &[AudioStream]) -> Vec<&'static CallApp> {
    let mut found: Vec<&CallApp> = Vec::new();
    for s in streams {
        if let Some(app) = app_for_program(&s.program, &[]) {
            if !found.iter().any(|a| a.id == app.id) {
                found.push(app);
            }
        }
    }
    picker_order(&found)
}
