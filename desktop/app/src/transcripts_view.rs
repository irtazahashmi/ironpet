//! The Transcripts screen: the meetings newest first with Import and search, and the page of one meeting with its Summary and
//! Transcript, the audio player, the suggested title and speaker names, Ask, Regenerate, Reveal and Move to Trash. The Mac's
//! `TranscriptsView` is the reference.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::time::Duration;

use ironpet_shell_core::client::{host_message, Client};
use ironpet_shell_core::transcript::{self, Block};
use ironpet_shell_core::transcripts::{self as model, Library, Meeting, Page};

use gpui::{div, prelude::*, px, rgb, Context, Entity, EventEmitter, FocusHandle, Focusable, SharedString, Window};

use crate::meeting_audio::{self, Player};
use crate::state::AppState;
use crate::text_input::TextInput;
use crate::ui;

/// "Ask Ghost" attaches these files to the chat and opens it.
pub struct AskAbout(pub Vec<PathBuf>);

enum Text {
    Loading,
    Missing,
    Shown(Vec<Block>),
    Failed(String),
}

enum Audio {
    Idle,
    Loading,
    Ready(Player),
    Failed(String),
}

pub struct TranscriptsView {
    state: Entity<AppState>,
    library: Option<Result<Library, String>>,
    search: Entity<TextInput>,
    focus: FocusHandle,
    selection: Option<String>,
    page: Page,
    text: Text,
    confirm_delete: bool,
    regenerate_menu: bool,
    error: Option<String>,
    title_input: Option<Entity<TextInput>>,
    speaker_inputs: BTreeMap<String, Entity<TextInput>>,
    audio: Audio,
    /// What the Import button is doing: "Uploading 40%" until the host has every byte.
    importing: Option<String>,
    /// Counts the ticks of the timer that refreshes the player and the list.
    ticks: u32,
    was_busy: bool,
    now: Option<i64>,
}

impl EventEmitter<AskAbout> for TranscriptsView {}

impl Focusable for TranscriptsView {
    fn focus_handle(&self, _: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

impl TranscriptsView {
    pub fn new(state: Entity<AppState>, cx: &mut Context<Self>) -> Self {
        let search = cx.new(|cx| TextInput::new("Search", cx));
        cx.observe(&search, |_, _, cx| cx.notify()).detach();
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let mut view = Self {
            state,
            library: None,
            search,
            focus: cx.focus_handle(),
            selection: None,
            page: Page::Summary,
            text: Text::Loading,
            confirm_delete: false,
            regenerate_menu: false,
            error: None,
            title_input: None,
            speaker_inputs: BTreeMap::new(),
            audio: Audio::Idle,
            importing: None,
            ticks: 0,
            was_busy: false,
            now: None,
        };
        view.reload(cx);
        // The player's position moves, and a rebuild or an import changes the files on the host.
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(Duration::from_millis(250)).await;
            if this.update(cx, |this, cx| this.tick(cx)).is_err() {
                break;
            }
        })
        .detach();
        view
    }

    /// A view with a library read before, for previews.
    #[cfg(feature = "previews")]
    pub fn for_preview(state: Entity<AppState>, library: Library, open: Option<(String, Page)>, text: Option<&str>, cx: &mut Context<Self>) -> Self {
        let mut view = Self::new(state, cx);
        view.library = Some(Ok(library));
        view.now = Some(0);
        if let Some((id, page)) = open {
            view.selection = Some(id);
            view.page = page;
            view.text = text.map_or(Text::Missing, |t| Text::Shown(transcript::markdown(t)));
            view.fill_inputs(cx);
        }
        view
    }

    fn on_host<T: Send + 'static>(
        &mut self,
        cx: &mut Context<Self>,
        work: impl FnOnce(&Client) -> T + Send + 'static,
        done: impl FnOnce(&mut Self, T, &mut Context<Self>) + 'static,
    ) {
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        let task = cx.background_spawn(async move { work(&setup.client) });
        cx.spawn(async move |this, cx| {
            let value = task.await;
            let _ = this.update(cx, |this, cx| {
                done(this, value, cx);
                cx.notify();
            });
        })
        .detach();
    }

    pub fn reload(&mut self, cx: &mut Context<Self>) {
        if self.now.is_some() {
            return;
        }
        self.on_host(cx, |c| c.meeting_library().map_err(|e| host_message(&e)), |this, lib, cx| {
            if this.selection.as_ref().is_some_and(|id| lib.as_ref().is_ok_and(|l| !l.meetings.iter().any(|m| &m.id == id))) {
                this.close(cx);
            }
            this.library = Some(lib);
            if this.selection.is_some() && this.title_input.is_none() {
                this.fill_inputs(cx);
            }
        });
    }

    fn tick(&mut self, cx: &mut Context<Self>) {
        self.ticks = self.ticks.wrapping_add(1);
        if let Audio::Ready(player) = &self.audio {
            if player.playing() || player.ended() {
                cx.notify();
            }
        }
        let busy = self.busy();
        if self.ticks.is_multiple_of(8) && (busy || self.was_busy) {
            self.reload(cx);
            if self.was_busy && !busy && self.selection.is_some() {
                self.load_text(cx);
            }
        }
        self.was_busy = busy;
    }

    fn busy(&self) -> bool {
        matches!(&self.library, Some(Ok(l)) if l.regeneration.is_some() || l.importing.stage.is_some()) || self.importing.is_some()
    }

    fn meeting(&self) -> Option<Meeting> {
        let id = self.selection.as_ref()?;
        match &self.library {
            Some(Ok(l)) => l.meetings.iter().find(|m| &m.id == id).cloned(),
            _ => None,
        }
    }

    fn offset(&self) -> i32 {
        if self.now.is_some() {
            return 0;
        }
        use chrono::Offset;
        chrono::Local::now().offset().fix().local_minus_utc()
    }

    // Opening and closing.

    fn open(&mut self, id: String, cx: &mut Context<Self>) {
        self.selection = Some(id);
        self.page = Page::Summary;
        self.confirm_delete = false;
        self.regenerate_menu = false;
        self.error = None;
        self.audio = Audio::Idle;
        self.fill_inputs(cx);
        self.load_text(cx);
        cx.notify();
    }

    fn close(&mut self, cx: &mut Context<Self>) {
        self.selection = None;
        self.audio = Audio::Idle;
        self.title_input = None;
        self.speaker_inputs.clear();
        cx.notify();
    }

    /// The fields of the Suggestions card start with what the summary agent proposed, or the title the meeting has.
    fn fill_inputs(&mut self, cx: &mut Context<Self>) {
        let Some(m) = self.meeting() else { return };
        let suggestions = m.suggestions.clone().unwrap_or_default();
        let title = m.title.clone().or(suggestions.title.clone()).unwrap_or_default();
        self.title_input = Some(cx.new(|cx| {
            let mut i = TextInput::new("Title", cx);
            i.set_text(&title, cx);
            i
        }));
        self.speaker_inputs = suggestions
            .speakers
            .iter()
            .map(|(label, name)| {
                let name = name.clone();
                (label.clone(), cx.new(|cx| {
                    let mut i = TextInput::new("Name", cx);
                    i.set_text(&name, cx);
                    i
                }))
            })
            .collect();
    }

    fn load_text(&mut self, cx: &mut Context<Self>) {
        let (Some(id), page) = (self.selection.clone(), self.page) else { return };
        self.text = Text::Loading;
        let key = id.clone();
        self.on_host(
            cx,
            move |c| c.meeting_text(&key, page == Page::Summary).map_err(|e| host_message(&e)),
            move |this, result, _| {
                // A slow read for a meeting or page the person already left must not replace the newer one.
                if this.selection.as_deref() != Some(id.as_str()) || this.page != page {
                    return;
                }
                this.text = match result {
                    Ok(Some(t)) if !t.is_empty() => Text::Shown(transcript::markdown(&t)),
                    Ok(_) => Text::Missing,
                    Err(e) => Text::Failed(e),
                };
            },
        );
    }

    // Actions.

    fn choose_audio(&mut self, cx: &mut Context<Self>) {
        let hold = crate::ui::DialogHold::new();
        let picked = cx.prompt_for_paths(gpui::PathPromptOptions {
            files: true,
            directories: false,
            multiple: true,
            prompt: Some("Import".into()),
        });
        cx.spawn(async move |this, cx| {
            let result = picked.await;
            drop(hold);
            let _ = this.update(cx, |this, cx| match result {
                Ok(Ok(Some(paths))) => this.import(paths, cx),
                Ok(Err(e)) => {
                    this.error = Some(format!("Cannot open the file dialog: {e}"));
                    cx.notify();
                }
                _ => {}
            });
        })
        .detach();
    }

    /// Sends audio files to the host's import. The host checks type, size and length and answers with its own words.
    fn import(&mut self, paths: Vec<PathBuf>, cx: &mut Context<Self>) {
        if self.importing.is_some() {
            return;
        }
        let extensions = match &self.library {
            Some(Ok(l)) if !l.import_extensions.is_empty() => l.import_extensions.clone(),
            _ => vec!["m4a".into(), "mp3".into(), "wav".into()],
        };
        let files: Vec<PathBuf> = paths
            .into_iter()
            .filter(|p| p.file_name().is_some_and(|n| model::can_import(&n.to_string_lossy(), &extensions)))
            .collect();
        if files.is_empty() {
            self.error = Some(format!("Only {} files can be imported.", extensions.join(", ")));
            cx.notify();
            return;
        }
        self.error = None;
        self.importing = Some("Uploading".into());
        self.on_host(
            cx,
            move |client| {
                for path in files {
                    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
                    let bytes = ironpet_shell_core::chat::read_upload_file(&path)?;
                    client
                        .import_meeting_audio(&ironpet_shell_core::chat::new_client_id(), &name, &bytes, |_| {})
                        .map_err(|e| host_message(&e))?;
                }
                Ok::<(), String>(())
            },
            |this, result, cx| {
                this.importing = None;
                if let Err(e) = result {
                    this.error = Some(e);
                }
                this.reload(cx);
            },
        );
        cx.notify();
    }

    fn ask(&mut self, cx: &mut Context<Self>) {
        if let Some(m) = self.meeting() {
            let files = model::ask_files(&m);
            if !files.is_empty() {
                cx.emit(AskAbout(files));
            }
        }
    }

    fn regenerate(&mut self, full: bool, cx: &mut Context<Self>) {
        let Some(id) = self.selection.clone() else { return };
        self.regenerate_menu = false;
        self.error = None;
        self.on_host(
            cx,
            move |c| c.regenerate_meeting(&id, full).map_err(|e| host_message(&e)),
            |this, result, cx| {
                if let Err(e) = result {
                    this.error = Some(e);
                }
                this.reload(cx);
            },
        );
        cx.notify();
    }

    /// Opens the meeting's folder in the file manager when the server is on this computer. For a server elsewhere the main window says
    /// the folder is on the server.
    fn reveal(&mut self, cx: &mut Context<Self>) {
        let Some(m) = self.meeting() else { return };
        let folder = m.folder.clone();
        let same = self.state.read(cx).setup.as_ref().is_none_or(|s| s.same_computer());
        if same && !std::path::Path::new(&folder).is_dir() {
            self.error = Some("The meeting's folder is not on this computer.".into());
            cx.notify();
            return;
        }
        self.state.update(cx, |state, cx| state.open_server_path(&folder, false, cx));
    }

    fn delete(&mut self, cx: &mut Context<Self>) {
        let Some(id) = self.selection.clone() else { return };
        if !self.confirm_delete {
            self.confirm_delete = true;
            cx.notify();
            return;
        }
        self.confirm_delete = false;
        self.on_host(
            cx,
            move |c| c.delete_meeting(&id).map_err(|e| host_message(&e)),
            |this, result, cx| match result {
                Ok(()) => {
                    this.close(cx);
                    this.reload(cx);
                }
                Err(e) => this.error = Some(e),
            },
        );
        cx.notify();
    }

    fn suggest(&mut self, action: &'static str, body: serde_json::Value, cx: &mut Context<Self>) {
        let Some(id) = self.selection.clone() else { return };
        self.on_host(
            cx,
            move |c| c.meeting_suggestion(&id, action, body).map_err(|e| host_message(&e)),
            |this, result, cx| {
                match result {
                    Ok(()) => this.error = None,
                    Err(e) => this.error = Some(e),
                }
                this.title_input = None;
                this.reload(cx);
                this.load_text(cx);
            },
        );
    }

    /// Reads the audio, decodes it, and starts playing. A second press pauses and resumes.
    fn toggle_audio(&mut self, cx: &mut Context<Self>) {
        match &self.audio {
            Audio::Ready(player) => {
                player.toggle();
                cx.notify();
            }
            Audio::Loading => {}
            _ => {
                let Some(id) = self.selection.clone() else { return };
                self.audio = Audio::Loading;
                let task = {
                    let Some(setup) = self.state.read(cx).setup.clone() else { return };
                    cx.background_spawn(async move {
                        let bytes = setup.client.meeting_audio(&id).map_err(|e| host_message(&e))?;
                        meeting_audio::decode(bytes)
                    })
                };
                cx.spawn(async move |this, cx| {
                    let decoded = task.await;
                    let _ = this.update(cx, |this, cx| {
                        if !matches!(this.audio, Audio::Loading) {
                            return;
                        }
                        this.audio = match decoded.and_then(Player::new) {
                            Ok(player) => {
                                player.toggle();
                                Audio::Ready(player)
                            }
                            Err(e) => Audio::Failed(e),
                        };
                        cx.notify();
                    });
                })
                .detach();
                cx.notify();
            }
        }
    }
}

fn small_button(id: &'static str, label: &'static str) -> gpui::Stateful<gpui::Div> {
    div()
        .id(id)
        .debug_selector(move || id.to_string())
        .h(px(20.0))
        .px_2()
        .flex()
        .items_center()
        .gap_1p5()
        .rounded_md()
        .bg(crate::ui::quiet_fill())
        .text_size(crate::ui::tpx(11.0))
        .cursor_pointer()
        .child(label)
}

fn icon_button(id: &'static str, icon: &'static str) -> gpui::Stateful<gpui::Div> {
    let p = ui::palette();
    div()
        .id(id)
        .debug_selector(move || id.to_string())
        .size(px(22.0))
        .flex()
        .items_center()
        .justify_center()
        .rounded_md()
        .cursor_pointer()
        .hover(|s| s.bg(gpui::rgba((p.field_hover << 8) | 0x88)))
        .child(gpui::svg().path(icon).size(px(13.0)).text_color(rgb(p.muted)))
}

fn device_label(m: &Meeting) -> Option<gpui::Div> {
    let p = ui::palette();
    m.device.as_ref().map(|d| {
        div()
            .flex()
            .items_center()
            .gap_1()
            .text_size(crate::ui::tpx(10.0))
            .text_color(rgb(p.muted))
            .child(gpui::svg().path(model::device_icon(&d.symbol)).size(px(10.0)).text_color(rgb(p.muted)))
            .child(SharedString::from(d.name.clone()))
    })
}

impl gpui::Render for TranscriptsView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let offset = self.offset();
        let body = if self.selection.is_some() && self.meeting().is_some() {
            self.render_detail(window, offset, cx).into_any_element()
        } else {
            self.render_list(offset, cx).into_any_element()
        };
        div()
            .id("transcripts")
            .track_focus(&self.focus)
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, _, cx| {
                // Esc closes the Regenerate menu, then goes back to the list, as the Mac's `.cancelAction`.
                if ui::is_escape(event) && this.selection.is_some() {
                    if std::mem::take(&mut this.regenerate_menu) {
                        cx.notify();
                    } else {
                        this.close(cx);
                    }
                    cx.stop_propagation();
                }
            }))
            .size_full()
            .flex()
            .flex_col()
            .text_color(rgb(p.text))
            .on_drop(cx.listener(|this, paths: &gpui::ExternalPaths, _, cx| this.import(paths.paths().to_vec(), cx)))
            .relative()
            .child(body)
            .children(self.error.clone().map(|e| div().absolute().bottom_0().left_0().w_full().px_4().py_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(SharedString::from(e))))
    }
}

impl TranscriptsView {
    fn render_list(&mut self, offset: i32, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let query = self.search.read(cx).text().to_string();
        let progress = match &self.library {
            Some(Ok(l)) => l.regeneration.as_ref().map(|r| r.label.clone()).or(l.importing.stage.clone()),
            _ => None,
        }
        .or_else(|| self.importing.clone());
        let busy_import = self.importing.is_some() || matches!(&self.library, Some(Ok(l)) if l.importing.stage.is_some() || l.regeneration.is_some());
        let header = ui::view_header("Transcripts")
            .child(div().flex_1())
            .children(progress.map(|label| div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(SharedString::from(label))))
            .child(
                small_button("import", "Import")
                    .when(busy_import, |b| b.opacity(0.4))
                    .child(gpui::svg().path("icons/import.svg").size(px(11.0)).text_color(rgb(p.text)))
                    .on_click(cx.listener(|this, _, _, cx| {
                        if this.importing.is_none() {
                            this.choose_audio(cx);
                        }
                    })),
            )
            .child(ui::search_box(self.search.clone()));
        let mut list = div().id("meeting-list").flex_1().min_h_0().overflow_y_scroll().px(ui::gutter(16.0)).pt(ui::under_header(12.0)).pb_3().flex().flex_col().gap_2();
        let pet = self.state.read(cx).chrome.pet_name.clone();
        match &self.library {
            None => list = list.child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child("Loading")),
            Some(Err(e)) => list = list.child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.bad)).child(SharedString::from(e.clone()))),
            Some(Ok(l)) if l.meetings.is_empty() => {
                list = list.child(
                    div()
                        .flex_1()
                        .flex()
                        .flex_col()
                        .items_center()
                        .justify_center()
                        .gap_1()
                        .child(gpui::svg().path("icons/transcripts.svg").size(px(24.0)).text_color(rgb(p.muted)))
                        .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child("No meetings yet"))
                        .child(
                            div()
                                .max_w(px(380.0))
                                .text_size(crate::ui::tpx(11.0))
                                .text_color(rgb(p.muted))
                                .text_center()
                                .whitespace_normal()
                                .child(SharedString::from(format!(
                                    "Start one from {pet}'s right-click menu, or press Import or drop an m4a, mp3 or wav file here. Its transcript and summary show up here."
                                ))),
                        ),
                );
            }
            Some(Ok(l)) => {
                let shown = model::filter(&l.meetings, &query, offset);
                if shown.is_empty() {
                    list = list.child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child("No matches"));
                }
                for (ix, m) in shown.into_iter().enumerate() {
                    let id = m.id.clone();
                    let progress = l.regeneration.as_ref().filter(|r| r.id == m.id).map(|r| r.label.clone());
                    list = list.child(
                        div()
                            .id(("meeting", ix))
                            .flex_none()
                            .flex()
                            .gap_3()
                            .px_3()
                            .py_2()
                            .rounded(px(8.0))
                            .bg(ui::card_fill())
                            .cursor_pointer()
                            .child(
                                div().pt_0p5().child(
                                    gpui::svg()
                                        .path(if m.active { "icons/circle.svg" } else { "icons/transcripts.svg" })
                                        .size(px(14.0))
                                        .flex_none()
                                        .text_color(rgb(if m.active { p.bad } else { p.muted })),
                                ),
                            )
                            .child(
                                div()
                                    .flex_1()
                                    .min_w_0()
                                    .flex()
                                    .flex_col()
                                    .gap_0p5()
                                    .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::BOLD).child(SharedString::from(model::heading(m, offset))))
                                    .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).whitespace_normal().child(SharedString::from(model::description(m))))
                                    .children(progress.map(|label| div().text_size(crate::ui::tpx(10.0)).text_color(rgb(p.muted)).child(SharedString::from(label))))
                                    .children(device_label(m)),
                            )
                            .on_click(cx.listener(move |this, _, _, cx| this.open(id.clone(), cx))),
                    );
                }
            }
        }
        div().size_full().relative().flex().flex_col().child(list).child(ui::pinned(header)).into_any_element()
    }

    fn render_detail(&mut self, window: &mut Window, offset: i32, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let Some(m) = self.meeting() else { return div().into_any_element() };
        let pet = self.state.read(cx).chrome.pet_name.clone();
        let heading = model::heading(&m, offset);
        let regenerating = matches!(&self.library, Some(Ok(l)) if l.regeneration.as_ref().is_some_and(|r| r.id == m.id));
        let failure = match &self.library {
            Some(Ok(l)) => l.errors.get(&m.id).cloned(),
            _ => None,
        };
        // The switch, then Ask, Regenerate, Reveal and Trash.
        let switch = {
            let mut row = div().flex().rounded_md().bg(crate::ui::field_fill()).p(px(1.0));
            for (i, page) in [Page::Summary, Page::Transcript].into_iter().enumerate() {
                let on = self.page == page;
                row = row.child(
                    div()
                        .id(("page", i))
                        .h(px(18.0))
                        .px_2()
                        .flex()
                        .items_center()
                        .rounded(px(5.0))
                        .text_size(crate::ui::tpx(11.0))
                        .font_weight(if on { gpui::FontWeight::SEMIBOLD } else { gpui::FontWeight::NORMAL })
                        .when(on, |d| d.bg(crate::ui::field_hover_fill()))
                        .cursor_pointer()
                        .child(page.title())
                        .on_click(cx.listener(move |this, _, _, cx| {
                            if this.page != page {
                                this.page = page;
                                this.load_text(cx);
                                cx.notify();
                            }
                        })),
                );
            }
            row
        };
        let regen_reason = m.regenerate_blocked.clone();
        let summary_reason = m.summary_blocked.clone();
        let can_regen = regen_reason.is_none();
        let can_delete = m.can_delete;
        let actions: Vec<gpui::AnyElement> = vec![
            small_button("ask", "")
                .when(!m.can_ask, |b| b.opacity(0.4))
                .child(gpui::svg().path("icons/sparkle.svg").size(px(11.0)).text_color(rgb(p.text)))
                .child(SharedString::from(format!("Ask {pet}")))
                .on_click(cx.listener(|this, _, _, cx| this.ask(cx)))
                .into_any_element(),
            div()
                .flex()
                .items_center()
                .child(
                    icon_button("regenerate", "icons/refresh.svg").when(!can_regen, |b| b.opacity(0.4)).on_click(cx.listener(move |this, _, _, cx| {
                        if can_regen {
                            this.regenerate(true, cx);
                        }
                    })),
                )
                .child(
                    icon_button("regenerate-menu", "icons/chevron-down.svg").when(!can_regen, |b| b.opacity(0.4)).on_click(cx.listener(move |this, _, _, cx| {
                        if can_regen {
                            this.regenerate_menu = !this.regenerate_menu;
                            cx.notify();
                        }
                    })),
                )
                .into_any_element(),
            icon_button("reveal", "icons/folder.svg").on_click(cx.listener(|this, _, _, cx| this.reveal(cx))).into_any_element(),
            icon_button("delete", "icons/trash.svg")
                .when(!can_delete, |b| b.opacity(0.4))
                .when(self.confirm_delete, |b| b.w_auto().px_2().bg(gpui::rgba((p.bad << 8) | 0x33)))
                .when(self.confirm_delete, |b| b.child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child("Press again to move to the Trash")))
                .on_click(cx.listener(move |this, _, _, cx| {
                    if can_delete {
                        this.delete(cx);
                    }
                }))
                .into_any_element(),
        ];
        let back = ui::detail_header("Transcripts", cx.listener(|this, _, _, cx| this.close(cx)), actions);
        let menu = self.regenerate_menu.then(|| {
            div()
                .flex()
                .justify_end()
                .gap_2()
                .child(small_button("regen-full", "Transcript and summary").on_click(cx.listener(|this, _, _, cx| this.regenerate(true, cx))))
                .child(
                    small_button("regen-summary", "Summary only")
                        .when(summary_reason.is_some() || !m.has_transcript, |b| b.opacity(0.4))
                        .on_click(cx.listener(move |this, _, _, cx| {
                            if summary_reason.is_none() && m.has_transcript {
                                this.regenerate(false, cx);
                            }
                        })),
                )
        });
        let header_card = div()
            .p_3()
            .rounded(px(10.0))
            .bg(ui::card_fill())
            .flex()
            .flex_col()
            .gap_2()
            .child(div().text_size(crate::ui::tpx(20.0)).font_weight(gpui::FontWeight::BOLD).child(SharedString::from(heading)))
            .when(m.title.is_some(), |c| c.child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(SharedString::from(model::date_label(&m.date, offset)))))
            .children(device_label(&m))
            .children(m.r#ref.clone().map(|r| {
                div()
                    .flex()
                    .child(
                        div()
                            .px_1p5()
                            .h(px(18.0))
                            .flex()
                            .items_center()
                            .rounded_md()
                            .bg(crate::ui::field_fill())
                            .font_family(crate::chat_view::MONO)
                            .text_size(crate::ui::tpx(11.0))
                            .child(SharedString::from(r)),
                    )
            }))
            .child(div().flex().child(switch))
            .children(menu)
            .children(regen_reason.filter(|_| !can_regen).map(|r| div().text_size(crate::ui::tpx(10.0)).text_color(rgb(p.muted)).child(SharedString::from(r))));

        let audio = self.audio_card(&m, cx);
        let suggestions = self.suggestions_card(&m, cx);
        let text_card = {
            let title = self.page.title();
            let content = match &self.text {
                Text::Loading => div().text_size(crate::ui::tpx(13.0)).text_color(rgb(p.muted)).child("Loading").into_any_element(),
                Text::Missing => div().text_size(crate::ui::tpx(13.0)).text_color(rgb(p.muted)).child(SharedString::from(format!("No {} for this meeting.", title.to_lowercase()))).into_any_element(),
                Text::Failed(e) => div().text_size(crate::ui::tpx(13.0)).text_color(rgb(p.bad)).child(SharedString::from(e.clone())).into_any_element(),
                Text::Shown(blocks) => crate::chat_view::blocks_view_sized(blocks, window, &format!("transcript-{}", self.selection.as_deref().unwrap_or("")), crate::chat_view::Look { base: 13.0, headings: crate::chat_view::Headings::FirstLevel(16.0) }).into_any_element(),
            };
            div()
                .flex()
                .flex_col()
                .gap_1()
                .child(group_label(title))
                .child(div().p_3().rounded(px(10.0)).bg(ui::card_fill()).child(content))
        };
        let status = regenerating.then(|| {
            let label = match &self.library {
                Some(Ok(l)) => l.regeneration.as_ref().map(|r| r.label.clone()).unwrap_or_default(),
                _ => String::new(),
            };
            div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(SharedString::from(label))
        });
        div()
            .size_full()
            .relative()
            .flex()
            .flex_col()
            .child(
                div()
                    .id("meeting-detail")
                    .flex_1()
                    .min_h_0()
                    .overflow_y_scroll()
                    .px(ui::gutter(16.0))
                    .pt(ui::under_header(12.0))
                    .pb_3()
                    .flex()
                    .flex_col()
                    .gap_3()
                    .child(header_card)
                    .children(status)
                    .children(failure.map(|f| div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(SharedString::from(f))))
                    .children(audio)
                    .children(suggestions)
                    .child(text_card),
            )
            .child(ui::pinned(back))
            .into_any_element()
    }

    /// The player, or the notice that stands in for it.
    fn audio_card(&mut self, m: &Meeting, cx: &mut Context<Self>) -> Option<gpui::Div> {
        let p = ui::palette();
        if let Some(notice) = model::audio_notice(&m.audio) {
            let icon = if m.audio.state == "removed" { "icons/clock.svg" } else { m.device.as_ref().map_or("icons/desktop.svg", |d| model::device_icon(&d.symbol)) };
            return Some(
                div()
                    .p_3()
                    .rounded(px(10.0))
                    .bg(ui::card_fill())
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(gpui::svg().path(icon).size(px(13.0)).text_color(rgb(p.muted)))
                    .child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(SharedString::from(notice))),
            );
        }
        if m.audio.state != "ready" {
            return None;
        }
        let (playing, position, duration, loading) = match &self.audio {
            Audio::Ready(pl) => (pl.playing(), pl.position(), pl.duration(), false),
            Audio::Loading => (false, 0.0, 0.0, true),
            _ => (false, 0.0, 0.0, false),
        };
        let failed = if let Audio::Failed(e) = &self.audio { Some(e.clone()) } else { None };
        const SEGMENTS: usize = 48;
        let filled = if duration > 0.0 { ((position / duration) * SEGMENTS as f64) as usize } else { 0 };
        let fraction = if duration > 0.0 { (position / duration).clamp(0.0, 1.0) as f32 } else { 0.0 };
        let mut bar = div().relative().flex_1().h(px(14.0)).flex().items_center().gap(px(1.0));
        for i in 0..SEGMENTS {
            bar = bar.child(
                div()
                    .id(("seek", i))
                    .flex_1()
                    .h_full()
                    .flex()
                    .items_center()
                    .cursor_pointer()
                    .child(div().w_full().h(px(3.0)).rounded_full().bg(if i < filled { rgb(p.accent) } else { gpui::rgba((p.muted << 8) | 0x55) }))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        if let Audio::Ready(pl) = &this.audio {
                            pl.seek(i as f64 / SEGMENTS as f64);
                            cx.notify();
                        }
                    })),
            );
        }
        // The knob sits at the playing position over the track, as the Mac's slider does.
        let bar = bar.child(
            div()
                .absolute()
                .top(px(2.0))
                .left(gpui::relative(fraction))
                .ml(px(-5.0 * fraction - 5.0 * (1.0 - fraction)))
                .size(px(10.0))
                .rounded_full()
                .bg(rgb(p.muted)),
        );
        Some(
            div()
                .p_3()
                .rounded(px(10.0))
                .bg(ui::card_fill())
                .flex()
                .flex_col()
                .gap_1()
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .child(
                            div()
                                .id("audio-toggle")
                                .w(px(30.0))
                                .h(px(20.0))
                                .flex_none()
                                .flex()
                                .items_center()
                                .justify_center()
                                .rounded_full()
                                .bg(gpui::rgba((p.muted << 8) | 0x99))
                                .cursor_pointer()
                                .child(if loading {
                                    div().text_size(crate::ui::tpx(10.0)).child("...").into_any_element()
                                } else {
                                    gpui::svg().path(if playing { "icons/pause.svg" } else { "icons/play.svg" }).size(px(12.0)).text_color(gpui::white()).into_any_element()
                                })
                                .on_click(cx.listener(|this, _, _, cx| this.toggle_audio(cx))),
                        )
                        .child(bar)
                        .child(
                            div()
                                .text_size(crate::ui::tpx(10.0))
                                .text_color(rgb(p.muted))
                                .font_family(crate::chat_view::MONO)
                                .child(SharedString::from(format!("{} / {}", model::clock(position), model::clock(duration)))),
                        ),
                )
                .children(failed.map(|e| div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(SharedString::from(e)))),
        )
    }

    /// The title and speaker names the summary agent proposed, each a field the person can correct.
    fn suggestions_card(&mut self, m: &Meeting, cx: &mut Context<Self>) -> Option<gpui::Div> {
        let p = ui::palette();
        if !m.room || (m.suggestions.is_none() && m.title.is_none()) {
            return None;
        }
        let title_input = self.title_input.clone()?;
        let title_set = m.title.is_some();
        let mut card = div().p_3().rounded(px(10.0)).bg(ui::card_fill()).flex().flex_col().gap_2().child(
            div()
                .flex()
                .items_center()
                .gap_2()
                .child(div().flex_1().flex().child(ui::framed(title_input.clone())))
                .child(
                    small_button("accept-title", if title_set { "Save" } else { "Use" }).on_click(cx.listener(move |this, _, _, cx| {
                        let text = title_input.read(cx).text().trim().to_string();
                        if !text.is_empty() {
                            this.suggest("title", serde_json::json!({ "title": text }), cx);
                        }
                    })),
                ),
        );
        for (i, (label, input)) in self.speaker_inputs.clone().into_iter().enumerate() {
            let key = label.clone();
            let field = input.clone();
            card = card.child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(div().w(px(80.0)).text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(SharedString::from(label)))
                    .child(div().flex_1().flex().child(ui::framed(input)))
                    .child(
                        small_button("accept-speaker", "Use").id(("accept-speaker", i)).on_click(cx.listener(move |this, _, _, cx| {
                            let name = field.read(cx).text().trim().to_string();
                            if !name.is_empty() {
                                this.suggest("speaker", serde_json::json!({ "label": key, "name": name }), cx);
                            }
                        })),
                    ),
            );
        }
        card = card.child(
            div()
                .flex()
                .justify_end()
                .child(small_button("dismiss-suggestions", "Dismiss").on_click(cx.listener(|this, _, _, cx| this.suggest("suggestions/dismiss", serde_json::json!({}), cx)))),
        );
        Some(div().flex().flex_col().gap_1().child(group_label("Suggestions")).child(card))
    }
}

fn group_label(text: &str) -> gpui::Div {
    ui::group_title(text)
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc::channel;

    use gpui::TestAppContext;
    use ironpet_shell_core::transcripts::Library;

    use super::*;

    #[gpui::test]
    fn an_open_transcript_has_its_back_arrow_and_actions_in_the_title_bar_and_esc_goes_back(cx: &mut TestAppContext) {
        let (tx, _rx) = channel();
        let state = cx.new(|_| AppState::new(tx));
        let meeting: Meeting = serde_json::from_str(r#"{"id":"m1","date":"2026-12-14T09:00:00Z","title":"Planning","has_summary":true,"has_transcript":true,"can_ask":true,"can_delete":true}"#).unwrap();
        let (view, vcx) = cx.add_window_view(|_, cx| {
            let mut view = TranscriptsView::new(state.clone(), cx);
            view.library = Some(Ok(Library { meetings: vec![meeting], ..Library::default() }));
            view.selection = Some("m1".into());
            view.text = Text::Missing;
            view
        });
        crate::ui::set_content_width(1000.0);
        vcx.simulate_resize(gpui::size(px(1000.0), px(700.0)));
        vcx.run_until_parked();
        ui::assert_detail_header(vcx, &["ask", "delete"]);
        let focus = view.read_with(vcx, |view, _| view.focus.clone());
        vcx.update(|window, cx| window.focus(&focus, cx));
        vcx.simulate_keystrokes("escape");
        assert!(view.read_with(vcx, |view, _| view.selection.is_none()), "Esc went back to the list");
        crate::ui::set_content_width(0.0);
    }
}
