//! Speaker embeddings: the WeSpeaker ResNet34 model through ONNX Runtime. Each embedding is 256 numbers, scaled to length 1 so the
//! dot product of two is their cosine similarity.

use std::path::Path;

use ort::session::Session;
use ort::value::Tensor;

use crate::fbank::{fbank, BINS};

/// A clip shorter than this has too little speech for a stable embedding.
pub const MIN_SECONDS: f64 = 0.4;

pub struct SpeakerModel {
    session: Session,
}

impl SpeakerModel {
    pub fn load(path: &Path) -> Result<Self, String> {
        let threads = std::thread::available_parallelism().map(|n| n.get().min(4)).unwrap_or(2);
        let build = || -> ort::Result<Session> { Session::builder()?.with_intra_threads(threads)?.commit_from_file(path) };
        Ok(Self { session: build().map_err(|e| format!("Cannot load the speaker model: {e}"))? })
    }

    /// The embedding of 16 kHz samples, or `None` when the clip is too short.
    pub fn embed(&mut self, samples: &[f32]) -> Result<Option<Vec<f32>>, String> {
        if (samples.len() as f64) < MIN_SECONDS * 16_000.0 {
            return Ok(None);
        }
        let rows = fbank(samples);
        if rows.is_empty() {
            return Ok(None);
        }
        let flat: Vec<f32> = rows.iter().flatten().copied().collect();
        let input = Tensor::from_array(([1usize, rows.len(), BINS], flat)).map_err(|e| format!("The speaker model input failed: {e}"))?;
        let input_name = self.session.inputs[0].name.clone();
        let output_name = self.session.outputs[0].name.clone();
        let outputs = self.session.run(ort::inputs![input_name.as_str() => input]).map_err(|e| format!("The speaker model failed: {e}"))?;
        let (_, data) = outputs[output_name.as_str()].try_extract_tensor::<f32>().map_err(|e| format!("The speaker model answered badly: {e}"))?;
        Ok(Some(normalise(data)))
    }
}

pub fn normalise(v: &[f32]) -> Vec<f32> {
    let norm = v.iter().map(|x| x * x).sum::<f32>().sqrt();
    if norm > 0.0 {
        v.iter().map(|x| x / norm).collect()
    } else {
        v.to_vec()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embeddings_have_length_one() {
        let v = normalise(&[3.0, 4.0]);
        assert!((v[0] - 0.6).abs() < 1e-6 && (v[1] - 0.8).abs() < 1e-6);
        assert_eq!(normalise(&[0.0, 0.0]), vec![0.0, 0.0]);
    }
}
