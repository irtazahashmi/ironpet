//! Updates of the desktop app, the part that needs no window and no operating system.
//!
//! macOS: Sparkle does the work and asks this module only whether to accept an offered update (`judge`). The desktop app has its own feed,
//! `appcast-desktop.xml`, and takes only archives named `IronPet-Desktop-<version>.zip`, so the Swift app's update never reaches it. The
//! Swift app's feed is `appcast.xml` and is not touched.
//!
//! Linux and Windows, when the app can update itself (`self_update`): it downloads a signed release and installs it when the person asks.
//!
//! Windows and Linux when the app cannot update itself: the app installs nothing. Once at start and then once a day it reads the latest published release, and when that
//! version is newer than its own it shows "A new version is available" with the link to the release page (`Notices`).

use serde_json::Value;

pub mod self_update;
pub mod windows_install;

/// Every archive the desktop app accepts starts with this. The Swift app's archives are `IronPet-<version>.zip`.
pub const DESKTOP_ARCHIVE_PREFIX: &str = "IronPet-Desktop-";

/// The latest published release. A draft and a prerelease are never "latest" there.
pub const LATEST_RELEASE_URL: &str = "https://api.github.com/repos/irtazahashmi/ironpet/releases/latest";

/// The release version this build was made for: the app's `APP_VERSION` (`IRONPET_VERSION` at build time, set by the release
/// workflows), which the server-replace rule uses too. A developer build has none and never says that a release is newer.
pub use crate::bundled_server::RELEASE_VERSION;

/// How often the check on Windows and Linux asks GitHub.
pub const CHECK_EVERY_SECS: u64 = 24 * 60 * 60;

/// What Sparkle's appcast item says about an update.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Offer {
    /// The text of the item's enclosure address, from which the archive's file name is taken.
    pub enclosure_url: String,
    /// `sparkle:version`, the build number.
    pub build: Option<u64>,
    /// `ironpet:schemaVersion`, the database schema the update reaches.
    pub schema: Option<u64>,
    /// `sparkle:shortVersionString`, for the messages.
    pub version: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Verdict {
    Accept,
    /// Sparkle shows this text and installs nothing.
    Refuse(String),
}

/// The file name in the last part of an address, without a query.
pub fn archive_name(url: &str) -> &str {
    let path = url.split(['?', '#']).next().unwrap_or(url);
    path.rsplit('/').next().unwrap_or(path)
}

/// The rule of `UpdatePolicy.downgradeRefusal` in the Swift app: an update whose database schema is older than the data on this Mac is
/// refused, because the old schema could not open the newer data. An update that does not say its schema is let through.
pub fn downgrade_refusal(update_schema: Option<u64>, local_schema: u64, update_version: &str) -> Option<String> {
    let update_schema = update_schema?;
    if update_schema >= local_schema {
        return None;
    }
    Some(format!(
        "IronPet {update_version} is older than the data on this Mac (its database is at version {update_schema}, yours is at {local_schema}), so it was not installed. Your data is untouched."
    ))
}

/// Whether the desktop app may take an offered update. Sparkle already offers only items whose build is higher than the running one, and
/// this checks it again, with the archive name and the schema. `local_schema` is the schema of the bundled server (`IRONPET_SCHEMA`),
/// or None when this build does not know it.
pub fn judge(offer: &Offer, running_build: u64, local_schema: Option<u64>) -> Verdict {
    let name = archive_name(&offer.enclosure_url);
    let rest = name.strip_prefix(DESKTOP_ARCHIVE_PREFIX);
    if !rest.is_some_and(|rest| rest.len() > ".zip".len() && rest.ends_with(".zip")) {
        return Verdict::Refuse(format!(
            "The update file {name} is not for IronPet Desktop (its name must start with {DESKTOP_ARCHIVE_PREFIX}), so it was not installed."
        ));
    }
    match offer.build {
        Some(build) if build > running_build => {}
        _ => {
            return Verdict::Refuse(format!(
                "IronPet {} is not newer than the version that is running, so it was not installed.",
                offer.version
            ))
        }
    }
    match local_schema.and_then(|local| downgrade_refusal(offer.schema, local, &offer.version)) {
        Some(message) => Verdict::Refuse(message),
        None => Verdict::Accept,
    }
}

/// A published release as the notice shows it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Release {
    /// Without the leading `v`.
    pub version: String,
    /// The release page, with the downloads.
    pub url: String,
}

/// The release in GitHub's answer for `releases/latest`. None for an answer that is not a release, a draft or a prerelease, or an
/// address that is not on github.com.
pub fn parse_release(json: &str) -> Option<Release> {
    let value: Value = serde_json::from_str(json).ok()?;
    if value.get("draft").and_then(Value::as_bool).unwrap_or(false) || value.get("prerelease").and_then(Value::as_bool).unwrap_or(false) {
        return None;
    }
    let tag = value.get("tag_name")?.as_str()?;
    let version = tag.strip_prefix('v').unwrap_or(tag).to_string();
    parse_version(&version)?;
    let url = value.get("html_url")?.as_str()?.to_string();
    if !url.starts_with("https://github.com/") {
        return None;
    }
    Some(Release { version, url })
}

/// `1.2.3` or `1.2.3-beta.1` as its three numbers and whether it is a prerelease.
fn parse_version(text: &str) -> Option<([u64; 3], bool)> {
    let core = text.split('+').next()?;
    let (numbers, pre) = match core.split_once('-') {
        Some((numbers, _)) => (numbers, true),
        None => (core, false),
    };
    let mut parts = numbers.split('.');
    let mut out = [0u64; 3];
    for slot in &mut out {
        *slot = parts.next()?.parse().ok()?;
    }
    parts.next().is_none().then_some((out, pre))
}

/// Whether `candidate` is a higher version than `current`. A release is higher than its own prerelease. A version that cannot be read
/// is never newer, so a strange tag raises no notice.
pub fn is_newer(candidate: &str, current: &str) -> bool {
    match (parse_version(candidate), parse_version(current)) {
        (Some((a, a_pre)), Some((b, b_pre))) => a > b || (a == b && b_pre && !a_pre),
        _ => false,
    }
}

/// Where the notice finds the latest release. The app answers with the text of GitHub's reply, and a test with a fake one.
pub trait ReleaseSource {
    fn latest(&self) -> Result<String, String>;
}

/// GitHub's own answer. The request names only the app, no version and nothing about the person or the computer.
pub struct GithubReleases;

impl ReleaseSource for GithubReleases {
    fn latest(&self) -> Result<String, String> {
        use std::io::Read;
        let response = ureq::AgentBuilder::new()
            .timeout(std::time::Duration::from_secs(15))
            .build()
            .get(LATEST_RELEASE_URL)
            .set("Accept", "application/vnd.github+json")
            .set("User-Agent", "IronPet-Desktop")
            .call()
            .map_err(|e| e.to_string())?;
        let mut text = String::new();
        // A release answer is a few kilobytes. A megabyte is a generous limit.
        response.into_reader().take(1 << 20).read_to_string(&mut text).map_err(|e| e.to_string())?;
        Ok(text)
    }
}

/// What the check on Windows and Linux remembers between its turns.
#[derive(Debug, Default, Clone)]
pub struct Notices {
    last_check: Option<u64>,
    /// The newer release found, until the app restarts. The Settings row shows it.
    available: Option<Release>,
    /// The version the person was already told about with a notification.
    told: Option<String>,
}

/// What one turn of the check found.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Turn {
    /// Nothing to do now: the setting is off, the build has no release version, or the last check was less than a day ago.
    Idle,
    /// The check ran and there is no newer release (or GitHub could not be reached).
    Nothing,
    /// A newer release that the person was not told about yet. Show the notification once.
    Announce(Release),
    /// A newer release that the person was told about before. The Settings row still shows it.
    Known(Release),
}

impl Notices {
    pub fn available(&self) -> Option<&Release> {
        self.available.as_ref()
    }

    /// Runs the check when it is due. `now` is seconds since the epoch, `current` the app's release version (None for a developer
    /// build) and `enabled` the setting.
    pub fn turn(&mut self, now: u64, current: Option<&str>, enabled: bool, source: &dyn ReleaseSource) -> Turn {
        let Some(current) = current else { return Turn::Idle };
        if !enabled {
            return Turn::Idle;
        }
        if self.last_check.is_some_and(|last| now.saturating_sub(last) < CHECK_EVERY_SECS) {
            return Turn::Idle;
        }
        self.last_check = Some(now);
        // An answer that is missing or unreadable keeps what the last check found. Only a readable answer replaces it.
        let Some(latest) = source.latest().ok().and_then(|text| parse_release(&text)) else { return Turn::Nothing };
        let release = Some(latest).filter(|release| is_newer(&release.version, current));
        let Some(release) = release else {
            self.available = None;
            return Turn::Nothing;
        };
        self.available = Some(release.clone());
        if self.told.as_deref() == Some(release.version.as_str()) {
            return Turn::Known(release);
        }
        self.told = Some(release.version.clone());
        Turn::Announce(release)
    }
}

/// The notification's text.
pub fn notice_text(release: &Release) -> (String, String) {
    (
        "A new version is available".to_string(),
        format!("IronPet {} is out. Download it at {}", release.version, release.url),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    fn offer(url: &str, build: u64, schema: Option<u64>) -> Offer {
        Offer { enclosure_url: url.into(), build: Some(build), schema, version: "1.3.0".into() }
    }
    const DESKTOP: &str = "https://github.com/irtazahashmi/ironpet/releases/download/v1.3.0/IronPet-Desktop-1.3.0.zip";
    const SWIFT: &str = "https://github.com/irtazahashmi/ironpet/releases/download/v1.3.0/IronPet-1.3.0.zip";

    #[test]
    fn a_desktop_archive_with_a_higher_build_and_the_same_schema_is_accepted() {
        assert_eq!(judge(&offer(DESKTOP, 78, Some(7)), 77, Some(7)), Verdict::Accept);
        assert_eq!(judge(&offer(DESKTOP, 78, Some(8)), 77, Some(7)), Verdict::Accept, "a newer schema is an upgrade");
        assert_eq!(judge(&offer(DESKTOP, 78, None), 77, Some(7)), Verdict::Accept, "an item without a schema is let through, as the Swift app does");
    }

    #[test]
    fn a_swift_archive_is_refused() {
        let Verdict::Refuse(text) = judge(&offer(SWIFT, 99, Some(7)), 77, Some(7)) else { panic!("accepted a Swift archive") };
        assert!(text.contains("IronPet-1.3.0.zip") && text.contains("not for IronPet Desktop"), "{text}");
    }

    #[test]
    fn other_names_are_refused() {
        for url in [
            "https://example.com/IronPet-Desktop-1.3.0.dmg",
            "https://example.com/IronPet-Desktop-.zip",
            "https://example.com/IronPet-Desktop-1.3.0.zip.exe",
            "https://example.com/x/IronPet-Desktop-1.3.0.zip/../IronPet-1.3.0.zip",
            "https://example.com/ironpet-desktop-1.3.0.zip",
            "",
        ] {
            assert!(matches!(judge(&offer(url, 99, Some(7)), 77, Some(7)), Verdict::Refuse(_)), "accepted {url:?}");
        }
        // A query or a fragment does not change the name.
        assert_eq!(judge(&offer(&format!("{DESKTOP}?raw=1#a"), 78, Some(7)), 77, Some(7)), Verdict::Accept);
    }

    #[test]
    fn an_older_schema_is_refused_with_the_swift_apps_text() {
        let Verdict::Refuse(text) = judge(&offer(DESKTOP, 78, Some(6)), 77, Some(7)) else { panic!("accepted an older schema") };
        assert_eq!(
            text,
            "IronPet 1.3.0 is older than the data on this Mac (its database is at version 6, yours is at 7), so it was not installed. Your data is untouched."
        );
        assert_eq!(judge(&offer(DESKTOP, 78, Some(6)), 77, None), Verdict::Accept, "without a known local schema nothing is compared");
    }

    #[test]
    fn a_build_that_is_not_higher_is_refused() {
        for build in [Some(77), Some(3), None] {
            let mut o = offer(DESKTOP, 0, Some(7));
            o.build = build;
            assert!(matches!(judge(&o, 77, Some(7)), Verdict::Refuse(_)), "accepted build {build:?}");
        }
    }

    #[test]
    fn versions_compare_by_number() {
        assert!(is_newer("1.10.0", "1.9.9"));
        assert!(is_newer("2.0.0", "1.99.99"));
        assert!(!is_newer("1.2.3", "1.2.3"));
        assert!(!is_newer("1.2.2", "1.2.3"));
        assert!(is_newer("1.2.3", "1.2.3-beta.1"), "a release is newer than its prerelease");
        assert!(!is_newer("1.2.3-beta.2", "1.2.3"));
        assert!(!is_newer("garbage", "1.2.3") && !is_newer("1.2.3", "garbage") && !is_newer("1.2", "1.1.0"));
    }

    fn release_json(tag: &str) -> String {
        format!(r#"{{"tag_name":"{tag}","html_url":"https://github.com/irtazahashmi/ironpet/releases/tag/{tag}","draft":false,"prerelease":false}}"#)
    }

    #[test]
    fn a_release_answer_gives_the_version_and_the_page() {
        let release = parse_release(&release_json("v1.4.0")).unwrap();
        assert_eq!(release, Release { version: "1.4.0".into(), url: "https://github.com/irtazahashmi/ironpet/releases/tag/v1.4.0".into() });
        assert!(parse_release("not json").is_none());
        assert!(parse_release(r#"{"message":"Not Found"}"#).is_none());
        assert!(parse_release(&release_json("v1.4.0").replace(r#""draft":false"#, r#""draft":true"#)).is_none());
        assert!(parse_release(&release_json("v1.4.0").replace(r#""prerelease":false"#, r#""prerelease":true"#)).is_none());
        assert!(parse_release(&release_json("nightly")).is_none(), "a tag that is not a version");
        assert!(parse_release(r#"{"tag_name":"v1.4.0","html_url":"https://evil.example/x"}"#).is_none(), "a page outside github.com");
    }

    struct Fake {
        answer: Result<String, String>,
        asked: RefCell<u32>,
    }
    impl Fake {
        fn tag(tag: &str) -> Self {
            Self { answer: Ok(release_json(tag)), asked: RefCell::new(0) }
        }
    }
    impl ReleaseSource for Fake {
        fn latest(&self) -> Result<String, String> {
            *self.asked.borrow_mut() += 1;
            self.answer.clone()
        }
    }
    const DAY: u64 = CHECK_EVERY_SECS;

    #[test]
    fn a_newer_release_shows_the_notice_and_the_same_or_an_older_one_does_not() {
        let mut notices = Notices::default();
        let Turn::Announce(release) = notices.turn(1000, Some("1.2.0"), true, &Fake::tag("v1.3.0")) else { panic!("no notice for a newer release") };
        assert_eq!(release.version, "1.3.0");
        assert_eq!(notices.available().map(|r| r.version.as_str()), Some("1.3.0"));
        let (title, body) = notice_text(&release);
        assert_eq!(title, "A new version is available");
        assert!(body.contains("1.3.0") && body.contains("https://github.com/irtazahashmi/ironpet/releases/tag/v1.3.0"), "{body}");

        for (current, latest) in [("1.3.0", "v1.3.0"), ("1.4.0", "v1.3.0"), ("1.3.0", "v1.3.0")] {
            let mut notices = Notices::default();
            assert_eq!(notices.turn(1000, Some(current), true, &Fake::tag(latest)), Turn::Nothing, "{current} against {latest}");
            assert!(notices.available().is_none());
        }
    }

    #[test]
    fn the_setting_turns_the_check_off_without_a_request() {
        let mut notices = Notices::default();
        let source = Fake::tag("v9.0.0");
        assert_eq!(notices.turn(1000, Some("1.2.0"), false, &source), Turn::Idle);
        assert_eq!(*source.asked.borrow(), 0, "a request was made with the setting off");
        assert!(notices.available().is_none());
        // Turned on again, the next turn asks.
        assert!(matches!(notices.turn(1001, Some("1.2.0"), true, &source), Turn::Announce(_)));
    }

    #[test]
    fn a_build_without_a_release_version_never_asks() {
        let mut notices = Notices::default();
        let source = Fake::tag("v9.0.0");
        assert_eq!(notices.turn(1000, None, true, &source), Turn::Idle);
        assert_eq!(*source.asked.borrow(), 0);
    }

    #[test]
    fn it_asks_once_a_day_and_tells_the_person_once_per_version() {
        let mut notices = Notices::default();
        let source = Fake::tag("v1.3.0");
        assert!(matches!(notices.turn(1000, Some("1.2.0"), true, &source), Turn::Announce(_)));
        assert_eq!(notices.turn(1000 + DAY - 1, Some("1.2.0"), true, &source), Turn::Idle);
        assert_eq!(*source.asked.borrow(), 1);
        assert!(matches!(notices.turn(1000 + DAY, Some("1.2.0"), true, &source), Turn::Known(_)), "the same version is not announced twice");
        assert_eq!(*source.asked.borrow(), 2);
        let newer = Fake::tag("v1.4.0");
        assert!(matches!(notices.turn(1000 + 2 * DAY, Some("1.2.0"), true, &newer), Turn::Announce(r) if r.version == "1.4.0"));
    }

    #[test]
    fn an_unreachable_github_is_a_quiet_miss() {
        let mut notices = Notices::default();
        let source = Fake { answer: Err("offline".into()), asked: RefCell::new(0) };
        assert_eq!(notices.turn(1000, Some("1.2.0"), true, &source), Turn::Nothing);
        let garbage = Fake { answer: Ok("<html>".into()), asked: RefCell::new(0) };
        assert_eq!(Notices::default().turn(1000, Some("1.2.0"), true, &garbage), Turn::Nothing);
    }

    #[test]
    fn a_failed_check_keeps_the_release_found_before() {
        let mut notices = Notices::default();
        assert!(matches!(notices.turn(1000, Some("1.2.0"), true, &Fake::tag("v1.3.0")), Turn::Announce(_)));
        let offline = Fake { answer: Err("offline".into()), asked: RefCell::new(0) };
        assert_eq!(notices.turn(1000 + DAY, Some("1.2.0"), true, &offline), Turn::Nothing);
        assert!(notices.available().is_some(), "the row must not vanish because GitHub was unreachable");
    }
}
