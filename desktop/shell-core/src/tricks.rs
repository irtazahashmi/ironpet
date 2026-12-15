//! The tricks the Actions view lists, in the Mac's order. Each button asks the host to run the trick by name
//! (`POST /v1/pet/tricks/:name`). No GUI code.

/// The name the host knows, and the icon file the app draws on the button.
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

/// The line above the grid.
pub fn prompt(pet_name: &str) -> String {
    format!("Make {pet_name} do something")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_tricks_are_the_macs_in_order() {
        let names: Vec<_> = TRICKS.iter().map(|t| t.0).collect();
        assert_eq!(
            names,
            ["Wave", "Jump", "Dance", "Zoomies", "Stretch", "Drink water", "Write some code", "Look curious", "Sulk", "Take a nap", "Say something"]
        );
    }

    #[test]
    fn the_prompt_names_the_pet() {
        assert_eq!(prompt("Ghost"), "Make Ghost do something");
    }
}
