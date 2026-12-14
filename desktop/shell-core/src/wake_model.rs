//! The speech model for "Hey <pet name>": whisper.cpp's English model, downloaded once after the person turns the feature on and
//! agrees to the size. The file is checked against a pinned SHA-256 before it is used, and it lives with the other speech models,
//! under the data folder. Nothing is bundled.

use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

/// The model the app uses. `tiny.en` is the smaller of the two: on the fixtures in `docs/wake-word-model.md` it woke on the phrase as
/// reliably as `base.en` and never on the sentences that merely contain the pet's name. See that file for the numbers.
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

/// Downloads `url` into the model's place. The bytes go to a `.part` file whose SHA-256 is compared with the pinned one, and only a
/// match is renamed into place, so a cut connection or a changed file never leaves a model that looks ready. `progress` gets the
/// bytes so far. `cancelled` is polled between chunks.
pub fn download(
    root: &Path,
    model: &Model,
    url: &str,
    progress: &mut dyn FnMut(u64),
    cancelled: &dyn Fn() -> bool,
) -> Result<(), String> {
    let target = model_path(root, model);
    let part = target.with_extension("part");
    fs::create_dir_all(target.parent().ok_or("The data folder is not valid.")?).map_err(|e| format!("Cannot create the models folder: {e}"))?;
    let response = ureq::get(url).call().map_err(|e| format!("The download failed: {e}"))?;
    let mut reader = response.into_reader();
    let mut file = File::create(&part).map_err(|e| format!("Cannot write the model: {e}"))?;
    let mut hash = Sha256::new();
    let mut buffer = vec![0u8; 256 * 1024];
    let mut total = 0u64;
    loop {
        if cancelled() {
            drop(file);
            let _ = fs::remove_file(&part);
            return Err("The download was cancelled.".into());
        }
        let n = reader.read(&mut buffer).map_err(|e| {
            let _ = fs::remove_file(&part);
            format!("The download broke: {e}")
        })?;
        if n == 0 {
            break;
        }
        hash.update(&buffer[..n]);
        file.write_all(&buffer[..n]).map_err(|e| format!("Cannot write the model: {e}"))?;
        total += n as u64;
        progress(total);
    }
    drop(file);
    let digest: String = hash.finalize().iter().map(|b| format!("{b:02x}")).collect();
    if digest != model.sha256 || total != model.bytes {
        let _ = fs::remove_file(&part);
        return Err("The downloaded file is not the model this app expects, so it was deleted.".into());
    }
    fs::rename(&part, &target).map_err(|e| format!("Cannot store the model: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read as _, Write as _};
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
        assert!(!model_path(root.path(), &model).with_extension("part").exists());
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
        assert!(!model_path(root.path(), &model).with_extension("part").exists());
    }

    #[test]
    fn cancelling_removes_the_partial_file() {
        let root = tempfile::tempdir().unwrap();
        let body = vec![1u8; 2_000_000];
        let model = test_model(&body);
        let url = serve(body);
        let error = download(root.path(), &model, &url, &mut |_| {}, &|| true).unwrap_err();
        assert!(error.contains("cancelled"));
        assert!(!model_path(root.path(), &model).with_extension("part").exists());
    }
}
