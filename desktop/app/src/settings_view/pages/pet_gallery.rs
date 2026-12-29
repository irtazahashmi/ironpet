//! A pet's image in its details: the host's sheets as pictures with the current one marked, a dashed tile that has the chat draw a new
//! one, Add from file and Reset. The rules are in `ironpet_shell_core::pet_gallery`.

use std::collections::HashSet;
use std::sync::Arc;

use gpui::{div, prelude::*, px, rgb, Context, Div, Entity, SharedString};
use ironpet_shell_core::pages::PagesHost;
use ironpet_shell_core::pet_gallery::PendingBuild;
use ironpet_shell_core::pet_records::PetRecord;

use super::{glyph, group};
use crate::settings_view::{Effect, OpenPetChat, SettingsView};
use crate::text_input::{InputEvent, TextInput};
use crate::ui::{self, button, framed, muted};

/// What the picture grid keeps between draws.
#[derive(Default)]
pub(in crate::settings_view) struct GalleryUi {
    /// The "Describe your pet" field is open.
    describing: bool,
    describe: Option<Entity<TextInput>>,
    /// The prompt is being fetched from the host.
    sending: bool,
    /// A download of the tiles' pictures is running.
    thumbs_busy: bool,
    /// The sheets whose picture could not be made, so they are not asked for again.
    failed: HashSet<String>,
    /// The `images_epoch` of the app state that this view has drawn.
    epoch: u64,
}

impl GalleryUi {
    pub(in crate::settings_view) fn epoch(&self) -> u64 {
        self.epoch
    }

    pub(in crate::settings_view) fn set_epoch(&mut self, epoch: u64) {
        self.epoch = epoch;
    }
}

impl SettingsView {
    /// The id the host's routes take for this pet. The first pet is `None`.
    fn gallery_agent(record: &PetRecord) -> Option<String> {
        (!record.is_first()).then(|| record.id.clone())
    }

    /// Reads the gallery of a pet whose details just opened.
    pub(in crate::settings_view) fn load_gallery(&mut self, record: &PetRecord, cx: &mut Context<Self>) {
        let agent = Self::gallery_agent(record);
        self.gallery_ui.describing = false;
        // A picture that failed once (a network error) gets another try each time the details open.
        self.gallery_ui.failed.clear();
        self.run_pages(cx, move |pages, client| {
            pages.gallery.load(client, agent.as_deref());
            Effect::None
        });
    }

    /// A sheet was given to a pet outside Settings: the pictures, the Pets list and an open gallery read again.
    pub(in crate::settings_view) fn images_changed(&mut self, cx: &mut Context<Self>) {
        self.thumb_of.clear();
        if let Some(record) = self.pet_open.as_ref().and_then(|id| self.pages.pets.get(id)).cloned() {
            self.load_gallery(&record, cx);
        }
        self.run_pages(cx, |pages, client| {
            pages.pets.load(client);
            Effect::None
        });
    }

    /// The picture grid and its buttons, for the details of `record`.
    pub(in crate::settings_view) fn pet_gallery(&self, record: &PetRecord, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let gallery = &self.pages.gallery;
        let ready = gallery.loaded() && gallery.agent() == Self::gallery_agent(record).as_deref();
        let mut grid = div().flex().flex_wrap().gap_3().py_3();
        if !ready {
            grid = grid.child(muted(if gallery.error().is_some() { "The images could not be read." } else { "Loading\u{2026}" }));
        }
        for (ix, tile) in gallery.tiles().iter().enumerate().filter(|_| ready) {
            let (record_id, picked) = (record.id.clone(), tile.id.clone());
            let image = tile.sha256.as_ref().and_then(|h| self.thumbs.get(h)).map(Arc::clone);
            let swatch = div()
                .w(px(76.0))
                .h(px(84.0))
                .flex()
                .items_center()
                .justify_center()
                .rounded(px(8.0))
                .overflow_hidden()
                .border(px(if tile.current { 2.5 } else { 1.0 }))
                .border_color(if tile.current { rgb(p.accent) } else { ui::divider() })
                .bg(ui::field_fill())
                .children(image.map(|i| gpui::img(i).w(px(64.0)).h(px(69.0))));
            grid = grid.child(
                div()
                    .id(("pet-image", ix))
                    .flex()
                    .flex_col()
                    .items_center()
                    .gap_1()
                    .cursor_pointer()
                    .on_click(cx.listener(move |this, _, _, cx| this.choose_pet_image(&record_id, &picked, cx)))
                    .child(swatch)
                    .child(
                        div()
                            .max_w(px(80.0))
                            .overflow_hidden()
                            .whitespace_nowrap()
                            .text_ellipsis()
                            .text_size(crate::ui::tpx(11.0))
                            .text_color(rgb(if tile.current { p.text } else { p.muted }))
                            .child(SharedString::from(tile.name.clone())),
                    ),
            );
        }
        if ready {
            let build_id = record.id.clone();
            grid = grid.child(
                div()
                    .id("pet-image-build")
                    .flex()
                    .flex_col()
                    .items_center()
                    .gap_1()
                    .cursor_pointer()
                    .on_click(cx.listener(move |this, _, window, cx| this.open_describe(&build_id, window, cx)))
                    .child(
                        div()
                            .w(px(76.0))
                            .h(px(84.0))
                            .flex()
                            .items_center()
                            .justify_center()
                            .rounded(px(8.0))
                            .border_1()
                            .border_dashed()
                            .border_color(ui::divider())
                            .child(glyph("icons/wand.svg", 18.0, p.muted)),
                    )
                    .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child("Build a new pet")),
            );
        }
        let mut body = div().flex().flex_col().gap_2().child(grid);
        if let (true, Some(input)) = (self.gallery_ui.describing, self.gallery_ui.describe.clone()) {
            body = body.child(self.describe_row(record, input, cx));
        }
        let (add_id, reset_id) = (record.id.clone(), record.id.clone());
        let mut buttons = div().flex().items_center().gap_2().child(
            button("pet-image-add", "Add from file\u{2026}", p.text).on_click(cx.listener(move |this, _, _, cx| this.add_pet_image(&add_id, cx))),
        );
        if ready && gallery.can_reset() {
            buttons = buttons.child(
                button("pet-image-reset", "Reset", p.text).on_click(cx.listener(move |this, _, _, cx| this.reset_pet_image(&reset_id, cx))),
            );
        }
        body = body.child(buttons);
        body.child(match gallery.error() {
            Some(error) => div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(SharedString::from(error.to_string())),
            None => muted(gallery.help_line()),
        })
        .pb_3()
    }

    /// The "Describe your pet" field with Cancel and Send to chat. Send is off while the field is empty.
    fn describe_row(&self, record: &PetRecord, input: Entity<TextInput>, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let empty = input.read(cx).text().trim().is_empty() || self.gallery_ui.sending;
        let id = record.id.clone();
        let mut send = button("pet-describe-send", "Send to chat", if empty { p.muted } else { p.text });
        send = if empty {
            send.opacity(0.5).cursor_default()
        } else {
            send.on_click(cx.listener(move |this, _, _, cx| this.send_build(&id, cx)))
        };
        div()
            .flex()
            .flex_col()
            .gap_1()
            .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::MEDIUM).child("Describe your pet"))
            .child(
                div().flex().items_center().gap_2().child(framed(input)).child(
                    button("pet-describe-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                        this.gallery_ui.describing = false;
                        cx.notify();
                    })),
                ).child(send),
            )
    }

    /// Makes the "Describe your pet" field the first time it is wanted.
    fn ensure_describe(&mut self, cx: &mut Context<Self>) -> Entity<TextInput> {
        if let Some(input) = &self.gallery_ui.describe {
            return input.clone();
        }
        let input = cx.new(|cx| TextInput::new("a red fox with a scarf", cx));
        cx.observe(&input, |_, _, cx| cx.notify()).detach();
        cx.subscribe(&input, |this, _, event: &InputEvent, cx| {
            if matches!(event, InputEvent::Submit) {
                if let Some(id) = this.pet_open.clone() {
                    this.send_build(&id, cx);
                }
            }
        })
        .detach();
        self.gallery_ui.describe = Some(input.clone());
        input
    }

    fn open_describe(&mut self, _record_id: &str, window: &mut gpui::Window, cx: &mut Context<Self>) {
        let input = self.ensure_describe(cx);
        self.gallery_ui.describing = true;
        self.pages.gallery.clear_error();
        input.update(cx, |i, cx| i.focus(window, cx));
        cx.notify();
    }

    /// Previews only: the details of a pet with sample images, and the Describe field open with `typed` in it when that is given.
    #[cfg(feature = "previews")]
    pub fn preview_pet_images(&mut self, record_id: &str, current: usize, has_image: bool, typed: Option<&str>, cx: &mut Context<Self>) {
        use ironpet_shell_core::pet_gallery::{PetGalleryModel, Tile};
        self.open_pet(record_id.to_string(), cx);
        let first = self.pages.pets.get(record_id).is_some_and(|r| r.is_first());
        let names = ["Ghost", "Mochi", "Hamster", "Panda", "Bunny", "Red fox"];
        let tiles = names
            .iter()
            .enumerate()
            .map(|(i, name)| Tile { id: format!("t{i}"), name: name.to_string(), sha256: Some(format!("sample-{}", i % 3)), current: i == current })
            .collect();
        self.pages.gallery = PetGalleryModel::with_tiles((!first).then(|| record_id.to_string()), tiles, has_image);
        for variant in 0..3 {
            if let Some(frame) = crate::previews::tinted_sheet(variant).and_then(|s| s.frames(&ironpet_shell_core::atlas::AtlasRow::idle()).and_then(|f| f.first().cloned())) {
                self.thumbs.insert(format!("sample-{variant}"), frame);
            }
        }
        if let Some(text) = typed {
            let input = self.ensure_describe(cx);
            input.update(cx, |i, cx| i.set_text(text, cx));
            self.gallery_ui.describing = true;
        }
    }

    /// Drops the picture the Pets list holds for this pet, so it draws the new image.
    fn forget_pet_thumb(&mut self, record_id: &str) {
        self.thumb_of.remove(record_id);
    }

    fn choose_pet_image(&mut self, record_id: &str, tile_id: &str, cx: &mut Context<Self>) {
        self.forget_pet_thumb(record_id);
        let tile_id = tile_id.to_string();
        self.run_pages(cx, move |pages, client| {
            if pages.gallery.choose(client, &tile_id) {
                pages.pets.load(client);
            }
            Effect::None
        });
    }

    fn reset_pet_image(&mut self, record_id: &str, cx: &mut Context<Self>) {
        self.forget_pet_thumb(record_id);
        self.run_pages(cx, move |pages, client| {
            if pages.gallery.reset(client) {
                pages.pets.load(client);
            }
            Effect::None
        });
    }

    /// Asks for a file, checks it here, then sends only its bytes and name to the host.
    fn add_pet_image(&mut self, record_id: &str, cx: &mut Context<Self>) {
        let record_id = record_id.to_string();
        let picked = cx.prompt_for_paths(gpui::PathPromptOptions {
            files: true,
            directories: false,
            multiple: false,
            prompt: Some("Add".into()),
        });
        cx.spawn(async move |this, cx| {
            let result = picked.await;
            let _ = this.update(cx, |this, cx| {
                match result {
                    Ok(Ok(Some(paths))) => {
                        if let Some(file) = paths.into_iter().next() {
                            this.add_pet_path(&record_id, file, cx);
                        }
                    }
                    Ok(Err(e)) => this.pages.gallery.fail(format!("Cannot open the file dialog: {e}")),
                    _ => {}
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// Reads the file, checks it here, and sends its bytes and its name (never its path) to the host.
    fn add_pet_path(&mut self, record_id: &str, file: std::path::PathBuf, cx: &mut Context<Self>) {
        self.forget_pet_thumb(record_id);
        self.run_pages(cx, move |pages, client| {
            let name = file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            match ironpet_shell_core::chat::read_upload_file(&file) {
                Ok(bytes) => {
                    if pages.gallery.add_file(client, &name, &bytes) {
                        pages.pets.load(client);
                    }
                }
                Err(e) => pages.gallery.fail(e),
            }
            Effect::None
        });
    }

    /// Fetches the prompt from the host, sends it as a message in this pet's chat, shows the chat and starts waiting for the sheet.
    fn send_build(&mut self, record_id: &str, cx: &mut Context<Self>) {
        let Some(input) = self.gallery_ui.describe.clone() else { return };
        let description = input.read(cx).text().trim().to_string();
        let Some(record) = self.pages.pets.get(record_id).cloned() else { return };
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        // Without the loaded list `known` would be empty and the watcher would take an old sheet for the new one.
        if description.is_empty() || self.gallery_ui.sending || !self.pages.gallery.loaded() {
            return;
        }
        self.gallery_ui.sending = true;
        let known: Vec<String> = self.pages.gallery.tiles().iter().map(|t| t.id.clone()).collect();
        let task = cx.background_spawn(async move { PagesHost::pet_build_prompt(setup.client.as_ref(), &description) });
        cx.spawn(async move |this, cx| {
            let result = task.await;
            let _ = this.update(cx, |this, cx| {
                this.gallery_ui.sending = false;
                match result {
                    Ok(prompt) => this.chat_build(&record, prompt, known, cx),
                    Err(e) => this.pages.gallery.fail(e),
                }
                cx.notify();
            });
        })
        .detach();
    }

    fn chat_build(&mut self, record: &PetRecord, prompt: String, known: Vec<String>, cx: &mut Context<Self>) {
        let sent = self.state.update(cx, |state, cx| {
            state.pets.select(&record.id);
            let sent = state.send(&prompt, Vec::new(), None, cx);
            if sent {
                state.watch_pet_build(PendingBuild::new(Self::gallery_agent(record), known), cx);
            }
            sent
        });
        if !sent {
            self.pages.gallery.fail("The chat cannot take a message right now. Try again when it is ready.");
            return;
        }
        self.gallery_ui.describing = false;
        if let Some(input) = self.gallery_ui.describe.clone() {
            input.update(cx, |i, cx| {
                i.take_text(cx);
            });
        }
        self.pages.gallery.clear_error();
        cx.emit(OpenPetChat(record.id.clone()));
    }

    /// Downloads the picture (idle frame) of each tile that has none yet. A sheet already drawn for the Pets list has its picture.
    pub(in crate::settings_view) fn load_gallery_thumbs(&mut self, cx: &mut Context<Self>) {
        if self.gallery_ui.thumbs_busy || self.pet_open.is_none() {
            return;
        }
        let wanted: Vec<String> = self
            .pages
            .gallery
            .tiles()
            .iter()
            .filter_map(|t| t.sha256.clone())
            .filter(|h| !self.thumbs.contains_key(h) && !self.gallery_ui.failed.contains(h))
            .collect();
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        if wanted.is_empty() {
            return;
        }
        self.gallery_ui.thumbs_busy = true;
        let task = cx.background_spawn(async move {
            wanted
                .into_iter()
                .map(|hash| {
                    let frame = setup
                        .client
                        .download_asset(&hash)
                        .ok()
                        .and_then(|bytes| crate::backend::Sheet::decode(&bytes).ok())
                        .and_then(|sheet| sheet.frames(&ironpet_shell_core::atlas::AtlasRow::idle()).and_then(|f| f.first().cloned()));
                    (hash, frame)
                })
                .collect::<Vec<_>>()
        });
        cx.spawn(async move |this, cx| {
            let found = task.await;
            let _ = this.update(cx, |this, cx| {
                for (hash, frame) in found {
                    match frame {
                        Some(image) => {
                            this.thumbs.entry(hash).or_insert(image);
                        }
                        None => {
                            this.gallery_ui.failed.insert(hash);
                        }
                    }
                }
                this.gallery_ui.thumbs_busy = false;
                cx.notify();
            });
        })
        .detach();
    }

    /// The group of the details page.
    pub(in crate::settings_view) fn pet_image_group(&self, record: &PetRecord, cx: &mut Context<Self>) -> Div {
        group(Some("Image"), vec![self.pet_gallery(record, cx)], None)
    }
}

#[cfg(test)]
mod tests {
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::TcpListener;
    use std::sync::mpsc::{channel, Receiver};
    use std::sync::{Arc, Mutex};
    use std::thread;

    use gpui::TestAppContext;
    use ironpet_shell_core::client::Client;
    use ironpet_shell_core::desktop_settings::SettingsStore;

    use super::*;
    use crate::backend::Command;
    use crate::state::{AppState, Setup};

    #[derive(Debug, Clone, Default)]
    struct Seen {
        line: String,
        file_name: Option<String>,
        body: Vec<u8>,
    }

    /// A host with two pets and a gallery for each. The second pet has an image of its own, the first has none.
    fn host() -> (String, Arc<Mutex<Vec<Seen>>>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let seen = Arc::new(Mutex::new(Vec::new()));
        let log = seen.clone();
        thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { return };
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                let (mut length, mut file_name) = (0usize, None);
                loop {
                    let mut h = String::new();
                    reader.read_line(&mut h).unwrap();
                    if h.trim().is_empty() {
                        break;
                    }
                    if let Some((k, v)) = h.split_once(':') {
                        if k.eq_ignore_ascii_case("content-length") {
                            length = v.trim().parse().unwrap_or(0);
                        }
                        if k.eq_ignore_ascii_case("x-file-name") {
                            file_name = Some(v.trim().to_string());
                        }
                    }
                }
                let mut body = vec![0u8; length];
                reader.read_exact(&mut body).unwrap();
                let line = line.trim_end().to_string();
                let answer = if line.starts_with("GET /v1/agent-records") {
                    r#"{"agents":[{"id":"agent_1","number":1,"name":"Ghost","agentCli":"claude"},{"id":"agent_2","number":2,"name":"Bunny","agentCli":"claude","pet":"~/.ironpet/pets/fox.png"}]}"#
                } else if line.starts_with("GET /v1/settings/pets?agent=agent_2") {
                    r#"{"pets":[{"id":"t1","name":"Ghost","built_in":true,"selected":false,"sha256":"h1"},{"id":"t2","name":"Fox","selected":true,"sha256":"h2"}],"formats":["PNG","WebP"],"has_image":true}"#
                } else if line.starts_with("GET /v1/settings/pets") {
                    r#"{"pets":[{"id":"t1","name":"Ghost","built_in":true,"selected":true,"sha256":"h1"},{"id":"t2","name":"Fox","selected":false,"sha256":"h2"}],"formats":["PNG","WebP"],"has_image":false}"#
                } else if line.starts_with("POST /v1/settings/pets/build") {
                    r#"{"prompt":"/ironpet-pets a red fox with a scarf"}"#
                } else {
                    "{}"
                };
                log.lock().unwrap().push(Seen { line, file_name, body });
                let reply = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{answer}",
                    answer.len()
                );
                let mut out = stream;
                out.write_all(reply.as_bytes()).unwrap();
            }
        });
        (url, seen)
    }

    struct Rig {
        window: gpui::WindowHandle<SettingsView>,
        seen: Arc<Mutex<Vec<Seen>>>,
        commands: Receiver<Command>,
        _dir: tempfile::TempDir,
    }

    fn rig(cx: &mut TestAppContext) -> Rig {
        let (url, seen) = host();
        let dir = tempfile::tempdir().unwrap();
        let (sender, commands) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(sender);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
                host_name: "PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        let rig = Rig { window, seen, commands, _dir: dir };
        rig.wait(cx, |v| v.pages.pets.records().len() == 2);
        rig
    }

    impl Rig {
        fn wait(&self, cx: &mut TestAppContext, done: impl Fn(&SettingsView) -> bool) {
            for _ in 0..100 {
                cx.run_until_parked();
                if self.window.read_with(cx, |v, _| done(v)).unwrap() {
                    return;
                }
                thread::sleep(std::time::Duration::from_millis(30));
            }
            panic!("the settings view did not reach the state the test waits for");
        }

        fn lines(&self) -> Vec<String> {
            self.seen.lock().unwrap().iter().map(|s| s.line.clone()).collect()
        }

        fn open(&self, cx: &mut TestAppContext, id: &str) {
            let id = id.to_string();
            self.window.update(cx, |v, _, cx| v.open_pet(id.clone(), cx)).unwrap();
            self.wait(cx, |v| v.pages.gallery.loaded() && v.pages.gallery.agent() == v.pet_open.as_ref().filter(|i| *i != "agent_1").map(String::as_str));
        }

        fn names(&self, cx: &mut TestAppContext) -> (Vec<String>, Vec<String>) {
            self.window
                .read_with(cx, |v, _| {
                    let g = &v.pages.gallery;
                    (
                        g.tiles().iter().map(|t| t.name.clone()).collect(),
                        g.tiles().iter().filter(|t| t.current).map(|t| t.name.clone()).collect(),
                    )
                })
                .unwrap()
        }
    }

    #[gpui::test]
    fn the_details_show_the_images_with_the_current_one_marked_for_the_first_and_a_second_pet(cx: &mut TestAppContext) {
        let rig = rig(cx);
        rig.open(cx, "agent_1");
        assert_eq!(rig.names(cx), (vec!["Ghost".to_string(), "Fox".to_string()], vec!["Ghost".to_string()]));
        assert!(rig.lines().contains(&"GET /v1/settings/pets HTTP/1.1".to_string()));
        assert!(!rig.window.read_with(cx, |v, _| v.pages.gallery.can_reset()).unwrap(), "Reset shows only when an image is set");
        rig.window.update(cx, |v, _, cx| v.close_pet(cx)).unwrap();
        rig.open(cx, "agent_2");
        assert_eq!(rig.names(cx).1, vec!["Fox".to_string()]);
        assert!(rig.lines().contains(&"GET /v1/settings/pets?agent=agent_2 HTTP/1.1".to_string()));
        assert!(rig.window.read_with(cx, |v, _| v.pages.gallery.can_reset()).unwrap());
    }

    #[gpui::test]
    fn a_tile_click_sends_the_id_and_the_pet_and_reset_sends_the_reset(cx: &mut TestAppContext) {
        let rig = rig(cx);
        rig.open(cx, "agent_2");
        rig.window.update(cx, |v, _, cx| v.choose_pet_image("agent_2", "t1", cx)).unwrap();
        rig.wait(cx, |_| rig.lines().iter().filter(|l| l.starts_with("GET /v1/settings/pets?agent=agent_2")).count() >= 2);
        rig.window.update(cx, |v, _, cx| v.reset_pet_image("agent_2", cx)).unwrap();
        rig.wait(cx, |_| rig.lines().iter().filter(|l| l.starts_with("GET /v1/settings/pets?agent=agent_2")).count() >= 3);
        let bodies: Vec<serde_json::Value> = rig
            .seen
            .lock()
            .unwrap()
            .iter()
            .filter(|s| s.line.starts_with("POST /v1/settings/pet HTTP"))
            .map(|s| serde_json::from_slice(&s.body).unwrap())
            .collect();
        assert_eq!(bodies, [serde_json::json!({"id": "t1", "agent": "agent_2"}), serde_json::json!({"reset": true, "agent": "agent_2"})]);
        // The first pet sends no agent.
        rig.window.update(cx, |v, _, cx| v.close_pet(cx)).unwrap();
        rig.open(cx, "agent_1");
        rig.window.update(cx, |v, _, cx| v.choose_pet_image("agent_1", "t2", cx)).unwrap();
        rig.wait(cx, |_| rig.seen.lock().unwrap().iter().filter(|s| s.line.starts_with("POST /v1/settings/pet HTTP")).count() == 3);
        let third: serde_json::Value = serde_json::from_slice(
            &rig.seen.lock().unwrap().iter().filter(|s| s.line.starts_with("POST /v1/settings/pet HTTP")).nth(2).unwrap().body,
        )
        .unwrap();
        assert_eq!(third, serde_json::json!({"id": "t2"}));
    }

    #[gpui::test]
    fn confirming_a_description_sends_the_prompt_to_the_chat_and_opens_it(cx: &mut TestAppContext) {
        let rig = rig(cx);
        rig.open(cx, "agent_2");
        let opened = Arc::new(Mutex::new(Vec::<String>::new()));
        let sink = opened.clone();
        let window = rig.window.root(cx).unwrap();
        let _subscription = cx.update(|cx| {
            cx.subscribe(&window, move |_, event: &crate::settings_view::OpenPetChat, _| sink.lock().unwrap().push(event.0.clone()))
        });
        rig.window.update(cx, |v, window, cx| v.open_describe("agent_2", window, cx)).unwrap();
        rig.window
            .update(cx, |v, _, cx| {
                let input = v.gallery_ui.describe.clone().unwrap();
                input.update(cx, |i, cx| i.set_text("a red fox with a scarf", cx));
                v.send_build("agent_2", cx);
            })
            .unwrap();
        rig.wait(cx, |_| !opened.lock().unwrap().is_empty());
        assert_eq!(opened.lock().unwrap().as_slice(), ["agent_2"]);
        match rig.commands.try_iter().find(|c| matches!(c, Command::Send { .. })) {
            Some(Command::Send { text, .. }) => assert_eq!(text, "/ironpet-pets a red fox with a scarf"),
            _ => panic!("the prompt was not sent to the chat"),
        }
        let body: serde_json::Value =
            serde_json::from_slice(&rig.seen.lock().unwrap().iter().find(|s| s.line.starts_with("POST /v1/settings/pets/build")).unwrap().body).unwrap();
        assert_eq!(body, serde_json::json!({"description": "a red fox with a scarf"}));
    }

    #[gpui::test]
    fn add_from_file_sends_the_bytes_and_the_file_name_and_a_wrong_file_sends_nothing(cx: &mut TestAppContext) {
        let rig = rig(cx);
        rig.open(cx, "agent_2");
        let dir = tempfile::tempdir().unwrap();
        let mut png = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, b'I', b'H', b'D', b'R'];
        png.extend_from_slice(&1536u32.to_be_bytes());
        png.extend_from_slice(&2288u32.to_be_bytes());
        png.extend_from_slice(&[1, 2, 3, 4]);
        let good = dir.path().join("red fox.png");
        std::fs::write(&good, &png).unwrap();
        rig.window.update(cx, |v, _, cx| v.add_pet_path("agent_2", good.clone(), cx)).unwrap();
        rig.wait(cx, |_| rig.lines().iter().any(|l| l.starts_with("POST /v1/settings/pets?agent=agent_2")));
        {
            let seen = rig.seen.lock().unwrap();
            let upload = seen.iter().find(|s| s.line.starts_with("POST /v1/settings/pets?agent=agent_2")).unwrap();
            assert_eq!(upload.body, png, "the bytes of the file");
            assert_eq!(upload.file_name.as_deref(), Some("red%20fox.png"), "its name, not its path");
        }
        let bad = dir.path().join("notes.txt");
        std::fs::write(&bad, b"hello").unwrap();
        rig.window.update(cx, |v, _, cx| v.add_pet_path("agent_2", bad, cx)).unwrap();
        rig.wait(cx, |v| v.pages.gallery.error().is_some());
        let message = rig.window.read_with(cx, |v, _| v.pages.gallery.error().unwrap().to_string()).unwrap();
        assert!(message.contains("PNG or WebP"), "{message}");
        assert_eq!(rig.lines().iter().filter(|l| l.starts_with("POST /v1/settings/pets?agent=agent_2")).count(), 1);
    }
}
