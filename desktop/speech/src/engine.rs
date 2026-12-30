//! The engine that runs the models: whisper for transcription, Supertonic-3 for speech and the speaker model for voices. A model
//! loads on its first request and stays loaded until `unload`. Whisper keeps one model at a time, so switching Small and Large frees
//! the first.

use std::path::{Path, PathBuf};

use crate::catalog::{self, Model};
use crate::server::{Engine, Failure};
use crate::speaker::SpeakerModel;
use crate::supertonic::Supertonic;
use crate::wav;
use crate::whisper::{Transcript, Whisper};

pub struct RealEngine {
    root: PathBuf,
    whisper: Option<(&'static str, Whisper)>,
    speech: Option<Supertonic>,
    speakers: Option<SpeakerModel>,
}

impl RealEngine {
    pub fn new(root: PathBuf) -> Self {
        Self { root, whisper: None, speech: None, speakers: None }
    }

    fn ready(&self, model: &'static Model) -> Result<(), Failure> {
        if model.is_ready(&self.root) { Ok(()) } else { Err(Failure::not_set_up(model.id)) }
    }
}

impl Engine for RealEngine {
    fn transcribe(&mut self, model: &str, wav_path: &Path, prompt: Option<&str>) -> Result<Transcript, Failure> {
        let entry = match model {
            "whisper-small" => &catalog::WHISPER_SMALL,
            "whisper-turbo" => &catalog::WHISPER_TURBO,
            other => return Err(Failure::new("bad_request", format!("\"{other}\" is not a speech to text model."))),
        };
        self.ready(entry)?;
        let samples = wav::read_16k(wav_path).map_err(Failure::failed)?;
        if self.whisper.as_ref().map(|(id, _)| *id) != Some(entry.id) {
            self.whisper = None;
            let loaded = Whisper::load(&entry.path(&self.root, entry.files[0].name)).map_err(Failure::failed)?;
            self.whisper = Some((entry.id, loaded));
        }
        let (_, whisper) = self.whisper.as_mut().expect("loaded above");
        whisper.transcribe_audio(&samples, prompt).map_err(Failure::failed)
    }

    fn synthesize(&mut self, text: &str, voice: &str, speed: f32, lang: &str, out: &Path) -> Result<(), Failure> {
        self.ready(&catalog::SUPERTONIC_3)?;
        if self.speech.is_none() {
            self.speech = Some(Supertonic::load(&catalog::SUPERTONIC_3.folder(&self.root)).map_err(Failure::failed)?);
        }
        let speech = self.speech.as_mut().expect("loaded above");
        let samples = speech.synthesize(text, lang, voice, speed).map_err(Failure::failed)?;
        wav::write_pcm16(out, &samples, speech.sample_rate()).map_err(Failure::failed)
    }

    fn embed(&mut self, wav_path: &Path, ranges: &[(f64, f64)]) -> Result<Vec<Option<Vec<f32>>>, Failure> {
        self.ready(&catalog::SPEAKERS)?;
        let samples = wav::read_16k(wav_path).map_err(Failure::failed)?;
        if self.speakers.is_none() {
            self.speakers = Some(SpeakerModel::load(&catalog::SPEAKERS.path(&self.root, catalog::SPEAKERS.files[0].name)).map_err(Failure::failed)?);
        }
        let model = self.speakers.as_mut().expect("loaded above");
        let mut out = Vec::with_capacity(ranges.len());
        for &(start, end) in ranges {
            let from = ((start.max(0.0) * 16_000.0) as usize).min(samples.len());
            let to = ((end.max(0.0) * 16_000.0) as usize).min(samples.len());
            out.push(if to > from { model.embed(&samples[from..to]).map_err(Failure::failed)? } else { None });
        }
        Ok(out)
    }

    fn unload(&mut self) {
        self.whisper = None;
        self.speech = None;
        self.speakers = None;
    }

    fn loaded(&self) -> Vec<&'static str> {
        let mut v = Vec::new();
        if let Some((id, _)) = &self.whisper {
            v.push(*id);
        }
        if self.speech.is_some() {
            v.push("supertonic-3");
        }
        if self.speakers.is_some() {
            v.push("speakers");
        }
        v
    }
}
