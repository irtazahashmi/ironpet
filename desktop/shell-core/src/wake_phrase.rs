//! Finds "Hey <pet name>" at the start of what the speech model heard, and returns what was said after it. A port of the Mac's
//! `WakePhrase`, with the same rules.
//!
//! The phrase must open the utterance. The bare name, or "hey ghost" in the middle of a sentence, is not a wake-up. The pet's
//! name is free text, so each word of it is compared with a little tolerance, since a speech model spells a name the way it
//! sounds. A name of five letters or more may differ by one letter. A name of four letters or more also matches a word that
//! sounds the same: same first letter, same consonants in the same order and the same number of vowel groups. A name of five
//! letters or more also matches a word of the same length with the same first and last letter and two letters different. Shorter
//! names must match exactly.

/// What a speech model writes for "hey", including the short forms it picks when the greeting is quick or soft.
const GREETINGS: [&str; 6] = ["hey", "hay", "hi", "a", "ay", "heh"];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Match {
    /// What followed the phrase, or "" when the person only said the phrase.
    pub rest: String,
}

struct Word {
    text: String,
    end: usize,
}

/// What whisper.cpp also writes for "hi" and a clipped "hey": measured on spoken fixtures ("High-ghost, open my tasks"). The Mac's
/// speech model does not write them, so only `matches_whisper` accepts them.
const WHISPER_GREETINGS: [&str; 2] = ["high", "he"];

pub fn matches(heard: &str, pet_name: &str) -> Option<Match> {
    matches_in(heard, pet_name, &[])
}

/// `matches` for text from whisper.cpp.
pub fn matches_whisper(heard: &str, pet_name: &str) -> Option<Match> {
    matches_in(heard, pet_name, &WHISPER_GREETINGS)
}

/// Which conversation a phrase starts: the pet's voice mode, or the desktop agent.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Target {
    Voice,
    Desktop,
}

/// The Mac's `WakePhrase.collides`: whether saying one of the two names would also match the other. Settings shows a caption for it,
/// and `detect_whisper` lets voice mode win.
pub fn collides(pet: Option<&str>, desktop: Option<&str>) -> bool {
    match (pet, desktop) {
        (Some(p), Some(d)) => {
            !words(p).is_empty()
                && !words(d).is_empty()
                && (matches_whisper(&format!("Hey {d}"), p).is_some() || matches_whisper(&format!("Hey {p}"), d).is_some())
        }
        _ => false,
    }
}

/// The Mac's `WakePhrase.detect` for text from whisper.cpp: finds "Hey <pet>" or "Hey <companion>" at the start. `pet` and `desktop` are
/// the phrases that are on. When each would match the other's phrase the desktop phrase is ignored. The phrase with more words is
/// checked first, so "Hey Flame Thrower" is not taken for "Hey Flame".
pub fn detect_whisper(heard: &str, pet: Option<&str>, desktop: Option<&str>) -> Option<(Target, Match)> {
    let collide = collides(pet, desktop);
    let mut phrases: Vec<(Target, &str)> = Vec::new();
    if let Some(p) = pet {
        phrases.push((Target::Voice, p));
    }
    if let Some(d) = desktop.filter(|_| !collide) {
        phrases.push((Target::Desktop, d));
    }
    // A stable sort keeps the pet first among equals.
    phrases.sort_by_key(|(_, name)| std::cmp::Reverse(words(name).len()));
    phrases.into_iter().find_map(|(target, name)| matches_whisper(heard, name).map(|m| (target, m)))
}

fn matches_in(heard: &str, pet_name: &str, extra: &[&str]) -> Option<Match> {
    let name: Vec<String> = words(pet_name).into_iter().map(|w| w.text).collect();
    if name.is_empty() {
        return None;
    }
    let spoken = words(heard);
    if spoken.len() < 1 + name.len() || !(GREETINGS.contains(&spoken[0].text.as_str()) || extra.contains(&spoken[0].text.as_str())) {
        return None;
    }
    for (i, expected) in name.iter().enumerate() {
        if !same_word(&spoken[i + 1].text, expected) {
            return None;
        }
    }
    let end = spoken[name.len()].end;
    let rest = heard[end..].trim_start_matches(|c: char| c.is_whitespace() || (c.is_ascii_punctuation() && c != '\'') || is_symbol(c));
    Some(Match { rest: rest.trim().to_string() })
}

fn is_symbol(c: char) -> bool {
    !c.is_alphanumeric() && !c.is_whitespace() && !c.is_ascii()
}

/// Lowercase letters without accents, curly apostrophes made straight.
fn fold(raw: &str) -> String {
    raw.chars()
        .map(|c| match c {
            '\u{2019}' => '\'',
            'à'..='å' | 'À'..='Å' => 'a',
            'è'..='ë' | 'È'..='Ë' => 'e',
            'ì'..='ï' | 'Ì'..='Ï' => 'i',
            'ò'..='ö' | 'Ò'..='Ö' => 'o',
            'ù'..='ü' | 'Ù'..='Ü' => 'u',
            'ç' | 'Ç' => 'c',
            'ñ' | 'Ñ' => 'n',
            other => other,
        })
        .flat_map(char::to_lowercase)
        .collect()
}

/// The words of `text`, folded, with where each one ends in the original. An apostrophe inside a word stays.
fn words(text: &str) -> Vec<Word> {
    let chars: Vec<(usize, char)> = text.char_indices().collect();
    let mut out = Vec::new();
    let mut start: Option<usize> = None;
    for (n, &(at, c)) in chars.iter().enumerate() {
        let next_is_letter = chars.get(n + 1).is_some_and(|&(_, d)| d.is_alphabetic());
        let in_word = c.is_alphanumeric() || ((c == '\'' || c == '\u{2019}') && start.is_some() && next_is_letter);
        if in_word {
            start.get_or_insert(at);
        } else if let Some(from) = start.take() {
            out.push(Word { text: fold(&text[from..at]), end: at });
        }
    }
    if let Some(from) = start {
        out.push(Word { text: fold(&text[from..]), end: text.len() });
    }
    out
}

fn same_word(heard: &str, expected: &str) -> bool {
    if heard == expected {
        return true;
    }
    let (h, e) = (heard.chars().count(), expected.chars().count());
    if e >= 5 && h.abs_diff(e) <= 1 && edit_distance(heard, expected) <= 1 {
        return true;
    }
    if e >= 4 && h.abs_diff(e) <= 2 && sounds_alike(heard, expected) {
        return true;
    }
    same_shape(heard, expected)
}

/// A name of five letters or more also matches a word of the same length that starts and ends with the same letters and differs by
/// at most two. "Bunch" and "bonus" end differently, so they stay out.
fn same_shape(heard: &str, expected: &str) -> bool {
    let (h, e): (Vec<char>, Vec<char>) = (heard.chars().collect(), expected.chars().collect());
    e.len() >= 5 && h.len() == e.len() && h.first() == e.first() && h.last() == e.last() && edit_distance(heard, expected) <= 2
}

fn is_vowel(c: char) -> bool {
    matches!(c, 'a' | 'e' | 'i' | 'o' | 'u' | 'y')
}

fn sounds_alike(a: &str, b: &str) -> bool {
    let (key_a, groups_a) = sound_key(a);
    let (key_b, groups_b) = sound_key(b);
    key_a.chars().count() >= 2 && key_a == key_b && groups_a == groups_b
}

fn sound_key(word: &str) -> (String, usize) {
    let mut key = String::new();
    let mut groups = 0;
    let mut in_vowels = false;
    for (index, c) in word.chars().enumerate() {
        if is_vowel(c) {
            if !in_vowels {
                groups += 1;
            }
            in_vowels = true;
            if index == 0 {
                key.push(c);
            }
            continue;
        }
        in_vowels = false;
        if index > 0 && (c == 'h' || c == 'w') {
            continue;
        }
        if !key.ends_with(c) {
            key.push(c);
        }
    }
    (key, groups)
}

fn edit_distance(a: &str, b: &str) -> usize {
    let (a, b): (Vec<char>, Vec<char>) = (a.chars().collect(), b.chars().collect());
    let mut previous: Vec<usize> = (0..=b.len()).collect();
    for i in 1..=a.len() {
        let mut row = vec![i];
        for j in 1..=b.len() {
            row.push((previous[j] + 1).min(row[j - 1] + 1).min(previous[j - 1] + usize::from(a[i - 1] != b[j - 1])));
        }
        previous = row;
    }
    previous[b.len()]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rest(heard: &str, name: &str) -> Option<String> {
        matches(heard, name).map(|m| m.rest)
    }

    #[test]
    fn a_pet_named_like_the_companion_collides_in_either_direction_and_other_names_do_not() {
        assert!(collides(Some("Flame"), Some("Flame")));
        assert!(collides(Some("Blame"), Some("Flame")));
        assert!(collides(Some("Flame"), Some("Blame")));
        assert!(!collides(Some("Bunny"), Some("Flame")));
        assert!(!collides(Some(""), Some("Flame")));
        assert!(!collides(None, Some("Flame")));
        assert!(!collides(Some("Flame"), None));
    }

    #[test]
    fn the_phrase_must_open_the_utterance() {
        assert_eq!(rest("Hey Ghost, what's on my list?", "Ghost").as_deref(), Some("what's on my list?"));
        assert_eq!(rest("hey ghost", "Ghost").as_deref(), Some(""));
        assert_eq!(rest("I said hey ghost earlier", "Ghost"), None);
        assert_eq!(rest("Ghost, hello", "Ghost"), None);
    }

    #[test]
    fn short_forms_of_hey_count() {
        for greeting in ["Hi", "Hay", "A", "Heh"] {
            assert!(matches(&format!("{greeting} Ghost open the tasks"), "Ghost").is_some(), "{greeting}");
        }
        assert_eq!(rest("Hello Ghost", "Ghost"), None);
    }

    #[test]
    fn whisper_spellings_of_hi_wake_only_through_the_whisper_matcher() {
        assert!(matches_whisper("High-ghost, open my tasks.", "Ghost").is_some());
        assert!(matches_whisper("He ghost remind me", "Ghost").is_some());
        assert_eq!(matches("High-ghost, open my tasks.", "Ghost"), None);
        assert_eq!(matches_whisper("The high ghost of the tower", "Ghost"), None, "the phrase must open the utterance");
    }

    #[test]
    fn a_name_is_matched_the_way_it_sounds() {
        assert!(matches("Hey Bonnie, hello", "Bunny").is_some());
        assert!(matches("Hey buddy hello", "Bunny").is_some());
        assert_eq!(rest("Hey bonus hello", "Bunny"), None);
        assert_eq!(rest("Hey bunch hello", "Bunny"), None);
    }

    #[test]
    fn short_names_match_exactly() {
        assert!(matches("Hey Cat", "Cat").is_some());
        assert_eq!(rest("Hey cut", "Cat"), None);
        assert_eq!(rest("Hey Ghosts", "Ghost").is_some(), true, "five letters tolerate one letter");
    }

    #[test]
    fn names_of_several_words_and_accents() {
        assert_eq!(rest("Hey Mister Whiskers go", "Mister Whiskers").as_deref(), Some("go"));
        assert!(matches("Hey Rene start", "René").is_some());
        assert_eq!(matches("Hey", "Ghost"), None);
        assert_eq!(matches("Hey you", ""), None);
    }
}
