//! whisper.cpp in this process. Two uses share one wrapper. The desktop app runs the English model for "Hey <pet name>" through
//! `transcribe` (one utterance, English, one segment). The helper runs the multilingual models through `transcribe_audio`
//! (language detected, timestamps on, segments with their no-speech probability and average log probability). No connection is
//! opened here: the audio never leaves the process.

use std::path::Path;

use serde::Serialize;
use whisper_rs::{FullParams, SamplingStrategy, WhisperContext, WhisperContextParameters, WhisperState};

pub struct Whisper {
    // The state borrows nothing from the context in whisper-rs 0.16, but the context must outlive it.
    context: WhisperContext,
    state: WhisperState,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Segment {
    /// Seconds from the first sample.
    pub start: f64,
    pub end: f64,
    pub text: String,
    pub no_speech_prob: f32,
    /// The mean natural-log probability of the segment's text tokens. Close to 0 is sure, below -1 is doubtful.
    pub avg_logprob: f32,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Transcript {
    pub segments: Vec<Segment>,
    /// The ISO 639-1 code whisper detected, such as `en`, `de` or `sr`. Empty when it did not say.
    pub language: String,
}

impl Whisper {
    /// Loads the model. Takes a second or two for the small English model and a few seconds for the large ones.
    pub fn load(path: &Path) -> Result<Self, String> {
        let path = path.to_str().ok_or("The model path is not valid text.")?;
        let context = WhisperContext::new_with_params(path, WhisperContextParameters::default())
            .map_err(|e| format!("Cannot load the speech model: {e}"))?;
        let state = context.create_state().map_err(|e| format!("Cannot start the speech model: {e}"))?;
        Ok(Self { context, state })
    }

    /// The text of one utterance, 16 kHz mono. English only: the model is the English one. This is the wake phrase's path and it
    /// does not change.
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

    /// Transcribes 16 kHz mono samples in any of the languages the model knows. The language is always detected. `prompt` is the
    /// person's word list, which whisper reads as the text that came before the audio.
    pub fn transcribe_audio(&mut self, samples: &[f32], prompt: Option<&str>) -> Result<Transcript, String> {
        let mut params = FullParams::new(SamplingStrategy::Greedy { best_of: 1 });
        params.set_language(Some("auto"));
        params.set_n_threads(std::thread::available_parallelism().map(|n| n.get().min(8) as i32).unwrap_or(4));
        params.set_print_special(false);
        params.set_print_progress(false);
        params.set_print_realtime(false);
        params.set_print_timestamps(false);
        params.set_suppress_blank(true);
        params.set_suppress_nst(true);
        if let Some(prompt) = prompt.map(str::trim).filter(|p| !p.is_empty() && !p.contains('\0')) {
            params.set_initial_prompt(prompt);
        }
        self.state.full(params, samples).map_err(|e| format!("The speech model failed: {e}"))?;
        let eot = self.context.token_eot();
        let mut segments = Vec::new();
        for i in 0..self.state.full_n_segments() {
            let Some(segment) = self.state.get_segment(i) else { continue };
            let text = segment.to_str_lossy().map_err(|e| e.to_string())?.trim().to_string();
            let (mut sum, mut count) = (0.0f32, 0u32);
            for t in 0..segment.n_tokens() {
                if let Some(token) = segment.get_token(t) {
                    let data = token.token_data();
                    if data.id < eot {
                        sum += data.plog;
                        count += 1;
                    }
                }
            }
            segments.push(Segment {
                // whisper.cpp counts in hundredths of a second.
                start: segment.start_timestamp() as f64 / 100.0,
                end: segment.end_timestamp() as f64 / 100.0,
                text,
                no_speech_prob: segment.no_speech_probability(),
                avg_logprob: if count > 0 { sum / count as f32 } else { 0.0 },
            });
        }
        let language = whisper_rs::get_lang_str(self.state.full_lang_id_from_state()).unwrap_or("").to_string();
        Ok(Transcript { segments, language })
    }
}
