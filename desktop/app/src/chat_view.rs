//! The chat window: a header with the pet and its name, the transcript, tool calls folded into one row, approval cards, a status
//! line and the composer with a send button. The Mac chat is the reference.

use std::collections::{HashMap, HashSet};
use std::rc::Rc;

use gpui::{
    actions, App, canvas, div, prelude::*, px, rgb, ClipboardItem, Context, Entity, EventEmitter, FocusHandle, Focusable,
    FontWeight, Hsla, KeyBinding, KeyDownEvent, MouseButton, MouseDownEvent, MouseMoveEvent, MouseUpEvent, PathPromptOptions, Pixels, Point,
    ScrollHandle, SharedString, StyledText, Window, Bounds, point, size,
};
use ironpet_shell_core::chat_files;
use ironpet_shell_core::composer_action::ComposerAction;
use ironpet_shell_core::chat::{shorten_name, Attachments, Chip, FileState, ReplyTo};
use ironpet_shell_core::models::ItemReply;
use ironpet_shell_core::text_selection::{PieceKey, PieceKind};
use ironpet_shell_core::chat_options::{answer_is_for, OptionsModel, PetOptions};
use ironpet_shell_core::client::{host_message, Client};
use ironpet_shell_core::models::Approval;
use ironpet_shell_core::transcript::{self, MarkdownCache, Row};

use crate::selectable_text::{self, SelectableText};
use crate::state::{AppState, ChatRequest};
use ironpet_shell_core::transcript::Block;
use crate::text_input::{InputEvent, TextInput};
use crate::ui;

/// The "Settings" link in the chat's options popover was pressed. The main window shows Settings.
pub struct OpenSettings;

/// A "Connect <App>" link under a reply was pressed. The main window shows Settings, Connect apps, at that app's step.
pub struct ConnectApp(pub String);

mod background;
mod forms;
mod markdown;
mod tools;
mod voice;
mod widgets;

#[cfg(test)]
mod selection_tests;
#[cfg(test)]
mod form_tests;

pub(crate) use tools::spinner;
pub(crate) use markdown::{blocks_view, blocks_view_sized, styled, Headings, Look};
use markdown::{blocks_view_selectable, Images, Select, ServerImage};

actions!(chat_transcript, [CopySelection, SelectAllText, ClearSelection]);

/// The keys of the transcript: copy, select all and clear. They apply while the transcript has the keyboard, so the composer's own
/// Cmd or Ctrl+C and +A are not touched. Cmd on a Mac, Ctrl elsewhere.
pub fn bind_keys(cx: &mut gpui::App) {
    let (copy, all) = if cfg!(target_os = "macos") { ("cmd-c", "cmd-a") } else { ("ctrl-c", "ctrl-a") };
    cx.bind_keys([
        KeyBinding::new(copy, CopySelection, Some("ChatTranscript")),
        KeyBinding::new(all, SelectAllText, Some("ChatTranscript")),
        KeyBinding::new("escape", ClearSelection, Some("ChatTranscript")),
    ]);
}

/// The right-click menu of a message, while it is open: the message, whether the person wrote it, and where the pointer was.
#[derive(Clone)]
struct RowMenu {
    message: String,
    at: Point<Pixels>,
}

/// The message the composer answers: what the host needs to find it, and what the quote above the composer shows.
#[derive(Clone, Debug, PartialEq, Eq)]
struct ReplyDraft {
    item_id: String,
    sender: String,
    /// The selected text when the person quoted a part, else the whole message.
    text: String,
    /// The selected text, sent to the host as `selection_text`.
    selection: Option<String>,
}

/// The size of the "Ask about this" button: 11.5 point text and a 12 point icon with 10 by 5 padding.
const ASK_WIDTH: f32 = 116.0;
const ASK_HEIGHT: f32 = 26.0;

/// How much of a quoted text the quote shows.
const QUOTE_CHARS: usize = 300;

/// The start of a quoted text: at most `QUOTE_CHARS` characters, cut on a character boundary.
fn quote_start(text: &str) -> String {
    text.chars().take(QUOTE_CHARS).collect()
}

/// The quoted message above the composer or inside a message's bubble: an accent bar, the sender and the first two lines.
/// `on_user` is the look on the accent bubble: white bar and fill, white text.
fn reply_quote(sender: &str, text: &str, on_user: bool) -> gpui::Div {
    let p = ui::palette();
    let (bar, fill_colour, colour) = if on_user {
        (Hsla::from(rgb(0xffffff)).opacity(0.8), Hsla::from(rgb(0xffffff)).opacity(0.18), rgb(p.on_accent))
    } else {
        (Hsla::from(rgb(p.accent)), Hsla::from(rgb(p.text)).opacity(0.07), rgb(p.text))
    };
    div()
        .flex()
        .gap(px(6.0))
        .p(px(6.0))
        .rounded(px(8.0))
        .bg(fill_colour)
        .text_color(colour)
        .child(div().flex_none().w(px(3.0)).rounded(px(1.5)).bg(bar))
        .child(
            div()
                .flex_1()
                .min_w_0()
                .flex()
                .flex_col()
                .gap(px(1.0))
                .child(div().text_size(crate::ui::tpx(11.0)).font_weight(FontWeight::SEMIBOLD).child(SharedString::from(sender.to_string())))
                .child(div().text_size(crate::ui::tpx(11.5)).whitespace_normal().line_clamp(2).child(SharedString::from(quote_start(text)))),
        )
}

/// The reply quote the host sent with a message, as it draws in the bubble.
fn sent_quote(reply: &ItemReply) -> gpui::Div {
    reply_quote(&reply.sender, &reply.text, true)
}

/// The selection colour over the accent bubble: dark, so the white text stays readable.
fn bubble_selection_colour() -> Hsla {
    Hsla::from(rgb(0x000000)).opacity(0.3)
}

#[cfg(target_os = "macos")]
pub(crate) const MONO: &str = "Menlo";
#[cfg(windows)]
pub(crate) const MONO: &str = "Consolas";
#[cfg(not(any(target_os = "macos", windows)))]
pub(crate) const MONO: &str = "monospace";

fn time_label(time: Option<String>) -> Option<gpui::Div> {
    time.map(|t| {
        div()
            .text_size(crate::ui::tpx(10.0))
            .text_color(rgb(ui::palette().muted))
            .child(SharedString::from(t))
    })
}

/// The room between the last message and the composer at the end of the chat, and the room under the typing dots. Both were measured
/// on the Mac's and this app's previews, as the distance from the last thing drawn (the clock under a message, the dots' capsule) to
/// the top of the composer: 29 points on the Mac for a message and 19 for the dots. This app draws its last row 11 and 5 points
/// short of that with the Mac's own 14 points of air, so the room is 14 plus the difference.
const END_GAP: Pixels = px(25.0);

/// The side of an attached picture's thumbnail in the composer.
const THUMBNAIL: f32 = 48.0;
const TYPING_GAP: Pixels = px(19.0);

/// The buttons a message row gets beside its time.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct RowButtons {
    reply: bool,
    speak: bool,
}

/// Whether a message is still being sent.
fn is_pending(id: &str) -> bool {
    id.starts_with("pending-")
}

/// A message still being sent has none. Only an assistant message can be read, and only when the host can speak.
fn row_buttons(id: &str, from_user: bool, can_speak: bool) -> RowButtons {
    let sent = !is_pending(id);
    RowButtons { reply: sent, speak: sent && !from_user && can_speak }
}

/// The blocks without the connect links, which the chat draws as buttons.
fn without_connect(blocks: &[Block]) -> std::borrow::Cow<'_, [Block]> {
    if blocks.iter().any(|b| matches!(b, Block::Connect { .. })) {
        std::borrow::Cow::Owned(blocks.iter().filter(|b| !matches!(b, Block::Connect { .. })).cloned().collect())
    } else {
        std::borrow::Cow::Borrowed(blocks)
    }
}

pub struct ChatView {
    state: Entity<AppState>,
    input: Entity<TextInput>,
    scroll: ScrollHandle,
    last_len: usize,
    /// How many of those are messages, which are the children that can carry a marker.
    last_rows: usize,
    /// The last row of the last frame, to see that a reply grew or that another chat is shown.
    last_row: Option<Row>,
    /// The next frame goes to the end: the person sent a message or asked for the end.
    to_end: bool,
    /// The last frame pinned the chat to its end.
    pinned: bool,
    /// Something new arrived below while the person was reading further up. Shows "Jump to latest".
    new_below: bool,
    /// The window, the column width and `foot` of the last frame. A change moves the messages.
    last_size: (gpui::Size<Pixels>, Pixels, Pixels),
    /// The height of the composer and what stands above it. They float over the messages, which end with this much room.
    foot: Pixels,
    /// The file on disk and the small picture of each attachment, by the key of its chip.
    thumbnails: HashMap<(String, u64), (std::path::PathBuf, Option<Picture>)>,
    /// The message that stays where it is while the window is resized: its place in the list and its distance from the top.
    held: Option<(usize, Pixels)>,
    /// Where the last frame's children held the extra marker of `held`.
    marker_at: Option<usize>,
    /// The tool rows that are open, by the id of their first call.
    open_tools: HashSet<String>,
    /// The steps that show their whole text, by step id.
    open_steps: HashSet<String>,
    /// The steps whose line did not fit, found when it was drawn.
    cut: tools::Cut,
    /// The parsed replies, so a message that did not change is not parsed again on each frame.
    markdown: MarkdownCache,
    /// The node of the host that owns the chat and the names of the machines it lists, from the job host. Without them no
    /// step says where it ran.
    owner: Option<(String, Vec<(String, String)>)>,
    owner_asked: bool,
    /// Seconds east of UTC for the clock under each message. The previews fix it so a capture is the same on every run.
    offset_secs: Option<i32>,
    /// The files attached to the message being written.
    attachments: Attachments,
    /// Why the last attach or send of files did not go, under the chips.
    attach_error: Option<String>,
    /// Screen Recording is not allowed, so the notice and its button show under the chips until a picture attaches.
    screen_permission: bool,
    /// The options popover, while it is open.
    popover: Option<OptionsModel>,
    /// The row of the settings popover whose choices are listed.
    open_section: Option<&'static str>,
    /// The microphone, the spoken replies and their sockets.
    voice: voice::VoiceState,
    /// The pet whose draft and files the composer holds. A change of the selected pet saves them in that pet's slot and loads the other's.
    shown: Option<String>,
    /// The pictures of the transcript by message id.
    pictures: HashMap<String, Picture>,
    /// The pictures of files on the server that replies show, by path.
    server_images: Images,
    /// The background work list: open or not, which rows are open, the clock.
    background: background::BackgroundUi,
    /// What each piece of message text registered in the last frame, and the selection over them.
    select: selectable_text::Shared,
    /// The transcript's own keyboard focus, which the keys for copy and select all need. Pressing in the text gives it the keyboard.
    transcript_focus: FocusHandle,
    /// The right-click menu of a message, while it is open.
    menu: Option<RowMenu>,
    /// The message the pointer is over, whose Reply and Read aloud buttons show.
    hovered: Option<String>,
    /// The quote above the composer.
    reply: Option<ReplyDraft>,
    /// The code block that shows "Copied", by its element id, and a counter that lets the newest press end the label.
    copied: Option<String>,
    copy_press: u64,
    /// The widgets of the messages on screen by message id: the tree, what the person set and the clicks on their way.
    widgets: HashMap<String, widgets::WidgetUi>,
    /// The question cards on screen by form id: the page, the boxes and the picks.
    forms: HashMap<String, forms::FormUi>,
}

/// A picture of the transcript, loaded once.
enum Picture {
    Loading,
    Ready(std::sync::Arc<gpui::RenderImage>),
    /// The host does not have it any more, or its format cannot be drawn. The row shows its name.
    Missing,
}

/// How often a picture is asked for again after the host refuses a burst of requests.
const PICTURE_RETRIES: u32 = 5;
/// The line under the chips when a screen shortcut found Screen Recording not allowed, and the button beside it.
const SCREEN_PERMISSION_NOTICE: &str = "Allow Screen Recording for ironpet, then try again.";
const SCREEN_PERMISSION_BUTTON: &str = "Open System Settings";

/// How long to wait before asking again after `error`, or none when it is no refusal or `tries` asks have been made already.
fn picture_retry(error: &ironpet_shell_core::client::ClientError, tries: u32) -> Option<std::time::Duration> {
    error.retry_after().filter(|_| tries < PICTURE_RETRIES)
}

/// The key of a picture in the cache. The pet is part of it, so a picture asked for under one pet never shows under another.
fn picture_key(pet: Option<&str>, message: &str) -> String {
    format!("{}\u{0}{message}", pet.unwrap_or(""))
}

impl EventEmitter<OpenSettings> for ChatView {}
impl EventEmitter<ConnectApp> for ChatView {}

impl ChatView {
    pub fn new(state: Entity<AppState>, window: &mut Window, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |this, _, cx| {
            this.sync_pet(cx);
            this.voice_chat_changed(cx);
            this.take_voice_presses(cx);
            this.take_chat_requests(cx);
            this.sync_background_ticker(cx);
            cx.notify();
        })
        .detach();
        let input = cx.new(|cx| TextInput::composer(format!("Ask {}\u{2026}", ironpet_shell_core::background::NEUTRAL_PET_NAME), cx));
        window.focus(&input.read(cx).focus_handle(cx), cx);
        cx.subscribe(&input, |this, _, event: &InputEvent, cx| match event {
            InputEvent::Submit => this.submit(cx),
            InputEvent::Files(files) => this.attach_paths(files.clone(), cx),
        })
        .detach();
        cx.observe(&input, |_, _, cx| cx.notify()).detach();
        let mut view = Self {
            state,
            input,
            scroll: ScrollHandle::new(),
            last_len: 0,
            last_rows: 0,
            last_row: None,
            to_end: false,
            pinned: false,
            new_below: false,
            last_size: Default::default(),
            foot: px(60.0),
            thumbnails: HashMap::new(),
            held: None,
            marker_at: None,
            open_tools: HashSet::new(),
            open_steps: HashSet::new(),
            cut: Default::default(),
            markdown: MarkdownCache::default(),
            owner: None,
            owner_asked: false,
            offset_secs: None,
            attachments: Attachments::new(),
            attach_error: None,
            screen_permission: false,
            popover: None,
            open_section: None,
            voice: voice::VoiceState::new(),
            shown: None,
            pictures: HashMap::new(),
            server_images: Images::default(),
            background: Default::default(),
            select: selectable_text::shared(),
            transcript_focus: cx.focus_handle(),
            menu: None,
            hovered: None,
            reply: None,
            copied: None,
            copy_press: 0,
            widgets: HashMap::new(),
            forms: HashMap::new(),
        };
        view.sync_pet(cx);
        view.load_voice_settings(cx);
        view.take_voice_presses(cx);
        view.take_chat_requests(cx);
        view.start_wispr(cx);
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
        // The popover and the background list are for the pet that was on screen.
        self.popover = None;
        self.reset_background();
        self.reply = None;
        self.menu = None;
        self.select.borrow_mut().clear();
        let (Some(before), Some(now)) = (before, now) else {
            // The first pet is known: the composer's text was for it, and so are the pictures chosen before.
            if let Some(pet) = self.shown.clone() {
                let unowned: Vec<_> = self.thumbnails.keys().filter(|(owner, _)| owner.is_empty()).cloned().collect();
                for key in unowned {
                    if let Some(entry) = self.thumbnails.remove(&key) {
                        self.thumbnails.insert((pet.clone(), key.1), entry);
                    }
                }
                // A window that opens again shows the draft the last one left in the state (see `stash_draft`).
                let (draft, files) = self.state.update(cx, |state, _| {
                    let key = state.pets.routing().key(Some(&pet));
                    let slot = state.pets.slot(&key);
                    (std::mem::take(&mut slot.draft), std::mem::take(&mut slot.attachments))
                });
                if !draft.is_empty() && self.input.read(cx).text().is_empty() {
                    self.input.update(cx, |input, cx| input.restore(&draft, cx));
                }
                if self.attachments.is_empty() {
                    self.attachments = files;
                }
            }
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

    /// Two pictures of the transcript drawn, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_pictures(&mut self) {
        for (id, (w, h), tint) in [("pic1", (640u32, 400u32), [60u8, 120, 220]), ("pic2", (300, 500), [220, 120, 60])] {
            let mut img = image::RgbaImage::new(w, h);
            for (x, y, px) in img.enumerate_pixels_mut() {
                let f = (x + y) as f32 / (w + h) as f32;
                *px = image::Rgba([(tint[0] as f32 * (1.0 - f)) as u8 + 30, (tint[1] as f32 * (1.0 - f)) as u8 + 30, (tint[2] as f32 * (1.0 - f)) as u8 + 30, 255]);
            }
            let mut png = std::io::Cursor::new(Vec::new());
            img.write_to(&mut png, image::ImageFormat::Png).expect("a PNG");
            if let Some(picture) = crate::dashboards_view::decode_picture_to(&png.into_inner(), None) {
                self.pictures.insert(picture_key(None, id), Picture::Ready(picture));
            }
        }
    }

    /// Puts a picture of a file on the server in the cache, or the refusal when there is none, for tests.
    #[cfg(test)]
    pub(crate) fn preview_server_images_for_test(&mut self, path: &str, picture: Option<image::RgbaImage>) {
        let image = match picture {
            Some(rgba) => ServerImage::Ready(std::sync::Arc::new(gpui::RenderImage::new(vec![image::Frame::new(rgba)]))),
            None => ServerImage::Failed("the Mac does not send keys or .env files to the phone".to_string()),
        };
        self.server_images.borrow_mut().insert(path.to_string(), image);
    }

    /// The pictures of the `ServerFiles` preview reply: the first is shown, the second is a key file the server refuses and the third is
    /// over the size limit.
    #[cfg(feature = "previews")]
    pub fn preview_server_images(&mut self) {
        let mut img = image::RgbaImage::new(640, 400);
        for (x, y, px) in img.enumerate_pixels_mut() {
            let f = (x + y) as f32 / 1040.0;
            *px = image::Rgba([(150.0 + 80.0 * f) as u8, (190.0 + 40.0 * f) as u8, (240.0 - 30.0 * f) as u8, 255]);
        }
        let mut png = std::io::Cursor::new(Vec::new());
        img.write_to(&mut png, image::ImageFormat::Png).expect("a PNG");
        let mut images = self.server_images.borrow_mut();
        if let Some(picture) = crate::dashboards_view::decode_picture_to(&png.into_inner(), None) {
            images.insert("/Users/x/glass.png".to_string(), ServerImage::Ready(picture));
        }
        images.insert("/Users/x/.ssh/id_ed25519.png".to_string(), ServerImage::Failed("the Mac does not send keys or .env files to the phone".to_string()));
        images.insert("/Users/x/big.png".to_string(), ServerImage::Failed("The file is larger than 20 MB.".to_string()));
    }

    /// A view with the line the chat shows after a file was shown in its folder, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_file_shown(&mut self) {
        self.attach_error = Some(chat_files::SHOWN_IN_FOLDER_NOTE.to_string());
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

    /// A large and a small picture attached, for previews. The files are made here, in a gradient, so the crop shows.
    #[cfg(feature = "previews")]
    pub fn preview_attached_pictures(&mut self, cx: &mut Context<Self>) {
        self.input.update(cx, |input, cx| input.set_text("What do you make of these two?", cx));
        let dir = std::env::temp_dir().join(format!("ironpet-preview-pictures-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let mut paths = Vec::new();
        for (name, w, h) in [("big-photo.png", 4000u32, 3000u32), ("icon.png", 100, 100)] {
            let picture = image::RgbaImage::from_fn(w, h, |x, y| image::Rgba([(x * 255 / w) as u8, (y * 255 / h) as u8, 160, 255]));
            let path = dir.join(name);
            if picture.save(&path).is_ok() {
                paths.push(path);
            }
        }
        self.attach_paths(paths, cx);
        // The render ends before the background read does, so the pictures are read here.
        for (path, slot) in self.thumbnails.values_mut() {
            let picture = std::fs::read(&*path).ok().and_then(|bytes| crate::dashboards_view::decode_picture_to(&bytes, Some(960)));
            *slot = Some(picture.map_or(Picture::Missing, Picture::Ready));
        }
    }

    /// A screen picture attached by a shortcut, with the Screen Recording notice under it, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_screen_ask(&mut self, cx: &mut Context<Self>) {
        if let Ok(key) = self.attachments.begin("screen-2026-12-29T10-15-00-000.png", 912_384) {
            self.attachments.finished(key, Ok(format!("up-{key}")));
        }
        self.screen_permission = true;
        cx.notify();
    }

    #[cfg(test)]
    pub fn type_draft(&mut self, text: &str, cx: &mut Context<Self>) {
        self.input.update(cx, |input, cx| input.set_text(text, cx));
    }

    #[cfg(test)]
    pub fn draft(&self, cx: &gpui::App) -> String {
        self.input.read(cx).text().to_string()
    }

    /// Leaves the composer's text and files in the state, with the pet they are for, before the window closes. The next window shows them.
    pub fn stash_draft(&mut self, cx: &mut Context<Self>) {
        let draft = self.input.read(cx).text().to_string();
        let files = std::mem::take(&mut self.attachments);
        let pet = self.shown.clone();
        self.state.update(cx, |state, _| {
            let key = state.pets.routing().key(pet.as_deref());
            let slot = state.pets.slot(&key);
            slot.draft = draft;
            slot.attachments = files;
        });
    }

    /// A recording or transcription is under way, so the window must not close under it.
    pub fn voice_busy(&self) -> bool {
        self.voice.dictation_busy() || self.voice.in_conversation()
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

    /// Some text selected in a message, from a place in one piece to a place in another, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_selection(&mut self, message: &str, from: (&[u32], usize), to: (&[u32], usize)) {
        use ironpet_shell_core::text_selection::{Selection, SelectionPoint};
        let point = |(path, offset): (&[u32], usize)| SelectionPoint { piece: PieceKey::new(message, path), offset };
        self.select.borrow_mut().set_selection(Selection { anchor: point(from), head: point(to) });
    }

    /// The right-click menu of a message open at a point, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_menu(&mut self, message: &str, at: (f32, f32)) {
        self.menu = Some(RowMenu { message: message.to_string(), at: gpui::point(px(at.0), px(at.1)) });
    }

    /// The pointer over a message, with speech set up, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_hover(&mut self, message: &str) {
        self.voice.preview_speech(None);
        self.hovered = Some(message.to_string());
    }

    /// A message shown as being read, with no pointer over any row, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_reading(&mut self, message: &str) {
        self.voice.preview_speech(Some(message));
    }

    /// A host that can speak, and with `on` voice mode running, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_voice_mode(&mut self, on: bool) {
        self.voice.preview_speech(None);
        if on {
            self.voice.start_conversation_for_test();
        }
    }

    /// A quote above the composer, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_reply(&mut self, item_id: &str, sender: &str, text: &str, selection: Option<&str>) {
        self.reply = Some(ReplyDraft { item_id: item_id.into(), sender: sender.into(), text: text.into(), selection: selection.map(str::to_string) });
    }

    /// The options popover open with these options, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_popover(&mut self, options: ironpet_shell_core::chat_options::ChatOptions) {
        self.popover = Some(OptionsModel::with_options(options));
    }

    /// The background work list open with these rows open, and the clock at the previews' fixed time, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_background(&mut self, expanded: &[&str], cx: &mut Context<Self>) {
        self.background.open = true;
        self.background.expanded = expanded.iter().map(|s| s.to_string()).collect();
        self.background.fixed_now = ironpet_shell_core::inbox::epoch(crate::previews::PREVIEW_NOW);
        self.state.update(cx, |state, _| state.mark_background_seen());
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
        let hold = crate::ui::DialogHold::new();
        let picked = cx.prompt_for_paths(PathPromptOptions {
            files: true,
            directories: false,
            multiple: true,
            prompt: Some("Attach".into()),
        });
        cx.spawn(async move |this, cx| {
            let result = picked.await;
            drop(hold);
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

    /// Does what a shortcut asked while the window was closed or in the background: a picture becomes a chip, with nothing sent, and
    /// a missing Screen Recording permission shows its notice.
    fn take_chat_requests(&mut self, cx: &mut Context<Self>) {
        let requests = self.state.update(cx, |s, _| std::mem::take(&mut s.chat_requests));
        for request in requests {
            match request {
                ChatRequest::Attach(path) => {
                    self.screen_permission = false;
                    self.attach_paths(vec![path], cx);
                }
                ChatRequest::ScreenPermission => {
                    self.screen_permission = true;
                    cx.notify();
                }
            }
        }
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
        self.load_thumbnail(key, path.clone(), cx);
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

    /// Reads the small picture of an attached picture file. Any other file shows its name.
    fn load_thumbnail(&mut self, key: u64, path: std::path::PathBuf, cx: &mut Context<Self>) {
        let extension = path.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
        let is_picture = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "tif", "tiff"].contains(&extension.as_str());
        // The attachment keys count from the same number in every pet's composer, so the pet is part of the key.
        let pet = self.shown.clone().unwrap_or_default();
        let key = (pet, key);
        self.thumbnails.insert(key.clone(), (path.clone(), is_picture.then_some(Picture::Loading)));
        if !is_picture {
            return;
        }
        let task = cx.background_spawn(async move {
            std::fs::read(&path).ok().and_then(|bytes| crate::dashboards_view::decode_picture_to(&bytes, Some(960)))
        });
        cx.spawn(async move |this, cx| {
            let picture = task.await;
            let _ = this.update(cx, |this, cx| {
                // The person may have removed the file meanwhile.
                if let Some((_, slot)) = this.thumbnails.get_mut(&key) {
                    *slot = Some(picture.map_or(Picture::Missing, Picture::Ready));
                    cx.notify();
                }
            });
        })
        .detach();
    }

    /// Follows the end while the person is there, as the Mac does. Further up the chat stays where it is, and "Jump to latest" shows
    /// once something new has arrived below. A sent message and another chat always go to the end.
    fn follow(&mut self, rows: &[Row], typing: bool) {
        let len = rows.len() + usize::from(typing);
        let new_content = self.last_row.as_ref() != rows.last();
        let other_chat = self.last_row.as_ref().is_some_and(|last| !rows.iter().rev().any(|row| row.id() == last.id()));
        // The offset and the largest offset are the ones the last frame ended with. A chat that was pinned to its end then is exactly at
        // it, so any step up unpins it. A reader further up gets 24 px to come back to the end.
        let slack = if self.pinned { px(2.0) } else { px(24.0) };
        let at_end = self.scroll.offset().y <= -self.scroll.max_offset().y + slack;
        if std::mem::take(&mut self.to_end) || other_chat || at_end {
            self.new_below = false;
            self.held = None;
            // The pin is applied while the frame is laid out, with the height the messages and the composer have then. It is asked for
            // on every frame at the end, so a reply that grows inside its row, a picture that loads or a composer that shrinks keeps
            // the end in view as well.
            self.scroll.scroll_to_bottom();
            self.pinned = true;
        } else {
            self.pinned = false;
            if new_content {
                self.new_below = true;
            }
        }
        self.last_len = len;
        self.last_rows = rows.len();
        if new_content {
            self.last_row = rows.last().cloned();
        }
    }

    /// Keeps the chat still while the window is resized. The scroll offset is in pixels, so when the messages above wrap differently
    /// the same offset shows another place. At the end the chat stays at the end. Elsewhere the first message whose top is in view
    /// stays where it is. Returns that message and its distance from the top of the view.
    fn hold_place(&mut self, window: &Window) -> Option<(usize, Pixels)> {
        let old_marker = self.marker_at.take();
        let size = (window.viewport_size(), ui::gutter(14.0), self.foot);
        if std::mem::replace(&mut self.last_size, size) == size {
            return None;
        }
        let (offset, view) = (self.scroll.offset().y, self.scroll.bounds());
        if offset <= -self.scroll.max_offset().y + px(1.0) {
            self.held = None;
            self.scroll.scroll_to_bottom();
            return None;
        }
        // The children of the last frame, without its marker.
        let child = |row: usize| row + usize::from(old_marker.is_some_and(|m| row >= m));
        let top_of = |row: usize| self.scroll.bounds_for_item(child(row)).map(|b| b.top() + offset - view.top());
        // The same message as in the last step of this resize, unless the person has scrolled since.
        let same = self.held.filter(|(row, top)| top_of(*row).is_some_and(|now| (now - *top).abs() < px(1.0)));
        let count = self.scroll.children_count() - usize::from(old_marker.is_some());
        let held = same.or_else(|| {
            let in_view = (0..count).find_map(|row| top_of(row).filter(|top| *top >= px(0.0) && *top < view.size.height).map(|top| (row, top)));
            // One message fills the view: hold its top, which is above.
            in_view.or_else(|| (0..count).rev().find_map(|row| top_of(row).filter(|top| *top < px(0.0)).map(|top| (row, top))))
        });
        self.held = held;
        // The typing dots are the last child and no row, so no marker is drawn for them.
        let held = held.filter(|(row, _)| *row < self.last_rows);
        if let Some((row, _)) = held {
            self.marker_at = Some(row);
            self.scroll.scroll_to_top_of_item(row);
        }
        held
    }

    fn toggle_popover(&mut self, cx: &mut Context<Self>) {
        if self.popover.take().is_some() {
            cx.notify();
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

    /// Closes the topmost layer of the settings popover, a picker's list first and then the popover. False when none was open.
    fn close_popover_layer(&mut self) -> bool {
        if self.open_section.take().is_some() {
            return true;
        }
        self.popover.take().is_some()
    }

    fn choose_option(&mut self, change: ironpet_shell_core::chat_options::Change, cx: &mut Context<Self>) {
        self.open_section = None;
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
        for id in open_tools {
            match id.strip_prefix("step:") {
                Some(step) => view.open_steps.insert(step.to_string()),
                None => view.open_tools.insert(id.to_string()),
            };
        }
        view.preview_owner("n1", &[("n1", "Studio"), ("n2", "Laptop")]);
        view
    }

    fn offset(&self) -> i32 {
        self.offset_secs.unwrap_or_else(|| {
            use chrono::Offset;
            chrono::Local::now().offset().fix().local_minus_utc()
        })
    }

    fn submit(&mut self, cx: &mut Context<Self>) {
        self.submit_as(false, cx);
    }

    /// Sends the composer. `spoken` marks a message of a spoken conversation, which the host answers as a spoken turn.
    fn submit_as(&mut self, spoken: bool, cx: &mut Context<Self>) {
        if let Err(e) = self.attachments.can_send() {
            self.attach_error = Some(e);
            cx.notify();
            return;
        }
        let text = self.input.update(cx, |input, cx| input.take_text(cx));
        let files = self.attachments.ready();
        let reply = self.reply.as_ref().map(|r| ReplyTo { item_id: r.item_id.clone(), selection_text: r.selection.clone() });
        let sent = self.state.update(cx, |state, cx| state.send_with(&text, files, reply, spoken, cx));
        if sent {
            self.reply = None;
            self.voice_sent(&text, cx);
            self.to_end = true;
            self.attachments.take();
            let pet = self.shown.clone().unwrap_or_default();
            self.thumbnails.retain(|(owner, _), _| *owner != pet);
            self.attach_error = None;
        } else {
            // A refused send keeps what the person typed.
            self.input.update(cx, |input, cx| input.restore(&text, cx));
        }
        cx.notify();
    }

    /// Asks the host which machine owns the chat, once, when a step says it ran on some node. A host that does not answer leaves
    /// the "Ran on" label out.
    fn load_owner(&mut self, rows: &[Row], cx: &mut Context<Self>) {
        if self.owner_asked || !rows.iter().any(|r| matches!(r, Row::Tools { steps, .. } if steps.iter().any(|s| s.ran_node.is_some()))) {
            return;
        }
        self.owner_asked = true;
        self.on_host(
            cx,
            |client| client.job_host().ok().and_then(|hosts| hosts.owner_and_names()),
            |this, owner, _| this.owner = owner,
        );
    }

    /// The machine that owns the chat and the names of the machines, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_owner(&mut self, owner: &str, names: &[(&str, &str)]) {
        self.owner = Some((owner.to_string(), names.iter().map(|(n, name)| (n.to_string(), name.to_string())).collect()));
        self.owner_asked = true;
    }

    /// Asks the host for the newest picture of the transcript that is not loaded yet. One at a time, because the host refuses a burst of
    /// requests; the draw after an answer asks for the next one.
    fn load_pictures(&mut self, rows: &[Row], cx: &mut Context<Self>) {
        if self.pictures.values().any(|p| matches!(p, Picture::Loading)) {
            return;
        }
        let next = rows.iter().rev().find_map(|row| match row {
            Row::Attachment { id, is_image: true, .. } if !self.pictures.contains_key(&picture_key(self.shown.as_deref(), id)) => {
                Some(id.clone())
            }
            _ => None,
        });
        let Some(message) = next.filter(|_| self.state.read(cx).setup.is_some()) else { return };
        let id = picture_key(self.shown.as_deref(), &message);
        self.pictures.insert(id.clone(), Picture::Loading);
        let asked = message;
        self.on_host(
            cx,
            move |client| {
                let mut tries = 0;
                let bytes = loop {
                    match client.chat_file(&asked) {
                        Ok(bytes) => break bytes,
                        Err(e) => {
                            let wait = picture_retry(&e, tries)?;
                            tries += 1;
                            std::thread::sleep(wait);
                        }
                    }
                };
                crate::dashboards_view::decode_picture_to(&bytes, Some(1_120))
            },
            move |this, picture, _| {
                this.pictures.insert(id, picture.map_or(Picture::Missing, Picture::Ready));
            },
        );
    }

    /// Asks the host for the first picture of a reply that names a file on the server and is not loaded yet. One at a time, because the
    /// host refuses a burst of requests; the draw after an answer asks for the next one.
    fn load_server_images(&mut self, rows: &[Row], cx: &mut Context<Self>) {
        use ironpet_shell_core::where_is::{file_error_text, image_source, ImageSource, MAX_IMAGE_BYTES};
        if self.server_images.borrow().values().any(|i| matches!(i, ServerImage::Loading)) {
            return;
        }
        let next = rows.iter().rev().find_map(|row| match row {
            Row::Assistant { blocks, .. } => blocks.iter().rev().find_map(|block| match block {
                Block::Image { path, .. } if !self.server_images.borrow().contains_key(path) => Some(path.clone()),
                _ => None,
            }),
            _ => None,
        });
        let Some(path) = next else { return };
        let Some(same) = self.state.read(cx).setup.as_ref().map(|s| s.same_computer()) else { return };
        let Some(source) = image_source(&path, same) else { return };
        self.server_images.borrow_mut().insert(path.clone(), ServerImage::Loading);
        let asked = path.clone();
        self.on_host(
            cx,
            move |client| {
                let bytes = match source {
                    ImageSource::Local(local) => match std::fs::metadata(&local) {
                        Ok(meta) if meta.len() > MAX_IMAGE_BYTES => Err(format!("The file is larger than {} MB.", MAX_IMAGE_BYTES / (1024 * 1024))),
                        Ok(_) => std::fs::read(&local).map_err(|e| e.to_string()),
                        Err(e) => Err(e.to_string()),
                    },
                    ImageSource::Fetch(_) => {
                        let mut tries = 0;
                        loop {
                            match client.file_preview(&asked, MAX_IMAGE_BYTES) {
                                Ok(bytes) => break Ok(bytes),
                                Err(e) => match picture_retry(&e, tries) {
                                    Some(wait) => {
                                        tries += 1;
                                        std::thread::sleep(wait);
                                    }
                                    None => break Err(file_error_text(&e)),
                                },
                            }
                        }
                    }
                };
                bytes.and_then(|bytes| {
                    crate::dashboards_view::decode_picture_to(&bytes, Some(1_120)).ok_or_else(|| "This file is not a picture ironpet can show.".to_string())
                })
            },
            move |this, result, _| {
                let image = match result {
                    Ok(picture) => ServerImage::Ready(picture),
                    Err(reason) => ServerImage::Failed(reason),
                };
                this.server_images.borrow_mut().insert(path, image);
            },
        );
    }

    /// A picture or a file of a message, on the right as the message is. A click opens it in the system's app.
    fn attachment_row(&self, id: &str, name: &str, is_image: bool, time: Option<String>, cx: &Context<Self>) -> gpui::Div {
        let p = ui::palette();
        let key = picture_key(self.shown.as_deref(), id);
        let picture = match self.pictures.get(&key) {
            Some(Picture::Ready(picture)) if is_image => Some(picture.clone()),
            _ => None,
        };
        let loading = is_image && !matches!(self.pictures.get(&key), Some(Picture::Missing));
        let body = match picture {
            Some(picture) => {
                let real = picture.size(0);
                let (w, h) = (i32::from(real.width).max(1) as f32, i32::from(real.height).max(1) as f32);
                // At most 280 by 220 points, and never larger than the picture is on a screen with two pixels per point.
                let scale = (280.0 / w).min(220.0 / h).min(0.5_f32.max(48.0 / w.max(h)));
                gpui::img(picture).w(px(w * scale)).h(px(h * scale)).rounded(px(12.0)).into_any_element()
            }
            None => div()
                .flex()
                .items_center()
                .gap_2()
                .px_3()
                .py_1p5()
                .max_w(px(320.0))
                .rounded(px(12.0))
                .bg(ui::field_fill())
                .border_1()
                .border_color(ui::field_edge())
                .text_size(crate::ui::tpx(12.0))
                .child(gpui::svg().path("icons/paperclip.svg").flex_none().size(px(14.0)).text_color(rgb(p.muted)))
                .child(div().truncate().child(SharedString::from(if loading { "Loading\u{2026}".to_string() } else { name.to_string() })))
                .into_any_element(),
        };
        let (open_id, open_name) = (id.to_string(), name.to_string());
        div().flex_none().w_full().flex().flex_col().items_end().gap_0p5().child(
            div()
                .id(SharedString::from(format!("file-{id}")))
                .cursor_pointer()
                .on_click(cx.listener(move |this, _, _, cx| this.open_file(open_id.clone(), open_name.clone(), cx)))
                .child(body),
        )
        .children(time_label(time))
    }

    fn open_file(&mut self, id: String, name: String, cx: &mut Context<Self>) {
        self.on_host(
            cx,
            move |client| {
                let bytes = client.chat_file(&id).map_err(|e| host_message(&e))?;
                let guessed = image::guess_format(&bytes).ok().map(|f| f.extensions_str().first().copied().unwrap_or("png"));
                let base = std::env::temp_dir().join("ironpet-files");
                chat_files::save(&base, &name, &bytes, guessed).map_err(|e| e.to_string())
            },
            |this, path, _| match path {
                Ok(path) => this.open_or_show(&path),
                Err(e) => this.attach_error = Some(e),
            },
        );
    }

    /// Opens a file the system's program may open, and shows any other file in its folder with a note.
    fn open_or_show(&mut self, path: &std::path::Path) {
        if chat_files::open_or_show(path) == chat_files::FileAction::ShowInFolder {
            self.attach_error = Some(chat_files::SHOWN_IN_FOLDER_NOTE.to_string());
        }
    }

    /// What the capsule at the field's trailing corner does now. The Mac's rules, shared with the iPhone (`ComposerAction`).
    pub(crate) fn composer_action(&self, has_text: bool, running: bool) -> ComposerAction {
        // The voice bar replaces the field, so a draft left over cannot hide the End capsule.
        ComposerAction::current(has_text && !self.voice.in_conversation(), running, self.voice.can_speak(), self.voice.in_conversation(), !self.voice.dictation_busy())
    }

    /// The width the capsules take at the field's trailing edge, so the text wraps before them.
    fn capsule_room(action: ComposerAction) -> f32 {
        if action == ComposerAction::StopAndEndVoiceMode { 2.0 * 33.0 + 4.0 + 5.0 + 3.0 } else { 36.0 }
    }

    /// One capsule, 33 by 24 points, as the Mac's `capsuleButton`.
    fn capsule(id: &'static str, fill: gpui::Rgba, icon: &'static str, colour: u32, enabled: bool) -> gpui::Stateful<gpui::Div> {
        div()
            .id(id)
            .debug_selector(move || id.to_string())
            .flex_none()
            .w(px(33.0))
            .h(px(24.0))
            .flex()
            .items_center()
            .justify_center()
            .rounded(px(12.0))
            .bg(fill)
            .when(enabled, |d| d.cursor_pointer())
            .child(if icon == "stop" {
                div().size(px(9.0)).rounded(px(2.0)).bg(rgb(colour)).into_any_element()
            } else {
                gpui::svg().path(icon).size(px(14.0)).text_color(rgb(colour)).into_any_element()
            })
    }

    fn send_button(&self, has_text: bool, running: bool, cx: &Context<Self>) -> gpui::Div {
        let p = ui::palette();
        let action = self.composer_action(has_text, running);
        // A client with no server to talk to shows Send dimmed, as before the capsules.
        let offered = self.state.read(cx).offers_server_actions();
        let bad = rgb(p.bad);
        let tip = action.help(running);
        let stop = || {
            Self::capsule("stop", bad, "stop", p.on_accent, true).tooltip(ui::tooltip("Stop")).on_click(cx.listener(|this, _, _, cx| {
                cx.stop_propagation();
                this.state.read(cx).stop();
            }))
        };
        let end_voice = |icon: &'static str| {
            Self::capsule("voice-mode", bad, icon, p.on_accent, true).tooltip(ui::tooltip("End voice mode")).on_click(cx.listener(|this, _, _, cx| {
                cx.stop_propagation();
                this.end_conversation(cx);
            }))
        };
        let row = div().absolute().right(px(5.0)).bottom(px(5.0)).flex().gap(px(4.0));
        match action {
            ComposerAction::Stop => row.child(stop()),
            ComposerAction::Send => row.child(Self::capsule("send", rgb(p.accent), "icons/arrow-up.svg", p.on_accent, true).when(!offered, |d| d.opacity(0.4).cursor_default()).tooltip(ui::tooltip(tip)).on_click(cx.listener(|this, _, _, cx| {
                cx.stop_propagation();
                this.submit(cx);
            }))),
            ComposerAction::StartVoiceMode => row.child(Self::capsule("voice-mode", ui::voice_mode_fill(), "icons/audio-lines.svg", p.text, true).tooltip(ui::tooltip(tip)).on_click(cx.listener(|this, _, _, cx| {
                cx.stop_propagation();
                this.start_conversation(cx);
            }))),
            ComposerAction::EndVoiceMode => row.child(end_voice("stop")),
            ComposerAction::StopAndEndVoiceMode => row.child(stop()).child(end_voice("icons/audio-lines.svg")),
            ComposerAction::VoiceModeBusy => row.child(Self::capsule("voice-mode", ui::voice_mode_fill(), "icons/audio-lines.svg", p.muted, false).tooltip(ui::tooltip(tip))),
            ComposerAction::SendDisabled => row.child(Self::capsule("send", ui::voice_mode_fill(), "icons/arrow-up.svg", p.muted, false).tooltip(ui::tooltip(tip))),
        }
    }

    /// Escape stops the running turn. Everything else a field needs goes through `TextInput`.
    fn key_down(&mut self, event: &KeyDownEvent, window: &mut Window, cx: &mut Context<Self>) {
        let keys = &event.keystroke;
        // A letter typed while the transcript has the keyboard goes into the composer, which takes the keyboard.
        if self.transcript_focus.is_focused(window) && !keys.modifiers.control && !keys.modifiers.platform && !keys.modifiers.alt && !keys.modifiers.function {
            if let Some(text) = keys.key_char.clone().filter(|t| !t.is_empty() && !t.chars().any(char::is_control)) {
                self.select.borrow_mut().clear();
                self.menu = None;
                let input = self.input.read(cx).focus_handle(cx);
                window.focus(&input, cx);
                self.input.update(cx, |input, cx| input.type_text(&text, window, cx));
                cx.stop_propagation();
                cx.notify();
                return;
            }
        }
        if keys.key == "escape" {
            // Escape closes the menu, then clears the selection. The turn stops only when neither was there.
            let closed = self.menu.take().is_some() || self.close_popover_layer();
            let cleared = self.select.borrow_mut().clear();
            if closed || cleared {
                cx.stop_propagation();
                cx.notify();
                return;
            }
            if self.voice.in_conversation() {
                self.end_conversation(cx);
            } else if self.voice.dictation_busy() {
                self.cancel_dictation(cx);
            } else {
                self.state.read(cx).stop();
            }
        }
    }

    /// A press of the left button anywhere in the window. On message text it starts a selection and gives the transcript the
    /// keyboard. Anywhere else, except on the parts that act on a press themselves, it clears the selection.
    fn text_down(&mut self, event: &MouseDownEvent, window: &mut Window, cx: &mut Context<Self>) {
        if event.button != MouseButton::Left || self.menu.is_some() {
            return;
        }
        let mut select = self.select.borrow_mut();
        if select.in_shield(event.position) {
            return;
        }
        if select.press(event, window) {
            drop(select);
            window.focus(&self.transcript_focus, cx);
            cx.notify();
        } else if select.clear() {
            drop(select);
            cx.notify();
        }
    }

    /// The pointer moved. Does nothing unless a press on text is active.
    fn text_move(&mut self, event: &MouseMoveEvent, cx: &mut Context<Self>) {
        let mut select = self.select.borrow_mut();
        if !select.dragging() {
            return;
        }
        if event.pressed_button != Some(MouseButton::Left) {
            // The button went up where this window did not see it.
            select.release(event.position);
            drop(select);
            cx.notify();
        } else if select.drag_to(event.position) {
            drop(select);
            cx.notify();
        }
    }

    /// The button went up: ends a drag, and opens the link a press without a drag was on.
    fn text_up(&mut self, event: &MouseUpEvent, cx: &mut Context<Self>) {
        if event.button != MouseButton::Left || !self.select.borrow().dragging() {
            return;
        }
        let (url, opener) = {
            let mut select = self.select.borrow_mut();
            (select.release(event.position), select.opener.clone())
        };
        if let Some(url) = url {
            // A path on the server's computer opens on this one only as a copy, or directly when the server is here.
            match ironpet_shell_core::where_is::server_file(&url) {
                Some(path) => self.state.update(cx, |state, cx| state.open_server_path(&path, false, cx)),
                None => opener(&url),
            }
        }
        cx.notify();
    }

    fn copy_selection(&mut self, _: &CopySelection, _: &mut Window, cx: &mut Context<Self>) {
        let text = self.select.borrow().selected_text();
        if let Some((_, text)) = text.filter(|(_, text)| !text.is_empty()) {
            cx.write_to_clipboard(ClipboardItem::new_string(text));
        }
    }

    fn select_all_text(&mut self, _: &SelectAllText, _: &mut Window, cx: &mut Context<Self>) {
        if self.select.borrow_mut().select_all() {
            cx.notify();
        }
    }

    /// Escape in the transcript: closes the menu, else clears the selection, else is left for the window, where it stops the turn.
    fn clear_selection(&mut self, _: &ClearSelection, _: &mut Window, cx: &mut Context<Self>) {
        let closed = self.menu.take().is_some();
        let cleared = self.select.borrow_mut().clear();
        if closed || cleared {
            cx.notify();
        } else {
            cx.propagate();
        }
    }

    /// A code block's Copy button was pressed: it reads "Copied" for 1.5 seconds. One timer ends the label, and a newer press
    /// replaces an older one.
    pub(super) fn code_copied(&mut self, key: String, cx: &mut Context<Self>) {
        self.copied = Some(key);
        self.copy_press += 1;
        let press = self.copy_press;
        cx.spawn(async move |this, cx| {
            cx.background_executor().timer(std::time::Duration::from_millis(1500)).await;
            let _ = this.update(cx, |this, cx| {
                if this.copy_press == press {
                    this.copied = None;
                    cx.notify();
                }
            });
        })
        .detach();
        cx.notify();
    }

    /// Tracks the row under the pointer. The buttons are drawn in every row, so only a change of row redraws.
    fn hover_listener(&self, id: &str, cx: &mut Context<Self>) -> impl Fn(&bool, &mut Window, &mut App) + 'static {
        let (id, view) = (id.to_string(), cx.entity().downgrade());
        move |over: &bool, _, cx: &mut App| {
            view.update(cx, |this, cx| {
                let next = if *over { Some(id.clone()) } else if this.hovered.as_deref() == Some(&id) { None } else { this.hovered.clone() };
                if next != this.hovered {
                    this.hovered = next;
                    cx.notify();
                }
            })
            .ok();
        }
    }

    /// The line under a message: its time with Reply, and for an assistant message Read aloud, in the order the Mac draws them. The
    /// buttons show while the pointer is over the row, and the one being read stays. A hidden button keeps its room, so the row does
    /// not change height.
    fn row_footer(&self, id: &str, from_user: bool, time: Option<String>, cx: &mut Context<Self>) -> Option<gpui::Div> {
        let p = ui::palette();
        let buttons = row_buttons(id, from_user, self.voice.can_speak());
        let hovered = self.hovered.as_deref() == Some(id);
        let reading = buttons.speak && self.voice.reading_item().as_deref() == Some(id);
        let button = |key: &'static str, path: &'static str, tip: &'static str, colour: u32, visible: bool| {
            let icon = div()
                .id(SharedString::from(format!("{key}-{id}")))
                .flex_none()
                .size(px(14.0))
                .flex()
                .items_center()
                .justify_center()
                .child(gpui::svg().path(path).size(px(10.0)).text_color(rgb(colour)));
            if visible {
                icon.debug_selector(|| key.to_string()).cursor_pointer().tooltip(ui::tooltip(tip))
            } else {
                icon.invisible()
            }
        };
        let reply = buttons.reply.then(|| {
            let target = id.to_string();
            button("reply-button", "icons/reply.svg", "Reply", p.muted, hovered)
                .on_click(cx.listener(move |this, _, window, cx| this.quote(&target, false, window, cx)))
        });
        let speak = buttons.speak.then(|| {
            let target = id.to_string();
            let (path, tip, colour) = if reading { ("icons/stop-circle.svg", "Stop reading", p.accent) } else { ("icons/speaker.svg", "Read aloud", p.muted) };
            button("speak-button", path, tip, colour, hovered || reading)
                .on_click(cx.listener(move |this, _, _, cx| this.toggle_reading(&target, cx)))
        });
        if time.is_none() && reply.is_none() {
            return None;
        }
        let footer = div().flex().items_center().gap_1();
        Some(if from_user { footer.children(reply).children(time_label(time)) } else { footer.children(time_label(time)).children(reply).children(speak) })
    }

    /// The text of a user or assistant message as the host sent it, and whether the person wrote it.
    fn message_text(&self, id: &str, cx: &App) -> Option<(bool, String)> {
        self.state.read(cx).chat().items().iter().find(|item| item.id == id).and_then(|item| match item.kind.as_str() {
            "user" => Some((true, item.text.clone().unwrap_or_default())),
            "assistant" => Some((false, item.text.clone().unwrap_or_default())),
            _ => None,
        })
    }

    /// Puts a quote of the message above the composer and gives the composer the keyboard. With `part`, the selected text of that
    /// message is quoted when there is one; otherwise the whole message is.
    fn quote(&mut self, message: &str, part: bool, window: &mut Window, cx: &mut Context<Self>) {
        let Some((from_user, whole)) = self.message_text(message, cx) else { return };
        let picked = part
            .then(|| self.select.borrow().selected_text())
            .flatten()
            .filter(|(id, _)| &**id == message)
            .map(|(_, text)| text.trim().to_string())
            .filter(|text| !text.is_empty());
        let sender = if from_user { "You".to_string() } else { self.state.read(cx).chrome.pet_name.clone() };
        self.reply = Some(ReplyDraft { item_id: message.to_string(), sender, text: picked.clone().unwrap_or(whole), selection: picked });
        self.menu = None;
        self.select.borrow_mut().clear();
        let input = self.input.read(cx).focus_handle(cx);
        window.focus(&input, cx);
        cx.notify();
    }

    /// The "Ask about this" button: quotes the selected text.
    fn ask_about_selection(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let message = self.select.borrow().selected_text().map(|(message, _)| message.to_string());
        if let Some(message) = message {
            self.quote(&message, true, window, cx);
        }
    }

    /// The menu's Copy: the selection when it is in that message, else the whole message as the host sent it.
    fn copy_message(&mut self, message: &str, cx: &mut Context<Self>) {
        let selected = self.select.borrow().selected_text().filter(|(id, _)| &**id == message).map(|(_, text)| text);
        if let Some(text) = selected.or_else(|| self.message_text(message, cx).map(|(_, text)| text)) {
            cx.write_to_clipboard(ClipboardItem::new_string(text));
        }
        self.menu = None;
        cx.notify();
    }

    /// Opens the menu of `message` at the pointer.
    fn open_menu(&mut self, message: &str, at: Point<Pixels>, cx: &mut Context<Self>) {
        self.menu = Some(RowMenu { message: message.to_string(), at });
        cx.notify();
    }

    /// The "Ask about this" button near the end of the selection: shown when something is selected and no press is held, and
    /// while the end of the selection is on screen. It sits where the Mac puts it, 70 right of the end and 24 below it. The layer
    /// places it while the window prepaints, after the messages have registered where they are, so it follows a scroll at once.
    fn ask_layer(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let (select, foot, view) = (self.select.clone(), self.foot, cx.entity());
        canvas(
            move |bounds, window, cx| {
                let end = {
                    let select = select.borrow();
                    if select.dragging() || !select.has_selection() {
                        return None;
                    }
                    // Only a user or assistant message can be quoted, not a tool step.
                    let (message, _) = select.selected_text()?;
                    view.read(cx).message_text(&message, cx)?;
                    select.end_position()?
                };
                if end.y < bounds.top() || end.y > bounds.bottom() - foot {
                    return None;
                }
                let at = |value: Pixels| f32::from(value);
                let (x, y) = ironpet_shell_core::text_selection::ask_button_centre(
                    (at(end.x), at(end.y)),
                    (at(bounds.left()), at(bounds.top())),
                    (at(bounds.size.width), at(bounds.size.height)),
                );
                let origin = point(bounds.left() + px(x - ASK_WIDTH / 2.0), bounds.top() + px(y - ASK_HEIGHT / 2.0));
                let extent = size(px(ASK_WIDTH), px(ASK_HEIGHT));
                let p = ui::palette();
                let mut button = ui::claims_press(div().id("ask-about-selection"))
                    .debug_selector(|| "ask-about-selection".to_string())
                    .size_full()
                    .flex()
                    .items_center()
                    .justify_center()
                    .gap_1p5()
                    .rounded_full()
                    .bg(ui::composer_fill())
                    .border_1()
                    .border_color(ui::composer_edge())
                    .shadow_md()
                    .text_size(crate::ui::tpx(11.5))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(rgb(p.text))
                    .cursor_pointer()
                    .child(gpui::svg().path("icons/reply.svg").size(px(12.0)).text_color(rgb(p.text)))
                    .child("Ask about this")
                    .on_click(move |_, window, cx| {
                        view.update(cx, |this, cx| this.ask_about_selection(window, cx));
                    })
                    .into_any_element();
                button.prepaint_as_root(origin, extent.map(gpui::AvailableSpace::Definite), window, cx);
                // A press on the button is its own: it does not clear the selection it quotes.
                select.borrow_mut().add_shield(Bounds::new(origin, extent));
                Some(button)
            },
            |_, button, window, cx| {
                if let Some(mut button) = button {
                    button.paint(window, cx);
                }
            },
        )
        .absolute()
        .size_full()
    }

    /// The right-click menu of a message: Reply, Ask about selection and Copy, at the pointer.
    fn row_menu(&self, menu: &RowMenu, cx: &mut Context<Self>) -> impl IntoElement {
        let item = |id: &'static str, label: &'static str| {
            div()
                .id(id)
                .debug_selector(|| id.to_string())
                .flex()
                .items_center()
                .h(px(24.0))
                .px_1p5()
                .rounded(px(5.0))
                .text_size(crate::ui::tpx(13.0))
                .cursor_pointer()
                .hover(|s| s.bg(ui::hover_fill()))
                .child(label)
        };
        let (reply_id, ask_id, copy_id) = (menu.message.clone(), menu.message.clone(), menu.message.clone());
        let from_user = self.message_text(&menu.message, cx).is_none_or(|(user, _)| user);
        let speak = row_buttons(&menu.message, from_user, self.voice.can_speak()).speak.then(|| {
            let (id, reading) = (menu.message.clone(), self.voice.reading_item().as_deref() == Some(menu.message.as_str()));
            item("menu-speak", if reading { "Stop Reading" } else { "Read Aloud" }).on_click(cx.listener(move |this, _, _, cx| {
                this.menu = None;
                this.toggle_reading(&id, cx);
            }))
        });
        let panel = div()
            .id("row-menu")
            .occlude()
            .w(px(190.0))
            .p_1()
            .flex()
            .flex_col()
            .rounded(px(8.0))
            .bg(ui::popover_bg())
            .border_1()
            .border_color(ui::popover_edge())
            .shadow_lg()
            .text_color(rgb(ui::palette().text))
            .child(item("menu-reply", "Reply").on_click(cx.listener(move |this, _, window, cx| this.quote(&reply_id, false, window, cx))))
            .child(item("menu-ask", "Ask about selection").on_click(cx.listener(move |this, _, window, cx| this.quote(&ask_id, true, window, cx))))
            .child(item("menu-copy", "Copy").on_click(cx.listener(move |this, _, _, cx| this.copy_message(&copy_id, cx))))
            .children(speak);
        let close = |this: &mut Self, _: &MouseDownEvent, _: &mut Window, cx: &mut Context<Self>| {
            this.menu = None;
            cx.notify();
        };
        div()
            .id("row-menu-backdrop")
            .absolute()
            .top_0()
            .left_0()
            .size_full()
            .occlude()
            .on_mouse_down(MouseButton::Left, cx.listener(close))
            .on_mouse_down(MouseButton::Right, cx.listener(close))
            .child(ui::overlay_at(menu.at, panel))
    }

    /// The pet's icon in a circle, as the Mac draws it in the header and beside each reply.
    /// The pet's face: its first idle frame, cut to the part the Mac shows. A paw until the sheet has loaded.
    fn avatar(&self, cx: &Context<Self>, size: f32) -> gpui::Div {
        let p = ui::palette();
        let state = self.state.read(cx);
        // With several pets the face is the selected pet's own; the single pet's sheet serves otherwise.
        let sheet = state.pets.selected().and_then(|id| state.faces.get(id)).or(state.sheet.as_ref());
        let face = sheet
            .and_then(|sheet| sheet.frames(&ironpet_shell_core::atlas::AtlasRow::idle())?.first().cloned());
        if let Some(face) = face {
            // The face is the 124 x 112 area at (34, 36) of a 192 x 208 frame.
            let scale = size / 124.0;
            return div()
                .flex_none()
                .relative()
                .size(px(size))
                .rounded_full()
                .overflow_hidden()
                .bg(gpui::rgba(if ui::mode() == ironpet_shell_core::theme::Mode::Light { 0x0000000f } else { 0xffffff0f }))
                .child(
                    gpui::img(face)
                        .absolute()
                        .left(px(-34.0 * scale))
                        .top(px((6.0 - 36.0) * scale))
                        .w(px(192.0 * scale))
                        .h(px(208.0 * scale)),
                );
        }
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

    /// A button for each "Connect <App>" link of a reply. It opens Settings, Connect apps, at that app's step.
    fn connect_buttons(&self, ix: usize, blocks: &[Block], cx: &mut Context<Self>) -> Vec<gpui::Stateful<gpui::Div>> {
        let p = ui::palette();
        blocks
            .iter()
            .filter_map(|block| match block {
                Block::Connect { label, slug } => Some((label.clone(), slug.clone())),
                _ => None,
            })
            .map(|(label, slug)| {
                ui::button(SharedString::from(format!("connect-{ix}-{slug}")), label, p.accent)
                    .mt_1()
                    .on_click(cx.listener(move |_, _, _, cx| cx.emit(ConnectApp(slug.clone()))))
            })
            .collect()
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
                        .bg(crate::ui::field_fill())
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
    /// An attached file inside the message field, as the Mac draws it: a small picture, or a file's icon and name, with a round
    /// button on its corner that removes it. It is faint while it uploads and has a red edge when that failed. A click opens the file.
    fn thumbnail(&self, ix: usize, chip: &Chip, cx: &mut Context<Self>) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        let key = chip.key;
        let entry = self.thumbnails.get(&(self.shown.clone().unwrap_or_default(), key));
        let body = match entry.and_then(|(_, picture)| picture.as_ref()) {
            // Every picture is the same square, cropped to fill it, whatever its own size. The box clips what the picture draws, so a large
            // one cannot run down over the text.
            Some(Picture::Ready(picture)) => div()
                .size(px(THUMBNAIL))
                .flex_none()
                .overflow_hidden()
                .rounded(px(8.0))
                .child(gpui::img(picture.clone()).size_full().object_fit(gpui::ObjectFit::Cover))
                .into_any_element(),
            Some(Picture::Loading) => div().size(px(THUMBNAIL)).into_any_element(),
            _ => div()
                .h(px(THUMBNAIL))
                .pl_2()
                .pr(px(22.0))
                .flex()
                .items_center()
                .gap_1p5()
                .text_size(crate::ui::tpx(11.5))
                .child(gpui::svg().path("icons/dash-doc.svg").flex_none().size(px(26.0)).text_color(rgb(p.muted)))
                .child(div().max_w(px(160.0)).truncate().child(SharedString::from(shorten_name(&chip.name, 28))))
                .into_any_element(),
        };
        let path = entry.map(|(path, _)| path.clone());
        div()
            .id(("attached-file", ix))
            .debug_selector(move || format!("attached-file-{ix}"))
            .relative()
            .flex_none()
            .rounded(px(8.0))
            .bg(ui::field_fill())
            .cursor_pointer()
            .on_click(cx.listener(move |this, _, _, cx| {
                cx.stop_propagation();
                if let Some(path) = &path {
                    this.open_or_show(path);
                    cx.notify();
                }
            }))
            .child(div().when(chip.state == FileState::Uploading, |d| d.opacity(0.5)).child(body))
            // The edge lies over the picture, so it takes no room.
            .child(div().absolute().inset_0().rounded(px(8.0)).border_1().border_color(match chip.state {
                FileState::Failed(_) => rgb(p.bad),
                _ => ui::composer_edge(),
            }))
            .child(
                div()
                    .id(("remove-file", ix))
                    .absolute()
                    .top(px(2.0))
                    .right(px(2.0))
                    .size(px(15.0))
                    .flex()
                    .items_center()
                    .justify_center()
                    .rounded_full()
                    .bg(gpui::rgba(0x000000a8))
                    .cursor_pointer()
                    .child(gpui::svg().path("icons/x.svg").size(px(9.0)).text_color(rgb(0xffffff)))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        cx.stop_propagation();
                        this.attachments.remove(key);
                        let pet = this.shown.clone().unwrap_or_default();
                        this.thumbnails.remove(&(pet, key));
                        this.attach_error = None;
                        cx.notify();
                    })),
            )
    }

    /// The chat settings popover, hung from the header button's bottom right corner by `ui::dropdown`: the project, agent, model and mode the host offers, and a link to Settings.
    fn popover_panel(&self, model: &OptionsModel, room: f32, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let mut panel = div()
            .id("chat-popover")
            .debug_selector(|| "chat-popover".to_string())
            .occlude()
            .w(px(360.0))
            // Never taller than the room under the button, so a short window scrolls the panel and does not push it over the button.
            .max_h(px(room.clamp(120.0, 560.0)))
            .overflow_y_scroll()
            .p_3()
            .flex()
            .flex_col()
            .gap_3()
            .rounded(px(12.0))
            .bg(crate::ui::popover_bg())
            .border_1()
            .border_color(crate::ui::popover_edge())
            .shadow_lg()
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
                    // A row with the current choice. A click lists the others under it.
                    let label = section.label;
                    let open = self.open_section == Some(label) && !section.locked;
                    let chosen = section.choices.iter().find(|c| c.chosen);
                    let detail = chosen.map(|c| c.detail.clone()).filter(|d| !d.is_empty() && !open);
                    let current = chosen.map(|c| c.label.clone()).unwrap_or_else(|| "Choose\u{2026}".into());
                    ix += 1;
                    if let Some(text) = section.unavailable {
                        // The row says why it cannot be used, and the tooltip says what the agent lacks.
                        let tooltip = section.unavailable_tooltip.unwrap_or_default();
                        panel = panel.child(
                            div()
                                .flex()
                                .flex_col()
                                .gap_1p5()
                                .child(div().text_xs().font_weight(FontWeight::SEMIBOLD).text_color(rgb(p.muted)).child(section.label))
                                .child(
                                    div()
                                        .id(("section", ix))
                                        .debug_selector(move || format!("chat-section-{label}"))
                                        .flex()
                                        .items_center()
                                        .h(px(28.0))
                                        .px_2p5()
                                        .rounded(px(7.0))
                                        .bg(crate::ui::popover_picker())
                                        .text_size(crate::ui::tpx(13.0))
                                        .text_color(rgb(p.muted))
                                        .tooltip(ui::tooltip(tooltip))
                                        .child(text),
                                ),
                        );
                        continue;
                    }
                    let row = div()
                                .id(("section", ix))
                                .debug_selector(move || format!("chat-section-{label}"))
                                .flex()
                                .items_center()
                                .gap_2()
                                .h(px(28.0))
                                .px_2p5()
                                .text_size(crate::ui::tpx(13.0))
                                .when(section.locked, |d| d.opacity(0.5))
                                .when(!section.locked, |d| {
                                    d.cursor_pointer().on_click(cx.listener(move |this, _, _, cx| {
                                        this.open_section = (!open).then_some(label);
                                        cx.notify();
                                    }))
                                })
                                .child(div().flex_1().min_w_0().truncate().child(SharedString::from(current)))
                                .child(gpui::svg().path("icons/chevron-updown.svg").size(px(12.0)).flex_none().text_color(rgb(p.muted)));
                    // The choices float under the row, over the popover, so the rows below keep their places.
                    let mut choices_panel = None;
                    if open {
                        let mut choices = div()
                            .id(("choices", ix))
                            .debug_selector(|| "chat-choices".to_string())
                            .w(px(336.0))
                            .max_h(px(220.0))
                            .overflow_y_scroll()
                            .p_1()
                            .rounded(px(8.0))
                            .bg(crate::ui::popover_bg())
                            .border_1()
                            .border_color(crate::ui::popover_edge())
                            .shadow_md()
                            .flex()
                            .flex_col();
                        // The folders are the server's. On another computer they are not folders here.
                        let remote_hint = (section.label == "Project")
                            .then(|| self.state.read(cx).setup.as_ref())
                            .flatten()
                            .and_then(|setup| ironpet_shell_core::where_is::path_field_hint(setup.same_computer(), &setup.host_name));
                        if let Some(hint) = remote_hint {
                            choices = choices.child(div().px_2().py_1().child(ui::muted(hint).whitespace_normal()));
                        }
                        for (position, pick) in section.choices.iter().enumerate() {
                            ix += 1;
                            let change = pick.change.clone();
                            if position == 1 && section.divider_after_first {
                                choices = choices.child(div().flex_none().h(px(1.0)).my_1().bg(ui::divider()));
                            }
                            choices = choices.child(
                                div()
                                    .id(("option", ix))
                                    .flex_none()
                                    .flex()
                                    .items_center()
                                    .gap_1p5()
                                    .min_h(px(26.0))
                                    .px_1p5()
                                    .rounded(px(5.0))
                                    .cursor_pointer()
                                    .hover(|s| s.bg(crate::ui::hover_fill()))
                                    .child(div().w(px(14.0)).flex_none().when(pick.chosen, |d| {
                                        d.child(gpui::svg().path("icons/check.svg").size(px(12.0)).text_color(rgb(p.text)))
                                    }))
                                    .child(
                                        div()
                                            .flex_1()
                                            .min_w_0()
                                            .child(div().truncate().text_size(crate::ui::tpx(13.0)).child(SharedString::from(pick.label.clone())))
                                            .when(!pick.detail.is_empty(), |d| {
                                                d.child(
                                                    div().truncate().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(SharedString::from(pick.detail.clone())),
                                                )
                                            }),
                                    )
                                    .on_click(cx.listener(move |this, _, _, cx| this.choose_option(change.clone(), cx))),
                            );
                        }
                        choices_panel = Some(choices.into_any_element());
                    }
                    let close_section = cx.entity().downgrade();
                    let chips = div()
                        .flex()
                        .flex_col()
                        .rounded(px(7.0))
                        // The Mac groups the pickers on a slightly lighter block, with no fill or frame of their own.
                        .bg(crate::ui::popover_picker())
                        .child(ui::dropdown(("choices-overlay", ix), row, ui::Edge::Left, choices_panel, move |_, app| {
                            let _ = close_section.update(app, |this, cx| {
                                this.open_section = None;
                                cx.notify();
                            });
                        }));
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
                            .children(detail.map(ui::muted))
                            .children(section.help.map(|help| ui::muted(help).whitespace_normal())),
                    );
                }
                // The Mac's second card keeps this row after Mode: the switch, and what it does under it.
                let auto_send = self.state.read(cx).send_after_dictation;
                panel = panel.child(
                    div()
                        .flex()
                        .flex_col()
                        .gap_1p5()
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .gap_2()
                                .min_h(px(28.0))
                                .px_2p5()
                                .rounded(px(7.0))
                                .bg(crate::ui::popover_picker())
                                .text_size(crate::ui::tpx(13.0))
                                .child(div().flex_1().min_w_0().truncate().child("Send voice notes automatically"))
                                .child(ui::switch("send-after-dictation", auto_send, true).debug_selector(|| "send-after-dictation".to_string()).on_click(cx.listener(move |this, _, _, cx| {
                                    this.state.update(cx, |state, cx| state.set_send_after_dictation(!auto_send, cx));
                                    cx.notify();
                                }))),
                        )
                        .child(ui::muted(ironpet_shell_core::chat_options::SEND_AFTER_DICTATION_HELP).whitespace_normal()),
                );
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
        panel.child(
            div().flex().child(
                ui::button("popover-settings", "Open Settings", p.text).bg(crate::ui::popover_button()).on_click(cx.listener(|this, _, _, cx| {
                    this.popover = None;
                    cx.emit(OpenSettings);
                    cx.notify();
                })),
            ),
        )
    }
}

impl Focusable for ChatView {
    fn focus_handle(&self, cx: &gpui::App) -> FocusHandle {
        self.input.read(cx).focus_handle(cx)
    }
}

/// A round button beside the message field.
/// A solid base for what floats over the messages, so its text does not mix with theirs.
fn over_messages() -> gpui::Div {
    div().block_mouse_except_scroll().rounded(px(10.0)).bg(ui::popover_bg())
}

fn round_button(id: &'static str, icon: &'static str) -> gpui::Stateful<gpui::Div> {
    div()
        .id(id)
        .block_mouse_except_scroll()
        .flex_none()
        .size(px(36.0))
        .flex()
        .items_center()
        .justify_center()
        .rounded_full()
        .bg(ui::composer_fill())
        .border_1()
        .border_color(ui::composer_edge())
        .cursor_pointer()
        .hover(|s| s.bg(ui::field_hover_fill()))
        .child(gpui::svg().path(icon).size(px(18.0)).text_color(rgb(ui::palette().muted)))
}

/// Three dots that fade one after the other while the pet works and has said nothing yet.
fn typing_dots() -> gpui::Div {
    use gpui::AnimationExt as _;
    let dots = (0..3usize).map(|ix| {
        div().size(px(6.0)).rounded_full().bg(rgb(ui::palette().text)).with_animation(
            ("typing-dot", ix),
            gpui::Animation::new(std::time::Duration::from_millis(1300)).repeat(),
            move |dot, t| {
                let phase = (t + 1.0 - ix as f32 / 3.0).fract();
                dot.opacity(0.35 + 0.65 * (0.5 - 0.5 * (phase * std::f32::consts::TAU).cos()))
            },
        )
    });
    div().debug_selector(|| "typing-dots".to_string()).flex().items_center().gap(px(6.0)).px_3().h(px(24.0)).rounded_full().bg(ui::hover_fill()).children(dots)
}

impl Render for ChatView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        // The pieces of text register again as the frame is prepainted.
        self.select.borrow_mut().begin_frame();
        let selectable = Select { state: self.select.clone(), view: cx.entity().downgrade(), copied: self.copied.clone(), images: self.server_images.clone() };
        self.sync_forms(cx);
        let (rows, approvals, title, status, runtime_card, typing) = {
            let state = self.state.read(cx);
            let chat = state.chat();
            let mut rows = transcript::rows(chat.items(), self.offset(), &mut self.markdown, self.shown.as_deref().unwrap_or(""));
            for (n, pending) in chat.pending().iter().enumerate() {
                rows.push(Row::User {
                    id: format!("pending-{n}"),
                    text: pending.shown_text(),
                    time: None,
                    reply: None,
                });
            }
            let title = state
                .chat_title()
                .or_else(|| chat.agent_name().map(str::to_string))
                .unwrap_or_else(|| "ironpet".into());
            let typing = chat.running()
                && chat.approvals().is_empty()
                && chat.forms().is_empty()
                && !matches!(rows.last(), Some(Row::Assistant { .. } | Row::Widget { .. }));
            let status: SharedString = if self.screen_permission {
                SCREEN_PERMISSION_NOTICE.into()
            } else if let Some(error) = self.attach_error.clone() {
                error.into()
            } else if let Some(error) = self.attachments.error() {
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
            } else {
                "".into()
            };
            (
                rows,
                chat.approvals().to_vec(),
                title,
                status,
                chat.runtime().map(|offer| (offer.clone(), state.runtime_error.clone())),
                typing,
            )
        };
        self.sync_widgets(cx);
        self.follow(&rows, typing);
        let marker = self.hold_place(window);
        let has_text = !self.input.read(cx).text().trim().is_empty()
            || !self.attachments.ready().is_empty();
        let chips = self.attachments.chips().to_vec();
        let popover = self.popover.clone();
        let running = self.state.read(cx).chat().running();
        let voice_bar = self.voice_bar();
        let background = self.shown_background(cx);
        self.load_pictures(&rows, cx);
        self.load_server_images(&rows, cx);
        self.load_owner(&rows, cx);

        let mut transcript = div()
            .id("transcript")
            .debug_selector(|| "chat-transcript".to_string())
            .key_context("ChatTranscript")
            .track_focus(&self.transcript_focus)
            .on_action(cx.listener(Self::copy_selection))
            .on_action(cx.listener(Self::select_all_text))
            .on_action(cx.listener(Self::clear_selection))
            .absolute()
            .size_full()
            .overflow_y_scroll()
            // A sideways swipe over the messages must not scroll them up or down.
            .restrict_scroll_to_axis()
            .track_scroll(&self.scroll)
            // The title bar floats over the messages, so the first row starts below it and scrolls up under it.
            .pt(crate::ui::under_header(12.0))
            // The composer floats over the messages. At the end the last row stands clear of it as far as on the Mac.
            .pb(self.foot + if typing { TYPING_GAP } else { END_GAP })
            .px(crate::ui::gutter(14.0))
            .flex()
            .flex_col()
            .gap_4();
        for (ix, row) in rows.iter().enumerate() {
            if let Some((_, top)) = marker.filter(|(at, _)| *at == ix) {
                // Takes no room: its margin undoes the gap. It sits where the top of the view has to be for this row to stay in place.
                transcript = transcript.child(div().flex_none().relative().top(-top).h(px(0.0)).mb(-gpui::rems(1.0)));
            }
            transcript = transcript.child(match row {
                Row::User { id, text, time, reply } => {
                    let shown = SharedString::from(text.clone());
                    let body: gpui::AnyElement = if is_pending(id) {
                        shown.into_any_element()
                    } else {
                        SelectableText::new(
                            format!("chat-{id}-text"),
                            StyledText::new(shown.clone()),
                            shown,
                            Rc::new(Vec::new()),
                            PieceKey::new(id.as_str(), &[0]),
                            PieceKind::Text,
                            self.select.clone(),
                            bubble_selection_colour(),
                        )
                        .into_any_element()
                    };
                    div()
                        .id(SharedString::from(format!("row-{id}")))
                        .flex_none()
                        .w_full()
                        .flex()
                        .flex_col()
                        .items_end()
                        .gap_0p5()
                        .on_hover(self.hover_listener(id, cx))
                        .when(!is_pending(id), |row| {
                            let id = id.clone();
                            row.on_mouse_down(MouseButton::Right, cx.listener(move |this, event: &MouseDownEvent, _, cx| this.open_menu(&id, event.position, cx)))
                        })
                        .child(
                            div()
                                .max_w(px(560.0))
                                .px_3()
                                .py_1p5()
                                .rounded(px(16.0))
                                .bg(rgb(p.accent))
                                .text_size(crate::ui::tpx(13.0))
                                .text_color(rgb(p.on_accent))
                                .whitespace_normal()
                                .flex()
                                .flex_col()
                                .gap(px(4.0))
                                .children(reply.as_ref().map(sent_quote))
                                .child(div().child(body)),
                        )
                        .children(self.row_footer(id, true, time.clone(), cx))
                        .into_any_element()
                }
                Row::Assistant { id, blocks, time } => div()
                    .id(SharedString::from(format!("row-{id}")))
                    .flex_none()
                    .w_full()
                    .flex()
                    .gap_2()
                    .on_hover(self.hover_listener(id, cx))
                    .on_mouse_down(MouseButton::Right, {
                        let id = id.clone();
                        cx.listener(move |this, event: &MouseDownEvent, _, cx| this.open_menu(&id, event.position, cx))
                    })
                    .child(self.avatar(cx, 20.0))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .max_w(gpui::relative(0.7))
                            .flex()
                            .flex_col()
                            .gap_0p5()
                            .child(blocks_view_selectable(&without_connect(blocks), window, &format!("chat-{id}"), &selectable, id))
                            .children(self.connect_buttons(ix, blocks, cx))
                            .children(self.row_footer(id, false, time.clone(), cx)),
                    )
                    .into_any_element(),
                Row::Widget { id, title, time, .. } => {
                    let row = self.widget_row(id, title.as_deref(), time.clone(), window, cx);
                    row.on_mouse_down(MouseButton::Right, {
                        let id = id.clone();
                        cx.listener(move |this, event: &MouseDownEvent, _, cx| this.open_menu(&id, event.position, cx))
                    })
                    .into_any_element()
                }
                Row::Tools { id, steps } => self.tool_row(ix, id, steps, window, cx).into_any_element(),
                Row::Attachment { id, name, is_image, time } => self.attachment_row(id, name, *is_image, time.clone(), cx).into_any_element(),
                Row::Form { id, message, skipped, lines } => self.form_record(id, message, *skipped, lines).into_any_element(),
                Row::Error { text, .. } => div()
                    .flex_none()
                    .w_full()
                    .text_sm()
                    .text_color(rgb(p.bad))
                    .whitespace_normal()
                    .child(SharedString::from(text.clone()))
                    .into_any_element(),
            });
        }

        if typing {
            transcript = transcript.child(div().flex_none().flex().items_center().gap_2().child(self.avatar(cx, 24.0)).child(typing_dots()));
        }

        let ask = format!("Ask {}\u{2026}", self.state.read(cx).chrome.pet_name);
        self.input.update(cx, |input, cx| input.set_placeholder(ask, cx));
        let view = cx.entity().downgrade();
        let foot_now = self.foot;
        let side = crate::ui::gutter_for(840.0, 12.0);
        let shown_forms = self.state.read(cx).chat().forms().to_vec();
        let shows_agent = self.state.read(cx).pets.selected_agent().is_some();
        let foot = div()
            .flex()
            .flex_col()
            .children(approvals.iter().enumerate().map(|(ix, a)| {
                div().px(side).pb_2().child(over_messages().child(self.approval_card(ix, a, cx)))
            }))
            .children(shown_forms.iter().enumerate().map(|(ix, f)| {
                div().px(side).pb_2().child(over_messages().child(self.form_card(ix, f, shows_agent, cx)))
            }))
            .children(runtime_card.map(|(offer, error)| {
                div().px(side).pb_2().child(over_messages().child(crate::ui::runtime_card(
                    &offer,
                    error.as_deref(),
                    cx.listener(|this, _, _, cx| {
                        this.state.update(cx, |state, cx| state.install_runtime(cx));
                    }),
                )))
            }))
            .children(self.background_capsule(&background, cx).map(|capsule| div().flex().flex_col().px(side).pb_2().child(capsule)))
            .when(!status.is_empty(), |col| {
                col.child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .px(side)
                        .pb_1p5()
                        .child(over_messages().min_w_0().px_2().py_0p5().truncate().text_xs().text_color(rgb(p.muted)).child(status))
                        .when(self.screen_permission, |row| {
                            row.child(
                                div()
                                    .id("open-screen-recording")
                                    .debug_selector(|| "open-screen-recording".to_string())
                                    .flex_none()
                                    .px_2()
                                    .py_0p5()
                                    .rounded_md()
                                    .text_xs()
                                    .cursor_pointer()
                                    .text_color(rgb(p.accent))
                                    .child(SCREEN_PERMISSION_BUTTON)
                                    .on_click(cx.listener(|_, _, _, cx| cx.open_url(ironpet_shell_core::permissions::SCREEN_RECORDING_URL))),
                            )
                        }),
                )
            })
            .child(
                div()
                    .flex_none()
                    .flex()
                    .items_end()
                    .gap_2()
                    .mx(side)
                    .mb_3()
                    .child(if voice_bar.is_some() {
                        round_button("cancel-voice", "icons/x.svg")
                            .on_click(cx.listener(|this, _, _, cx| this.cancel_dictation(cx)))
                    } else {
                        round_button("attach", "icons/paperclip.svg")
                            .on_click(cx.listener(|this, _, _, cx| this.pick_files(cx)))
                    })
                    .child(
                        div()
                            .id("composer")
                            .debug_selector(|| "composer".to_string())
                            .block_mouse_except_scroll()
                            .relative()
                            .flex_1()
                            .min_w_0()
                            .min_h(px(36.0))
                            .flex()
                            .flex_col()
                            .justify_center()
                            .px(px(10.0))
                            .py(px(5.0))
                            .rounded(px(18.0))
                            .bg(ui::composer_fill())
                            .border_1()
                            .border_color(ui::composer_edge())
                            .text_size(crate::ui::tpx(13.5))
                            .line_height(crate::ui::tpx(18.0))
                            .text_color(rgb(p.text))
                            // A click anywhere on the bar, also outside the text, gives the field the keyboard.
                            .on_click(cx.listener(|this, _, window, cx| {
                                window.focus(&this.input.read(cx).focus_handle(cx), cx);
                            }))
                            .when_some(self.reply.clone(), |field, reply| {
                                field.child(
                                    div()
                                        .id("composer-quote")
                                        .flex()
                                        .items_start()
                                        .gap_1()
                                        .pb_1()
                                        .child(div().flex_1().min_w_0().child(reply_quote(&reply.sender, &reply.text, false)))
                                        .child(
                                            div()
                                                .id("reply-cancel")
                                                .debug_selector(|| "reply-cancel".to_string())
                                                .flex_none()
                                                .p_1()
                                                .cursor_pointer()
                                                .child(gpui::svg().path("icons/x.svg").size(px(12.0)).text_color(rgb(p.muted)))
                                                .on_click(cx.listener(|this, _, _, cx| {
                                                    cx.stop_propagation();
                                                    this.reply = None;
                                                    cx.notify();
                                                })),
                                        ),
                                )
                            })
                            .when(!chips.is_empty(), |field| {
                                let files: Vec<_> = chips.iter().enumerate().map(|(ix, chip)| self.thumbnail(ix, chip, cx)).collect();
                                field.child(div().flex_none().flex().flex_wrap().gap_1p5().pt_1().pb_1p5().children(files))
                            })
                            // The field stays while a recording covers it, so it keeps the keyboard and Escape cancels.
                            .child(div().min_w_0().pr(px(Self::capsule_room(self.composer_action(has_text, running)))).debug_selector(|| "composer-text".to_string()).when(voice_bar.is_some(), |d| d.opacity(0.0)).child(self.input.clone()))
                            .map(|field| match voice_bar {
                                Some(bar) => field.child(bar.absolute().left(px(4.0)).right(px(6.0)).bottom(px(3.0))),
                                None => field.child(self.send_button(has_text, running, cx)),
                            }),
                    )
                    .child(self.voice_button(cx)),
            );
        // The messages need to know how much room to leave under the last one. A new height is drawn in the next frame.
        let foot = div().absolute().bottom_0().left_0().w_full().child(foot).on_children_prepainted(move |bounds, _, cx| {
            let Some(height) = bounds.first().map(|b| b.size.height).filter(|h| *h != foot_now) else { return };
            let view = view.clone();
            cx.defer(move |cx| {
                let _ = view.update(cx, |this, cx| {
                    this.foot = height;
                    cx.notify();
                });
            });
        });
        div()
            .id("chat")
            .relative()
            .on_key_down(cx.listener(Self::key_down))
            .size_full()
            .flex()
            .flex_col()
            .text_color(rgb(p.text))
            .child(canvas(|_, _, _| (), {
                let view = cx.entity();
                move |_, _, window, _| {
                    // One set of listeners for the whole chat: a press may begin anywhere, and a drag goes on outside the text.
                    let (down, moved, up) = (view.clone(), view.clone(), view.clone());
                    window.on_mouse_event(move |event: &MouseDownEvent, phase, window, cx| {
                        if phase == gpui::DispatchPhase::Capture {
                            down.update(cx, |this, cx| this.text_down(event, window, cx));
                        }
                    });
                    window.on_mouse_event(move |event: &MouseMoveEvent, phase, _, cx| {
                        if phase == gpui::DispatchPhase::Capture {
                            moved.update(cx, |this, cx| this.text_move(event, cx));
                        }
                    });
                    window.on_mouse_event(move |event: &MouseUpEvent, phase, _, cx| {
                        if phase == gpui::DispatchPhase::Capture {
                            up.update(cx, |this, cx| this.text_up(event, cx));
                        }
                    });
                }
            }).absolute().size_full())
            .child(div().absolute().top_0().left_0().size_full().child(transcript).child(self.ask_layer(cx)).child(foot).when(self.new_below, |body| {
                body.child(
                    div().absolute().bottom(self.foot + px(8.0)).left_0().w_full().flex().justify_center().child(
                        over_messages()
                            .id("jump-to-latest")
                            .flex()
                            .items_center()
                            .gap_1p5()
                            .px_3()
                            .py_1p5()
                            .rounded_full()
                            .border_1()
                            .border_color(ui::composer_edge())
                            .shadow_md()
                            .text_size(crate::ui::tpx(11.5))
                            .font_weight(FontWeight::MEDIUM)
                            .cursor_pointer()
                            .child(gpui::svg().path("icons/arrow-down.svg").size(px(12.0)).text_color(rgb(p.text)))
                            .child("Jump to latest")
                            .on_click(cx.listener(|this, _, _, cx| {
                                this.to_end = true;
                                cx.notify();
                            })),
                    ),
                )
            }))
                        .child(
                // The Mac's chat uses the same title bar as every page.
                crate::ui::bar()
                    .absolute()
                    .top_0()
                    .left_0()
                    .w_full()
                    .gap_2()
                    .child(self.avatar(cx, 24.0))
                    .child(
                        div()
                            .text_size(crate::ui::tpx(15.0))
                            .font_weight(FontWeight::BOLD)
                            .child(SharedString::from(title)),
                    )
                    .child(div().flex_1())
                    .child({
                        let trigger = crate::ui::claims_press(div().id("chat-settings"))
                            .debug_selector(|| "chat-settings".to_string())
                            .p_1p5()
                            .rounded_md()
                            .cursor_pointer()
                            .when(popover.is_some(), |b| b.bg(crate::ui::hover_fill()))
                            .hover(|s| s.bg(crate::ui::hover_fill()))
                            .on_click(cx.listener(|this, _, _, cx| this.toggle_popover(cx)))
                            .child(
                                gpui::svg()
                                    .path("icons/sliders.svg")
                                    .size(px(18.0))
                                    .text_color(rgb(p.muted)),
                            );
                        let room = f32::from(window.viewport_size().height) - crate::ui::HEADER_HEIGHT - 16.0;
                        let panel = popover.as_ref().map(|model| self.popover_panel(model, room, cx).into_any_element());
                        let view = cx.entity().downgrade();
                        // The panel hangs from the button's bottom right corner. A press on the button is not "outside", so the
                        // button's own click closes the popover and does not reopen it.
                        crate::ui::dropdown("chat-popover-overlay", trigger, crate::ui::Edge::Right, panel, move |_, app| {
                            let _ = view.update(app, |this, cx| {
                                // A press on a picker's list is outside the panel's own box. The picker closes first.
                                if this.open_section.is_none() {
                                    this.popover = None;
                                    cx.notify();
                                }
                            });
                        })
                    }),
            )
            .children(self.menu.clone().map(|menu| self.row_menu(&menu, cx)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use gpui::{point, Modifiers, TestAppContext, VisualTestContext};
    use std::sync::mpsc::channel;
    use ironpet_shell_core::client::ClientError;

    #[test]
    fn a_picture_is_asked_for_again_only_after_a_refusal_and_five_times_at_most() {
        let refused = ClientError::Api { status: 429, code: "rate_limited".into(), message: String::new(), retry_after: Some(2) };
        assert_eq!(picture_retry(&refused, 0), Some(std::time::Duration::from_secs(2)));
        assert!(picture_retry(&refused, 4).is_some());
        assert_eq!(picture_retry(&refused, 5), None);
        let gone = ClientError::Api { status: 404, code: "not_found".into(), message: String::new(), retry_after: None };
        assert_eq!(picture_retry(&gone, 0), None, "a picture the host no longer has is not asked for again");
        assert_eq!(picture_retry(&ClientError::Transport("down".into()), 0), None);
    }

    #[test]
    fn the_picture_cache_key_includes_the_pet() {
        assert_ne!(picture_key(Some("a"), "m1"), picture_key(Some("b"), "m1"));
        assert_ne!(picture_key(Some("a"), "m1"), picture_key(None, "m1"));
        assert_ne!(picture_key(Some("a"), "1m"), picture_key(Some("a1"), "m"));
        assert_eq!(picture_key(Some("a"), "m1"), picture_key(Some("a"), "m1"));
    }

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

    #[gpui::test]
    fn a_second_click_on_the_settings_button_closes_the_popover(cx: &mut TestAppContext) {
        let (commands, _unused) = channel();
        let state = cx.new(|_| AppState::new(commands));
        let window = cx.add_window(|window, cx| ChatView::new(state.clone(), window, cx));
        let mut vcx = VisualTestContext::from_window(window.into(), cx);
        let open = |vcx: &mut VisualTestContext| window.update(vcx, |v, _, _| v.popover.is_some()).unwrap();
        let width = vcx.update(|window, _| window.viewport_size().width);
        // The settings button is at the right end of the 52 point header.
        let button = point(width - px(24.0), px(26.0));
        assert!(!open(&mut vcx));
        vcx.simulate_click(button, Modifiers::none());
        assert!(open(&mut vcx), "the first click opens it");
        // A click on an empty part of the panel leaves it open.
        vcx.simulate_click(point(width - px(20.0), px(52.0)), Modifiers::none());
        assert!(open(&mut vcx), "a click inside the panel does not close it");
        vcx.simulate_click(button, Modifiers::none());
        assert!(!open(&mut vcx), "the second click on the button closes it and does not open it again");
        vcx.simulate_click(button, Modifiers::none());
        assert!(open(&mut vcx), "a third click opens it again");
        // A click outside the panel closes it.
        vcx.simulate_click(point(px(60.0), px(300.0)), Modifiers::none());
        assert!(!open(&mut vcx), "a click outside closes it");
    }

    fn sample_options() -> ironpet_shell_core::chat_options::ChatOptions {
        use ironpet_shell_core::chat_options::{ChatOptions, Choice};
        let choice = |id: &str, name: &str| Choice { id: id.into(), name: name.into(), detail: String::new() };
        ChatOptions {
            agents: vec![choice("claude", "Claude Code"), choice("cursor", "Cursor")],
            models: vec![choice("sonnet", "Sonnet"), choice("opus", "Opus")],
            folders: vec![choice("/a/ironpet", "ironpet"), choice("/a/web", "web"), choice("/a/infra", "infra")],
            modes: vec![choice("default", "Ask before edits"), choice("plan", "Plan")],
            agent: Some("claude".into()),
            model: Some("sonnet".into()),
            mode: Some("plan".into()),
            folder: Some("/a/ironpet".into()),
            folder_label: "ironpet".into(),
            running: false,
            ..Default::default()
        }
    }

    #[gpui::test]
    fn the_project_picker_floats_over_the_popover_and_the_rows_below_keep_their_bounds(cx: &mut TestAppContext) {
        let (commands, _unused) = channel();
        let state = cx.new(|_| AppState::new(commands));
        let window = cx.add_window(|window, cx| ChatView::new(state.clone(), window, cx));
        let mut vcx = VisualTestContext::from_window(window.into(), cx);
        window.update(&mut vcx, |v, _, cx| {
            v.popover = Some(OptionsModel::with_options(sample_options()));
            cx.notify();
        })
        .unwrap();
        vcx.run_until_parked();
        let agent = vcx.debug_bounds("chat-section-Agent").expect("the Agent row is drawn");
        let (model, mode) = (vcx.debug_bounds("chat-section-Model").unwrap(), vcx.debug_bounds("chat-section-Mode").unwrap());
        let popover = vcx.debug_bounds("chat-popover").unwrap();
        let project = vcx.debug_bounds("chat-section-Project").unwrap();
        vcx.simulate_click(project.center(), Modifiers::none());
        vcx.run_until_parked();
        let list = vcx.debug_bounds("chat-choices").expect("the Project list opens");
        assert!(list.top() >= project.bottom(), "the list hangs under the Project row");
        assert!(list.top() < agent.top(), "and covers the rows below it");
        assert_eq!(vcx.debug_bounds("chat-section-Agent"), Some(agent), "the Agent row did not move");
        assert_eq!(vcx.debug_bounds("chat-section-Model"), Some(model));
        assert_eq!(vcx.debug_bounds("chat-section-Mode"), Some(mode));
        assert_eq!(vcx.debug_bounds("chat-popover"), Some(popover), "the popover kept its size");
        // Esc closes only the list. A second Esc closes the popover.
        vcx.simulate_keystrokes("escape");
        assert!(vcx.debug_bounds("chat-choices").is_none(), "Esc closed the list");
        assert!(vcx.debug_bounds("chat-popover").is_some(), "the popover stays");
        vcx.simulate_keystrokes("escape");
        assert!(vcx.debug_bounds("chat-popover").is_none(), "a second Esc closed the popover");
    }

    fn snapshot_with_background(body: serde_json::Value) -> ironpet_shell_core::models::ChatSnapshot {
        serde_json::from_value(serde_json::json!({ "items": [], "background": body })).unwrap()
    }

    fn two_running() -> serde_json::Value {
        serde_json::json!([
            {"id":"toolu_1","kind":"agent","title":"Explore the repo","state":"running","now":"Reading main.rs","steps":3,
             "started_at":"2026-12-26T10:00:00Z","can_stop":false,"stop_hint":"Subagents stop with the main agent."},
            {"id":"sh-1","kind":"shell","title":"npm run dev","state":"running","now":"ready on :3000",
             "started_at":"2026-12-26T10:00:00Z","can_stop":true,"lines":["a","b"]},
        ])
    }

    /// A chat window whose first chat holds `background`. The receiver sees what the window sends to the host.
    fn with_background(
        cx: &mut TestAppContext,
        background: serde_json::Value,
    ) -> (Entity<AppState>, gpui::WindowHandle<ChatView>, VisualTestContext, std::sync::mpsc::Receiver<crate::backend::Command>) {
        let (commands, received) = channel();
        let state = cx.new(|_| AppState::new(commands));
        state.update(cx, |state, _| state.pets.apply_snapshot(&None, snapshot_with_background(background)));
        let window = cx.add_window(|window, cx| ChatView::new(state.clone(), window, cx));
        let vcx = VisualTestContext::from_window(window.into(), cx);
        vcx.run_until_parked();
        (state, window, vcx, received)
    }

    /// At 1,400 px the title bar spans the window: its button sits 16 px from the right edge, while the messages and the message
    /// field stay in their 840 px column. The scroll area runs under the bar, so its top is the bar's top.
    #[gpui::test]
    fn the_title_bar_spans_the_window_and_the_messages_run_under_it(cx: &mut TestAppContext) {
        let (_state, _window, mut vcx, _received) = with_background(cx, serde_json::json!([]));
        crate::ui::set_content_width(1400.0);
        vcx.simulate_resize(gpui::size(px(1400.0), px(900.0)));
        vcx.run_until_parked();
        let bar = vcx.debug_bounds("title-bar").expect("the title bar is drawn");
        let button = vcx.debug_bounds("chat-settings").expect("the settings button is drawn");
        let composer = vcx.debug_bounds("composer").expect("the message field is drawn");
        let transcript = vcx.debug_bounds("chat-transcript").expect("the messages are drawn");
        assert_eq!(bar.size.width, px(1400.0), "the bar spans the window");
        assert_eq!(button.right(), px(1400.0 - 16.0), "the right-hand button is 16 px from the window's edge");
        assert!(composer.size.width <= px(840.0), "the message field stays in its column, it is {:?} wide", composer.size.width);
        assert!(composer.size.width < bar.size.width);
        assert_eq!(transcript.top(), bar.top(), "the messages scroll under the bar");
        crate::ui::set_content_width(0.0);
    }

    /// The settings popover hangs from the header button: its top is at or below the button's bottom, its right edge is within 4 px of
    /// the button's right edge, and it lies inside the window, in a narrow and in a wide window. A second press on the button closes it.
    #[gpui::test]
    fn the_settings_popover_hangs_from_its_button_at_any_window_width(cx: &mut TestAppContext) {
        for width in [900.0f32, 1400.0] {
            let (_state, window, mut vcx, _received) = with_background(cx, serde_json::json!([]));
            crate::ui::set_content_width(width);
            vcx.simulate_resize(gpui::size(px(width), px(900.0)));
            window
                .update(&mut vcx, |v, _, cx| {
                    v.popover = Some(OptionsModel::with_options(sample_options()));
                    cx.notify();
                })
                .unwrap();
            vcx.run_until_parked();
            let button = vcx.debug_bounds("chat-settings").expect("the settings button is drawn");
            let panel = vcx.debug_bounds("chat-popover").expect("the popover is drawn");
            assert!(panel.top() >= button.bottom(), "{width}: the popover starts under the button, {panel:?} vs {button:?}");
            assert!((panel.right() - button.right()).abs() <= px(4.0), "{width}: right edges line up, {panel:?} vs {button:?}");
            assert!(panel.left() >= px(0.0) && panel.right() <= px(width) && panel.bottom() <= px(900.0), "{width}: inside the window");
            vcx.simulate_click(button.center(), Modifiers::none());
            vcx.run_until_parked();
            assert!(vcx.debug_bounds("chat-popover").is_none(), "{width}: a second press on the button closes the popover");
            crate::ui::set_content_width(0.0);
        }
    }

    /// In a window shorter than the panel, the panel scrolls under the button and does not slide up over it.
    #[gpui::test]
    fn the_settings_popover_in_a_short_window_stays_under_its_button(cx: &mut TestAppContext) {
        let (_state, window, mut vcx, _received) = with_background(cx, serde_json::json!([]));
        crate::ui::set_content_width(780.0);
        vcx.simulate_resize(gpui::size(px(780.0), px(560.0)));
        window
            .update(&mut vcx, |v, _, cx| {
                v.popover = Some(OptionsModel::with_options(sample_options()));
                cx.notify();
            })
            .unwrap();
        vcx.run_until_parked();
        let button = vcx.debug_bounds("chat-settings").unwrap();
        let panel = vcx.debug_bounds("chat-popover").unwrap();
        assert!(panel.top() >= button.bottom(), "{panel:?} vs {button:?}");
        assert!(panel.bottom() <= px(560.0));
        crate::ui::set_content_width(0.0);
    }

    /// A chat holding one reply with a table of `columns` columns and a code block with a long line, in a 700 px window.
    fn with_wide_blocks(cx: &mut TestAppContext, columns: usize) -> (gpui::WindowHandle<ChatView>, VisualTestContext) {
        let header = (0..columns).map(|c| format!("column number {c}")).collect::<Vec<_>>().join(" | ");
        let rule = (0..columns).map(|_| "---").collect::<Vec<_>>().join(" | ");
        let row = (0..columns).map(|c| format!("a longish cell value {c}")).collect::<Vec<_>>().join(" | ");
        let text = format!("| {header} |\n| {rule} |\n| {row} |\n\n```\n{}\n```\n", "let long_line = call(argument_one, argument_two, argument_three, argument_four, argument_five, argument_six);");
        let snapshot: ironpet_shell_core::models::ChatSnapshot = serde_json::from_value(
            serde_json::json!({ "items": [{"id": "m1", "kind": "assistant", "text": text}] }),
        )
        .unwrap();
        let (commands, _received) = channel();
        let state = cx.new(|_| AppState::new(commands));
        state.update(cx, |state, _| state.pets.apply_snapshot(&None, snapshot));
        let window = cx.add_window(|window, cx| ChatView::new(state.clone(), window, cx));
        let mut vcx = VisualTestContext::from_window(window.into(), cx);
        vcx.simulate_resize(gpui::size(px(700.0), px(200.0)));
        vcx.run_until_parked();
        (window, vcx)
    }

    fn wheel(vcx: &mut VisualTestContext, over: gpui::Point<Pixels>, delta: gpui::Point<Pixels>, shift: bool) {
        vcx.simulate_event(gpui::ScrollEvent {
            position: over,
            delta: gpui::ScrollDelta::Pixels(delta),
            modifiers: Modifiers { shift, ..Modifiers::none() },
            touch_phase: gpui::TouchPhase::Moved,
            ..Default::default()
        });
        vcx.run_until_parked();
    }

    #[gpui::test]
    fn a_wide_table_and_code_block_scroll_sideways_and_vertical_scrolls_move_the_chat(cx: &mut TestAppContext) {
        let (window, mut vcx) = with_wide_blocks(cx, 8);
        for key in ["chat-m1-b0-table", "chat-m1-b1-code"] {
            let block = markdown::scroll_handle(key);
            assert!(block.max_offset().x > px(0.0), "{key} has something to scroll, its range is {:?}", block.max_offset());
            let over = block.bounds().center();
            let chat = window.update(&mut vcx, |v, _, _| v.scroll.clone()).unwrap();
            let (x0, y0) = (block.offset().x, chat.offset().y);
            wheel(&mut vcx, over, point(px(-40.0), px(0.0)), false);
            assert!(block.offset().x < x0, "{key} scrolls sideways for a sideways swipe");
            assert_eq!(chat.offset().y, y0, "{key}: a sideways swipe does not move the chat");
            let x1 = block.offset().x;
            // The chat opens at its end, so scrolling up (a positive delta) is what moves it.
            wheel(&mut vcx, over, point(px(0.0), px(30.0)), false);
            assert_eq!(block.offset().x, x1, "{key}: a vertical scroll leaves the block");
            assert!(chat.offset().y > y0, "{key}: a vertical scroll over the block moves the whole chat");
            let y1 = chat.offset().y;
            let over = block.bounds().center();
            wheel(&mut vcx, over, point(px(0.0), px(-30.0)), true);
            assert!(block.offset().x < x1, "{key}: Shift with a vertical scroll moves the block sideways");
            assert_eq!(chat.offset().y, y1, "{key}: and the chat stays");
        }
    }

    #[gpui::test]
    fn a_table_that_fits_is_as_wide_as_its_content(cx: &mut TestAppContext) {
        let (_window, _vcx) = with_wide_blocks(cx, 1);
        let table = markdown::scroll_handle("chat-m1-b0-table");
        assert_eq!(table.max_offset().x, px(0.0), "nothing to scroll");
        // A table that fits fills the reply's column. This is the width it had before the sideways scroll change (470.5 px at 700 px).
        assert_eq!(table.bounds().size.width, px(470.5));
    }

    fn centre(bounds: gpui::Bounds<Pixels>) -> gpui::Point<Pixels> {
        bounds.center()
    }

    fn click_on(vcx: &mut VisualTestContext, selector: &'static str) {
        let bounds = vcx.debug_bounds(selector).unwrap_or_else(|| panic!("{selector} is not on screen"));
        vcx.simulate_click(centre(bounds), Modifiers::none());
        vcx.run_until_parked();
    }

    fn list_open(window: gpui::WindowHandle<ChatView>, vcx: &mut VisualTestContext) -> bool {
        window.update(vcx, |v, _, _| v.background.open).unwrap()
    }

    #[gpui::test]
    fn two_running_items_show_a_capsule_and_a_click_lists_both_rows(cx: &mut TestAppContext) {
        let (_state, window, mut vcx, _rx) = with_background(cx, two_running());
        assert!(vcx.debug_bounds("background-capsule").is_some(), "the capsule shows");
        assert_eq!(vcx.debug_bounds("background-row-sh-1"), None, "the list starts closed");
        click_on(&mut vcx, "background-capsule");
        assert!(list_open(window, &mut vcx));
        assert!(vcx.debug_bounds("background-list").is_some());
        assert!(vcx.debug_bounds("background-row-toolu_1").is_some());
        assert!(vcx.debug_bounds("background-row-sh-1").is_some());
        let label = window
            .update(&mut vcx, |v, _, cx| v.shown_background(cx).capsule.label())
            .unwrap();
        assert_eq!(label, "2 running");
    }

    #[gpui::test]
    fn nothing_in_the_background_shows_no_capsule(cx: &mut TestAppContext) {
        let (state, _window, mut vcx, _rx) = with_background(cx, serde_json::json!([]));
        assert_eq!(vcx.debug_bounds("background-capsule"), None);
        // A finished item alone does not call for one either.
        state.update(&mut vcx, |state, cx| {
            state.pets.apply_snapshot(&None, snapshot_with_background(serde_json::json!([{"id":"d","state":"done"}])));
            cx.notify();
        });
        vcx.run_until_parked();
        assert_eq!(vcx.debug_bounds("background-capsule"), None);
    }

    #[gpui::test]
    fn an_open_row_has_stop_only_when_the_host_allows_it_and_stop_asks_the_host(cx: &mut TestAppContext) {
        use crate::backend::Command;
        let (_state, _window, mut vcx, rx) = with_background(cx, two_running());
        click_on(&mut vcx, "background-capsule");
        click_on(&mut vcx, "background-row-sh-1");
        assert!(vcx.debug_bounds("background-stop-sh-1").is_some(), "a stoppable item has Stop");
        click_on(&mut vcx, "background-row-toolu_1");
        assert_eq!(vcx.debug_bounds("background-stop-toolu_1"), None, "a subagent has the hint instead");
        assert!(vcx.debug_bounds("background-hint-toolu_1").is_some(), "the stop hint shows for an unstoppable unfinished item");
        assert_eq!(vcx.debug_bounds("background-hint-sh-1"), None, "a stoppable item shows no hint");
        click_on(&mut vcx, "background-stop-sh-1");
        match rx.try_recv() {
            Ok(Command::StopBackground { agent, id }) => assert_eq!((agent, id.as_str()), (None, "sh-1")),
            _ => panic!("Stop sends StopBackground"),
        }
    }

    #[gpui::test]
    fn a_click_on_a_row_opens_and_closes_it_and_keeps_the_list(cx: &mut TestAppContext) {
        let (_state, window, mut vcx, _rx) = with_background(cx, two_running());
        click_on(&mut vcx, "background-capsule");
        let open_rows = |vcx: &mut VisualTestContext| window.update(vcx, |v, _, _| v.background.expanded.len()).unwrap();
        click_on(&mut vcx, "background-row-sh-1");
        assert_eq!(open_rows(&mut vcx), 1);
        assert!(list_open(window, &mut vcx), "a click on a row keeps the list open");
        click_on(&mut vcx, "background-row-sh-1");
        assert_eq!(open_rows(&mut vcx), 0, "a second click closes the row");
        assert!(list_open(window, &mut vcx));
    }

    #[gpui::test]
    fn the_capsule_toggles_the_list_and_a_click_outside_closes_it(cx: &mut TestAppContext) {
        let (_state, window, mut vcx, _rx) = with_background(cx, two_running());
        click_on(&mut vcx, "background-capsule");
        assert!(list_open(window, &mut vcx));
        click_on(&mut vcx, "background-capsule");
        assert!(!list_open(window, &mut vcx), "the second click on the capsule closes it and does not open it again");
        click_on(&mut vcx, "background-capsule");
        assert!(list_open(window, &mut vcx));
        // The transcript, high in the window.
        vcx.simulate_click(point(px(40.0), px(80.0)), Modifiers::none());
        assert!(!list_open(window, &mut vcx), "a click outside closes it");
        click_on(&mut vcx, "background-capsule");
        assert!(list_open(window, &mut vcx), "the capsule opens it again after a click outside");
        click_on(&mut vcx, "background-row-sh-1");
        assert!(list_open(window, &mut vcx));
    }

    #[gpui::test]
    fn clear_finished_shows_only_with_a_finished_item_and_asks_the_host(cx: &mut TestAppContext) {
        use crate::backend::Command;
        let (state, _window, mut vcx, rx) = with_background(cx, two_running());
        click_on(&mut vcx, "background-capsule");
        assert_eq!(vcx.debug_bounds("background-clear"), None);
        state.update(&mut vcx, |state, cx| {
            let mut body = two_running();
            body.as_array_mut().unwrap().push(serde_json::json!({"id":"old","state":"done","title":"Old"}));
            state.pets.apply_snapshot(&None, snapshot_with_background(body));
            cx.notify();
        });
        vcx.run_until_parked();
        click_on(&mut vcx, "background-clear");
        assert!(matches!(rx.try_recv(), Ok(Command::ClearBackground { agent: None })));
    }

    #[gpui::test]
    fn opening_the_list_marks_a_failure_seen(cx: &mut TestAppContext) {
        let failed = serde_json::json!([{"id":"f","state":"failed"},{"id":"r","state":"running"}]);
        let (state, _window, mut vcx, _rx) = with_background(cx, failed);
        let capsule = |state: &Entity<AppState>, vcx: &mut VisualTestContext| {
            state.read_with(vcx, |s, _| s.chat().background().capsule())
        };
        assert_eq!(capsule(&state, &mut vcx), ironpet_shell_core::background_work::Capsule::Failed(1));
        click_on(&mut vcx, "background-capsule");
        assert_eq!(capsule(&state, &mut vcx), ironpet_shell_core::background_work::Capsule::Running(1));
    }

    #[gpui::test]
    fn the_list_stays_while_it_is_open_and_empty_and_says_nothing_ran(cx: &mut TestAppContext) {
        let (state, window, mut vcx, _rx) = with_background(cx, serde_json::json!([{"id":"d","state":"running"}]));
        click_on(&mut vcx, "background-capsule");
        state.update(&mut vcx, |state, cx| {
            state.pets.apply_snapshot(&None, snapshot_with_background(serde_json::json!([])));
            cx.notify();
        });
        vcx.run_until_parked();
        assert!(list_open(window, &mut vcx));
        assert!(vcx.debug_bounds("background-list").is_some(), "the empty list shows its text");
    }

    #[gpui::test]
    fn switching_the_pet_closes_the_list(cx: &mut TestAppContext) {
        use ironpet_shell_core::pet_records::PetRecord;
        let (state, window, mut vcx, _rx) = with_background(cx, two_running());
        let record = |id: &str, number: i64| PetRecord {
            id: id.into(),
            number,
            name: id.into(),
            pet: None,
            agent_cli: "claude".into(),
            model: None,
            instructions: String::new(),
            enabled: true,
        };
        state.update(&mut vcx, |state, cx| {
            state.pets.set_pets(ironpet_shell_core::pet_chats::sidebar_pets(&[record("agent-1", 1), record("agent-2", 2)]));
            state.pets.select("agent-1");
            cx.notify();
        });
        vcx.run_until_parked();
        click_on(&mut vcx, "background-capsule");
        assert!(list_open(window, &mut vcx));
        state.update(&mut vcx, |state, cx| {
            state.pets.select("agent-2");
            cx.notify();
        });
        vcx.run_until_parked();
        assert!(!list_open(window, &mut vcx), "the other pet's list starts closed");
        assert_eq!(vcx.debug_bounds("background-capsule"), None, "the other pet has no background work");
    }

    #[gpui::test]
    fn stop_and_clear_for_the_second_pet_carry_its_agent_id(cx: &mut TestAppContext) {
        use crate::backend::Command;
        use ironpet_shell_core::pet_records::PetRecord;
        let (state, _window, mut vcx, rx) = with_background(cx, serde_json::json!([]));
        let record = |id: &str, number: i64| PetRecord {
            id: id.into(),
            number,
            name: id.into(),
            pet: None,
            agent_cli: "claude".into(),
            model: None,
            instructions: String::new(),
            enabled: true,
        };
        state.update(&mut vcx, |state, cx| {
            state.pets.set_pets(ironpet_shell_core::pet_chats::sidebar_pets(&[record("agent-1", 1), record("agent-2", 2)]));
            state.pets.select("agent-2");
            let mut body = two_running();
            body.as_array_mut().unwrap().push(serde_json::json!({"id":"old","state":"done"}));
            state.pets.apply_snapshot(&Some("agent-2".to_string()), snapshot_with_background(body));
            cx.notify();
        });
        vcx.run_until_parked();
        click_on(&mut vcx, "background-capsule");
        click_on(&mut vcx, "background-row-sh-1");
        click_on(&mut vcx, "background-stop-sh-1");
        match rx.try_recv() {
            Ok(Command::StopBackground { agent, id }) => assert_eq!((agent.as_deref(), id.as_str()), (Some("agent-2"), "sh-1")),
            _ => panic!("Stop sends StopBackground"),
        }
        click_on(&mut vcx, "background-clear");
        match rx.try_recv() {
            Ok(Command::ClearBackground { agent }) => assert_eq!(agent.as_deref(), Some("agent-2")),
            _ => panic!("Clear finished sends ClearBackground"),
        }
    }

    #[gpui::test]
    fn resizing_keeps_the_message_in_view_where_it_is(cx: &mut TestAppContext) {
        cx.update(crate::text_input::bind_keys);
        let (commands, _unused) = channel();
        let state = cx.new(|_| AppState::new(commands));
        let items: Vec<_> = (0..40)
            .map(|n| {
                let text = "a sentence that wraps when the window gets narrower ".repeat(3 + n % 7);
                serde_json::json!({ "id": format!("m{n}"), "kind": if n % 3 == 0 { "user" } else { "assistant" }, "order": n, "text": text })
            })
            .collect();
        let snapshot = serde_json::from_value(serde_json::json!({ "items": items })).unwrap();
        state.update(cx, |state, _| {
            let key = state.pets.selected_key();
            state.pets.apply_snapshot(&key, snapshot);
        });
        let window = cx.add_window(|window, cx| ChatView::new(state.clone(), window, cx));
        let mut vcx = VisualTestContext::from_window(window.into(), cx);
        let resize = |width: f32, vcx: &mut VisualTestContext| {
            ui::set_content_width(width);
            vcx.simulate_resize(gpui::size(px(width), px(500.0)));
            vcx.run_until_parked();
        };
        resize(1000.0, &mut vcx);
        let scroll = window.update(&mut vcx, |v, _, _| v.scroll.clone()).unwrap();
        // At the end the chat stays at the end.
        resize(500.0, &mut vcx);
        assert!(scroll.max_offset().y > px(1000.0), "the chat scrolls");
        assert_eq!(scroll.offset().y, -scroll.max_offset().y);
        resize(1000.0, &mut vcx);
        assert_eq!(scroll.offset().y, -scroll.max_offset().y);
        // In the middle the first message in view stays where it is.
        scroll.set_offset(point(px(0.0), -scroll.max_offset().y / 2.0));
        window.update(&mut vcx, |_, _, cx| cx.notify()).unwrap();
        vcx.run_until_parked();
        let place = |vcx: &mut VisualTestContext, row: usize| {
            let marker = window.update(vcx, |v, _, _| v.marker_at).unwrap();
            let child = row + usize::from(marker.is_some_and(|m| row >= m));
            scroll.bounds_for_item(child).unwrap().top() + scroll.offset().y - scroll.bounds().top()
        };
        let row = (0..40).find(|r| place(&mut vcx, *r) >= px(0.0)).unwrap();
        let (before, offset) = (place(&mut vcx, row), scroll.offset().y);
        for width in [900.0, 800.0, 700.0, 600.0, 500.0, 650.0, 850.0, 1000.0] {
            resize(width, &mut vcx);
            let now = place(&mut vcx, row);
            assert!((now - before).abs() < px(1.0), "at {width} the message moved from {before:?} to {now:?}");
        }
        assert!((scroll.offset().y - offset).abs() < px(1.0), "back at the first width the chat is where it was");
        // The messages reach the bottom of the window, under the composer, and at the end the last one stands clear of it.
        assert_eq!(scroll.bounds().bottom(), px(500.0));
        scroll.scroll_to_bottom();
        window.update(&mut vcx, |_, _, cx| cx.notify()).unwrap();
        vcx.run_until_parked();
        let clear = |vcx: &mut VisualTestContext| {
            let foot = window.update(vcx, |v, _, _| v.foot).unwrap();
            let last = scroll.bounds_for_item(scroll.children_count() - 1).unwrap().bottom() + scroll.offset().y;
            (foot, px(500.0) - foot - last)
        };
        let (foot, room) = clear(&mut vcx);
        assert!((room - END_GAP).abs() < px(0.5), "{room:?} between the last message and the composer");
        // An attached picture makes the composer taller, and the chat stays at its end.
        let file = std::env::temp_dir().join(format!("ironpet-thumb-{}.png", std::process::id()));
        image::RgbaImage::new(60, 30).save(&file).unwrap();
        window.update(&mut vcx, |v, _, cx| v.attach_paths(vec![file.clone()], cx)).unwrap();
        vcx.run_until_parked();
        let _ = std::fs::remove_file(&file);
        let ready = window.update(&mut vcx, |v, _, _| matches!(v.thumbnails.values().next(), Some((_, Some(Picture::Ready(_)))))).unwrap();
        assert!(ready, "the picture is loaded from the disk");
        let (taller, room) = clear(&mut vcx);
        assert!(taller >= foot + px(48.0), "{foot:?} grew to {taller:?}");
        assert!((room - END_GAP).abs() < px(0.5), "{room:?} after attaching");
    }

    #[gpui::test]
    fn a_new_message_leaves_a_reader_further_up_alone_and_offers_a_jump(cx: &mut TestAppContext) {
        cx.update(crate::text_input::bind_keys);
        let (commands, _unused) = channel();
        let state = cx.new(|_| AppState::new(commands));
        let show = |count: usize, extra: &str, cx: &mut VisualTestContext| {
            let items: Vec<_> = (0..count)
                .map(|n| {
                    let text = format!("message {n} {}", if n + 1 == count { extra } else { "" });
                    serde_json::json!({ "id": format!("m{n}"), "kind": if n % 2 == 0 { "user" } else { "assistant" }, "order": n, "text": text })
                })
                .collect();
            let snapshot = serde_json::from_value(serde_json::json!({ "items": items })).unwrap();
            state.update(cx, |state, cx| {
                let key = state.pets.selected_key();
                state.pets.apply_snapshot(&key, snapshot);
                cx.notify();
            });
            cx.run_until_parked();
        };
        let window = cx.add_window(|window, cx| ChatView::new(state.clone(), window, cx));
        let mut vcx = VisualTestContext::from_window(window.into(), cx);
        ui::set_content_width(800.0);
        vcx.simulate_resize(gpui::size(px(800.0), px(500.0)));
        show(40, "", &mut vcx);
        let scroll = window.update(&mut vcx, |v, _, _| v.scroll.clone()).unwrap();
        let new_below = |vcx: &mut VisualTestContext| window.update(vcx, |v, _, _| v.new_below).unwrap();
        let at_end = || scroll.offset().y == -scroll.max_offset().y;
        assert!(at_end() && scroll.max_offset().y > px(500.0));
        // At the end the chat follows a new message and a reply that grows.
        show(42, "", &mut vcx);
        assert!(at_end());
        show(42, &"more words ".repeat(200), &mut vcx);
        assert!(at_end() && !new_below(&mut vcx));
        // Further up nothing moves, and the button shows.
        scroll.set_offset(point(px(0.0), px(-300.0)));
        window.update(&mut vcx, |_, _, cx| cx.notify()).unwrap();
        vcx.run_until_parked();
        assert!(!new_below(&mut vcx), "scrolling up alone shows no button");
        show(44, "", &mut vcx);
        assert_eq!(scroll.offset().y, px(-300.0));
        assert!(new_below(&mut vcx));
        // The button goes to the end and hides.
        let foot = window.update(&mut vcx, |v, _, _| v.foot).unwrap();
        vcx.simulate_click(point(px(400.0), px(500.0) - foot - px(20.0)), Modifiers::none());
        vcx.run_until_parked();
        assert!(at_end() && !new_below(&mut vcx));
    }
    /// A chat of 40 short messages in a 800 x 700 window, a draft of 40 lines in the composer, and the view of the chat.
    fn long_message_setup(cx: &mut TestAppContext) -> (Entity<AppState>, gpui::WindowHandle<ChatView>, VisualTestContext, gpui::ScrollHandle) {
        cx.update(crate::text_input::bind_keys);
        let (commands, rx) = channel();
        std::mem::forget(rx);
        let state = cx.new(|_| AppState::new(commands));
        let items: Vec<_> = (0..40)
            .map(|n| serde_json::json!({ "id": format!("m{n}"), "kind": if n % 2 == 0 { "user" } else { "assistant" }, "order": n, "text": format!("message {n}") }))
            .collect();
        let snapshot = serde_json::from_value(serde_json::json!({ "items": items })).unwrap();
        state.update(cx, |state, _| {
            let key = state.pets.selected_key();
            state.pets.apply_snapshot(&key, snapshot);
        });
        let window = cx.add_window(|window, cx| ChatView::new(state.clone(), window, cx));
        let mut vcx = VisualTestContext::from_window(window.into(), cx);
        ui::set_content_width(800.0);
        vcx.simulate_resize(gpui::size(px(800.0), px(700.0)));
        vcx.run_until_parked();
        let scroll = window.update(&mut vcx, |v, _, _| v.scroll.clone()).unwrap();
        (state, window, vcx, scroll)
    }

    /// The room between the end of the last message and the top of the composer. END_GAP when the chat is at its end.
    fn room_below_last(window: gpui::WindowHandle<ChatView>, vcx: &mut VisualTestContext, scroll: &gpui::ScrollHandle, height: f32) -> Pixels {
        let foot = window.update(vcx, |v, _, _| v.foot).unwrap();
        let last = scroll.bounds_for_item(scroll.children_count() - 1).unwrap().bottom() + scroll.offset().y;
        px(height) - foot - last
    }

    fn forty_lines() -> String {
        (0..40).map(|n| format!("line {n} of the message")).collect::<Vec<_>>().join("\n")
    }

    fn send_forty_lines(window: gpui::WindowHandle<ChatView>, vcx: &mut VisualTestContext) {
        window.update(vcx, |v, _, cx| v.type_draft(&forty_lines(), cx)).unwrap();
        vcx.run_until_parked();
        window.update(vcx, |v, _, cx| v.submit(cx)).unwrap();
        vcx.run_until_parked();
    }

    #[gpui::test]
    fn sending_a_long_message_from_the_end_shows_all_of_it(cx: &mut TestAppContext) {
        let (_state, window, mut vcx, scroll) = long_message_setup(cx);
        assert_eq!(scroll.offset().y, -scroll.max_offset().y, "the chat opens at its end");
        send_forty_lines(window, &mut vcx);
        assert_eq!(window.update(&mut vcx, |v, _, cx| v.draft(cx)).unwrap(), "", "the message was sent");
        assert_eq!(scroll.offset().y, -scroll.max_offset().y, "at the end");
        let room = room_below_last(window, &mut vcx, &scroll, 700.0);
        assert!((room - END_GAP).abs() < px(0.5), "{room:?} between the sent message and the composer");
    }

    #[gpui::test]
    fn sending_a_long_message_from_further_up_goes_to_the_end(cx: &mut TestAppContext) {
        let (_state, window, mut vcx, scroll) = long_message_setup(cx);
        scroll.set_offset(point(px(0.0), px(-300.0)));
        window.update(&mut vcx, |_, _, cx| cx.notify()).unwrap();
        vcx.run_until_parked();
        assert_eq!(scroll.offset().y, px(-300.0));
        send_forty_lines(window, &mut vcx);
        assert_eq!(scroll.offset().y, -scroll.max_offset().y, "at the end");
        let room = room_below_last(window, &mut vcx, &scroll, 700.0);
        assert!((room - END_GAP).abs() < px(0.5), "{room:?} between the sent message and the composer");
    }

    #[gpui::test]
    fn a_reply_that_streams_in_is_followed_unless_the_reader_scrolled_up(cx: &mut TestAppContext) {
        let (state, window, mut vcx, scroll) = long_message_setup(cx);
        let stream = |words: usize, vcx: &mut VisualTestContext| {
            let mut items: Vec<serde_json::Value> = (0..40)
                .map(|n| serde_json::json!({ "id": format!("m{n}"), "kind": if n % 2 == 0 { "user" } else { "assistant" }, "order": n, "text": format!("message {n}") }))
                .collect();
            items.push(serde_json::json!({ "id": "reply", "kind": "assistant", "order": 100, "text": "word ".repeat(words) }));
            let snapshot = serde_json::from_value(serde_json::json!({ "items": items })).unwrap();
            state.update(vcx, |state, cx| {
                let key = state.pets.selected_key();
                state.pets.apply_snapshot(&key, snapshot);
                cx.notify();
            });
            vcx.run_until_parked();
        };
        stream(20, &mut vcx);
        stream(400, &mut vcx);
        assert_eq!(scroll.offset().y, -scroll.max_offset().y, "the chat follows the reply");
        stream(800, &mut vcx);
        assert_eq!(scroll.offset().y, -scroll.max_offset().y, "and keeps following");
        scroll.set_offset(point(px(0.0), px(-300.0)));
        window.update(&mut vcx, |_, _, cx| cx.notify()).unwrap();
        vcx.run_until_parked();
        stream(1200, &mut vcx);
        assert_eq!(scroll.offset().y, px(-300.0), "the reader who scrolled up stays where they put it");
    }

    #[gpui::test]
    fn a_sent_message_and_the_reply_that_grows_in_its_row_keep_the_end_in_view(cx: &mut TestAppContext) {
        for scrolled_up in [false, true] {
            let (state, window, mut vcx, scroll) = long_message_setup(cx);
            if scrolled_up {
                scroll.set_offset(point(px(0.0), px(-300.0)));
                window.update(&mut vcx, |_, _, cx| cx.notify()).unwrap();
                vcx.run_until_parked();
            }
            send_forty_lines(window, &mut vcx);
            // The host's copy of the message, then a reply that streams in and grows in its row.
            let mut host = |words: usize, vcx: &mut VisualTestContext| {
                let mut items: Vec<serde_json::Value> = (0..40)
                    .map(|n| serde_json::json!({ "id": format!("m{n}"), "kind": if n % 2 == 0 { "user" } else { "assistant" }, "order": n, "text": format!("message {n}") }))
                    .collect();
                items.push(serde_json::json!({ "id": "echo", "kind": "user", "order": 50, "text": forty_lines() }));
                if words > 0 {
                    items.push(serde_json::json!({ "id": "reply", "kind": "assistant", "order": 100, "text": "word ".repeat(words) }));
                }
                let snapshot = serde_json::from_value(serde_json::json!({ "items": items, "running": true })).unwrap();
                state.update(vcx, |state, cx| {
                    let key = state.pets.selected_key();
                    state.pets.apply_snapshot(&key, snapshot);
                    cx.notify();
                });
                vcx.run_until_parked();
            };
            for words in [0, 30, 400, 900] {
                host(words, &mut vcx);
                assert_eq!(scroll.offset().y, -scroll.max_offset().y, "scrolled up {scrolled_up}, reply of {words} words");
                let room = room_below_last(window, &mut vcx, &scroll, 700.0);
                assert!(room >= px(0.0), "scrolled up {scrolled_up}, reply of {words} words: the last message is under the composer by {room:?}");
            }
        }
    }

    #[gpui::test]
    fn attached_pictures_are_fixed_size_thumbnails_in_a_row_above_the_text(cx: &mut TestAppContext) {
        let (_state, window, mut vcx, _scroll) = long_message_setup(cx);
        let dir = std::env::temp_dir().join(format!("ironpet-thumbs-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let (big, small) = (dir.join("big.png"), dir.join("small.png"));
        image::RgbaImage::new(4000, 3000).save(&big).unwrap();
        image::RgbaImage::new(100, 100).save(&small).unwrap();
        let before = vcx.debug_bounds("composer-text").expect("the text field is drawn");
        window.update(&mut vcx, |v, _, cx| v.attach_paths(vec![big.clone(), small.clone()], cx)).unwrap();
        for _ in 0..50 {
            vcx.run_until_parked();
            let ready = window.update(&mut vcx, |v, _, _| v.thumbnails.values().filter(|(_, p)| matches!(p, Some(Picture::Ready(_)))).count()).unwrap();
            if ready == 2 {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        vcx.run_until_parked();
        let _ = std::fs::remove_dir_all(&dir);
        let (first, second) = (vcx.debug_bounds("attached-file-0").expect("first thumbnail"), vcx.debug_bounds("attached-file-1").expect("second thumbnail"));
        let text = vcx.debug_bounds("composer-text").expect("the text field is drawn");
        assert_eq!((first.size.width, first.size.height), (px(48.0), px(48.0)), "the large picture");
        assert_eq!(first.size, second.size, "both pictures show at one size");
        assert!(text.top() >= first.bottom() && text.top() >= second.bottom(), "the text starts at {:?}, under the row that ends at {:?}", text.top(), first.bottom());
        assert!(text.size.height <= before.size.height + px(1.0), "the text field does not grow with the picture");
        assert!(first.top() <= before.top() - px(48.0), "the composer grew upward by the row: it starts at {:?}, the text was at {:?}", first.top(), before.top());
        assert_eq!(first.top(), second.top(), "one row");
    }
}
