//! The Linux capture against stand-ins for the tools: shell scripts that write raw samples the way `pw-record` and `parec` do.
#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use ironpet_shell_core::capture_audio::{TrackKind, TrackSink};
use ironpet_shell_core::linux_capture::{commands, read_streams, Capture, ProbeError, Source, Tools};

#[derive(Default)]
struct Collect {
    got: Vec<(TrackKind, Vec<i16>)>,
}

impl TrackSink for Collect {
    fn write(&mut self, track: TrackKind, samples: &[i16]) {
        self.got.push((track, samples.to_vec()));
    }
}

/// Held while a test writes a stand-in script and while a test starts a program. The tests run on parallel threads. A thread that
/// forks holds a copy of every open file descriptor until its exec, so a script that another thread is still writing is "busy"
/// (ETXTBSY, os error 26) when its own test executes it. One lock around the write and around each start rules that out.
static EXEC: Mutex<()> = Mutex::new(());

fn exec_lock() -> MutexGuard<'static, ()> {
    EXEC.lock().unwrap_or_else(|e| e.into_inner())
}

fn script(dir: &Path, name: &str, body: &str) -> std::path::PathBuf {
    let _lock = exec_lock();
    let path = dir.join(name);
    std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

fn start(tools: &Tools, source: &Source, track: TrackKind, sink: Arc<Mutex<Collect>>) -> std::io::Result<Capture> {
    let _lock = exec_lock();
    Capture::start(tools, source, track, sink)
}

fn locked<T>(run: impl FnOnce() -> T) -> T {
    let _lock = exec_lock();
    run()
}

#[test]
fn an_app_is_recorded_by_stream_serial_at_the_track_format() {
    let tools = Tools::default();
    let cmds = commands(&tools, &Source::App { serials: vec![60, 61] });
    assert_eq!(cmds.len(), 2);
    assert_eq!(cmds[0].1, ["--target", "60", "--rate", "16000", "--channels", "1", "--format", "s16", "-"]);
    assert_eq!(cmds[1].1[1], "61");
}

#[test]
fn all_system_audio_uses_the_sink_monitor_of_the_sound_server() {
    let tools = Tools::default();
    let pw = commands(&tools, &Source::AllSystemAudio { pipewire: true });
    assert!(pw[0].1.contains(&"stream.capture.sink=true".to_string()) && !pw[0].1.contains(&"--target".to_string()));
    let pa = commands(&tools, &Source::AllSystemAudio { pipewire: false });
    assert_eq!(pa[0].0, Path::new("parec"));
    assert!(pa[0].1.contains(&"--device=@DEFAULT_MONITOR@".to_string()) && pa[0].1.contains(&"--rate=16000".to_string()));
}

#[test]
fn samples_from_the_tool_reach_the_sink_as_the_track_and_the_tool_is_stopped() {
    let dir = tempfile::tempdir().unwrap();
    // 1600 samples of value 258 (bytes 02 01), then a long sleep: the tool keeps running until it is stopped.
    let record = script(dir.path(), "pw-record", "head -c 3200 /dev/zero | tr '\\000' '\\002' ; exec sleep 30");
    let tools = Tools { pw_record: record, ..Tools::default() };
    let sink = Arc::new(Mutex::new(Collect::default()));
    let capture = start(&tools, &Source::App { serials: vec![7] }, TrackKind::Them, sink.clone()).unwrap();
    std::thread::sleep(Duration::from_millis(600));
    let started = std::time::Instant::now();
    capture.stop();
    assert!(started.elapsed() < Duration::from_secs(5), "stop does not wait for the tool's sleep");
    let got = &sink.lock().unwrap().got;
    assert!(got.iter().all(|(t, _)| *t == TrackKind::Them));
    let all: Vec<i16> = got.iter().flat_map(|(_, s)| s.iter().copied()).collect();
    assert!(all.len() >= 1600, "{}", all.len());
    assert!(all[..1600].iter().all(|s| *s == 0x0202), "{:?}", &all[..4]);
}

#[test]
fn a_tool_that_cannot_start_is_an_error_and_leaves_nothing_running() {
    let tools = Tools { pw_record: "/nonexistent/pw-record".into(), ..Tools::default() };
    let sink = Arc::new(Mutex::new(Collect::default()));
    assert!(start(&tools, &Source::AllSystemAudio { pipewire: true }, TrackKind::Them, sink.clone()).is_err());
    assert!(sink.lock().unwrap().got.is_empty());
}

#[test]
fn a_stalled_tool_leaves_the_track_in_step_with_the_clock() {
    let dir = tempfile::tempdir().unwrap();
    let record = script(dir.path(), "pw-record", "exec sleep 30");
    let tools = Tools { pw_record: record, ..Tools::default() };
    let sink = Arc::new(Mutex::new(Collect::default()));
    let capture = start(&tools, &Source::AllSystemAudio { pipewire: true }, TrackKind::Them, sink.clone()).unwrap();
    std::thread::sleep(Duration::from_millis(1300));
    capture.stop();
    let total: usize = sink.lock().unwrap().got.iter().map(|(_, s)| s.len()).sum();
    assert!((total as i64 - 20_800).abs() < 6_000, "about 1.3 seconds of silence, got {total} samples");
}

#[test]
fn pw_dump_is_read_and_a_missing_or_broken_one_is_told_apart() {
    let dir = tempfile::tempdir().unwrap();
    let fixture = format!("{}/tests/fixtures/pw_dump.json", env!("CARGO_MANIFEST_DIR"));
    let good = script(dir.path(), "good", &format!("cat {fixture}"));
    let broken = script(dir.path(), "broken", "echo not json");
    let failing = script(dir.path(), "failing", "exit 1");
    let with = |p: &Path| Tools { pw_dump: p.into(), ..Tools::default() };
    assert_eq!(locked(|| read_streams(&with(&good))).unwrap().len(), 7);
    assert_eq!(locked(|| read_streams(&with(&broken))), Err(ProbeError::Unreadable));
    assert_eq!(locked(|| read_streams(&with(&failing))), Err(ProbeError::NoPipeWire));
    assert_eq!(locked(|| read_streams(&with(Path::new("/nonexistent/pw-dump")))), Err(ProbeError::NoPipeWire));
}
