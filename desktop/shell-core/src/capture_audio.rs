//! Turns what a capture device delivers (any rate, any channel count, float or 16-bit) into what a meeting track holds: 16 kHz, one
//! channel, 16-bit samples. Pure logic with no device in it, so the capture of a fake source is a unit test. The devices are in the app
//! (the microphone through cpal, the app's audio through WASAPI process loopback on Windows) and in `linux_capture.rs`.

/// What a track holds.
pub const TRACK_RATE: u32 = 16_000;

/// The two tracks a call has, and the one a room has. The names are #1357's.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TrackKind {
    /// The microphone.
    Me,
    /// The other side: the chosen app's audio, or all system audio.
    Them,
    /// A room recorded with the microphone alone.
    Room,
}

impl TrackKind {
    pub fn wire(self) -> &'static str {
        match self {
            TrackKind::Me => "me",
            TrackKind::Them => "them",
            TrackKind::Room => "room",
        }
    }
}

/// Where a capture sends its 16 kHz mono samples. The recorder of #1357 implements it with the chunk writer and the outbox. Tests
/// implement it with a vector.
pub trait TrackSink: Send {
    fn write(&mut self, track: TrackKind, samples: &[i16]);
}

/// Converts interleaved input to 16 kHz mono 16-bit samples, a block at a time. It keeps its filter state between blocks, so a stream
/// cut into blocks of any size gives the same samples as one long block.
pub struct Resampler {
    channels: usize,
    /// The input rate: each output sample moves `position` on by this many sixteen-thousandths of an input sample.
    rate: i64,
    taps: Vec<f32>,
    /// The last `taps.len() - 1` mono samples of the previous block, then the unread ones.
    history: Vec<f32>,
    /// The position of the next output sample in `history`, in sixteen-thousandths of an input sample. Whole numbers, so blocks of
    /// any size land on the same samples.
    position: i64,
}

/// The length of the low-pass filter. 63 taps at the input rate remove what the 16 kHz output cannot hold, which is everything above
/// 8 kHz, so the output has no folded-back sound.
const TAPS: usize = 63;

impl Resampler {
    pub fn new(input_rate: u32, channels: u16) -> Self {
        let rate = input_rate.max(1) as i64;
        let cutoff = (0.45 * TRACK_RATE as f64 / rate as f64).min(0.5);
        let mid = (TAPS - 1) as f64 / 2.0;
        let mut taps: Vec<f32> = (0..TAPS)
            .map(|i| {
                let x = i as f64 - mid;
                let sinc = if x == 0.0 { 2.0 * cutoff } else { (2.0 * std::f64::consts::PI * cutoff * x).sin() / (std::f64::consts::PI * x) };
                // A Hann window.
                let window = 0.5 - 0.5 * (2.0 * std::f64::consts::PI * i as f64 / (TAPS - 1) as f64).cos();
                (sinc * window) as f32
            })
            .collect();
        let gain: f32 = taps.iter().sum();
        taps.iter_mut().for_each(|t| *t /= gain);
        Resampler { channels: channels.max(1) as usize, rate, taps, history: vec![0.0; TAPS - 1], position: ((TAPS - 1) / 2) as i64 * TRACK_RATE as i64 }
    }

    /// Adds interleaved float samples in -1.0..1.0 and returns the output samples that are complete.
    pub fn push_f32(&mut self, interleaved: &[f32]) -> Vec<i16> {
        let mono: Vec<f32> = interleaved.chunks(self.channels).map(|f| f.iter().sum::<f32>() / f.len() as f32).collect();
        self.push_mono(&mono)
    }

    /// Adds interleaved 16-bit samples.
    pub fn push_i16(&mut self, interleaved: &[i16]) -> Vec<i16> {
        let floats: Vec<f32> = interleaved.iter().map(|s| *s as f32 / 32768.0).collect();
        self.push_f32(&floats)
    }

    fn push_mono(&mut self, mono: &[f32]) -> Vec<i16> {
        self.history.extend_from_slice(mono);
        let mut out = Vec::new();
        let half = (TAPS - 1) / 2;
        // An output sample whose nearest input sample is `centre` needs the input from `centre - half` to `centre + half`.
        loop {
            let centre = ((self.position + TRACK_RATE as i64 / 2) / TRACK_RATE as i64) as usize;
            if centre + half >= self.history.len() {
                break;
            }
            let start = centre - half;
            let acc: f32 = self.taps.iter().zip(&self.history[start..start + TAPS]).map(|(t, s)| t * s).sum();
            out.push((acc.clamp(-1.0, 1.0) * 32767.0).round() as i16);
            self.position += self.rate;
        }
        // Drop what no later output needs.
        let keep_from = (((self.position + TRACK_RATE as i64 / 2) / TRACK_RATE as i64) as usize).saturating_sub((TAPS - 1) / 2);
        if keep_from > 0 {
            self.history.drain(..keep_from);
            self.position -= keep_from as i64 * TRACK_RATE as i64;
        }
        out
    }
}

/// The level of a block of samples for the meter, 0.0 to 1.0: the peak, which a speaking voice and a silent line tell apart.
pub fn level(samples: &[i16]) -> f32 {
    samples.iter().map(|s| (*s as i32).unsigned_abs()).max().map_or(0.0, |m| (m as f32 / 32768.0).min(1.0))
}

/// Reads little-endian 16-bit samples from bytes, keeping an odd trailing byte for the next call. `pw-record` and `parec` write the
/// raw samples to a pipe in blocks of any size.
#[derive(Default)]
pub struct RawReader {
    carry: Option<u8>,
}

impl RawReader {
    pub fn push(&mut self, bytes: &[u8]) -> Vec<i16> {
        let mut data: Vec<u8> = Vec::with_capacity(bytes.len() + 1);
        data.extend(self.carry.take());
        data.extend_from_slice(bytes);
        if data.len() % 2 == 1 {
            self.carry = data.pop();
        }
        data.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect()
    }
}

/// Adds several tracks sample by sample, for an app that plays through more than one stream. Shorter inputs count as silence.
pub fn mix(tracks: &[&[i16]]) -> Vec<i16> {
    let len = tracks.iter().map(|t| t.len()).max().unwrap_or(0);
    (0..len).map(|i| tracks.iter().map(|t| t.get(i).copied().unwrap_or(0) as i32).sum::<i32>().clamp(-32768, 32767) as i16).collect()
}

/// Keeps a track in step with the clock. A capture that delivers nothing for a while (a stream that paused, a device that stalled) would
/// make the track shorter than the meeting, and every later time in it early. `silence_needed` says how many zero samples to add.
pub struct TrackClock {
    written: u64,
}

impl TrackClock {
    /// A track this far behind the clock gets silence. Smaller gaps are jitter of the device's blocks.
    pub const TOLERANCE_SECS: f64 = 0.5;

    pub fn new() -> Self {
        TrackClock { written: 0 }
    }

    pub fn wrote(&mut self, samples: usize) {
        self.written += samples as u64;
    }

    /// The zero samples to write now, given the seconds since the track began, and counts them as written.
    pub fn silence_needed(&mut self, elapsed_secs: f64) -> usize {
        let due = (elapsed_secs * TRACK_RATE as f64) as u64;
        if due <= self.written || (due - self.written) as f64 / (TRACK_RATE as f64) < Self::TOLERANCE_SECS {
            return 0;
        }
        let gap = (due - self.written) as usize;
        self.written = due;
        gap
    }
}

impl Default for TrackClock {
    fn default() -> Self {
        Self::new()
    }
}
