//! Which palette the desktop app draws with. The person picks System, Light or Dark, as in the Mac app's Appearance setting. System
//! follows the operating system. No GUI code, so a test can drive it.

use serde::{Deserialize, Serialize};

/// What the person chose in Settings.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ThemeChoice {
    #[default]
    System,
    Light,
    Dark,
}

/// The palette that is drawn.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    Light,
    Dark,
}

impl ThemeChoice {
    pub const ALL: [ThemeChoice; 3] = [Self::System, Self::Light, Self::Dark];

    pub fn label(self) -> &'static str {
        match self {
            Self::System => "System",
            Self::Light => "Light",
            Self::Dark => "Dark",
        }
    }

    /// The palette for this choice. `system_is_light` is what the operating system reports now.
    pub fn resolve(self, system_is_light: bool) -> Mode {
        match self {
            Self::Light => Mode::Light,
            Self::Dark => Mode::Dark,
            Self::System if system_is_light => Mode::Light,
            Self::System => Mode::Dark,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn system_follows_the_operating_system() {
        assert_eq!(ThemeChoice::System.resolve(true), Mode::Light);
        assert_eq!(ThemeChoice::System.resolve(false), Mode::Dark);
    }

    #[test]
    fn a_forced_choice_ignores_the_operating_system() {
        assert_eq!(ThemeChoice::Light.resolve(false), Mode::Light);
        assert_eq!(ThemeChoice::Dark.resolve(true), Mode::Dark);
    }

    #[test]
    fn the_choices_are_listed_in_the_macs_order() {
        let labels: Vec<_> = ThemeChoice::ALL.iter().map(|c| c.label()).collect();
        assert_eq!(labels, ["System", "Light", "Dark"]);
    }

    #[test]
    fn the_choice_is_stored_as_a_lowercase_word() {
        assert_eq!(
            serde_json::to_string(&ThemeChoice::Light).unwrap(),
            "\"light\""
        );
        let back: ThemeChoice = serde_json::from_str("\"dark\"").unwrap();
        assert_eq!(back, ThemeChoice::Dark);
    }
}
