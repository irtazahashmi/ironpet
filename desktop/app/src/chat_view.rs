//! The chat window: a header with the pet and its name, the transcript, tool calls folded into one row, approval cards, a status
//! line and the composer with a send button. The Mac chat is the reference.

use std::collections::HashSet;

use gpui::{
    div, prelude::*, px, rgb, Context, Entity, EventEmitter, FocusHandle, Focusable, Font,
    FontWeight, Hsla, KeyDownEvent, PathPromptOptions, ScrollHandle, SharedString, StyledText,
    TextRun, Window,
};
use ironpet_shell_core::chat::{Attachments, Chip, FileState};
use ironpet_shell_core::chat_options::{answer_is_for, OptionsModel, PetOptions};
use ironpet_shell_core::client::{host_message, Client};
use ironpet_shell_core::models::Approval;
use ironpet_shell_core::transcript::{self, Block, Row, Span, Style, ToolStatus};

use crate::state::AppState;
use crate::text_input::{InputEvent, TextInput};
use crate::ui;

/// The "Settings" link in the chat's options popover was pressed. The main window shows Settings.
pub struct OpenSettings;

mod voice;

#[cfg(target_os = "macos")]
pub(crate) const MONO: &str = "Menlo";
#[cfg(windows)]
pub(crate) const MONO: &str = "Consolas";
#[cfg(not(any(target_os = "macos", windows)))]
pub(crate) const MONO: &str = "monospace";

/// Text in runs: plain, bold, italic and code, laid out and wrapped as one piece.
pub(crate) fn styled(spans: &[Span], base: &Font, colour: Hsla, force_bold: bool) -> StyledText {
    let p = ui::palette();
    let mut text = String::new();
    let mut runs = Vec::new();
    for span in spans {
        if span.text.is_empty() {
            continue;
        }
        let mut font = base.clone();
        let mut background = None;
        let mut link = false;
        match span.style {
            Style::Plain => {}
            Style::Bold => font.weight = FontWeight::BOLD,
            Style::Italic => font.style = gpui::FontStyle::Italic,
            Style::Link => link = true,
            Style::Code => {
                font.family = MONO.into();
                background = Some(Hsla::from(rgb(p.field_bg)));
            }
        }
        if force_bold {
            font.weight = FontWeight::BOLD;
        }
        text.push_str(&span.text);
        runs.push(TextRun {
            len: span.text.len(),
            font,
            color: if link { Hsla::from(rgb(p.accent)) } else { colour },
            background_color: background,
            underline: None,
            strikethrough: None,
        });
    }
    StyledText::new(text).with_runs(runs)
}

fn time_label(time: Option<String>) -> Option<gpui::Div> {
    time.map(|t| {
        div()
            .text_size(px(10.0))
            .text_color(rgb(ui::palette().muted))
            .child(SharedString::from(t))
    })
}

pub(crate) fn blocks_view(blocks: &[Block], window: &Window) -> gpui::Div {
    blocks_view_sized(blocks, window, 16.0)
}

/// The blocks with a heading size of the caller's choosing: the Timeline's section names are as small as its text.
pub(crate) fn blocks_view_sized(blocks: &[Block], window: &Window, heading_px: f32) -> gpui::Div {
    let p = ui::palette();
    let base = window.text_style().font();
    let colour = Hsla::from(rgb(p.text));
    let mut col = div().flex().flex_col().gap_1p5().min_w_0();
    for block in blocks {
        col = match block {
            Block::Paragraph(spans) => col.child(
                div().text_size(px(13.0)).whitespace_normal().child(styled(spans, &base, colour, false)),
            ),
            Block::Heading(spans) => col.child(
                div().text_size(px(heading_px)).whitespace_normal().child(styled(spans, &base, colour, true)),
            ),
            Block::Bullet(spans) => {
                let mut with_dot = vec![Span { text: "\u{2022} ".into(), style: Style::Plain }];
                with_dot.extend(spans.iter().cloned());
                col.child(div().text_size(px(13.0)).pl_2().whitespace_normal().child(styled(&with_dot, &base, colour, false)))
            }
            Block::Code(code) => {
                let spans = [Span { text: code.clone(), style: Style::Plain }];
                let mut mono = base.clone();
                mono.family = MONO.into();
                col.child(
                    div()
                        .px_2()
                        .py_1p5()
                        .rounded_md()
                        .bg(rgb(p.field_bg))
                        .text_xs()
                        .whitespace_normal()
                        .child(styled(&spans, &mono, colour, false)),
                )
            }
        };
    }
    col
}

pub struct ChatView {
    state: Entity<AppState>,
    input: Entity<TextInput>,
    scroll: ScrollHandle,
    last_len: usize,
    /// The tool rows that are open, by the id of their first call.
    open_tools: HashSet<String>,
    /// Seconds east of UTC for the clock under each message. The previews fix it so a capture is the same on every run.
    offset_secs: Option<i32>,
    /// The files attached to the message being written.
    attachments: Attachments,
    /// Why the last attach or send of files did not go, under the chips.
    attach_error: Option<String>,
    /// The options popover, while it is open.
    popover: Option<OptionsModel>,
    /// The microphone, the spoken replies and their sockets.
    voice: voice::VoiceState,
    /// The pet whose draft and files the composer holds. A change of the selected pet saves them in that pet's slot and loads the other's.
    shown: Option<String>,
}

impl EventEmitter<OpenSettings> for ChatView {}

impl ChatView {
    pub fn new(state: Entity<AppState>, window: &mut Window, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |this, _, cx| {
            this.sync_pet(cx);
            this.voice_chat_changed(cx);
            this.take_voice_presses(cx);
            cx.notify();
        })
        .detach();
        let input = cx.new(|cx| TextInput::new("Ask Ghost...", cx));
        window.focus(&input.read(cx).focus_handle(cx), cx);
        cx.subscribe(&input, |this, _, event: &InputEvent, cx| match event {
            InputEvent::Submit => this.submit(cx),
        })
        .detach();
        cx.observe(&input, |_, _, cx| cx.notify()).detach();
        let mut view = Self {
            state,
            input,
            scroll: ScrollHandle::new(),
            last_len: 0,
            open_tools: HashSet::new(),
            offset_secs: None,
            attachments: Attachments::new(),
            attach_error: None,
            popover: None,
            voice: voice::VoiceState::new(),
            shown: None,
        };
        view.sync_pet(cx);
        view.load_voice_settings(cx);
        view.take_voice_presses(cx);
        view
    }

    /// Keeps each pet's half-written message and files with that pet: the selected pet changed, so the composer's draft goes to the
    /// pet it was for and the new pet's own comes back.
    fn sync_pet(&mut self, cx: &mut Context<Self>) {
        let now = self.state.read(cx).pets.selected().map(str::to_string);
        if now == self.shown {
            return;
        }
        let before = std::mem::replace(&mut self.shown, now.clone());
        // The popover is for the pet that was on screen.
        self.popover = None;
        let (Some(before), Some(now)) = (before, now) else {
            // The first pet is known: the composer's text was for it.
            return;
        };
        let draft = self.input.read(cx).text().to_string();
        let files = std::mem::take(&mut self.attachments);
        self.attach_error = None;
        let incoming = self.state.update(cx, |state, _| {
            let key = state.pets.routing().key(Some(&before));
            let slot = state.pets.slot(&key);
            slot.draft = draft;
            slot.attachments = files;
            let key = state.pets.routing().key(Some(&now));
            let slot = state.pets.slot(&key);
            (std::mem::take(&mut slot.draft), std::mem::take(&mut slot.attachments))
        });
        self.input.update(cx, |input, cx| input.restore(&incoming.0, cx));
        self.attachments = incoming.1;
    }

    /// A view with two files attached and a third uploading, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_attachments(&mut self, cx: &mut Context<Self>) {
        self.input
            .update(cx, |input, cx| input.set_text("Can you read these before the review?", cx));
        for (name, size, done) in [
            ("design-notes.pdf", 245_760, true),
            ("checkout-flow.png", 1_258_291, true),
            ("server-2026-12-12.log", 4_404_019, false),
        ] {
            if let Ok(key) = self.attachments.begin(name, size) {
                if done {
                    self.attachments.finished(key, Ok(format!("up-{key}")));
                }
            }
        }
    }

    /// A recording in progress (`true`) or a host that has no voice, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_voice(&mut self, recording: bool) {
        if recording {
            self.voice.preview_recording();
        } else {
            self.voice.preview_unavailable();
        }
    }

    /// The options popover open with these options, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_popover(&mut self, options: ironpet_shell_core::chat_options::ChatOptions) {
        self.popover = Some(OptionsModel::with_options(options));
    }

    /// Runs a call against the host off the UI thread. A view without a host does nothing.
    fn on_host<T: Send + 'static>(
        &mut self,
        cx: &mut Context<Self>,
        work: impl FnOnce(&Client) -> T + Send + 'static,
        done: impl FnOnce(&mut Self, T, &mut Context<Self>) + 'static,
    ) {
        let Some(setup) = self.state.read(cx).setup.clone() else {
            return;
        };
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

    /// The attach button: the system's file dialog, then one chip and one upload for each file.
    fn pick_files(&mut self, cx: &mut Context<Self>) {
        let picked = cx.prompt_for_paths(PathPromptOptions {
            files: true,
            directories: false,
            multiple: true,
            prompt: Some("Attach".into()),
        });
        cx.spawn(async move |this, cx| {
            let result = picked.await;
            let _ = this.update(cx, |this, cx| {
                match result {
                    Ok(Ok(Some(paths))) => {
                        for path in paths {
                            this.add_file(path, cx);
                        }
                    }
                    Ok(Err(e)) => this.attach_error = Some(format!("Cannot open the file dialog: {e}")),
                    _ => {}
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// Adds a chip and an upload for each file, as the attach button does.
    pub fn attach_paths(&mut self, paths: Vec<std::path::PathBuf>, cx: &mut Context<Self>) {
        for path in paths {
            self.add_file(path, cx);
        }
        cx.notify();
    }

    /// Adds a chip for the file and uploads it. The host keeps it until the message that names it is sent.
    fn add_file(&mut self, path: std::path::PathBuf, cx: &mut Context<Self>) {
        let name = path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| "file".into());
        let size = match std::fs::metadata(&path) {
            Ok(meta) if meta.is_file() => meta.len(),
            Ok(_) => {
                self.attach_error = Some(format!("{name} is not a file."));
                return;
            }
            Err(e) => {
                self.attach_error = Some(format!("Cannot read {name}: {e}"));
                return;
            }
        };
        let key = match self.attachments.begin(&name, size) {
            Ok(key) => key,
            Err(e) => {
                self.attach_error = Some(e);
                return;
            }
        };
        self.attach_error = None;
        // The pet whose composer holds the chip. The upload may end after the person moved to another pet.
        let owner = self.shown.clone();
        self.on_host(
            cx,
            move |client| {
                let bytes = std::fs::read(&path).map_err(|e| format!("cannot read the file: {e}"))?;
                client.upload(&name, &bytes).map_err(|e| host_message(&e))
            },
            move |this, result, cx| {
                if this.shown == owner {
                    this.attachments.finished(key, result);
                } else if let Some(owner) = owner {
                    this.state.update(cx, |state, _| {
                        let slot_key = state.pets.routing().key(Some(&owner));
                        state.pets.slot(&slot_key).attachments.finished(key, result);
                    });
                }
            },
        );
    }

    fn toggle_popover(&mut self, cx: &mut Context<Self>) {
        if self.popover.take().is_some() {
            return;
        }
        self.popover = Some(OptionsModel::new());
        let asked = self.shown.clone();
        let agent = asked.clone();
        self.on_host(
            cx,
            move |client| {
                let mut model = OptionsModel::new();
                model.load(&PetOptions { client, agent });
                model
            },
            move |this, model, _| {
                if this.popover.is_some() && answer_is_for(&asked, &this.shown) {
                    this.popover = Some(model);
                }
            },
        );
    }

    fn choose_option(&mut self, change: ironpet_shell_core::chat_options::Change, cx: &mut Context<Self>) {
        let Some(mut model) = self.popover.clone() else { return };
        let asked = self.shown.clone();
        let agent = asked.clone();
        self.on_host(
            cx,
            move |client| {
                model.choose(&PetOptions { client, agent }, &change);
                model
            },
            move |this, model, _| {
                if this.popover.is_some() && answer_is_for(&asked, &this.shown) {
                    this.popover = Some(model);
                }
            },
        );
    }

    /// A view with a fixed time zone and some tool rows open, for previews.
    #[cfg(feature = "previews")]
    pub fn for_preview(
        state: Entity<AppState>,
        window: &mut Window,
        open_tools: &[&str],
        cx: &mut Context<Self>,
    ) -> Self {
        let mut view = Self::new(state, window, cx);
        view.offset_secs = Some(0);
        view.open_tools = open_tools.iter().map(|s| s.to_string()).collect();
        view
    }

    fn offset(&self) -> i32 {
        self.offset_secs.unwrap_or_else(|| {
            use chrono::Offset;
            chrono::Local::now().offset().fix().local_minus_utc()
        })
    }

    fn submit(&mut self, cx: &mut Context<Self>) {
        if let Err(e) = self.attachments.can_send() {
            self.attach_error = Some(e);
            cx.notify();
            return;
        }
        let text = self.input.update(cx, |input, cx| input.take_text(cx));
        let files = self.attachments.ready();
        let sent = self.state.update(cx, |state, cx| state.send(&text, files, cx));
        if sent {
            self.voice_sent(&text, cx);
            self.attachments.take();
            self.attach_error = None;
        } else {
            // A refused send keeps what the person typed.
            self.input.update(cx, |input, cx| input.restore(&text, cx));
        }
        cx.notify();
    }

    /// Escape stops the running turn. Everything else a field needs goes through `TextInput`.
    fn key_down(&mut self, event: &KeyDownEvent, _window: &mut Window, cx: &mut Context<Self>) {
        if event.keystroke.key == "escape" {
            if self.voice.in_conversation() {
                self.end_conversation(cx);
            } else if self.voice.dictation_busy() {
                self.cancel_dictation(cx);
            } else {
                self.state.read(cx).stop();
            }
        }
    }

    /// The pet's icon in a circle, as the Mac draws it in the header and beside each reply.
    fn avatar(&self, _cx: &Context<Self>, size: f32) -> gpui::Div {
        let p = ui::palette();
        div()
            .flex_none()
            .size(px(size))
            .flex()
            .items_center()
            .justify_center()
            .rounded_full()
            .bg(gpui::rgba(if ui::mode() == ironpet_shell_core::theme::Mode::Light { 0x00000018 } else { 0xffffff26 }))
            .child(
                gpui::svg()
                    .path("icons/paw.svg")
                    .size(px(size * 0.55))
                    .text_color(rgb(p.text)),
            )
    }

    fn tool_row(&self, ix: usize, id: &str, summary: &str, status: ToolStatus, lines: &[String], cx: &mut Context<Self>) -> gpui::Div {
        let p = ui::palette();
        let open = self.open_tools.contains(id);
        let (glyph, colour) = match status {
            ToolStatus::Done => ("\u{2713}", p.muted),
            ToolStatus::Failed => ("", 0xf0932b),
            ToolStatus::Running => ("\u{2026}", p.muted),
        };
        let toggle_id = id.to_string();
        let filled = glyph.is_empty();
        let mut col = div().flex().flex_col().gap_1().pl(px(32.0)).child(
            div()
                .id(("tools", ix))
                .flex()
                .items_center()
                .gap_2()
                .cursor_pointer()
                .text_size(px(11.0))
                .text_color(rgb(p.muted))
                .child(
                    div()
                        .size(px(if filled { 9.0 } else { 12.0 }))
                        .flex()
                        .items_center()
                        .justify_center()
                        .rounded_full()
                        .text_size(px(8.0))
                        .when(filled, |d| d.bg(rgb(colour)))
                        .when(!filled, |d| d.border_1().border_color(rgb(colour)))
                        .text_color(rgb(colour))
                        .child(glyph),
                )
                .child(SharedString::from(summary.to_string()))
                .child(if open { "\u{2304}" } else { "\u{203a}" })
                .on_click(cx.listener(move |this, _, _, cx| {
                    if !this.open_tools.remove(&toggle_id) {
                        this.open_tools.insert(toggle_id.clone());
                    }
                    cx.notify();
                })),
        );
        if open {
            for line in lines {
                col = col.child(
                    div()
                        .pl(px(22.0))
                        .text_xs()
                        .text_color(rgb(p.muted))
                        .whitespace_normal()
                        .child(SharedString::from(line.clone())),
                );
            }
        }
        col
    }

    fn approval_card(&self, ix: usize, approval: &Approval, cx: &mut Context<Self>) -> gpui::Div {
        let p = ui::palette();
        let allow_id = approval.id.clone();
        let deny_id = approval.id.clone();
        div()
            .flex_none()
            .flex()
            .flex_col()
            .gap_2()
            .p_3()
            .rounded(px(10.0))
            .border_1()
            .border_color(rgb(p.warn))
            .child(
                div()
                    .text_sm()
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(rgb(p.warn))
                    .child(SharedString::from(if approval.title.is_empty() {
                        "Allow this?".to_string()
                    } else {
                        approval.title.clone()
                    })),
            )
            .when(!approval.detail.is_empty(), |card| {
                card.child(
                    div()
                        .px_2()
                        .py_1p5()
                        .rounded_md()
                        .bg(rgb(p.field_bg))
                        .text_xs()
                        .font_family(MONO)
                        .whitespace_normal()
                        .child(SharedString::from(approval.detail.clone())),
                )
            })
            .child(
                div()
                    .flex()
                    .gap_2()
                    .child(
                        ui::button(("allow", ix), "Allow", p.good).on_click(cx.listener(
                            move |this, _, _, cx| this.state.read(cx).decide(&allow_id, true),
                        )),
                    )
                    .child(
                        ui::button(("deny", ix), "Deny", p.bad).on_click(cx.listener(
                            move |this, _, _, cx| this.state.read(cx).decide(&deny_id, false),
                        )),
                    ),
            )
    }
}

impl ChatView {
    /// An attached file: its name and size, or what is happening to it, and a button that removes it.
    fn chip(&self, ix: usize, chip: &Chip, cx: &mut Context<Self>) -> gpui::Div {
        let p = ui::palette();
        let key = chip.key;
        let colour = match chip.state {
            FileState::Failed(_) => p.bad,
            FileState::Uploading => p.muted,
            FileState::Ready(_) => p.text,
        };
        div()
            .flex()
            .items_center()
            .gap_1()
            .pl_2p5()
            .pr_1()
            .py_0p5()
            .rounded_full()
            .bg(rgb(p.field_bg))
            .text_xs()
            .text_color(rgb(colour))
            .child(SharedString::from(chip.label()))
            .child(
                div()
                    .id(("remove-file", ix))
                    .size(px(18.0))
                    .flex()
                    .items_center()
                    .justify_center()
                    .rounded_full()
                    .cursor_pointer()
                    .text_color(rgb(p.muted))
                    .hover(|s| s.bg(rgb(p.field_hover)))
                    .child("\u{d7}")
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.attachments.remove(key);
                        this.attach_error = None;
                        cx.notify();
                    })),
            )
    }

    /// The chat settings popover, under the header button: the project, agent, model and mode the host offers, and a link to Settings.
    fn popover_panel(&self, model: &OptionsModel, cx: &mut Context<Self>) -> gpui::Div {
        let p = ui::palette();
        let mut panel = div()
            .id("chat-popover")
            .occlude()
            .absolute()
            .top(px(46.0))
            .right(px(12.0))
            .w(px(360.0))
            .max_h(px(560.0))
            .overflow_y_scroll()
            .p_3()
            .flex()
            .flex_col()
            .gap_3()
            .rounded(px(12.0))
            .bg(crate::ui::card_fill())
            .border_1()
            .border_color(rgb(p.field_hover))
            .child(
                div()
                    .text_sm()
                    .font_weight(FontWeight::SEMIBOLD)
                    .child("Chat settings"),
            );
        match model.options() {
            None => {
                panel = panel.child(match model.error() {
                    Some(e) => div().text_xs().text_color(rgb(p.bad)).child(SharedString::from(e.to_string())),
                    None => ui::muted("Loading the options"),
                });
            }
            Some(options) => {
                let mut ix = 0usize;
                for section in options.sections() {
                    let mut chips = div().flex().flex_wrap().gap_1p5();
                    let mut detail = None;
                    for pick in &section.choices {
                        ix += 1;
                        if pick.chosen && !pick.detail.is_empty() {
                            detail = Some(pick.detail.clone());
                        }
                        let colour = if pick.chosen { p.accent } else { p.text };
                        let change = pick.change.clone();
                        let button = ui::button(("option", ix), pick.label.clone(), colour);
                        chips = chips.child(if section.locked {
                            button.opacity(0.5).cursor_default()
                        } else {
                            button.on_click(cx.listener(move |this, _, _, cx| this.choose_option(change.clone(), cx)))
                        });
                    }
                    panel = panel.child(
                        div()
                            .flex()
                            .flex_col()
                            .gap_1p5()
                            .child(
                                div()
                                    .text_xs()
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .text_color(rgb(p.muted))
                                    .child(section.label),
                            )
                            .child(chips)
                            .children(detail.map(ui::muted)),
                    );
                }
                if let Some(note) = options.locked_note() {
                    panel = panel.child(ui::muted(note));
                }
                if let Some(e) = model.error() {
                    panel = panel.child(
                        div()
                            .text_xs()
                            .text_color(rgb(p.bad))
                            .whitespace_normal()
                            .child(SharedString::from(e.to_string())),
                    );
                }
            }
        }
        // The backdrop closes the popover on a click outside it. The panel is in front, so a click inside never reaches it.
        div()
            .absolute()
            .top(px(0.0))
            .left(px(0.0))
            .size_full()
            .child(
                div()
                    .id("chat-popover-backdrop")
                    .absolute()
                    .top(px(0.0))
                    .left(px(0.0))
                    .size_full()
                    .on_click(cx.listener(|this, _, _, cx| {
                        this.popover = None;
                        cx.notify();
                    })),
            )
            .child(
                panel.child(
                    div().flex().child(
                        ui::button("popover-settings", "Open Settings", p.text).on_click(cx.listener(|this, _, _, cx| {
                            this.popover = None;
                            cx.emit(OpenSettings);
                            cx.notify();
                        })),
                    ),
                ),
            )
    }
}

impl Focusable for ChatView {
    fn focus_handle(&self, cx: &gpui::App) -> FocusHandle {
        self.input.read(cx).focus_handle(cx)
    }
}

impl Render for ChatView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let (rows, approvals, title, status, runtime_card) = {
            let state = self.state.read(cx);
            let chat = state.chat();
            let mut rows = transcript::rows(chat.items(), self.offset());
            for (n, pending) in chat.pending().iter().enumerate() {
                rows.push(Row::User {
                    id: format!("pending-{n}"),
                    text: pending.shown_text(),
                    time: None,
                });
            }
            let title = state
                .chat_title()
                .or_else(|| chat.agent_name().map(str::to_string))
                .unwrap_or_else(|| "ironpet".into());
            let status: SharedString = if let Some(error) = self.attach_error.clone() {
                error.into()
            } else if let Some(voice) = self.voice.status() {
                voice.into()
            } else if state.unpaired {
                "Not paired. Start ironpet with a pairing link.".into()
            } else if let Some(notice) = state.connection_notice() {
                notice.into()
            } else if let Some(error) = chat.error() {
                error.to_string().into()
            } else if let Some(notice) = chat.notice().filter(|_| chat.runtime().is_none()) {
                notice.to_string().into()
            } else if chat.running() {
                chat.activity().unwrap_or("Working...").to_string().into()
            } else {
                "".into()
            };
            (
                rows,
                chat.approvals().to_vec(),
                title,
                status,
                chat.runtime().map(|offer| (offer.clone(), state.runtime_error.clone())),
            )
        };
        // Keep the newest message in view when messages are added.
        if rows.len() != self.last_len {
            self.last_len = rows.len();
            self.scroll.scroll_to_bottom();
        }
        let has_text = !self.input.read(cx).text().trim().is_empty()
            || !self.attachments.ready().is_empty();
        let chips = self.attachments.chips().to_vec();
        let popover = self.popover.clone();

        let mut transcript = div()
            .id("transcript")
            .flex_1()
            .overflow_y_scroll()
            .track_scroll(&self.scroll)
            .p_3()
            .flex()
            .flex_col()
            .gap_4();
        for (ix, row) in rows.iter().enumerate() {
            transcript = transcript.child(match row {
                Row::User { text, time, .. } => div()
                    .flex_none()
                    .w_full()
                    .flex()
                    .flex_col()
                    .items_end()
                    .gap_0p5()
                    .child(
                        div()
                            .max_w(px(560.0))
                            .px_3()
                            .py_1p5()
                            .rounded(px(16.0))
                            .bg(rgb(p.accent))
                            .text_size(px(13.0))
                            .text_color(rgb(p.on_accent))
                            .whitespace_normal()
                            .child(SharedString::from(text.clone())),
                    )
                    .children(time_label(time.clone())),
                Row::Assistant { blocks, time, .. } => div()
                    .flex_none()
                    .w_full()
                    .flex()
                    .gap_2()
                    .child(self.avatar(cx, 20.0))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .max_w(gpui::relative(0.7))
                            .flex()
                            .flex_col()
                            .gap_0p5()
                            .child(blocks_view(blocks, window))
                            .children(time_label(time.clone())),
                    ),
                Row::Tools { id, summary, status, lines } => self.tool_row(ix, id, summary, *status, lines, cx),
                Row::Error { text, .. } => div()
                    .flex_none()
                    .w_full()
                    .text_sm()
                    .text_color(rgb(p.bad))
                    .whitespace_normal()
                    .child(SharedString::from(text.clone())),
            });
        }

        let ask = format!("Ask {}...", self.state.read(cx).chrome.pet_name);
        self.input.update(cx, |input, cx| input.set_placeholder(ask, cx));
        div()
            .id("chat")
            .relative()
            .on_key_down(cx.listener(Self::key_down))
            .size_full()
            .flex()
            .flex_col()
            .text_color(rgb(p.text))
            .child(
                div()
                    .flex_none()
                    .flex()
                    .items_center()
                    .gap_2()
                    .px_3()
                    .h(px(52.0))
                    .border_b_1()
                    .border_color(crate::ui::divider())
                    .child(self.avatar(cx, 24.0))
                    .child(
                        div()
                            .text_size(px(15.0))
                            .font_weight(FontWeight::BOLD)
                            .child(SharedString::from(title)),
                    )
                    .child(div().flex_1())
                    .child(
                        div()
                            .id("chat-settings")
                            .p_1p5()
                            .rounded_md()
                            .cursor_pointer()
                            .when(popover.is_some(), |b| b.bg(rgb(p.hover_bg)))
                            .hover(|s| s.bg(rgb(p.hover_bg)))
                            .on_click(cx.listener(|this, _, _, cx| this.toggle_popover(cx)))
                            .child(
                                gpui::svg()
                                    .path("icons/sliders.svg")
                                    .size(px(18.0))
                                    .text_color(rgb(p.muted)),
                            ),
                    ),
            )
            .child(transcript)
            .children(approvals.iter().enumerate().map(|(ix, a)| {
                div().px_3().pb_2().child(self.approval_card(ix, a, cx))
            }))
            .children(runtime_card.map(|(offer, error)| {
                div().px_3().pb_2().child(crate::ui::runtime_card(
                    &offer,
                    error.as_deref(),
                    cx.listener(|this, _, _, cx| {
                        this.state.update(cx, |state, cx| state.install_runtime(cx));
                    }),
                ))
            }))
            .child(
                div()
                    .px_3()
                    .h(px(20.0))
                    .text_xs()
                    .text_color(rgb(p.muted))
                    .child(status),
            )
            .when(!chips.is_empty(), |col| {
                let mut row = div().flex_none().flex().flex_wrap().gap_1p5().px_3().pb_2();
                for (ix, chip) in chips.iter().enumerate() {
                    row = row.child(self.chip(ix, chip, cx));
                }
                col.child(row)
            })
            .child(
                div()
                    .flex_none()
                    .flex()
                    .items_center()
                    .gap_2()
                    .m_3()
                    .mt_0()
                    .child(
                        div()
                            .id("attach")
                            .flex_none()
                            .size(px(36.0))
                            .flex()
                            .items_center()
                            .justify_center()
                            .rounded_full()
                            .bg(rgb(p.field_bg))
                            .cursor_pointer()
                            .hover(|s| s.bg(rgb(p.field_hover)))
                            .on_click(cx.listener(|this, _, _, cx| this.pick_files(cx)))
                            .child(
                                gpui::svg()
                                    .path("icons/paperclip.svg")
                                    .size(px(18.0))
                                    .text_color(rgb(p.muted)),
                            ),
                    )
                    .child(
                div()
                    .id("composer")
                    .flex_1()
                    .pl_3()
                    .pr_1p5()
                    .h(px(36.0))
                    .rounded(px(18.0))
                    .bg(rgb(p.field_bg))
                    .text_sm()
                    .text_color(rgb(p.text))
                    .flex()
                    .items_center()
                    .gap_2()
                    // A click anywhere on the bar, also outside the text, gives the field the keyboard.
                    .on_click(cx.listener(|this, _, window, cx| {
                        window.focus(&this.input.read(cx).focus_handle(cx), cx);
                    }))
                    .child(div().flex_1().min_w_0().child(self.input.clone()))
                    .child(self.voice_button(cx))
                    .child(
                        div()
                            .id("send")
                            .flex_none()
                            .size(px(28.0))
                            .flex()
                            .items_center()
                            .justify_center()
                            .rounded_full()
                            .bg(rgb(if has_text { p.accent } else { p.field_hover }))
                            .text_color(rgb(if has_text { p.on_accent } else { p.muted }))
                            .cursor_pointer()
                            .child("\u{2191}")
                            .on_click(cx.listener(|this, _, _, cx| this.submit(cx))),
                    ),
            ),
            )
            .children(popover.map(|model| self.popover_panel(&model, cx)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use gpui::{point, Modifiers, TestAppContext, VisualTestContext};
    use std::sync::mpsc::channel;

    #[gpui::test]
    fn clicking_the_composer_gives_the_field_the_keyboard_and_typing_fills_it(
        cx: &mut TestAppContext,
    ) {
        cx.update(crate::text_input::bind_keys);
        let (commands, _unused) = channel();
        let state = cx.new(|_| AppState::new(commands));
        let window = cx.add_window(|window, cx| ChatView::new(state.clone(), window, cx));
        let mut vcx = VisualTestContext::from_window(window.into(), cx);
        window
            .update(&mut vcx, |_, window, cx| window.blur(cx))
            .unwrap();
        let focused = |vcx: &mut VisualTestContext| {
            window
                .update(vcx, |v, window, cx| {
                    v.input.read(cx).focus_handle(cx).is_focused(window)
                })
                .unwrap()
        };
        assert!(!focused(&mut vcx), "the test starts without focus");
        let height = vcx.update(|window, _| window.viewport_size().height);
        vcx.simulate_click(point(px(60.0), height - px(30.0)), Modifiers::none());
        assert!(
            focused(&mut vcx),
            "a click on the composer focuses the field"
        );
        vcx.simulate_input("hi");
        let text = window
            .update(&mut vcx, |v, _, cx| v.input.read(cx).text().to_string())
            .unwrap();
        assert_eq!(text, "hi");
    }
}
