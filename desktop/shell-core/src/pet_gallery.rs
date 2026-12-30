//! Settings, General, Pets, a pet's details: the images the host offers as pictures with the current one marked, choosing one,
//! Reset, adding a sheet from a file and the watcher that gives a freshly built sheet to the pet it was built for. No GUI code.
//!
//! The first pet's image is `pet.sprite` on the host and any other pet's is its record's `pet`; the host's routes take the pet's id as
//! `agent`, and `None` is the first pet.

use std::collections::HashSet;
use std::time::{Duration, Instant};

use crate::pages::PagesHost;

/// How long a build may take before the app stops waiting for its sheet.
pub const BUILD_WAIT: Duration = Duration::from_secs(30 * 60);

/// The formats of a host that does not say.
const DEFAULT_FORMATS: [&str; 2] = ["PNG", "WebP"];

/// One picture of the gallery.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Tile {
    pub id: String,
    pub name: String,
    /// The key of the sheet's bytes on the host. A tile without one has no picture.
    pub sha256: Option<String>,
    pub current: bool,
}

#[derive(Debug, Clone, Default)]
pub struct PetGalleryModel {
    agent: Option<String>,
    tiles: Vec<Tile>,
    formats: Vec<String>,
    has_image: bool,
    loaded: bool,
    error: Option<String>,
}

impl PetGalleryModel {
    /// A gallery that was filled before, for previews.
    pub fn with_tiles(agent: Option<String>, tiles: Vec<Tile>, has_image: bool) -> Self {
        Self { agent, tiles, formats: Vec::new(), has_image, loaded: true, error: None }
    }

    /// Reads the gallery for one pet. The tiles of another pet are dropped first, so a pet never shows the marks of the one before.
    pub fn load(&mut self, host: &dyn PagesHost, agent: Option<&str>) {
        if self.agent.as_deref() != agent {
            *self = Self { agent: agent.map(str::to_string), ..Self::default() };
        }
        match host.pet_gallery(agent) {
            Ok(list) => {
                self.tiles = list
                    .pets
                    .into_iter()
                    .map(|p| Tile { id: p.id, name: p.name, sha256: p.sha256, current: p.selected })
                    .collect();
                self.formats = list.formats;
                self.has_image = list.has_image;
                self.loaded = true;
            }
            Err(e) => self.error = Some(e),
        }
    }

    /// Picks the sheet of this id for the pet the gallery shows. Reads the gallery again on success.
    pub fn choose(&mut self, host: &dyn PagesHost, id: &str) -> bool {
        let agent = self.agent.clone();
        self.finish(host.pet_choose(id, agent.as_deref()), host)
    }

    /// Puts the pet back on its default image.
    pub fn reset(&mut self, host: &dyn PagesHost) -> bool {
        let agent = self.agent.clone();
        self.finish(host.pet_reset(agent.as_deref()), host)
    }

    /// Checks the bytes of a file the person picked, then sends them. A file the check refuses is not sent, and its reason replaces the
    /// help line. The host checks again, from the bytes.
    pub fn add_file(&mut self, host: &dyn PagesHost, name: &str, bytes: &[u8]) -> bool {
        if let Err(e) = check_sheet_bytes(bytes, &self.formats()) {
            self.error = Some(e);
            return false;
        }
        let agent = self.agent.clone();
        self.finish(host.pet_upload(name, bytes, agent.as_deref()), host)
    }

    /// Shows a problem that did not come from a call, such as a file that could not be read.
    pub fn fail(&mut self, message: impl Into<String>) {
        self.error = Some(message.into());
    }

    fn finish(&mut self, result: Result<(), String>, host: &dyn PagesHost) -> bool {
        match result {
            Ok(()) => {
                self.error = None;
                let agent = self.agent.clone();
                self.load(host, agent.as_deref());
                self.error.is_none()
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }

    pub fn agent(&self) -> Option<&str> {
        self.agent.as_deref()
    }

    pub fn tiles(&self) -> &[Tile] {
        &self.tiles
    }

    pub fn loaded(&self) -> bool {
        self.loaded
    }

    /// The text that replaces the help line, until the next successful change.
    pub fn error(&self) -> Option<&str> {
        self.error.as_deref()
    }

    pub fn clear_error(&mut self) {
        self.error = None;
    }

    /// Reset shows only while the pet has an image of its own.
    pub fn can_reset(&self) -> bool {
        self.has_image
    }

    /// The formats the host reads.
    pub fn formats(&self) -> Vec<String> {
        if self.formats.is_empty() {
            DEFAULT_FORMATS.iter().map(|f| f.to_string()).collect()
        } else {
            self.formats.clone()
        }
    }

    /// "PNG or WebP", or "PNG" where the host reads one format.
    pub fn formats_text(&self) -> String {
        self.formats().join(" or ")
    }

    /// The line under the buttons while there is no error.
    pub fn help_line(&self) -> String {
        format!(
            "Pets in the server's pets folder appear here. A sheet is a {} in the Codex pet v2 layout: 1536 px wide, 8 columns of 192\u{d7}208 cells.",
            self.formats_text()
        )
    }
}

/// The local check of a file before its bytes are sent: the kind from the first bytes, and the size of a PNG from its header. The
/// host checks again, so a WebP only has its kind checked here.
pub fn check_sheet_bytes(bytes: &[u8], formats: &[String]) -> Result<(), String> {
    let accepted = if formats.is_empty() { DEFAULT_FORMATS.iter().map(|f| f.to_string()).collect() } else { formats.to_vec() };
    let names = accepted.join(" or ");
    let png = bytes.len() >= 8 && bytes[..8] == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    let webp = bytes.len() >= 12 && &bytes[..4] == b"RIFF" && &bytes[8..12] == b"WEBP";
    let kind = if png {
        "PNG"
    } else if webp {
        "WebP"
    } else {
        return Err(format!("A pet sheet must be a {names} image."));
    };
    if !accepted.iter().any(|f| f == kind) {
        return Err(format!("This server reads only {names} sheets. The file is a {kind}."));
    }
    if png && bytes.len() >= 24 {
        let width = u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]);
        let height = u32::from_be_bytes([bytes[20], bytes[21], bytes[22], bytes[23]]);
        if width != 1536 || ![2288, 2704].contains(&height) {
            return Err(format!(
                "This picture is {width}\u{d7}{height} px, not a sprite sheet in the expected layout. A sheet is 1536 px wide, 8 columns of 192\u{d7}208 cells."
            ));
        }
    }
    Ok(())
}

/// A "Build a new pet" request that was sent to the chat. The first sheet that shows up in the gallery afterwards becomes the image of
/// the pet it was built for. The ids are the gallery's, which are the same for a sheet that is only rewritten, so a rewritten sheet is
/// not a new one.
#[derive(Debug, Clone)]
pub struct PendingBuild {
    agent: Option<String>,
    known: HashSet<String>,
    started: Instant,
    done: bool,
}

impl PendingBuild {
    /// `known` is the ids of the gallery when the request went out.
    pub fn new(agent: Option<String>, known: impl IntoIterator<Item = String>) -> Self {
        Self::started_at(agent, known, Instant::now())
    }

    pub fn started_at(agent: Option<String>, known: impl IntoIterator<Item = String>, started: Instant) -> Self {
        Self { agent, known: known.into_iter().collect(), started, done: false }
    }

    /// The pet the sheet is for: `None` is the first pet.
    pub fn agent(&self) -> Option<&str> {
        self.agent.as_deref()
    }

    /// The id of the first sheet that is new, once. After that, and after the wait is over, nothing is returned.
    pub fn assign(&mut self, list: &[Tile]) -> Option<String> {
        self.assign_at(list, Instant::now())
    }

    pub fn assign_at(&mut self, list: &[Tile], now: Instant) -> Option<String> {
        if self.finished(now) {
            return None;
        }
        let found = list.iter().find(|t| !self.known.contains(&t.id))?;
        self.done = true;
        Some(found.id.clone())
    }

    /// Takes back an assignment the host did not accept.
    fn reopen(&mut self) {
        self.done = false;
    }

    /// Whether the build was given up or already assigned.
    pub fn finished(&self, now: Instant) -> bool {
        self.done || now.saturating_duration_since(self.started) >= BUILD_WAIT
    }
}

/// What one look at a pending build found.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BuildStep {
    /// No new sheet yet.
    Waiting,
    /// The new sheet is now the pet's image.
    Assigned,
    /// The wait is over or the build was assigned already: stop looking.
    Done,
}

/// The hashes of the sheets in a host's manifest, sorted. The manifest is cached on the host, so it is the cheap thing to poll. The
/// gallery hashes every sheet, so it is read only when these change. `pet.sprite` is left out: it is a name for one of the others.
pub fn sprite_hashes(assets: &[crate::models::Asset]) -> Vec<String> {
    let mut hashes: Vec<String> = assets.iter().filter(|a| a.kind == "spritesheet" && a.id.starts_with("sprite:")).map(|a| a.sha256.clone()).collect();
    hashes.sort();
    hashes
}

/// A pending build and what the last look at the host saw.
#[derive(Debug, Clone)]
pub struct BuildWatch {
    build: PendingBuild,
    last: Option<Vec<String>>,
}

impl BuildWatch {
    pub fn new(build: PendingBuild) -> Self {
        Self { build, last: None }
    }

    /// One look, every few seconds. Reads the manifest, and the gallery only when a sheet was added or rewritten. The first new id is
    /// chosen for the pet the build was for.
    pub fn step(&mut self, client: &crate::client::Client, now: Instant) -> BuildStep {
        if self.build.finished(now) {
            return BuildStep::Done;
        }
        let Ok(assets) = client.asset_manifest() else { return BuildStep::Waiting };
        let hashes = sprite_hashes(&assets);
        if self.last.as_ref() == Some(&hashes) {
            return BuildStep::Waiting;
        }
        let agent = self.build.agent().map(str::to_string);
        let Ok(list) = client.pets_for(agent.as_deref()) else { return BuildStep::Waiting };
        self.last = Some(hashes);
        let tiles: Vec<Tile> = list.pets.into_iter().map(|p| Tile { id: p.id, name: p.name, sha256: p.sha256, current: p.selected }).collect();
        let Some(id) = self.build.assign_at(&tiles, now) else { return BuildStep::Waiting };
        if client.select_pet_for(&id, agent.as_deref()).is_ok() {
            BuildStep::Assigned
        } else {
            // The host refused: look again at the next change.
            self.build.reopen();
            self.last = None;
            BuildStep::Waiting
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::{PetChoice, PetChoiceList};
    use crate::pages::fake::FakePages;

    fn choice(id: &str, name: &str, selected: bool) -> PetChoice {
        PetChoice { id: id.into(), name: name.into(), built_in: false, selected, sha256: Some(format!("h-{id}")) }
    }

    fn tile(id: &str) -> Tile {
        Tile { id: id.into(), name: id.into(), sha256: None, current: false }
    }

    #[test]
    fn gallery_for_the_first_and_a_second_pet_marks_the_current_image() {
        let host = FakePages::new();
        *host.gallery.borrow_mut() = Some(PetChoiceList {
            pets: vec![choice("a", "Ghost", true), choice("b", "Fox", false)],
            formats: vec!["PNG".into(), "WebP".into()],
            has_image: false,
        });
        let mut model = PetGalleryModel::default();
        model.load(&host, None);
        assert_eq!(model.tiles().iter().filter(|t| t.current).map(|t| t.name.as_str()).collect::<Vec<_>>(), ["Ghost"]);
        assert_eq!(model.tiles()[1].sha256.as_deref(), Some("h-b"));
        assert!(!model.can_reset());
        *host.gallery.borrow_mut() = Some(PetChoiceList {
            pets: vec![choice("a", "Ghost", false), choice("b", "Fox", true)],
            formats: vec!["PNG".into()],
            has_image: true,
        });
        model.load(&host, Some("pet-2"));
        assert_eq!(model.agent(), Some("pet-2"));
        assert_eq!(model.tiles().iter().filter(|t| t.current).map(|t| t.name.as_str()).collect::<Vec<_>>(), ["Fox"]);
        assert!(model.can_reset());
        assert_eq!(host.calls.borrow().as_slice(), ["gallery -", "gallery pet-2"]);
        assert!(model.help_line().contains("is a PNG in the Codex pet v2 layout"));
    }

    #[test]
    fn choosing_and_resetting_name_the_pet_and_read_the_gallery_again() {
        let host = FakePages::new();
        let mut model = PetGalleryModel::default();
        model.load(&host, Some("pet-2"));
        assert!(model.choose(&host, "b"));
        assert!(model.reset(&host));
        assert_eq!(host.calls.borrow().as_slice(), ["gallery pet-2", "choose b pet-2", "gallery pet-2", "reset pet-2", "gallery pet-2"]);
    }

    #[test]
    fn a_file_in_the_wrong_format_is_not_sent_and_its_reason_replaces_the_help_line() {
        let host = FakePages::new();
        let mut model = PetGalleryModel::default();
        model.load(&host, None);
        assert!(!model.add_file(&host, "notes.txt", b"hello"));
        assert_eq!(model.error(), Some("A pet sheet must be a PNG or WebP image."));
        assert!(!host.calls.borrow().iter().any(|c| c.starts_with("upload")));
        let mut small = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, b'I', b'H', b'D', b'R'];
        small.extend_from_slice(&100u32.to_be_bytes());
        small.extend_from_slice(&100u32.to_be_bytes());
        assert!(!model.add_file(&host, "small.png", &small));
        assert!(model.error().unwrap().contains("1536 px wide, 8 columns of 192\u{d7}208 cells"));
        assert!(!host.calls.borrow().iter().any(|c| c.starts_with("upload")));
        let webp = {
            let mut v = b"RIFF\0\0\0\0WEBPVP8 ".to_vec();
            v.resize(40, 0);
            v
        };
        model.formats = vec!["PNG".into()];
        assert!(!model.add_file(&host, "x.webp", &webp));
        assert_eq!(model.error(), Some("This server reads only PNG sheets. The file is a WebP."));
    }

    #[test]
    fn a_valid_file_is_uploaded_with_its_bytes_and_clears_the_error() {
        let host = FakePages::new();
        let mut model = PetGalleryModel::default();
        model.load(&host, None);
        model.fail("old");
        let mut sheet = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, b'I', b'H', b'D', b'R'];
        sheet.extend_from_slice(&1536u32.to_be_bytes());
        sheet.extend_from_slice(&2288u32.to_be_bytes());
        assert!(model.add_file(&host, "fox.png", &sheet));
        assert_eq!(model.error(), None);
        assert!(host.calls.borrow().contains(&format!("upload fox.png {} -", sheet.len())));
    }

    #[test]
    fn the_client_sends_the_bytes_and_the_file_name_and_never_a_path() {
        use crate::client::{fake::serve, Client};
        let fake = serve(vec![
            (200, r#"{"pets":[{"id":"a","name":"Ghost","selected":true,"sha256":"h"}],"formats":["PNG"],"has_image":true}"#),
            (200, "{}"),
            (200, "{}"),
            (200, "{}"),
            (200, r#"{"prompt":"/ironpet-pets a fox"}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let list = client.pets_for(Some("pet 2")).unwrap();
        assert_eq!((list.formats.as_slice(), list.has_image, list.pets[0].sha256.as_deref()), (&["PNG".to_string()][..], true, Some("h")));
        client.upload_pet("/home/me/red fox.png", b"PNGBYTES", Some("pet 2")).unwrap();
        client.select_pet_for("a", Some("pet 2")).unwrap();
        client.reset_pet(None).unwrap();
        assert_eq!(client.pet_build_prompt("a fox").unwrap(), "/ironpet-pets a fox");
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "GET /v1/settings/pets?agent=pet%202 HTTP/1.1");
        assert_eq!(seen[1].line, "POST /v1/settings/pets?agent=pet%202 HTTP/1.1");
        assert_eq!(seen[1].body, "PNGBYTES");
        let name = seen[1].header("X-File-Name").unwrap();
        assert!(!name.contains('/') && !name.contains("home"), "{name}");
        assert_eq!(serde_json::from_str::<serde_json::Value>(&seen[2].body).unwrap(), serde_json::json!({"id": "a", "agent": "pet 2"}));
        assert_eq!(serde_json::from_str::<serde_json::Value>(&seen[3].body).unwrap(), serde_json::json!({"reset": true}));
        assert_eq!(serde_json::from_str::<serde_json::Value>(&seen[4].body).unwrap(), serde_json::json!({"description": "a fox"}));
    }

    #[test]
    fn a_new_id_after_the_send_is_assigned_once_and_a_rewritten_sheet_is_not() {
        let mut build = PendingBuild::new(Some("pet-2".into()), ["a".to_string(), "b".to_string()]);
        assert_eq!(build.agent(), Some("pet-2"));
        assert_eq!(build.assign(&[tile("a"), tile("b")]), None, "the same ids, even when a sheet was rewritten");
        assert_eq!(build.assign(&[tile("a"), tile("b"), tile("c")]), Some("c".into()));
        assert_eq!(build.assign(&[tile("a"), tile("b"), tile("c"), tile("d")]), None, "once");
    }

    #[test]
    fn the_watch_reads_the_gallery_only_when_a_sheet_changes_and_assigns_the_new_one_once() {
        use crate::client::{fake::serve, Client};
        let manifest = |hash: &str| -> &'static str {
            Box::leak(
                format!(r#"{{"assets":[{{"id":"pet.sprite","kind":"spritesheet","name":"x.png","sha256":"zz"}},{{"id":"sprite:a.png","kind":"spritesheet","name":"a.png","sha256":"{hash}"}}]}}"#).into_boxed_str(),
            )
        };
        let fake = serve(vec![
            (200, manifest("h1")),
            (200, r#"{"pets":[{"id":"a","name":"A"}]}"#),
            (200, manifest("h1")),
            (200, manifest("h2")),
            (200, r#"{"pets":[{"id":"a","name":"A"}]}"#),
            (200, manifest("h2")),
            (200, manifest("h3")),
            (200, r#"{"pets":[{"id":"a","name":"A"},{"id":"c","name":"C"}]}"#),
            (200, "{}"),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let mut watch = BuildWatch::new(PendingBuild::new(Some("pet-2".into()), ["a".to_string()]));
        let now = Instant::now();
        assert_eq!(watch.step(&client, now), BuildStep::Waiting, "the first look reads the gallery: nothing new");
        assert_eq!(watch.step(&client, now), BuildStep::Waiting, "the same hashes: the gallery is not read");
        assert_eq!(watch.step(&client, now), BuildStep::Waiting, "a rewritten sheet has the same id");
        assert_eq!(watch.step(&client, now), BuildStep::Waiting, "the same hashes again");
        assert_eq!(watch.step(&client, now), BuildStep::Assigned);
        assert_eq!(watch.step(&client, now), BuildStep::Done, "once");
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen.len(), 9);
        assert_eq!(seen[7].line, "GET /v1/settings/pets?agent=pet-2 HTTP/1.1");
        assert_eq!(serde_json::from_str::<serde_json::Value>(&seen[8].body).unwrap(), serde_json::json!({"id": "c", "agent": "pet-2"}));
    }

    #[test]
    fn a_build_gives_up_after_thirty_minutes() {
        let start = Instant::now();
        let mut build = PendingBuild::started_at(None, ["a".to_string()], start);
        assert_eq!(build.assign_at(&[tile("a"), tile("c")], start + BUILD_WAIT - Duration::from_secs(1)), Some("c".into()));
        let mut late = PendingBuild::started_at(None, ["a".to_string()], start);
        assert!(late.finished(start + BUILD_WAIT));
        assert_eq!(late.assign_at(&[tile("a"), tile("c")], start + BUILD_WAIT), None);
    }
}
