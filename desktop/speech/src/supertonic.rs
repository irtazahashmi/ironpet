//! Supertonic-3 (Supertone, BigScience OpenRAIL-M) through ONNX Runtime: text encoder, duration predictor, a vector estimator run for
//! eight denoising steps, and a vocoder. The text processing and the loop follow Supertone's Rust example. The host cuts text into
//! pieces of at most 70 characters (as the Mac does) and asks for one piece at a time, so a piece always fits the model's clean range.

use std::collections::HashMap;
use std::path::Path;

use ndarray::Array3;
use ort::session::Session;
use ort::value::Tensor;
use rand_distr::{Distribution, Normal};
use regex::Regex;
use serde::Deserialize;
use unicode_normalization::UnicodeNormalization;

/// The languages Supertonic-3 accepts, plus `na`, which it documents as language-agnostic.
pub const LANGUAGES: &[&str] = &[
    "en", "ko", "ja", "ar", "bg", "cs", "da", "de", "el", "es", "et", "fi", "fr", "hi", "hr", "hu", "id", "it", "lt", "lv", "nl", "pl", "pt",
    "ro", "ru", "sk", "sl", "sv", "tr", "uk", "vi", "na",
];

/// The voices the model ships, as the Mac lists them.
pub const VOICES: &[&str] = &["F1", "F2", "F3", "F4", "F5", "M1", "M2", "M3", "M4", "M5"];

const STEPS: usize = 8;
/// Supertonic's own default pace. `speed` from the host multiplies it, as on the Mac.
const DEFAULT_SPEED: f32 = 1.05;
const MAX_PIECE_CHARACTERS: usize = 300;

#[derive(Deserialize)]
struct Config {
    ae: Ae,
    ttl: Ttl,
}
#[derive(Deserialize)]
struct Ae {
    sample_rate: u32,
    base_chunk_size: usize,
}
#[derive(Deserialize)]
struct Ttl {
    chunk_compress_factor: usize,
    latent_dim: usize,
}

#[derive(Deserialize)]
struct StyleFile {
    style_ttl: StyleTensor,
    style_dp: StyleTensor,
}
#[derive(Deserialize)]
struct StyleTensor {
    data: Vec<Vec<Vec<f32>>>,
    dims: Vec<usize>,
}

struct Style {
    ttl: Array3<f32>,
    dp: Array3<f32>,
}

impl StyleTensor {
    fn array(&self) -> Result<Array3<f32>, String> {
        let flat: Vec<f32> = self.data.iter().flatten().flatten().copied().collect();
        Array3::from_shape_vec((self.dims[0], self.dims[1], self.dims[2]), flat).map_err(|e| format!("A voice file is broken: {e}"))
    }
}

pub struct Supertonic {
    folder: std::path::PathBuf,
    config: Config,
    indexer: Vec<i64>,
    duration: Session,
    encoder: Session,
    estimator: Session,
    vocoder: Session,
    styles: HashMap<String, Style>,
}

fn session(path: &Path) -> Result<Session, String> {
    let threads = std::thread::available_parallelism().map(|n| n.get().min(8)).unwrap_or(4);
    let build = || -> ort::Result<Session> { Session::builder()?.with_intra_threads(threads)?.commit_from_file(path) };
    build().map_err(|e| format!("Cannot load {}: {e}", path.display()))
}

impl Supertonic {
    pub fn load(folder: &Path) -> Result<Self, String> {
        let read = |name: &str| std::fs::read(folder.join(name)).map_err(|e| format!("Cannot read {name}: {e}"));
        let config: Config = serde_json::from_slice(&read("tts.json")?).map_err(|e| format!("tts.json is broken: {e}"))?;
        let indexer: Vec<i64> = serde_json::from_slice(&read("unicode_indexer.json")?).map_err(|e| format!("unicode_indexer.json is broken: {e}"))?;
        Ok(Self {
            folder: folder.to_path_buf(),
            config,
            indexer,
            duration: session(&folder.join("duration_predictor.onnx"))?,
            encoder: session(&folder.join("text_encoder.onnx"))?,
            estimator: session(&folder.join("vector_estimator.onnx"))?,
            vocoder: session(&folder.join("vocoder.onnx"))?,
            styles: HashMap::new(),
        })
    }

    pub fn sample_rate(&self) -> u32 {
        self.config.ae.sample_rate
    }

    fn style(&mut self, voice: &str) -> Result<&Style, String> {
        if !self.styles.contains_key(voice) {
            if !VOICES.contains(&voice) {
                return Err(format!("\"{voice}\" is not a Supertonic-3 voice."));
            }
            let bytes = std::fs::read(self.folder.join(format!("{voice}.json"))).map_err(|e| format!("Cannot read the voice {voice}: {e}"))?;
            let file: StyleFile = serde_json::from_slice(&bytes).map_err(|e| format!("The voice {voice} is broken: {e}"))?;
            self.styles.insert(voice.to_string(), Style { ttl: file.style_ttl.array()?, dp: file.style_dp.array()? });
        }
        Ok(&self.styles[voice])
    }

    /// Speaks `text` (one piece, or a few sentences) and returns mono samples at `sample_rate()`. Text longer than the model's clean
    /// range is cut at sentence ends first.
    pub fn synthesize(&mut self, text: &str, lang: &str, voice: &str, speed: f32) -> Result<Vec<f32>, String> {
        let lang = if LANGUAGES.contains(&lang) { lang } else { "na" };
        self.style(voice)?;
        let rate = self.config.ae.sample_rate as f32;
        let mut out: Vec<f32> = Vec::new();
        for (i, piece) in split_text(text, MAX_PIECE_CHARACTERS).iter().enumerate() {
            let (wav, seconds) = self.infer(piece, lang, voice, DEFAULT_SPEED * speed.max(0.25))?;
            if i > 0 {
                out.extend(std::iter::repeat(0.0).take((0.3 * rate) as usize));
            }
            out.extend_from_slice(&wav[..((rate * seconds) as usize).min(wav.len())]);
        }
        if out.is_empty() || out.iter().any(|s| !s.is_finite()) {
            return Err("Supertonic returned no usable audio.".into());
        }
        Ok(out)
    }

    fn infer(&mut self, text: &str, lang: &str, voice: &str, speed: f32) -> Result<(Vec<f32>, f32), String> {
        let (ids, length) = encode_text(&self.indexer, &preprocess(text, lang));
        if length == 0 {
            return Err("There is nothing to say in that text.".into());
        }
        let style = &self.styles[voice];
        let fail = |what: &str, e: ort::Error| format!("Supertonic failed in the {what}: {e}");
        let text_ids = || Tensor::from_array(([1usize, length], ids.clone())).map_err(|e| fail("input", e));
        let text_mask = || Tensor::from_array(([1usize, 1, length], vec![1.0f32; length])).map_err(|e| fail("input", e));
        let tensor3 = |a: &Array3<f32>| {
            let shape = a.shape().to_vec();
            Tensor::from_array((shape, a.iter().copied().collect::<Vec<f32>>())).map_err(|e| fail("input", e))
        };

        let outputs = self
            .duration
            .run(ort::inputs!["text_ids" => text_ids()?, "style_dp" => tensor3(&style.dp)?, "text_mask" => text_mask()?])
            .map_err(|e| fail("duration predictor", e))?;
        let (_, seconds) = outputs["duration"].try_extract_tensor::<f32>().map_err(|e| fail("duration predictor", e))?;
        let seconds = seconds[0] / speed;
        drop(outputs);

        let outputs = self
            .encoder
            .run(ort::inputs!["text_ids" => text_ids()?, "style_ttl" => tensor3(&style.ttl)?, "text_mask" => text_mask()?])
            .map_err(|e| fail("text encoder", e))?;
        let (shape, data) = outputs["text_emb"].try_extract_tensor::<f32>().map_err(|e| fail("text encoder", e))?;
        let emb_shape: Vec<usize> = shape.iter().map(|&d| d as usize).collect();
        let emb_data = data.to_vec();
        drop(outputs);

        let chunk = self.config.ae.base_chunk_size * self.config.ttl.chunk_compress_factor;
        let latent_dim = self.config.ttl.latent_dim * self.config.ttl.chunk_compress_factor;
        let latent_len = ((seconds * self.config.ae.sample_rate as f32) as usize).div_ceil(chunk).max(1);
        let normal = Normal::new(0.0f32, 1.0).expect("a standard normal is valid");
        let mut rng = rand::thread_rng();
        let mut latent: Vec<f32> = (0..latent_dim * latent_len).map(|_| normal.sample(&mut rng)).collect();
        let latent_mask = vec![1.0f32; latent_len];
        for step in 0..STEPS {
            let outputs = self
                .estimator
                .run(ort::inputs![
                    "noisy_latent" => Tensor::from_array(([1usize, latent_dim, latent_len], latent.clone())).map_err(|e| fail("input", e))?,
                    "text_emb" => Tensor::from_array((emb_shape.clone(), emb_data.clone())).map_err(|e| fail("input", e))?,
                    "style_ttl" => tensor3(&style.ttl)?,
                    "latent_mask" => Tensor::from_array(([1usize, 1, latent_len], latent_mask.clone())).map_err(|e| fail("input", e))?,
                    "text_mask" => text_mask()?,
                    "current_step" => Tensor::from_array(([1usize], vec![step as f32])).map_err(|e| fail("input", e))?,
                    "total_step" => Tensor::from_array(([1usize], vec![STEPS as f32])).map_err(|e| fail("input", e))?
                ])
                .map_err(|e| fail("vector estimator", e))?;
            let (_, data) = outputs["denoised_latent"].try_extract_tensor::<f32>().map_err(|e| fail("vector estimator", e))?;
            latent = data.to_vec();
        }
        let outputs = self
            .vocoder
            .run(ort::inputs!["latent" => Tensor::from_array(([1usize, latent_dim, latent_len], latent)).map_err(|e| fail("input", e))?])
            .map_err(|e| fail("vocoder", e))?;
        let (_, wav) = outputs["wav_tts"].try_extract_tensor::<f32>().map_err(|e| fail("vocoder", e))?;
        Ok((wav.to_vec(), seconds))
    }
}

/// Supertone's text normalisation: NFKD, no emoji, plain punctuation, a final full stop, wrapped in language tags.
pub fn preprocess(text: &str, lang: &str) -> String {
    let mut text: String = text.nfkd().collect();
    let emoji = Regex::new(
        r"[\x{1F600}-\x{1F64F}\x{1F300}-\x{1F5FF}\x{1F680}-\x{1F6FF}\x{1F700}-\x{1F77F}\x{1F780}-\x{1F7FF}\x{1F800}-\x{1F8FF}\x{1F900}-\x{1F9FF}\x{1FA00}-\x{1FA6F}\x{1FA70}-\x{1FAFF}\x{2600}-\x{26FF}\x{2700}-\x{27BF}\x{1F1E6}-\x{1F1FF}]+",
    )
    .expect("a fixed pattern");
    text = emoji.replace_all(&text, "").into_owned();
    for (from, to) in [
        ("–", "-"), ("‑", "-"), ("—", "-"), ("_", " "), ("\u{201C}", "\""), ("\u{201D}", "\""), ("\u{2018}", "'"), ("\u{2019}", "'"),
        ("´", "'"), ("`", "'"), ("[", " "), ("]", " "), ("|", " "), ("/", " "), ("#", " "), ("→", " "), ("←", " "),
    ] {
        text = text.replace(from, to);
    }
    for symbol in ["♥", "☆", "♡", "©", "\\"] {
        text = text.replace(symbol, "");
    }
    for (from, to) in [("@", " at "), ("e.g.,", "for example, "), ("i.e.,", "that is, ")] {
        text = text.replace(from, to);
    }
    for (from, to) in [(" ,", ","), (" .", "."), (" !", "!"), (" ?", "?"), (" ;", ";"), (" :", ":"), (" '", "'")] {
        text = text.replace(from, to);
    }
    for quote in ["\"\"", "''", "``"] {
        while text.contains(quote) {
            text = text.replace(quote, &quote[..1]);
        }
    }
    let spaces = Regex::new(r"\s+").expect("a fixed pattern");
    text = spaces.replace_all(&text, " ").trim().to_string();
    let ends = Regex::new(r#"[.!?;:,'"\u{201C}\u{201D}\u{2018}\u{2019})\]}…。」』】〉》›»]$"#).expect("a fixed pattern");
    if !text.is_empty() && !ends.is_match(&text) {
        text.push('.');
    }
    format!("<{lang}>{text}</{lang}>")
}

/// The ids of the text's characters through the indexer. A character the indexer does not know becomes -1, which the model masks.
fn encode_text(indexer: &[i64], text: &str) -> (Vec<i64>, usize) {
    let ids: Vec<i64> = text.chars().map(|c| indexer.get(c as usize).copied().unwrap_or(-1)).collect();
    let length = ids.len();
    (ids, length)
}

/// Cuts at sentence ends, then at commas, then at spaces, so no piece is longer than `max` characters.
pub fn split_text(text: &str, max: usize) -> Vec<String> {
    let text = text.trim();
    if text.is_empty() {
        return Vec::new();
    }
    if text.chars().count() <= max {
        return vec![text.to_string()];
    }
    let mut pieces: Vec<String> = Vec::new();
    let mut current = String::new();
    let push_word = |current: &mut String, pieces: &mut Vec<String>, word: &str| {
        if !current.is_empty() && current.chars().count() + 1 + word.chars().count() > max {
            pieces.push(std::mem::take(current));
        }
        if !current.is_empty() {
            current.push(' ');
        }
        current.push_str(word);
    };
    for word in text.split_whitespace() {
        // A "word" that alone is longer than the limit is cut by characters.
        if word.chars().count() > max {
            let chars: Vec<char> = word.chars().collect();
            for part in chars.chunks(max) {
                push_word(&mut current, &mut pieces, &part.iter().collect::<String>());
            }
            continue;
        }
        push_word(&mut current, &mut pieces, word);
        // End a piece at a sentence end once it has some length, so pieces follow the sentences.
        if (word.ends_with('.') || word.ends_with('!') || word.ends_with('?')) && current.chars().count() > max / 2 {
            pieces.push(std::mem::take(&mut current));
        }
    }
    if !current.is_empty() {
        pieces.push(current);
    }
    pieces
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn text_is_normalised_and_tagged() {
        assert_eq!(preprocess("Hello  —  world 😀", "en"), "<en>Hello - world.</en>");
        assert_eq!(preprocess("Is it ready?", "de"), "<de>Is it ready?</de>");
        assert_eq!(preprocess("mail me @ home", "en"), "<en>mail me at home.</en>");
    }

    #[test]
    fn unknown_characters_become_minus_one() {
        let (ids, n) = encode_text(&[5, 6, 7], "\u{0}\u{1}\u{2}\u{3}");
        assert_eq!((n, ids), (4, vec![5, 6, 7, -1]));
    }

    #[test]
    fn pieces_stay_under_the_limit_and_keep_every_word() {
        let text = "The first sentence is here. The second sentence follows it closely, with a comma. A third one ends the passage nicely.";
        let pieces = split_text(text, 40);
        assert!(pieces.len() >= 3);
        assert!(pieces.iter().all(|p| p.chars().count() <= 40), "{pieces:?}");
        assert_eq!(pieces.join(" ").split_whitespace().collect::<Vec<_>>(), text.split_whitespace().collect::<Vec<_>>());
        assert_eq!(split_text("Short.", 40), vec!["Short."]);
        assert!(split_text("   ", 40).is_empty());
        let long = "x".repeat(95);
        assert!(split_text(&long, 40).iter().all(|p| p.chars().count() <= 40));
    }

    #[test]
    fn the_style_tensor_has_the_declared_shape() {
        let tensor = StyleTensor { data: vec![vec![vec![1.0, 2.0], vec![3.0, 4.0]]], dims: vec![1, 2, 2] };
        assert_eq!(tensor.array().unwrap().shape(), &[1, 2, 2]);
    }
}
