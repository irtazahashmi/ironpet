//! Downloads one model file and checks it. The bytes go to a `.part` file next to the target. Only a file whose size and SHA-256
//! match the pinned values is renamed into place, so a cut connection or a changed file never leaves a model that looks ready.
//! The wake word model (`wake_model`) and the speech helper (`ironpet-speech`) both download through this module.

use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

/// What a file must be: where it comes from, how long it is and its SHA-256 in lower-case hex.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Pinned<'a> {
    pub url: &'a str,
    pub bytes: u64,
    pub sha256: &'a str,
}

/// The file that holds the bytes of `target` until they are checked.
pub fn part_path(target: &Path) -> PathBuf {
    let mut name = target.file_name().map(|n| n.to_os_string()).unwrap_or_default();
    name.push(".part");
    target.with_file_name(name)
}

/// How a cancelled or broken download leaves its `.part` file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Partial {
    /// Delete it. The next download starts again.
    Discard,
    /// Keep it, and let the next download ask the server only for the rest.
    Resume,
}

/// Downloads `pinned` to `target`. `progress` gets the bytes the file has so far, counting bytes kept from an earlier try. `cancelled`
/// is polled between chunks. A hash or size that differs deletes the `.part` file whatever `partial` says, because resuming it
/// would fail the same way.
pub fn download(
    target: &Path,
    pinned: &Pinned,
    partial: Partial,
    progress: &mut dyn FnMut(u64),
    cancelled: &dyn Fn() -> bool,
) -> Result<(), String> {
    let part = part_path(target);
    fs::create_dir_all(target.parent().ok_or("The data folder is not valid.")?).map_err(|e| format!("Cannot create the models folder: {e}"))?;
    let mut hash = Sha256::new();
    let mut total = 0u64;
    if partial == Partial::Resume {
        if let Ok(mut old) = File::open(&part) {
            let mut buffer = vec![0u8; 256 * 1024];
            loop {
                let n = old.read(&mut buffer).map_err(|e| format!("Cannot read the partial file: {e}"))?;
                if n == 0 {
                    break;
                }
                hash.update(&buffer[..n]);
                total += n as u64;
            }
        }
        if total >= pinned.bytes {
            // A partial file that is already too long is no use.
            let _ = fs::remove_file(&part);
            hash = Sha256::new();
            total = 0;
        }
    } else {
        let _ = fs::remove_file(&part);
    }
    // A stalled connection ends after a minute, so Cancel and Remove are never stuck behind a silent server.
    let agent = ureq::AgentBuilder::new()
        .timeout_connect(std::time::Duration::from_secs(20))
        .timeout_read(std::time::Duration::from_secs(60))
        .build();
    let mut request = agent.get(pinned.url);
    if total > 0 {
        request = request.set("Range", &format!("bytes={total}-"));
    }
    let response = request.call().map_err(|e| format!("The download failed: {e}"))?;
    if total > 0 && response.status() != 206 {
        // The server ignored the range and sends the whole file.
        hash = Sha256::new();
        total = 0;
    }
    let mut file = if total > 0 {
        OpenOptions::new().append(true).open(&part)
    } else {
        File::create(&part)
    }
    .map_err(|e| format!("Cannot write the model: {e}"))?;
    let mut reader = response.into_reader();
    let mut buffer = vec![0u8; 256 * 1024];
    progress(total);
    loop {
        if cancelled() {
            drop(file);
            if partial == Partial::Discard {
                let _ = fs::remove_file(&part);
            }
            return Err("The download was cancelled.".into());
        }
        let n = match reader.read(&mut buffer) {
            Ok(n) => n,
            Err(e) => {
                drop(file);
                if partial == Partial::Discard {
                    let _ = fs::remove_file(&part);
                }
                return Err(format!("The download broke: {e}"));
            }
        };
        if n == 0 {
            break;
        }
        total += n as u64;
        if total > pinned.bytes {
            // A server that sends more than the pinned size is not sending this model. Stop before it fills the disk.
            drop(file);
            let _ = fs::remove_file(&part);
            return Err("The downloaded file is not the model this app expects, so it was deleted.".into());
        }
        hash.update(&buffer[..n]);
        if let Err(e) = file.write_all(&buffer[..n]) {
            drop(file);
            if partial == Partial::Discard {
                let _ = fs::remove_file(&part);
            }
            return Err(format!("Cannot write the model: {e}"));
        }
        progress(total);
    }
    drop(file);
    let digest: String = hash.finalize().iter().map(|b| format!("{b:02x}")).collect();
    if digest != pinned.sha256 || total != pinned.bytes {
        let _ = fs::remove_file(&part);
        return Err("The downloaded file is not the model this app expects, so it was deleted.".into());
    }
    fs::rename(&part, target).map_err(|e| format!("Cannot store the model: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader};
    use std::net::TcpListener;
    use std::thread;

    /// A server that answers `requests` requests with `body`, and honours `Range: bytes=N-`.
    pub fn serve(body: Vec<u8>, requests: usize) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/m.bin", listener.local_addr().unwrap());
        thread::spawn(move || {
            for _ in 0..requests {
                let Ok((mut stream, _)) = listener.accept() else { return };
                let mut lines = BufReader::new(stream.try_clone().unwrap());
                let mut start = 0usize;
                loop {
                    let mut line = String::new();
                    if lines.read_line(&mut line).unwrap_or(0) == 0 || line == "\r\n" {
                        break;
                    }
                    if let Some(rest) = line.to_ascii_lowercase().strip_prefix("range: bytes=") {
                        start = rest.trim().trim_end_matches('-').parse().unwrap_or(0);
                    }
                }
                let slice = &body[start.min(body.len())..];
                let head = if start > 0 {
                    format!("HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", slice.len())
                } else {
                    format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", slice.len())
                };
                let _ = stream.write_all(head.as_bytes());
                let _ = stream.write_all(slice);
            }
        });
        url
    }

    fn sha(bytes: &[u8]) -> String {
        Sha256::digest(bytes).iter().map(|b| format!("{b:02x}")).collect()
    }

    #[test]
    fn a_matching_file_is_renamed_into_place() {
        let dir = tempfile::tempdir().unwrap();
        let body = vec![5u8; 700_000];
        let url = serve(body.clone(), 1);
        let hex = sha(&body);
        let target = dir.path().join("a").join("m.bin");
        let mut last = 0;
        download(&target, &Pinned { url: &url, bytes: 700_000, sha256: &hex }, Partial::Resume, &mut |n| last = n, &|| false).unwrap();
        assert_eq!(last, 700_000);
        assert_eq!(fs::read(&target).unwrap(), body);
        assert!(!part_path(&target).exists());
    }

    #[test]
    fn a_wrong_hash_leaves_no_file_and_no_partial() {
        let dir = tempfile::tempdir().unwrap();
        let body = vec![5u8; 1000];
        let url = serve(body, 1);
        let wrong = sha(b"something else");
        let target = dir.path().join("m.bin");
        let error = download(&target, &Pinned { url: &url, bytes: 1000, sha256: &wrong }, Partial::Resume, &mut |_| {}, &|| false).unwrap_err();
        assert!(error.contains("not the model"), "{error}");
        assert!(!target.exists());
        assert!(!part_path(&target).exists());
    }

    #[test]
    fn a_cancelled_download_resumes_from_the_bytes_it_kept() {
        let dir = tempfile::tempdir().unwrap();
        let body: Vec<u8> = (0..900_000u32).map(|i| (i % 251) as u8).collect();
        let url = serve(body.clone(), 2);
        let hex = sha(&body);
        let target = dir.path().join("m.bin");
        let pinned = Pinned { url: &url, bytes: body.len() as u64, sha256: &hex };
        let polls = std::cell::Cell::new(0);
        let error = download(&target, &pinned, Partial::Resume, &mut |_| {}, &|| {
            polls.set(polls.get() + 1);
            polls.get() > 2
        })
        .unwrap_err();
        assert!(error.contains("cancelled"));
        let kept = fs::metadata(part_path(&target)).unwrap().len();
        assert!(kept > 0 && kept < body.len() as u64, "kept {kept}");
        let mut first = None;
        download(&target, &pinned, Partial::Resume, &mut |n| {
            first.get_or_insert(n);
        }, &|| false)
        .unwrap();
        assert_eq!(first, Some(kept), "progress starts at the kept bytes");
        assert_eq!(fs::read(&target).unwrap(), body);
    }

    #[test]
    fn discard_removes_the_partial_file_on_cancel() {
        let dir = tempfile::tempdir().unwrap();
        let body = vec![1u8; 2_000_000];
        let url = serve(body.clone(), 1);
        let hex = sha(&body);
        let target = dir.path().join("m.bin");
        let error = download(&target, &Pinned { url: &url, bytes: 2_000_000, sha256: &hex }, Partial::Discard, &mut |_| {}, &|| true).unwrap_err();
        assert!(error.contains("cancelled"));
        assert!(!part_path(&target).exists());
    }
}
