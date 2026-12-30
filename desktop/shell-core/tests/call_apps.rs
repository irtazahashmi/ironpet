//! The call-app table and the `pw-dump` reader, against a made-up dump of a Linux desktop.

use ironpet_shell_core::call_apps::{self, apps_with_streams, mic_holders, output_streams, parse_pw_dump, Direction, Preselected};

fn dump() -> Vec<call_apps::AudioStream> {
    let text = std::fs::read_to_string(format!("{}/tests/fixtures/pw_dump.json", env!("CARGO_MANIFEST_DIR"))).unwrap();
    parse_pw_dump(&text).unwrap()
}

#[test]
fn a_dump_lists_only_audio_streams_of_programs() {
    let streams = dump();
    assert_eq!(streams.len(), 7, "the sink and the device are not streams");
    let zoom = streams.iter().find(|s| s.serial == 7001).unwrap();
    assert_eq!((zoom.direction, zoom.program.as_str(), zoom.pid, zoom.running), (Direction::Output, "zoom", Some(4101), true));
    assert_eq!(streams.iter().find(|s| s.node_id == 81).unwrap().serial, 8002, "a serial given as text is read");
}

#[test]
fn a_call_is_a_running_microphone_stream_of_a_known_app() {
    let streams = dump();
    let holders: Vec<&str> = mic_holders(&streams, 1, &[]).iter().map(|a| a.id).collect();
    // Zoom records. The sink recorder, ironpet (by its pid and by name) and the suspended Firefox stream do not count.
    assert_eq!(holders, ["zoom"]);
    assert!(mic_holders(&streams, 4101, &[]).is_empty(), "this app's own process is never a call");
}

#[test]
fn the_users_ignore_list_hides_an_app() {
    let streams = dump();
    assert!(mic_holders(&streams, 1, &["ZOO".to_string()]).is_empty());
    assert_eq!(mic_holders(&streams, 1, &["".to_string()]).len(), 1, "an empty entry matches nothing");
}

#[test]
fn an_apps_output_streams_come_running_first() {
    let streams = dump();
    let chrome = call_apps::app_by_id("chrome").unwrap();
    let serials: Vec<u64> = output_streams(&streams, chrome).iter().map(|s| s.serial).collect();
    assert_eq!(serials, [8002, 8001]);
    let slack = call_apps::app_by_id("slack").unwrap();
    assert!(output_streams(&streams, slack).is_empty(), "an app with no stream has nothing to record");
}

#[test]
fn programs_reduce_to_one_name() {
    assert_eq!(call_apps::program_name(r"C:\Program Files\Zoom\bin\Zoom.exe"), "zoom");
    assert_eq!(call_apps::program_name("/opt/google/chrome/chrome"), "chrome");
    assert_eq!(call_apps::program_of_consent_key("C:#Program Files#Zoom#bin#Zoom.exe"), "zoom");
    assert_eq!(call_apps::program_of_consent_key("MSTeams_8wekyb3d8bbwe"), "msteams");
    assert_eq!(call_apps::app_for_program("MSTeams_8wekyb3d8bbwe", &[]).map(|a| a.id), None, "a raw key is reduced first");
    assert_eq!(call_apps::app_for_program(&call_apps::program_of_consent_key("MSTeams_8wekyb3d8bbwe"), &[]).map(|a| a.id), Some("teams"));
    assert_eq!(call_apps::app_for_program("ms-teams.exe", &[]).map(|a| a.id), Some("teams"));
    assert_eq!(call_apps::app_for_program("msedge.exe", &[]).map(|a| a.id), Some("edge"));
    assert_eq!(call_apps::app_for_program("IronPet.exe", &[]), None);
    assert_eq!(call_apps::app_for_program("notepad.exe", &[]), None);
}

#[test]
fn the_picker_starts_on_a_meeting_app_then_the_remembered_choice_then_a_browser() {
    let apps = apps_with_streams(&dump());
    assert_eq!(apps.iter().map(|a| a.id).collect::<Vec<_>>(), ["zoom", "chrome", "firefox"]);
    assert_eq!(call_apps::preselect(&apps, "chrome"), Preselected::App(call_apps::app_by_id("zoom").unwrap()));
    assert_eq!(call_apps::preselect(&apps, "room"), Preselected::Room);
    let browsers = [call_apps::app_by_id("firefox").unwrap(), call_apps::app_by_id("chrome").unwrap()];
    assert_eq!(call_apps::preselect(&browsers, "chrome"), Preselected::App(browsers[1]));
    assert_eq!(call_apps::preselect(&browsers, "gone"), Preselected::App(call_apps::app_by_id("chrome").unwrap()));
    assert_eq!(call_apps::preselect(&[], "gone"), Preselected::AllSystemAudio);
    assert_eq!(call_apps::preselect(&[], "all"), Preselected::AllSystemAudio);
}

#[test]
fn text_that_is_not_a_pw_dump_is_an_error() {
    assert!(parse_pw_dump("").is_err());
    assert!(parse_pw_dump("{}").is_err());
    assert_eq!(parse_pw_dump("[]").unwrap().len(), 0);
}
