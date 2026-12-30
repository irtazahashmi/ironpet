//! Word error rate of the helper's own speech to text on the helper's own text to speech: fixed sentences in English, German and
//! Serbian are spoken with Supertonic-3, then heard by Whisper Small and Whisper Large v3 Turbo. Made-up sentences and synthetic
//! voices only, so the numbers say how well the models cope with clean speech, not with a noisy call.
//!
//! Needs the three models. Download them through the helper first, then:
//!   IRONPET_ROOT=<data folder> cargo test -p ironpet-speech --release --test wer -- --ignored --nocapture
#![cfg(feature = "onnx")]

use std::path::PathBuf;
use std::time::Instant;

use ironpet_speech::catalog;
use ironpet_speech::supertonic::Supertonic;
use ironpet_speech::wav::resample;
use ironpet_speech::whisper::Whisper;

/// Language, Supertonic's language tag, and the sentences. Serbian is spoken with the Croatian voice, as the host does.
const SETS: [(&str, &str, [&str; 5]); 3] = [
    (
        "en",
        "en",
        [
            "The meeting starts at noon, and we will review the budget together.",
            "Please send me the report before the end of the week.",
            "Yesterday the team shipped the release and everything went smoothly.",
            "I think the new design is much better than the old one.",
            "Can you book a room for six people on Thursday morning?",
        ],
    ),
    (
        "de",
        "de",
        [
            "Das Treffen beginnt um zwölf Uhr, und wir besprechen das Budget.",
            "Bitte schick mir den Bericht vor dem Ende der Woche.",
            "Gestern hat das Team die neue Version veröffentlicht.",
            "Ich finde, der neue Entwurf ist viel besser als der alte.",
            "Kannst du am Donnerstagmorgen einen Raum für sechs Personen buchen?",
        ],
    ),
    (
        "sr",
        "hr",
        [
            "Sastanak počinje u podne, a zajedno ćemo pregledati budžet.",
            "Molim te, pošalji mi izveštaj pre kraja nedelje.",
            "Juče je tim objavio novu verziju i sve je prošlo glatko.",
            "Mislim da je novi dizajn mnogo bolji od starog.",
            "Možeš li da rezervišeš sobu za šest osoba u četvrtak ujutru?",
        ],
    ),
];

/// Serbian Cyrillic to Latin, so the comparison does not depend on the script Whisper picks.
fn latin(text: &str) -> String {
    let mut out = String::new();
    for c in text.chars() {
        let mapped = match c {
            'а' => "a", 'б' => "b", 'в' => "v", 'г' => "g", 'д' => "d", 'ђ' => "đ", 'е' => "e", 'ж' => "ž", 'з' => "z", 'и' => "i",
            'ј' => "j", 'к' => "k", 'л' => "l", 'љ' => "lj", 'м' => "m", 'н' => "n", 'њ' => "nj", 'о' => "o", 'п' => "p", 'р' => "r",
            'с' => "s", 'т' => "t", 'ћ' => "ć", 'у' => "u", 'ф' => "f", 'х' => "h", 'ц' => "c", 'ч' => "č", 'џ' => "dž", 'ш' => "š",
            _ => {
                out.push(c);
                continue;
            }
        };
        out.push_str(mapped);
    }
    out
}

/// Lower case words without punctuation. Serbian diacritics fold to their base letter, because a Latin spelling without them is
/// still the right words.
fn words(text: &str, fold: bool) -> Vec<String> {
    let text = latin(&text.to_lowercase());
    let text: String = text
        .chars()
        .map(|c| match (fold, c) {
            (true, 'š') => 's', (true, 'č' | 'ć') => 'c', (true, 'ž') => 'z', (true, 'đ') => 'd',
            _ => c,
        })
        .map(|c| if c.is_alphanumeric() { c } else { ' ' })
        .collect();
    text.split_whitespace().map(str::to_string).collect()
}

/// Word level edit distance divided by the length of the reference.
fn wer(reference: &[String], heard: &[String]) -> (usize, usize) {
    let mut row: Vec<usize> = (0..=heard.len()).collect();
    for (i, r) in reference.iter().enumerate() {
        let mut previous = row[0];
        row[0] = i + 1;
        for (j, h) in heard.iter().enumerate() {
            let substitute = previous + usize::from(r != h);
            previous = row[j + 1];
            row[j + 1] = substitute.min(row[j] + 1).min(row[j + 1] + 1);
        }
    }
    (row[heard.len()], reference.len())
}

#[test]
#[ignore = "needs the models, see the module comment"]
fn word_error_rate_by_language_and_model() {
    let root = PathBuf::from(std::env::var("IRONPET_ROOT").expect("IRONPET_ROOT"));
    let mut tts = Supertonic::load(&catalog::SUPERTONIC_3.folder(&root)).expect("supertonic-3 is downloaded");
    // Speak every sentence once, with one female and one male voice in turn, and keep the audio at 16 kHz.
    let mut clips: Vec<(&str, &str, Vec<f32>)> = Vec::new();
    for (language, tag, sentences) in SETS {
        for (index, sentence) in sentences.iter().enumerate() {
            let voice = if index % 2 == 0 { "F1" } else { "M1" };
            let audio = tts.synthesize(sentence, tag, voice, 1.0).expect("synthesize");
            clips.push((language, sentence, resample(&audio, tts.sample_rate(), 16_000)));
        }
    }
    drop(tts);
    println!("model                      lang  errors/words  WER      seconds");
    let mut worst_sr_large = 0.0_f64;
    for model in [&catalog::WHISPER_SMALL, &catalog::WHISPER_TURBO] {
        let file = model.files[0].name;
        let mut whisper = Whisper::load(&model.path(&root, file)).expect("whisper model is downloaded");
        for (language, _, _) in SETS {
            let started = Instant::now();
            let (mut errors, mut total) = (0, 0);
            for (clip_language, sentence, audio) in clips.iter().filter(|c| c.0 == language) {
                let heard = whisper.transcribe_audio(audio, None).expect("transcribe");
                let text: String = heard.segments.iter().map(|s| s.text.as_str()).collect::<Vec<_>>().join(" ");
                let fold = *clip_language == "sr";
                let (e, n) = wer(&words(sentence, fold), &words(&text, fold));
                errors += e;
                total += n;
                println!("    {} [{}] {:?} -> {:?}", clip_language, heard.language, sentence, text.trim());
            }
            let rate = errors as f64 / total as f64;
            println!("{:26} {:4}  {:3}/{:<8} {:5.1} %  {:.1}", model.id, language, errors, total, rate * 100.0, started.elapsed().as_secs_f64());
            if model.id == "whisper-turbo" && language == "sr" {
                worst_sr_large = rate;
            }
        }
    }
    assert!(worst_sr_large <= 0.25, "Serbian with the large model is over 25 %: {worst_sr_large}");
}
