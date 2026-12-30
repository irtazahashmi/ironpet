//! The updater of the desktop app on Linux (and, later, Windows): it finds a newer signed release, downloads it in the background, checks
//! the signature and the version inside the file, and holds it until the person presses "Restart to update".
//!
//! What this file decides: which release to take (`select_release`), whether a file is the one the release signed (`verify`,
//! `check_file_version`), when to ask GitHub again, what Settings says in each state, and when a restart waits for a recording or an
//! agent turn (`busy_reason`). The network, the disk and the package tool sit behind `ReleaseFeed`, `Downloader` and `Installer`, so the
//! tests run the whole path with fakes and a throwaway key. The app side only reaches the system (`desktop/app/src/updates/self_update.rs`).

use std::path::{Path, PathBuf};

use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use serde_json::Value;

use super::{is_newer, parse_version, Release, CHECK_EVERY_SECS};

/// The public half of the release signing key, as Sparkle prints it (base64 of 32 bytes). The release workflows set
/// `IRONPET_UPDATE_PUBLIC_KEY` for the build. A build without it never updates itself and keeps the notice.
pub const UPDATE_PUBLIC_KEY: Option<&str> = option_env!("IRONPET_UPDATE_PUBLIC_KEY");

/// The key of this build, or None when the build has none.
pub fn public_key() -> Option<&'static str> {
    UPDATE_PUBLIC_KEY.map(str::trim).filter(|key| !key.is_empty())
}

/// The newest releases, drafts first filtered out by the reader. The app reads this and not `releases/latest`, because a release
/// often has no Windows zip.
pub const RELEASES_URL: &str = "https://api.github.com/repos/irtazahashmi/ironpet/releases?per_page=20";

/// The largest file the updater downloads. Ed25519 is not streaming, so the whole file is read into memory to check it.
/// The Windows zip of a release is 99,036,190 bytes (release-windows.yml, Compress-Archive) and the one the update test builds is
/// 93,982,043 bytes (it holds ironpet-speech.exe, 26.7 MB unpacked). 128 MiB leaves 35 % room for the next feature and still bounds
/// the memory of the check.
pub const MAX_ASSET_BYTES: u64 = 128 * 1024 * 1024;
/// The largest `.sig` file. A signature is 88 characters.
pub const MAX_SIG_BYTES: u64 = 4096;
/// After a failed check or download the next automatic try comes after this, not after a whole day.
pub const RETRY_AFTER_FAILURE_SECS: u64 = 60 * 60;

/// Hosts a release asset may come from besides the feed's own origin. ureq follows GitHub's redirect to the asset store, and the
/// signature decides whether the bytes are accepted.
const ASSET_HOSTS: [&str; 4] =
    ["github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com", "github-releases.githubusercontent.com"];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Platform {
    Linux,
    Windows,
}

/// The name of this platform's asset in the release `version`. The name must match exactly.
pub fn asset_name(platform: Platform, version: &str) -> String {
    match platform {
        Platform::Linux => format!("IronPet-{version}-linux-amd64.deb"),
        Platform::Windows => format!("IronPet-{version}-windows-x64-unsigned.zip"),
    }
}

/// `<asset>.sig`, the file the release workflow writes next to each asset.
pub fn sig_name(asset: &str) -> String {
    format!("{asset}.sig")
}

// ---------------------------------------------------------------------------------------------------------------------------------
// Where the releases come from.

/// The address of the release list and the rule for the addresses of the assets in it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Feed {
    pub url: String,
    /// `scheme://host:port` of a test feed. Assets may come from it besides GitHub.
    origin: Option<String>,
}

impl Feed {
    pub fn github() -> Self {
        Self { url: RELEASES_URL.to_string(), origin: None }
    }

    /// The feed named by `IRONPET_UPDATE_FEED`: an `https://` address, or `http://127.0.0.1`. Nothing else is accepted. The built-in key
    /// still decides which file is installed, so this changes where the app looks and nothing about whom it trusts.
    pub fn from_env(value: Option<&str>) -> Result<Self, String> {
        let Some(value) = value.map(str::trim).filter(|v| !v.is_empty()) else { return Ok(Self::github()) };
        let url = url::Url::parse(value).map_err(|e| format!("IRONPET_UPDATE_FEED is not an address: {e}"))?;
        let loopback = url.scheme() == "http" && url.host_str() == Some("127.0.0.1");
        if url.scheme() != "https" && !loopback {
            return Err("IRONPET_UPDATE_FEED must start with https:// or http://127.0.0.1".to_string());
        }
        if !url.username().is_empty() || url.password().is_some() {
            return Err("IRONPET_UPDATE_FEED must not hold a user name or a password".to_string());
        }
        Ok(Self { origin: origin_of(&url), url: url.to_string() })
    }

    /// Whether an asset may be downloaded from this address: the feed's own origin, or https from github.com and its asset hosts.
    pub fn allows_asset(&self, address: &str) -> bool {
        let Ok(url) = url::Url::parse(address) else { return false };
        if !url.username().is_empty() || url.password().is_some() {
            return false;
        }
        if self.origin.is_some() && origin_of(&url) == self.origin {
            return true;
        }
        url.scheme() == "https" && url.port().is_none() && url.host_str().is_some_and(|host| ASSET_HOSTS.contains(&host))
    }
}

fn origin_of(url: &url::Url) -> Option<String> {
    Some(format!("{}://{}:{}", url.scheme(), url.host_str()?, url.port_or_known_default()?))
}

/// The list of releases as text. The app answers with GitHub's reply, and a test with a fake one.
pub trait ReleaseFeed {
    fn releases(&self) -> Result<String, String>;
}

/// The files of a release. Both calls enforce a size limit. `download` writes to `dest`, which may hold a partial file when it fails.
pub trait Downloader {
    fn download(&self, url: &str, dest: &Path, max_bytes: u64) -> Result<(), String>;
    fn text(&self, url: &str, max_bytes: u64) -> Result<String, String>;
}

fn agent() -> ureq::Agent {
    ureq::AgentBuilder::new()
        .timeout_connect(std::time::Duration::from_secs(15))
        .timeout_read(std::time::Duration::from_secs(60))
        .user_agent("IronPet-Desktop")
        .build()
}

/// GitHub's own answer, or the test feed's. The request names only the app, no version and nothing about the person or the computer.
pub struct HttpFeed(pub String);

impl ReleaseFeed for HttpFeed {
    fn releases(&self) -> Result<String, String> {
        use std::io::Read;
        let response = agent().get(&self.0).set("Accept", "application/vnd.github+json").call().map_err(|e| e.to_string())?;
        let mut text = String::new();
        // Twenty releases with their assets are some hundred kilobytes. Four megabytes is a generous limit.
        response.into_reader().take(4 << 20).read_to_string(&mut text).map_err(|e| e.to_string())?;
        Ok(text)
    }
}

pub struct HttpDownloader;

impl Downloader for HttpDownloader {
    fn download(&self, url: &str, dest: &Path, max_bytes: u64) -> Result<(), String> {
        use std::io::{Read, Write};
        let response = agent().get(url).call().map_err(|e| format!("Could not download the update: {e}"))?;
        let mut file = std::fs::File::create(dest).map_err(|e| format!("Cannot save the update: {e}"))?;
        let mut reader = response.into_reader().take(max_bytes + 1);
        let mut written = 0u64;
        let mut buffer = vec![0u8; 64 * 1024];
        loop {
            let n = reader.read(&mut buffer).map_err(|e| format!("The download stopped: {e}"))?;
            if n == 0 {
                break;
            }
            written += n as u64;
            if written > max_bytes {
                return Err(format!("The update is larger than {} MB, so it was not downloaded.", max_bytes / (1024 * 1024)));
            }
            file.write_all(&buffer[..n]).map_err(|e| format!("Cannot save the update: {e}"))?;
        }
        file.sync_all().map_err(|e| format!("Cannot save the update: {e}"))
    }

    fn text(&self, url: &str, max_bytes: u64) -> Result<String, String> {
        use std::io::Read;
        let response = agent().get(url).call().map_err(|e| format!("Could not download the signature: {e}"))?;
        let mut text = String::new();
        response.into_reader().take(max_bytes).read_to_string(&mut text).map_err(|e| format!("Could not read the signature: {e}"))?;
        Ok(text)
    }
}

// ---------------------------------------------------------------------------------------------------------------------------------
// Which release.

/// The release the app takes, with this platform's file and its signature.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Selection {
    Offer { version: String, asset_url: String, sig_url: String, page: String },
    /// The newest newer release has this platform's file but no `.sig`. Nothing is downloaded.
    Unsigned(Release),
    /// A newer release exists, but none has a signed file for this platform. The old notice with its link.
    NoticeOnly(Release),
    Nothing,
}

/// Reads GitHub's answer for `releases` and picks the highest release newer than `current` that has this platform's signed asset.
/// Drafts, prereleases and tags that are no version are dropped.
pub fn select_release(releases_json: &str, current: &str, platform: Platform, feed: &Feed) -> Selection {
    let Ok(Value::Array(list)) = serde_json::from_str::<Value>(releases_json) else { return Selection::Nothing };
    let flag = |item: &Value, key: &str| item.get(key).and_then(Value::as_bool).unwrap_or(false);
    let mut newer: Vec<(([u64; 3], bool), Release, &Value)> = Vec::new();
    for item in &list {
        if flag(item, "draft") || flag(item, "prerelease") {
            continue;
        }
        let Some(tag) = item.get("tag_name").and_then(Value::as_str) else { continue };
        let version = tag.strip_prefix('v').unwrap_or(tag).to_string();
        let Some(parsed) = parse_version(&version) else { continue };
        let Some(page) = item.get("html_url").and_then(Value::as_str).filter(|u| u.starts_with("https://github.com/")) else { continue };
        if !is_newer(&version, current) {
            continue;
        }
        newer.push(((parsed.0, !parsed.1), Release { version, url: page.to_string() }, item));
    }
    newer.sort_by(|a, b| b.0.cmp(&a.0));
    let asset_url = |item: &Value, name: &str| -> Option<String> {
        item.get("assets")?
            .as_array()?
            .iter()
            .find(|asset| asset.get("name").and_then(Value::as_str) == Some(name))
            .and_then(|asset| asset.get("browser_download_url")?.as_str())
            .map(str::to_string)
    };
    for (_, release, item) in &newer {
        let name = asset_name(platform, &release.version);
        let (Some(file), Some(sig)) = (asset_url(item, &name), asset_url(item, &sig_name(&name))) else { continue };
        if feed.allows_asset(&file) && feed.allows_asset(&sig) {
            return Selection::Offer { version: release.version.clone(), asset_url: file, sig_url: sig, page: release.url.clone() };
        }
    }
    match newer.first() {
        Some((_, release, item)) if asset_url(item, &asset_name(platform, &release.version)).is_some() => Selection::Unsigned(release.clone()),
        Some((_, release, _)) => Selection::NoticeOnly(release.clone()),
        None => Selection::Nothing,
    }
}

// ---------------------------------------------------------------------------------------------------------------------------------
// Is it the file the release signed.

/// Checks `sig_b64` (base64 of a 64-byte Ed25519 signature, Sparkle's format) over the whole of `bytes` against `public_key_b64`
/// (base64 of 32 bytes).
pub fn verify(bytes: &[u8], sig_b64: &str, public_key_b64: &str) -> Result<(), String> {
    let clean = |text: &str| text.chars().filter(|c| !c.is_whitespace()).collect::<String>();
    let key = STANDARD.decode(clean(public_key_b64)).map_err(|_| "This build's update key is not valid.".to_string())?;
    let sig = STANDARD.decode(clean(sig_b64)).map_err(|_| "The signature file is not a signature.".to_string())?;
    if sig.len() != 64 {
        return Err("The signature file is not a signature.".to_string());
    }
    ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, key)
        .verify(bytes, &sig)
        .map_err(|_| "The signature does not match the file.".to_string())
}

/// The signature covers only the bytes, so the version inside the file is read too (`dpkg-deb -f <deb> Version`). It must be the offered
/// version and newer than the running one. A deb writes a prerelease with `~`, a tag with `-`.
pub fn check_file_version(file_version: &str, offered: &str, current: &str) -> Result<(), String> {
    let found = file_version.trim().replace('~', "-");
    if found != offered {
        return Err(format!("The file says it is IronPet {}, but the release is {offered}.", file_version.trim()));
    }
    if !is_newer(&found, current) {
        return Err(format!("The file is IronPet {found}, which is not newer than the version that is running."));
    }
    Ok(())
}

// ---------------------------------------------------------------------------------------------------------------------------------
// The install.

/// What the platform's installer did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    Installed,
    /// The person dismissed the password prompt, or is not allowed to install.
    Cancelled,
    /// The helper found the file different from the one the app verified (exit 3). Nothing was installed.
    Changed,
    /// The update could not start and nothing was touched: the install folder is not writable. The text is shown as it is, with the link
    /// to the release page.
    Blocked(String),
    Failed(String),
}

/// A verified download: the file, and the SHA-256 (lowercase hex) of the exact bytes that were verified. The installer passes both to
/// the root helper, which refuses a file whose hash is another.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pick {
    pub path: PathBuf,
    pub sha256: String,
}

/// The lowercase hex SHA-256 of `bytes`.
pub fn sha256_hex(bytes: &[u8]) -> String {
    ring::digest::digest(&ring::digest::SHA256, bytes).as_ref().iter().map(|b| format!("{b:02x}")).collect()
}

/// The platform's way to read the version of a file and install it.
pub trait Installer {
    /// Whether this install can update itself, or why not.
    fn available(&self) -> Result<(), String>;
    /// The version written inside the file at `path`.
    fn file_version(&self, path: &Path) -> Result<String, String>;
    /// Installs the file. Blocks until the system's password prompt and the install are over.
    fn install(&self, pick: &Pick) -> Outcome;
}

/// The root-owned script of the package that copies the file out of the user's folder, checks its hash and runs apt-get on the copy.
pub const INSTALL_HELPER: &str = "/usr/lib/ironpet/install-update";
/// What the helper exits with when the file is not the one that was verified.
pub const EXIT_CHANGED: i32 = 3;
pub const LINUX_EXE: &str = "/usr/bin/ironpet";

/// What `pkexec` and `apt-get` answered, as an outcome. Exit 126 and 127 are what pkexec returns for a dismissed prompt and for "not
/// authorized". `last_line` is the last line apt printed on its error stream.
pub fn exit_outcome(code: Option<i32>, last_line: &str) -> Outcome {
    match code {
        Some(0) => Outcome::Installed,
        Some(126) | Some(127) => Outcome::Cancelled,
        Some(EXIT_CHANGED) => Outcome::Changed,
        other => {
            let line = last_line.trim();
            Outcome::Failed(match (line.is_empty(), other) {
                (false, _) => line.to_string(),
                (true, Some(code)) => format!("The install stopped with exit code {code}."),
                (true, None) => "The install was stopped by a signal.".to_string(),
            })
        }
    }
}

/// The command that installs `pick`: `pkexec /usr/lib/ironpet/install-update <path> <sha256>`. `elevate` is the test build's replacement
/// for `pkexec` (`IRONPET_E2E_ELEVATE`): empty runs the helper directly, as root.
pub fn install_command(pick: &Pick, elevate: Option<&str>) -> (String, Vec<String>) {
    let args = [INSTALL_HELPER.to_string(), pick.path.display().to_string(), pick.sha256.clone()];
    match elevate {
        Some("") => (args[0].clone(), args[1..].to_vec()),
        other => (other.unwrap_or("pkexec").to_string(), args.to_vec()),
    }
}

/// Whether the helper is one the app may hand a file to: owned by root, and not writable by anyone else (mode 0755). `meta` is its
/// owner and mode, None when it is missing.
pub fn helper_availability(meta: Option<(u32, u32)>) -> Result<(), String> {
    match meta {
        None => Err(format!("{INSTALL_HELPER} is missing, so IronPet cannot install an update.")),
        Some((uid, mode)) if uid != 0 || mode & 0o022 != 0 || mode & 0o100 == 0 => {
            Err(format!("{INSTALL_HELPER} is not owned by root with mode 0755, so IronPet does not use it."))
        }
        Some(_) => Ok(()),
    }
}

/// Whether an install at `exe` can update itself: it is the packaged `/usr/bin/ironpet`, the helper is the package's, and there is a way
/// to ask for the password.
pub fn linux_availability(exe: &Path, has_pkexec: bool, elevate_set: bool, helper: Option<(u32, u32)>) -> Result<(), String> {
    if exe != Path::new(LINUX_EXE) {
        return Err("This copy of IronPet was not installed from the .deb package, so it cannot update itself.".to_string());
    }
    helper_availability(helper)?;
    if !has_pkexec && !elevate_set {
        return Err("pkexec is not installed, so IronPet cannot ask for the password an update needs.".to_string());
    }
    Ok(())
}

pub struct LinuxInstaller;

impl LinuxInstaller {
    /// `IRONPET_E2E_ELEVATE`, read only by a test build. A release build does not even hold the name.
    #[cfg(feature = "e2e-hooks")]
    fn elevate() -> Option<String> {
        std::env::var("IRONPET_E2E_ELEVATE").ok()
    }

    #[cfg(not(feature = "e2e-hooks"))]
    fn elevate() -> Option<String> {
        None
    }
}

#[cfg(unix)]
fn helper_meta() -> Option<(u32, u32)> {
    use std::os::unix::fs::MetadataExt;
    let meta = std::fs::metadata(INSTALL_HELPER).ok().filter(|m| m.is_file())?;
    Some((meta.uid(), meta.mode() & 0o7777))
}

#[cfg(not(unix))]
fn helper_meta() -> Option<(u32, u32)> {
    None
}

fn on_path(program: &str) -> bool {
    std::env::var_os("PATH").is_some_and(|paths| std::env::split_paths(&paths).any(|dir| dir.join(program).is_file()))
}

impl Installer for LinuxInstaller {
    fn available(&self) -> Result<(), String> {
        let exe = std::env::current_exe().map_err(|e| format!("Cannot find the running program: {e}"))?;
        linux_availability(&exe, on_path("pkexec"), Self::elevate().is_some(), helper_meta())
    }

    fn file_version(&self, path: &Path) -> Result<String, String> {
        let output = std::process::Command::new("dpkg-deb")
            .arg("-f")
            .arg(path)
            .arg("Version")
            .stdin(std::process::Stdio::null())
            .output()
            .map_err(|e| format!("Cannot read the version in the file: {e}"))?;
        let version = String::from_utf8_lossy(&output.stdout).trim().to_string();
        if !output.status.success() || version.is_empty() {
            return Err("The file is not an IronPet package.".to_string());
        }
        Ok(version)
    }

    fn install(&self, pick: &Pick) -> Outcome {
        let (program, args) = install_command(pick, Self::elevate().as_deref());
        let output = match std::process::Command::new(&program).args(&args).stdin(std::process::Stdio::null()).output() {
            Ok(output) => output,
            Err(e) => return Outcome::Failed(format!("Cannot run {program}: {e}")),
        };
        let last = |bytes: &[u8]| String::from_utf8_lossy(bytes).lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("").to_string();
        let line = match last(&output.stderr) {
            line if line.is_empty() => last(&output.stdout),
            line => line,
        };
        exit_outcome(output.status.code(), &line)
    }
}

// ---------------------------------------------------------------------------------------------------------------------------------
// Busy.

/// What the person is doing that a restart would cut off.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Activity {
    pub agent_turn: bool,
    pub voice_recording: bool,
    pub meeting_recording: bool,
}

/// What a restart waits for, in the words of the button ("Restarts when <this> ends"). None when nothing is busy.
pub fn busy_reason(activity: &Activity) -> Option<&'static str> {
    if activity.meeting_recording {
        Some("the meeting recording")
    } else if activity.voice_recording {
        Some("the voice recording")
    } else if activity.agent_turn {
        Some("the agent turn")
    } else {
        None
    }
}

// ---------------------------------------------------------------------------------------------------------------------------------
// The state machine.

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum State {
    #[default]
    Idle,
    /// The last check found nothing newer.
    Newest { version: String },
    /// A newer release exists but the app cannot take it: the old notice.
    Notice(Release),
    Downloading { version: String },
    /// Downloaded, checked and waiting for the button. `note` says why a try ended, such as a dismissed password prompt.
    Ready { version: String, path: PathBuf, sha256: String, note: Option<String> },
    /// The button was pressed while something was busy. The restart runs as soon as it ends.
    Waiting { version: String, path: PathBuf, sha256: String, reason: &'static str },
    Installing { version: String, path: PathBuf, sha256: String },
    Failed { text: String, page: Option<String> },
}

impl State {
    /// The line under "Check for updates automatically".
    pub fn line(&self) -> String {
        match self {
            State::Idle => String::new(),
            State::Newest { version } => format!("IronPet {version} is the newest version."),
            State::Notice(release) => format!("A new version is available: {}", release.version),
            State::Downloading { version } => format!("Downloading IronPet {version}\u{2026}"),
            State::Ready { version, note: None, .. } | State::Waiting { version, .. } => format!("IronPet {version} is ready"),
            State::Ready { version, note: Some(note), .. } => format!("IronPet {version} is ready. {note}"),
            State::Installing { version, .. } => format!("Installing IronPet {version}\u{2026}"),
            State::Failed { text, .. } => text.clone(),
        }
    }

    /// The button under the line and whether it can be pressed.
    pub fn button(&self) -> Option<(String, bool)> {
        match self {
            State::Ready { .. } => Some(("Restart to update".to_string(), true)),
            State::Waiting { reason, .. } => Some((format!("Restarts when {reason} ends"), false)),
            State::Installing { .. } => Some(("Installing\u{2026}".to_string(), false)),
            _ => None,
        }
    }

    /// The release page to link: with a notice, and with a failure that has one.
    pub fn page(&self) -> Option<&str> {
        match self {
            State::Notice(release) => Some(&release.url),
            State::Failed { page, .. } => page.as_deref(),
            _ => None,
        }
    }

    /// The version of a downloaded update, while one waits for a restart.
    pub fn ready_version(&self) -> Option<&str> {
        match self {
            State::Ready { version, .. } | State::Waiting { version, .. } => Some(version),
            _ => None,
        }
    }
}

/// Everything one check needs from outside.
pub struct Env<'a> {
    pub feed: &'a dyn ReleaseFeed,
    pub rule: &'a Feed,
    pub files: &'a dyn Downloader,
    pub installer: &'a dyn Installer,
    pub platform: Platform,
    pub public_key: &'a str,
    /// The folder of the downloads: `<desktop config dir>/updates`.
    pub dir: &'a Path,
}

#[derive(Debug, Default, Clone)]
pub struct Updater {
    state: State,
    next_check: u64,
}

impl Updater {
    pub fn state(&self) -> &State {
        &self.state
    }

    /// Forgets what the last check found, as when the person turns the check off. A download that is ready stays on disk.
    pub fn reset(&mut self) {
        self.state = State::Idle;
        self.next_check = 0;
    }

    fn set(&mut self, state: State, on_change: &mut dyn FnMut(&State)) {
        self.state = state;
        on_change(&self.state);
    }

    /// One turn of the check. It runs when the setting is on and the last check is a day old (an hour after a failure), or when `force`
    /// is set, as for "Check for Updates...". `on_change` hears each state, so Settings shows "Downloading" while the file comes in.
    /// Returns whether a check ran. A build with no release version (`current` None) never checks.
    pub fn turn(&mut self, now: u64, current: Option<&str>, enabled: bool, force: bool, env: &Env, on_change: &mut dyn FnMut(&State)) -> bool {
        let Some(current) = current else { return false };
        if matches!(self.state, State::Installing { .. }) {
            return false;
        }
        if !force && (!enabled || now < self.next_check) {
            return false;
        }
        self.next_check = now + CHECK_EVERY_SECS;
        clean_dir(env.dir, self.state.ready_path());
        let text = match env.feed.releases() {
            Ok(text) => text,
            Err(e) => {
                self.next_check = now + RETRY_AFTER_FAILURE_SECS;
                // A check nobody asked for fails quietly and keeps what is shown. An update that is ready stays ready either way.
                if force && !self.state.holds_update() {
                    self.set(State::Failed { text: format!("Could not check for updates: {e}"), page: None }, on_change);
                }
                return true;
            }
        };
        let holding = self.state.ready_version().map(str::to_string);
        match select_release(&text, current, env.platform, env.rule) {
            Selection::Offer { version, asset_url, sig_url, page } => {
                if holding.as_deref() == Some(version.as_str()) {
                    return true;
                }
                let before = self.state.clone();
                self.fetch(now, current, &version, &asset_url, &sig_url, &page, env, on_change);
                // A newer release that fails to download must not make an update that is already ready disappear.
                if before.holds_update() && matches!(self.state, State::Failed { .. }) {
                    self.set(before, on_change);
                }
            }
            _ if holding.is_some() => {}
            Selection::Unsigned(release) => {
                let text = format!("IronPet {} has no signature, so it was not downloaded.", release.version);
                self.set(State::Failed { text, page: Some(release.url) }, on_change);
            }
            Selection::NoticeOnly(release) => self.set(State::Notice(release), on_change),
            Selection::Nothing => self.set(State::Newest { version: current.to_string() }, on_change),
        }
        true
    }

    #[allow(clippy::too_many_arguments)]
    fn fetch(&mut self, now: u64, current: &str, version: &str, asset_url: &str, sig_url: &str, page: &str, env: &Env, on_change: &mut dyn FnMut(&State)) {
        self.set(State::Downloading { version: version.to_string() }, on_change);
        let name = asset_name(env.platform, version);
        let part = env.dir.join(format!("{name}.part"));
        let done = env.dir.join(&name);
        let result: Result<String, String> = (|| {
            std::fs::create_dir_all(env.dir).map_err(|e| format!("Cannot save the update: {e}"))?;
            let sig = env.files.text(sig_url, MAX_SIG_BYTES)?;
            env.files.download(asset_url, &part, MAX_ASSET_BYTES)?;
            let bytes = std::fs::read(&part).map_err(|e| format!("Cannot read the download: {e}"))?;
            verify(&bytes, &sig, env.public_key)?;
            let hash = sha256_hex(&bytes);
            drop(bytes);
            check_file_version(&env.installer.file_version(&part)?, version, current)?;
            std::fs::rename(&part, &done).map_err(|e| format!("Cannot save the update: {e}"))?;
            Ok(hash)
        })();
        match result {
            Ok(sha256) => self.set(State::Ready { version: version.to_string(), path: done, sha256, note: None }, on_change),
            Err(e) => {
                let _ = std::fs::remove_file(&part);
                let _ = std::fs::remove_file(&done);
                self.next_check = now + RETRY_AFTER_FAILURE_SECS;
                let text = format!("IronPet {version} was not installed. {e}");
                self.set(State::Failed { text, page: Some(page.to_string()) }, on_change);
            }
        }
    }

    /// The person pressed "Restart to update". Returns the file to install now, or None when nothing is ready or something is busy: then
    /// the state is `Waiting` and `poll_waiting` returns the file once it ends.
    pub fn request_install(&mut self, activity: &Activity, on_change: &mut dyn FnMut(&State)) -> Option<Pick> {
        let (version, path, sha256) = match &self.state {
            State::Ready { version, path, sha256, .. } | State::Waiting { version, path, sha256, .. } => (version.clone(), path.clone(), sha256.clone()),
            _ => return None,
        };
        match busy_reason(activity) {
            Some(reason) => {
                self.set(State::Waiting { version, path, sha256, reason }, on_change);
                None
            }
            None => {
                self.set(State::Installing { version, path: path.clone(), sha256: sha256.clone() }, on_change);
                Some(Pick { path, sha256 })
            }
        }
    }

    /// Called often while the state is `Waiting`: follows the reason, and returns the file to install once nothing is busy.
    pub fn poll_waiting(&mut self, activity: &Activity, on_change: &mut dyn FnMut(&State)) -> Option<Pick> {
        if matches!(self.state, State::Waiting { .. }) {
            self.request_install(activity, on_change)
        } else {
            None
        }
    }

    /// The installer is done. Returns true when the app must now stop its server, start the new version and quit.
    pub fn install_done(&mut self, now: u64, outcome: Outcome, on_change: &mut dyn FnMut(&State)) -> bool {
        let State::Installing { version, path, sha256 } = self.state.clone() else { return false };
        match outcome {
            Outcome::Installed => true,
            Outcome::Cancelled => {
                let note = Some("The update was cancelled. Nothing changed.".to_string());
                self.set(State::Ready { version, path, sha256, note }, on_change);
                false
            }
            Outcome::Changed => {
                let _ = std::fs::remove_file(&path);
                self.next_check = now + RETRY_AFTER_FAILURE_SECS;
                let text = "The update file changed after its check. Nothing was installed.".to_string();
                self.set(State::Failed { text, page: None }, on_change);
                false
            }
            Outcome::Blocked(text) => {
                self.next_check = now + RETRY_AFTER_FAILURE_SECS;
                self.set(State::Failed { text, page: Some(release_page(&version)) }, on_change);
                false
            }
            Outcome::Failed(line) => {
                let _ = std::fs::remove_file(&path);
                self.next_check = now + RETRY_AFTER_FAILURE_SECS;
                self.set(State::Failed { text: format!("IronPet {version} was not installed. {line}"), page: None }, on_change);
                false
            }
        }
    }
}

/// The page of a release on GitHub.
pub fn release_page(version: &str) -> String {
    format!("https://github.com/irtazahashmi/ironpet/releases/tag/v{version}")
}

impl Updater {
    /// The files could not be replaced (a file in use, a full disk) and the old app was put back. The update stays ready, with the
    /// reason, so it can be tried again.
    pub fn install_undone(&mut self, why: String, on_change: &mut dyn FnMut(&State)) {
        let State::Installing { version, path, sha256 } = self.state.clone() else { return };
        self.set(State::Ready { version, path, sha256, note: Some(why) }, on_change);
    }

    /// Shows a failure the updater did not cause itself, such as an update that was undone at the start of the app.
    pub fn show_failure(&mut self, text: String, on_change: &mut dyn FnMut(&State)) {
        self.set(State::Failed { text, page: None }, on_change);
    }
}

impl State {
    fn holds_update(&self) -> bool {
        matches!(self, State::Ready { .. } | State::Waiting { .. })
    }

    fn ready_path(&self) -> Option<&Path> {
        match self {
            State::Ready { path, .. } | State::Waiting { path, .. } | State::Installing { path, .. } => Some(path),
            _ => None,
        }
    }
}

/// Deletes what an earlier run left in the downloads folder: partial files and old packages. `keep` is the file that is ready.
pub fn clean_dir(dir: &Path, keep: Option<&Path>) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        if keep != Some(path.as_path()) && path.is_file() {
            let _ = std::fs::remove_file(path);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::signature::{Ed25519KeyPair, KeyPair};
    use std::cell::RefCell;
    use std::collections::HashMap;

    const NOW: u64 = 1_000_000;

    struct Keys {
        pair: Ed25519KeyPair,
        public: String,
    }

    fn keys() -> Keys {
        let rng = ring::rand::SystemRandom::new();
        let pkcs8 = Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
        let pair = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
        let public = STANDARD.encode(pair.public_key().as_ref());
        Keys { pair, public }
    }

    fn sign(keys: &Keys, bytes: &[u8]) -> String {
        STANDARD.encode(keys.pair.sign(bytes).as_ref())
    }

    const PAGE: &str = "https://github.com/irtazahashmi/ironpet/releases/tag/";
    const DL: &str = "https://github.com/irtazahashmi/ironpet/releases/download/";

    /// One release in GitHub's list. `files` are the asset names it holds.
    fn release(tag: &str, files: &[String]) -> Value {
        let assets: Vec<Value> =
            files.iter().map(|n| serde_json::json!({"name": n, "browser_download_url": format!("{DL}{tag}/{n}")})).collect();
        serde_json::json!({"tag_name": tag, "html_url": format!("{PAGE}{tag}"), "draft": false, "prerelease": false, "assets": assets})
    }

    fn signed(version: &str) -> Vec<String> {
        let deb = asset_name(Platform::Linux, version);
        vec![sig_name(&deb), deb]
    }

    fn list(releases: Vec<Value>) -> String {
        Value::Array(releases).to_string()
    }

    fn url_of(version: &str, name: &str) -> String {
        format!("{DL}v{version}/{name}")
    }

    // ---- release selection (S7, S9)

    #[test]
    fn the_highest_newer_release_with_a_signed_file_is_taken() {
        let json = list(vec![release("v0.0.2", &signed("0.0.2")), release("v0.0.3", &signed("0.0.3")), release("v0.0.1", &signed("0.0.1"))]);
        let Selection::Offer { version, asset_url, sig_url, page } = select_release(&json, "0.0.1", Platform::Linux, &Feed::github()) else {
            panic!("no offer")
        };
        assert_eq!(version, "0.0.3");
        assert_eq!(asset_url, url_of("0.0.3", "IronPet-0.0.3-linux-amd64.deb"));
        assert_eq!(sig_url, format!("{}.sig", asset_url));
        assert_eq!(page, format!("{PAGE}v0.0.3"));
    }

    #[test]
    fn a_release_that_is_not_newer_is_refused() {
        let json = list(vec![release("v0.0.1", &signed("0.0.1")), release("v0.0.0", &signed("0.0.0"))]);
        assert_eq!(select_release(&json, "0.0.1", Platform::Linux, &Feed::github()), Selection::Nothing);
        assert_eq!(select_release("[]", "0.0.1", Platform::Linux, &Feed::github()), Selection::Nothing);
        assert_eq!(select_release("not json", "0.0.1", Platform::Linux, &Feed::github()), Selection::Nothing);
        assert_eq!(select_release(r#"{"message":"rate limited"}"#, "0.0.1", Platform::Linux, &Feed::github()), Selection::Nothing);
    }

    #[test]
    fn drafts_prereleases_and_strange_tags_are_dropped() {
        let mut draft = release("v0.0.5", &signed("0.0.5"));
        draft["draft"] = Value::Bool(true);
        let mut pre = release("v0.0.4", &signed("0.0.4"));
        pre["prerelease"] = Value::Bool(true);
        let json = list(vec![draft, pre, release("nightly", &[]), release("v0.0.2", &signed("0.0.2"))]);
        let Selection::Offer { version, .. } = select_release(&json, "0.0.1", Platform::Linux, &Feed::github()) else { panic!("no offer") };
        assert_eq!(version, "0.0.2");
    }

    #[test]
    fn a_release_page_outside_github_is_dropped() {
        let mut odd = release("v0.0.2", &signed("0.0.2"));
        odd["html_url"] = Value::String("https://evil.example/x".into());
        assert_eq!(select_release(&list(vec![odd]), "0.0.1", Platform::Linux, &Feed::github()), Selection::Nothing);
    }

    #[test]
    fn a_newer_release_without_this_platforms_signed_file_falls_back() {
        // The newest has no Linux file at all (a Windows-less release has the opposite hole), the next one is signed.
        let windows_only = vec![asset_name(Platform::Windows, "0.0.3")];
        let json = list(vec![release("v0.0.3", &windows_only), release("v0.0.2", &signed("0.0.2"))]);
        let Selection::Offer { version, .. } = select_release(&json, "0.0.1", Platform::Linux, &Feed::github()) else { panic!("no offer") };
        assert_eq!(version, "0.0.2", "the highest newer release that has a signed Linux file");

        // No newer release has one: the old notice with the link of the newest.
        let json = list(vec![release("v0.0.3", &windows_only)]);
        assert_eq!(
            select_release(&json, "0.0.1", Platform::Linux, &Feed::github()),
            Selection::NoticeOnly(Release { version: "0.0.3".into(), url: format!("{PAGE}v0.0.3") })
        );
        // The same list for Windows: it has the zip but no signature.
        assert!(matches!(select_release(&json, "0.0.1", Platform::Windows, &Feed::github()), Selection::Unsigned(r) if r.version == "0.0.3"));
    }

    #[test]
    fn a_file_without_its_signature_is_not_offered() {
        let deb = asset_name(Platform::Linux, "0.0.2");
        let json = list(vec![release("v0.0.2", std::slice::from_ref(&deb))]);
        assert_eq!(
            select_release(&json, "0.0.1", Platform::Linux, &Feed::github()),
            Selection::Unsigned(Release { version: "0.0.2".into(), url: format!("{PAGE}v0.0.2") })
        );
        // The name must match exactly.
        let json = list(vec![release("v0.0.2", &["IronPet-0.0.2-linux-arm64.deb".to_string(), "IronPet-0.0.2-linux-arm64.deb.sig".to_string()])]);
        assert!(matches!(select_release(&json, "0.0.1", Platform::Linux, &Feed::github()), Selection::NoticeOnly(_)));
    }

    #[test]
    fn asset_addresses_follow_the_origin_rule() {
        let github = Feed::github();
        assert!(github.allows_asset("https://github.com/irtazahashmi/ironpet/releases/download/v1/x.deb"));
        assert!(github.allows_asset("https://objects.githubusercontent.com/x"));
        for bad in [
            "http://github.com/x",
            "https://github.com.evil.example/x",
            "https://evil.example/x",
            "https://user@github.com/x",
            "http://127.0.0.1:8000/x",
            "ftp://github.com/x",
            "file:///etc/passwd",
            "not a url",
        ] {
            assert!(!github.allows_asset(bad), "allowed {bad}");
        }
        let test = Feed::from_env(Some("http://127.0.0.1:8123/releases")).unwrap();
        assert!(test.allows_asset("http://127.0.0.1:8123/a/b.deb"));
        assert!(!test.allows_asset("http://127.0.0.1:9999/a/b.deb"), "another port is another origin");
        assert!(test.allows_asset("https://github.com/x"), "GitHub stays allowed");
        assert!(!test.allows_asset("https://evil.example/x"));
    }

    #[test]
    fn the_feed_variable_accepts_only_https_and_loopback() {
        assert_eq!(Feed::from_env(None).unwrap(), Feed::github());
        assert_eq!(Feed::from_env(Some("  ")).unwrap(), Feed::github());
        assert!(Feed::from_env(Some("https://example.com/releases")).is_ok());
        assert!(Feed::from_env(Some("http://127.0.0.1:1/releases")).is_ok());
        for bad in ["http://example.com/releases", "http://localhost:1/r", "http://127.0.0.2/r", "ftp://127.0.0.1/r", "file:///x", "nope", "https://u:p@example.com/r"] {
            assert!(Feed::from_env(Some(bad)).is_err(), "accepted {bad}");
        }
    }

    // ---- signature and version (S4, S7)

    #[test]
    fn a_good_signature_passes_and_a_changed_byte_a_missing_one_or_another_key_fails() {
        let (mine, other) = (keys(), keys());
        let bytes = b"the package bytes".to_vec();
        let sig = sign(&mine, &bytes);
        assert_eq!(verify(&bytes, &sig, &mine.public), Ok(()));
        assert_eq!(verify(&bytes, &format!("{sig}\n"), &mine.public), Ok(()), "the .sig file ends with a newline");
        let mut flipped = bytes.clone();
        flipped[3] ^= 1;
        assert!(verify(&flipped, &sig, &mine.public).is_err(), "a flipped byte");
        assert!(verify(&bytes, &sign(&other, &bytes), &mine.public).is_err(), "a signature from another key");
        assert!(verify(&bytes, "", &mine.public).is_err(), "an empty signature");
        assert!(verify(&bytes, "AAAA", &mine.public).is_err(), "a short signature");
        assert!(verify(&bytes, "!!!!", &mine.public).is_err(), "not base64");
        assert!(verify(&bytes, &sig, "AAAA").is_err(), "a key of the wrong length");
    }

    #[test]
    fn a_signature_made_by_sparkles_sign_update_verifies() {
        // Made with `sign_update -p` through desktop/release/sign_updates.sh, from a throwaway key.
        let public = "AqeqncwB8zHzcu02lZjdVcPlKGc/T4YDK/LA3XWqwh8=";
        let sig = "97trcBpY/Gn46JGGcpvhXV4Oe8LZiOAFaV6eL14TabtQQztZtwm7mYKyQOPcay5yiTQS74xN/ZYchvtxhSzkCw==";
        assert_eq!(verify(b"ironpet update test vector\n", sig, public), Ok(()));
        assert!(verify(b"ironpet update test vector", sig, public).is_err());
    }

    #[test]
    fn the_version_inside_the_file_must_be_the_offered_one_and_newer() {
        assert_eq!(check_file_version("0.0.2", "0.0.2", "0.0.1"), Ok(()));
        assert_eq!(check_file_version("0.1.0~beta.1", "0.1.0-beta.1", "0.0.9"), Ok(()), "a deb writes a prerelease with a tilde");
        assert!(check_file_version("0.0.3", "0.0.2", "0.0.1").is_err(), "a file that is not the release");
        assert!(check_file_version("0.0.1", "0.0.1", "0.0.1").is_err(), "not newer");
        assert!(check_file_version("0.0.0", "0.0.0", "0.0.1").is_err(), "older");
        assert!(check_file_version("junk", "junk", "0.0.1").is_err());
    }

    // ---- the state machine with fakes (S1, S4, S6, S7)

    struct FakeFeed {
        answer: Result<String, String>,
        asked: RefCell<u32>,
    }
    impl FakeFeed {
        fn of(releases: Vec<Value>) -> Self {
            Self { answer: Ok(list(releases)), asked: RefCell::new(0) }
        }
    }
    impl ReleaseFeed for FakeFeed {
        fn releases(&self) -> Result<String, String> {
            *self.asked.borrow_mut() += 1;
            self.answer.clone()
        }
    }

    #[derive(Default)]
    struct FakeFiles {
        by_url: HashMap<String, Vec<u8>>,
        /// An address whose download writes this many bytes and then fails, as a full disk or a dropped line does.
        break_at: RefCell<Option<(String, usize)>>,
        asked: RefCell<Vec<String>>,
    }
    impl Downloader for FakeFiles {
        fn download(&self, url: &str, dest: &Path, _max: u64) -> Result<(), String> {
            self.asked.borrow_mut().push(url.to_string());
            if let Some((broken, at)) = &*self.break_at.borrow() {
                if broken == url {
                    std::fs::write(dest, vec![7u8; *at]).unwrap();
                    return Err("No space left on device".to_string());
                }
            }
            let bytes = self.by_url.get(url).ok_or_else(|| format!("404 {url}"))?;
            std::fs::write(dest, bytes).map_err(|e| e.to_string())
        }
        fn text(&self, url: &str, _max: u64) -> Result<String, String> {
            self.asked.borrow_mut().push(url.to_string());
            self.by_url.get(url).map(|b| String::from_utf8(b.clone()).unwrap()).ok_or_else(|| format!("404 {url}"))
        }
    }

    struct FakeInstaller {
        version: String,
        outcome: Outcome,
        installed: RefCell<Vec<PathBuf>>,
    }
    impl FakeInstaller {
        fn with_version(version: &str) -> Self {
            Self { version: version.to_string(), outcome: Outcome::Installed, installed: RefCell::new(Vec::new()) }
        }
    }
    impl Installer for FakeInstaller {
        fn available(&self) -> Result<(), String> {
            Ok(())
        }
        fn file_version(&self, _: &Path) -> Result<String, String> {
            Ok(self.version.clone())
        }
        fn install(&self, pick: &Pick) -> Outcome {
            self.installed.borrow_mut().push(pick.path.clone());
            self.outcome.clone()
        }
    }

    struct World {
        keys: Keys,
        dir: tempfile::TempDir,
        feed: FakeFeed,
        files: FakeFiles,
        installer: FakeInstaller,
        rule: Feed,
    }

    /// A feed with a 0.0.2 deb signed by the build's key.
    fn world() -> World {
        let keys = keys();
        let mut files = FakeFiles::default();
        let name = asset_name(Platform::Linux, "0.0.2");
        let bytes = b"deb of 0.0.2".to_vec();
        files.by_url.insert(url_of("0.0.2", &sig_name(&name)), sign(&keys, &bytes).into_bytes());
        files.by_url.insert(url_of("0.0.2", &name), bytes);
        World {
            keys,
            dir: tempfile::tempdir().unwrap(),
            feed: FakeFeed::of(vec![release("v0.0.2", &signed("0.0.2"))]),
            files,
            installer: FakeInstaller::with_version("0.0.2"),
            rule: Feed::github(),
        }
    }

    impl World {
        fn dir(&self) -> PathBuf {
            self.dir.path().join("updates")
        }
        fn run(&self, updater: &mut Updater, now: u64, enabled: bool, force: bool) -> (bool, Vec<State>) {
            let env = Env {
                feed: &self.feed,
                rule: &self.rule,
                files: &self.files,
                installer: &self.installer,
                platform: Platform::Linux,
                public_key: &self.keys.public,
                dir: &self.dir(),
            };
            let mut seen = Vec::new();
            let ran = updater.turn(now, Some("0.0.1"), enabled, force, &env, &mut |s| seen.push(s.clone()));
            (ran, seen)
        }
        fn files_left(&self) -> Vec<String> {
            let mut names: Vec<String> = std::fs::read_dir(self.dir())
                .map(|d| d.flatten().map(|e| e.file_name().to_string_lossy().to_string()).collect())
                .unwrap_or_default();
            names.sort();
            names
        }
    }

    #[test]
    fn a_signed_newer_release_downloads_and_becomes_ready() {
        let world = world();
        let mut updater = Updater::default();
        let (ran, seen) = world.run(&mut updater, NOW, true, false);
        assert!(ran);
        assert_eq!(seen[0], State::Downloading { version: "0.0.2".into() }, "Settings shows the download while it runs");
        let State::Ready { version, path, note: None, sha256 } = updater.state().clone() else { panic!("not ready: {:?}", updater.state()) };
        assert_eq!(version, "0.0.2");
        assert_eq!(path, world.dir().join("IronPet-0.0.2-linux-amd64.deb"));
        assert_eq!(std::fs::read(&path).unwrap(), b"deb of 0.0.2");
        assert_eq!(world.files_left(), vec!["IronPet-0.0.2-linux-amd64.deb"], "no .part file is left");
        assert_eq!(updater.state().line(), "IronPet 0.0.2 is ready");
        assert_eq!(updater.state().button(), Some(("Restart to update".to_string(), true)));
    }

    #[test]
    fn it_checks_once_a_day_unless_forced_and_never_with_the_setting_off() {
        let world = world();
        let mut updater = Updater::default();
        assert!(!world.run(&mut updater, NOW, false, false).0, "the setting is off");
        assert_eq!(*world.feed.asked.borrow(), 0);
        assert!(world.run(&mut updater, NOW, true, false).0);
        assert!(!world.run(&mut updater, NOW + CHECK_EVERY_SECS - 1, true, false).0, "less than a day");
        assert!(world.run(&mut updater, NOW + 10, true, true).0, "Check for Updates... ignores the timer");
        assert!(world.run(&mut updater, NOW + 10 + CHECK_EVERY_SECS, true, false).0);
        assert_eq!(*world.feed.asked.borrow(), 3);
        // A build without a release version never asks.
        let env = Env {
            feed: &world.feed,
            rule: &world.rule,
            files: &world.files,
            installer: &world.installer,
            platform: Platform::Linux,
            public_key: &world.keys.public,
            dir: &world.dir(),
        };
        assert!(!Updater::default().turn(NOW, None, true, true, &env, &mut |_| {}));
        assert_eq!(*world.feed.asked.borrow(), 3);
    }

    #[test]
    fn a_ready_update_is_not_downloaded_again() {
        let world = world();
        let mut updater = Updater::default();
        world.run(&mut updater, NOW, true, false);
        let asked = world.files.asked.borrow().len();
        world.run(&mut updater, NOW + CHECK_EVERY_SECS, true, false);
        assert_eq!(world.files.asked.borrow().len(), asked);
        assert!(matches!(updater.state(), State::Ready { .. }));
    }

    #[test]
    fn nothing_newer_says_so_on_a_manual_check() {
        let mut world = world();
        world.feed = FakeFeed::of(vec![release("v0.0.1", &signed("0.0.1"))]);
        let mut updater = Updater::default();
        world.run(&mut updater, NOW, true, true);
        assert_eq!(updater.state().line(), "IronPet 0.0.1 is the newest version.");
    }

    #[test]
    fn a_missing_signature_downloads_nothing_and_shows_the_link() {
        let mut world = world();
        world.feed = FakeFeed::of(vec![release("v0.0.2", &[asset_name(Platform::Linux, "0.0.2")])]);
        let mut updater = Updater::default();
        world.run(&mut updater, NOW, true, false);
        assert!(world.files.asked.borrow().is_empty(), "no file was fetched");
        assert_eq!(updater.state().line(), "IronPet 0.0.2 has no signature, so it was not downloaded.");
        assert_eq!(updater.state().page(), Some(&*format!("{PAGE}v0.0.2")));
        assert!(world.files_left().is_empty());
    }

    #[test]
    fn a_wrong_signature_deletes_the_file_and_says_why() {
        let mut world = world();
        let name = asset_name(Platform::Linux, "0.0.2");
        let other = keys();
        let bad = [
            ("a flipped byte", {
                let mut bytes = b"deb of 0.0.2".to_vec();
                bytes[0] ^= 1;
                (bytes, sign(&world.keys, b"deb of 0.0.2"))
            }),
            ("another key", (b"deb of 0.0.2".to_vec(), sign(&other, b"deb of 0.0.2"))),
            ("garbage", (b"deb of 0.0.2".to_vec(), "not a signature".to_string())),
        ];
        for (why, (bytes, sig)) in bad {
            world.files.by_url.insert(url_of("0.0.2", &name), bytes);
            world.files.by_url.insert(url_of("0.0.2", &sig_name(&name)), sig.into_bytes());
            let mut updater = Updater::default();
            world.run(&mut updater, NOW, true, false);
            let State::Failed { text, page } = updater.state().clone() else { panic!("{why}: {:?}", updater.state()) };
            assert!(text.starts_with("IronPet 0.0.2 was not installed."), "{why}: {text}");
            assert_eq!(page, Some(format!("{PAGE}v0.0.2")), "{why}");
            assert!(world.files_left().is_empty(), "{why}: left {:?}", world.files_left());
            assert!(updater.state().button().is_none());
        }
    }

    #[test]
    fn a_file_with_another_version_inside_is_refused_and_deleted() {
        for inside in ["0.0.3", "0.0.1", "0.0.0"] {
            let mut world = world();
            world.installer = FakeInstaller::with_version(inside);
            let mut updater = Updater::default();
            world.run(&mut updater, NOW, true, false);
            assert!(matches!(updater.state(), State::Failed { .. }), "{inside}: {:?}", updater.state());
            assert!(world.files_left().is_empty(), "{inside}");
        }
    }

    #[test]
    fn a_failed_download_leaves_no_partial_file_and_is_tried_again() {
        let world = world();
        let name = asset_name(Platform::Linux, "0.0.2");
        *world.files.break_at.borrow_mut() = Some((url_of("0.0.2", &name), 1000));
        let mut updater = Updater::default();
        world.run(&mut updater, NOW, true, false);
        let State::Failed { text, .. } = updater.state().clone() else { panic!("{:?}", updater.state()) };
        assert!(text.contains("No space left on device"), "{text}");
        assert!(world.files_left().is_empty(), "the .part file is gone");
        // The next automatic try comes within the hour, not after a day.
        assert!(!world.run(&mut updater, NOW + RETRY_AFTER_FAILURE_SECS - 1, true, false).0);
        *world.files.break_at.borrow_mut() = None;
        assert!(world.run(&mut updater, NOW + RETRY_AFTER_FAILURE_SECS, true, false).0);
        assert!(matches!(updater.state(), State::Ready { .. }), "{:?}", updater.state());
    }

    #[test]
    fn an_unreachable_github_is_quiet_by_itself_and_loud_on_a_manual_check() {
        let mut world = world();
        let mut updater = Updater::default();
        world.run(&mut updater, NOW, true, false);
        world.feed.answer = Err("offline".into());
        world.run(&mut updater, NOW + CHECK_EVERY_SECS, true, false);
        assert!(matches!(updater.state(), State::Ready { .. }), "the ready update stays");
        world.run(&mut updater, NOW + CHECK_EVERY_SECS, true, true);
        assert!(matches!(updater.state(), State::Ready { .. }), "a failed manual check keeps the ready update");
        let mut fresh = Updater::default();
        world.run(&mut fresh, NOW, true, true);
        assert_eq!(fresh.state().line(), "Could not check for updates: offline");
        let mut quiet = Updater::default();
        world.run(&mut quiet, NOW, true, false);
        assert_eq!(quiet.state(), &State::Idle);
    }

    #[test]
    fn stale_files_are_cleaned_at_the_start_of_a_check() {
        let world = world();
        std::fs::create_dir_all(world.dir()).unwrap();
        std::fs::write(world.dir().join("IronPet-0.0.0-linux-amd64.deb"), b"old").unwrap();
        std::fs::write(world.dir().join("IronPet-0.0.2-linux-amd64.deb.part"), b"half").unwrap();
        let mut updater = Updater::default();
        world.run(&mut updater, NOW, true, false);
        assert_eq!(world.files_left(), vec!["IronPet-0.0.2-linux-amd64.deb"]);
    }

    // ---- install, busy and the exit codes (S3, S5, S6)

    #[test]
    fn the_install_command_is_pkexec_and_the_helper_with_the_path_and_the_hash() {
        let hash = "a".repeat(64);
        let pick = Pick { path: "/home/u/.config/IronPet/updates/IronPet-0.0.2-linux-amd64.deb".into(), sha256: hash.clone() };
        let args = vec!["/usr/lib/ironpet/install-update".to_string(), pick.path.display().to_string(), hash.clone()];
        assert_eq!(install_command(&pick, None), ("pkexec".to_string(), args.clone()));
        assert_eq!(install_command(&pick, Some("")), (args[0].clone(), args[1..].to_vec()), "a test build runs the helper directly");
        assert_eq!(install_command(&pick, Some("sudo")), ("sudo".to_string(), args));
    }

    #[test]
    fn the_hash_is_the_sha256_of_the_verified_bytes() {
        assert_eq!(sha256_hex(b""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
        let world = world();
        let updater = ready(&world);
        let State::Ready { path, sha256, .. } = updater.state() else { panic!() };
        assert_eq!(sha256, &sha256_hex(&std::fs::read(path).unwrap()));
        assert_eq!(sha256.len(), 64);
    }

    #[test]
    fn the_helper_must_be_roots_and_not_writable_by_others() {
        assert_eq!(helper_availability(Some((0, 0o755))), Ok(()));
        assert!(helper_availability(None).unwrap_err().contains("missing"));
        for bad in [(1000, 0o755), (0, 0o775), (0, 0o757), (0, 0o644)] {
            assert!(helper_availability(Some(bad)).is_err(), "accepted {bad:?}");
        }
    }

    #[test]
    fn exit_codes_map_to_outcomes() {
        assert_eq!(exit_outcome(Some(0), ""), Outcome::Installed);
        assert_eq!(exit_outcome(Some(126), ""), Outcome::Cancelled, "the prompt was dismissed");
        assert_eq!(exit_outcome(Some(127), "Error executing command as another user: Not authorized"), Outcome::Cancelled);
        assert_eq!(exit_outcome(Some(3), ""), Outcome::Changed, "the file changed after its check");
        assert_eq!(exit_outcome(Some(2), "bad arguments"), Outcome::Failed("bad arguments".into()));
        assert_eq!(exit_outcome(Some(100), "E: Unable to locate package"), Outcome::Failed("E: Unable to locate package".into()));
        assert_eq!(exit_outcome(Some(100), "  "), Outcome::Failed("The install stopped with exit code 100.".into()));
        assert!(matches!(exit_outcome(None, ""), Outcome::Failed(_)));
    }

    #[test]
    fn only_the_packaged_app_with_a_helper_and_a_way_to_ask_for_the_password_updates_itself() {
        const HELPER: Option<(u32, u32)> = Some((0, 0o755));
        assert_eq!(linux_availability(Path::new(LINUX_EXE), true, false, HELPER), Ok(()));
        assert_eq!(linux_availability(Path::new(LINUX_EXE), false, true, HELPER), Ok(()), "a test build names its own elevation");
        assert!(linux_availability(Path::new("/home/u/ironpet/target/debug/ironpet"), true, false, HELPER).is_err());
        assert!(linux_availability(Path::new(LINUX_EXE), false, false, HELPER).unwrap_err().contains("pkexec"));
        assert!(linux_availability(Path::new(LINUX_EXE), true, false, None).unwrap_err().contains("install-update"));
    }

    #[test]
    fn busy_names_what_is_running() {
        assert_eq!(busy_reason(&Activity::default()), None);
        assert_eq!(busy_reason(&Activity { agent_turn: true, ..Default::default() }), Some("the agent turn"));
        assert_eq!(busy_reason(&Activity { voice_recording: true, ..Default::default() }), Some("the voice recording"));
        assert_eq!(busy_reason(&Activity { meeting_recording: true, ..Default::default() }), Some("the meeting recording"));
        let all = Activity { agent_turn: true, voice_recording: true, meeting_recording: true };
        assert_eq!(busy_reason(&all), Some("the meeting recording"), "a recording outranks a turn");
    }

    fn ready(world: &World) -> Updater {
        let mut updater = Updater::default();
        world.run(&mut updater, NOW, true, false);
        assert!(matches!(updater.state(), State::Ready { .. }));
        updater
    }

    #[test]
    fn a_press_while_busy_waits_and_the_install_runs_when_it_ends() {
        let world = world();
        for (activity, words) in [
            (Activity { agent_turn: true, ..Default::default() }, "Restarts when the agent turn ends"),
            (Activity { voice_recording: true, ..Default::default() }, "Restarts when the voice recording ends"),
            (Activity { meeting_recording: true, ..Default::default() }, "Restarts when the meeting recording ends"),
        ] {
            let mut updater = ready(&world);
            assert_eq!(updater.request_install(&activity, &mut |_| {}), None, "nothing restarts while busy");
            assert_eq!(updater.state().button(), Some((words.to_string(), false)));
            assert_eq!(updater.state().line(), "IronPet 0.0.2 is ready");
            assert_eq!(updater.poll_waiting(&activity, &mut |_| {}), None);
            let pick = updater.poll_waiting(&Activity::default(), &mut |_| {}).expect("the install starts when it ends");
            assert_eq!(pick.path, world.dir().join("IronPet-0.0.2-linux-amd64.deb"));
            assert!(matches!(updater.state(), State::Installing { .. }));
        }
    }

    #[test]
    fn a_press_when_idle_installs_at_once_and_success_asks_for_the_restart() {
        let world = world();
        let mut updater = ready(&world);
        let pick = updater.request_install(&Activity::default(), &mut |_| {}).unwrap();
        assert_eq!(world.installer.install(&pick), Outcome::Installed);
        assert_eq!(updater.request_install(&Activity::default(), &mut |_| {}), None, "a second press does nothing while installing");
        assert!(updater.install_done(NOW, Outcome::Installed, &mut |_| {}), "the app stops its server and starts the new version");
    }

    #[test]
    fn a_dismissed_prompt_keeps_the_download_and_the_button() {
        let world = world();
        let mut updater = ready(&world);
        updater.request_install(&Activity::default(), &mut |_| {}).unwrap();
        assert!(!updater.install_done(NOW, Outcome::Cancelled, &mut |_| {}));
        assert_eq!(updater.state().line(), "IronPet 0.0.2 is ready. The update was cancelled. Nothing changed.");
        assert_eq!(updater.state().button(), Some(("Restart to update".to_string(), true)));
        assert!(world.dir().join("IronPet-0.0.2-linux-amd64.deb").exists(), "the file is kept");
        assert!(updater.request_install(&Activity::default(), &mut |_| {}).is_some(), "the button works again");
    }

    #[test]
    fn a_changed_file_installs_nothing_and_is_deleted() {
        let world = world();
        let mut updater = ready(&world);
        updater.request_install(&Activity::default(), &mut |_| {}).unwrap();
        assert!(!updater.install_done(NOW, Outcome::Changed, &mut |_| {}));
        assert_eq!(updater.state().line(), "The update file changed after its check. Nothing was installed.");
        assert!(world.files_left().is_empty(), "the download is deleted");
        assert_eq!(updater.state().button(), None);
    }

    #[test]
    fn a_failed_install_shows_the_last_line_and_can_be_tried_again() {
        let world = world();
        let mut updater = ready(&world);
        updater.request_install(&Activity::default(), &mut |_| {}).unwrap();
        assert!(!updater.install_done(NOW, Outcome::Failed("E: Unmet dependencies".into()), &mut |_| {}));
        assert_eq!(updater.state().line(), "IronPet 0.0.2 was not installed. E: Unmet dependencies");
        assert!(world.files_left().is_empty());
        // The next check downloads it again.
        world.run(&mut updater, NOW + RETRY_AFTER_FAILURE_SECS, true, false);
        assert!(matches!(updater.state(), State::Ready { .. }));
    }

    #[test]
    fn a_notice_shows_the_link() {
        let state = State::Notice(Release { version: "0.0.3".into(), url: format!("{PAGE}v0.0.3") });
        assert_eq!(state.line(), "A new version is available: 0.0.3");
        assert_eq!(state.page(), Some(&*format!("{PAGE}v0.0.3")));
        assert_eq!(state.button(), None);
    }
}
