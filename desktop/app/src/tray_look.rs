//! What the tray icon shows: the pet as the Mac's menu bar item draws it. The state and the pixels come from
//! `ironpet_shell_core::menu_bar`, which has the tests. This file only picks the inputs from the app's state and the image for the
//! system: a black template on macOS (the count goes in the title), the pet in its colours with the count painted in elsewhere.
#![cfg_attr(not(any(windows, target_os = "macos", target_os = "linux")), allow(dead_code))]

use ironpet_shell_core::menu_bar::{colour_icon, template_icon, MenuBarState, TrayImage};

use crate::backend::Sheet;
use crate::state::AppState;

/// The tray's state from the pet the host reports. What waits for the person counts as the inbox when the host's badge does not
/// already show it, the same rule the pet window's badge uses.
pub fn state_of(state: &AppState, recording: bool) -> MenuBarState {
    let name = state.pet.as_ref().map(|p| p.name.as_str()).unwrap_or_default();
    let mood = state.pet.as_ref().map(|p| p.mood.as_str()).unwrap_or_default();
    let badge = state.pet.as_ref().map_or(0, |p| p.badge);
    let hosts_badge = state.pet.as_ref().is_some_and(|p| p.badge_label().is_some());
    let inbox = if hosts_badge { 0 } else { state.waiting.count() as i64 };
    // Desktop mode shows the working dot, as the Mac's menu bar item does (`desktopActive`).
    MenuBarState::make(name, mood, badge, inbox, state.desktop_agent.mode_on(), recording)
}

/// What the last tray icon was drawn from. The tray draws again when this changes: another pet's name, mood or count, or another
/// sprite sheet, which is what a switch of pets brings.
pub fn key(state: &MenuBarState, sheet: Option<&Sheet>) -> (MenuBarState, u64) {
    (state.clone(), sheet.map_or(0, Sheet::id))
}

/// The icon for the state. `sheet` is None until the pet loads, and the paw shows instead.
pub fn image(sheet: Option<&Sheet>, state: &MenuBarState) -> TrayImage {
    if cfg!(target_os = "macos") {
        template_icon(sheet.and_then(Sheet::idle_frame), state.activity.shows_indicator())
    } else {
        coloured(sheet, state)
    }
}

/// The icon for a system with no template images and no tray title: the pet in its colours with the count painted in.
pub fn coloured(sheet: Option<&Sheet>, state: &MenuBarState) -> TrayImage {
    colour_icon(sheet.and_then(Sheet::idle_frame), state)
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironpet_shell_core::menu_bar::MenuBarState;

    fn ghost() -> Sheet {
        let real = image::load_from_memory_with_format(include_bytes!("../../../web/public/pet/ghost.webp"), image::ImageFormat::WebP)
            .expect("the site's Ghost sheet decodes");
        Sheet::from_rgba(&real.to_rgba8()).expect("the sheet has the atlas layout")
    }

    #[test]
    fn the_real_pet_draws_and_a_working_pet_differs_from_an_idle_one() {
        let sheet = ghost();
        let idle = image(Some(&sheet), &MenuBarState::default());
        let working = image(Some(&sheet), &MenuBarState::make("Ghost", "working", 0, 0, false, false));
        assert_eq!(idle.size, 36);
        assert_ne!(idle, image(None, &MenuBarState::default()), "the pet replaces the paw");
        assert_ne!(idle, working, "the dot shows while the pet works");
    }

    #[test]
    fn switching_pets_changes_the_tray_key_and_the_icon() {
        let (commands, _unused) = std::sync::mpsc::channel();
        let mut state = AppState::new(commands);
        let pet = |name: &str| ironpet_shell_core::models::Pet { name: name.into(), mood: "idle".into(), badge: 0, tricks: Vec::new(), sprite: None };
        let real = image::load_from_memory_with_format(include_bytes!("../../../web/public/pet/ghost.webp"), image::ImageFormat::WebP)
            .expect("the site's Ghost sheet decodes")
            .to_rgba8();
        // The second pet has the same shape in other colours: red and blue swapped.
        let mut recoloured = real.clone();
        for pixel in recoloured.chunks_exact_mut(4) {
            pixel.swap(0, 2);
        }
        let (first, second) = (Sheet::from_rgba(&real).unwrap(), Sheet::from_rgba(&recoloured).unwrap());
        state.pet = Some(pet("Ghost"));
        let before = state_of(&state, false);
        state.pet = Some(pet("Bunny"));
        let after = state_of(&state, false);
        assert_ne!(before.accessibility_label(), after.accessibility_label(), "the tooltip names the other pet");
        assert_ne!(key(&before, Some(&first)), key(&before, Some(&second)), "another sheet draws again even when the state is the same");
        assert_ne!(key(&before, Some(&first)), key(&after, Some(&first)), "another pet draws again on the same sheet");
        assert_eq!(key(&before, Some(&first)), key(&before, Some(&first)), "nothing changes while pet and sheet stay the same");
        assert_ne!(coloured(Some(&first), &before), coloured(Some(&second), &before), "the icon has the other pet's colours");
    }

    #[test]
    fn the_state_counts_the_waiting_items_only_when_the_hosts_badge_does_not() {
        let (commands, _unused) = std::sync::mpsc::channel();
        let mut state = AppState::new(commands);
        assert_eq!(state_of(&state, false).attention_count, 0);
        assert_eq!(state_of(&state, true).accessibility_label(), "IronPet \u{2014} Recording meeting");
        state.pet = Some(ironpet_shell_core::models::Pet {
            name: "Ghost".into(),
            mood: "needsInput".into(),
            badge: 2,
            tricks: Vec::new(),
            sprite: None,
        });
        assert_eq!(state_of(&state, false).accessibility_label(), "Ghost \u{2014} 2 items need attention");
    }

    #[test]
    fn desktop_mode_shows_the_working_dot_and_turning_it_off_takes_it_away() {
        let (commands, _unused) = std::sync::mpsc::channel();
        let mut state = AppState::new(commands);
        let idle = state_of(&state, false);
        assert!(!idle.activity.shows_indicator(), "nothing is going on");
        let sheet = ghost();
        state.desktop_agent.apply(serde_json::from_str(r#"{"mode":"idle","look":"listening","mode_on":true}"#).unwrap());
        let on = state_of(&state, false);
        assert!(on.activity.shows_indicator(), "desktop mode is on");
        assert_ne!(image(Some(&sheet), &idle), image(Some(&sheet), &on), "the icon has the dot");
        state.desktop_agent.apply(serde_json::from_str(r#"{"mode":"idle","look":"idle"}"#).unwrap());
        assert_eq!(state_of(&state, false), idle, "the dot goes with the mode");
    }

    /// Writes the tray bitmaps as PNGs, 8 times larger on a light and a dark menu bar. Run with `IRONPET_EVIDENCE_DIR=<dir>`.
    #[test]
    #[ignore = "writes files for the task evidence"]
    fn write_the_tray_bitmaps() {
        let Ok(dir) = std::env::var("IRONPET_EVIDENCE_DIR") else { return };
        let sheet = ghost();
        let cases = [
            ("idle", Some(&sheet), MenuBarState::make("Ghost", "idle", 0, 0, false, false)),
            ("working", Some(&sheet), MenuBarState::make("Ghost", "working", 0, 0, false, false)),
            ("badge-3", Some(&sheet), MenuBarState::make("Ghost", "needsInput", 3, 0, false, false)),
            ("placeholder", None, MenuBarState::default()),
        ];
        for (name, sheet, state) in cases {
            for (kind, icon) in [("mac-template", template_icon(sheet.and_then(Sheet::idle_frame), state.activity.shows_indicator())), ("windows-linux", coloured(sheet, &state))] {
                for (bar, bg, ink) in [("light", [236u8, 236, 236], 0u8), ("dark", [40, 40, 44], 255u8)] {
                    let mut out = image::RgbaImage::new(36 * 8, 36 * 8);
                    for (i, p) in icon.rgba.chunks_exact(4).enumerate() {
                        let (x, y) = ((i as u32 % 36) * 8, (i as u32 / 36) * 8);
                        // A template image is tinted by the system: black on light, white on dark.
                        let rgb = if kind == "mac-template" { [ink; 3] } else { [p[0], p[1], p[2]] };
                        let a = p[3] as f32 / 255.0;
                        let mix = |c: usize| (rgb[c] as f32 * a + bg[c] as f32 * (1.0 - a)).round() as u8;
                        for dy in 0..8 {
                            for dx in 0..8 {
                                out.put_pixel(x + dx, y + dy, image::Rgba([mix(0), mix(1), mix(2), 255]));
                            }
                        }
                    }
                    out.save(format!("{dir}/tray-{name}-{kind}-{bar}.png")).expect("png written");
                }
            }
        }
    }
}
