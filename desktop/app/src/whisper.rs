//! whisper.cpp in this process, for "Hey <pet name>". The model file is the one `wake_model` downloaded and checked. The audio goes
//! from the microphone to this code and nowhere else: no connection is opened here.

use std::path::Path;

use whisper_rs::{FullParams, SamplingStrategy, WhisperContext, WhisperContextParameters, WhisperState};

pub struct Whisper {
    // The state borrows nothing from the context in whisper-rs 0.16, but the context must outlive it.
    _context: WhisperContext,
    state: WhisperState,
}

impl Whisper {
    /// Loads the model. Takes a second or two, so the app calls it on the listening thread.
    pub fn load(path: &Path) -> Result<Self, String> {
        let path = path.to_str().ok_or("The model path is not valid text.")?;
        let context = WhisperContext::new_with_params(path, WhisperContextParameters::default())
            .map_err(|e| format!("Cannot load the speech model: {e}"))?;
        let state = context.create_state().map_err(|e| format!("Cannot start the speech model: {e}"))?;
        Ok(Self { _context: context, state })
    }

    /// The text of one utterance, 16 kHz mono. English only: the model is the English one.
    pub fn transcribe(&mut self, samples: &[i16]) -> Result<String, String> {
        let audio: Vec<f32> = samples.iter().map(|&s| f32::from(s) / 32768.0).collect();
        let mut params = FullParams::new(SamplingStrategy::Greedy { best_of: 1 });
        params.set_language(Some("en"));
        params.set_n_threads(std::thread::available_parallelism().map(|n| n.get().min(4) as i32).unwrap_or(2));
        params.set_print_special(false);
        params.set_print_progress(false);
        params.set_print_realtime(false);
        params.set_print_timestamps(false);
        params.set_no_context(true);
        params.set_single_segment(true);
        params.set_suppress_blank(true);
        params.set_suppress_nst(true);
        self.state.full(params, &audio).map_err(|e| format!("The speech model failed: {e}"))?;
        let mut text = String::new();
        for i in 0..self.state.full_n_segments() {
            if let Some(segment) = self.state.get_segment(i) {
                text.push_str(&segment.to_str_lossy().map_err(|e| e.to_string())?);
            }
        }
        Ok(text.trim().to_string())
    }
}

#[cfg(test)]
mod measure {
    //! The false-wake measurement that picked the model. Ignored in a plain `cargo test`: it needs the two model files and the WAV
    //! fixtures `docs/wake-word-model.md` says how to make. Run it with
    //! `IRONPET_WAKE_FIXTURES=<dir> IRONPET_WAKE_MODELS=<dir of ggml files> cargo test -p ironpet-desktop measure -- --ignored --nocapture`.

    use super::*;
    use ironpet_shell_core::wake_phrase;
    use std::path::PathBuf;
    use std::time::Instant;

    fn read_wav(path: &Path) -> Vec<i16> {
        let bytes = std::fs::read(path).unwrap();
        let mut at = 12;
        while at + 8 <= bytes.len() {
            let size = u32::from_le_bytes(bytes[at + 4..at + 8].try_into().unwrap()) as usize;
            if &bytes[at..at + 4] == b"data" {
                let end = (at + 8 + size).min(bytes.len());
                return bytes[at + 8..end].chunks_exact(2).map(|c| i16::from_le_bytes([c[0], c[1]])).collect();
            }
            at += 8 + size + (size & 1);
        }
        panic!("no data chunk in {path:?}");
    }

    #[test]
    #[ignore = "needs models and fixtures, see the module comment"]
    fn measure_wake_models() {
        let fixtures = PathBuf::from(std::env::var("IRONPET_WAKE_FIXTURES").expect("IRONPET_WAKE_FIXTURES"));
        let models = PathBuf::from(std::env::var("IRONPET_WAKE_MODELS").expect("IRONPET_WAKE_MODELS"));
        let mut files: Vec<PathBuf> = std::fs::read_dir(&fixtures).unwrap().filter_map(Result::ok).map(|e| e.path()).filter(|p| p.extension().is_some_and(|e| e == "wav")).collect();
        files.sort();
        for model in ["ggml-tiny.en.bin", "ggml-base.en.bin"] {
            let mut whisper = Whisper::load(&models.join(model)).unwrap();
            let (mut wake_ok, mut wake_total, mut false_wakes, mut negatives) = (0, 0, 0, 0);
            let started = Instant::now();
            for file in &files {
                let name = file.file_name().unwrap().to_string_lossy().to_string();
                let positive = name.starts_with("pos_");
                let text = whisper.transcribe(&read_wav(file)).unwrap();
                let woke = wake_phrase::matches_whisper(&text, "Ghost").is_some();
                println!("{model:18} {name:34} woke={woke:5} heard={text:?}");
                if positive {
                    wake_total += 1;
                    wake_ok += usize::from(woke);
                } else {
                    negatives += 1;
                    false_wakes += usize::from(woke);
                }
            }
            println!("{model}: woke on {wake_ok}/{wake_total} phrases, false wakes {false_wakes}/{negatives}, {:.1} s for {} clips\n", started.elapsed().as_secs_f64(), files.len());
        }
    }
}
