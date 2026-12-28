//! Text that the server sent, made safe to store and show: no control or bidirectional characters, cut to a length.

/// The most characters of one piece of server text that the log and the page keep.
pub const MAX_CHARS: usize = 200;

/// A character that changes how the text around it reads or draws: the bidirectional controls, the zero-width characters and the
/// line and paragraph separators.
fn is_hidden(c: char) -> bool {
    matches!(c,
        '\u{061C}' | '\u{00AD}' | '\u{034F}' | '\u{115F}' | '\u{1160}' | '\u{180B}'..='\u{180F}' | '\u{2800}' | '\u{3164}' | '\u{FE00}'..='\u{FE0F}' | '\u{FFA0}' | '\u{E0000}'..='\u{E01EF}' | '\u{200B}'..='\u{200F}' | '\u{2028}'..='\u{202E}' | '\u{2060}'..='\u{2064}' | '\u{2066}'..='\u{206F}' | '\u{FEFF}')
}

/// `text` with line breaks and tabs turned into a space, other control characters and hidden ones dropped, and the result cut to
/// `MAX_CHARS` characters (the last one is an ellipsis when something was cut).
pub fn clean(text: &str) -> String {
    clean_to(text, MAX_CHARS)
}

pub fn clean_to(text: &str, max: usize) -> String {
    let mut out = String::new();
    let mut count = 0;
    let mut cut = false;
    for c in text.chars() {
        let c = match c {
            '\n' | '\r' | '\t' => ' ',
            c if c.is_control() || is_hidden(c) => continue,
            c => c,
        };
        if count == max {
            cut = true;
            break;
        }
        out.push(c);
        count += 1;
    }
    if cut {
        out.pop();
        out.push('\u{2026}');
    }
    out
}

/// Like `clean_to`, but the line breaks stay: `\r\n` and a lone `\r` become `\n`, a tab becomes a space, and other control and hidden
/// characters go. For a notification text, which the person reads as lines.
pub fn clean_lines_to(text: &str, max: usize) -> String {
    let mut out = String::new();
    let mut count = 0;
    let mut cut = false;
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        let c = match c {
            '\r' => {
                if chars.peek() == Some(&'\n') {
                    continue;
                }
                '\n'
            }
            '\n' => '\n',
            '\t' => ' ',
            c if c.is_control() || is_hidden(c) => continue,
            c => c,
        };
        if count == max {
            cut = true;
            break;
        }
        out.push(c);
        count += 1;
    }
    if cut {
        out.pop();
        out.push('\u{2026}');
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn newlines_become_spaces_and_control_and_bidi_characters_go() {
        assert_eq!(clean("line one\nline two\r\n\tend"), "line one line two   end");
        assert_eq!(clean("a\u{0}b\u{7}c\u{1b}[31md"), "abc[31md");
        assert_eq!(clean("evil\u{202E}gnp.exe\u{2066}x\u{200B}y"), "evilgnp.exexy");
    }

    #[test]
    fn long_text_is_cut_to_200_characters() {
        let long = "x".repeat(10_000);
        let cleaned = clean(&long);
        assert_eq!(cleaned.chars().count(), 200);
        assert!(cleaned.ends_with('\u{2026}'));
        assert_eq!(clean(&"y".repeat(200)), "y".repeat(200));
        // Multi-byte characters count as one.
        assert_eq!(clean(&"é".repeat(300)).chars().count(), 200);
    }

    #[test]
    fn text_with_lines_keeps_the_line_breaks_and_drops_the_rest() {
        assert_eq!(clean_lines_to("one\r\ntwo\rthree\nfour\tx\u{202E}y\u{200B}z\u{7}", 100), "one\ntwo\nthree\nfour xyz");
        let cut = clean_lines_to(&"ab\n".repeat(1000), 10);
        assert_eq!(cut.chars().count(), 10);
        assert!(cut.ends_with('\u{2026}'));
    }
}
