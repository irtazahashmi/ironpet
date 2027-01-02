//! The voice agent with a server on another computer. The agent listens here and acts here, through the desktop tools of
//! "Desktop control" (`device_tools::desktop`). Two switches decide whether the shortcut does anything:
//!
//! - "The voice agent on <server> acts on this computer", in Settings, Desktop agent, group "On this computer". It is a `SwitchStore`
//!   like the Permissions switches and keyed to the pairing, so a new pairing finds it off and nothing the server sends can turn it on.
//!   It is not a tool group: the server calls no tool for it, this app posts the recording.
//! - "Desktop control" (`Group::Desktop`), because the agent acts through those tools.
//!
//! With the server on this computer none of this applies and the agent works as before (`Decision::Server`).

use std::path::Path;

use crate::device_tools::switch::SwitchStore;

/// The file of the voice agent switch in the app's config folder.
pub const SWITCH_FILE: &str = "device-voice-agent.json";

pub fn switch_store(config_dir: &Path) -> SwitchStore {
    SwitchStore::new(config_dir.join(SWITCH_FILE))
}

/// The store in the folder of the pairing file, as the meeting switch has it.
pub fn default_store() -> Option<SwitchStore> {
    let path = crate::pairing::PairingStore::default_path()?;
    Some(switch_store(path.parent()?))
}

/// Reads the two switches of the current pairing. Without a pairing that has a key both read off.
pub fn read_inputs(same_computer: bool) -> Inputs {
    use crate::device_tools::groups::Group;
    let service = crate::device_tools::service::global();
    let key = service.pairing_key();
    let on = |store: Option<SwitchStore>| key.as_deref().zip(store).is_some_and(|(k, s)| s.is_on(k));
    Inputs {
        same_computer,
        supported_platform: cfg!(any(target_os = "macos", windows)),
        host_acts_through_device: cfg!(windows),
        voice_switch_on: on(default_store()),
        desktop_control_on: on(Some(service.switch_store(Group::Desktop))),
    }
}

pub const SWITCH_LABEL: &str = "Use the voice agent on this computer";

pub fn switch_footer(server_name: &str) -> String {
    format!("The voice agent on {server_name} acts on this computer. It listens through the microphone here, only while you speak to it, and sends the recording and what it reads on screen to {server_name}.")
}

/// The footer while Desktop control is off: the switch cannot go on.
pub const NEEDS_DESKTOP_CONTROL: &str = "Turn on Desktop control in Settings, Permissions first.";

/// The line under the switch while Screen Recording is not allowed on this computer: the voice agent then reads the screen as text only.
pub fn screen_recording_note(server_name: &str) -> String {
    format!("Screen Recording: not allowed. {server_name} reads this computer's screen as text only, with no picture, until you allow it.")
}

/// What the shortcut does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Decision {
    /// The server is on this computer: the agent works as before, through the server's own adapters.
    Server,
    /// The server is elsewhere and both switches are on: the recording and the actions are this computer's.
    ThisComputer,
    /// The server is elsewhere and the voice agent switch is off (the default).
    VoiceSwitchOff,
    /// The server is elsewhere and Desktop control is off.
    DesktopControlOff,
}

#[derive(Debug, Clone, Copy)]
pub struct Inputs {
    /// `Pairing::is_same_computer`.
    pub same_computer: bool,
    /// Only macOS and Windows drive the desktop for a server elsewhere.
    pub supported_platform: bool,
    /// A server on this computer has no adapters of its own here, so its agent acts through this app as a server elsewhere does. True
    /// on Windows. A Mac server on the same Mac acts through its own adapters, so the agent works as before there.
    pub host_acts_through_device: bool,
    pub voice_switch_on: bool,
    pub desktop_control_on: bool,
}

pub fn decide(i: Inputs) -> Decision {
    if !i.supported_platform || (i.same_computer && !i.host_acts_through_device) {
        return Decision::Server;
    }
    if !i.voice_switch_on {
        return Decision::VoiceSwitchOff;
    }
    if !i.desktop_control_on {
        return Decision::DesktopControlOff;
    }
    Decision::ThisComputer
}

/// The note by the pet when the shortcut does nothing, or none. The app captures nothing and the microphone stays closed.
pub fn note(decision: Decision, server_name: &str) -> Option<String> {
    match decision {
        Decision::Server | Decision::ThisComputer => None,
        Decision::VoiceSwitchOff => Some(format!(
            "The voice agent on {server_name} is off for this computer. Turn it on in Settings, Desktop agent, On this computer."
        )),
        Decision::DesktopControlOff => Some("The voice agent needs Desktop control. Turn it on in Settings, Permissions.".to_string()),
    }
}

/// The server's answers to the voice agent routes that mean something for the person, as a note. None for any other error.
pub fn failure_note(status: u16, server_name: &str) -> Option<String> {
    match status {
        403 => Some(format!(
            "{server_name} does not let this computer use the voice agent. Keep ironpet open here."
        )),
        409 => Some(format!("The voice agent on {server_name} is busy with another computer.")),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_screen_recording_note_names_the_permission_and_the_server_and_what_is_lost() {
        let text = screen_recording_note("Studio");
        assert!(text.starts_with("Screen Recording: not allowed."));
        assert!(text.contains("Studio") && text.contains("text only"));
    }

    use super::*;

    fn inputs() -> Inputs {
        Inputs { same_computer: false, supported_platform: true, host_acts_through_device: false, voice_switch_on: true, desktop_control_on: true }
    }

    #[test]
    fn a_server_on_this_computer_keeps_the_agent_as_it_was_whatever_the_switches_say() {
        for (voice, desktop) in [(false, false), (true, false), (false, true), (true, true)] {
            let decision = decide(Inputs { same_computer: true, voice_switch_on: voice, desktop_control_on: desktop, ..inputs() });
            assert_eq!(decision, Decision::Server);
            assert_eq!(note(decision, "Studio"), None);
        }
        assert_eq!(decide(Inputs { supported_platform: false, ..inputs() }), Decision::Server, "Linux changes nothing");
    }

    // The same computer, per platform: a Mac server acts through its own adapters, a Windows server through this app.
    #[test]
    fn a_server_on_this_windows_computer_acts_through_this_app_and_needs_both_switches_but_a_mac_one_does_not() {
        let windows = Inputs { same_computer: true, host_acts_through_device: true, ..inputs() };
        assert_eq!(decide(windows), Decision::ThisComputer);
        assert_eq!(decide(Inputs { voice_switch_on: false, ..windows }), Decision::VoiceSwitchOff);
        assert_eq!(decide(Inputs { desktop_control_on: false, ..windows }), Decision::DesktopControlOff);
        let mac = Inputs { same_computer: true, host_acts_through_device: false, ..inputs() };
        assert_eq!(decide(mac), Decision::Server);
        assert_eq!(decide(Inputs { voice_switch_on: false, ..mac }), Decision::Server, "the Mac's switches do not apply on the same Mac");
        assert_eq!(decide(Inputs { supported_platform: false, same_computer: true, host_acts_through_device: true, ..inputs() }), Decision::Server);
    }

    #[test]
    fn the_inputs_of_this_build_follow_its_platform() {
        let read = read_inputs(true);
        assert_eq!(read.supported_platform, cfg!(any(target_os = "macos", windows)));
        assert_eq!(read.host_acts_through_device, cfg!(windows));
    }

    #[test]
    fn a_server_elsewhere_needs_the_voice_switch_and_desktop_control_and_the_switch_is_off_by_default() {
        assert_eq!(decide(inputs()), Decision::ThisComputer);
        assert_eq!(decide(Inputs { voice_switch_on: false, ..inputs() }), Decision::VoiceSwitchOff);
        assert_eq!(decide(Inputs { desktop_control_on: false, ..inputs() }), Decision::DesktopControlOff);
        // Both off: the switch the person turns first is the voice one.
        assert_eq!(decide(Inputs { voice_switch_on: false, desktop_control_on: false, ..inputs() }), Decision::VoiceSwitchOff);
        let dir = tempfile::tempdir().unwrap();
        let store = switch_store(dir.path());
        assert!(!store.is_on("any"), "a new pairing finds it off");
        store.set("pairing-a", true).unwrap();
        assert!(store.is_on("pairing-a") && !store.is_on("pairing-b"), "another pairing finds it off");
        assert!(dir.path().join("device-voice-agent.json").exists());
    }

    #[test]
    fn the_notes_say_what_to_turn_on_and_name_the_server() {
        assert_eq!(
            note(Decision::VoiceSwitchOff, "Studio").unwrap(),
            "The voice agent on Studio is off for this computer. Turn it on in Settings, Desktop agent, On this computer."
        );
        assert_eq!(note(Decision::DesktopControlOff, "Studio").unwrap(), "The voice agent needs Desktop control. Turn it on in Settings, Permissions.");
        let refused = failure_note(403, "Studio").unwrap();
        assert_eq!(refused, "Studio does not let this computer use the voice agent. Keep ironpet open here.");
        assert!(!refused.contains("Full control"), "{refused}");
        assert!(failure_note(409, "Studio").unwrap().contains("busy with another computer"));
        assert_eq!(failure_note(500, "Studio"), None);
        assert!(switch_footer("Studio").starts_with("The voice agent on Studio acts on this computer."));
    }
}
