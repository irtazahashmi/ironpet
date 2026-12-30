//! The speech model for "Hey <pet name>": whisper.cpp's English model, downloaded once after the person turns the feature on and
//! agrees to the size. The file is checked against a pinned SHA-256 before it is used, and it lives with the other speech models,
//! under the data folder. Nothing is bundled.

use std::fs;
use std::path::{Path, PathBuf};

use crate::model_download;

/// The model the app uses. `tiny.en` and `base.en` had the same false-wake count on the fixtures in `docs/wake-word-model.md`, and
/// `tiny.en` is half the size and twice as fast. See that file for the numbers.
pub const MODEL: Model = Model {
    name: "tiny.en",
    file: "ggml-tiny.en.bin",
    url: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-tiny.en.bin",
    bytes: 77_704_715,
    sha256: "921e4cf8686fdd993dcd081a5da5b6c365bfde1162e72b08d75ac75289920b1f",
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Model {
    pub name: &'static str,
    pub file: &'static str,
    pub url: &'static str,
    pub bytes: u64,
    pub sha256: &'static str,
}

/// "74 MB", as the approval shows it.
pub fn size_text(bytes: u64) -> String {
    format!("{} MB", (bytes as f64 / 1_048_576.0).round() as u64)
}

/// The data folder: `IRONPET_ROOT` when set, `%LOCALAPPDATA%\IronPet` on Windows, `~/.ironpet` elsewhere. It is where the host keeps
/// its speech models too.
pub fn data_root() -> Option<PathBuf> {
    if let Some(root) = std::env::var_os("IRONPET_ROOT").filter(|r| !r.is_empty()) {
        return Some(PathBuf::from(root));
    }
    if cfg!(windows) {
        return Some(PathBuf::from(std::env::var_os("LOCALAPPDATA")?).join("IronPet"));
    }
    Some(PathBuf::from(std::env::var_os("HOME")?).join(".ironpet"))
}

/// `<root>/speech-models/whisper/<file>`.
pub fn model_path(root: &Path, model: &Model) -> PathBuf {
    root.join("speech-models").join("whisper").join(model.file)
}

/// Whether the file is there with the pinned size. The hash was checked when it was downloaded, so a size check is enough here.
pub fn is_ready(root: &Path, model: &Model) -> bool {
    fs::metadata(model_path(root, model)).is_ok_and(|m| m.len() == model.bytes)
}

/// Removes the model.
pub fn delete(root: &Path, model: &Model) -> std::io::Result<()> {
    match fs::remove_file(model_path(root, model)) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e),
        _ => Ok(()),
    }
}

/// Downloads `url` into the model's place through `model_download`: the bytes go to a `.part` file whose SHA-256 is compared with the
/// pinned one, and only a match is renamed into place. `progress` gets the bytes so far. `cancelled` is polled between chunks.
pub fn download(
    root: &Path,
    model: &Model,
    url: &str,
    progress: &mut dyn FnMut(u64),
    cancelled: &dyn Fn() -> bool,
) -> Result<(), String> {
    let pinned = model_download::Pinned { url, bytes: model.bytes, sha256: model.sha256 };
    model_download::download(&model_path(root, model), &pinned, model_download::Partial::Discard, progress, cancelled)
}

#[cfg(test)]
mod tests {
    use super::*;
    use sha2::{Digest, Sha256};
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::thread;

    fn serve(body: Vec<u8>) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/m.bin", listener.local_addr().unwrap());
        thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buf = [0u8; 2048];
            let _ = stream.read(&mut buf);
            let head = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
            let _ = stream.write_all(head.as_bytes());
            let _ = stream.write_all(&body);
        });
        url
    }

    fn sha(bytes: &[u8]) -> String {
        Sha256::digest(bytes).iter().map(|b| format!("{b:02x}")).collect()
    }

    fn test_model(body: &[u8]) -> Model {
        // Leaking a few bytes in a test is how a 'static str is made from a computed hash.
        Model { name: "t", file: "ggml-t.bin", url: "", bytes: body.len() as u64, sha256: Box::leak(sha(body).into_boxed_str()) }
    }

    #[test]
    fn the_pinned_model_is_the_one_that_was_measured() {
        assert_eq!(MODEL.sha256.len(), 64);
        assert_eq!(size_text(MODEL.bytes), "74 MB");
    }

    #[test]
    fn a_matching_download_is_stored_with_the_speech_models() {
        let root = tempfile::tempdir().unwrap();
        let body = vec![7u8; 600_000];
        let model = test_model(&body);
        let url = serve(body.clone());
        let mut seen = 0;
        download(root.path(), &model, &url, &mut |n| seen = n, &|| false).unwrap();
        assert_eq!(seen, 600_000);
        assert!(is_ready(root.path(), &model));
        assert!(model_path(root.path(), &model).ends_with("speech-models/whisper/ggml-t.bin"));
        assert!(!model_download::part_path(&model_path(root.path(), &model)).exists());
        delete(root.path(), &model).unwrap();
        assert!(!is_ready(root.path(), &model));
    }

    #[test]
    fn a_file_with_another_hash_is_deleted_and_never_looks_ready() {
        let root = tempfile::tempdir().unwrap();
        let body = vec![7u8; 1000];
        let mut model = test_model(&body);
        let mut other = body.clone();
        other[0] = 8;
        model.sha256 = Box::leak(sha(&other).into_boxed_str());
        let url = serve(body);
        let error = download(root.path(), &model, &url, &mut |_| {}, &|| false).unwrap_err();
        assert!(error.contains("not the model"), "{error}");
        assert!(!is_ready(root.path(), &model));
        assert!(!model_download::part_path(&model_path(root.path(), &model)).exists());
    }

    #[test]
    fn cancelling_removes_the_partial_file() {
        let root = tempfile::tempdir().unwrap();
        let body = vec![1u8; 2_000_000];
        let model = test_model(&body);
        let url = serve(body);
        let error = download(root.path(), &model, &url, &mut |_| {}, &|| true).unwrap_err();
        assert!(error.contains("cancelled"));
        assert!(!model_download::part_path(&model_path(root.path(), &model)).exists());
    }
}
