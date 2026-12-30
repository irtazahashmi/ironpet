//! WAV files, as much as the helper needs: read PCM or float audio as 16 kHz mono samples, write 16-bit mono PCM.

use std::path::Path;

/// 16-bit mono PCM, little endian, with a canonical 44-byte header.
pub fn encode_pcm16(samples: &[f32], sample_rate: u32) -> Vec<u8> {
    let data_len = (samples.len() * 2) as u32;
    let mut out = Vec::with_capacity(44 + samples.len() * 2);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + data_len).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&sample_rate.to_le_bytes());
    out.extend_from_slice(&(sample_rate * 2).to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_len.to_le_bytes());
    for &s in samples {
        out.extend_from_slice(&((s.clamp(-1.0, 1.0) * 32767.0).round() as i16).to_le_bytes());
    }
    out
}

pub fn write_pcm16(path: &Path, samples: &[f32], sample_rate: u32) -> Result<(), String> {
    std::fs::write(path, encode_pcm16(samples, sample_rate)).map_err(|e| format!("Cannot write {}: {e}", path.display()))
}

/// Samples in the range -1 to 1 at the file's own rate, mixed down to one channel.
pub struct Decoded {
    pub samples: Vec<f32>,
    pub sample_rate: u32,
}

pub fn decode(bytes: &[u8]) -> Result<Decoded, String> {
    if bytes.len() < 12 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return Err("The audio is not a WAV file.".into());
    }
    let (mut format, mut channels, mut rate, mut bits) = (0u16, 0u16, 0u32, 0u16);
    let mut at = 12;
    while at + 8 <= bytes.len() {
        let id = &bytes[at..at + 4];
        let size = u32::from_le_bytes(bytes[at + 4..at + 8].try_into().unwrap()) as usize;
        let body = at + 8;
        if id == b"fmt " && body + 16 <= bytes.len() {
            format = u16::from_le_bytes([bytes[body], bytes[body + 1]]);
            channels = u16::from_le_bytes([bytes[body + 2], bytes[body + 3]]);
            rate = u32::from_le_bytes(bytes[body + 4..body + 8].try_into().unwrap());
            bits = u16::from_le_bytes([bytes[body + 14], bytes[body + 15]]);
            if format == 0xFFFE && size >= 26 && body + 26 <= bytes.len() {
                // WAVE_FORMAT_EXTENSIBLE: the real format is the first two bytes of the sub-format.
                format = u16::from_le_bytes([bytes[body + 24], bytes[body + 25]]);
            }
        } else if id == b"data" {
            if channels == 0 || rate == 0 {
                return Err("The WAV file has no format chunk before its data.".into());
            }
            let end = (body + size).min(bytes.len());
            let data = &bytes[body..end];
            let frame_bytes = usize::from(bits / 8) * usize::from(channels);
            if frame_bytes == 0 {
                return Err("The WAV file declares no sample size.".into());
            }
            let mut samples = Vec::with_capacity(data.len() / frame_bytes);
            for frame in data.chunks_exact(frame_bytes) {
                let mut sum = 0.0f32;
                for c in 0..usize::from(channels) {
                    let b = &frame[c * usize::from(bits / 8)..];
                    sum += match (format, bits) {
                        (1, 16) => f32::from(i16::from_le_bytes([b[0], b[1]])) / 32768.0,
                        (1, 24) => (i32::from_le_bytes([0, b[0], b[1], b[2]]) >> 8) as f32 / 8_388_608.0,
                        (1, 32) => i32::from_le_bytes([b[0], b[1], b[2], b[3]]) as f32 / 2_147_483_648.0,
                        (3, 32) => f32::from_le_bytes([b[0], b[1], b[2], b[3]]),
                        _ => return Err(format!("The WAV format {format} with {bits} bits is not supported.")),
                    };
                }
                samples.push(sum / f32::from(channels));
            }
            return Ok(Decoded { samples, sample_rate: rate });
        }
        at = body + size + (size & 1);
    }
    Err("The WAV file has no data chunk.".into())
}

/// Linear resampling. Whisper and the speaker model get 16 kHz, which the host already writes, so this runs for odd input only.
pub fn resample(samples: &[f32], from: u32, to: u32) -> Vec<f32> {
    if from == to || samples.is_empty() {
        return samples.to_vec();
    }
    let ratio = f64::from(from) / f64::from(to);
    let out_len = (samples.len() as f64 / ratio).floor() as usize;
    (0..out_len)
        .map(|i| {
            let pos = i as f64 * ratio;
            let i0 = pos.floor() as usize;
            let frac = (pos - i0 as f64) as f32;
            let a = samples[i0];
            let b = samples[(i0 + 1).min(samples.len() - 1)];
            a + (b - a) * frac
        })
        .collect()
}

/// A WAV file as 16 kHz mono samples.
pub fn read_16k(path: &Path) -> Result<Vec<f32>, String> {
    let bytes = std::fs::read(path).map_err(|e| format!("Cannot read {}: {e}", path.display()))?;
    let decoded = decode(&bytes)?;
    Ok(resample(&decoded.samples, decoded.sample_rate, 16_000))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_is_written_reads_back() {
        let samples: Vec<f32> = (0..1600).map(|i| (i as f32 / 100.0).sin() * 0.5).collect();
        let decoded = decode(&encode_pcm16(&samples, 16_000)).unwrap();
        assert_eq!(decoded.sample_rate, 16_000);
        assert_eq!(decoded.samples.len(), 1600);
        for (a, b) in samples.iter().zip(&decoded.samples) {
            assert!((a - b).abs() < 1e-4);
        }
    }

    #[test]
    fn resampling_changes_the_length_by_the_ratio() {
        let out = resample(&vec![0.25; 44_100], 44_100, 16_000);
        assert!((out.len() as i64 - 16_000).abs() <= 1);
        assert!(out.iter().all(|&s| (s - 0.25).abs() < 1e-6));
    }

    #[test]
    fn stereo_is_mixed_to_one_channel_and_junk_is_refused() {
        let mut wav = encode_pcm16(&[0.5, -0.5, 0.25, 0.25], 16_000);
        // Make it two channels: frames are now (0.5, -0.5) and (0.25, 0.25).
        wav[22..24].copy_from_slice(&2u16.to_le_bytes());
        let decoded = decode(&wav).unwrap();
        assert_eq!(decoded.samples.len(), 2);
        assert!(decoded.samples[0].abs() < 1e-3 && (decoded.samples[1] - 0.25).abs() < 1e-3);
        assert!(decode(b"not a wav file at all").is_err());
    }
}
