//! The file tools of "Commands and files": `files_read`, `files_write`, `files_edit`, `files_list` and `files_search`. A port of the
//! Mac's `RemoteFileTools` with the same arguments, limits and texts. They read and write anywhere this user can, with no folder or
//! secret-file limit. Every function answers the text for the agent, or the reason the call failed (`Failure`).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use regex::{Regex, RegexBuilder};
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};

use super::paths::{self, Flavor};

pub const DEFAULT_LINES: usize = 2000;
pub const MAX_REPLY_BYTES: usize = 256 * 1024;
pub const MAX_FILE_BYTES: u64 = 32 * 1024 * 1024;
pub const MAX_LIST_ENTRIES: usize = 1000;
pub const MAX_DEPTH: usize = 5;
pub const MAX_MATCHES: usize = 200;
pub const MAX_SEARCH_FILE_BYTES: u64 = 2 * 1024 * 1024;
/// How many files the read ledger remembers. It is memory only, so a restart means the agent reads again before it edits.
const LEDGER_LIMIT: usize = 4096;

pub use super::Failure;

type Outcome = Result<String, Failure>;

fn fail<T>(message: impl Into<String>) -> Result<T, Failure> {
    Err(Failure(message.into()))
}

/// What the agent has read: the SHA-256 of each file it read or wrote, by pairing and resolved path. `files_edit` refuses a file that
/// is not here or whose bytes differ.
#[derive(Default)]
pub struct Ledger {
    hashes: Mutex<HashMap<(String, String), String>>,
}

impl Ledger {
    pub fn record(&self, key: &str, path: &str, hash: String) {
        let mut hashes = self.hashes.lock().unwrap_or_else(|e| e.into_inner());
        if hashes.len() >= LEDGER_LIMIT && !hashes.contains_key(&(key.to_string(), path.to_string())) {
            hashes.clear();
        }
        hashes.insert((key.to_string(), path.to_string()), hash);
    }

    pub fn hash(&self, key: &str, path: &str) -> Option<String> {
        self.hashes.lock().unwrap_or_else(|e| e.into_inner()).get(&(key.to_string(), path.to_string())).cloned()
    }

    /// Forgets what the agent of one pairing read.
    pub fn forget(&self, key: &str) {
        self.hashes.lock().unwrap_or_else(|e| e.into_inner()).retain(|(k, _), _| k != key);
    }
}

fn hash_of(data: &[u8]) -> String {
    Sha256::digest(data).iter().map(|b| format!("{b:02x}")).collect()
}

/// The `path` argument as a real path, plus how it reads in a reply.
pub struct Target {
    pub real: PathBuf,
    pub shown: String,
}

pub fn resolve(arguments: &Map<String, Value>, key: &str) -> Result<Target, Failure> {
    resolve_for(arguments, key, Flavor::current(), paths::home_dir().as_deref())
}

pub fn resolve_for(arguments: &Map<String, Value>, key: &str, flavor: Flavor, home: Option<&str>) -> Result<Target, Failure> {
    let raw = match arguments.get(key).and_then(Value::as_str) {
        Some(raw) if !raw.is_empty() => raw,
        _ => return fail(format!("{key} is required")),
    };
    let absolute = paths::parse(raw, home, flavor, key).map_err(Failure)?;
    let real = paths::resolve(&absolute);
    let shown = paths::display(&real);
    Ok(Target { real, shown })
}

fn is_text(data: &[u8]) -> bool {
    !data[..data.len().min(8192)].contains(&0) && std::str::from_utf8(data).is_ok()
}

/// The text of a file, or a failure for a missing, large or binary file.
fn load(target: &Target, tool: &str) -> Result<(Vec<u8>, String), Failure> {
    let metadata = match std::fs::metadata(&target.real) {
        Ok(m) => m,
        Err(_) => return fail(format!("no file at {}", target.shown)),
    };
    if metadata.is_dir() {
        return fail(format!("{} is a folder; use files_list", target.shown));
    }
    if !metadata.is_file() {
        return fail(format!("{tool} reads regular files only; {} is not one", target.shown));
    }
    if metadata.len() > MAX_FILE_BYTES {
        return fail(format!("{tool} does not read files over {} MiB", MAX_FILE_BYTES / 1_048_576));
    }
    let data = read_capped(&target.real).map_err(|_| Failure(format!("could not read {}", target.shown)))?;
    if data.len() as u64 > MAX_FILE_BYTES {
        return fail(format!("{tool} does not read files over {} MiB", MAX_FILE_BYTES / 1_048_576));
    }
    if !is_text(&data) {
        return fail(format!("{tool} reads text files only; {} is binary", target.shown));
    }
    let text = String::from_utf8(data.clone()).map_err(|_| Failure(format!("{tool} reads text files only; {} is binary", target.shown)))?;
    Ok((data, text))
}

/// The file's bytes, at most one more than the read limit, so a file that grew after its size was checked cannot fill the memory.
fn read_capped(path: &Path) -> std::io::Result<Vec<u8>> {
    use std::io::Read;
    let mut data = Vec::new();
    std::fs::File::open(path)?.take(MAX_FILE_BYTES.max(MAX_SEARCH_FILE_BYTES) + 1).read_to_end(&mut data)?;
    Ok(data)
}

fn integer(arguments: &Map<String, Value>, key: &str) -> Option<i64> {
    let value = arguments.get(key)?;
    value.as_i64().or_else(|| value.as_f64().map(|f| f as i64))
}

// MARK: files_read

/// `{path, offset?, limit?}`. The reply starts with "lines a-b of N". It is cut at 256 KiB and says so.
pub fn read(arguments: &Map<String, Value>, key: &str, ledger: &Ledger) -> Outcome {
    let target = resolve(arguments, "path")?;
    read_target(&target, arguments, key, ledger)
}

pub fn read_target(target: &Target, arguments: &Map<String, Value>, key: &str, ledger: &Ledger) -> Outcome {
    let (data, text) = load(target, "files_read")?;
    ledger.record(key, &target.real.to_string_lossy(), hash_of(&data));
    let offset = integer(arguments, "offset").unwrap_or(1);
    let limit = integer(arguments, "limit").unwrap_or(DEFAULT_LINES as i64);
    if offset < 1 {
        return fail("offset starts at 1");
    }
    if limit < 1 {
        return fail("limit must be at least 1");
    }
    let (offset, limit) = (offset as usize, limit as usize);
    let mut lines: Vec<&str> = text.split('\n').collect();
    if lines.last() == Some(&"") {
        lines.pop();
    }
    let total = lines.len();
    if total == 0 {
        return Ok("lines 0-0 of 0\n".into());
    }
    if offset > total {
        return fail(format!("offset {offset} is past the end; {} has {total} lines", target.shown));
    }
    let last = total.min(offset.saturating_add(limit) - 1);
    let mut body = lines[(offset - 1)..last].join("\n");
    let mut cut = false;
    if body.len() > MAX_REPLY_BYTES {
        let mut end = MAX_REPLY_BYTES;
        while !body.is_char_boundary(end) {
            end -= 1;
        }
        body.truncate(end);
        cut = true;
    }
    let mut reply = format!("lines {offset}-{last} of {total}\n{body}");
    if cut {
        reply += &format!("\n[the reply is cut at {} KiB; read on with a larger offset]", MAX_REPLY_BYTES / 1024);
    }
    Ok(reply)
}

// MARK: files_write

/// Writes `data` to `path` atomically: a file next to it is written and renamed over it, and the file's permissions stay.
fn store(data: &[u8], path: &Path) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let permissions = std::fs::metadata(path).ok().map(|m| m.permissions());
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let nonce = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    let temp = path.with_file_name(format!(".{name}.ironpet-{}-{nonce:x}.tmp", std::process::id()));
    let result = (|| {
        use std::io::Write;
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
            // The new file starts with the old file's mode, so its content is never readable more widely than before.
            options.mode(permissions.as_ref().map_or(0o666, |p| p.mode() & 0o7777));
        }
        let mut file = options.open(&temp)?;
        file.write_all(data)?;
        drop(file);
        if let Some(permissions) = permissions {
            let _ = std::fs::set_permissions(&temp, permissions);
        }
        std::fs::rename(&temp, path)
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    result
}

/// `{path, content}`. Creates the parent folders, writes atomically and keeps the file's permissions.
pub fn write(arguments: &Map<String, Value>, key: &str, ledger: &Ledger) -> Outcome {
    let target = resolve(arguments, "path")?;
    let Some(content) = arguments.get("content").and_then(Value::as_str) else {
        return fail("content is required");
    };
    if target.real.is_dir() {
        return fail(format!("{} is a folder", target.shown));
    }
    let data = content.as_bytes();
    if let Err(e) = store(data, &target.real) {
        return fail(format!("could not write {}: {e}", target.shown));
    }
    ledger.record(key, &target.real.to_string_lossy(), hash_of(data));
    Ok(format!("Wrote {} bytes to {}", data.len(), target.shown))
}

// MARK: files_edit

/// `{path, old_text, new_text, replace_all?}`. Needs the file to be read, and unchanged since.
pub fn edit(arguments: &Map<String, Value>, key: &str, ledger: &Ledger) -> Outcome {
    let target = resolve(arguments, "path")?;
    let old = match arguments.get("old_text").and_then(Value::as_str) {
        Some(old) if !old.is_empty() => old,
        _ => return fail("old_text is required and cannot be empty"),
    };
    let Some(new) = arguments.get("new_text").and_then(Value::as_str) else {
        return fail("new_text is required");
    };
    if old == new {
        return fail("old_text and new_text are the same");
    }
    let replace_all = arguments.get("replace_all").and_then(Value::as_bool).unwrap_or(false);
    let real = target.real.to_string_lossy().into_owned();
    let Some(known) = ledger.hash(key, &real) else {
        return fail(format!("read {} with files_read before you edit it", target.shown));
    };
    let (data, text) = load(&target, "files_edit")?;
    if hash_of(&data) != known {
        return fail(format!("{} changed since you read it; read it again before you edit", target.shown));
    }
    let count = text.matches(old).count();
    if count == 0 {
        return fail(format!("old_text was not found in {}", target.shown));
    }
    if count > 1 && !replace_all {
        return fail(format!("old_text was found {count} times in {}; add surrounding text to make it unique, or set replace_all to true", target.shown));
    }
    let updated = if replace_all { text.replace(old, new) } else { text.replacen(old, new, 1) };
    if let Err(e) = store(updated.as_bytes(), &target.real) {
        return fail(format!("could not write {}: {e}", target.shown));
    }
    ledger.record(key, &real, hash_of(updated.as_bytes()));
    let places = if replace_all { count } else { 1 };
    Ok(format!("Edited {}: replaced {places} place{}", target.shown, if replace_all && count != 1 { "s" } else { "" }))
}

// MARK: files_list

/// `YYYY-MM-DDTHH:MM:SSZ` for a Unix time, as the Mac's `ISO8601DateFormatter` writes it.
pub fn iso8601(seconds: i64) -> String {
    let days = seconds.div_euclid(86_400);
    let rest = seconds.rem_euclid(86_400);
    // Days since 1970-01-01 to a civil date (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if month <= 2 { year + 1 } else { year };
    format!("{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z", rest / 3600, rest % 3600 / 60, rest % 60)
}

/// `{path, depth?}`. One line per entry: type (`d`, `f`, `l`), size in bytes, modified time (UTC) and the path under the folder.
pub fn list(arguments: &Map<String, Value>) -> Outcome {
    let target = resolve(arguments, "path")?;
    let depth = integer(arguments, "depth").unwrap_or(1).clamp(1, MAX_DEPTH as i64) as usize;
    if !target.real.is_dir() {
        return fail(format!("no folder at {}", target.shown));
    }
    let mut lines: Vec<String> = Vec::new();
    let mut cut = false;
    fn walk(folder: &Path, prefix: &str, level: usize, depth: usize, lines: &mut Vec<String>, cut: &mut bool) {
        if *cut {
            return;
        }
        let Ok(entries) = std::fs::read_dir(folder) else { return };
        let mut names: Vec<std::ffi::OsString> = entries.filter_map(|e| e.ok().map(|e| e.file_name())).collect();
        names.sort();
        for name in names {
            if lines.len() >= MAX_LIST_ENTRIES {
                *cut = true;
                return;
            }
            let full = folder.join(&name);
            let metadata = std::fs::symlink_metadata(&full).ok();
            let file_type = metadata.as_ref().map(|m| m.file_type());
            let kind = match file_type {
                Some(t) if t.is_dir() => "d",
                Some(t) if t.is_symlink() => "l",
                _ => "f",
            };
            let size = metadata.as_ref().map(|m| m.len()).unwrap_or(0);
            let modified = metadata
                .as_ref()
                .and_then(|m| m.modified().ok())
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| iso8601(d.as_secs() as i64))
                .unwrap_or_else(|| "-".into());
            let shown = name.to_string_lossy();
            lines.push(format!("{kind} {} {modified} {prefix}{shown}{}", if kind == "d" { "-".to_string() } else { size.to_string() }, if kind == "d" { "/" } else { "" }));
            if kind == "d" && level < depth {
                walk(&full, &format!("{prefix}{shown}/"), level + 1, depth, lines, cut);
            }
        }
    }
    walk(&target.real, "", 1, depth, &mut lines, &mut cut);
    let mut reply = if lines.is_empty() { format!("{} is empty", target.shown) } else { lines.join("\n") };
    if cut {
        reply += &format!("\n[the list is cut at {MAX_LIST_ENTRIES} entries; list a deeper folder]");
    }
    Ok(reply)
}

// MARK: files_search

/// A glob with a `/` matches the path under the folder, one without matches the file name. `*` stays inside a name, `**` crosses
/// folders, `?` is one character. `**/` also matches no folder at all, so `**/*.rs` finds a file at the top of the searched folder.
fn glob_regex(glob: &str) -> Result<Regex, regex::Error> {
    let chars: Vec<char> = glob.chars().collect();
    let mut out = String::from("^");
    let mut i = 0;
    while i < chars.len() {
        match chars[i] {
            '*' if chars.get(i + 1) == Some(&'*') => {
                if chars.get(i + 2) == Some(&'/') {
                    out += "(.*/)?";
                    i += 3;
                } else {
                    out += ".*";
                    i += 2;
                }
                continue;
            }
            '*' => out += "[^/]*",
            '?' => out += "[^/]",
            c => out += &regex::escape(&c.to_string()),
        }
        i += 1;
    }
    out.push('$');
    Regex::new(&out)
}

/// `{pattern, path, glob?, ignore_case?}`. Lines as `path:line: text`. Skips `.git`, binary files and files over 2 MiB.
pub fn search(arguments: &Map<String, Value>) -> Outcome {
    let pattern = match arguments.get("pattern").and_then(Value::as_str) {
        Some(p) if !p.is_empty() => p,
        _ => return fail("pattern is required"),
    };
    let target = resolve(arguments, "path")?;
    let ignore_case = arguments.get("ignore_case").and_then(Value::as_bool).unwrap_or(false);
    let regex = RegexBuilder::new(pattern)
        .case_insensitive(ignore_case)
        .size_limit(10 << 20)
        .build()
        .map_err(|e| Failure(format!("pattern is not a valid regular expression: {e}")))?;
    let glob = arguments.get("glob").and_then(Value::as_str).filter(|g| !g.is_empty());
    let glob_re = match glob {
        Some(g) => Some(glob_regex(g).map_err(|_| Failure("glob is not valid".into()))?),
        None => None,
    };
    if !target.real.exists() {
        return fail(format!("nothing at {}", target.shown));
    }
    let mut files: Vec<PathBuf> = Vec::new();
    if target.real.is_dir() {
        let mut stack = vec![(target.real.clone(), String::new())];
        while let Some((folder, prefix)) = stack.pop() {
            let Ok(entries) = std::fs::read_dir(&folder) else { continue };
            for entry in entries.filter_map(Result::ok) {
                let name = entry.file_name().to_string_lossy().into_owned();
                let relative = format!("{prefix}{name}");
                let Ok(file_type) = entry.file_type() else { continue };
                if file_type.is_dir() {
                    if name != ".git" {
                        stack.push((entry.path(), format!("{relative}/")));
                    }
                    continue;
                }
                // A symlink to a folder is not entered, and one to a file is read.
                if entry.path().is_dir() {
                    continue;
                }
                if let (Some(re), Some(g)) = (&glob_re, glob) {
                    let subject = if g.contains('/') { relative.as_str() } else { name.as_str() };
                    if !re.is_match(subject) {
                        continue;
                    }
                }
                files.push(entry.path());
            }
        }
        files.sort();
    } else {
        files.push(target.real.clone());
    }
    let mut matches: Vec<String> = Vec::new();
    let mut cut = false;
    'files: for file in files {
        let Ok(metadata) = std::fs::metadata(&file) else { continue };
        if !metadata.is_file() || metadata.len() > MAX_SEARCH_FILE_BYTES {
            continue;
        }
        let Ok(data) = read_capped(&file) else { continue };
        if !is_text(&data) {
            continue;
        }
        let Ok(text) = String::from_utf8(data) else { continue };
        let shown = paths::display(&file);
        for (index, line) in text.split('\n').enumerate() {
            if regex.is_match(line) {
                if matches.len() >= MAX_MATCHES {
                    cut = true;
                    break 'files;
                }
                let line = if line.chars().count() > 300 { format!("{}\u{2026}", line.chars().take(300).collect::<String>()) } else { line.to_string() };
                matches.push(format!("{shown}:{}: {line}", index + 1));
            }
        }
    }
    let mut reply = if matches.is_empty() { "no matches".to_string() } else { matches.join("\n") };
    if cut {
        reply += &format!("\n[the search is cut at {MAX_MATCHES} matches; narrow the path or the pattern]");
    }
    Ok(reply)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn args(value: Value) -> Map<String, Value> {
        value.as_object().unwrap().clone()
    }

    fn folder() -> (tempfile::TempDir, String) {
        let dir = tempfile::tempdir().unwrap();
        let real = std::fs::canonicalize(dir.path()).unwrap();
        let text = paths::display(&real);
        (dir, text)
    }

    #[test]
    fn read_numbers_the_lines_and_cuts_by_offset_and_limit() {
        let (_dir, root) = folder();
        let file = format!("{root}/a.txt");
        std::fs::write(&file, "one\ntwo\nthree\nfour\n").unwrap();
        let ledger = Ledger::default();
        assert_eq!(read(&args(json!({"path": file})), "k", &ledger).unwrap(), "lines 1-4 of 4\none\ntwo\nthree\nfour");
        assert_eq!(read(&args(json!({"path": file, "offset": 2, "limit": 2})), "k", &ledger).unwrap(), "lines 2-3 of 4\ntwo\nthree");
        assert!(read(&args(json!({"path": file, "offset": 9})), "k", &ledger).unwrap_err().0.contains("offset 9 is past the end"));
        assert_eq!(read(&args(json!({"path": file, "offset": 0})), "k", &ledger).unwrap_err().0, "offset starts at 1");
        std::fs::write(format!("{root}/empty.txt"), "").unwrap();
        assert_eq!(read(&args(json!({"path": format!("{root}/empty.txt")})), "k", &ledger).unwrap(), "lines 0-0 of 0\n");
    }

    #[test]
    fn read_refuses_a_folder_a_missing_file_and_a_binary_file() {
        let (_dir, root) = folder();
        let ledger = Ledger::default();
        assert!(read(&args(json!({"path": root})), "k", &ledger).unwrap_err().0.contains("is a folder; use files_list"));
        assert!(read(&args(json!({"path": format!("{root}/none")})), "k", &ledger).unwrap_err().0.starts_with("no file at "));
        std::fs::write(format!("{root}/bin"), [0u8, 1, 2]).unwrap();
        assert!(read(&args(json!({"path": format!("{root}/bin")})), "k", &ledger).unwrap_err().0.contains("reads text files only"));
        assert_eq!(read(&args(json!({})), "k", &ledger).unwrap_err().0, "path is required");
        assert!(read(&args(json!({"path": "relative.txt"})), "k", &ledger).unwrap_err().0.contains("absolute path"));
    }

    #[test]
    fn a_long_reply_is_cut_at_256_kib_and_says_so() {
        let (_dir, root) = folder();
        let file = format!("{root}/big.txt");
        std::fs::write(&file, format!("{}\n", "x".repeat(300 * 1024))).unwrap();
        let reply = read(&args(json!({"path": file})), "k", &Ledger::default()).unwrap();
        assert!(reply.contains("[the reply is cut at 256 KiB; read on with a larger offset]"));
        assert!(reply.len() < 300 * 1024);
    }

    #[test]
    fn edit_needs_a_read_and_refuses_a_file_that_changed() {
        let (_dir, root) = folder();
        let file = format!("{root}/a.txt");
        std::fs::write(&file, "hello world\n").unwrap();
        let ledger = Ledger::default();
        let edit_args = args(json!({"path": file, "old_text": "world", "new_text": "there"}));
        assert!(edit(&edit_args, "k", &ledger).unwrap_err().0.contains("with files_read before you edit it"));
        read(&args(json!({"path": file})), "k", &ledger).unwrap();
        // Another pairing has not read it.
        assert!(edit(&edit_args, "other", &ledger).is_err());
        // The file changes on disk after the read.
        std::fs::write(&file, "hello changed world\n").unwrap();
        let error = edit(&edit_args, "k", &ledger).unwrap_err().0;
        assert!(error.contains("changed since you read it"), "{error}");
        assert_eq!(std::fs::read_to_string(&file).unwrap(), "hello changed world\n");
        read(&args(json!({"path": file})), "k", &ledger).unwrap();
        assert!(edit(&edit_args, "k", &ledger).unwrap().starts_with("Edited "));
        assert_eq!(std::fs::read_to_string(&file).unwrap(), "hello changed there\n");
    }

    #[test]
    fn edit_checks_its_arguments_and_the_count() {
        let (_dir, root) = folder();
        let file = format!("{root}/a.txt");
        std::fs::write(&file, "a a a\n").unwrap();
        let ledger = Ledger::default();
        read(&args(json!({"path": file})), "k", &ledger).unwrap();
        let run = |old: &str, new: &str, all: bool| edit(&args(json!({"path": file, "old_text": old, "new_text": new, "replace_all": all})), "k", &ledger);
        assert!(run("", "x", false).unwrap_err().0.contains("old_text is required"));
        assert!(run("a", "a", false).unwrap_err().0.contains("are the same"));
        assert!(run("zzz", "b", false).unwrap_err().0.contains("was not found"));
        assert!(run("a", "b", false).unwrap_err().0.contains("found 3 times"));
        assert!(run("a", "b", true).unwrap().ends_with("replaced 3 places"));
        assert_eq!(std::fs::read_to_string(&file).unwrap(), "b b b\n");
    }

    #[test]
    fn write_creates_folders_and_records_the_hash_so_an_edit_can_follow() {
        let (_dir, root) = folder();
        let file = format!("{root}/deep/er/a.txt");
        let ledger = Ledger::default();
        let reply = write(&args(json!({"path": file, "content": "first"})), "k", &ledger).unwrap();
        assert_eq!(reply, native(&format!("Wrote 5 bytes to {file}")));
        assert_eq!(std::fs::read_to_string(&file).unwrap(), "first");
        assert!(edit(&args(json!({"path": file, "old_text": "first", "new_text": "second"})), "k", &ledger).is_ok());
        assert_eq!(std::fs::read_to_string(&file).unwrap(), "second");
        assert!(write(&args(json!({"path": root, "content": "x"})), "k", &ledger).unwrap_err().0.ends_with("is a folder"));
        assert_eq!(write(&args(json!({"path": file})), "k", &ledger).unwrap_err().0, "content is required");
    }

    #[cfg(unix)]
    #[test]
    fn write_through_a_symlink_changes_the_target_and_keeps_the_link_and_the_mode() {
        use std::os::unix::fs::PermissionsExt;
        let (_dir, root) = folder();
        let target = format!("{root}/target.txt");
        std::fs::write(&target, "old").unwrap();
        std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o640)).unwrap();
        let link = format!("{root}/link.txt");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        write(&args(json!({"path": link, "content": "new"})), "k", &Ledger::default()).unwrap();
        assert!(std::fs::symlink_metadata(&link).unwrap().file_type().is_symlink());
        assert_eq!(std::fs::read_to_string(&target).unwrap(), "new");
        assert_eq!(std::fs::metadata(&target).unwrap().permissions().mode() & 0o777, 0o640);
    }

    #[test]
    fn list_shows_type_size_time_and_path_and_cuts_by_depth() {
        let (_dir, root) = folder();
        std::fs::create_dir_all(format!("{root}/src/inner")).unwrap();
        std::fs::write(format!("{root}/a.txt"), "12345").unwrap();
        std::fs::write(format!("{root}/src/b.txt"), "1").unwrap();
        std::fs::write(format!("{root}/src/inner/c.txt"), "1").unwrap();
        let one = list(&args(json!({"path": root}))).unwrap();
        let lines: Vec<&str> = one.lines().collect();
        assert_eq!(lines.len(), 2, "{one}");
        assert!(lines[0].starts_with("f 5 ") && lines[0].ends_with("Z a.txt"), "{}", lines[0]);
        assert!(lines[1].starts_with("d - ") && lines[1].ends_with("Z src/"), "{}", lines[1]);
        let two = list(&args(json!({"path": root, "depth": 2}))).unwrap();
        assert!(two.contains(" src/b.txt") && two.contains(" src/inner/") && !two.contains("c.txt"), "{two}");
        assert!(list(&args(json!({"path": format!("{root}/a.txt")}))).unwrap_err().0.starts_with("no folder at "));
        std::fs::create_dir(format!("{root}/empty")).unwrap();
        assert!(list(&args(json!({"path": format!("{root}/empty")}))).unwrap().ends_with("is empty"));
    }

    #[test]
    fn dates_are_written_in_iso_8601() {
        assert_eq!(iso8601(0), "1970-01-01T00:00:00Z");
        assert_eq!(iso8601(1_709_164_800), "2024-02-29T00:00:00Z");
        assert_eq!(iso8601(1_798_365_723), "2026-12-27T10:02:03Z");
    }

    /// The tools show a path with the separators of the computer, and the tests write their expected text with `/`.
    fn native(text: &str) -> String {
        text.replace('/', std::path::MAIN_SEPARATOR_STR)
    }

    #[test]
    fn search_finds_lines_with_path_and_number_and_honours_glob_and_case() {
        let (_dir, root) = folder();
        std::fs::create_dir_all(format!("{root}/src")).unwrap();
        std::fs::create_dir_all(format!("{root}/.git")).unwrap();
        std::fs::write(format!("{root}/a.rs"), "fn main() {}\nlet TODO = 1;\n").unwrap();
        std::fs::write(format!("{root}/src/b.rs"), "// todo here\n").unwrap();
        std::fs::write(format!("{root}/src/c.txt"), "TODO text\n").unwrap();
        std::fs::write(format!("{root}/.git/config"), "TODO\n").unwrap();
        std::fs::write(format!("{root}/bin.dat"), b"TODO\0").unwrap();
        let all = search(&args(json!({"pattern": "TODO", "path": root}))).unwrap();
        assert_eq!(all, native(&format!("{root}/a.rs:2: let TODO = 1;\n{root}/src/c.txt:1: TODO text")));
        let rs = search(&args(json!({"pattern": "todo", "path": root, "glob": "**/*.rs", "ignore_case": true}))).unwrap();
        assert_eq!(rs, format!("{}:2: let TODO = 1;\n{}:1: // todo here", native(&format!("{root}/a.rs")), native(&format!("{root}/src/b.rs"))));
        let src = search(&args(json!({"pattern": "TODO", "path": root, "glob": "src/*"}))).unwrap();
        assert_eq!(src, native(&format!("{root}/src/c.txt:1: TODO text")));
        assert_eq!(search(&args(json!({"pattern": "zzz", "path": root}))).unwrap(), "no matches");
        assert!(search(&args(json!({"pattern": "(", "path": root}))).unwrap_err().0.contains("not a valid regular expression"));
        let one = search(&args(json!({"pattern": "fn", "path": format!("{root}/a.rs")}))).unwrap();
        assert_eq!(one, native(&format!("{root}/a.rs:1: fn main() {{}}")));
    }

    #[test]
    fn search_stops_at_200_matches() {
        let (_dir, root) = folder();
        std::fs::write(format!("{root}/many.txt"), "hit\n".repeat(500)).unwrap();
        let reply = search(&args(json!({"pattern": "hit", "path": root}))).unwrap();
        assert_eq!(reply.lines().count(), 201);
        assert!(reply.ends_with("[the search is cut at 200 matches; narrow the path or the pattern]"));
    }

    #[test]
    fn the_ledger_forgets_one_pairing_at_a_time() {
        let ledger = Ledger::default();
        ledger.record("a", "/x", "h1".into());
        ledger.record("b", "/x", "h2".into());
        ledger.forget("a");
        assert_eq!((ledger.hash("a", "/x"), ledger.hash("b", "/x")), (None, Some("h2".into())));
    }
}
