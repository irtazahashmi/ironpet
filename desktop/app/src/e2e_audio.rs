//! The test-only audio source of the end-to-end check, compiled only with the `e2e-hooks` feature. With `IRONPET_E2E_AUDIO=<folder>` a
//! recording on this computer reads `mic.wav` (the microphone) and `them.wav` (the app) from that folder in place of the devices. The
//! files are made-up audio. The source feeds one second of audio every 100 ms, ten times as fast as a call, and then stays silent, so a
//! check of a few minutes of audio takes a few tens of seconds. A release build has no such code.

use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{channel, Receiver};
use std::sync::Arc;
use std::time::Duration;

use ironpet_shell_core::voice::{parse_wav, to_i16, SAMPLE_RATE};

use crate::meeting_client::Sources;
use crate::voice_io::MicEvent;

struct Stop(Arc<AtomicBool>);

impl Drop for Stop {
    fn drop(&mut self) {
        self.0.store(true, Ordering::SeqCst);
    }
}

fn feed(path: &Path) -> Result<(Receiver<MicEvent>, Stop), String> {
    let bytes = std::fs::read(path).map_err(|e| format!("Cannot read the test audio {}: {e}", path.display()))?;
    let samples = to_i16(&parse_wav(&bytes)?.to_mono(SAMPLE_RATE));
    let (tx, rx) = channel();
    let stop = Arc::new(AtomicBool::new(false));
    let flag = stop.clone();
    std::thread::spawn(move || {
        for block in samples.chunks(SAMPLE_RATE as usize) {
            if flag.load(Ordering::SeqCst) || tx.send(MicEvent::Samples(block.to_vec())).is_err() {
                return;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        // After the file the source keeps sending silence, as a microphone does, until the recording stops.
        while !flag.load(Ordering::SeqCst) {
            if tx.send(MicEvent::Samples(vec![0; SAMPLE_RATE as usize / 10])).is_err() {
                return;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
    });
    Ok((rx, Stop(stop)))
}

/// `with_them` is true for a recording with an app.
pub fn open(dir: &Path, with_them: bool) -> Result<Sources, String> {
    let (mic, mic_stop) = feed(&dir.join("mic.wav"))?;
    let mut guards: Vec<Box<dyn std::any::Any + Send>> = vec![Box::new(mic_stop)];
    let them = if with_them {
        let (rx, stop) = feed(&dir.join("them.wav"))?;
        guards.push(Box::new(stop));
        Some(rx)
    } else {
        None
    };
    Ok(Sources { mic, them, _guards: guards })
}
