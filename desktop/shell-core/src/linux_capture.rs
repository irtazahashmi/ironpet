//! Records one app's audio, or all system audio, on Linux through the command line tools of PipeWire (`pw-record`) and, when PipeWire is
//! not the sound server, PulseAudio (`parec`). No audio library is linked. Each tool writes raw 16 kHz mono 16-bit samples to a pipe,
//! which is the format of a track, so nothing is converted here. The microphone is not recorded here: it stays on cpal on both systems.
//!
//! `pw-record --target <serial>` is the form that records one stream. It works from PipeWire 0.3.44, the first release whose `--target`
//! takes an `object.serial` (older ones take only a node id or name). The picker reads the serial from `pw-dump`.

use std::io::Read;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use crate::call_apps::{parse_pw_dump, AudioStream};
use crate::capture_audio::{RawReader, TrackClock, TrackKind, TrackSink, TRACK_RATE};

/// The tools, by name or path. Tests give stand-ins.
#[derive(Debug, Clone)]
pub struct Tools {
    pub pw_dump: PathBuf,
    pub pw_record: PathBuf,
    pub parec: PathBuf,
}

impl Default for Tools {
    fn default() -> Self {
        Tools { pw_dump: "pw-dump".into(), pw_record: "pw-record".into(), parec: "parec".into() }
    }
}

/// What to record.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Source {
    /// The output streams of one app, by `object.serial`. More than one means the app plays through several streams (a browser with
    /// several tabs). Each is recorded and the samples are added.
    App { serials: Vec<u64> },
    /// What the default output plays. `pipewire` picks `pw-record`, otherwise `parec` records the default sink's monitor.
    AllSystemAudio { pipewire: bool },
}

/// The program and arguments for each process a source needs.
pub fn commands(tools: &Tools, source: &Source) -> Vec<(PathBuf, Vec<String>)> {
    let rate = TRACK_RATE.to_string();
    match source {
        Source::App { serials } => serials
            .iter()
            .map(|serial| {
                let args = ["--target", &serial.to_string(), "--rate", &rate, "--channels", "1", "--format", "s16", "-"];
                (tools.pw_record.clone(), args.iter().map(|a| a.to_string()).collect())
            })
            .collect(),
        Source::AllSystemAudio { pipewire: true } => {
            // `stream.capture.sink` makes the stream record what a sink plays, the default sink when no target is given.
            let args = ["-P", "stream.capture.sink=true", "--rate", &rate, "--channels", "1", "--format", "s16", "-"];
            vec![(tools.pw_record.clone(), args.iter().map(|a| a.to_string()).collect())]
        }
        Source::AllSystemAudio { pipewire: false } => {
            let args = [format!("--rate={rate}"), "--channels=1".into(), "--format=s16le".into(), "--device=@DEFAULT_MONITOR@".into(), "--raw".into()];
            vec![(tools.parec.clone(), args.to_vec())]
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum ProbeError {
    /// `pw-dump` is not installed or did not run.
    NoPipeWire,
    /// `pw-dump` ran and gave text that is not a list of objects.
    Unreadable,
}

/// Runs `pw-dump` and reads the streams. It runs only when asked: every 3 seconds while meetings are on for the call detector, and once
/// when the picker opens.
pub fn read_streams(tools: &Tools) -> Result<Vec<AudioStream>, ProbeError> {
    let output = Command::new(&tools.pw_dump).stdin(Stdio::null()).stderr(Stdio::null()).output().map_err(|_| ProbeError::NoPipeWire)?;
    if !output.status.success() {
        return Err(ProbeError::NoPipeWire);
    }
    parse_pw_dump(&String::from_utf8_lossy(&output.stdout)).map_err(|_| ProbeError::Unreadable)
}

/// Whether a PulseAudio server answers to `parec`, for the fallback. A short run of `parec` with no device would block, so this asks the
/// tool for its version only: PipeWire's compatible server and the PulseAudio daemon both serve `parec`.
pub fn parec_exists(tools: &Tools) -> bool {
    Command::new(&tools.parec).arg("--version").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).status().is_ok_and(|s| s.success())
}

/// A running capture of one source into one track. Dropping it stops it.
pub struct Capture {
    stop: Arc<AtomicBool>,
    children: Arc<Mutex<Vec<Child>>>,
    threads: Vec<JoinHandle<()>>,
}

/// How often the mixer hands the samples it holds to the sink.
const MIX_INTERVAL: Duration = Duration::from_millis(100);

impl Capture {
    /// Starts the processes for `source` and sends their samples to `sink` as `track`. Fails when a tool cannot start, with nothing left
    /// running.
    pub fn start(tools: &Tools, source: &Source, track: TrackKind, sink: Arc<Mutex<dyn TrackSink>>) -> std::io::Result<Capture> {
        let stop = Arc::new(AtomicBool::new(false));
        let children: Arc<Mutex<Vec<Child>>> = Arc::new(Mutex::new(Vec::new()));
        let queues: Arc<Mutex<Vec<Vec<i16>>>> = Arc::new(Mutex::new(Vec::new()));
        let mut threads = Vec::new();
        for (program, args) in commands(tools, source) {
            let mut child = match Command::new(&program).args(&args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn() {
                Ok(child) => child,
                Err(e) => {
                    stop.store(true, Ordering::SeqCst);
                    for mut started in children.lock().unwrap().drain(..) {
                        let _ = started.kill();
                        let _ = started.wait();
                    }
                    return Err(e);
                }
            };
            let mut out = child.stdout.take().expect("piped");
            let index = {
                let mut q = queues.lock().unwrap();
                q.push(Vec::new());
                q.len() - 1
            };
            children.lock().unwrap().push(child);
            let (queues, stop) = (queues.clone(), stop.clone());
            threads.push(std::thread::spawn(move || {
                let (mut reader, mut buffer) = (RawReader::default(), [0u8; 8192]);
                while !stop.load(Ordering::SeqCst) {
                    match out.read(&mut buffer) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            let samples = reader.push(&buffer[..n]);
                            queues.lock().unwrap()[index].extend(samples);
                        }
                    }
                }
            }));
        }
        let (stop2, queues2) = (stop.clone(), queues.clone());
        threads.push(std::thread::spawn(move || {
            let (started, mut clock) = (Instant::now(), TrackClock::new());
            loop {
                let stopping = stop2.load(Ordering::SeqCst);
                std::thread::sleep(if stopping { Duration::ZERO } else { MIX_INTERVAL });
                let mixed = {
                    let mut q = queues2.lock().unwrap();
                    let slices: Vec<&[i16]> = q.iter().map(|v| v.as_slice()).collect();
                    let mixed = crate::capture_audio::mix(&slices);
                    q.iter_mut().for_each(Vec::clear);
                    mixed
                };
                let mut block = mixed;
                clock.wrote(block.len());
                let gap = if stopping { 0 } else { clock.silence_needed(started.elapsed().as_secs_f64()) };
                if gap > 0 {
                    block.extend(std::iter::repeat_n(0, gap));
                }
                if !block.is_empty() {
                    sink.lock().unwrap().write(track, &block);
                }
                if stopping {
                    break;
                }
            }
        }));
        Ok(Capture { stop, children, threads })
    }

    /// Stops the processes and waits for the last samples to reach the sink.
    pub fn stop(mut self) {
        self.shutdown();
    }

    fn shutdown(&mut self) {
        // The readers see the pipe close once the processes are gone. The mixer thread hands over what it holds and ends.
        for mut child in self.children.lock().unwrap().drain(..) {
            let _ = child.kill();
            let _ = child.wait();
        }
        self.stop.store(true, Ordering::SeqCst);
        for thread in self.threads.drain(..) {
            let _ = thread.join();
        }
    }
}

impl Drop for Capture {
    fn drop(&mut self) {
        self.shutdown();
    }
}
