//! The decisions of `desktop_type` that do not touch the system, so both sources share them and a test can reach them: whether a write
//! that was accepted counts as done, and how typed text goes out as key events in runs that stop when the call is told to stop or the
//! front window changes.

use super::keys::utf16_chunks;
use super::source::{Cancel, SourceError};

/// The units of typed text in one run of key events.
pub const RUN_UNITS: usize = 16;

/// Whether a write that the system accepted (the caret text, or the whole value) means the text is in, so no other way is tried.
///
/// - A password field cannot be read back, so an accepted write counts.
/// - A value that now holds the text and differs from before landed.
/// - A value that cannot be read back is not proof that the write failed, so it counts. Writing the same text again as key events would
///   type it twice.
/// - A value that was the same before and after, and already held the text, is not proof either. The text may have been there before.
pub fn write_took_effect(secure: bool, before: &Option<String>, after: &Option<String>, text: &str) -> bool {
    if secure {
        return true;
    }
    match after {
        None => true,
        Some(after) => {
            let changed = before.as_ref() != Some(after);
            (after.contains(text) && changed) || (!changed && before.as_ref().is_some_and(|b| b.contains(text)))
        }
    }
}

/// Whether, after text went in as key events, the whole value should be set to the old text plus the new one. Only when the value can be
/// read, did not change to hold the text, and did not hold the text before.
pub fn append_is_needed(secure: bool, before: &Option<String>, after: &Option<String>, text: &str) -> bool {
    if secure {
        return false;
    }
    let Some(after) = after else { return false };
    let landed = after.contains(text) && before.as_ref() != Some(after);
    !landed && !before.as_ref().is_some_and(|b| b.contains(text))
}

/// Sends `text` in runs of `RUN_UNITS` UTF-16 units. Before each run it checks `cancel`, then calls `guard`, which fails when the program in
/// front is not one the text may go to any more (ironpet itself, a program running as administrator, another app). It calls `send` for the
/// run only when both pass, and stops at the first failure with the rest unsent. Returns how many units went out.
pub fn send_in_runs(
    text: &str,
    cancel: &Cancel,
    mut guard: impl FnMut() -> Result<(), SourceError>,
    mut send: impl FnMut(&[u16]) -> Result<(), SourceError>,
) -> Result<usize, SourceError> {
    let mut sent = 0;
    for run in utf16_chunks(text, RUN_UNITS) {
        cancel.check()?;
        guard()?;
        send(&run)?;
        sent += run.len();
    }
    Ok(sent)
}

/// Presses and releases a mouse button `count` times. `cancel` is checked before each button-down and never between a down and its up:
/// a down that was sent is always followed by its up, which is tried once more when it fails. Returns the clicks that were made. A stop
/// before a later click is `Cancelled`, with the earlier clicks complete.
pub fn click_sequence(
    count: u8,
    cancel: &Cancel,
    mut down: impl FnMut() -> Result<(), SourceError>,
    mut up: impl FnMut() -> Result<(), SourceError>,
) -> Result<u8, SourceError> {
    let mut made = 0;
    for _ in 0..count {
        cancel.check()?;
        down()?;
        if up().is_err() {
            up()?;
        }
        made += 1;
    }
    Ok(made)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn some(s: &str) -> Option<String> {
        Some(s.to_string())
    }

    #[test]
    fn a_write_that_cannot_be_read_back_counts_and_is_not_repeated_as_key_events() {
        assert!(write_took_effect(false, &some("old"), &None, "new"));
        assert!(write_took_effect(true, &None, &None, "new"));
        assert!(!append_is_needed(false, &some("old"), &None, "new"));
        assert!(!append_is_needed(true, &None, &None, "new"));
    }

    #[test]
    fn a_value_that_already_held_the_text_and_did_not_change_sends_nothing_more() {
        assert!(write_took_effect(false, &some("buy new eggs"), &some("buy new eggs"), "new"));
        assert!(!append_is_needed(false, &some("buy new eggs"), &some("buy new eggs"), "new"));
    }

    #[test]
    fn a_value_that_changed_to_hold_the_text_landed_and_one_that_did_not_is_tried_again() {
        assert!(write_took_effect(false, &some("a"), &some("anew"), "new"));
        assert!(!write_took_effect(false, &some("a"), &some("a"), "new"));
        assert!(!write_took_effect(false, &some("a"), &some("b"), "new"));
        assert!(append_is_needed(false, &some("a"), &some("a"), "new"));
        assert!(!append_is_needed(false, &some("a"), &some("anew"), "new"));
    }

    #[test]
    fn typing_goes_out_in_runs_and_stops_when_the_guard_fails_partway() {
        let text = "x".repeat(40);
        for failure in [SourceError::OwnWindow, SourceError::Elevated, SourceError::NotInFront] {
            let mut checks = 0;
            let mut runs = Vec::new();
            let result = send_in_runs(
                &text,
                &Cancel::new(),
                || {
                    checks += 1;
                    // The front window changes before the second run.
                    if checks == 2 {
                        Err(failure.clone())
                    } else {
                        Ok(())
                    }
                },
                |run| {
                    runs.push(run.len());
                    Ok(())
                },
            );
            assert_eq!(result, Err(failure));
            assert_eq!(runs, vec![16], "the second and third runs never went out");
        }
    }

    #[test]
    fn typing_stops_between_runs_when_the_call_is_told_to_stop() {
        let text = "x".repeat(40);
        let cancel = Cancel::new();
        let mut runs = 0;
        let result = send_in_runs(&text, &cancel, || Ok(()), |_| {
            runs += 1;
            if runs == 1 {
                cancel.stop("Desktop control turned off");
            }
            Ok(())
        });
        assert_eq!(result, Err(SourceError::Cancelled));
        assert_eq!(runs, 1);
        assert_eq!(cancel.reason(), "Desktop control turned off");
        // Already stopped: not one run goes out.
        let mut any = false;
        assert_eq!(send_in_runs(&text, &cancel, || Ok(()), |_| { any = true; Ok(()) }), Err(SourceError::Cancelled));
        assert!(!any);
    }

    #[test]
    fn a_surrogate_pair_is_never_split_between_runs() {
        let text = format!("{}{}", "a".repeat(15), "\u{1F600}".repeat(3));
        let mut seen = Vec::new();
        send_in_runs(&text, &Cancel::new(), || Ok(()), |run| {
            seen.push(String::from_utf16(run).expect("a run decodes alone"));
            Ok(())
        })
        .unwrap();
        assert_eq!(seen.concat(), text);
    }

    #[test]
    fn a_button_down_is_always_followed_by_its_up_even_when_the_call_is_stopped_between_them() {
        let cancel = Cancel::new();
        let log = std::cell::RefCell::new(Vec::new());
        let result = click_sequence(
            2,
            &cancel,
            || {
                log.borrow_mut().push("down");
                // The call is told to stop right after the button went down.
                cancel.stop("timed out");
                Ok(())
            },
            || {
                log.borrow_mut().push("up");
                Ok(())
            },
        );
        // The first click finished, the second never started.
        assert_eq!(result, Err(SourceError::Cancelled));
        assert_eq!(*log.borrow(), vec!["down", "up"]);
    }

    #[test]
    fn a_button_up_that_fails_is_tried_once_more_and_a_stopped_call_sends_no_down() {
        let mut attempts = 0;
        let mut downs = 0;
        let made = click_sequence(1, &Cancel::new(), || { downs += 1; Ok(()) }, || {
            attempts += 1;
            if attempts == 1 { Err(SourceError::failed("no event")) } else { Ok(()) }
        });
        assert_eq!(made, Ok(1));
        assert_eq!((downs, attempts), (1, 2));
        let stopped = Cancel::new();
        stopped.stop("Desktop control turned off");
        let mut sent = false;
        assert_eq!(click_sequence(1, &stopped, || { sent = true; Ok(()) }, || Ok(())), Err(SourceError::Cancelled));
        assert!(!sent);
    }
}
