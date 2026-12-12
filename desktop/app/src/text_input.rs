//! The one single-line text field every window uses: the chat composer, the new-task field and the hotkey field.
//!
//! `InputState` holds the text, the caret and the selection, and has no GPUI in it, so unit tests cover editing and caret
//! movement. `TextInput` is the view on top of it. It takes typing, IME composition and the clipboard through GPUI's
//! `EntityInputHandler`, draws a blinking caret at the insertion point (behind the placeholder when the field is empty), a
//! selection, and places the caret where a click lands.

use std::ops::Range;
use std::time::Duration;

use gpui::{
    actions, div, fill, point, prelude::*, px, relative, rgb, rgba, size, App, Bounds,
    ClipboardItem, ContentMask, Context, CursorStyle, Element, ElementId, ElementInputHandler,
    Entity, EntityInputHandler, EventEmitter, FocusHandle, Focusable, GlobalElementId, KeyBinding,
    LayoutId, MouseButton, MouseDownEvent, MouseMoveEvent, MouseUpEvent, PaintQuad, Pixels, Point,
    ShapedLine, SharedString, Style, TextRun, UTF16Selection, UnderlineStyle, Window,
};
use unicode_segmentation::UnicodeSegmentation;

/// How long the caret stays on, and then off.
const BLINK: Duration = Duration::from_millis(530);
const CARET_WIDTH: f32 = 1.5;
const CARET_COLOUR: u32 = 0xe0e0e0;
const PLACEHOLDER_COLOUR: u32 = 0x6b7280;
const SELECTION_COLOUR: u32 = 0x0a6cf066;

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
    last_bounds: Option<Bounds<Pixels>>,
    /// How far the text is scrolled left so the caret stays in view.
    scroll_x: Pixels,
    selecting: bool,
    blink_on: bool,
    blink_epoch: usize,
}

impl TextInput {
    pub fn new(placeholder: impl Into<SharedString>, cx: &mut Context<Self>) -> Self {
        let mut input = Self {
            focus: cx.focus_handle(),
            placeholder: placeholder.into(),
            state: InputState::new(),
            last_layout: None,
            last_bounds: None,
            scroll_x: px(0.0),
            selecting: false,
            blink_on: true,
            blink_epoch: 0,
        };
        input.restart_blink(cx);
        input
    }

    pub fn text(&self) -> &str {
        self.state.text()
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
    fn paste(&mut self, _: &Paste, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(text) = cx.read_from_clipboard().and_then(|item| item.text()) {
            self.state.insert(&text);
            self.edited(window, cx);
        }
    }
    fn copy(&mut self, _: &Copy, _: &mut Window, cx: &mut Context<Self>) {
        if !self.state.selection().is_empty() {
            cx.write_to_clipboard(ClipboardItem::new_string(
                self.state.selected_text().to_string(),
            ));
        }
    }
    fn cut(&mut self, _: &Cut, window: &mut Window, cx: &mut Context<Self>) {
        if !self.state.selection().is_empty() {
            cx.write_to_clipboard(ClipboardItem::new_string(
                self.state.selected_text().to_string(),
            ));
            self.state.insert("");
            self.edited(window, cx);
        }
    }
    fn submit(&mut self, _: &Submit, _: &mut Window, cx: &mut Context<Self>) {
        cx.emit(InputEvent::Submit);
    }

    fn on_mouse_down(
        &mut self,
        event: &MouseDownEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        window.focus(&self.focus, cx);
        self.selecting = true;
        let offset = self.index_for_position(event.position);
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
            let offset = self.index_for_position(event.position);
            self.state.move_to(offset, true);
            self.moved(window, cx);
        }
    }

    /// The byte offset of the character nearest the pointer, as the text was last drawn.
    fn index_for_position(&self, position: Point<Pixels>) -> usize {
        if self.state.is_empty() {
            return 0;
        }
        let (Some(bounds), Some(line)) = (self.last_bounds.as_ref(), self.last_layout.as_ref())
        else {
            return 0;
        };
        // One line: only the x position counts, so a drag that leaves the field above or below keeps selecting along the line.
        line.closest_index_for_x(position.x - bounds.left() + self.scroll_x)
    }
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
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<Bounds<Pixels>> {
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
                bounds.left() + line.x_for_index(range.start) - self.scroll_x,
                bounds.top(),
            ),
            point(
                bounds.left() + line.x_for_index(range.end) - self.scroll_x,
                bounds.bottom(),
            ),
        ))
    }

    fn character_index_for_point(
        &mut self,
        point: Point<Pixels>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<usize> {
        let line_point = self.last_bounds?.localize(&point)?;
        let line = self.last_layout.as_ref()?;
        let index = line.closest_index_for_x(line_point.x + self.scroll_x);
        Some(self.state.offset_to_utf16(index))
    }
}

/// Draws the line, the selection and the caret, and registers the field as the window's text input.
struct TextElement {
    input: Entity<TextInput>,
}

struct Prepaint {
    line: ShapedLine,
    scroll_x: Pixels,
    caret: Option<PaintQuad>,
    selection: Option<PaintQuad>,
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
        style.size.height = window.line_height().into();
        (window.request_layout(style, [], cx), ())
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
        let input = self.input.read(cx);
        let state = input.state();
        let style = window.text_style();
        let focused = input.focus.is_focused(window);

        let (display, colour) = if state.is_empty() {
            (input.placeholder.clone(), rgb(PLACEHOLDER_COLOUR).into())
        } else {
            (SharedString::from(state.text().to_string()), style.color)
        };
        let run = TextRun {
            len: display.len(),
            font: style.font(),
            color: colour,
            background_color: None,
            underline: None,
            strikethrough: None,
        };
        let runs = match state.marked() {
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
        let caret_x = if state.is_empty() {
            px(0.0)
        } else {
            line.x_for_index(state.cursor())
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
        if scroll_x < px(0.0) || line.width <= bounds.size.width {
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
            (None, quad)
        } else {
            (
                Some(fill(
                    Bounds::from_corners(
                        point(
                            bounds.left() + line.x_for_index(selection.start) - scroll_x,
                            bounds.top(),
                        ),
                        point(
                            bounds.left() + line.x_for_index(selection.end) - scroll_x,
                            bounds.bottom(),
                        ),
                    ),
                    rgba(SELECTION_COLOUR),
                )),
                None,
            )
        };
        Prepaint {
            line,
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
        window.with_content_mask(Some(ContentMask { bounds }), |window| {
            if let Some(selection) = prepaint.selection.take() {
                window.paint_quad(selection);
            }
            let origin = point(bounds.origin.x - prepaint.scroll_x, bounds.origin.y);
            let _ = prepaint.line.paint(
                origin,
                window.line_height(),
                gpui::TextAlign::Left,
                None,
                window,
                cx,
            );
            if let Some(caret) = prepaint.caret.take() {
                window.paint_quad(caret);
            }
        });
        let line = prepaint.line.clone();
        let scroll_x = prepaint.scroll_x;
        self.input.update(cx, |input, _| {
            // A line shaped from the placeholder says nothing about where the text's characters are.
            input.last_layout = (!input.state.is_empty()).then_some(line);
            input.last_bounds = Some(bounds);
            input.scroll_x = scroll_x;
        });
    }
}

impl Render for TextInput {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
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
    use super::*;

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
