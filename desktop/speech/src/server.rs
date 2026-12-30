//! The helper's protocol: one JSON object per line on stdin and on stdout. Every request has an `id` and an `op`. Audio goes by file
//! path, since the host and the helper share a computer. The answer to a request is one line with the same `id`, either
//! `{"id", "result": {...}}` or `{"id", "error": {"code", "message"}}`. A `download` first sends `{"id", "progress": {...}}` lines.
//!
//! The helper opens a network connection only for a `download` request, and only to the pinned URLs of `catalog`.

use std::collections::{HashMap, HashSet};
use std::io::{BufRead, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use ironpet_shell_core::model_download::{self, Partial};
use serde::Serialize;
use serde_json::{json, Value};

use crate::catalog;
use crate::whisper::Transcript;

/// A loaded model that nobody asked for in this long is dropped, so a server that dictated once does not keep gigabytes.
pub const IDLE_UNLOAD: Duration = Duration::from_secs(600);

/// The heavy work. `RealEngine` runs the models. Tests run a fake.
pub trait Engine: Send + 'static {
    fn transcribe(&mut self, model: &str, wav: &Path, prompt: Option<&str>) -> Result<Transcript, Failure>;
    /// Writes a 16-bit mono WAV to `out`.
    fn synthesize(&mut self, text: &str, voice: &str, speed: f32, lang: &str, out: &Path) -> Result<(), Failure>;
    /// One embedding per range, `None` for a range that is too short.
    fn embed(&mut self, wav: &Path, ranges: &[(f64, f64)]) -> Result<Vec<Option<Vec<f32>>>, Failure>;
    fn unload(&mut self);
    fn loaded(&self) -> Vec<&'static str>;
}

#[derive(Debug, Clone, PartialEq)]
pub struct Failure {
    pub code: &'static str,
    pub message: String,
}

impl Failure {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self { code, message: message.into() }
    }
    pub fn failed(message: impl Into<String>) -> Self {
        Self::new("failed", message)
    }
    pub fn not_set_up(model: &str) -> Self {
        Self::new("not_set_up", format!("The model {model} is not downloaded."))
    }
}

/// Whether this build can run the models here. The helper says so instead of crashing where ONNX Runtime has no build. macOS is
/// listed so the helper can be developed and tested on a Mac; no Mac build ships it and the Mac app never starts it.
pub fn supported() -> bool {
    cfg!(any(
        all(any(target_os = "windows", target_os = "linux"), target_arch = "x86_64"),
        all(any(target_os = "linux", target_os = "macos"), target_arch = "aarch64")
    ))
}

enum Job {
    Request(u64, Value),
    Unload,
}

struct Shared {
    out: Mutex<Box<dyn Write + Send>>,
    /// The flag of each running download, by model id.
    downloads: Mutex<HashMap<String, Arc<AtomicBool>>>,
    /// The ids of the downloads that ended with an error, so `status` shows `failed` until the next try.
    failed: Mutex<HashMap<String, String>>,
    root: PathBuf,
}

impl Shared {
    fn send(&self, value: &Value) {
        let mut out = self.out.lock().unwrap();
        let _ = writeln!(out, "{value}");
        let _ = out.flush();
    }

    fn answer(&self, id: u64, result: Result<Value, Failure>) {
        match result {
            Ok(result) => self.send(&json!({"id": id, "result": result})),
            Err(f) => self.send(&json!({"id": id, "error": {"code": f.code, "message": f.message}})),
        }
    }
}

#[derive(Serialize)]
struct ModelStatus {
    id: &'static str,
    state: &'static str,
    bytes: u64,
    bytes_on_disk: u64,
    message: Option<String>,
}

fn status(shared: &Shared, loaded: &[&'static str]) -> Value {
    let downloads = shared.downloads.lock().unwrap();
    let failed = shared.failed.lock().unwrap();
    let models: Vec<ModelStatus> = catalog::ALL
        .iter()
        .map(|m| {
            let (state, message) = if downloads.contains_key(m.id) {
                ("downloading", None)
            } else if m.is_ready(&shared.root) {
                ("ready", None)
            } else if let Some(message) = failed.get(m.id) {
                ("failed", Some(message.clone()))
            } else {
                ("notDownloaded", None)
            };
            ModelStatus { id: m.id, state, bytes: m.bytes(), bytes_on_disk: m.bytes_on_disk(&shared.root), message }
        })
        .collect();
    json!({"supported": supported(), "models": models, "loaded": loaded})
}

fn text<'a>(request: &'a Value, key: &str) -> Result<&'a str, Failure> {
    request.get(key).and_then(Value::as_str).ok_or_else(|| Failure::new("bad_request", format!("The request needs \"{key}\".")))
}

fn handle(engine: &mut dyn Engine, request: &Value) -> Result<Value, Failure> {
    if !supported() {
        return Err(Failure::new("unsupported", "On-device speech is not supported on this computer."));
    }
    match text(request, "op")? {
        "transcribe" => {
            let wav = PathBuf::from(text(request, "wav")?);
            let model = text(request, "model")?;
            let prompt = request.get("prompt").and_then(Value::as_str);
            let transcript = engine.transcribe(model, &wav, prompt)?;
            Ok(json!({"segments": transcript.segments, "language": transcript.language}))
        }
        "synthesize" => {
            let out = PathBuf::from(text(request, "out")?);
            let speed = request.get("speed").and_then(Value::as_f64).unwrap_or(1.0) as f32;
            engine.synthesize(text(request, "text")?, text(request, "voice")?, speed, request.get("lang").and_then(Value::as_str).unwrap_or("na"), &out)?;
            Ok(json!({"out": out}))
        }
        "embed" => {
            let wav = PathBuf::from(text(request, "wav")?);
            let ranges: Vec<(f64, f64)> = request
                .get("ranges")
                .and_then(Value::as_array)
                .ok_or_else(|| Failure::new("bad_request", "The request needs \"ranges\"."))?
                .iter()
                .map(|r| (r.get(0).and_then(Value::as_f64).unwrap_or(0.0), r.get(1).and_then(Value::as_f64).unwrap_or(0.0)))
                .collect();
            Ok(json!({"embeddings": engine.embed(&wav, &ranges)?}))
        }
        other => Err(Failure::new("bad_request", format!("Unknown request \"{other}\"."))),
    }
}

fn start_download(shared: &Arc<Shared>, id: u64, model_id: &str) -> Result<(), Failure> {
    let model = catalog::find(model_id).ok_or_else(|| Failure::new("bad_request", format!("There is no model \"{model_id}\".")))?;
    let cancel = Arc::new(AtomicBool::new(false));
    {
        let mut downloads = shared.downloads.lock().unwrap();
        if downloads.contains_key(model.id) {
            return Err(Failure::new("busy", format!("{} is already downloading.", model.id)));
        }
        downloads.insert(model.id.to_string(), cancel.clone());
    }
    shared.failed.lock().unwrap().remove(model.id);
    let shared = shared.clone();
    std::thread::spawn(move || {
        let total = model.bytes();
        let mut done_before = 0u64;
        let mut result = Ok(());
        let mut last = Instant::now() - Duration::from_secs(1);
        for file in model.files {
            let target = model.path(&shared.root, file.name);
            if std::fs::metadata(&target).is_ok_and(|m| m.len() == file.bytes) {
                done_before += file.bytes;
                continue;
            }
            let base = done_before;
            let outcome = model_download::download(&target, &file.pinned(), Partial::Resume, &mut |n| {
                if last.elapsed() >= Duration::from_millis(250) {
                    last = Instant::now();
                    shared.send(&json!({"id": id, "progress": {"bytes": base + n, "total": total, "file": file.name}}));
                }
            }, &|| cancel.load(Ordering::Relaxed));
            if let Err(e) = outcome {
                result = Err(e);
                break;
            }
            done_before += file.bytes;
        }
        shared.downloads.lock().unwrap().remove(model.id);
        match result {
            Ok(()) => shared.send(&json!({"id": id, "result": {"done": true, "id": model.id}})),
            Err(message) => {
                let cancelled = cancel.load(Ordering::Relaxed);
                if !cancelled {
                    shared.failed.lock().unwrap().insert(model.id.to_string(), message.clone());
                }
                shared.answer(id, Err(Failure::new(if cancelled { "cancelled" } else { "failed" }, message)));
            }
        }
    });
    Ok(())
}

fn remove_model(shared: &Shared, engine_unload: &mpsc::Sender<Job>, model_id: &str) -> Result<Value, Failure> {
    let model = catalog::find(model_id).ok_or_else(|| Failure::new("bad_request", format!("There is no model \"{model_id}\".")))?;
    if shared.downloads.lock().unwrap().contains_key(model.id) {
        return Err(Failure::new("busy", format!("{} is downloading.", model.id)));
    }
    // A loaded model holds its file open on Windows, so the worker drops them first.
    let _ = engine_unload.send(Job::Unload);
    std::thread::sleep(Duration::from_millis(50));
    let folder = model.folder(&shared.root);
    match std::fs::remove_dir_all(&folder) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(Failure::failed(format!("Cannot remove {}: {e}", model.id))),
    }
    shared.failed.lock().unwrap().remove(model.id);
    Ok(json!({"removed": model.id}))
}

/// Runs the protocol until `input` ends, which is when the host exits or closes the pipe. Downloads in progress are cancelled and
/// their partial files stay for the next try.
pub fn serve<R: BufRead>(input: R, output: Box<dyn Write + Send>, root: PathBuf, engine: impl Engine, idle_unload: Duration) {
    let shared = Arc::new(Shared { out: Mutex::new(output), downloads: Mutex::new(HashMap::new()), failed: Mutex::new(HashMap::new()), root });
    let (jobs, queue) = mpsc::channel::<Job>();
    let loaded: Arc<Mutex<Vec<&'static str>>> = Arc::new(Mutex::new(Vec::new()));
    let worker = {
        let shared = shared.clone();
        let loaded = loaded.clone();
        std::thread::spawn(move || {
            let mut engine = engine;
            let mut last_use = Instant::now();
            loop {
                match queue.recv_timeout(Duration::from_secs(5).min(idle_unload)) {
                    Ok(Job::Request(id, request)) => {
                        // A panic inside a model must answer this request, not leave it and the queue behind it waiting forever.
                        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| handle(&mut engine, &request)))
                            .unwrap_or_else(|_| Err(Failure::failed("The speech engine stopped unexpectedly.")));
                        shared.answer(id, result);
                        last_use = Instant::now();
                        *loaded.lock().unwrap() = engine.loaded();
                    }
                    Ok(Job::Unload) => {
                        engine.unload();
                        *loaded.lock().unwrap() = Vec::new();
                    }
                    Err(RecvTimeoutError::Timeout) => {
                        if !loaded.lock().unwrap().is_empty() && last_use.elapsed() >= idle_unload {
                            engine.unload();
                            *loaded.lock().unwrap() = Vec::new();
                        }
                    }
                    Err(RecvTimeoutError::Disconnected) => return,
                }
            }
        })
    };
    let mut seen: HashSet<u64> = HashSet::new();
    for line in input.lines() {
        let Ok(line) = line else { break };
        if line.trim().is_empty() {
            continue;
        }
        let Ok(request) = serde_json::from_str::<Value>(&line) else {
            shared.send(&json!({"id": null, "error": {"code": "bad_request", "message": "The line is not JSON."}}));
            continue;
        };
        let Some(id) = request.get("id").and_then(Value::as_u64) else {
            shared.send(&json!({"id": null, "error": {"code": "bad_request", "message": "The request has no numeric id."}}));
            continue;
        };
        seen.insert(id);
        let op = request.get("op").and_then(Value::as_str).unwrap_or("");
        match op {
            "status" => shared.answer(id, Ok(status(&shared, &loaded.lock().unwrap()))),
            "unload" => {
                let _ = jobs.send(Job::Unload);
                shared.answer(id, Ok(json!({"unloaded": true})));
            }
            "cancel" => {
                let target = request.get("target").and_then(Value::as_str).unwrap_or("");
                let found = shared.downloads.lock().unwrap().get(target).map(|c| c.store(true, Ordering::Relaxed)).is_some();
                shared.answer(id, Ok(json!({"cancelled": found})));
            }
            "download" => match text(&request, "model").and_then(|m| start_download(&shared, id, m)) {
                Ok(()) => {}
                Err(f) => shared.answer(id, Err(f)),
            },
            "remove" => {
                let result = text(&request, "model").and_then(|m| remove_model(&shared, &jobs, m));
                shared.answer(id, result);
            }
            _ => {
                let _ = jobs.send(Job::Request(id, request));
            }
        }
    }
    for cancel in shared.downloads.lock().unwrap().values() {
        cancel.store(true, Ordering::Relaxed);
    }
    drop(jobs);
    let _ = worker.join();
    // Give a cancelled download a moment to close its file.
    for _ in 0..40 {
        if shared.downloads.lock().unwrap().is_empty() {
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[derive(Clone, Default)]
    struct Sink(Arc<Mutex<Vec<u8>>>);
    impl Write for Sink {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(buf);
            Ok(buf.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    #[derive(Default)]
    struct Fake {
        calls: Arc<Mutex<Vec<String>>>,
        loaded: bool,
    }
    impl Engine for Fake {
        fn transcribe(&mut self, model: &str, wav: &Path, prompt: Option<&str>) -> Result<Transcript, Failure> {
            self.calls.lock().unwrap().push(format!("transcribe {model} {} {:?}", wav.display(), prompt));
            if model == "whisper-turbo" {
                return Err(Failure::not_set_up(model));
            }
            self.loaded = true;
            Ok(Transcript {
                segments: vec![crate::whisper::Segment { start: 0.0, end: 1.5, text: "hello".into(), no_speech_prob: 0.01, avg_logprob: -0.2 }],
                language: "en".into(),
            })
        }
        fn synthesize(&mut self, text: &str, voice: &str, speed: f32, lang: &str, out: &Path) -> Result<(), Failure> {
            self.calls.lock().unwrap().push(format!("synthesize {text} {voice} {speed} {lang}"));
            std::fs::write(out, b"RIFF").map_err(|e| Failure::failed(e.to_string()))
        }
        fn embed(&mut self, _: &Path, ranges: &[(f64, f64)]) -> Result<Vec<Option<Vec<f32>>>, Failure> {
            Ok(ranges.iter().map(|r| if r.1 - r.0 >= 1.0 { Some(vec![1.0, 0.0]) } else { None }).collect())
        }
        fn unload(&mut self) {
            self.calls.lock().unwrap().push("unload".into());
            self.loaded = false;
        }
        fn loaded(&self) -> Vec<&'static str> {
            if self.loaded { vec!["whisper-small"] } else { vec![] }
        }
    }

    fn run(lines: &[Value], root: &Path) -> (Vec<Value>, Vec<String>) {
        let calls = Arc::new(Mutex::new(Vec::new()));
        let sink = Sink::default();
        let input = lines.iter().map(|l| l.to_string()).collect::<Vec<_>>().join("\n");
        serve(Cursor::new(input), Box::new(sink.clone()), root.to_path_buf(), Fake { calls: calls.clone(), loaded: false }, IDLE_UNLOAD);
        let out = String::from_utf8(sink.0.lock().unwrap().clone()).unwrap();
        let mut answers: Vec<Value> = out.lines().map(|l| serde_json::from_str(l).unwrap()).collect();
        answers.sort_by_key(|a| a["id"].as_u64().unwrap_or(u64::MAX));
        let calls = calls.lock().unwrap().clone();
        (answers, calls)
    }

    #[test]
    fn transcribe_returns_segments_and_language() {
        let dir = tempfile::tempdir().unwrap();
        let (answers, calls) = run(&[json!({"id": 1, "op": "transcribe", "wav": "/tmp/a.wav", "model": "whisper-small", "prompt": "Kubernetes"})], dir.path());
        if !supported() {
            assert_eq!(answers[0]["error"]["code"], "unsupported");
            return;
        }
        assert_eq!(answers[0]["result"]["language"], "en");
        assert_eq!(answers[0]["result"]["segments"][0]["text"], "hello");
        assert_eq!(answers[0]["result"]["segments"][0]["no_speech_prob"].as_f64().unwrap() as f32, 0.01);
        assert_eq!(calls[0], "transcribe whisper-small /tmp/a.wav Some(\"Kubernetes\")");
    }

    #[test]
    fn a_model_that_is_not_downloaded_answers_not_set_up() {
        if !supported() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let (answers, _) = run(&[json!({"id": 2, "op": "transcribe", "wav": "/tmp/a.wav", "model": "whisper-turbo"})], dir.path());
        assert_eq!(answers[0]["error"]["code"], "not_set_up");
    }

    #[test]
    fn bad_requests_get_an_error_and_do_not_stop_the_loop() {
        let dir = tempfile::tempdir().unwrap();
        let out = Sink::default();
        let input = "not json\n{\"op\":\"status\"}\n{\"id\":3,\"op\":\"status\"}\n{\"id\":4,\"op\":\"transcribe\"}\n{\"id\":5,\"op\":\"dance\"}\n";
        serve(Cursor::new(input), Box::new(out.clone()), dir.path().to_path_buf(), Fake::default(), IDLE_UNLOAD);
        let text = String::from_utf8(out.0.lock().unwrap().clone()).unwrap();
        let answers: Vec<Value> = text.lines().map(|l| serde_json::from_str(l).unwrap()).collect();
        assert_eq!(answers.iter().filter(|a| a["error"]["code"] == "bad_request").count(), 4 - usize::from(!supported()) * 2);
        let status = answers.iter().find(|a| a["id"] == 3).unwrap();
        assert_eq!(status["result"]["models"].as_array().unwrap().len(), catalog::ALL.len());
        assert!(status["result"]["models"].as_array().unwrap().iter().all(|m| m["state"] == "notDownloaded" && m["bytes_on_disk"] == 0));
    }

    #[test]
    fn synthesize_and_embed_pass_their_fields_on() {
        if !supported() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let out = dir.path().join("o.wav");
        let (answers, calls) = run(
            &[
                json!({"id": 1, "op": "synthesize", "text": "Hi.", "voice": "M1", "speed": 1.25, "lang": "de", "out": out}),
                json!({"id": 2, "op": "embed", "wav": "/tmp/x.wav", "ranges": [[0.0, 2.0], [3.0, 3.2]]}),
            ],
            dir.path(),
        );
        assert!(out.exists());
        assert_eq!(calls[0], "synthesize Hi. M1 1.25 de");
        assert_eq!(answers[1]["result"]["embeddings"], json!([[1.0, 0.0], null]));
    }

    #[test]
    fn status_reads_the_state_from_the_files_and_remove_deletes_them() {
        let dir = tempfile::tempdir().unwrap();
        let model = &catalog::SPEAKERS;
        let folder = model.folder(dir.path());
        std::fs::create_dir_all(&folder).unwrap();
        // A file with the wrong size is not ready. A partial file counts as bytes on disk.
        std::fs::write(folder.join(model.files[0].name), b"short").unwrap();
        std::fs::write(model_download::part_path(&folder.join("other")), b"x").unwrap();
        let (answers, _) = run(&[json!({"id": 1, "op": "status"})], dir.path());
        let speakers = answers[0]["result"]["models"].as_array().unwrap().iter().find(|m| m["id"] == "speakers").unwrap().clone();
        assert_eq!(speakers["state"], "notDownloaded");
        let (answers, _) = run(&[json!({"id": 1, "op": "remove", "model": "speakers"}), json!({"id": 2, "op": "remove", "model": "nope"})], dir.path());
        assert_eq!(answers[0]["result"]["removed"], "speakers");
        assert_eq!(answers[1]["error"]["code"], "bad_request");
        assert!(!folder.exists());
    }

    #[test]
    fn idle_models_are_unloaded_after_the_idle_time() {
        if !supported() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let calls = Arc::new(Mutex::new(Vec::new()));
        let sink = Sink::default();
        let (tx, rx) = std::sync::mpsc::channel::<String>();
        struct Feed(std::sync::mpsc::Receiver<String>, Vec<u8>);
        impl std::io::Read for Feed {
            fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
                if self.1.is_empty() {
                    match self.0.recv() {
                        Ok(line) => self.1 = (line + "\n").into_bytes(),
                        Err(_) => return Ok(0),
                    }
                }
                let n = buf.len().min(self.1.len());
                buf[..n].copy_from_slice(&self.1[..n]);
                self.1.drain(..n);
                Ok(n)
            }
        }
        let calls2 = calls.clone();
        let root = dir.path().to_path_buf();
        let handle = std::thread::spawn(move || {
            serve(std::io::BufReader::new(Feed(rx, Vec::new())), Box::new(sink), root, Fake { calls: calls2, loaded: false }, Duration::from_millis(200));
        });
        tx.send(json!({"id": 1, "op": "transcribe", "wav": "/tmp/a.wav", "model": "whisper-small"}).to_string()).unwrap();
        std::thread::sleep(Duration::from_millis(1500));
        assert_eq!(calls.lock().unwrap().last().map(String::as_str), Some("unload"));
        drop(tx);
        handle.join().unwrap();
    }
}
