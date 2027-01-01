//! The tricks the Actions view lists, in the Mac's order. Each button asks the host to run the trick by name
//! (`POST /v1/pet/tricks/:name`). No GUI code.

use crate::atlas::AtlasRow;

/// The icon of each trick the Mac knows, by the name the host uses, in the Mac's order (`PetTrick.allCases`). The Actions view lists
/// the host's own `tricks` and draws these icons. The tray menu still lists this table.
pub const TRICKS: [(&str, &str); 11] = [
    ("Wave", "icons/trick-wave.svg"),
    ("Jump", "icons/trick-jump.svg"),
    ("Dance", "icons/trick-dance.svg"),
    ("Zoomies", "icons/trick-zoomies.svg"),
    ("Stretch", "icons/trick-stretch.svg"),
    ("Drink water", "icons/trick-drink.svg"),
    ("Write some code", "icons/trick-code.svg"),
    ("Look curious", "icons/trick-curious.svg"),
    ("Sulk", "icons/trick-sulk.svg"),
    ("Take a nap", "icons/trick-nap.svg"),
    ("Say something", "icons/trick-speak.svg"),
];

/// The icon of a trick name this app has no icon for.
pub const FALLBACK_ICON: &str = "icons/sparkle.svg";

/// The Actions grid for the tricks a host lists: each name with its icon, in the host's order. A name with no icon here gets the
/// fallback. A host that lists none gives none.
pub fn entries(host_tricks: &[String]) -> Vec<(String, &'static str)> {
    host_tricks
        .iter()
        .map(|name| (name.clone(), TRICKS.iter().find(|(known, _)| known == name).map_or(FALLBACK_ICON, |(_, icon)| icon)))
        .collect()
}

/// What the Actions view says when the host lists no tricks (an older server).
pub const NO_TRICKS: &str = "This computer's pet knows no tricks yet";

/// One stretch of a trick: the sprite row the pet plays and for how long.
#[derive(Debug, Clone, PartialEq)]
pub struct Step {
    pub row: AtlasRow,
    pub seconds: f64,
}

/// What a trick plays: the rows of the Mac's `PetController.perform`, each for the Mac's `nudge` time, then the pet goes back to its mood.
/// A mood shows the row of `PetMood.row`: listening is waving, done is jumping, needs input is waiting, and sleeping is the idle row.
/// Zoomies run across the screen on the Mac. Here the pet runs on the spot (right, left, right, left) and then jumps for 2 s, as the
/// Mac ends them. Say something also shows a saying on the Mac, which this app leaves out. None for a name the Mac does not know.
pub fn steps(name: &str) -> Option<Vec<Step>> {
    let each = |rows: Vec<AtlasRow>, seconds: f64| rows.into_iter().map(|row| Step { row, seconds }).collect::<Vec<_>>();
    Some(match name {
        "Wave" => each(vec![AtlasRow::waving()], 2.0),
        "Jump" => each(vec![AtlasRow::jumping()], 2.5),
        "Dance" => each(
            vec![AtlasRow::jumping(), AtlasRow::waving(), AtlasRow::jumping(), AtlasRow::stretching(), AtlasRow::jumping()],
            1.4,
        ),
        "Zoomies" => {
            let mut run = each(vec![AtlasRow::run_right(), AtlasRow::run_left(), AtlasRow::run_right(), AtlasRow::run_left()], 0.9);
            run.push(Step { row: AtlasRow::jumping(), seconds: 2.0 });
            run
        }
        "Stretch" => each(vec![AtlasRow::stretching()], 4.0),
        "Drink water" => each(vec![AtlasRow::drinking()], 3.5),
        "Write some code" => each(vec![AtlasRow::running()], 5.0),
        "Look curious" => each(vec![AtlasRow::waiting()], 4.0),
        "Sulk" => each(vec![AtlasRow::failed()], 4.0),
        "Take a nap" => each(vec![AtlasRow::idle()], 6.0),
        "Say something" => each(vec![AtlasRow::waving()], 2.0),
        _ => return None,
    })
}

/// The step that plays `elapsed` seconds into a trick, with the seconds since that step began. None once the trick is over.
pub fn step_at(steps: &[Step], elapsed: f64) -> Option<(&Step, f64)> {
    let mut start = 0.0;
    for step in steps {
        if elapsed < start + step.seconds {
            return Some((step, elapsed - start));
        }
        start += step.seconds;
    }
    None
}

/// An event older than this does not play: the app was away when it happened (a replay on reconnect, a sleeping computer).
pub const STALE_AFTER_SECONDS: i64 = 10;

/// True when a `pet.trick` event happened at most `STALE_AFTER_SECONDS` before `now` (Unix seconds). An event with no readable time
/// plays: the server never replays one, so the time only guards against a late delivery.
pub fn is_fresh(at: Option<&str>, now: i64) -> bool {
    let Some(at) = at else { return true };
    match chrono::DateTime::parse_from_rfc3339(at) {
        Ok(time) => now - time.timestamp() <= STALE_AFTER_SECONDS,
        Err(_) => true,
    }
}

/// The trick a bus event asks this app to play, or none. This app shows agent 1's pet only, so an event for another pet, a stale one,
/// or one with no name does not play.
pub fn event_trick(kind: &str, id: Option<&str>, agent_id: Option<&str>, at: Option<&str>, now: i64) -> Option<String> {
    (kind == "pet.trick" && agent_id.is_none() && is_fresh(at, now)).then_some(id).flatten().map(str::to_string)
}

/// What the Actions view says when the host refuses a trick. A host with no pet window answers 409 `no_pet_shown` when no desktop
/// app shows the pet.
pub fn error_text(error: &crate::client::ClientError) -> String {
    match error {
        crate::client::ClientError::Api { code, .. } if code == "no_pet_shown" => NO_PET_SHOWN.to_string(),
        other => other.to_string(),
    }
}

pub const NO_PET_SHOWN: &str = "No pet is showing. Turn on Show pet in Settings > General.";

/// The line above the grid.
pub fn prompt(pet_name: &str) -> String {
    format!("Make {pet_name} do something")
}

#[cfg(test)]
mod tests {
    use super::*;

    const MAC_TRICKS: [&str; 11] =
        ["Wave", "Jump", "Dance", "Zoomies", "Stretch", "Drink water", "Write some code", "Look curious", "Sulk", "Take a nap", "Say something"];

    #[test]
    fn the_icon_table_covers_the_macs_eleven_tricks() {
        let names: Vec<_> = TRICKS.iter().map(|t| t.0).collect();
        assert_eq!(names, MAC_TRICKS);
        assert!(TRICKS.iter().all(|(_, icon)| *icon != FALLBACK_ICON));
    }

    #[test]
    fn the_grid_follows_the_hosts_list_in_its_order_with_a_fallback_icon() {
        let host: Vec<String> = ["Sulk", "Moonwalk", "Wave"].iter().map(|s| s.to_string()).collect();
        assert_eq!(
            entries(&host),
            [("Sulk".to_string(), "icons/trick-sulk.svg"), ("Moonwalk".to_string(), FALLBACK_ICON), ("Wave".to_string(), "icons/trick-wave.svg")]
        );
        assert!(entries(&[]).is_empty());
        let all: Vec<String> = MAC_TRICKS.iter().map(|s| s.to_string()).collect();
        assert_eq!(entries(&all).len(), 11);
    }

    fn rows(name: &str) -> Vec<(u32, f64)> {
        steps(name).unwrap().iter().map(|s| (s.row.index, s.seconds)).collect()
    }

    #[test]
    fn every_trick_plays_the_rows_and_times_of_the_macs_perform() {
        // PetController.perform: wave listening 2 s, jump done 2.5 s, dance done listening done stretching done 1.4 s each,
        // stretch 4, drink 3.5, code working 5, ask needsInput 4, sulk failed 4, nap sleeping 6, speak listening 2.
        assert_eq!(rows("Wave"), [(3, 2.0)]);
        assert_eq!(rows("Jump"), [(4, 2.5)]);
        assert_eq!(rows("Dance"), [(4, 1.4), (3, 1.4), (4, 1.4), (12, 1.4), (4, 1.4)]);
        assert_eq!(rows("Stretch"), [(12, 4.0)]);
        assert_eq!(rows("Drink water"), [(11, 3.5)]);
        assert_eq!(rows("Write some code"), [(7, 5.0)]);
        assert_eq!(rows("Look curious"), [(6, 4.0)]);
        assert_eq!(rows("Sulk"), [(5, 4.0)]);
        assert_eq!(rows("Take a nap"), [(0, 6.0)]);
        assert_eq!(rows("Say something"), [(3, 2.0)]);
    }

    #[test]
    fn the_zoomies_run_on_the_spot_and_end_with_a_jump() {
        let rows = rows("Zoomies");
        assert_eq!(rows.iter().map(|r| r.0).collect::<Vec<_>>(), [1, 2, 1, 2, 4]);
        assert_eq!(rows.last().unwrap().1, 2.0);
    }

    #[test]
    fn every_listed_trick_has_steps_and_an_unknown_one_has_none() {
        for (name, _) in TRICKS {
            assert!(steps(name).is_some(), "{name}");
        }
        assert!(steps("Moonwalk").is_none());
    }

    #[test]
    fn a_trick_moves_through_its_steps_and_then_ends() {
        let dance = steps("Dance").unwrap();
        assert_eq!(step_at(&dance, 0.0).unwrap().0.row.index, 4);
        let (step, into) = step_at(&dance, 1.5).unwrap();
        assert_eq!(step.row.index, 3);
        assert!((into - 0.1).abs() < 1e-9);
        assert_eq!(step_at(&dance, 6.9).unwrap().0.row.index, 4);
        assert!(step_at(&dance, 7.0).is_none(), "five steps of 1.4 s end at 7 s");
    }

    #[test]
    fn an_event_older_than_ten_seconds_does_not_play() {
        let now = chrono::DateTime::parse_from_rfc3339("2026-12-31T10:00:30Z").unwrap().timestamp();
        assert!(is_fresh(Some("2026-12-31T10:00:25Z"), now));
        assert!(is_fresh(Some("2026-12-31T10:00:20Z"), now), "exactly ten seconds old still plays");
        assert!(!is_fresh(Some("2026-12-31T10:00:19Z"), now));
        assert!(is_fresh(None, now));
        assert!(is_fresh(Some("yesterday"), now));
    }

    #[test]
    fn only_a_fresh_trick_for_this_pet_plays() {
        let now = chrono::DateTime::parse_from_rfc3339("2026-12-31T10:00:05Z").unwrap().timestamp();
        let at = Some("2026-12-31T10:00:00Z");
        assert_eq!(event_trick("pet.trick", Some("Dance"), None, at, now).as_deref(), Some("Dance"));
        assert_eq!(event_trick("pet.trick", Some("Dance"), Some("agent_2"), at, now), None, "another pet");
        assert_eq!(event_trick("pet.mood", Some("done"), None, at, now), None, "not a trick");
        assert_eq!(event_trick("pet.trick", None, None, at, now), None);
        assert_eq!(event_trick("pet.trick", Some("Dance"), None, at, now + 60), None, "a minute old");
    }

    #[test]
    fn a_host_with_no_pet_shown_gets_its_own_notice() {
        use crate::client::ClientError;
        let refused = ClientError::Api { status: 409, code: "no_pet_shown".into(), message: "x".into(), retry_after: None };
        assert_eq!(error_text(&refused), "No pet is showing. Turn on Show pet in Settings > General.");
        let missing = ClientError::Api { status: 404, code: "not_found".into(), message: "the pet does not know".into(), retry_after: None };
        assert_ne!(error_text(&missing), NO_PET_SHOWN);
        assert_eq!(error_text(&missing), missing.to_string());
    }

    #[test]
    fn the_prompt_names_the_pet() {
        assert_eq!(prompt("Ghost"), "Make Ghost do something");
    }
}
