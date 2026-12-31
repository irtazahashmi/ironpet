//! The text field every window uses: the chat composer, the new-task field and the hotkey field. It is a single line, except where a
//! screen asks for `TextInput::multiline` (the prompt editor), which wraps long lines, takes Enter as a new line and grows with its text.
//! `TextInput::masked` shows a bullet for each character, for a key or a password.
//!
//! `InputState` holds the text, the caret and the selection, and has no GPUI in it, so unit tests cover editing and caret
//! movement. `TextInput` is the view on top of it. It takes typing, IME composition and the clipboard through GPUI's
//! `EntityInputHandler`, draws a blinking caret at the insertion point (behind the placeholder when the field is empty), a
//! selection, and places the caret where a click lands.

use std::ops::Range;
use std::time::Duration;

use gpui::{
    actions, div, fill, point, prelude::*, px, relative, rgb, rgba, size, App, AvailableSpace,
    Bounds, ClipboardItem, ContentMask, Context, CursorStyle, Element, ElementId,
    ElementInputHandler, Entity, EntityInputHandler, EventEmitter, FocusHandle, Focusable,
    GlobalElementId, KeyBinding, LayoutId, MouseButton, MouseDownEvent, MouseMoveEvent,
    MouseUpEvent, PaintQuad, Pixels, Point, ShapedLine, SharedString, Style, TextRun, TextStyle,
    UTF16Selection, UnderlineStyle, Window, WrappedLine,
};
use unicode_segmentation::UnicodeSegmentation;

/// How long the caret stays on, and then off.
const BLINK: Duration = Duration::from_millis(530);
const CARET_WIDTH: f32 = 1.5;
const PLACEHOLDER_COLOUR: u32 = 0x85807e;
const SELECTION_COLOUR: u32 = 0x0a6cf066;
/// What a masked field shows for each character.
const MASK: char = '\u{2022}';
/// How many lines a multiline field is tall at least.
const MIN_LINES: f32 = 3.0;
/// How many lines a composer grows to before its text scrolls.
const COMPOSER_LINES: f32 = 8.0;
/// A pasted text longer than this many characters or lines is attached as a file.
const PASTE_CHARS: usize = 4_000;
const PASTE_LINES: usize = 60;

/// The height of a field whose wrapped text is `text` tall: a composer is one line at least and `COMPOSER_LINES` at most, a
/// multiline field `MIN_LINES` at least.
fn field_height(composer: bool, text: Pixels, line: Pixels) -> Pixels {
    if composer {
        text.max(line).min(line * COMPOSER_LINES)
    } else {
        text.max(line * MIN_LINES)
    }
}

/// Where a text of height `tall` is scrolled to in a field of height `room`. `caret` is the top of the caret's row when it has to show.
fn scrolled_to(now: Pixels, caret: Option<Pixels>, row: Pixels, room: Pixels, tall: Pixels) -> Pixels {
    let mut at = now;
    if let Some(caret) = caret {
        at = at.min(caret).max(caret + row - room);
    }
    at.min(tall - room).max(px(0.0))
}

/// What a paste into a composer is.
#[derive(Debug, PartialEq)]
enum PasteKind<'a> {
    /// Files copied in the file manager, attached as they are.
    Files(Vec<std::path::PathBuf>),
    /// A text over the limits, attached as a file.
    LongText(&'a str),
    /// A picture on the clipboard without text.
    Picture(&'a gpui::Image),
    /// Text to type, or something that is not attachable.
    Type,
}

/// Decides what a paste is. Files copied in the file manager are attached as they are. Text wins over a picture of the same text,
/// which office apps put on the clipboard too.
fn classify_paste(item: &ClipboardItem) -> PasteKind<'_> {
    let paths: Vec<_> = item
        .entries()
        .iter()
        .filter_map(|e| match e {
            gpui::ClipboardEntry::ExternalPaths(paths) => Some(paths.paths().to_vec()),
            _ => None,
        })
        .flatten()
        .collect();
    if !paths.is_empty() {
        return PasteKind::Files(paths);
    }
    if let Some(text) = item.entries().iter().find_map(|e| match e {
        gpui::ClipboardEntry::String(s) if !s.text().is_empty() => Some(s.text()),
        _ => None,
    }) {
        if text.chars().count() <= PASTE_CHARS && text.lines().count() <= PASTE_LINES {
            return PasteKind::Type;
        }
        return PasteKind::LongText(text);
    }
    match item.entries().iter().find_map(|e| match e {
        gpui::ClipboardEntry::Image(image) => Some(image),
        _ => None,
    }) {
        Some(picture) => PasteKind::Picture(picture),
        None => PasteKind::Type,
    }
}

/// The files a paste into a composer attaches, or none when it is text to type.
fn pasted_files(item: &ClipboardItem) -> Result<Option<Vec<std::path::PathBuf>>, String> {
    let picture = match classify_paste(item) {
        PasteKind::Files(paths) => return Ok(Some(paths)),
        PasteKind::LongText(text) => return keep_paste("pasted-text.txt", text.as_bytes()).map(|p| Some(vec![p])),
        PasteKind::Type => return Ok(None),
        PasteKind::Picture(picture) => picture,
    };
    let png = if picture.format == gpui::ImageFormat::Png {
        picture.bytes.clone()
    } else {
        let mut out = std::io::Cursor::new(Vec::new());
        image::load_from_memory(&picture.bytes)
            .and_then(|i| i.write_to(&mut out, image::ImageFormat::Png))
            .map_err(|e| e.to_string())?;
        out.into_inner()
    };
    keep_paste("pasted-image.png", &png).map(|p| Some(vec![p]))
}

/// Writes a paste into its own new folder, so two pastes with one name do not overwrite each other.
fn keep_paste(name: &str, bytes: &[u8]) -> Result<std::path::PathBuf, String> {
    let folder = std::env::temp_dir().join("ironpet-pastes").join(ironpet_shell_core::chat::new_client_id());
    std::fs::create_dir_all(&folder).map_err(|e| e.to_string())?;
    let path = folder.join(name);
    std::fs::write(&path, bytes).map_err(|e| e.to_string())?;
    Ok(path)
}

actions!(
    text_input,
    [
        Backspace,
        Delete,
        Left,
        Right,
        SelectLeft,
        SelectRight,
        SelectAll,
        Home,
        End,
        SelectHome,
        SelectEnd,
        Up,
        Down,
        Paste,
        Cut,
        Copy,
        Submit,
        NewLine,
        DeleteWordLeft,
        DeleteWordRight,
        DeleteToLineStart,
        DeleteToLineEnd,
        WordLeft,
        WordRight,
        SelectWordLeft,
        SelectWordRight,
        LineStart,
        LineEnd,
        SelectLineStart,
        SelectLineEnd,
        Undo,
        Redo,
    ]
);

/// Registers the keys of every text field. Call once at start.
pub fn bind_keys(cx: &mut App) {
    cx.bind_keys(key_bindings());
}

/// The keys of every text field: Cmd and Option on a Mac, Ctrl elsewhere.
fn key_bindings() -> Vec<KeyBinding> {
    let mut keys = Vec::new();
    // Cmd on a Mac, Ctrl elsewhere.
    let (all, paste, copy, cut) = if cfg!(target_os = "macos") {
        ("cmd-a", "cmd-v", "cmd-c", "cmd-x")
    } else {
        ("ctrl-a", "ctrl-v", "ctrl-c", "ctrl-x")
    };
    keys.extend([
        KeyBinding::new("backspace", Backspace, Some("TextInput")),
        KeyBinding::new("delete", Delete, Some("TextInput")),
        KeyBinding::new("left", Left, Some("TextInput")),
        KeyBinding::new("right", Right, Some("TextInput")),
        KeyBinding::new("shift-left", SelectLeft, Some("TextInput")),
        KeyBinding::new("shift-right", SelectRight, Some("TextInput")),
        KeyBinding::new(all, SelectAll, Some("TextInput")),
        KeyBinding::new(paste, Paste, Some("TextInput")),
        KeyBinding::new(copy, Copy, Some("TextInput")),
        KeyBinding::new(cut, Cut, Some("TextInput")),
        KeyBinding::new("home", Home, Some("TextInput")),
        KeyBinding::new("end", End, Some("TextInput")),
        KeyBinding::new("shift-home", SelectHome, Some("TextInput")),
        KeyBinding::new("shift-end", SelectEnd, Some("TextInput")),
        KeyBinding::new("up", Up, Some("TextInput")),
        KeyBinding::new("down", Down, Some("TextInput")),
        KeyBinding::new("enter", Submit, Some("TextInput")),
        KeyBinding::new("shift-enter", NewLine, Some("TextInput")),
        KeyBinding::new("alt-enter", NewLine, Some("TextInput")),
    ]);
    #[cfg(target_os = "macos")]
    keys.extend([
        KeyBinding::new("alt-backspace", DeleteWordLeft, Some("TextInput")),
        KeyBinding::new("alt-delete", DeleteWordRight, Some("TextInput")),
        KeyBinding::new("cmd-backspace", DeleteToLineStart, Some("TextInput")),
        KeyBinding::new("cmd-delete", DeleteToLineEnd, Some("TextInput")),
        KeyBinding::new("ctrl-k", DeleteToLineEnd, Some("TextInput")),
        KeyBinding::new("alt-left", WordLeft, Some("TextInput")),
        KeyBinding::new("alt-right", WordRight, Some("TextInput")),
        KeyBinding::new("alt-shift-left", SelectWordLeft, Some("TextInput")),
        KeyBinding::new("alt-shift-right", SelectWordRight, Some("TextInput")),
        KeyBinding::new("cmd-left", LineStart, Some("TextInput")),
        KeyBinding::new("cmd-right", LineEnd, Some("TextInput")),
        KeyBinding::new("cmd-shift-left", SelectLineStart, Some("TextInput")),
        KeyBinding::new("cmd-shift-right", SelectLineEnd, Some("TextInput")),
        KeyBinding::new("ctrl-a", LineStart, Some("TextInput")),
        KeyBinding::new("ctrl-e", LineEnd, Some("TextInput")),
        KeyBinding::new("cmd-up", Home, Some("TextInput")),
        KeyBinding::new("cmd-down", End, Some("TextInput")),
        KeyBinding::new("cmd-shift-up", SelectHome, Some("TextInput")),
        KeyBinding::new("cmd-shift-down", SelectEnd, Some("TextInput")),
        KeyBinding::new("cmd-z", Undo, Some("TextInput")),
        KeyBinding::new("cmd-shift-z", Redo, Some("TextInput")),
    ]);
    #[cfg(not(target_os = "macos"))]
    keys.extend([
        KeyBinding::new("ctrl-backspace", DeleteWordLeft, Some("TextInput")),
        KeyBinding::new("ctrl-delete", DeleteWordRight, Some("TextInput")),
        KeyBinding::new("ctrl-left", WordLeft, Some("TextInput")),
        KeyBinding::new("ctrl-right", WordRight, Some("TextInput")),
        KeyBinding::new("ctrl-shift-left", SelectWordLeft, Some("TextInput")),
        KeyBinding::new("ctrl-shift-right", SelectWordRight, Some("TextInput")),
        KeyBinding::new("ctrl-z", Undo, Some("TextInput")),
        KeyBinding::new("ctrl-y", Redo, Some("TextInput")),
        KeyBinding::new("ctrl-shift-z", Redo, Some("TextInput")),
    ]);
    keys
}

/// The text, the caret and the selection of a field. Offsets are bytes of `text`, always on a grapheme boundary.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct InputState {
    text: String,
    selected: Range<usize>,
    /// True when the caret is at the start of the selection, so Shift+Right shrinks it.
    reversed: bool,
    /// The text an input method is composing, not yet committed.
    marked: Option<Range<usize>>,
    /// Whether the field keeps line breaks. A one-line field turns them into spaces.
    newlines: bool,
}

impl InputState {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn text(&self) -> &str {
        &self.text
    }

    pub fn is_empty(&self) -> bool {
        self.text.is_empty()
    }

    pub fn selection(&self) -> Range<usize> {
        self.selected.clone()
    }

    pub fn marked(&self) -> Option<Range<usize>> {
        self.marked.clone()
    }

    /// Where the caret is: the moving end of the selection.
    pub fn cursor(&self) -> usize {
        if self.reversed {
            self.selected.start
        } else {
            self.selected.end
        }
    }

    pub fn selected_text(&self) -> &str {
        &self.text[self.selected.clone()]
    }

    /// Replaces everything and puts the caret at the end.
    pub fn set_text(&mut self, text: &str) {
        self.text = text.to_string();
        self.selected = self.text.len()..self.text.len();
        self.reversed = false;
        self.marked = None;
    }

    /// The text, and the field empty again.
    pub fn take(&mut self) -> String {
        let text = std::mem::take(&mut self.text);
        self.selected = 0..0;
        self.reversed = false;
        self.marked = None;
        text
    }

    pub fn previous_boundary(&self, offset: usize) -> usize {
        self.text
            .grapheme_indices(true)
            .rev()
            .find_map(|(i, _)| (i < offset).then_some(i))
            .unwrap_or(0)
    }

    pub fn next_boundary(&self, offset: usize) -> usize {
        self.text
            .grapheme_indices(true)
            .find_map(|(i, _)| (i > offset).then_some(i))
            .unwrap_or(self.text.len())
    }

    /// The start of the word before `offset`, past any spaces and punctuation between them.
    pub fn previous_word(&self, offset: usize) -> usize {
        self.text
            .split_word_bound_indices()
            .filter(|(_, w)| w.chars().any(char::is_alphanumeric))
            .take_while(|(i, _)| *i < offset)
            .last()
            .map_or(0, |(i, _)| i)
    }

    /// The end of the word after `offset`.
    pub fn next_word(&self, offset: usize) -> usize {
        self.text
            .split_word_bound_indices()
            .filter(|(_, w)| w.chars().any(char::is_alphanumeric))
            .map(|(i, w)| i + w.len())
            .find(|end| *end > offset)
            .unwrap_or(self.text.len())
    }

    /// The start of the line `offset` is on.
    pub fn line_start(&self, offset: usize) -> usize {
        self.text[..offset].rfind('\n').map_or(0, |i| i + 1)
    }

    pub fn line_end(&self, offset: usize) -> usize {
        self.text[offset..].find('\n').map_or(self.text.len(), |i| offset + i)
    }

    /// Puts the caret at `offset`, or extends the selection to it.
    pub fn move_to(&mut self, offset: usize, extend: bool) {
        let offset = offset.min(self.text.len());
        if extend {
            if self.reversed {
                self.selected.start = offset;
            } else {
                self.selected.end = offset;
            }
            if self.selected.end < self.selected.start {
                self.reversed = !self.reversed;
                self.selected = self.selected.end..self.selected.start;
            }
        } else {
            self.selected = offset..offset;
            self.reversed = false;
        }
    }

    pub fn left(&mut self, extend: bool) {
        if extend {
            self.move_to(self.previous_boundary(self.cursor()), true);
        } else if self.selected.is_empty() {
            self.move_to(self.previous_boundary(self.cursor()), false);
        } else {
            self.move_to(self.selected.start, false);
        }
    }

    pub fn right(&mut self, extend: bool) {
        if extend {
            self.move_to(self.next_boundary(self.cursor()), true);
        } else if self.selected.is_empty() {
            self.move_to(self.next_boundary(self.cursor()), false);
        } else {
            self.move_to(self.selected.end, false);
        }
    }

    pub fn home(&mut self, extend: bool) {
        self.move_to(0, extend);
    }

    pub fn end(&mut self, extend: bool) {
        self.move_to(self.text.len(), extend);
    }

    pub fn select_all(&mut self) {
        self.selected = 0..self.text.len();
        self.reversed = false;
    }

    /// Deletes the selection, or the character before the caret. False when there was nothing to delete.
    pub fn backspace(&mut self) -> bool {
        if self.selected.is_empty() {
            let previous = self.previous_boundary(self.cursor());
            if previous == self.cursor() {
                return false;
            }
            self.move_to(previous, true);
        }
        self.replace(None, "");
        true
    }

    /// Deletes the selection, or the character after the caret. False when there was nothing to delete.
    pub fn delete(&mut self) -> bool {
        if self.selected.is_empty() {
            let next = self.next_boundary(self.cursor());
            if next == self.cursor() {
                return false;
            }
            self.move_to(next, true);
        }
        self.replace(None, "");
        true
    }

    fn with_line_breaks(&self, text: &str) -> String {
        if self.newlines {
            text.replace("\r\n", "\n").replace('\r', "\n")
        } else {
            text.replace(['\r', '\n'], " ")
        }
    }

    /// Types `text` over the composed text, else over the selection, and puts the caret after it.
    pub fn insert(&mut self, text: &str) {
        self.replace(None, text);
    }

    /// Replaces `range` (bytes), else the composed text, else the selection, with `text`. Newlines become spaces: the field has one line.
    pub fn replace(&mut self, range: Option<Range<usize>>, text: &str) {
        let range = range
            .or_else(|| self.marked.clone())
            .unwrap_or_else(|| self.selected.clone());
        let text = self.with_line_breaks(text);
        self.text.replace_range(range.clone(), &text);
        let caret = range.start + text.len();
        self.selected = caret..caret;
        self.reversed = false;
        self.marked = None;
    }

    /// Composition from an input method: `text` replaces the range and is marked, so the next call replaces it again.
    pub fn replace_and_mark(
        &mut self,
        range: Option<Range<usize>>,
        text: &str,
        selected_in_text: Option<Range<usize>>,
    ) {
        let range = range
            .or_else(|| self.marked.clone())
            .unwrap_or_else(|| self.selected.clone());
        let text = self.with_line_breaks(text);
        self.text.replace_range(range.clone(), &text);
        self.marked = (!text.is_empty()).then(|| range.start..range.start + text.len());
        let caret = match selected_in_text {
            Some(s) => {
                (range.start + s.start.min(text.len()))..(range.start + s.end.min(text.len()))
            }
            None => (range.start + text.len())..(range.start + text.len()),
        };
        self.selected = caret;
        self.reversed = false;
    }

    pub fn unmark(&mut self) {
        self.marked = None;
    }

    pub fn offset_to_utf16(&self, offset: usize) -> usize {
        self.text[..offset.min(self.text.len())]
            .chars()
            .map(char::len_utf16)
            .sum()
    }

    pub fn offset_from_utf16(&self, offset: usize) -> usize {
        let mut utf8 = 0;
        let mut utf16 = 0;
        for ch in self.text.chars() {
            if utf16 >= offset {
                break;
            }
            utf16 += ch.len_utf16();
            utf8 += ch.len_utf8();
        }
        utf8
    }

    pub fn range_to_utf16(&self, range: &Range<usize>) -> Range<usize> {
        self.offset_to_utf16(range.start)..self.offset_to_utf16(range.end)
    }

    pub fn range_from_utf16(&self, range: &Range<usize>) -> Range<usize> {
        self.offset_from_utf16(range.start)..self.offset_from_utf16(range.end)
    }
}

/// Whether the caret is drawn: only in the field that has the keyboard, and only in the on half of the blink.
pub fn caret_shown(focused: bool, blink_on: bool) -> bool {
    focused && blink_on
}

/// What a field tells its owner.
pub enum InputEvent {
    /// Enter was pressed.
    Submit,
    /// Images, files or a very long text were pasted into a composer. They are attached instead of typed.
    Files(Vec<std::path::PathBuf>),
}

impl EventEmitter<InputEvent> for TextInput {}

thread_local! {
    /// Whether the last press of the mouse was in a text field. The main window clears it before each press.
    pub static PRESSED_IN_FIELD: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

pub struct TextInput {
    focus: FocusHandle,
    placeholder: SharedString,
    state: InputState,
    last_layout: Option<ShapedLine>,
    /// A multiline field's lines as last drawn, each with the offset where it starts.
    last_lines: Vec<(usize, WrappedLine)>,
    last_bounds: Option<Bounds<Pixels>>,
    multiline: bool,
    /// The message field of a chat: it wraps, starts one line tall, scrolls after `COMPOSER_LINES`, and Enter submits.
    composer: bool,
    /// How far a composer's text is scrolled up, and whether the next draw brings the caret into view.
    scroll_y: Pixels,
    follow_caret: bool,
    masked: bool,
    /// How far the text is scrolled left so the caret stays in view.
    scroll_x: Pixels,
    selecting: bool,
    blink_on: bool,
    blink_epoch: usize,
    /// Emits `InputEvent::Submit` when the field loses focus, as a settings field commits when the person moves on.
    commit_on_blur: bool,
    was_focused: bool,
    history: History,
}

/// The states Undo and Redo go back and forth through.
#[derive(Default)]
struct History {
    /// Earlier states for Undo, and undone ones for Redo.
    undo: Vec<InputState>,
    redo: Vec<InputState>,
    /// The state after the last change, which the next change puts on the undo list.
    before: InputState,
    /// When the current run of typing last changed. One Undo takes back the whole run.
    typing_since: Option<std::time::Instant>,
}

impl History {
    /// Starts over from `state`, as when the program sets the text.
    fn reset(&mut self, state: &InputState) {
        self.undo.clear();
        self.redo.clear();
        self.before = state.clone();
        self.typing_since = None;
    }

    /// Records the change to `state` made at `now`. Letters typed within a second of each other count as one change.
    fn record(&mut self, state: &InputState, now: std::time::Instant) {
        let typed = state.text().len() == self.before.text().len() + 1 && !state.text().ends_with(' ');
        let joined = typed && self.typing_since.is_some_and(|t| now.saturating_duration_since(t).as_millis() < 1000);
        if !joined && self.before.text() != state.text() {
            self.undo.push(self.before.clone());
            if self.undo.len() > 200 {
                self.undo.remove(0);
            }
        }
        self.redo.clear();
        self.before = state.clone();
        self.typing_since = typed.then_some(now);
    }

    /// Goes back one change from `state`, which it returns the earlier one for.
    fn undo(&mut self, state: &InputState) -> Option<InputState> {
        let back = self.undo.pop()?;
        self.redo.push(state.clone());
        self.before = back.clone();
        self.typing_since = None;
        Some(back)
    }

    fn redo(&mut self, state: &InputState) -> Option<InputState> {
        let next = self.redo.pop()?;
        self.undo.push(state.clone());
        self.before = next.clone();
        self.typing_since = None;
        Some(next)
    }
}

impl TextInput {
    /// Moves the keyboard focus to this field.
    pub fn focus(&self, window: &mut gpui::Window, cx: &mut gpui::App) {
        window.focus(&self.focus, cx);
    }

    pub fn new(placeholder: impl Into<SharedString>, cx: &mut Context<Self>) -> Self {
        let mut input = Self {
            focus: cx.focus_handle(),
            placeholder: placeholder.into(),
            state: InputState::new(),
            last_layout: None,
            last_lines: Vec::new(),
            last_bounds: None,
            multiline: false,
            composer: false,
            scroll_y: px(0.0),
            follow_caret: true,
            masked: false,
            scroll_x: px(0.0),
            selecting: false,
            blink_on: true,
            blink_epoch: 0,
            commit_on_blur: false,
            was_focused: false,
            history: History::default(),
        };
        input.restart_blink(cx);
        input
    }

    pub fn set_placeholder(&mut self, text: impl Into<SharedString>, cx: &mut Context<Self>) {
        let text = text.into();
        if self.placeholder != text {
            self.placeholder = text;
            cx.notify();
        }
    }

    /// A field that wraps long lines, takes Enter as a new line and grows with its text. It never emits `InputEvent::Submit`.
    pub fn multiline(placeholder: impl Into<SharedString>, cx: &mut Context<Self>) -> Self {
        let mut input = Self::new(placeholder, cx);
        input.multiline = true;
        input.state.newlines = true;
        input.history.reset(&input.state);
        input
    }

    /// The message field of a chat. Enter sends and Shift-Enter starts a new line.
    pub fn composer(placeholder: impl Into<SharedString>, cx: &mut Context<Self>) -> Self {
        let mut input = Self::multiline(placeholder, cx);
        input.composer = true;
        input
    }

    /// A single-line field that shows a bullet for each character and does not copy or cut.
    pub fn masked(placeholder: impl Into<SharedString>, cx: &mut Context<Self>) -> Self {
        let mut input = Self::new(placeholder, cx);
        input.masked = true;
        input
    }

    /// Makes the field commit on blur, like Enter does.
    pub fn commit_on_blur(mut self) -> Self {
        self.commit_on_blur = true;
        self
    }

    pub fn text(&self) -> &str {
        self.state.text()
    }

    /// The text as drawn: the text, or a bullet for each character of a masked field.
    fn shown(&self) -> String {
        if self.masked {
            MASK.to_string().repeat(self.state.text().graphemes(true).count())
        } else {
            self.state.text().to_string()
        }
    }

    /// The offset of `offset` in `shown()`.
    fn shown_offset(&self, offset: usize) -> usize {
        if self.masked {
            self.state.text()[..offset].graphemes(true).count() * MASK.len_utf8()
        } else {
            offset
        }
    }

    /// The offset in the text of an offset in `shown()`.
    fn offset_of_shown(&self, shown: usize) -> usize {
        if self.masked {
            self.state
                .text()
                .grapheme_indices(true)
                .nth(shown / MASK.len_utf8())
                .map_or(self.state.text().len(), |(i, _)| i)
        } else {
            shown
        }
    }

    pub fn state(&self) -> &InputState {
        &self.state
    }

    /// Types `text` at the caret, as if the person had typed it with the field in focus. A key pressed in the transcript goes here.
    pub fn type_text(&mut self, text: &str, window: &Window, cx: &mut Context<Self>) {
        self.state.insert(text);
        self.edited(window, cx);
    }

    pub fn set_text(&mut self, text: &str, cx: &mut Context<Self>) {
        self.state.set_text(text);
        self.forget_edits();
        self.changed(cx);
    }

    /// The text, and the field empty again.
    pub fn take_text(&mut self, cx: &mut Context<Self>) -> String {
        let text = self.state.take();
        self.forget_edits();
        self.changed(cx);
        text
    }

    /// Puts back what a refused submit took out.
    pub fn restore(&mut self, text: &str, cx: &mut Context<Self>) {
        self.set_text(text, cx);
    }

    /// The caret is on, and starts to blink from now. Every edit and every move calls it, so the caret does not vanish mid-typing.
    fn restart_blink(&mut self, cx: &mut Context<Self>) {
        self.blink_epoch += 1;
        self.blink_on = true;
        let epoch = self.blink_epoch;
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(BLINK).await;
            let keep = this
                .update(cx, |this, cx| {
                    if this.blink_epoch != epoch {
                        return false;
                    }
                    this.blink_on = !this.blink_on;
                    cx.notify();
                    true
                })
                .unwrap_or(false);
            if !keep {
                break;
            }
        })
        .detach();
    }

    fn changed(&mut self, cx: &mut Context<Self>) {
        self.restart_blink(cx);
        cx.notify();
    }

    fn moved(&mut self, window: &Window, cx: &mut Context<Self>) {
        window.notify_text_selection_changed(&self.focus);
        self.follow_caret = true;
        self.changed(cx);
    }

    fn forget_edits(&mut self) {
        self.follow_caret = true;
        self.history.reset(&self.state);
    }

    fn remember_edit(&mut self) {
        self.history.record(&self.state, std::time::Instant::now());
    }

    /// Deletes the selection, or the text between the caret and `offset`.
    fn delete_to(&mut self, offset: usize, window: &Window, cx: &mut Context<Self>) {
        if self.state.selection().is_empty() {
            if offset == self.state.cursor() {
                return;
            }
            self.state.move_to(offset, true);
        }
        let selection = self.state.selection();
        self.state.replace(Some(selection), "");
        self.edited(window, cx);
    }

    fn delete_word_left(&mut self, _: &DeleteWordLeft, window: &mut Window, cx: &mut Context<Self>) {
        let to = if self.masked { 0 } else { self.state.previous_word(self.state.cursor()) };
        self.delete_to(to, window, cx);
    }
    fn delete_word_right(&mut self, _: &DeleteWordRight, window: &mut Window, cx: &mut Context<Self>) {
        let to = if self.masked { self.state.text().len() } else { self.state.next_word(self.state.cursor()) };
        self.delete_to(to, window, cx);
    }
    fn delete_to_line_start(&mut self, _: &DeleteToLineStart, window: &mut Window, cx: &mut Context<Self>) {
        let to = self.state.line_start(self.state.cursor());
        self.delete_to(to, window, cx);
    }
    fn delete_to_line_end(&mut self, _: &DeleteToLineEnd, window: &mut Window, cx: &mut Context<Self>) {
        let to = self.state.line_end(self.state.cursor());
        self.delete_to(to, window, cx);
    }
    fn word_left(&mut self, _: &WordLeft, window: &mut Window, cx: &mut Context<Self>) {
        let to = if self.masked { 0 } else { self.state.previous_word(self.state.cursor()) };
        self.state.move_to(to, false);
        self.moved(window, cx);
    }
    fn word_right(&mut self, _: &WordRight, window: &mut Window, cx: &mut Context<Self>) {
        let to = if self.masked { self.state.text().len() } else { self.state.next_word(self.state.cursor()) };
        self.state.move_to(to, false);
        self.moved(window, cx);
    }
    fn select_word_left(&mut self, _: &SelectWordLeft, window: &mut Window, cx: &mut Context<Self>) {
        let to = if self.masked { 0 } else { self.state.previous_word(self.state.cursor()) };
        self.state.move_to(to, true);
        self.moved(window, cx);
    }
    fn select_word_right(&mut self, _: &SelectWordRight, window: &mut Window, cx: &mut Context<Self>) {
        let to = if self.masked { self.state.text().len() } else { self.state.next_word(self.state.cursor()) };
        self.state.move_to(to, true);
        self.moved(window, cx);
    }
    fn line_start(&mut self, _: &LineStart, window: &mut Window, cx: &mut Context<Self>) {
        let to = self.state.line_start(self.state.cursor());
        self.state.move_to(to, false);
        self.moved(window, cx);
    }
    fn line_end(&mut self, _: &LineEnd, window: &mut Window, cx: &mut Context<Self>) {
        let to = self.state.line_end(self.state.cursor());
        self.state.move_to(to, false);
        self.moved(window, cx);
    }
    fn select_line_start(&mut self, _: &SelectLineStart, window: &mut Window, cx: &mut Context<Self>) {
        let to = self.state.line_start(self.state.cursor());
        self.state.move_to(to, true);
        self.moved(window, cx);
    }
    fn select_line_end(&mut self, _: &SelectLineEnd, window: &mut Window, cx: &mut Context<Self>) {
        let to = self.state.line_end(self.state.cursor());
        self.state.move_to(to, true);
        self.moved(window, cx);
    }
    fn undo(&mut self, _: &Undo, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(state) = self.history.undo(&self.state) {
            self.state = state;
            window.notify_text_input_changed(&self.focus);
            self.changed(cx);
        }
    }
    fn redo(&mut self, _: &Redo, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(state) = self.history.redo(&self.state) {
            self.state = state;
            window.notify_text_input_changed(&self.focus);
            self.changed(cx);
        }
    }
    fn edited(&mut self, window: &Window, cx: &mut Context<Self>) {
        self.remember_edit();
        self.follow_caret = true;
        window.notify_text_input_changed(&self.focus);
        self.changed(cx);
    }

    fn left(&mut self, _: &Left, window: &mut Window, cx: &mut Context<Self>) {
        self.state.left(false);
        self.moved(window, cx);
    }
    fn right(&mut self, _: &Right, window: &mut Window, cx: &mut Context<Self>) {
        self.state.right(false);
        self.moved(window, cx);
    }
    fn select_left(&mut self, _: &SelectLeft, window: &mut Window, cx: &mut Context<Self>) {
        self.state.left(true);
        self.moved(window, cx);
    }
    fn select_right(&mut self, _: &SelectRight, window: &mut Window, cx: &mut Context<Self>) {
        self.state.right(true);
        self.moved(window, cx);
    }
    fn select_all(&mut self, _: &SelectAll, window: &mut Window, cx: &mut Context<Self>) {
        self.state.select_all();
        self.moved(window, cx);
    }
    fn home(&mut self, _: &Home, window: &mut Window, cx: &mut Context<Self>) {
        self.state.home(false);
        self.moved(window, cx);
    }
    fn end(&mut self, _: &End, window: &mut Window, cx: &mut Context<Self>) {
        self.state.end(false);
        self.moved(window, cx);
    }
    fn select_home(&mut self, _: &SelectHome, window: &mut Window, cx: &mut Context<Self>) {
        self.state.home(true);
        self.moved(window, cx);
    }
    fn select_end(&mut self, _: &SelectEnd, window: &mut Window, cx: &mut Context<Self>) {
        self.state.end(true);
        self.moved(window, cx);
    }
    fn backspace(&mut self, _: &Backspace, window: &mut Window, cx: &mut Context<Self>) {
        if self.state.backspace() {
            self.edited(window, cx);
        }
    }
    fn delete(&mut self, _: &Delete, window: &mut Window, cx: &mut Context<Self>) {
        if self.state.delete() {
            self.edited(window, cx);
        }
    }
    fn up(&mut self, _: &Up, window: &mut Window, cx: &mut Context<Self>) {
        self.move_vertically(false, window, cx);
    }
    fn down(&mut self, _: &Down, window: &mut Window, cx: &mut Context<Self>) {
        self.move_vertically(true, window, cx);
    }
    /// Moves the caret one row up or down in a multiline field. The first row goes to the start, the last to the end.
    fn move_vertically(&mut self, down: bool, window: &mut Window, cx: &mut Context<Self>) {
        if !self.multiline {
            cx.propagate();
            return;
        }
        let line_height = window.line_height();
        let target = match self.position_of(self.state.cursor(), line_height) {
            Some(at) if down => self.index_at(point(at.x, at.y + line_height * 1.5), line_height),
            Some(at) if at.y < line_height => 0,
            Some(at) => self.index_at(point(at.x, at.y - line_height * 0.5), line_height),
            None => return,
        };
        self.state.move_to(target, false);
        self.moved(window, cx);
    }
    fn paste(&mut self, _: &Paste, window: &mut Window, cx: &mut Context<Self>) {
        let Some(item) = cx.read_from_clipboard() else { return };
        if self.composer {
            match pasted_files(&item) {
                Ok(Some(files)) => return cx.emit(InputEvent::Files(files)),
                Ok(None) => {}
                Err(e) => eprintln!("ironpet: cannot keep the pasted picture: {e}"),
            }
        }
        if let Some(text) = item.text() {
            self.state.insert(&text);
            self.edited(window, cx);
        }
    }
    fn copy(&mut self, _: &Copy, _: &mut Window, cx: &mut Context<Self>) {
        if !self.masked && !self.state.selection().is_empty() {
            cx.write_to_clipboard(ClipboardItem::new_string(
                self.state.selected_text().to_string(),
            ));
        }
    }
    fn cut(&mut self, _: &Cut, window: &mut Window, cx: &mut Context<Self>) {
        if !self.masked && !self.state.selection().is_empty() {
            cx.write_to_clipboard(ClipboardItem::new_string(
                self.state.selected_text().to_string(),
            ));
            self.state.insert("");
            self.edited(window, cx);
        }
    }
    fn submit(&mut self, _: &Submit, window: &mut Window, cx: &mut Context<Self>) {
        if self.multiline && !self.composer {
            self.state.insert("\n");
            self.edited(window, cx);
        } else {
            cx.emit(InputEvent::Submit);
        }
    }
    fn new_line(&mut self, _: &NewLine, window: &mut Window, cx: &mut Context<Self>) {
        if self.multiline {
            self.state.insert("\n");
            self.edited(window, cx);
        } else {
            cx.propagate();
        }
    }
    /// The wheel moves a composer's text once it is taller than the field.
    fn wheel(&mut self, event: &gpui::ScrollEvent, window: &mut Window, cx: &mut Context<Self>) {
        if !self.composer {
            return;
        }
        self.scroll_y -= event.delta.pixel_delta(window.line_height()).y;
        self.follow_caret = false;
        cx.notify();
    }

    fn on_mouse_down(
        &mut self,
        event: &MouseDownEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        // A drag that starts in a field selects text and does not move the window.
        PRESSED_IN_FIELD.set(true);
        window.prevent_default();
        window.focus(&self.focus, cx);
        self.selecting = true;
        let offset = self.index_for_position(event.position, window.line_height());
        self.state.move_to(offset, event.modifiers.shift);
        self.moved(window, cx);
    }

    fn on_mouse_up(&mut self, _: &MouseUpEvent, _: &mut Window, _: &mut Context<Self>) {
        self.selecting = false;
    }

    fn on_mouse_move(
        &mut self,
        event: &MouseMoveEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.selecting {
            let offset = self.index_for_position(event.position, window.line_height());
            self.state.move_to(offset, true);
            self.moved(window, cx);
        }
    }

    /// The byte offset of the character nearest the pointer, as the text was last drawn.
    fn index_for_position(&self, position: Point<Pixels>, line_height: Pixels) -> usize {
        if self.state.is_empty() {
            return 0;
        }
        let Some(bounds) = self.last_bounds.as_ref() else {
            return 0;
        };
        if self.multiline {
            return self.index_at(position - bounds.origin, line_height);
        }
        let Some(line) = self.last_layout.as_ref() else {
            return 0;
        };
        // One line: only the x position counts, so a drag that leaves the field above or below keeps selecting along the line.
        self.offset_of_shown(line.closest_index_for_x(position.x - bounds.left() + self.scroll_x))
    }

    /// Where `offset` is in a multiline field, from the top left of the field.
    fn position_of(&self, offset: usize, line_height: Pixels) -> Option<Point<Pixels>> {
        position_in(&self.last_lines, offset, line_height)
    }

    /// The offset nearest to `at`, a point from the top left of a multiline field.
    fn index_at(&self, at: Point<Pixels>, line_height: Pixels) -> usize {
        index_in(&self.last_lines, at, line_height).unwrap_or(self.state.text().len())
    }
}

/// Where `offset` is in `lines`, from the top left of the field.
fn position_in(
    lines: &[(usize, WrappedLine)],
    offset: usize,
    line_height: Pixels,
) -> Option<Point<Pixels>> {
    let mut top = px(0.0);
    for (start, line) in lines {
        if offset >= *start && offset <= start + line.len() {
            let at = line.position_for_index(offset - start, line_height)?;
            return Some(point(at.x, top + at.y));
        }
        top += line.size(line_height).height;
    }
    None
}

/// The offset nearest to `at` in `lines`. None below the last line.
fn index_in(lines: &[(usize, WrappedLine)], at: Point<Pixels>, line_height: Pixels) -> Option<usize> {
    let mut top = px(0.0);
    for (start, line) in lines {
        let height = line.size(line_height).height;
        if at.y < top + height {
            let local = point(at.x, (at.y - top).max(px(0.0)));
            let index = line.closest_index_for_position(local, line_height);
            return Some(start + index.unwrap_or_else(|i| i));
        }
        top += height;
    }
    None
}

impl Focusable for TextInput {
    fn focus_handle(&self, _: &App) -> FocusHandle {
        self.focus.clone()
    }
}

impl EntityInputHandler for TextInput {
    fn text_for_range(
        &mut self,
        range_utf16: std::ops::Range<usize>,
        actual_range: &mut Option<std::ops::Range<usize>>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<String> {
        let range = self.state.range_from_utf16(&range_utf16);
        actual_range.replace(self.state.range_to_utf16(&range));
        Some(self.state.text()[range].to_string())
    }

    fn selected_text_range(
        &mut self,
        _: bool,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<UTF16Selection> {
        Some(UTF16Selection {
            range: self.state.range_to_utf16(&self.state.selection()),
            reversed: self.state.cursor() == self.state.selection().start
                && !self.state.selection().is_empty(),
        })
    }

    fn marked_text_range(
        &self,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<std::ops::Range<usize>> {
        self.state
            .marked()
            .map(|range| self.state.range_to_utf16(&range))
    }

    fn unmark_text(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.state.unmark();
        self.edited(window, cx);
    }

    fn replace_text_in_range(
        &mut self,
        range_utf16: Option<std::ops::Range<usize>>,
        new_text: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let range = range_utf16.map(|r| self.state.range_from_utf16(&r));
        self.state.replace(range, new_text);
        self.edited(window, cx);
    }

    fn replace_and_mark_text_in_range(
        &mut self,
        range_utf16: Option<std::ops::Range<usize>>,
        new_text: &str,
        new_selected_range_utf16: Option<std::ops::Range<usize>>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let range = range_utf16.map(|r| self.state.range_from_utf16(&r));
        // The selection is given in UTF-16 units of the new text. Convert it against the new text's own length.
        let selected = new_selected_range_utf16.map(|s| {
            let utf8 = |units: usize| {
                let mut bytes = 0;
                let mut seen = 0;
                for ch in new_text.chars() {
                    if seen >= units {
                        break;
                    }
                    seen += ch.len_utf16();
                    bytes += ch.len_utf8();
                }
                bytes
            };
            utf8(s.start)..utf8(s.end)
        });
        self.state.replace_and_mark(range, new_text, selected);
        self.edited(window, cx);
    }

    fn bounds_for_range(
        &mut self,
        range_utf16: std::ops::Range<usize>,
        bounds: Bounds<Pixels>,
        window: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<Bounds<Pixels>> {
        if self.multiline {
            let line_height = window.line_height();
            let range = self.state.range_from_utf16(&range_utf16);
            let at = self.position_of(range.start, line_height).unwrap_or_default();
            return Some(Bounds::new(
                bounds.origin + at - point(px(0.0), self.scroll_y),
                size(px(0.0), line_height),
            ));
        }
        let Some(line) = self.last_layout.as_ref() else {
            // An empty field has no shaped text yet. An input method still needs a spot for its candidate window.
            return Some(Bounds::new(
                bounds.origin,
                size(px(0.0), bounds.size.height),
            ));
        };
        let range = self.state.range_from_utf16(&range_utf16);
        Some(Bounds::from_corners(
            point(
                bounds.left() + line.x_for_index(self.shown_offset(range.start)) - self.scroll_x,
                bounds.top(),
            ),
            point(
                bounds.left() + line.x_for_index(self.shown_offset(range.end)) - self.scroll_x,
                bounds.bottom(),
            ),
        ))
    }

    fn character_index_for_point(
        &mut self,
        point: Point<Pixels>,
        window: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<usize> {
        let line_point = self.last_bounds?.localize(&point)?;
        if self.multiline {
            let index = self.index_at(line_point, window.line_height());
            return Some(self.state.offset_to_utf16(index));
        }
        let line = self.last_layout.as_ref()?;
        let index = self.offset_of_shown(line.closest_index_for_x(line_point.x + self.scroll_x));
        Some(self.state.offset_to_utf16(index))
    }
}

/// Draws the line, the selection and the caret, and registers the field as the window's text input.
struct TextElement {
    input: Entity<TextInput>,
}

struct Prepaint {
    /// A single-line field's line.
    line: Option<ShapedLine>,
    /// A multiline field's lines, each with the offset where it starts.
    lines: Vec<(usize, WrappedLine)>,
    scroll_x: Pixels,
    scroll_y: Pixels,
    caret: Option<PaintQuad>,
    selection: Vec<PaintQuad>,
}

/// The text of a multiline field shaped to `width`, one entry per line of the text with the offset where it starts. An empty field
/// shapes its placeholder.
fn shape_lines(
    input: &TextInput,
    style: &TextStyle,
    width: Pixels,
    window: &Window,
) -> Vec<(usize, WrappedLine)> {
    let (display, colour) = if input.state.is_empty() {
        (input.placeholder.clone(), rgb(PLACEHOLDER_COLOUR).into())
    } else {
        (SharedString::from(input.state.text().to_string()), style.color)
    };
    let run = TextRun {
        len: display.len(),
        font: style.font(),
        color: colour,
        background_color: None,
        underline: None,
        strikethrough: None,
    };
    let font_size = style.font_size.to_pixels(window.rem_size());
    let lines = window
        .text_system()
        .shape_text(display, font_size, &[run], Some(width), None)
        .map(|lines| lines.into_iter().collect::<Vec<_>>())
        .unwrap_or_default();
    let mut start = 0;
    lines
        .into_iter()
        .map(|line| {
            let at = start;
            start += line.len() + 1;
            (at, line)
        })
        .collect()
}

impl TextElement {
    fn prepaint_multiline(
        &self,
        bounds: Bounds<Pixels>,
        window: &mut Window,
        cx: &mut App,
    ) -> Prepaint {
        let input = self.input.read(cx);
        let style = window.text_style();
        let focused = input.focus.is_focused(window);
        let line_height = window.line_height();
        let lines = shape_lines(input, &style, bounds.size.width, window);
        let scroll_y = if input.composer {
            let tall = lines.iter().fold(px(0.0), |sum, (_, line)| sum + line.size(line_height).height);
            let caret = position_in(&lines, input.state.cursor(), line_height).unwrap_or_default().y;
            scrolled_to(input.scroll_y, input.follow_caret.then_some(caret), line_height, bounds.size.height, tall)
        } else {
            px(0.0)
        };
        let bounds = Bounds::new(bounds.origin - point(px(0.0), scroll_y), bounds.size);

        let selection = input.state.selection();
        let at = |offset: usize| position_in(&lines, offset, line_height).unwrap_or_default();
        let (quads, caret) = if selection.is_empty() {
            let quad = caret_shown(focused, input.blink_on).then(|| {
                let at = at(input.state.cursor());
                fill(
                    Bounds::new(
                        bounds.origin + at,
                        size(px(CARET_WIDTH), line_height),
                    ),
                    rgb(crate::ui::caret_colour_for(crate::ui::mode())),
                )
            });
            (Vec::new(), quad)
        } else {
            let (from, to) = (at(selection.start), at(selection.end));
            let mut quads = Vec::new();
            let mut row = |left: Pixels, right: Pixels, y: Pixels| {
                quads.push(fill(
                    Bounds::from_corners(
                        point(bounds.left() + left, bounds.top() + y),
                        point(bounds.left() + right, bounds.top() + y + line_height),
                    ),
                    rgba(SELECTION_COLOUR),
                ));
            };
            if (to.y - from.y).abs() < line_height * 0.5 {
                row(from.x, to.x, from.y);
            } else {
                row(from.x, bounds.size.width, from.y);
                let mut y = from.y + line_height;
                while y + line_height * 0.5 < to.y {
                    row(px(0.0), bounds.size.width, y);
                    y += line_height;
                }
                row(px(0.0), to.x, to.y);
            }
            (quads, None)
        };
        Prepaint {
            line: None,
            lines,
            scroll_x: px(0.0),
            scroll_y,
            caret,
            selection: quads,
        }
    }
}

impl Element for TextElement {
    type RequestLayoutState = ();
    type PrepaintState = Prepaint;

    fn id(&self) -> Option<ElementId> {
        None
    }

    fn source_location(&self) -> Option<&'static core::panic::Location<'static>> {
        None
    }

    fn request_layout(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&gpui::InspectorElementId>,
        window: &mut Window,
        cx: &mut App,
    ) -> (LayoutId, Self::RequestLayoutState) {
        let mut style = Style::default();
        style.size.width = relative(1.).into();
        if !self.input.read(cx).multiline {
            style.size.height = window.line_height().into();
            return (window.request_layout(style, [], cx), ());
        }
        // The height is what the text needs at the width the layout gives the field.
        let input = self.input.clone();
        let text_style = window.text_style();
        let line_height = window.line_height();
        let layout = window.request_measured_layout(style, move |known, available, window, cx| {
            let width = known.width.unwrap_or(match available.width {
                AvailableSpace::Definite(width) => width,
                _ => px(400.0),
            });
            let lines = shape_lines(input.read(cx), &text_style, width, window);
            let height = lines
                .iter()
                .fold(px(0.0), |sum, (_, line)| sum + line.size(line_height).height);
            size(width, field_height(input.read(cx).composer, height, line_height))
        });
        (layout, ())
    }

    fn prepaint(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&gpui::InspectorElementId>,
        bounds: Bounds<Pixels>,
        _: &mut Self::RequestLayoutState,
        window: &mut Window,
        cx: &mut App,
    ) -> Prepaint {
        if self.input.read(cx).multiline {
            return self.prepaint_multiline(bounds, window, cx);
        }
        let input = self.input.read(cx);
        let state = input.state();
        let style = window.text_style();
        let focused = input.focus.is_focused(window);

        let (mut display, colour) = if state.is_empty() {
            (input.placeholder.clone(), rgb(PLACEHOLDER_COLOUR).into())
        } else {
            (SharedString::from(input.shown()), style.color)
        };
        // A field nobody is typing in cuts a long text at the end with an ellipsis, so a list of fields never shows the tail only.
        let ellipsised = !focused && !state.is_empty() && !input.masked && {
            let font_size = style.font_size.to_pixels(window.rem_size());
            let measure = |text: &str, window: &mut Window| {
                let run = TextRun { len: text.len(), font: style.font(), color: colour, background_color: None, underline: None, strikethrough: None };
                window.text_system().shape_line(SharedString::from(text.to_string()), font_size, &[run], None).width
            };
            if measure(&display, window) > bounds.size.width {
                let chars: Vec<char> = display.chars().collect();
                let (mut low, mut high) = (0usize, chars.len());
                while low < high {
                    let mid = (low + high).div_ceil(2);
                    let candidate: String = chars[..mid].iter().collect::<String>() + "\u{2026}";
                    if measure(&candidate, window) <= bounds.size.width { low = mid } else { high = mid - 1 }
                }
                display = SharedString::from(chars[..low].iter().collect::<String>() + "\u{2026}");
                true
            } else {
                false
            }
        };
        let run = TextRun {
            len: display.len(),
            font: style.font(),
            color: colour,
            background_color: None,
            underline: None,
            strikethrough: None,
        };
        let runs = match state.marked().filter(|_| !input.masked) {
            Some(marked) => vec![
                TextRun {
                    len: marked.start,
                    ..run.clone()
                },
                TextRun {
                    len: marked.end - marked.start,
                    underline: Some(UnderlineStyle {
                        color: Some(run.color),
                        thickness: px(1.0),
                        wavy: false,
                    }),
                    ..run.clone()
                },
                TextRun {
                    len: display.len() - marked.end,
                    ..run
                },
            ]
            .into_iter()
            .filter(|r| r.len > 0)
            .collect(),
            None => vec![run],
        };
        let font_size = style.font_size.to_pixels(window.rem_size());
        let line = window
            .text_system()
            .shape_line(display, font_size, &runs, None);

        // With no text the caret sits at the start, in front of the placeholder.
        let caret_x = if state.is_empty() || ellipsised {
            px(0.0)
        } else {
            line.x_for_index(input.shown_offset(state.cursor()))
        };
        let mut scroll_x = input.scroll_x;
        if caret_x - scroll_x > bounds.size.width - px(CARET_WIDTH) {
            scroll_x = caret_x - bounds.size.width + px(CARET_WIDTH);
        }
        if caret_x < scroll_x {
            scroll_x = caret_x;
        }
        // Never scroll past the end of the text, or deleting at the end would leave a gap on the right.
        let max_scroll = (line.width + px(CARET_WIDTH) - bounds.size.width).max(px(0.0));
        if scroll_x > max_scroll {
            scroll_x = max_scroll;
        }
        if scroll_x < px(0.0) || line.width <= bounds.size.width || ellipsised {
            scroll_x = px(0.0);
        }

        let selection = state.selection();
        let (selection_quad, caret) = if selection.is_empty() {
            let quad = caret_shown(focused, input.blink_on).then(|| {
                fill(
                    Bounds::new(
                        point(bounds.left() + caret_x - scroll_x, bounds.top()),
                        size(px(CARET_WIDTH), bounds.size.height),
                    ),
                    rgb(crate::ui::caret_colour_for(crate::ui::mode())),
                )
            });
            (Vec::new(), quad)
        } else {
            (
                vec![fill(
                    Bounds::from_corners(
                        point(
                            bounds.left() + line.x_for_index(input.shown_offset(selection.start))
                                - scroll_x,
                            bounds.top(),
                        ),
                        point(
                            bounds.left() + line.x_for_index(input.shown_offset(selection.end))
                                - scroll_x,
                            bounds.bottom(),
                        ),
                    ),
                    rgba(SELECTION_COLOUR),
                )],
                None,
            )
        };
        Prepaint {
            line: Some(line),
            lines: Vec::new(),
            scroll_x,
            scroll_y: px(0.0),
            caret,
            selection: selection_quad,
        }
    }

    fn paint(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&gpui::InspectorElementId>,
        bounds: Bounds<Pixels>,
        _: &mut Self::RequestLayoutState,
        prepaint: &mut Prepaint,
        window: &mut Window,
        cx: &mut App,
    ) {
        let focus = self.input.read(cx).focus.clone();
        window.handle_input(
            &focus,
            ElementInputHandler::new(bounds, self.input.clone()),
            cx,
        );
        let line_height = window.line_height();
        window.with_content_mask(Some(ContentMask { bounds }), |window| {
            for selection in prepaint.selection.drain(..) {
                window.paint_quad(selection);
            }
            let origin = point(bounds.origin.x - prepaint.scroll_x, bounds.origin.y);
            if let Some(line) = &prepaint.line {
                let _ = line.paint(origin, line_height, gpui::TextAlign::Left, None, window, cx);
            }
            let mut top = bounds.origin.y - prepaint.scroll_y;
            for (_, line) in &prepaint.lines {
                let _ = line.paint(
                    point(bounds.origin.x, top),
                    line_height,
                    gpui::TextAlign::Left,
                    None,
                    window,
                    cx,
                );
                top += line.size(line_height).height;
            }
            if let Some(caret) = prepaint.caret.take() {
                window.paint_quad(caret);
            }
        });
        let line = prepaint.line.clone();
        let lines = std::mem::take(&mut prepaint.lines);
        let scroll_x = prepaint.scroll_x;
        let scroll_y = prepaint.scroll_y;
        self.input.update(cx, |input, _| {
            // A line shaped from the placeholder says nothing about where the text's characters are.
            input.last_layout = line.filter(|_| !input.state.is_empty());
            input.last_lines = if input.state.is_empty() { Vec::new() } else { lines };
            // Positions in the text are measured from its first line, which a scrolled composer draws above the field.
            input.last_bounds = Some(Bounds::from_corners(bounds.origin - point(px(0.0), scroll_y), bounds.bottom_right()));
            input.scroll_x = scroll_x;
            input.scroll_y = scroll_y;
            input.follow_caret = false;
        });
    }
}

impl Render for TextInput {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let focused = self.focus.is_focused(window);
        if self.commit_on_blur && self.was_focused && !focused {
            cx.spawn(async move |this, cx| {
                let _ = this.update(cx, |_, cx| cx.emit(InputEvent::Submit));
            })
            .detach();
        }
        self.was_focused = focused;
        div()
            .key_context("TextInput")
            .track_focus(&self.focus)
            .cursor(CursorStyle::IBeam)
            .on_action(cx.listener(Self::backspace))
            .on_action(cx.listener(Self::delete))
            .on_action(cx.listener(Self::left))
            .on_action(cx.listener(Self::right))
            .on_action(cx.listener(Self::select_left))
            .on_action(cx.listener(Self::select_right))
            .on_action(cx.listener(Self::select_all))
            .on_action(cx.listener(Self::home))
            .on_action(cx.listener(Self::end))
            .on_action(cx.listener(Self::select_home))
            .on_action(cx.listener(Self::select_end))
            .on_action(cx.listener(Self::up))
            .on_action(cx.listener(Self::down))
            .on_action(cx.listener(Self::paste))
            .on_action(cx.listener(Self::cut))
            .on_action(cx.listener(Self::copy))
            .on_action(cx.listener(Self::submit))
            .on_action(cx.listener(Self::new_line))
            .on_scroll(cx.listener(Self::wheel))
            .on_action(cx.listener(Self::delete_word_left))
            .on_action(cx.listener(Self::delete_word_right))
            .on_action(cx.listener(Self::delete_to_line_start))
            .on_action(cx.listener(Self::delete_to_line_end))
            .on_action(cx.listener(Self::word_left))
            .on_action(cx.listener(Self::word_right))
            .on_action(cx.listener(Self::select_word_left))
            .on_action(cx.listener(Self::select_word_right))
            .on_action(cx.listener(Self::line_start))
            .on_action(cx.listener(Self::line_end))
            .on_action(cx.listener(Self::select_line_start))
            .on_action(cx.listener(Self::select_line_end))
            .on_action(cx.listener(Self::undo))
            .on_action(cx.listener(Self::redo))
            .on_mouse_down(MouseButton::Left, cx.listener(Self::on_mouse_down))
            .on_mouse_up(MouseButton::Left, cx.listener(Self::on_mouse_up))
            .on_mouse_up_out(MouseButton::Left, cx.listener(Self::on_mouse_up))
            .on_mouse_move(cx.listener(Self::on_mouse_move))
            .w_full()
            .child(TextElement { input: cx.entity() })
    }
}

#[cfg(test)]
mod tests {
    use gpui::TestAppContext;

    use super::*;

    #[test]
    fn a_composer_scrolls_only_as_far_as_the_caret_needs() {
        let at = |now: f32, caret: Option<f32>, tall: f32| f32::from(scrolled_to(px(now), caret.map(px), px(20.0), px(160.0), px(tall)));
        assert_eq!(at(0.0, Some(0.0), 20.0), 0.0, "a short text does not scroll");
        assert_eq!(at(0.0, Some(180.0), 200.0), 40.0, "the last line shows");
        assert_eq!(at(40.0, Some(100.0), 200.0), 40.0, "a caret in view moves nothing");
        assert_eq!(at(40.0, Some(20.0), 200.0), 20.0, "the caret above the field shows");
        assert_eq!(at(500.0, None, 200.0), 40.0, "the wheel stops at the end");
        assert_eq!(at(-30.0, None, 200.0), 0.0, "and at the start");
    }

    #[test]
    fn a_composer_attaches_pictures_and_long_texts_and_types_the_rest() {
        let text = |t: &str| pasted_files(&ClipboardItem::new_string(t.into())).unwrap();
        assert_eq!(text("two\nlines"), None);
        let long = text(&"line\n".repeat(61)).unwrap();
        assert!(long[0].ends_with("pasted-text.txt"));
        let mut tiff = std::io::Cursor::new(Vec::new());
        image::RgbaImage::new(3, 2).write_to(&mut tiff, image::ImageFormat::Tiff).unwrap();
        let picture = gpui::Image::from_bytes(gpui::ImageFormat::Tiff, tiff.into_inner());
        let files = pasted_files(&ClipboardItem::new_image(&picture)).unwrap().unwrap();
        assert!(files[0].ends_with("pasted-image.png"));
        assert_eq!(image::open(&files[0]).unwrap().into_rgba8().dimensions(), (3, 2));
        for file in [&long[0], &files[0]] {
            std::fs::remove_dir_all(file.parent().unwrap()).unwrap();
        }
    }

    #[gpui::test]
    fn a_masked_field_shows_a_bullet_for_each_character_and_maps_offsets(cx: &mut TestAppContext) {
        let input = cx.new(|cx| TextInput::masked("Key", cx));
        input.update(cx, |input, cx| {
            // Three characters, one of them made of several code points.
            input.set_text("a\u{1F468}\u{200D}\u{1F469}b", cx);
            assert_eq!(input.shown(), "\u{2022}\u{2022}\u{2022}");
            let bullet = '\u{2022}'.len_utf8();
            assert_eq!(input.shown_offset(0), 0);
            assert_eq!(input.shown_offset(1), bullet);
            assert_eq!(input.shown_offset(input.text().len()), 3 * bullet);
            assert_eq!(input.offset_of_shown(bullet), 1);
            assert_eq!(input.offset_of_shown(3 * bullet), input.text().len());
        });
        // A field that is not masked shows its text and maps offsets as they are.
        let plain = cx.new(|cx| TextInput::new("Key", cx));
        plain.update(cx, |input, cx| {
            input.set_text("secret", cx);
            assert_eq!(input.shown(), "secret");
            assert_eq!(input.shown_offset(3), 3);
            assert_eq!(input.offset_of_shown(3), 3);
        });
    }

    fn typed(text: &str) -> InputState {
        let mut s = InputState::new();
        s.insert(text);
        s
    }

    #[test]
    fn typing_puts_the_caret_after_the_text() {
        let mut s = InputState::new();
        s.insert("ab");
        s.insert("c");
        assert_eq!(s.text(), "abc");
        assert_eq!(s.cursor(), 3);
        assert!(s.selection().is_empty());
    }

    #[test]
    fn the_caret_moves_by_characters_and_stops_at_the_ends() {
        let mut s = typed("abc");
        s.left(false);
        assert_eq!(s.cursor(), 2);
        s.home(false);
        assert_eq!(s.cursor(), 0);
        s.left(false);
        assert_eq!(s.cursor(), 0);
        s.right(false);
        s.end(false);
        assert_eq!(s.cursor(), 3);
        s.right(false);
        assert_eq!(s.cursor(), 3);
    }

    #[test]
    fn typing_in_the_middle_inserts_at_the_caret() {
        let mut s = typed("ac");
        s.left(false);
        s.insert("b");
        assert_eq!(s.text(), "abc");
        assert_eq!(s.cursor(), 2);
    }

    #[test]
    fn backspace_and_delete_remove_one_character_around_the_caret() {
        let mut s = typed("abc");
        s.left(false);
        assert!(s.backspace());
        assert_eq!((s.text(), s.cursor()), ("ac", 1));
        assert!(s.delete());
        assert_eq!((s.text(), s.cursor()), ("a", 1));
        assert!(!s.delete());
        s.home(false);
        assert!(!s.backspace());
        assert_eq!(s.text(), "a");
    }

    #[test]
    fn a_character_made_of_several_code_points_moves_and_deletes_as_one() {
        let mut s = typed("a\u{1F468}\u{200D}\u{1F469}b");
        s.left(false);
        s.left(false);
        assert_eq!(s.cursor(), 1);
        s.right(false);
        assert_eq!(s.cursor(), "a\u{1F468}\u{200D}\u{1F469}".len());
        assert!(s.backspace());
        assert_eq!(s.text(), "ab");
    }

    #[test]
    fn shift_extends_the_selection_and_typing_replaces_it() {
        let mut s = typed("hello world");
        s.home(false);
        for _ in 0..5 {
            s.right(true);
        }
        assert_eq!(s.selection(), 0..5);
        assert_eq!(s.selected_text(), "hello");
        s.insert("bye");
        assert_eq!(s.text(), "bye world");
        assert_eq!(s.cursor(), 3);
    }

    #[test]
    fn the_selection_can_be_shrunk_and_flipped() {
        let mut s = typed("abcd");
        s.move_to(2, false);
        s.left(true);
        s.left(true);
        assert_eq!(s.selection(), 0..2);
        assert_eq!(s.cursor(), 0);
        s.right(true);
        assert_eq!(s.selection(), 1..2);
        // The anchor is the far end, so moving the caret past it flips the selection around it.
        s.move_to(4, true);
        assert_eq!(s.selection(), 2..4);
        s.move_to(0, true);
        assert_eq!(s.selection(), 0..2);
    }

    #[test]
    fn left_and_right_with_a_selection_collapse_it_to_that_side() {
        let mut s = typed("abcd");
        s.select_all();
        s.left(false);
        assert_eq!((s.selection(), s.cursor()), (0..0, 0));
        s.select_all();
        s.right(false);
        assert_eq!((s.selection(), s.cursor()), (4..4, 4));
    }

    #[test]
    fn backspace_deletes_the_selection_and_select_all_covers_everything() {
        let mut s = typed("abc");
        s.select_all();
        assert_eq!(s.selection(), 0..3);
        assert!(s.backspace());
        assert!(s.is_empty());
        assert_eq!(s.cursor(), 0);
    }

    #[test]
    fn a_click_offset_places_the_caret_and_shift_click_selects_to_it() {
        let mut s = typed("abcdef");
        s.move_to(2, false);
        assert_eq!((s.selection(), s.cursor()), (2..2, 2));
        s.move_to(5, true);
        assert_eq!(s.selection(), 2..5);
        s.move_to(99, false);
        assert_eq!(s.cursor(), 6, "an offset past the end lands at the end");
    }

    #[test]
    fn pasted_newlines_become_spaces_and_the_caret_follows_the_paste() {
        let mut s = typed("ab");
        s.left(false);
        s.insert("x\ny\r\nz");
        assert_eq!(s.text(), "ax y  zb");
        assert_eq!(s.cursor(), 1 + "x y  z".len());
    }

    #[test]
    fn take_returns_the_text_and_empties_the_field() {
        let mut s = typed("hello");
        assert_eq!(s.take(), "hello");
        assert!(s.is_empty());
        assert_eq!(s.cursor(), 0);
        s.set_text("back");
        assert_eq!((s.text(), s.cursor()), ("back", 4));
    }

    #[test]
    fn composition_replaces_its_own_marked_text_until_it_is_committed() {
        let mut s = typed("ab");
        s.replace_and_mark(None, "ni", None);
        assert_eq!(s.text(), "abni");
        assert_eq!(s.marked(), Some(2..4));
        s.replace_and_mark(None, "\u{4F60}", None);
        assert_eq!(s.text(), "ab\u{4F60}");
        assert_eq!(s.marked(), Some(2..5));
        s.replace(None, "\u{4F60}\u{597D}");
        assert_eq!(s.text(), "ab\u{4F60}\u{597D}");
        assert_eq!(s.marked(), None);
        assert_eq!(s.cursor(), s.text().len());
    }

    #[test]
    fn utf16_offsets_match_for_text_outside_the_basic_plane() {
        let s = typed("a\u{1F600}b");
        assert_eq!(s.offset_to_utf16(1), 1);
        assert_eq!(s.offset_to_utf16(5), 3);
        assert_eq!(s.offset_from_utf16(3), 5);
        assert_eq!(s.range_from_utf16(&(1..3)), 1..5);
    }

    #[test]
    fn the_caret_shows_only_in_the_focused_field_and_only_while_on() {
        assert!(caret_shown(true, true));
        assert!(!caret_shown(true, false));
        assert!(!caret_shown(false, true));
    }

    fn bound(action: &str) -> Vec<(String, gpui::Modifiers)> {
        key_bindings()
            .iter()
            .filter(|b| b.action().name().ends_with(action))
            .map(|b| {
                let key = b.keystrokes()[0].inner();
                (key.key.clone(), key.modifiers)
            })
            .collect()
    }

    #[test]
    fn option_backspace_on_a_mac_and_ctrl_backspace_elsewhere_delete_a_word() {
        let word = bound("DeleteWordLeft");
        assert_eq!(word.len(), 1);
        assert_eq!(word[0].0, "backspace");
        if cfg!(target_os = "macos") {
            assert!(word[0].1.alt && !word[0].1.control);
            let all: Vec<_> = ["LineStart", "LineEnd", "DeleteToLineEnd"].iter().flat_map(|a| bound(a)).collect();
            let keys: Vec<_> = all.iter().map(|(k, m)| (k.as_str(), m.control)).collect();
            assert!(keys.contains(&("a", true)) && keys.contains(&("e", true)) && keys.contains(&("k", true)));
        } else {
            assert!(word[0].1.control && !word[0].1.alt);
        }
    }

    #[test]
    fn a_word_ends_at_letters_and_digits_and_skips_punctuation_emoji_and_spaces() {
        let s = typed("hello, world");
        assert_eq!(s.previous_word(s.text().len()), 7);
        assert_eq!(s.previous_word(7), 0);
        assert_eq!(s.previous_word(0), 0);
        assert_eq!(s.next_word(0), 5);
        assert_eq!(s.next_word(5), s.text().len());
        // An emoji is no word: the word before it is reached over it.
        let e = typed("hi \u{1F44B} there");
        assert_eq!(e.previous_word(e.text().len()), 8);
        assert_eq!(e.previous_word(8), 0);
        assert_eq!(e.next_word(2), e.text().len());
        // Multi-byte letters count as letters, and offsets stay on character boundaries.
        let m = typed("h\u{e9}llo w\u{f6}rld");
        assert_eq!(m.previous_word(m.text().len()), 7);
        assert_eq!(m.next_word(0), 6);
        assert!(m.text().is_char_boundary(m.previous_word(m.text().len())));
    }

    #[test]
    fn deleting_to_the_start_or_end_of_a_line_leaves_the_other_lines() {
        let mut s = InputState::new();
        s.newlines = true;
        s.insert("one\ntwo three\nfour");
        let caret = "one\ntwo".len();
        assert_eq!(s.line_start(caret), 4);
        assert_eq!(s.line_end(caret), "one\ntwo three".len());
        s.move_to(caret, false);
        s.move_to(s.line_start(caret), true);
        s.insert("");
        assert_eq!(s.text(), "one\n three\nfour");
        let caret = "one\n".len();
        s.move_to(caret, false);
        s.move_to(s.line_end(caret), true);
        s.insert("");
        assert_eq!(s.text(), "one\n\nfour");
    }

    #[test]
    fn letters_typed_within_a_second_are_one_undo_step_and_redo_brings_them_back() {
        use std::time::{Duration, Instant};
        let t0 = Instant::now();
        let ms = |n| t0 + Duration::from_millis(n);
        let mut history = History::default();
        let mut s = InputState::new();
        history.reset(&s);
        for (text, at) in [("a", 0), ("ab", 400), ("abc", 900)] {
            s.set_text(text);
            history.record(&s, ms(at));
        }
        // More than a second after the last letter starts a new step.
        s.set_text("abcd");
        history.record(&s, ms(2_500));
        // A space ends the run too.
        s.set_text("abcd ");
        history.record(&s, ms(2_600));
        assert_eq!(history.undo.len(), 3);
        let back = history.undo(&s).unwrap();
        assert_eq!(back.text(), "abcd");
        let back = history.undo(&back).unwrap();
        assert_eq!(back.text(), "abc");
        let back = history.undo(&back).unwrap();
        assert_eq!(back.text(), "");
        assert!(history.undo(&back).is_none());
        let forward = history.redo(&back).unwrap();
        assert_eq!(forward.text(), "abc");
        // A new edit drops what was undone.
        let mut s = forward;
        s.set_text("abcx");
        history.record(&s, ms(9_000));
        assert!(history.redo(&s).is_none());
    }

    #[test]
    fn a_composer_is_one_line_tall_at_least_and_eight_at_most() {
        let line = px(20.0);
        let tall = |lines: f32| f32::from(field_height(true, line * lines, line));
        assert_eq!(tall(0.0), 20.0);
        assert_eq!(tall(1.0), 20.0);
        assert_eq!(tall(5.0), 100.0);
        assert_eq!(tall(8.0), 160.0);
        assert_eq!(tall(10.0), 160.0, "a 10 line message stops growing at 8 lines");
        assert_eq!(f32::from(field_height(false, line, line)), 60.0, "a multiline field is three lines at least");
        assert_eq!(f32::from(field_height(false, line * 12.0, line)), 240.0);
    }

    #[test]
    fn a_paste_is_files_a_long_text_a_picture_or_text_to_type() {
        let kind = |item: &ClipboardItem| match classify_paste(item) {
            PasteKind::Files(_) => "files",
            PasteKind::LongText(_) => "long",
            PasteKind::Picture(_) => "picture",
            PasteKind::Type => "type",
        };
        let text = |t: String| kind(&ClipboardItem::new_string(t));
        assert_eq!(text("hello".into()), "type");
        assert_eq!(text("x".repeat(PASTE_CHARS)), "type");
        assert_eq!(text("x".repeat(PASTE_CHARS + 1)), "long");
        assert_eq!(text("a\n".repeat(PASTE_LINES)), "type");
        assert_eq!(text("a\n".repeat(PASTE_LINES + 1)), "long");
        assert_eq!(text(String::new()), "type");
        for format in [
            gpui::ImageFormat::Png,
            gpui::ImageFormat::Jpeg,
            gpui::ImageFormat::Gif,
            gpui::ImageFormat::Webp,
            gpui::ImageFormat::Tiff,
            gpui::ImageFormat::Bmp,
        ] {
            let picture = gpui::Image::from_bytes(format, vec![1, 2, 3]);
            assert_eq!(kind(&ClipboardItem::new_image(&picture)), "picture", "{format:?}");
        }
        let files = ClipboardItem {
            entries: vec![gpui::ClipboardEntry::ExternalPaths(gpui::ExternalPaths(vec![std::path::PathBuf::from("/tmp/a.txt")].into()))],
        };
        assert_eq!(kind(&files), "files");
        // Text plus a picture of that text pastes the text.
        let picture = gpui::Image::from_bytes(gpui::ImageFormat::Png, vec![1]);
        let both = ClipboardItem {
            entries: vec![
                gpui::ClipboardEntry::String(gpui::ClipboardString::new("short".into())),
                gpui::ClipboardEntry::Image(picture),
            ],
        };
        assert_eq!(kind(&both), "type");
    }
}
