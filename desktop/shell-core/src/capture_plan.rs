//! Whether one app's audio can be recorded on this computer, and what the picker offers when it cannot (S8). Pure logic: the facts about
//! the computer come in as a `System`, read by the app (the Windows build number, whether `pw-dump` answers, which streams the app has).
//!
//! The decision never records in another mode by itself. When the app's audio is out of reach the picker says why in one line and
//! offers "All system audio" and "Microphone only", and the person picks.

/// The oldest Windows build whose process loopback capture (`AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK`) works. Windows 11 and
/// Windows Server 2022 are newer. Windows 10 releases before this one have no way to record one app.
pub const WINDOWS_PROCESS_LOOPBACK_BUILD: u32 = 20348;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Os {
    /// With the build number from `RtlGetVersion`.
    Windows { build: u32 },
    Linux,
}

/// What the app read about this computer's audio.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct System {
    pub os: Os,
    /// Linux: `pw-dump` ran and answered with a list.
    pub pipewire: bool,
    /// Linux: `parec` exists and a PulseAudio server answers (the PulseAudio daemon, or PipeWire's compatible one).
    pub pulseaudio: bool,
    /// How many output streams the chosen app has now (Linux). Windows needs no stream: the capture takes the process.
    pub app_streams: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Source {
    App,
    AllSystemAudio,
    /// The microphone alone, like a voice recorder.
    Microphone,
}

impl Source {
    pub fn label(self) -> &'static str {
        match self {
            Source::App => "This app",
            Source::AllSystemAudio => "All system audio",
            Source::Microphone => "Microphone only",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Decision {
    /// The app's own audio can be recorded.
    pub app_ok: bool,
    /// One line for the picker when it cannot, naming the app.
    pub line: Option<String>,
    /// What the picker offers in its place, in order. Empty when the app works.
    pub offers: Vec<Source>,
}

pub fn decide(system: &System, app_name: &str) -> Decision {
    let blocked = |line: String| Decision { app_ok: false, line: Some(line), offers: offers(system) };
    match system.os {
        Os::Windows { build } if build < WINDOWS_PROCESS_LOOPBACK_BUILD => blocked(format!(
            "This version of Windows cannot record {app_name} on its own. It needs Windows 11 or Windows 10 build {WINDOWS_PROCESS_LOOPBACK_BUILD}."
        )),
        Os::Windows { .. } => Decision { app_ok: true, line: None, offers: Vec::new() },
        Os::Linux if !system.pipewire => {
            blocked(format!("Recording {app_name} on its own needs PipeWire, and this computer does not run it."))
        }
        Os::Linux if system.app_streams == 0 => blocked(format!("{app_name} is not playing any sound, so there is nothing to record from it.")),
        Os::Linux => Decision { app_ok: true, line: None, offers: Vec::new() },
    }
}

/// What works when one app's audio does not. All system audio on Linux needs PipeWire or a PulseAudio server for the default sink's
/// monitor. The microphone always works.
fn offers(system: &System) -> Vec<Source> {
    let mut offers = Vec::new();
    let all_system = match system.os {
        Os::Windows { .. } => true,
        Os::Linux => system.pipewire || system.pulseaudio,
    };
    if all_system {
        offers.push(Source::AllSystemAudio);
    }
    offers.push(Source::Microphone);
    offers
}
