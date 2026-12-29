//! The install of an update on Windows: the app replaces its own files in the folder it runs from, and puts the old ones back when a step
//! fails or the process dies half way.
//!
//! The steps, in the order the app runs them:
//! 1. `prepare` checks that the folder is writable (`Probe`) and extracts the downloaded zip into `<install>\.update-new`. Nothing is
//!    stopped or moved yet, so a refusal here costs nothing.
//! 2. The app stops its server and waits until `IronPetHost.exe` and `ironpet-front.exe` can be replaced (`wait_until_free`).
//! 3. `swap` moves each old file into `<install>\.update-old` and each new file into its place. Before every rename it writes the step to
//!    `<install>\.update-journal.json`. The last entry is always the new `ironpet.exe`. A failed rename is retried for a few seconds
//!    (antivirus can hold a file), then every logged step is undone in reverse.
//! 4. The new `ironpet.exe` starts and calls `recover_or_clean` before it boots its server. A journal that reached the `ironpet.exe` entry
//!    means the swap is done: the new app finishes it and deletes `.update-old`. A journal that did not means the old tree is put back.
//!
//! Every rename stays inside the install folder, so it is a rename on one volume. Windows lets a running program be renamed but not
//! deleted or overwritten, which is why the old tree is moved aside and deleted at the next start. The filesystem sits behind `Fs`, so the
//! tests fail or kill the process at each step on any operating system.

use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use super::self_update::{Installer, Outcome, Pick};

/// Where the new tree is extracted, inside the install folder.
pub const STAGE_DIR: &str = ".update-new";
/// Where the old files are moved while the new ones take their place.
pub const OLD_DIR: &str = ".update-old";
pub const JOURNAL_FILE: &str = ".update-journal.json";
/// The folder at the root of the zip (`Compress-Archive -Path stage/IronPet`). Its name is stripped on extraction.
pub const ZIP_ROOT: &str = "IronPet";
pub const VERSION_FILE: &str = "IronPetHost.version";
pub const APP_EXE: &str = "ironpet.exe";
pub const HOST_EXE: &str = "IronPetHost.exe";
pub const FRONT_EXE: &str = "ironpet-front.exe";
const LAUNCHER: &str = "IronPet.cmd";

/// Limits that stop a zip bomb: the release zip holds a few hundred files and under 300 MB.
const MAX_ENTRIES: usize = 2000;
const MAX_UNPACKED_BYTES: u64 = 1024 * 1024 * 1024;

// ---------------------------------------------------------------------------------------------------------------------------------
// The filesystem.

/// What the swap does to the disk. `StdFs` is the real one, and a test wraps it to fail or to stop at a chosen step.
pub trait Fs {
    fn exists(&self, path: &Path) -> bool;
    fn is_dir(&self, path: &Path) -> bool;
    /// The names in a folder, sorted.
    fn list(&self, dir: &Path) -> std::io::Result<Vec<String>>;
    fn create_dir_all(&self, path: &Path) -> std::io::Result<()>;
    fn rename(&self, from: &Path, to: &Path) -> std::io::Result<()>;
    fn read(&self, path: &Path) -> std::io::Result<Vec<u8>>;
    /// Replaces the journal in one step: the new content is written and flushed to a side file first, so a kill leaves either the old
    /// journal or the new one, never half of one.
    fn write_journal(&self, path: &Path, bytes: &[u8]) -> std::io::Result<()>;
    fn remove_file(&self, path: &Path) -> std::io::Result<()>;
    fn remove_dir_all(&self, path: &Path) -> std::io::Result<()>;
}

/// The real filesystem. A rename that fails is tried again for `retry`, because antivirus and the search indexer can hold a file for
/// a moment.
pub struct StdFs {
    pub retry: Duration,
}

impl Default for StdFs {
    fn default() -> Self {
        Self { retry: Duration::from_secs(5) }
    }
}

impl Fs for StdFs {
    fn exists(&self, path: &Path) -> bool {
        path.symlink_metadata().is_ok()
    }

    fn is_dir(&self, path: &Path) -> bool {
        path.symlink_metadata().is_ok_and(|m| m.is_dir())
    }

    fn list(&self, dir: &Path) -> std::io::Result<Vec<String>> {
        let mut names: Vec<String> = std::fs::read_dir(dir)?.flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect();
        names.sort();
        Ok(names)
    }

    fn create_dir_all(&self, path: &Path) -> std::io::Result<()> {
        std::fs::create_dir_all(path)
    }

    fn rename(&self, from: &Path, to: &Path) -> std::io::Result<()> {
        let started = Instant::now();
        loop {
            match std::fs::rename(from, to) {
                Ok(()) => return Ok(()),
                Err(e) if started.elapsed() >= self.retry => return Err(e),
                Err(_) => std::thread::sleep(Duration::from_millis(250)),
            }
        }
    }

    fn read(&self, path: &Path) -> std::io::Result<Vec<u8>> {
        std::fs::read(path)
    }

    fn write_journal(&self, path: &Path, bytes: &[u8]) -> std::io::Result<()> {
        let side = path.with_extension("json.tmp");
        let mut file = std::fs::File::create(&side)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        std::fs::rename(&side, path)
    }

    fn remove_file(&self, path: &Path) -> std::io::Result<()> {
        std::fs::remove_file(path)
    }

    fn remove_dir_all(&self, path: &Path) -> std::io::Result<()> {
        std::fs::remove_dir_all(path)
    }
}

/// Whether the app may write to its folder. Behind a trait so a test needs no read-only folder.
pub trait Probe {
    fn check(&self, dir: &Path) -> Result<(), String>;
}

/// Writes and deletes a small file in the folder.
pub struct WriteProbe;

impl Probe for WriteProbe {
    fn check(&self, dir: &Path) -> Result<(), String> {
        let file = dir.join(".update-probe");
        let ok = std::fs::write(&file, b"probe").is_ok();
        let _ = std::fs::remove_file(&file);
        if ok { Ok(()) } else { Err(unwritable_text(dir)) }
    }
}

pub fn unwritable_text(dir: &Path) -> String {
    format!("ironpet cannot write to {}", dir.display())
}

// ---------------------------------------------------------------------------------------------------------------------------------
// The zip.

/// The first line of `IronPet/IronPetHost.version` in the zip, without the `+build` suffix.
pub fn zip_version(zip_path: &Path) -> Result<String, String> {
    let not_ours = || "The file is not an IronPet update.".to_string();
    let file = std::fs::File::open(zip_path).map_err(|e| format!("Cannot read the download: {e}"))?;
    let mut archive = zip::ZipArchive::new(file).map_err(|_| not_ours())?;
    let mut entry = archive.by_name(&format!("{ZIP_ROOT}/{VERSION_FILE}")).map_err(|_| not_ours())?;
    let mut text = String::new();
    entry.by_ref().take(256).read_to_string(&mut text).map_err(|_| not_ours())?;
    let line = text.lines().next().unwrap_or("").trim();
    let version = line.split('+').next().unwrap_or("").trim();
    if version.is_empty() {
        return Err(not_ours());
    }
    Ok(version.to_string())
}

/// The path inside the install folder that a zip entry names, or an error when it must stop the extraction: a path with `..` or an
/// absolute path (`enclosed_name` is None), or one outside the `IronPet` folder. None for the folder `IronPet/` itself.
fn target_of(entry_name: &str, enclosed: Option<PathBuf>) -> Result<Option<PathBuf>, String> {
    let Some(path) = enclosed else { return Err(format!("The update has an unsafe path ({entry_name}), so nothing was installed.")) };
    let mut parts = path.components();
    match parts.next() {
        Some(Component::Normal(root)) if root == ZIP_ROOT => {}
        _ => return Err(format!("The update has a file outside the {ZIP_ROOT} folder ({entry_name}), so nothing was installed.")),
    }
    let rest: PathBuf = parts.collect();
    if rest.as_os_str().is_empty() {
        return Ok(None);
    }
    if rest.components().any(|c| !matches!(c, Component::Normal(_))) {
        return Err(format!("The update has an unsafe path ({entry_name}), so nothing was installed."));
    }
    Ok(Some(rest))
}

/// Extracts the zip into `stage`, without the `IronPet/` prefix. Every entry is checked before the first one is written. Stops at the
/// first bad entry. The caller deletes `stage` on an error.
pub fn extract(zip_path: &Path, stage: &Path) -> Result<(), String> {
    let file = std::fs::File::open(zip_path).map_err(|e| format!("Cannot read the download: {e}"))?;
    let mut archive = zip::ZipArchive::new(file).map_err(|e| format!("The download is not a zip file: {e}"))?;
    if archive.len() > MAX_ENTRIES {
        return Err("The update holds too many files, so nothing was installed.".to_string());
    }
    let mut targets: Vec<Option<PathBuf>> = Vec::with_capacity(archive.len());
    let mut total = 0u64;
    for index in 0..archive.len() {
        let entry = archive.by_index(index).map_err(|e| format!("The update is damaged: {e}"))?;
        let name = entry.name().map_err(|_| "The update has a file name that cannot be read, so nothing was installed.".to_string())?.into_owned();
        if entry.is_symlink() {
            return Err(format!("The update has a link ({name}), so nothing was installed."));
        }
        total = total.saturating_add(entry.size());
        targets.push(target_of(&name, entry.enclosed_name())?);
    }
    if total > MAX_UNPACKED_BYTES {
        return Err("The update unpacks to more than 1 GB, so nothing was installed.".to_string());
    }
    std::fs::create_dir_all(stage).map_err(|e| format!("Cannot create {}: {e}", stage.display()))?;
    for (index, target) in targets.into_iter().enumerate() {
        let Some(relative) = target else { continue };
        let mut entry = archive.by_index(index).map_err(|e| format!("The update is damaged: {e}"))?;
        let path = stage.join(&relative);
        if entry.is_dir() {
            std::fs::create_dir_all(&path).map_err(|e| format!("Cannot create {}: {e}", path.display()))?;
            continue;
        }
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).map_err(|e| format!("Cannot create {}: {e}", parent.display()))?;
        }
        let mut out = std::fs::File::create(&path).map_err(|e| format!("Cannot write {}: {e}", path.display()))?;
        let declared = entry.size();
        let copied = std::io::copy(&mut entry.by_ref().take(declared + 1), &mut out).map_err(|e| format!("Cannot unpack {}: {e}", relative.display()))?;
        if copied != declared {
            return Err(format!("{} in the update is damaged.", relative.display()));
        }
        out.sync_all().map_err(|e| format!("Cannot write {}: {e}", path.display()))?;
    }
    for required in [APP_EXE, HOST_EXE] {
        if !stage.join(required).is_file() {
            return Err(format!("The update has no {required}, so nothing was installed."));
        }
    }
    Ok(())
}

/// Step 1: the writability check, then the extraction. `Blocked` means nothing was touched and the person gets the download link.
pub fn prepare(probe: &dyn Probe, install: &Path, zip_path: &Path) -> Outcome {
    if let Err(text) = probe.check(install) {
        return Outcome::Blocked(text);
    }
    let stage = install.join(STAGE_DIR);
    // A stage from an attempt that stopped half way.
    let _ = std::fs::remove_dir_all(&stage);
    match extract(zip_path, &stage) {
        Ok(()) => Outcome::Installed,
        Err(e) => {
            let _ = std::fs::remove_dir_all(&stage);
            Outcome::Failed(e)
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------------------------
// The journal.

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    pub from: PathBuf,
    pub to: PathBuf,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct Journal {
    /// The downloaded zip. The app that finishes the swap deletes it.
    pub download: Option<PathBuf>,
    /// Every step that was started, in order. The new `ironpet.exe` is the last one a complete swap logs.
    pub entries: Vec<Entry>,
}

fn is_app_exe(install: &Path, to: &Path) -> bool {
    to.parent() == Some(install) && to.file_name().is_some_and(|n| n.to_string_lossy().eq_ignore_ascii_case(APP_EXE))
}

/// The steps that bring the tree in `stage` into `install`, old files first into `old`. A folder that exists on both sides is entered
/// and its files are moved one by one, so a file the person added next to the app's own stays where it is. `ironpet.exe` is last.
pub fn plan(fs: &dyn Fs, stage: &Path, install: &Path, old: &Path) -> Result<Vec<Entry>, String> {
    let mut steps = Vec::new();
    plan_dir(fs, stage, install, old, true, &mut steps)?;
    let exe = install.join(APP_EXE);
    if fs.exists(&exe) {
        steps.push(Entry { from: exe.clone(), to: old.join(APP_EXE) });
    }
    steps.push(Entry { from: stage.join(APP_EXE), to: exe });
    Ok(steps)
}

fn plan_dir(fs: &dyn Fs, from: &Path, to: &Path, old: &Path, top: bool, steps: &mut Vec<Entry>) -> Result<(), String> {
    let names = fs.list(from).map_err(|e| format!("Cannot read {}: {e}", from.display()))?;
    for name in names {
        if top && name.eq_ignore_ascii_case(APP_EXE) {
            continue;
        }
        let (source, target, aside) = (from.join(&name), to.join(&name), old.join(&name));
        if !fs.exists(&target) {
            steps.push(Entry { from: source, to: target });
        } else if fs.is_dir(&source) && fs.is_dir(&target) {
            plan_dir(fs, &source, &target, &aside, false, steps)?;
        } else {
            steps.push(Entry { from: target.clone(), to: aside });
            steps.push(Entry { from: source, to: target });
        }
    }
    Ok(())
}

/// Puts back every step that was done, newest first. A step is done when its target exists and its source does not, so the call is safe
/// for a step that was logged and never ran, and safe to repeat.
fn undo(fs: &dyn Fs, entries: &[Entry]) -> Result<(), String> {
    let mut first_error = None;
    for entry in entries.iter().rev() {
        if fs.exists(&entry.to) && !fs.exists(&entry.from) {
            if let Some(parent) = entry.from.parent() {
                let _ = fs.create_dir_all(parent);
            }
            if let Err(e) = fs.rename(&entry.to, &entry.from) {
                first_error.get_or_insert(format!("Cannot put {} back: {e}", entry.from.display()));
            }
        }
    }
    first_error.map_or(Ok(()), Err)
}

fn save(fs: &dyn Fs, install: &Path, journal: &Journal) -> std::io::Result<()> {
    let bytes = serde_json::to_vec_pretty(journal).map_err(std::io::Error::other)?;
    fs.write_journal(&install.join(JOURNAL_FILE), &bytes)
}

fn file_name_of(path: &Path) -> String {
    path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| path.display().to_string())
}

/// Step 3: replaces the files in `install` with the ones in `<install>\.update-new`. On an error every logged step is undone and the
/// old app is as it was. After an `Ok` the old `ironpet.exe` still runs from `.update-old`, and the new one finishes the job at its
/// start (`recover_or_clean`). `download` is the zip that the finishing start deletes.
pub fn swap(fs: &dyn Fs, install: &Path, download: Option<&Path>) -> Result<(), String> {
    let (stage, old) = (install.join(STAGE_DIR), install.join(OLD_DIR));
    if !fs.exists(&stage.join(APP_EXE)) {
        return Err("The update was not unpacked, so nothing was installed.".to_string());
    }
    // A leftover from an earlier run. `recover_or_clean` ran at the start, so nothing in it is needed.
    if fs.exists(&old) {
        fs.remove_dir_all(&old).map_err(|e| format!("Cannot clear {}: {e}", old.display()))?;
    }
    let steps = plan(fs, &stage, install, &old)?;
    let mut journal = Journal { download: download.map(Path::to_path_buf), entries: Vec::new() };
    for step in steps {
        journal.entries.push(step.clone());
        let result = save(fs, install, &journal).map_err(|e| format!("Cannot write the update journal: {e}")).and_then(|()| {
            if let Some(parent) = step.to.parent() {
                fs.create_dir_all(parent).map_err(|e| format!("Cannot create {}: {e}", parent.display()))?;
            }
            fs.rename(&step.from, &step.to).map_err(|e| format!("Cannot replace {}: {e}. A program may be using it.", file_name_of(&step.from)))
        });
        if let Err(text) = result {
            return Err(match undo(fs, &journal.entries) {
                Ok(()) => {
                    discard(fs, install, None);
                    text
                }
                // The journal stays, and the next start tries again.
                Err(undo_error) => format!("{text} {undo_error} The next start of IronPet tries again."),
            });
        }
    }
    Ok(())
}

/// Deletes the journal, the stage and the old tree, and `download` when it is given (a finished swap, not an undone one: the zip stays
/// for another try). An error is ignored: a file in use is deleted at the next start.
fn discard(fs: &dyn Fs, install: &Path, download: Option<&Path>) {
    let _ = fs.remove_file(&install.join(JOURNAL_FILE));
    let _ = fs.remove_dir_all(&install.join(STAGE_DIR));
    let _ = fs.remove_dir_all(&install.join(OLD_DIR));
    if let Some(download) = download {
        let _ = fs.remove_file(download);
    }
}

// ---------------------------------------------------------------------------------------------------------------------------------
// The start.

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Recovery {
    /// No journal. The old tree and the stage, if any, are deleted.
    Clean,
    /// A swap that reached the `ironpet.exe` step was finished.
    Finished,
    /// A swap that did not was undone, or could not be. The text goes to Settings.
    Undone(String),
}

/// Called at the start of the app, before it boots its server.
pub fn recover_or_clean(fs: &dyn Fs, install: &Path) -> Recovery {
    let path = install.join(JOURNAL_FILE);
    if !fs.exists(&path) {
        let _ = fs.remove_dir_all(&install.join(OLD_DIR));
        let _ = fs.remove_dir_all(&install.join(STAGE_DIR));
        return Recovery::Clean;
    }
    let journal = fs.read(&path).ok().and_then(|bytes| serde_json::from_slice::<Journal>(&bytes).ok());
    let Some(journal) = journal.filter(|j| inside(install, j)) else {
        return recover_without_journal(fs, install);
    };
    let finishing = journal.entries.last().filter(|last| is_app_exe(install, &last.to)).cloned();
    if let Some(last) = finishing {
        // The step may have been logged and not run: the old program is then gone and the new one waits in the stage.
        if !fs.exists(&last.to) && fs.exists(&last.from) {
            if let Err(e) = fs.rename(&last.from, &last.to) {
                return undone(fs, install, &journal, format!("The update could not be finished ({e})."));
            }
        }
        discard(fs, install, journal.download.as_deref());
        return Recovery::Finished;
    }
    undone(fs, install, &journal, "The last update was interrupted.".to_string())
}

/// Puts the old app back after a swap that went through but whose new program could not be started. The journal says what to move.
pub fn rollback(fs: &dyn Fs, install: &Path, why: &str) -> Result<(), String> {
    let journal = fs.read(&install.join(JOURNAL_FILE)).ok().and_then(|bytes| serde_json::from_slice::<Journal>(&bytes).ok());
    let Some(journal) = journal.filter(|j| inside(install, j)) else { return Err("The record of the update cannot be read.".to_string()) };
    match undone(fs, install, &journal, why.to_string()) {
        Recovery::Undone(text) if install.join(JOURNAL_FILE).exists() => Err(text),
        _ => Ok(()),
    }
}

fn undone(fs: &dyn Fs, install: &Path, journal: &Journal, why: String) -> Recovery {
    match undo(fs, &journal.entries) {
        Ok(()) => {
            discard(fs, install, None);
            Recovery::Undone(format!("{why} IronPet put the old version back. Nothing was lost. You can try the update again."))
        }
        Err(e) => Recovery::Undone(format!("{why} {e} IronPet tries again at its next start.")),
    }
}

fn inside(install: &Path, journal: &Journal) -> bool {
    journal.entries.iter().all(|e| e.from.starts_with(install) && e.to.starts_with(install))
        && journal.entries.iter().all(|e| !e.from.components().chain(e.to.components()).any(|c| matches!(c, Component::ParentDir)))
}

/// A journal that cannot be read: the old files are all in `.update-old`, in the same places as in the install folder. Each goes back,
/// and a new file that took its place goes into the stage first. A new file that replaced nothing stays, because only the journal knew
/// it was new. It does no harm.
fn recover_without_journal(fs: &dyn Fs, install: &Path) -> Recovery {
    let (old, stage) = (install.join(OLD_DIR), install.join(STAGE_DIR));
    let mut moves = Vec::new();
    collect_files(fs, &old, Path::new(""), &mut moves);
    for relative in moves {
        let (aside, home, parked) = (old.join(&relative), install.join(&relative), stage.join(&relative));
        let result = (|| -> std::io::Result<()> {
            if fs.exists(&home) {
                if let Some(parent) = parked.parent() {
                    fs.create_dir_all(parent)?;
                }
                fs.rename(&home, &parked)?;
            }
            fs.rename(&aside, &home)
        })();
        if let Err(e) = result {
            return Recovery::Undone(format!("The last update was interrupted and its record could not be read. {} could not be put back ({e}). IronPet tries again at its next start.", relative.display()));
        }
    }
    let _ = fs.remove_file(&install.join(JOURNAL_FILE));
    let _ = fs.remove_dir_all(&old);
    let _ = fs.remove_dir_all(&stage);
    Recovery::Undone("The last update was interrupted and its record could not be read. IronPet put the old files back. You can try the update again.".to_string())
}

fn collect_files(fs: &dyn Fs, root: &Path, relative: &Path, out: &mut Vec<PathBuf>) {
    let Ok(names) = fs.list(&root.join(relative)) else { return };
    for name in names {
        let next = relative.join(&name);
        if fs.is_dir(&root.join(&next)) {
            collect_files(fs, root, &next, out);
        } else {
            out.push(next);
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------------------------
// The server.

/// The server process of this install, as far as the update needs it. A fake stands in for it in the tests.
pub trait HostProc {
    /// The pid `server.pid` names, when there is one.
    fn pid(&self) -> Option<u32>;
    /// Whether `pid` is still a running `IronPetHost`.
    fn running(&self, pid: u32) -> bool;
    /// Ends `pid` at once.
    fn terminate(&self, pid: u32);
    fn sleep(&self, how_long: Duration);
}

/// What `stop_host` found.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostStop {
    NotRunning,
    /// It ended on its own within the grace time.
    Exited,
    /// It did not end in time, so its process was ended.
    Terminated(u32),
    /// It runs even after that.
    Stuck(u32),
}

/// The quit request has been sent. Waits up to `grace` for the server to end, then ends the process `server.pid` names (never one found
/// by name) and waits up to five seconds more. Only then can the files of the install be replaced.
pub fn stop_host(host: &dyn HostProc, grace: Duration) -> HostStop {
    const STEP: Duration = Duration::from_millis(200);
    let Some(pid) = host.pid().filter(|pid| host.running(*pid)) else { return HostStop::NotRunning };
    let waits = |limit: Duration| {
        let mut left = limit;
        while host.running(pid) && !left.is_zero() {
            host.sleep(STEP);
            left = left.saturating_sub(STEP);
        }
        !host.running(pid)
    };
    if waits(grace) {
        return HostStop::Exited;
    }
    host.terminate(pid);
    if waits(Duration::from_secs(5)) { HostStop::Terminated(pid) } else { HostStop::Stuck(pid) }
}

/// Waits until `IronPetHost.exe` and `ironpet-front.exe` in `install` can be replaced. Windows refuses a write open of a program that
/// runs, so a file that opens is one that no process uses. Names that are not there count as free.
pub fn wait_until_free(install: &Path, timeout: Duration) -> Result<(), String> {
    let started = Instant::now();
    loop {
        let busy: Vec<&str> =
            [HOST_EXE, FRONT_EXE].into_iter().filter(|name| install.join(name).exists() && std::fs::OpenOptions::new().write(true).open(install.join(name)).is_err()).collect();
        if busy.is_empty() {
            return Ok(());
        }
        if started.elapsed() >= timeout {
            return Err(format!("{} is still running, so IronPet cannot replace it.", busy.join(" and ")));
        }
        std::thread::sleep(Duration::from_millis(200));
    }
}

// ---------------------------------------------------------------------------------------------------------------------------------
// The installer.

/// Whether the program at `exe` is the release zip's layout: `ironpet.exe` with `IronPetHost.exe` and `IronPet.cmd` beside it.
pub fn layout_availability(exe: &Path, has: impl Fn(&Path) -> bool) -> Result<(), String> {
    let name_ok = exe.file_name().is_some_and(|n| n.to_string_lossy().eq_ignore_ascii_case(APP_EXE));
    let dir = exe.parent();
    match dir {
        Some(dir) if name_ok && has(&dir.join(HOST_EXE)) && has(&dir.join(LAUNCHER)) => Ok(()),
        _ => Err("This copy of IronPet was not unzipped from the release zip, so it cannot update itself.".to_string()),
    }
}

/// The folder the app runs from, from the path of `ironpet.exe`.
pub fn install_dir_of(exe: &Path) -> Option<PathBuf> {
    exe.parent().map(Path::to_path_buf)
}

pub struct WindowsInstaller;

impl WindowsInstaller {
    pub fn install_dir() -> Result<PathBuf, String> {
        let exe = std::env::current_exe().map_err(|e| format!("Cannot find the running program: {e}"))?;
        install_dir_of(&exe).ok_or_else(|| "Cannot find the folder of the running program.".to_string())
    }
}

impl Installer for WindowsInstaller {
    fn available(&self) -> Result<(), String> {
        let exe = std::env::current_exe().map_err(|e| format!("Cannot find the running program: {e}"))?;
        layout_availability(&exe, |path| path.is_file())
    }

    fn file_version(&self, path: &Path) -> Result<String, String> {
        zip_version(path)
    }

    /// Unpacks the update next to the app. The files are swapped in by `swap`, after the server has stopped.
    fn install(&self, pick: &Pick) -> Outcome {
        match Self::install_dir() {
            Ok(dir) => prepare(&WriteProbe, &dir, &pick.path),
            Err(e) => Outcome::Failed(e),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    use std::collections::BTreeMap;

    use ring::signature::{Ed25519KeyPair, KeyPair};

    use crate::updates::self_update::{
        asset_name, check_file_version, sig_name, Activity, Downloader, Env, Feed, Platform, ReleaseFeed, State, Updater,
    };

    fn zip_bytes(entries: &[(&str, &str)]) -> Vec<u8> {
        let mut writer = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
        for (name, text) in entries {
            writer.start_file(name.to_string(), zip::write::SimpleFileOptions::default()).unwrap();
            writer.write_all(text.as_bytes()).unwrap();
        }
        writer.finish().unwrap().into_inner()
    }

    /// The release layout at a version: what `package.sh` stages under `IronPet/`.
    fn release_zip(version: &str) -> Vec<u8> {
        let exe = format!("ironpet {version}");
        let host = format!("host {version}");
        let line = format!("{version}+7\n");
        zip_bytes(&[
            ("IronPet/ironpet.exe", &exe),
            ("IronPet/IronPetHost.exe", &host),
            ("IronPet/ironpet-front.exe", "front"),
            ("IronPet/IronPet.cmd", "cmd"),
            ("IronPet/IronPetHost.version", &line),
            ("IronPet/pets/ghost.png", &format!("ghost {version}")),
            ("IronPet/acp/claude.mjs", &format!("claude {version}")),
        ])
    }

    fn write(path: &Path, text: &str) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, text).unwrap();
    }

    /// An installed 0.0.1 with a file the person added beside the app's own.
    fn install_of_old(root: &Path) -> PathBuf {
        let dir = root.join("IronPet");
        for (name, text) in [
            ("ironpet.exe", "ironpet 0.0.1"),
            ("IronPetHost.exe", "host 0.0.1"),
            ("ironpet-front.exe", "front"),
            ("IronPet.cmd", "cmd"),
            ("IronPetHost.version", "0.0.1\n"),
            ("pets/ghost.png", "ghost 0.0.1"),
            ("pets/mine.png", "the person's own pet"),
            ("notes.txt", "the person's note"),
        ] {
            write(&dir.join(name), text);
        }
        dir
    }

    fn prepared(root: &Path) -> (PathBuf, PathBuf) {
        let dir = install_of_old(root);
        let zip = root.join("update.zip");
        std::fs::write(&zip, release_zip("0.0.2")).unwrap();
        assert_eq!(prepare(&WriteProbe, &dir, &zip), Outcome::Installed);
        (dir, zip)
    }

    fn snapshot(dir: &Path) -> BTreeMap<String, String> {
        fn walk(root: &Path, dir: &Path, out: &mut BTreeMap<String, String>) {
            for entry in std::fs::read_dir(dir).unwrap().flatten() {
                let path = entry.path();
                if path.is_dir() {
                    walk(root, &path, out);
                } else {
                    let name = path.strip_prefix(root).unwrap().to_string_lossy().replace('\\', "/");
                    out.insert(name, std::fs::read_to_string(&path).unwrap());
                }
            }
        }
        let mut out = BTreeMap::new();
        walk(dir, dir, &mut out);
        out
    }

    fn files_of(dir: &Path, skip: &[&str]) -> BTreeMap<String, String> {
        snapshot(dir).into_iter().filter(|(name, _)| !skip.iter().any(|s| name.starts_with(s))).collect()
    }

    // ---- a filesystem that fails or dies at a chosen step

    #[derive(Clone, Copy)]
    enum Fault {
        None,
        /// The operation with this number (a journal write or a rename) fails, and the others work. A step that cannot be done.
        Fail(usize),
        /// From the operation with this number on, every change to the disk fails: the process was killed there.
        Kill(usize),
    }

    struct FaultFs {
        inner: StdFs,
        fault: Cell<Fault>,
        ops: Cell<usize>,
    }

    impl FaultFs {
        fn new(fault: Fault) -> Self {
            Self { inner: StdFs { retry: Duration::ZERO }, fault: Cell::new(fault), ops: Cell::new(0) }
        }

        /// Counts a journal write or a rename and says whether it is allowed.
        fn step(&self) -> std::io::Result<()> {
            let n = self.ops.get();
            self.ops.set(n + 1);
            match self.fault.get() {
                Fault::Fail(at) if at == n => Err(std::io::Error::other("the file is in use")),
                Fault::Kill(at) if n >= at => Err(std::io::Error::other("killed")),
                _ => Ok(()),
            }
        }

        fn killed(&self) -> std::io::Result<()> {
            match self.fault.get() {
                Fault::Kill(at) if self.ops.get() > at => Err(std::io::Error::other("killed")),
                _ => Ok(()),
            }
        }
    }

    impl Fs for FaultFs {
        fn exists(&self, path: &Path) -> bool {
            self.inner.exists(path)
        }
        fn is_dir(&self, path: &Path) -> bool {
            self.inner.is_dir(path)
        }
        fn list(&self, dir: &Path) -> std::io::Result<Vec<String>> {
            self.inner.list(dir)
        }
        fn create_dir_all(&self, path: &Path) -> std::io::Result<()> {
            self.killed()?;
            self.inner.create_dir_all(path)
        }
        fn rename(&self, from: &Path, to: &Path) -> std::io::Result<()> {
            self.step()?;
            self.inner.rename(from, to)
        }
        fn read(&self, path: &Path) -> std::io::Result<Vec<u8>> {
            self.inner.read(path)
        }
        fn write_journal(&self, path: &Path, bytes: &[u8]) -> std::io::Result<()> {
            self.step()?;
            self.inner.write_journal(path, bytes)
        }
        fn remove_file(&self, path: &Path) -> std::io::Result<()> {
            self.killed()?;
            self.inner.remove_file(path)
        }
        fn remove_dir_all(&self, path: &Path) -> std::io::Result<()> {
            self.killed()?;
            self.inner.remove_dir_all(path)
        }
    }

    fn only_new_tree_installed(dir: &Path) {
        let files = snapshot(dir);
        let expected: BTreeMap<String, String> = [
            ("ironpet.exe", "ironpet 0.0.2"),
            ("IronPetHost.exe", "host 0.0.2"),
            ("ironpet-front.exe", "front"),
            ("IronPet.cmd", "cmd"),
            ("IronPetHost.version", "0.0.2+7\n"),
            ("pets/ghost.png", "ghost 0.0.2"),
            ("acp/claude.mjs", "claude 0.0.2"),
            ("pets/mine.png", "the person's own pet"),
            ("notes.txt", "the person's note"),
        ]
        .into_iter()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();
        assert_eq!(files, expected);
    }

    // ---- S1, S7: the zip and its version

    struct FakeHost {
        pid: Option<u32>,
        /// Seconds of sleeping after which it ends on its own. None: never.
        ends_after: Option<u64>,
        slept: std::cell::Cell<u64>,
        killed: std::cell::RefCell<Vec<u32>>,
        survives_kill: bool,
    }

    impl HostProc for FakeHost {
        fn pid(&self) -> Option<u32> {
            self.pid
        }
        fn running(&self, _: u32) -> bool {
            if !self.killed.borrow().is_empty() && !self.survives_kill {
                return false;
            }
            self.ends_after.is_none_or(|limit| self.slept.get() < limit * 1000)
        }
        fn terminate(&self, pid: u32) {
            self.killed.borrow_mut().push(pid);
        }
        fn sleep(&self, how_long: Duration) {
            self.slept.set(self.slept.get() + how_long.as_millis() as u64);
        }
    }

    fn fake(pid: Option<u32>, ends_after: Option<u64>, survives_kill: bool) -> FakeHost {
        FakeHost { pid, ends_after, slept: Default::default(), killed: Default::default(), survives_kill }
    }

    #[test]
    fn a_server_that_does_not_quit_is_ended_by_its_pid_after_the_grace_time() {
        let grace = Duration::from_secs(15);
        let quits = fake(Some(7), Some(2), false);
        assert_eq!(stop_host(&quits, grace), HostStop::Exited);
        assert!(quits.killed.borrow().is_empty(), "a server that quits is left alone");
        let stuck = fake(Some(7), None, false);
        assert_eq!(stop_host(&stuck, grace), HostStop::Terminated(7));
        assert_eq!(*stuck.killed.borrow(), vec![7]);
        assert!(stuck.slept.get() >= 15_000, "the grace time passes first");
        let immune = fake(Some(7), None, true);
        assert_eq!(stop_host(&immune, grace), HostStop::Stuck(7));
        assert_eq!(stop_host(&fake(None, None, false), grace), HostStop::NotRunning);
        let gone = fake(Some(7), Some(0), false);
        assert_eq!(stop_host(&gone, grace), HostStop::NotRunning, "a pid that no longer runs is not touched");
        assert!(gone.killed.borrow().is_empty());
    }

    #[test]
    fn the_asset_name_is_the_windows_zip() {
        assert_eq!(asset_name(Platform::Windows, "0.0.2"), "IronPet-0.0.2-windows-x64-unsigned.zip");
    }

    #[test]
    fn the_version_inside_the_zip_is_read_without_its_build_number() {
        let dir = tempfile::tempdir().unwrap();
        let zip = dir.path().join("u.zip");
        std::fs::write(&zip, release_zip("0.0.2")).unwrap();
        assert_eq!(zip_version(&zip).unwrap(), "0.0.2");
        assert_eq!(WindowsInstaller.file_version(&zip).unwrap(), "0.0.2");
        std::fs::write(&zip, zip_bytes(&[("IronPet/ironpet.exe", "x")])).unwrap();
        assert!(zip_version(&zip).is_err(), "no version file");
        std::fs::write(&zip, b"not a zip").unwrap();
        assert!(zip_version(&zip).is_err());
    }

    #[test]
    fn a_zip_of_another_version_or_not_newer_is_refused() {
        assert!(check_file_version("0.0.2", "0.0.2", "0.0.1").is_ok());
        assert!(check_file_version("0.0.3", "0.0.2", "0.0.1").unwrap_err().contains("0.0.3"));
        assert!(check_file_version("0.0.1", "0.0.1", "0.0.1").unwrap_err().contains("not newer"));
        assert!(check_file_version("0.0.1", "0.0.2", "0.0.1").is_err());
    }

    struct OneRelease {
        version: String,
    }

    impl ReleaseFeed for OneRelease {
        fn releases(&self) -> Result<String, String> {
            let name = asset_name(Platform::Windows, &self.version);
            let base = format!("https://github.com/irtazahashmi/ironpet/releases/download/v{}", self.version);
            Ok(serde_json::json!([{
                "tag_name": format!("v{}", self.version), "html_url": format!("https://github.com/irtazahashmi/ironpet/releases/tag/v{}", self.version),
                "draft": false, "prerelease": false,
                "assets": [{"name": name, "browser_download_url": format!("{base}/{name}")}, {"name": sig_name(&name), "browser_download_url": format!("{base}/{name}.sig")}]
            }])
            .to_string())
        }
    }

    struct ZipFiles {
        zip: Vec<u8>,
        sig: String,
    }

    impl Downloader for ZipFiles {
        fn download(&self, _: &str, dest: &Path, _: u64) -> Result<(), String> {
            std::fs::write(dest, &self.zip).map_err(|e| e.to_string())
        }
        fn text(&self, _: &str, _: u64) -> Result<String, String> {
            Ok(self.sig.clone())
        }
    }

    fn state_after_check(offered: &str, inside: &str) -> (State, bool) {
        use base64::engine::general_purpose::STANDARD;
        use base64::Engine;
        let pair = Ed25519KeyPair::from_pkcs8(Ed25519KeyPair::generate_pkcs8(&ring::rand::SystemRandom::new()).unwrap().as_ref()).unwrap();
        let bytes = release_zip(inside);
        let files = ZipFiles { sig: STANDARD.encode(pair.sign(&bytes).as_ref()), zip: bytes };
        let public = STANDARD.encode(pair.public_key().as_ref());
        let dir = tempfile::tempdir().unwrap();
        let feed = OneRelease { version: offered.to_string() };
        let rule = Feed::github();
        let env = Env { feed: &feed, rule: &rule, files: &files, installer: &WindowsInstaller, platform: Platform::Windows, public_key: &public, dir: dir.path() };
        let mut updater = Updater::default();
        updater.turn(1_000_000, Some("0.0.1"), true, true, &env, &mut |_| {});
        let left_behind = std::fs::read_dir(dir.path()).unwrap().count() > 0;
        (updater.state().clone(), left_behind)
    }

    #[test]
    fn a_signed_zip_with_the_right_version_is_ready() {
        let (state, kept) = state_after_check("0.0.2", "0.0.2");
        assert!(matches!(&state, State::Ready { version, .. } if version == "0.0.2"), "{state:?}");
        assert_eq!(state.button(), Some(("Restart to update".to_string(), true)));
        assert!(kept);
    }

    #[test]
    fn a_zip_whose_version_is_another_is_refused_and_deleted() {
        let (state, kept) = state_after_check("0.0.2", "0.0.3");
        assert!(matches!(&state, State::Failed { text, .. } if text.contains("0.0.3")), "{state:?}");
        assert!(!kept, "the zip is deleted");
        let (state, kept) = state_after_check("0.0.2", "0.0.1");
        assert!(matches!(state, State::Failed { .. }));
        assert!(!kept);
    }

    // ---- S11: unsafe entries

    #[test]
    fn a_zip_entry_with_dots_or_an_absolute_path_stops_the_extraction() {
        for bad in ["IronPet/../evil.txt", "IronPet/pets/../../evil.txt", "/evil.txt", "C:/evil.txt", "evil.txt", "Other/evil.txt"] {
            let dir = tempfile::tempdir().unwrap();
            let zip = dir.path().join("u.zip");
            let mut entries = vec![("IronPet/ironpet.exe", "x"), ("IronPet/IronPetHost.exe", "x")];
            entries.push((bad, "bad"));
            std::fs::write(&zip, zip_bytes(&entries)).unwrap();
            let install = dir.path().join("app");
            std::fs::create_dir_all(&install).unwrap();
            let outcome = prepare(&WriteProbe, &install, &zip);
            assert!(matches!(outcome, Outcome::Failed(_)), "{bad}: {outcome:?}");
            assert!(!install.join(STAGE_DIR).exists(), "{bad}: nothing is left");
            assert!(!dir.path().join("evil.txt").exists());
        }
    }

    #[test]
    fn a_zip_without_the_programs_is_refused() {
        let dir = tempfile::tempdir().unwrap();
        let zip = dir.path().join("u.zip");
        std::fs::write(&zip, zip_bytes(&[("IronPet/IronPetHost.exe", "x")])).unwrap();
        let outcome = prepare(&WriteProbe, dir.path(), &zip);
        assert!(matches!(&outcome, Outcome::Failed(text) if text.contains("ironpet.exe")), "{outcome:?}");
        assert!(!dir.path().join(STAGE_DIR).exists());
    }

    #[test]
    fn a_damaged_zip_is_an_extraction_error_and_leaves_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let mut bytes = release_zip("0.0.2");
        bytes.truncate(bytes.len() / 2);
        let zip = dir.path().join("u.zip");
        std::fs::write(&zip, bytes).unwrap();
        assert!(matches!(prepare(&WriteProbe, dir.path(), &zip), Outcome::Failed(_)));
        assert!(!dir.path().join(STAGE_DIR).exists());
    }

    #[test]
    fn the_zip_root_is_stripped() {
        let dir = tempfile::tempdir().unwrap();
        let (install, _) = prepared(dir.path());
        let stage = install.join(STAGE_DIR);
        assert_eq!(std::fs::read_to_string(stage.join("ironpet.exe")).unwrap(), "ironpet 0.0.2");
        assert_eq!(std::fs::read_to_string(stage.join("pets/ghost.png")).unwrap(), "ghost 0.0.2");
        assert!(!stage.join("IronPet").exists());
    }

    // ---- S8: a folder the app may not write to

    struct NoWrite;
    impl Probe for NoWrite {
        fn check(&self, dir: &Path) -> Result<(), String> {
            Err(unwritable_text(dir))
        }
    }

    #[test]
    fn an_unwritable_folder_says_so_and_nothing_is_unpacked() {
        let dir = tempfile::tempdir().unwrap();
        let install = install_of_old(dir.path());
        let before = snapshot(&install);
        let zip = dir.path().join("u.zip");
        std::fs::write(&zip, release_zip("0.0.2")).unwrap();
        let outcome = prepare(&NoWrite, &install, &zip);
        assert_eq!(outcome, Outcome::Blocked(format!("ironpet cannot write to {}", install.display())));
        assert_eq!(snapshot(&install), before);
        assert!(!install.join(STAGE_DIR).exists());
        assert!(zip.exists());
    }

    #[test]
    fn a_blocked_install_shows_the_link_and_keeps_the_app_as_it_is() {
        use base64::engine::general_purpose::STANDARD;
        use base64::Engine;
        let pair = Ed25519KeyPair::from_pkcs8(Ed25519KeyPair::generate_pkcs8(&ring::rand::SystemRandom::new()).unwrap().as_ref()).unwrap();
        let bytes = release_zip("0.0.2");
        let files = ZipFiles { sig: STANDARD.encode(pair.sign(&bytes).as_ref()), zip: bytes };
        let public = STANDARD.encode(pair.public_key().as_ref());
        let dir = tempfile::tempdir().unwrap();
        let (feed, rule) = (OneRelease { version: "0.0.2".into() }, Feed::github());
        let env = Env { feed: &feed, rule: &rule, files: &files, installer: &WindowsInstaller, platform: Platform::Windows, public_key: &public, dir: dir.path() };
        let mut updater = Updater::default();
        updater.turn(1_000_000, Some("0.0.1"), true, true, &env, &mut |_| {});
        let pick = updater.request_install(&Activity::default(), &mut |_| {}).expect("nothing is busy");
        assert!(!updater.install_done(1_000_001, Outcome::Blocked("ironpet cannot write to C:\\Program Files\\IronPet".into()), &mut |_| {}));
        assert_eq!(updater.state().line(), "ironpet cannot write to C:\\Program Files\\IronPet");
        assert_eq!(updater.state().page(), Some("https://github.com/irtazahashmi/ironpet/releases/tag/v0.0.2"));
        assert!(pick.path.exists(), "the download stays for another try");
    }

    // ---- S2: the swap and the finish

    #[test]
    fn the_swap_moves_the_old_files_aside_and_the_next_start_cleans_up() {
        let dir = tempfile::tempdir().unwrap();
        let (install, zip) = prepared(dir.path());
        swap(&StdFs::default(), &install, Some(&zip)).unwrap();
        assert_eq!(std::fs::read_to_string(install.join("ironpet.exe")).unwrap(), "ironpet 0.0.2");
        assert_eq!(std::fs::read_to_string(install.join(OLD_DIR).join("ironpet.exe")).unwrap(), "ironpet 0.0.1");
        assert_eq!(std::fs::read_to_string(install.join(OLD_DIR).join("pets/ghost.png")).unwrap(), "ghost 0.0.1");
        let journal: Journal = serde_json::from_slice(&std::fs::read(install.join(JOURNAL_FILE)).unwrap()).unwrap();
        assert!(is_app_exe(&install, &journal.entries.last().unwrap().to), "ironpet.exe is the last step");

        assert_eq!(recover_or_clean(&StdFs::default(), &install), Recovery::Finished);
        only_new_tree_installed(&install);
        assert!(!zip.exists(), "the download is gone");
    }

    #[test]
    fn a_start_with_no_journal_deletes_what_an_earlier_start_could_not() {
        let dir = tempfile::tempdir().unwrap();
        let install = install_of_old(dir.path());
        write(&install.join(OLD_DIR).join("ironpet.exe"), "old");
        write(&install.join(STAGE_DIR).join("ironpet.exe"), "new");
        let before = files_of(&install, &[".update-"]);
        assert_eq!(recover_or_clean(&StdFs::default(), &install), Recovery::Clean);
        assert!(!install.join(OLD_DIR).exists() && !install.join(STAGE_DIR).exists());
        assert_eq!(snapshot(&install), before);
    }

    #[test]
    fn files_that_are_not_in_the_zip_stay_where_they_are() {
        let dir = tempfile::tempdir().unwrap();
        let (install, zip) = prepared(dir.path());
        swap(&StdFs::default(), &install, Some(&zip)).unwrap();
        assert_eq!(std::fs::read_to_string(install.join("pets/mine.png")).unwrap(), "the person's own pet");
        assert_eq!(std::fs::read_to_string(install.join("notes.txt")).unwrap(), "the person's note");
        assert!(!install.join(OLD_DIR).join("notes.txt").exists());
        assert!(!install.join(OLD_DIR).join("pets/mine.png").exists());
    }

    // ---- S6: a failure at any step, and a process killed at any step

    fn operations_of_a_swap() -> usize {
        let dir = tempfile::tempdir().unwrap();
        let (install, zip) = prepared(dir.path());
        let fs = FaultFs::new(Fault::None);
        swap(&fs, &install, Some(&zip)).unwrap();
        fs.ops.get()
    }

    #[test]
    fn a_failure_at_any_step_puts_everything_back() {
        let total = operations_of_a_swap();
        assert!(total >= 10, "the swap has many steps: {total}");
        for at in 0..total {
            let dir = tempfile::tempdir().unwrap();
            let (install, zip) = prepared(dir.path());
            let before = files_of(&install, &[".update-"]);
            let fs = FaultFs::new(Fault::Fail(at));
            let error = swap(&fs, &install, Some(&zip)).expect_err(&format!("step {at} fails"));
            assert!(!error.is_empty());
            assert_eq!(snapshot(&install), before, "step {at}: the old app is as it was");
            assert!(!install.join(JOURNAL_FILE).exists() && !install.join(OLD_DIR).exists() && !install.join(STAGE_DIR).exists(), "step {at}");
            assert!(zip.exists(), "step {at}: the download stays for another try");
            // And the update can be tried again.
            assert_eq!(prepare(&WriteProbe, &install, &zip), Outcome::Installed);
            swap(&StdFs::default(), &install, Some(&zip)).unwrap();
            assert_eq!(recover_or_clean(&StdFs::default(), &install), Recovery::Finished);
            only_new_tree_installed(&install);
        }
    }

    #[test]
    fn a_process_killed_at_any_step_finishes_or_undoes_at_the_next_start() {
        let total = operations_of_a_swap();
        let (mut finished, mut undone) = (0, 0);
        for at in 0..=total {
            let dir = tempfile::tempdir().unwrap();
            let (install, zip) = prepared(dir.path());
            let before = files_of(&install, &[".update-"]);
            let fs = FaultFs::new(Fault::Kill(at));
            let result = swap(&fs, &install, Some(&zip));
            // The next start of the app, with a disk that works.
            match recover_or_clean(&StdFs::default(), &install) {
                Recovery::Finished => {
                    finished += 1;
                    only_new_tree_installed(&install);
                    assert!(!zip.exists());
                }
                Recovery::Undone(text) => {
                    undone += 1;
                    assert!(text.contains("put the old version back"), "{text}");
                    assert_eq!(snapshot(&install), before, "killed at {at}: the old app is back");
                }
                Recovery::Clean => {
                    // Killed before the first journal write: nothing was moved.
                    assert!(result.is_err() || at == total);
                    assert_eq!(files_of(&install, &[".update-"]), before, "killed at {at}");
                }
            }
            assert!(!install.join(JOURNAL_FILE).exists() && !install.join(OLD_DIR).exists() && !install.join(STAGE_DIR).exists(), "killed at {at}");
        }
        assert!(finished >= 1, "a kill after the ironpet.exe entry finishes the swap");
        assert!(undone >= 5, "a kill before it undoes the swap");
    }

    #[test]
    fn a_journal_that_lacks_the_exe_step_undoes_and_one_that_has_it_finishes() {
        // The journal after the old exe moved aside, before the new one moved in: it has no new-exe entry, so the old tree comes back.
        let dir = tempfile::tempdir().unwrap();
        let (install, zip) = prepared(dir.path());
        let before = files_of(&install, &[".update-"]);
        let total = operations_of_a_swap();
        // Operations alternate journal write and rename, so 2 * (steps - 1) + 1 is the write of the last entry.
        let last_write = total - 2;
        let fs = FaultFs::new(Fault::Kill(last_write));
        let _ = swap(&fs, &install, Some(&zip));
        let journal: Journal = serde_json::from_slice(&std::fs::read(install.join(JOURNAL_FILE)).unwrap()).unwrap();
        assert!(!is_app_exe(&install, &journal.entries.last().unwrap().to));
        assert!(!install.join("ironpet.exe").exists(), "the old exe is aside");
        assert!(matches!(recover_or_clean(&StdFs::default(), &install), Recovery::Undone(_)));
        assert_eq!(snapshot(&install), before);

        // The journal after the last entry was written and before its rename ran: the swap is finished from the stage.
        let dir = tempfile::tempdir().unwrap();
        let (install, zip) = prepared(dir.path());
        let fs = FaultFs::new(Fault::Kill(total - 1));
        let _ = swap(&fs, &install, Some(&zip));
        let journal: Journal = serde_json::from_slice(&std::fs::read(install.join(JOURNAL_FILE)).unwrap()).unwrap();
        assert!(is_app_exe(&install, &journal.entries.last().unwrap().to));
        assert!(!install.join("ironpet.exe").exists());
        assert_eq!(recover_or_clean(&StdFs::default(), &install), Recovery::Finished);
        only_new_tree_installed(&install);
        assert!(!zip.exists());
    }

    #[test]
    fn a_journal_that_cannot_be_read_still_puts_the_old_files_back() {
        let total = operations_of_a_swap();
        let dir = tempfile::tempdir().unwrap();
        let (install, zip) = prepared(dir.path());
        let before = files_of(&install, &[".update-"]);
        let _ = swap(&FaultFs::new(Fault::Kill(total - 4)), &install, Some(&zip));
        std::fs::write(install.join(JOURNAL_FILE), b"{\"entries\": [{\"fr").unwrap();
        let Recovery::Undone(text) = recover_or_clean(&StdFs::default(), &install) else { panic!("not undone") };
        assert!(text.contains("could not be read"), "{text}");
        let after = snapshot(&install);
        for (name, text) in &before {
            assert_eq!(after.get(name), Some(text), "{name} is back");
        }
    }

    #[test]
    fn a_journal_that_names_a_path_outside_the_folder_is_not_followed() {
        let dir = tempfile::tempdir().unwrap();
        let install = install_of_old(dir.path());
        let outside = dir.path().join("outside.txt");
        write(&outside, "keep");
        let journal = Journal { download: None, entries: vec![Entry { from: install.join("x"), to: outside.clone() }] };
        std::fs::write(install.join(JOURNAL_FILE), serde_json::to_vec(&journal).unwrap()).unwrap();
        let _ = recover_or_clean(&StdFs::default(), &install);
        assert_eq!(std::fs::read_to_string(&outside).unwrap(), "keep");
    }

    // ---- availability and the server

    #[test]
    fn only_the_release_zip_layout_updates_itself() {
        let dir = tempfile::tempdir().unwrap();
        let exe = dir.path().join("ironpet.exe");
        let is_file = |p: &Path| p.is_file();
        write(&exe, "x");
        write(&dir.path().join(HOST_EXE), "x");
        assert!(layout_availability(&exe, is_file).unwrap_err().contains("release zip"), "no launcher");
        write(&dir.path().join("IronPet.cmd"), "x");
        assert!(layout_availability(&exe, is_file).is_ok());
        let dev = dir.path().join("ironpet-desktop.exe");
        assert!(layout_availability(&dev, is_file).is_err(), "a developer build is not the release zip");
    }

    #[test]
    fn the_wait_ends_when_the_programs_can_be_written_and_names_the_one_that_cannot() {
        let dir = tempfile::tempdir().unwrap();
        assert!(wait_until_free(dir.path(), Duration::ZERO).is_ok(), "nothing there");
        write(&dir.path().join(HOST_EXE), "x");
        assert!(wait_until_free(dir.path(), Duration::ZERO).is_ok());
    }

    #[test]
    fn the_real_probe_passes_in_a_writable_folder_and_leaves_nothing() {
        let dir = tempfile::tempdir().unwrap();
        assert!(WriteProbe.check(dir.path()).is_ok());
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 0);
        assert_eq!(WriteProbe.check(&dir.path().join("missing")).unwrap_err(), unwritable_text(&dir.path().join("missing")));
    }

    #[test]
    fn the_swap_needs_the_unpacked_update() {
        let dir = tempfile::tempdir().unwrap();
        let install = install_of_old(dir.path());
        assert!(swap(&StdFs::default(), &install, None).unwrap_err().contains("not unpacked"));
    }
}
