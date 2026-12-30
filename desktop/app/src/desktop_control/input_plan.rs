//! What the Windows desktop source sends for a pointer move, a drag, a system key and a context menu, as plain events for an
//! `InputSink`. The Windows sink turns them into `SendInput` calls (`windows/input.rs`). Here nothing touches the system, so the tests
//! run with a fake sink on any computer.
//!
//! Positions are physical pixels of the virtual screen, sent as `MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK` values
//! (`desktop_coords::to_absolute`).

use std::time::Duration;

use ironpet_shell_core::desktop_coords::{self, PxRect};
use ironpet_shell_core::device_tools::desktop::{Cancel, SourceError};

pub const VK_TAB: u16 = 0x09;
pub const VK_MENU: u16 = 0x12;
pub const VK_LWIN: u16 = 0x5B;
pub const VK_S: u16 = 0x53;
pub const VK_VOLUME_MUTE: u16 = 0xAD;
pub const VK_VOLUME_DOWN: u16 = 0xAE;
pub const VK_VOLUME_UP: u16 = 0xAF;
pub const VK_MEDIA_NEXT_TRACK: u16 = 0xB0;
pub const VK_MEDIA_PREV_TRACK: u16 = 0xB1;
pub const VK_MEDIA_PLAY_PAUSE: u16 = 0xB3;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Button {
    Left,
    Right,
}

/// One input event. `MoveTo` carries the absolute values of `desktop_coords::to_absolute`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Event {
    MoveTo { x: i32, y: i32 },
    Down(Button),
    Up(Button),
    Key { vk: u16, up: bool },
}

/// Where events go: `SendInput` on Windows, a recording in a test.
pub trait InputSink {
    /// Sends the events in order, in one call where the system allows, so a key that went down goes up.
    fn send(&mut self, events: &[Event]) -> Result<(), SourceError>;
    /// Waits between steps, so an app sees the pointer arrive before the button goes down.
    fn pause(&mut self, _time: Duration) {}
}

/// The press and release of one key.
fn tap(vk: u16) -> [Event; 2] {
    [Event::Key { vk, up: false }, Event::Key { vk, up: true }]
}

/// Moves the pointer to a physical point of the virtual screen.
pub fn pointer_move(sink: &mut dyn InputSink, screen: PxRect, x: f64, y: f64) -> Result<(), SourceError> {
    let (ax, ay) = desktop_coords::to_absolute(screen, x, y);
    sink.send(&[Event::MoveTo { x: ax, y: ay }])
}

/// The most points of a drag path the sink walks. A longer path is thinned to this many, ends kept.
pub const MAX_DRAG_POINTS: usize = 200;

/// Presses the left button at the first point, moves along the path and lets go at the last. The button always goes up again: a stop in
/// the middle lets go where the pointer is, never leaving the button held.
pub fn drag(sink: &mut dyn InputSink, screen: PxRect, path: &[(f64, f64)], cancel: &Cancel) -> Result<(), SourceError> {
    let [first, _, ..] = path else {
        return Err(SourceError::failed("A drag needs a path of at least two points."));
    };
    cancel.check()?;
    pointer_move(sink, screen, first.0, first.1)?;
    sink.pause(Duration::from_millis(40));
    cancel.check()?;
    sink.send(&[Event::Down(Button::Left)])?;
    let walk = thinned(path);
    let mut result = Ok(());
    for point in &walk[1..] {
        if cancel.is_set() {
            result = Err(SourceError::Cancelled);
            break;
        }
        if let Err(error) = pointer_move(sink, screen, point.0, point.1) {
            result = Err(error);
            break;
        }
        sink.pause(Duration::from_millis(8));
    }
    let up = sink.send(&[Event::Up(Button::Left)]);
    result.and(up)
}

/// `path` with at most `MAX_DRAG_POINTS` points, evenly spaced along the list, first and last kept.
fn thinned(path: &[(f64, f64)]) -> Vec<(f64, f64)> {
    if path.len() <= MAX_DRAG_POINTS {
        return path.to_vec();
    }
    let last = path.len() - 1;
    (0..MAX_DRAG_POINTS).map(|n| path[n * last / (MAX_DRAG_POINTS - 1)]).collect()
}

/// Right-clicks at a physical point: the way to a context menu when the element has no `ShowContextMenu`.
pub fn right_click(sink: &mut dyn InputSink, screen: PxRect, x: f64, y: f64, cancel: &Cancel) -> Result<(), SourceError> {
    cancel.check()?;
    pointer_move(sink, screen, x, y)?;
    sink.pause(Duration::from_millis(40));
    cancel.check()?;
    sink.send(&[Event::Down(Button::Right), Event::Up(Button::Right)])
}

/// The Mac's `system_key` names. Windows does what it has a key for and says plainly what it does not.
pub const SYSTEM_KEYS: &[&str] =
    &["volume_up", "volume_down", "mute", "play_pause", "next_track", "previous_track", "app_switcher", "spotlight", "mission_control"];

/// The most times a volume key repeats, as on the Mac.
pub const MAX_REPEAT: u32 = 16;

/// The events of a system key. `mission_control` is Win+Tab (task view), `spotlight` is Win+S (search), `app_switcher` is Alt+Tab.
/// `count` repeats only the volume keys.
pub fn system_key_events(name: &str, count: u32) -> Result<Vec<Event>, SourceError> {
    let repeat = count.clamp(1, MAX_REPEAT) as usize;
    let chord = |hold: u16, key: u16| vec![Event::Key { vk: hold, up: false }, Event::Key { vk: key, up: false }, Event::Key { vk: key, up: true }, Event::Key { vk: hold, up: true }];
    Ok(match name {
        "volume_up" => (0..repeat).flat_map(|_| tap(VK_VOLUME_UP)).collect(),
        "volume_down" => (0..repeat).flat_map(|_| tap(VK_VOLUME_DOWN)).collect(),
        "mute" => tap(VK_VOLUME_MUTE).to_vec(),
        "play_pause" => tap(VK_MEDIA_PLAY_PAUSE).to_vec(),
        "next_track" => tap(VK_MEDIA_NEXT_TRACK).to_vec(),
        "previous_track" => tap(VK_MEDIA_PREV_TRACK).to_vec(),
        "mission_control" => chord(VK_LWIN, VK_TAB),
        "spotlight" => chord(VK_LWIN, VK_S),
        "app_switcher" => chord(VK_MENU, VK_TAB),
        "brightness_up" | "brightness_down" => {
            return Err(SourceError::failed("Windows has no brightness key. Change the brightness in Settings, System, Display."))
        }
        other => return Err(SourceError::failed(format!("Windows has no system key named {other}. Use one of: {}.", SYSTEM_KEYS.join(", ")))),
    })
}

/// Presses a system key and says what was pressed.
pub fn system_key(sink: &mut dyn InputSink, name: &str, count: u32) -> Result<String, SourceError> {
    let events = system_key_events(name, count)?;
    sink.send(&events)?;
    Ok(format!("pressed {name}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct Fake {
        sent: Vec<Event>,
        calls: usize,
        fail_on_call: Option<usize>,
        stop_after_calls: Option<(usize, std::sync::Arc<Cancel>)>,
    }

    impl InputSink for Fake {
        fn send(&mut self, events: &[Event]) -> Result<(), SourceError> {
            self.calls += 1;
            if let Some((after, cancel)) = &self.stop_after_calls {
                if self.calls == *after {
                    cancel.stop("test");
                }
            }
            if self.fail_on_call == Some(self.calls) {
                return Err(SourceError::failed("refused"));
            }
            self.sent.extend_from_slice(events);
            Ok(())
        }
    }

    fn screen() -> PxRect {
        PxRect::new(-2880.0, -200.0, 4800.0, 1620.0)
    }

    fn pos(event: &Event) -> (f64, f64) {
        match event {
            Event::MoveTo { x, y } => desktop_coords::from_absolute(screen(), *x, *y),
            other => panic!("not a move: {other:?}"),
        }
    }

    #[test]
    fn a_pointer_move_goes_to_the_physical_point_on_the_left_display() {
        let mut sink = Fake::default();
        pointer_move(&mut sink, screen(), -1350.0, 345.0).unwrap();
        assert_eq!(sink.sent.len(), 1);
        assert_eq!(pos(&sink.sent[0]), (-1350.0, 345.0));
    }

    #[test]
    fn a_drag_presses_at_the_start_walks_the_path_and_lets_go_at_the_end() {
        let mut sink = Fake::default();
        let path = [(-1000.0, 300.0), (-900.0, 320.0), (-800.0, 340.0)];
        drag(&mut sink, screen(), &path, &Cancel::new()).unwrap();
        assert_eq!(sink.sent.len(), 5, "move, down, two moves, up");
        assert_eq!(pos(&sink.sent[0]), (-1000.0, 300.0));
        assert_eq!(sink.sent[1], Event::Down(Button::Left));
        assert_eq!(pos(&sink.sent[2]), (-900.0, 320.0));
        assert_eq!(pos(&sink.sent[3]), (-800.0, 340.0));
        assert_eq!(sink.sent[4], Event::Up(Button::Left));
    }

    #[test]
    fn a_drag_with_fewer_than_two_points_sends_nothing() {
        let mut sink = Fake::default();
        assert!(drag(&mut sink, screen(), &[(1.0, 1.0)], &Cancel::new()).is_err());
        assert!(drag(&mut sink, screen(), &[], &Cancel::new()).is_err());
        assert!(sink.sent.is_empty());
    }

    #[test]
    fn a_stop_in_the_middle_of_a_drag_still_lets_go_of_the_button() {
        let cancel = std::sync::Arc::new(Cancel::new());
        let mut sink = Fake { stop_after_calls: Some((3, cancel.clone())), ..Fake::default() };
        let path: Vec<(f64, f64)> = (0..50).map(|n| (f64::from(n) * 10.0, 100.0)).collect();
        let result = drag(&mut sink, screen(), &path, &cancel);
        assert_eq!(result, Err(SourceError::Cancelled));
        let downs = sink.sent.iter().filter(|e| **e == Event::Down(Button::Left)).count();
        let ups = sink.sent.iter().filter(|e| **e == Event::Up(Button::Left)).count();
        assert_eq!((downs, ups), (1, 1), "the button that went down went up");
        assert!(sink.sent.len() < 50, "it stopped walking");
    }

    #[test]
    fn a_stop_before_the_drag_sends_nothing_and_a_failed_move_still_lets_go() {
        let cancel = Cancel::new();
        cancel.stop("test");
        let mut sink = Fake::default();
        assert_eq!(drag(&mut sink, screen(), &[(0.0, 0.0), (5.0, 5.0)], &cancel), Err(SourceError::Cancelled));
        assert!(sink.sent.is_empty());

        let mut sink = Fake { fail_on_call: Some(3), ..Fake::default() };
        let result = drag(&mut sink, screen(), &[(0.0, 0.0), (5.0, 5.0), (9.0, 9.0)], &Cancel::new());
        assert!(result.is_err());
        assert_eq!(sink.sent.last(), Some(&Event::Up(Button::Left)));
    }

    #[test]
    fn a_long_path_is_thinned_with_its_ends_kept() {
        let path: Vec<(f64, f64)> = (0..1000).map(|n| (f64::from(n), 0.0)).collect();
        let walk = thinned(&path);
        assert_eq!(walk.len(), MAX_DRAG_POINTS);
        assert_eq!(walk[0], (0.0, 0.0));
        assert_eq!(*walk.last().unwrap(), (999.0, 0.0));
    }

    #[test]
    fn the_system_keys_are_the_windows_keys_and_the_two_chords() {
        let up = system_key_events("volume_up", 3).unwrap();
        assert_eq!(up.len(), 6);
        assert_eq!(up[0], Event::Key { vk: VK_VOLUME_UP, up: false });
        assert_eq!(system_key_events("volume_down", 1).unwrap()[0], Event::Key { vk: VK_VOLUME_DOWN, up: false });
        assert_eq!(system_key_events("volume_up", 99).unwrap().len(), 2 * MAX_REPEAT as usize, "held to sixteen");
        assert_eq!(system_key_events("volume_up", 0).unwrap().len(), 2, "never fewer than one");
        assert_eq!(system_key_events("mute", 5).unwrap().len(), 2, "only volume repeats");
        assert_eq!(system_key_events("mute", 1).unwrap()[0], Event::Key { vk: VK_VOLUME_MUTE, up: false });
        assert_eq!(system_key_events("play_pause", 1).unwrap()[0], Event::Key { vk: VK_MEDIA_PLAY_PAUSE, up: false });
        assert_eq!(system_key_events("next_track", 1).unwrap()[0], Event::Key { vk: VK_MEDIA_NEXT_TRACK, up: false });
        let task_view = system_key_events("mission_control", 1).unwrap();
        assert_eq!(
            task_view,
            [
                Event::Key { vk: VK_LWIN, up: false },
                Event::Key { vk: VK_TAB, up: false },
                Event::Key { vk: VK_TAB, up: true },
                Event::Key { vk: VK_LWIN, up: true }
            ]
        );
        assert_eq!(system_key_events("spotlight", 1).unwrap()[1], Event::Key { vk: VK_S, up: false });
        assert_eq!(system_key_events("app_switcher", 1).unwrap()[0], Event::Key { vk: VK_MENU, up: false });
    }

    #[test]
    fn a_key_windows_does_not_have_says_so_and_sends_nothing() {
        let mut sink = Fake::default();
        let SourceError::Failed(text) = system_key(&mut sink, "brightness_up", 1).unwrap_err() else { panic!("a failure with a sentence") };
        assert!(text.contains("no brightness key"), "{text}");
        assert!(system_key(&mut sink, "bogus", 1).is_err());
        assert!(sink.sent.is_empty());
        assert_eq!(system_key(&mut sink, "mute", 1).unwrap(), "pressed mute");
    }

    #[test]
    fn a_right_click_moves_then_presses_and_releases_the_right_button_in_one_call() {
        let mut sink = Fake::default();
        right_click(&mut sink, screen(), -1350.0, 345.0, &Cancel::new()).unwrap();
        assert_eq!(pos(&sink.sent[0]), (-1350.0, 345.0));
        assert_eq!(sink.sent[1..], [Event::Down(Button::Right), Event::Up(Button::Right)]);
        assert_eq!(sink.calls, 2);
    }
}
