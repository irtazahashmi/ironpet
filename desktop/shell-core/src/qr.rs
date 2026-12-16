//! The QR code of a pairing link, as rows of dark and light modules for the app to draw. No GUI code.

use qrcode::{Color, EcLevel, QrCode};

/// The modules of the code for `text`, `width` by `width`, row by row, true for a dark one. `None` when the text is too long for a code.
pub fn modules(text: &str) -> Option<(usize, Vec<bool>)> {
    let code = QrCode::with_error_correction_level(text.as_bytes(), EcLevel::M).ok()?;
    let width = code.width();
    Some((width, code.to_colors().into_iter().map(|c| c == Color::Dark).collect()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_pairing_link_becomes_a_square_with_the_finder_corners() {
        let (width, dark) = modules("ironpet://pair?u=https%3A%2F%2F192.168.1.5%3A47382&c=abcdef&f=00ff").unwrap();
        assert_eq!(dark.len(), width * width);
        assert!(width >= 21 && (width - 17) % 4 == 0, "a QR version is 21, 25, 29 and so on");
        // The top left finder pattern: a dark ring, a light ring and a dark centre.
        assert!(dark[0] && dark[6] && dark[6 * width] && !dark[width + 1] && dark[2 * width + 2]);
    }

    #[test]
    fn text_that_is_too_long_has_no_code() {
        assert!(modules(&"x".repeat(5000)).is_none());
    }
}
