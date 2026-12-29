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

/// The Mac's Text size setting. The stored names are the Mac's raw values, and a name this build does not know reads as Medium.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TextSize {
    Small,
    Large,
    ExtraLarge,
    // serde needs the catch-all variant last.
    #[default]
    #[serde(other)]
    Medium,
}

impl TextSize {
    pub const ALL: [TextSize; 4] = [Self::Small, Self::Medium, Self::Large, Self::ExtraLarge];

    pub fn label(self) -> &'static str {
        match self {
            Self::Small => "Small",
            Self::Medium => "Medium",
            Self::Large => "Large",
            Self::ExtraLarge => "Extra Large",
        }
    }

    /// The factor every text size and line height of the main window is multiplied by.
    pub fn scale(self) -> f32 {
        match self {
            Self::Small => 0.9,
            Self::Medium => 1.0,
            Self::Large => 1.15,
            Self::ExtraLarge => 1.3,
        }
    }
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
    fn the_text_sizes_are_listed_in_the_macs_order_with_its_scales() {
        let steps: Vec<_> = TextSize::ALL.iter().map(|s| (s.label(), s.scale())).collect();
        assert_eq!(steps, [("Small", 0.9), ("Medium", 1.0), ("Large", 1.15), ("Extra Large", 1.3)]);
        assert_eq!(TextSize::default(), TextSize::Medium);
    }

    #[test]
    fn a_text_size_is_stored_under_the_macs_raw_value_and_an_unknown_one_reads_as_medium() {
        assert_eq!(serde_json::to_string(&TextSize::ExtraLarge).unwrap(), "\"extraLarge\"");
        for size in TextSize::ALL {
            let back: TextSize = serde_json::from_str(&serde_json::to_string(&size).unwrap()).unwrap();
            assert_eq!(back, size);
        }
        let unknown: TextSize = serde_json::from_str("\"huge\"").unwrap();
        assert_eq!(unknown, TextSize::Medium);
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
