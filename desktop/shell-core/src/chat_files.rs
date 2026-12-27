//! Files that come from the server into the chat. A file is saved under a name that is safe on every system, carries the mark that says
//! it came from elsewhere, and is opened by the system's program only when its type is a known data type. Any other file is shown
//! selected in its folder.

use std::ffi::OsString;
use std::io;
use std::path::{Path, PathBuf};

/// Only these types open with the system's program. Any other file is shown in its folder.
const OPENABLE: &[&str] = &[
    "png", "jpg", "jpeg", "gif", "webp", "bmp", "tif", "tiff", "heic", "heif", "pdf", "txt", "md", "markdown", "log", "json", "docx", "xlsx",
    "pptx", "odt", "ods", "odp", "mp3", "m4a", "wav", "aac", "flac", "ogg", "opus", "mp4", "mov", "m4v", "webm",
];

/// The line the chat shows after a file was shown in its folder.
pub const SHOWN_IN_FOLDER_NOTE: &str = "Shown in its folder. Only pictures, PDFs, text, documents, audio and video open from the chat.";

/// What the chat does with a saved file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FileAction {
    Open,
    ShowInFolder,
}

/// The action for a file, decided on the extension of its saved name, in any letter case. A name with no extension is shown in its folder.
pub fn action_for(path: &Path) -> FileAction {
    let known = path
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| OPENABLE.iter().any(|allowed| e.eq_ignore_ascii_case(allowed)));
    if known {
        FileAction::Open
    } else {
        FileAction::ShowInFolder
    }
}

fn is_bidi_control(c: char) -> bool {
    matches!(c, '\u{200E}' | '\u{200F}' | '\u{061C}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}')
}

fn is_reserved_stem(stem: &str) -> bool {
    let stem = stem.trim_end_matches([' ', '.']);
    let upper = stem.to_uppercase();
    if matches!(upper.as_str(), "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$") {
        return true;
    }
    let numbered = upper.strip_prefix("COM").or_else(|| upper.strip_prefix("LPT"));
    numbered.is_some_and(|n| {
        let mut chars = n.chars();
        matches!((chars.next(), chars.next()), (Some('0'..='9' | '\u{00B9}' | '\u{00B2}' | '\u{00B3}'), None))
    })
}

/// The name a file of a message is saved under. The server sends the name, so only its last part counts and it cannot leave the
/// folder. The rest is the same on every system: no trailing dots or spaces, no characters Windows refuses (which also ends a stream
/// name such as `a.txt:b`), no control or direction characters, and a device name such as `CON` gets a `_` in front.
pub fn safe_name(server_name: &str) -> OsString {
    let last = server_name.trim_end_matches(['/', '\\']).rsplit(['/', '\\']).next().unwrap_or("");
    let mut name: String = last
        .chars()
        .filter(|c| !is_bidi_control(*c))
        .map(|c| if c.is_control() || matches!(c, '<' | '>' | ':' | '"' | '|' | '?' | '*') { '_' } else { c })
        .collect();
    name.truncate(name.trim_end_matches(['.', ' ']).len());
    if name.is_empty() || name == ".." {
        return "picture".into();
    }
    if is_reserved_stem(name.split('.').next().unwrap_or("")) {
        name.insert(0, '_');
    }
    name.into()
}

/// Saves `bytes` in a new folder of `base` under the safe form of `server_name`. `guessed_extension` is added when the name has none.
/// The mark that the file came from elsewhere is written before the path is returned, so a file the person can click always has it.
pub fn save(base: &Path, server_name: &str, bytes: &[u8], guessed_extension: Option<&str>) -> io::Result<PathBuf> {
    let mut path = base.join(crate::chat::new_client_id());
    std::fs::create_dir_all(&path)?;
    path.push(safe_name(server_name));
    if path.extension().is_none() {
        if let Some(extension) = guessed_extension.filter(|e| e.chars().all(|c| c.is_ascii_alphanumeric())) {
            path.set_extension(extension);
        }
    }
    std::fs::write(&path, bytes)?;
    mark_downloaded(&path);
    Ok(path)
}

/// Marks a file as one that came from the internet, so the system asks before it runs it. A failure is not an error: some folders
/// cannot hold the mark.
fn mark_downloaded(path: &Path) {
    #[cfg(windows)]
    {
        let mut stream = path.as_os_str().to_os_string();
        stream.push(":Zone.Identifier");
        let _ = std::fs::write(stream, "[ZoneTransfer]\r\nZoneId=3\r\n");
    }
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::ffi::OsStrExt;
        let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
        let value = format!("0083;{stamp:x};ironpet;");
        if let Ok(path) = std::ffi::CString::new(path.as_os_str().as_bytes()) {
            // SAFETY: both strings are NUL-terminated and outlive the call, and `value` is passed with its exact length.
            unsafe {
                libc::setxattr(path.as_ptr(), c"com.apple.quarantine".as_ptr(), value.as_ptr().cast(), value.len(), 0, 0);
            }
        }
    }
    #[cfg(not(any(windows, target_os = "macos")))]
    let _ = path;
}

/// Opens the file with the system's program when its type is a known data type, and otherwise shows it selected in its folder. Returns
/// what it did. This is the only call that hands a file from the server to the system.
pub fn open_or_show(path: &Path) -> FileAction {
    let action = action_for(path);
    match action {
        FileAction::Open => system_open(path),
        FileAction::ShowInFolder => system_show(path),
    }
    action
}

#[cfg(windows)]
pub(crate) fn system_open(path: &Path) {
    use std::os::windows::ffi::OsStrExt;
    let wide = |s: &std::ffi::OsStr| s.encode_wide().chain(Some(0)).collect::<Vec<u16>>();
    let verb = wide("open".as_ref());
    let file = wide(path.as_os_str());
    // SAFETY: both strings are NUL-terminated and outlive the call; the other pointers are null, which the function accepts.
    unsafe {
        windows_sys::Win32::UI::Shell::ShellExecuteW(std::ptr::null_mut(), verb.as_ptr(), file.as_ptr(), std::ptr::null(), std::ptr::null(), windows_sys::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL);
    }
}

#[cfg(windows)]
fn system_show(path: &Path) {
    use std::os::windows::process::CommandExt;
    // `raw_arg`, because `arg` would quote the whole `/select,...` text, which explorer does not read.
    let _ = std::process::Command::new("explorer").raw_arg(format!("/select,\"{}\"", path.display())).spawn();
}

#[cfg(target_os = "macos")]
pub(crate) fn system_open(path: &Path) {
    let _ = std::process::Command::new("open").arg("--").arg(path).spawn();
}

#[cfg(target_os = "macos")]
fn system_show(path: &Path) {
    let _ = std::process::Command::new("open").arg("-R").arg("--").arg(path).spawn();
}

#[cfg(not(any(windows, target_os = "macos")))]
pub(crate) fn system_open(path: &Path) {
    let _ = std::process::Command::new("xdg-open").arg(path).spawn();
}

#[cfg(not(any(windows, target_os = "macos")))]
fn system_show(path: &Path) {
    let folder = path.parent().unwrap_or(path);
    let _ = std::process::Command::new("xdg-open").arg(folder).spawn();
}

#[cfg(test)]
mod tests {
    use super::*;

    const OPEN: &[&str] = OPENABLE;

    const SHOWN: &[&str] = &[
        "exe", "bat", "cmd", "com", "ps1", "psm1", "vbs", "vbe", "js", "jse", "wsf", "wsh", "hta", "lnk", "url", "scf", "msi", "msp", "scr", "cpl",
        "reg", "jar", "appref-ms", "library-ms", "search-ms", "settingcontent-ms", "html", "htm", "svg", "xml", "rtf", "csv", "iso", "img",
        "vhd", "zip", "docm", "dotm", "xlsm", "xltm", "xlam", "pptm", "potm", "ppsm", "ppam", "sldm", "doc", "xls", "ppt", "command",
        "terminal", "tool", "workflow", "webloc", "fileloc", "inetloc", "app", "pkg", "dmg", "desktop", "sh", "run", "appimage",
    ];

    fn mixed(s: &str) -> String {
        s.chars().enumerate().map(|(i, c)| if i % 2 == 0 { c.to_ascii_uppercase() } else { c }).collect()
    }

    fn decision(server_name: &str) -> FileAction {
        action_for(Path::new(&safe_name(server_name)))
    }

    #[test]
    fn only_known_data_types_open() {
        for ext in OPEN {
            for name in [format!("file.{ext}"), format!("file.{}", ext.to_uppercase()), format!("file.{}", mixed(ext))] {
                assert_eq!(decision(&name), FileAction::Open, "{name}");
            }
        }
        assert_eq!(OPEN.len(), 33);
    }

    #[test]
    fn other_types_and_names_without_a_type_show_in_their_folder() {
        for ext in SHOWN {
            for name in [format!("file.{ext}"), format!("file.{}", ext.to_uppercase()), format!("file.{}", mixed(ext))] {
                assert_eq!(decision(&name), FileAction::ShowInFolder, "{name}");
            }
        }
        for name in ["EXE", "file", "Makefile", ".png", "run.Bat", "run.LNK", "run.PS1"] {
            assert_eq!(decision(name), FileAction::ShowInFolder, "{name}");
        }
    }

    #[test]
    fn saved_names_are_safe_on_windows() {
        for name in [
            "report.pdf.exe", "notes.txt.bat", "run.bat.", "run.bat ", "run.bat. . ", "notes.txt:run.exe", "a.txt::$DATA", "CON", "LPT9",
            "run\u{202E}txt.bat", "a<b>.bat", "x.b\u{0}at",
        ] {
            assert_eq!(decision(name), FileAction::ShowInFolder, "{name:?}");
        }
        let saved = |s: &str| safe_name(s).into_string().unwrap();
        assert_eq!(saved("run.bat."), "run.bat");
        assert_eq!(saved("run.bat. . "), "run.bat");
        assert_eq!(saved("notes.txt:run.exe"), "notes.txt_run.exe");
        assert_eq!(saved("a.txt::$DATA"), "a.txt__$DATA");
        assert_eq!(saved("CON"), "_CON");
        assert_eq!(saved("nul.txt"), "_nul.txt");
        assert_eq!(saved("COM1.pdf"), "_COM1.pdf");
        assert_eq!(saved("LPT9"), "_LPT9");
        assert_eq!(saved("com10.txt"), "com10.txt");
        assert_eq!(saved("a<>:\"|?*b.txt"), "a_______b.txt");
        assert_eq!(saved("a\u{1}b\u{7f}.txt"), "a_b_.txt");
        for bidi in ['\u{202E}', '\u{202D}', '\u{2066}', '\u{2067}', '\u{2068}', '\u{2069}', '\u{200E}', '\u{200F}'] {
            assert_eq!(saved(&format!("a{bidi}b.txt")), "ab.txt");
        }
        // The type is read from the name as saved, so a direction character cannot hide it.
        assert_eq!(saved("photo\u{202E}fdp.exe"), "photofdp.exe");
        assert_eq!(decision("photo\u{202E}fdp.exe"), FileAction::ShowInFolder);
        assert_eq!(saved(". ."), "picture");
    }

    #[test]
    fn a_file_is_saved_under_the_last_part_of_the_name_the_host_sent() {
        assert_eq!(safe_name("report.pdf"), "report.pdf");
        assert_eq!(safe_name("../x"), "x");
        assert_eq!(safe_name("../../etc/passwd"), "passwd");
        assert_eq!(safe_name("/abs/path/a.log"), "a.log");
        assert_eq!(safe_name("C:\\Users\\me\\a.log"), "a.log");
        assert_eq!(safe_name(".."), "picture");
        assert_eq!(safe_name("a/.."), "picture");
        assert_eq!(safe_name(""), "picture");
    }

    #[test]
    fn a_saved_file_lands_in_its_own_folder_and_gets_the_guessed_type() {
        let dir = tempfile::tempdir().unwrap();
        let first = save(dir.path(), "../shot", b"x", Some("png")).unwrap();
        let second = save(dir.path(), "shot.txt", b"y", Some("png")).unwrap();
        assert_eq!(first.file_name().unwrap(), "shot.png");
        assert_eq!(second.file_name().unwrap(), "shot.txt");
        assert!(first.starts_with(dir.path()) && first.parent() != second.parent());
        assert_eq!(std::fs::read(&first).unwrap(), b"x");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_saved_file_carries_the_quarantine_mark_on_macos() {
        let dir = tempfile::tempdir().unwrap();
        let path = save(dir.path(), "a.txt", b"x", None).unwrap();
        let out = std::process::Command::new("xattr").arg("-p").arg("com.apple.quarantine").arg(&path).output().unwrap();
        assert!(out.status.success(), "the attribute is missing");
        assert!(String::from_utf8_lossy(&out.stdout).starts_with("0083;"));
    }

    #[cfg(windows)]
    #[test]
    fn a_saved_file_carries_the_zone_mark_on_windows() {
        let dir = tempfile::tempdir().unwrap();
        let path = save(dir.path(), "a.txt", b"x", None).unwrap();
        let mut stream = path.into_os_string();
        stream.push(":Zone.Identifier");
        assert_eq!(std::fs::read_to_string(stream).unwrap(), "[ZoneTransfer]\r\nZoneId=3\r\n");
    }

    /// Runs on the Windows machine with `cargo test -p ironpet-shell-core --locked -- --ignored saved_files_open_by_type_on_windows`.
    #[cfg(windows)]
    #[test]
    #[ignore = "starts programs on a Windows machine"]
    fn saved_files_open_by_type_on_windows() {
        use std::time::{Duration, Instant};
        let running = || -> Vec<String> {
            let out = std::process::Command::new("tasklist").args(["/FO", "CSV", "/NH"]).output().unwrap();
            String::from_utf8_lossy(&out.stdout)
                .lines()
                .filter(|l| l.contains("\"explorer.exe\"") || l.contains("\"notepad.exe\""))
                .filter_map(|l| l.split("\",\"").nth(1).map(str::to_string))
                .collect()
        };
        let before = running();
        let dir = tempfile::tempdir().unwrap();
        let batch = b"@echo ran> \"%~dp0marker.txt\"\r\n";
        let powershell = b"'ran' | Out-File \"$PSScriptRoot\\marker.txt\"\r\n";
        let mut markers = Vec::new();
        let cases: [(&str, &[u8], FileAction); 9] = [
            ("harmless.bat", batch, FileAction::ShowInFolder),
            ("HARMLESS.BAT", batch, FileAction::ShowInFolder),
            ("harmless.cmd", batch, FileAction::ShowInFolder),
            ("harmless.ps1", powershell, FileAction::ShowInFolder),
            ("harmless.txt.bat", batch, FileAction::ShowInFolder),
            ("harmless.bat.", batch, FileAction::ShowInFolder),
            ("harmless.bat ", batch, FileAction::ShowInFolder),
            ("harmless.docm", batch, FileAction::ShowInFolder),
            ("harmless.txt", b"harmless", FileAction::Open),
        ];
        for (name, bytes, expected) in cases {
            let path = save(dir.path(), name, bytes, None).unwrap();
            let mut stream = path.clone().into_os_string();
            stream.push(":Zone.Identifier");
            let mark = std::fs::read_to_string(&stream).unwrap_or_default();
            assert!(mark.contains("ZoneId=3"), "{name}: no mark");
            let done = open_or_show(&path);
            assert_eq!(done, expected, "{name}");
            println!("{name:?} saved as {:?}: {}", path.file_name().unwrap(), if done == FileAction::Open { "opened" } else { "shown in folder" });
            markers.push((name, path.with_file_name("marker.txt")));
        }
        // The control: the system's own open call runs a batch file, which proves the check would see one that runs.
        let control = dir.path().join("control");
        std::fs::create_dir_all(&control).unwrap();
        std::fs::write(control.join("harmless.bat"), batch).unwrap();
        system_open(&control.join("harmless.bat"));
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(10) && !control.join("marker.txt").exists() {
            std::thread::sleep(Duration::from_millis(250));
        }
        let control_ran = control.join("marker.txt").exists();
        std::thread::sleep(Duration::from_secs(10).saturating_sub(start.elapsed()));
        let ran: Vec<_> = markers.iter().filter(|(_, m)| m.exists()).map(|(n, _)| *n).collect();
        // Close what the check started, before any assertion can end the test.
        for pid in running().into_iter().filter(|p| !before.contains(p)) {
            let _ = std::process::Command::new("taskkill").args(["/F", "/PID", &pid]).output();
        }
        assert!(control_ran, "the control did not run, so this check proves nothing");
        assert!(ran.is_empty(), "these ran: {ran:?}");
        println!("control ran: {control_ran}; none of the saved files ran");
    }
}
