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
const CARET_COLOUR: u32 = 0xe0e0e0;
const PLACEHOLDER_COLOUR: u32 = 0x6b7280;
const SELECTION_COLOUR: u32 = 0x0a6cf066;
/// What a masked field shows for each character.
const MASK: char = '\u{2022}';
/// How many lines a multiline field is tall at least.
const MIN_LINES: f32 = 3.0;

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
    ]
);

/// Registers the keys of every text field. Call once at start.
pub fn bind_keys(cx: &mut App) {
    // Cmd on a Mac, Ctrl elsewhere.
    let (all, paste, copy, cut) = if cfg!(target_os = "macos") {
        ("cmd-a", "cmd-v", "cmd-c", "cmd-x")
    } else {
        ("ctrl-a", "ctrl-v", "ctrl-c", "ctrl-x")
    };
    cx.bind_keys([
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
    ]);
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

    /// Types `text` over the composed text, else over the selection, and puts the caret after it.
    pub fn insert(&mut self, text: &str) {
        self.replace(None, text);
    }

    /// Replaces `range` (bytes), else the composed text, else the selection, with `text`. Newlines become spaces: the field has one line.
    pub fn replace(&mut self, range: Option<Range<usize>>, text: &str) {
        let range = range
            .or_else(|| self.marked.clone())
            .unwrap_or_else(|| self.selected.clone());
        let text = text.replace(['\r', '\n'], " ");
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
        let text = text.replace(['\r', '\n'], " ");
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
}

impl EventEmitter<InputEvent> for TextInput {}

pub struct TextInput {
    focus: FocusHandle,
    placeholder: SharedString,
    state: InputState,
    last_layout: Option<ShapedLine>,
    /// A multiline field's lines as last drawn, each with the offset where it starts.
    last_lines: Vec<(usize, WrappedLine)>,
    last_bounds: Option<Bounds<Pixels>>,
    multiline: bool,
    masked: bool,
    /// How far the text is scrolled left so the caret stays in view.
    scroll_x: Pixels,
    selecting: bool,
    blink_on: bool,
    blink_epoch: usize,
    /// Emits `InputEvent::Submit` when the field loses focus, as a settings field commits when the person moves on.
    commit_on_blur: bool,
    was_focused: bool,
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
            masked: false,
            scroll_x: px(0.0),
            selecting: false,
            blink_on: true,
            blink_epoch: 0,
            commit_on_blur: false,
            was_focused: false,
        };
        input.restart_blink(cx);
        input
    }

    /// A field that wraps long lines, takes Enter as a new line and grows with its text. It never emits `InputEvent::Submit`.
    pub fn set_placeholder(&mut self, text: impl Into<SharedString>, cx: &mut Context<Self>) {
        let text = text.into();
        if self.placeholder != text {
            self.placeholder = text;
            cx.notify();
        }
    }

    pub fn multiline(placeholder: impl Into<SharedString>, cx: &mut Context<Self>) -> Self {
        let mut input = Self::new(placeholder, cx);
        input.multiline = true;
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

    pub fn set_text(&mut self, text: &str, cx: &mut Context<Self>) {
        self.state.set_text(text);
        self.changed(cx);
    }

    /// The text, and the field empty again.
    pub fn take_text(&mut self, cx: &mut Context<Self>) -> String {
        let text = self.state.take();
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
        self.changed(cx);
    }

    fn edited(&mut self, window: &Window, cx: &mut Context<Self>) {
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
        if let Some(text) = cx.read_from_clipboard().and_then(|item| item.text()) {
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
        if self.multiline {
            self.state.insert("\n");
            self.edited(window, cx);
        } else {
            cx.emit(InputEvent::Submit);
        }
    }

    fn on_mouse_down(
        &mut self,
        event: &MouseDownEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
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
                bounds.origin + at,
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
                    rgb(CARET_COLOUR),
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
            size(width, height.max(line_height * MIN_LINES))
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
                    rgb(CARET_COLOUR),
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
            let mut top = bounds.origin.y;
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
        self.input.update(cx, |input, _| {
            // A line shaped from the placeholder says nothing about where the text's characters are.
            input.last_layout = line.filter(|_| !input.state.is_empty());
            input.last_lines = if input.state.is_empty() { Vec::new() } else { lines };
            input.last_bounds = Some(bounds);
            input.scroll_x = scroll_x;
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
}
