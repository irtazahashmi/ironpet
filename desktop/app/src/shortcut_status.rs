//! What the shortcut registration found, for Settings to show. The registration runs on another thread and Windows and macOS never set
//! it, so this is one shared record that the Settings screen reads when it draws.

use std::collections::HashMap;
use std::sync::Mutex;

use ironpet_shell_core::shortcut_backend::{self, Backend};
use ironpet_shell_core::shortcuts::Shortcut;

#[derive(Default)]
struct Status {
    /// `None` until the registration has an answer, and always on Windows and macOS.
    backend: Option<Backend>,
    /// The shortcuts asked for, by portal id.
    requested: Vec<&'static str>,
    /// The trigger the portal bound for each, as text.
    bound: HashMap<&'static str, String>,
    /// The shortcuts the grab backend could not register because another app holds the combination, by portal id.
    failed: Vec<&'static str>,
}

static STATUS: Mutex<Option<Status>> = Mutex::new(None);

fn with<T>(f: impl FnOnce(&mut Status) -> T) -> T {
    let mut guard = STATUS.lock().unwrap_or_else(|e| e.into_inner());
    f(guard.get_or_insert_with(Status::default))
}

/// Records the outcome of a registration in one step: the backend, which shortcuts were asked for, and the trigger the portal bound
/// for each (empty for the X11 grab).
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn set(backend: Backend, requested: Vec<&'static str>, bound: HashMap<&'static str, String>) {
    with(|s| {
        s.backend = Some(backend);
        s.requested = requested;
        s.bound = bound;
    });
}

/// Records which shortcuts the grab backend could not register, by portal id. Each registration replaces the earlier list, so a
/// combination that registers now loses its note.
pub fn set_failed(failed: Vec<&'static str>) {
    with(|s| s.failed = failed);
}

/// The line to show next to a shortcut that has no registration on this desktop.
pub fn note(shortcut: Shortcut) -> Option<&'static str> {
    let id = shortcut_backend::portal_id(shortcut);
    with(|s| {
        if s.failed.contains(&id) {
            return Some(shortcut_backend::IN_USE_NOTE);
        }
        let backend = s.backend?;
        if backend == Backend::Portal && !s.requested.contains(&id) {
            // Off, so nothing was asked for.
            return None;
        }
        shortcut_backend::unavailable_note(backend, s.bound.contains_key(id))
    })
}

/// The trigger the portal bound for a shortcut, which can differ from the one typed in Settings.
pub fn bound_text(shortcut: Shortcut) -> Option<String> {
    let id = shortcut_backend::portal_id(shortcut);
    with(|s| s.bound.get(id).cloned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_shortcut_without_a_registration_shows_the_note_and_a_bound_one_shows_its_trigger() {
        // One test, because the record is shared by the whole process.
        set(Backend::Unavailable, vec![], HashMap::new());
        assert_eq!(note(Shortcut::OpenChat), Some(shortcut_backend::UNAVAILABLE_NOTE));

        let mut bound = HashMap::new();
        bound.insert("chat", "Ctrl+Alt+Space".to_string());
        bound.insert("dictation", "Ctrl+Shift+D".to_string());
        set(Backend::Portal, vec!["chat", "voice"], bound);
        assert_eq!(note(Shortcut::OpenChat), None);
        assert_eq!(bound_text(Shortcut::OpenChat).as_deref(), Some("Ctrl+Alt+Space"));
        // The desktop bound another trigger than the one typed, and the row shows it.
        assert_eq!(bound_text(Shortcut::Dictation).as_deref(), Some("Ctrl+Shift+D"));
        assert_eq!(note(Shortcut::Dictation), None);
        // Asked for and refused by the portal.
        assert_eq!(note(Shortcut::Voice), Some(shortcut_backend::UNAVAILABLE_NOTE));
        // Never asked for, because it is off.
        assert_eq!(note(Shortcut::Meeting), None);

        set(Backend::X11Grab, vec![], HashMap::new());
        assert_eq!(note(Shortcut::Voice), None);

        // The grab could not register two combinations. Windows and macOS have no backend, and the note shows there too.
        set_failed(vec!["voice", "capture-window"]);
        assert_eq!(note(Shortcut::Voice), Some(shortcut_backend::IN_USE_NOTE));
        assert_eq!(note(Shortcut::Dictation), None);
        // Setting the backend again keeps the failures of the registration it belongs to.
        set(Backend::X11Grab, vec![], HashMap::new());
        assert_eq!(note(Shortcut::Voice), Some(shortcut_backend::IN_USE_NOTE));
        // A new registration that worked clears them.
        set_failed(Vec::new());
        assert_eq!(note(Shortcut::Voice), None);
        assert_eq!(shortcut_backend::IN_USE_NOTE, "In use by another app; pick another.");
    }
}
