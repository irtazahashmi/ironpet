//! The Teams and Meet parsers against window structures saved from real calls on a Mac, with invented names. The fixtures are the Mac's
//! (`Tests/IronPetKitTests/TeamsFixtures.swift`, `MeetFixtures.swift`) as text, one attribute per field. UI Automation and AT-SPI hand
//! the parsers the same shapes, so these tests stand for both. No real call and no real name is in them.

use ironpet_shell_core::call_roster::{CallFrame, CallNode, CallRoster, CallVoiceNaming, SpeakerTimeline};
use ironpet_shell_core::meet_roster::{self, classes};
use ironpet_shell_core::teams_roster;

mod common;
use common::{fixture, windows};

fn teams(dump: &str) -> Option<CallRoster> {
    teams_roster::parse(&windows(dump))
}

fn meet(dump: &str) -> Option<CallRoster> {
    meet_roster::parse(&windows(dump))
}

fn names(roster: &CallRoster) -> Vec<&str> {
    let mut names: Vec<&str> = roster.tiles.iter().map(|t| t.name.as_str()).collect();
    names.sort();
    names
}

// Teams

#[test]
fn teams_gallery_names_the_marked_tile() {
    let roster = teams(&fixture("teams_gallery_tomas")).unwrap();
    assert_eq!(roster.local_name.as_deref(), Some("Mara Lindqvist"));
    assert_eq!(names(&roster), ["Ines Duarte", "Mara Lindqvist", "Tomas Berg"]);
    assert_eq!(roster.active_speaker().as_deref(), Some("Tomas Berg"));
    assert_eq!(teams(&fixture("teams_gallery_ines")).unwrap().active_speaker().as_deref(), Some("Ines Duarte"));
}

#[test]
fn teams_gallery_with_nobody_marked_names_no_one() {
    assert_eq!(teams(&fixture("teams_gallery_nobody")).unwrap().active_speaker(), None);
}

#[test]
fn teams_speaker_view_names_the_marked_tile() {
    assert_eq!(teams(&fixture("teams_speaker_tomas")).unwrap().active_speaker().as_deref(), Some("Tomas Berg"));
    assert_eq!(teams(&fixture("teams_speaker_ines")).unwrap().active_speaker().as_deref(), Some("Ines Duarte"));
}

#[test]
fn teams_two_person_call_takes_the_users_name_from_the_self_view() {
    let roster = teams(&fixture("teams_two_person_tomas")).unwrap();
    assert_eq!(roster.local_name.as_deref(), Some("Mara Lindqvist"));
    assert_eq!(roster.active_speaker().as_deref(), Some("Tomas Berg"));
    assert_eq!(teams(&fixture("teams_two_person_nobody")).unwrap().active_speaker(), None);
}

#[test]
fn teams_two_different_people_marked_name_no_one() {
    assert_eq!(teams(&fixture("teams_speaker_two_marked")).unwrap().active_speaker(), None);
}

#[test]
fn teams_the_users_own_marked_tile_names_no_one() {
    let dump = fixture("teams_gallery_tomas").replace("Tomas Berg (Guest), Context menu", "Mara Lindqvist, Context menu");
    assert_eq!(teams(&dump).unwrap().active_speaker(), None);
}

#[test]
fn teams_names_are_compared_exactly() {
    let dump = fixture("teams_gallery_tomas").replace("Tomas Berg (Guest), Context menu", "Tomás Berg (Guest), Context menu");
    assert_eq!(teams(&dump).unwrap().active_speaker().as_deref(), Some("Tomás Berg"));
}

#[test]
fn teams_each_tile_keeps_its_rectangle() {
    let roster = teams(&fixture("teams_gallery_tomas")).unwrap();
    let tile = roster.tiles.iter().find(|t| t.name == "Ines Duarte").unwrap();
    assert_eq!(tile.frame, CallFrame { x: 1480.0, y: 308.0, width: 659.0, height: 371.0 });
    assert_eq!(roster.window_frame, Some(CallFrame { x: 819.0, y: 51.0, width: 1803.0, height: 1127.0 }));
}

#[test]
fn teams_title_gives_the_name_without_labels_or_states() {
    let name = |t| teams_roster::name_from_title(t);
    assert_eq!(name("Ines Duarte (Guest), video is on, Context menu is available").as_deref(), Some("Ines Duarte"));
    assert_eq!(name("Ines Duarte, muted, Context menu is available").as_deref(), Some("Ines Duarte"));
    assert_eq!(name("Lindqvist, Mara (Guest), muted, video is on, Context menu is available").as_deref(), Some("Lindqvist, Mara"));
    assert_eq!(name("Meeting info"), None);
    assert_eq!(name(" (Guest), Context menu is available"), None);
}

#[test]
fn teams_only_tile_titles_are_kept() {
    assert!(teams_roster::is_tile_title("Ines Duarte, Context menu is available"));
    assert!(teams_roster::is_tile_title("Myself video, Mara Lindqvist, Unmuted, Has context menu"));
    assert!(!teams_roster::is_tile_title("Meeting info"));
}

#[test]
fn teams_name_label_is_used_only_when_the_title_gives_no_name() {
    let dump = fixture("teams_gallery_tomas").replace("Title=Tomas Berg (Guest), Context menu is available", "Title=(Guest), Context menu is available");
    assert_eq!(teams(&dump).unwrap().active_speaker().as_deref(), Some("Tomas Berg"));
}

#[test]
fn teams_a_renamed_class_names_no_one() {
    let dump = fixture("teams_gallery_tomas").replace("vdi-frame-occlusion", "vdi-frame-renamed");
    assert_eq!(teams(&dump).unwrap().active_speaker(), None);
}

#[test]
fn teams_a_tile_with_no_readable_name_makes_the_read_none() {
    let dump = fixture("teams_gallery_tomas")
        .replace("Title=Tomas Berg (Guest), Context menu is available", "Title=(Guest), Context menu is available")
        .replace("Value=Tomas Berg (Guest)", "Value=");
    assert!(teams(&dump).is_none());
}

#[test]
fn teams_a_window_without_the_users_tile_is_not_a_roster() {
    assert!(teams(&fixture("teams_gallery_tomas").replace("Myself video, ", "Somebody video, ")).is_none());
    assert!(teams_roster::parse(&[]).is_none());
}

#[test]
fn teams_an_unreadable_user_tile_makes_the_read_none() {
    assert!(teams(&fixture("teams_gallery_tomas").replace(", Unmuted, Has context menu", ", Has context menu")).is_none());
}

#[test]
fn teams_two_names_for_the_user_make_the_read_none() {
    let dump = fixture("teams_gallery_tomas").replace(
        "Title=Ines Duarte (Guest), video is on, Context menu is available",
        "Title=Myself video, Ines Duarte, Unmuted, Has context menu",
    );
    assert!(teams(&dump).is_none());
}

// Meet

#[test]
fn meet_grid_names_the_marked_tile() {
    let roster = meet(&fixture("meet_grid_ines_marked")).unwrap();
    assert_eq!(roster.local_name.as_deref(), Some("Mara Lindqvist"));
    assert_eq!(names(&roster), ["Ines Duarte", "Mara Lindqvist", "Tomas Berg"]);
    assert_eq!(roster.active_speaker().as_deref(), Some("Ines Duarte"));
    assert_eq!(meet(&fixture("meet_grid_tomas_marked")).unwrap().active_speaker().as_deref(), Some("Tomas Berg"));
}

#[test]
fn meet_names_come_from_the_label_when_no_tile_has_a_button() {
    assert_eq!(meet(&fixture("meet_grid_labels_only")).unwrap().active_speaker().as_deref(), Some("Ines Duarte"));
}

#[test]
fn meet_one_remote_person_with_a_floating_tile_of_the_user() {
    let roster = meet(&fixture("meet_one_remote_marked")).unwrap();
    assert_eq!(roster.local_name.as_deref(), Some("Mara Lindqvist"));
    assert_eq!(names(&roster), ["Ines Duarte"]);
    assert_eq!(roster.active_speaker().as_deref(), Some("Ines Duarte"));
}

#[test]
fn meet_the_users_own_marked_tile_names_no_one() {
    let grid = meet(&fixture("meet_grid_local_marked")).unwrap();
    assert_eq!(grid.local_name.as_deref(), Some("Mara Lindqvist"));
    assert_eq!(grid.active_speaker(), None);
    assert_eq!(meet(&fixture("meet_one_remote_local_marked")).unwrap().active_speaker(), None);
}

#[test]
fn meet_a_floating_tile_with_an_avatar_is_the_users_too() {
    let roster = meet(&fixture("meet_floating_without_camera")).unwrap();
    assert_eq!(roster.local_name.as_deref(), Some("Mara Lindqvist"));
    assert_eq!(roster.active_speaker(), None);
}

#[test]
fn meet_names_are_compared_exactly() {
    let dump = fixture("meet_grid_labels_only").replace("Value=Ines Duarte", "Value=Inés Duarte");
    assert_eq!(meet(&dump).unwrap().active_speaker().as_deref(), Some("Inés Duarte"));
}

#[test]
fn meet_each_tile_keeps_its_rectangle() {
    let roster = meet(&fixture("meet_grid_ines_marked")).unwrap();
    let tile = roster.tiles.iter().find(|t| t.name == "Tomas Berg").unwrap();
    assert_eq!(tile.frame, CallFrame { x: 612.0, y: 249.0, width: 582.0, height: 1036.0 });
    assert_eq!(roster.window_frame, Some(CallFrame { x: 0.0, y: 118.0, width: 3440.0, height: 1322.0 }));
}

#[test]
fn meet_title_gives_the_name_of_a_personal_button() {
    let name = |t| meet_roster::name_from_title(t);
    assert_eq!(name("More options for Ines Duarte").as_deref(), Some("Ines Duarte"));
    assert_eq!(name("Pin Ines Duarte to your main screen").as_deref(), Some("Ines Duarte"));
    assert_eq!(name("Mute Ines Duarte's microphone"), None);
    assert_eq!(name("Reframe"), None);
    assert_eq!(name("More options for "), None);
    assert_eq!(name("Pin  to your main screen"), None);
}

#[test]
fn meet_only_the_call_window_is_read() {
    assert!(meet_roster::is_call_window_title("Meet - abc-defg-hij - Google Chrome"));
    assert!(!meet_roster::is_call_window_title("Meeting notes - Google Docs"));
    assert!(!meet_roster::is_call_window_title("Inbox - Google Chrome"));
}

#[test]
fn meet_the_title_wins_over_the_label() {
    let dump = fixture("meet_grid_ines_marked").replace("Value=Ines Duarte", "Value=Somebody Else");
    assert_eq!(meet(&dump).unwrap().active_speaker().as_deref(), Some("Ines Duarte"));
}

#[test]
fn meet_no_marked_tile_names_no_one() {
    let dump = fixture("meet_grid_ines_marked").replace(classes::SPEAKING, "kssRenamed");
    assert_eq!(meet(&dump).unwrap().active_speaker(), None);
}

#[test]
fn meet_two_marked_tiles_name_no_one() {
    let dump = fixture("meet_grid_ines_marked").replace(
        "DOMClassList=dkjMxf iPFm3e MVbbRb tSl2vc | Position=(612",
        &format!("DOMClassList=dkjMxf {} iPFm3e MVbbRb tSl2vc | Position=(612", classes::SPEAKING),
    );
    assert_eq!(meet(&dump).unwrap().active_speaker(), None);
}

#[test]
fn meet_a_renamed_tile_class_is_not_a_page() {
    assert!(meet(&fixture("meet_grid_ines_marked").replace(classes::TILE, "dkjRenamed")).is_none());
}

#[test]
fn meet_a_tile_with_no_readable_name_makes_the_read_none() {
    assert!(meet(&fixture("meet_grid_labels_only").replace("Value=Tomas Berg", "Value=")).is_none());
}

#[test]
fn meet_a_tile_with_two_texts_makes_the_read_none() {
    let dump = fixture("meet_grid_labels_only").replace(
        "Role=AXStaticText | Position=(628,1249) | Size=47x21 | Value=Tomas Berg",
        "Role=AXStaticText | Value=Tomas Berg\n                              Role=AXStaticText | Value=Presenting",
    );
    assert!(meet(&dump).is_none());
}

#[test]
fn meet_titles_that_name_two_people_make_the_read_none() {
    let dump = fixture("meet_grid_ines_marked").replace("Title=Pin Ines Duarte to your main screen", "Title=Pin Tomas Berg to your main screen");
    assert!(meet(&dump).is_none());
}

#[test]
fn meet_without_the_camera_marker_the_users_tile_is_unknown() {
    assert!(meet(&fixture("meet_grid_ines_marked").replace(classes::SELF_VIEW, "other")).is_none());
}

#[test]
fn meet_two_names_for_the_user_make_the_read_none() {
    assert!(meet(&fixture("meet_one_remote_marked")).is_some());
    let both = fixture("meet_grid_ines_marked").replace(
        "DOMClassList=ZY8hPc iPFm3e | Position=(612",
        &format!("DOMClassList=ZY8hPc iPFm3e {} | Position=(612", classes::SELF_VIEW),
    );
    assert!(meet(&both).is_none());
}

#[test]
fn meet_a_page_without_tiles_or_other_than_meet_is_not_a_roster() {
    assert!(meet_roster::parse(&[]).is_none());
    assert!(meet(&fixture("meet_grid_ines_marked").replace("Title=Meet - abc-defg-hij", "Title=Inbox")).is_none());
    let mut two = windows(&fixture("meet_grid_ines_marked"));
    two.extend(windows(&fixture("meet_grid_tomas_marked")));
    assert!(meet_roster::parse(&two).is_none());
}

#[test]
fn meet_names_from_outside_a_tile_are_never_used() {
    // The People panel repeats every name. A text there must not rename or add a tile.
    let dump = fixture("meet_grid_ines_marked") + "\n  Role=AXGroup | DOMClassList=panel\n    Role=AXStaticText | Value=Extra Person\n";
    assert_eq!(names(&meet(&dump).unwrap()), ["Ines Duarte", "Mara Lindqvist", "Tomas Berg"]);
}

// Timeline and naming of voices

fn timeline(dumps: &[String]) -> SpeakerTimeline {
    let mut line = SpeakerTimeline::new();
    for (index, dump) in dumps.iter().enumerate() {
        let speaker = teams(dump).and_then(|r| r.active_speaker());
        for second in 0..10 {
            line.record((index * 10 + second) as f64, speaker.as_deref());
        }
    }
    line
}

#[test]
fn a_voice_gets_the_name_the_call_window_showed_while_it_spoke() {
    let line = timeline(&[
        fixture("teams_gallery_tomas"),
        fixture("teams_gallery_ines"),
        fixture("teams_speaker_tomas"),
        fixture("teams_speaker_ines"),
    ]);
    assert_eq!(CallVoiceNaming::name(&[(0.0, 9.0), (20.0, 29.0)], &line).as_deref(), Some("Tomas Berg"));
    assert_eq!(CallVoiceNaming::name(&[(10.0, 19.0), (30.0, 39.0)], &line).as_deref(), Some("Ines Duarte"));
}

#[test]
fn a_window_that_names_no_one_leaves_the_voice_unnamed() {
    let line = timeline(&[fixture("teams_gallery_nobody")]);
    assert_eq!(CallVoiceNaming::name(&[(0.0, 9.0)], &line), None);
    let unreadable = timeline(&[fixture("teams_gallery_tomas").replace("Myself video, ", "Somebody video, ")]);
    assert_eq!(CallVoiceNaming::name(&[(0.0, 9.0)], &unreadable), None);
}

#[test]
fn a_name_needs_more_than_half_of_the_voices_time_and_two_seconds() {
    let mut line = SpeakerTimeline::new();
    for t in 0..10 {
        line.record(t as f64, if t < 4 { Some("Tomas Berg") } else { None });
    }
    assert_eq!(CallVoiceNaming::name(&[(0.0, 10.0)], &line), None, "4 of 10 seconds is not more than half");
    assert_eq!(CallVoiceNaming::name(&[(0.0, 4.0)], &line).as_deref(), Some("Tomas Berg"));
    assert_eq!(CallVoiceNaming::name(&[(0.0, 1.0)], &line), None, "one second is too little evidence");
}

#[test]
fn a_sample_lasts_two_seconds_and_a_late_sample_is_dropped() {
    let mut line = SpeakerTimeline::new();
    line.record(0.0, Some("Ines Duarte"));
    line.record(10.0, Some("Ines Duarte"));
    line.record(5.0, Some("Tomas Berg"));
    assert_eq!(line.len(), 2);
    let shown = line.seconds(0.0, 20.0);
    assert_eq!(shown, vec![("Ines Duarte".to_string(), 4.0)]);
    assert_eq!(line.to_wire(), vec![(0.0, "Ines Duarte".to_string()), (10.0, "Ines Duarte".to_string())]);
}

// What the readers keep

use ironpet_shell_core::call_apps::app_by_id;
use ironpet_shell_core::call_window;

#[test]
fn only_names_and_the_classes_the_parsers_use_are_kept() {
    assert!(call_window::keep_title("Ines Duarte (Guest), Context menu is available"));
    assert!(call_window::keep_title("More options for Ines Duarte"));
    assert!(call_window::keep_title("Meet - abc-defg-hij"));
    assert!(!call_window::keep_title("Quarterly numbers - message from Sam"));
    assert_eq!(call_window::keep_classes("fui-Flex vdi-frame-occlusion x1y2z3"), ["vdi-frame-occlusion"]);
    assert!(call_window::keep_classes("a b c").is_empty());
    assert_eq!(call_window::keep_value("StaticText", "Ines Duarte").as_deref(), Some("Ines Duarte"));
    assert_eq!(call_window::keep_value("Group", "Ines Duarte"), None);
    assert_eq!(call_window::keep_value("StaticText", &"x".repeat(121)), None, "a long text is chat, not a name");
}

#[test]
fn zoom_is_not_read_and_teams_and_meet_are() {
    assert!(!call_window::readable(app_by_id("zoom").unwrap()));
    assert!(call_window::readable(app_by_id("teams").unwrap()));
    assert!(call_window::readable(app_by_id("chrome").unwrap()));
    assert!(call_window::roster(app_by_id("zoom").unwrap(), &windows(&fixture("teams_gallery_tomas"))).is_none());
    let teams = call_window::roster(app_by_id("teams").unwrap(), &windows(&fixture("teams_gallery_tomas"))).unwrap();
    assert_eq!(teams.active_speaker().as_deref(), Some("Tomas Berg"));
    // A browser window holds the Meet page somewhere below its top element.
    let mut window = CallNode::new("Window");
    window.children = windows(&fixture("meet_grid_ines_marked"));
    let meet = call_window::roster(app_by_id("chrome").unwrap(), &[window]).unwrap();
    assert_eq!(meet.active_speaker().as_deref(), Some("Ines Duarte"));
}

#[test]
fn the_sampler_records_nobody_when_a_window_cannot_be_read() {
    let mut sampler = call_window::Sampler::new();
    let roster = teams(&fixture("teams_gallery_tomas"));
    sampler.sample(0.0, roster.as_ref());
    sampler.sample(1.0, None);
    sampler.sample(2.0, roster.as_ref());
    assert_eq!(sampler.timeline.len(), 3);
    assert_eq!(sampler.timeline.to_wire(), vec![(0.0, "Tomas Berg".to_string()), (2.0, "Tomas Berg".to_string())]);
}
