//! The paths a tool call names. A path is absolute or starts with `~`. Parsing follows the rules of the system the app runs on
//! (`Flavor`), and a test can pick either one, so the Windows rules are tested everywhere. `resolve` then makes the path lexically
//! clean and follows symlinks, so a write goes to the target and not over the link.

use std::path::{Component, Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Flavor {
    Unix,
    Windows,
}

impl Flavor {
    pub fn current() -> Self {
        if cfg!(windows) {
            Self::Windows
        } else {
            Self::Unix
        }
    }
}

/// The home folder of the person who runs the app.
pub fn home_dir() -> Option<String> {
    let name = if cfg!(windows) { "USERPROFILE" } else { "HOME" };
    std::env::var_os(name).map(|h| h.to_string_lossy().into_owned()).filter(|h| !h.is_empty())
}

/// `raw` as an absolute path of `flavor`, with `~` replaced by `home`. The error is the sentence for the agent.
///
/// Unix accepts `/…`, `~` and `~/…`. Windows accepts `C:\…` (also `C:/…`), `\\server\share\…`, `\\?\…`, `~`, `~/…` and `~\…`. A path
/// relative to the drive (`C:foo`) or to the root of the current drive (`\foo`, `/foo`) is refused, because what it means depends on
/// a folder the call does not name.
pub fn parse(raw: &str, home: Option<&str>, flavor: Flavor, key: &str) -> Result<String, String> {
    let refusal = || match flavor {
        Flavor::Unix => format!("{key} must be an absolute path or start with ~/, not \"{raw}\""),
        Flavor::Windows => format!("{key} must be an absolute path (C:\\..., \\\\server\\share\\...) or start with ~\\ or ~/, not \"{raw}\""),
    };
    let separators: &[char] = if flavor == Flavor::Windows { &['/', '\\'] } else { &['/'] };
    let mut path = raw.to_string();
    if path == "~" || path.strip_prefix('~').is_some_and(|rest| rest.starts_with(separators)) {
        let home = home.filter(|h| !h.is_empty()).ok_or_else(|| format!("this computer has no home folder, so {key} cannot start with ~"))?;
        path = format!("{}{}", home.trim_end_matches(separators), &path[1..]);
        if path.is_empty() {
            path = home.to_string();
        }
    }
    let ok = match flavor {
        Flavor::Unix => path.starts_with('/'),
        Flavor::Windows => is_windows_absolute(&path),
    };
    if ok {
        Ok(path)
    } else {
        Err(refusal())
    }
}

fn is_windows_absolute(path: &str) -> bool {
    let bytes = path.as_bytes();
    // `C:\` and `C:/`
    if bytes.len() >= 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' && (bytes[2] == b'\\' || bytes[2] == b'/') {
        return true;
    }
    if let Some(rest) = path.strip_prefix(r"\\?\") {
        return !rest.is_empty();
    }
    // `\\.\` names a device, which is not a file path.
    if path.starts_with(r"\\.\") {
        return false;
    }
    // `\\server\share`
    if let Some(rest) = path.strip_prefix(r"\\") {
        let mut parts = rest.split('\\');
        return parts.next().is_some_and(|s| !s.is_empty()) && parts.next().is_some_and(|s| !s.is_empty());
    }
    false
}

/// `\\?\C:\x` is shown as `C:\x`, and `\\?\UNC\server\share\x` as `\\server\share\x`. Other text stays as it is.
pub fn strip_verbatim(path: &str) -> String {
    if let Some(rest) = path.strip_prefix(r"\\?\UNC\") {
        return format!(r"\\{rest}");
    }
    if let Some(rest) = path.strip_prefix(r"\\?\") {
        let bytes = rest.as_bytes();
        if bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
            return rest.to_string();
        }
    }
    path.to_string()
}

/// The path without `.` and `..` parts. A `..` at the top stays at the top.
fn lexical(path: &Path) -> PathBuf {
    let mut out: Vec<Component> = Vec::new();
    for part in path.components() {
        match part {
            Component::CurDir => {}
            Component::ParentDir => {
                if matches!(out.last(), Some(Component::Normal(_))) {
                    out.pop();
                }
            }
            other => out.push(other),
        }
    }
    out.iter().collect()
}

/// The real path: cleaned, with symlinks (and on Windows junctions) followed as far as the path exists. The part that does not exist
/// yet is appended as it is, so a write that creates a file or folder lands where the link points.
pub fn resolve(path: &str) -> PathBuf {
    let clean = lexical(Path::new(path));
    let mut tail: Vec<std::ffi::OsString> = Vec::new();
    let mut current = clean.clone();
    loop {
        match std::fs::canonicalize(&current) {
            Ok(mut real) => {
                for part in tail.iter().rev() {
                    real.push(part);
                }
                return real;
            }
            Err(_) => match (current.file_name().map(|n| n.to_owned()), current.parent().map(Path::to_path_buf)) {
                (Some(name), Some(parent)) if !parent.as_os_str().is_empty() => {
                    tail.push(name);
                    current = parent;
                }
                _ => return clean,
            },
        }
    }
}

/// How a path reads in a reply or the log.
pub fn display(path: &Path) -> String {
    strip_verbatim(&path.to_string_lossy())
}

#[cfg(test)]
mod tests {
    use super::*;

    const WIN_HOME: &str = r"C:\Users\Ada";

    fn win(raw: &str) -> Result<String, String> {
        parse(raw, Some(WIN_HOME), Flavor::Windows, "path")
    }

    #[test]
    fn unix_takes_absolute_and_home_paths() {
        let unix = |raw: &str| parse(raw, Some("/home/ada"), Flavor::Unix, "path");
        assert_eq!(unix("/etc/hosts").unwrap(), "/etc/hosts");
        assert_eq!(unix("~").unwrap(), "/home/ada");
        assert_eq!(unix("~/notes/a.txt").unwrap(), "/home/ada/notes/a.txt");
        for bad in ["notes/a.txt", "./a", "~ada/x", "C:\\x", ""] {
            let error = unix(bad).unwrap_err();
            assert!(error.contains("absolute path or start with ~/"), "{bad:?}: {error}");
        }
        assert!(parse("~/x", None, Flavor::Unix, "path").unwrap_err().contains("no home folder"));
    }

    #[test]
    fn windows_accepts_drive_unc_verbatim_and_home_forms() {
        assert_eq!(win(r"C:\work\a.txt").unwrap(), r"C:\work\a.txt");
        assert_eq!(win("D:/work/a.txt").unwrap(), "D:/work/a.txt");
        assert_eq!(win(r"\\files\share\a.txt").unwrap(), r"\\files\share\a.txt");
        assert_eq!(win(r"\\?\C:\work\a.txt").unwrap(), r"\\?\C:\work\a.txt");
        assert_eq!(win(r"\\?\UNC\files\share\a.txt").unwrap(), r"\\?\UNC\files\share\a.txt");
        assert_eq!(win("~").unwrap(), WIN_HOME);
        assert_eq!(win(r"~\notes\a.txt").unwrap(), r"C:\Users\Ada\notes\a.txt");
        assert_eq!(win("~/notes/a.txt").unwrap(), r"C:\Users\Ada/notes/a.txt");
    }

    #[test]
    fn windows_refuses_relative_and_device_forms() {
        for bad in ["C:foo", r"C:", r"\foo", "/foo", "foo.txt", r"..\a", r"\\server", r"\\server\", r"\\.\COM1", r"\\?\", "~user\\x", ""] {
            let error = win(bad).unwrap_err();
            assert!(error.contains("must be an absolute path"), "{bad:?}: {error}");
        }
    }

    #[test]
    fn verbatim_prefixes_are_stripped_for_display() {
        assert_eq!(strip_verbatim(r"\\?\C:\Users\Ada\a.txt"), r"C:\Users\Ada\a.txt");
        assert_eq!(strip_verbatim(r"\\?\UNC\files\share\a.txt"), r"\\files\share\a.txt");
        assert_eq!(strip_verbatim(r"\\?\Volume{1234}\a"), r"\\?\Volume{1234}\a");
        assert_eq!(strip_verbatim("/home/ada/a.txt"), "/home/ada/a.txt");
    }

    #[cfg(unix)]
    #[test]
    fn resolve_cleans_the_path_and_follows_symlinks_to_the_target() {
        let dir = tempfile::tempdir().unwrap();
        let real = std::fs::canonicalize(dir.path()).unwrap();
        std::fs::create_dir(real.join("target")).unwrap();
        std::os::unix::fs::symlink(real.join("target"), real.join("link")).unwrap();
        let through = resolve(&format!("{}/link/./sub/../new.txt", real.display()));
        assert_eq!(through, real.join("target").join("new.txt"));
        let file_link = real.join("flink");
        std::fs::write(real.join("target/f.txt"), "x").unwrap();
        std::os::unix::fs::symlink(real.join("target/f.txt"), &file_link).unwrap();
        assert_eq!(resolve(file_link.to_str().unwrap()), real.join("target/f.txt"));
    }
}
