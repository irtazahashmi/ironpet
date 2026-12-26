//! Text that can be selected with the mouse, and the selection state that goes with it. GPUI 0.3 has no selectable text, so
//! `SelectableText` wraps a `StyledText` the way `InteractiveText` does: it lays the text out, registers where each piece of it
//! is, and paints the selection under the glyphs. The model (`text_selection` in shell-core) says what is selected; this file
//! turns pointer positions into places in the text and places into rectangles.
//!
//! The pieces register themselves while the window prepaints, and the registry starts empty each render, so nothing is kept in
//! window coordinates from one frame to the next. One set of window-level mouse listeners (see `ChatView`) drives presses, drags
//! and releases, and only looks at the pieces of the message where the drag began.

use std::cell::{Cell, RefCell};
use std::collections::BTreeMap;
use std::ops::Range;
use std::rc::Rc;
use std::sync::Arc;

use gpui::{
    fill, point, App, Bounds, CursorStyle, Element, ElementId, GlobalElementId, Hitbox, HitboxBehavior, Hsla, InspectorElementId,
    LayoutId, MouseDownEvent, Pixels, Point, SharedString, StyledText, TextLayout, Window,
};
use unicode_segmentation::UnicodeSegmentation;
use ironpet_shell_core::text_selection::{
    clamp, click_range, copy_text, extend, grow, range_in, select_all, PieceKey, PieceKind, PieceText, Selection, SelectionPoint,
};

/// The addresses of the links of a piece, with their byte ranges.
pub(crate) type Links = Rc<Vec<(Range<usize>, String)>>;

/// The selection state of one transcript, shared by every piece and by the view that drives it.
pub(crate) type Shared = Rc<RefCell<TranscriptSelection>>;

pub(crate) fn shared() -> Shared {
    Rc::new(RefCell::new(TranscriptSelection::new()))
}

/// Where a piece of text was laid out in the last frame.
struct Piece {
    text: SharedString,
    kind: PieceKind,
    layout: TextLayout,
    hitbox: Hitbox,
    links: Links,
}

/// A press that has not been released yet.
struct Drag {
    message: Arc<str>,
    clicks: usize,
    /// For a double or triple click, the word or line it selected: the drag grows from it in whole words or lines.
    origin: Option<(PieceKey, Range<usize>)>,
    press: SelectionPoint,
    /// The link under the press, as a piece and the link's number in it.
    link: Option<(PieceKey, usize)>,
    moved: bool,
}

pub(crate) struct TranscriptSelection {
    pieces: BTreeMap<PieceKey, Piece>,
    selection: Option<Selection>,
    drag: Option<Drag>,
    /// What a click on a link calls. Tests replace it.
    pub opener: Rc<dyn Fn(&str)>,
    /// Parts of the transcript that act on a press themselves, such as the "Ask about this" button. A press inside one does not
    /// clear the selection.
    shields: Vec<Bounds<Pixels>>,
    /// How many pieces were registered, and how many times a piece asked for its selected range while a selection existed.
    pub registrations: usize,
    lookups: Cell<usize>,
}

impl TranscriptSelection {
    fn new() -> Self {
        Self {
            pieces: BTreeMap::new(),
            selection: None,
            drag: None,
            opener: Rc::new(crate::tasks_view::open_in_browser),
            shields: Vec::new(),
            registrations: 0,
            lookups: Cell::new(0),
        }
    }

    /// Forgets the layout of the last frame. The pieces of the next one register as they are prepainted.
    pub fn begin_frame(&mut self) {
        self.pieces.clear();
        self.shields.clear();
    }

    fn register(&mut self, key: PieceKey, piece: Piece) {
        self.registrations += 1;
        self.pieces.insert(key, piece);
    }

    pub fn add_shield(&mut self, bounds: Bounds<Pixels>) {
        self.shields.push(bounds);
    }

    pub fn in_shield(&self, position: Point<Pixels>) -> bool {
        self.shields.iter().any(|b| b.contains(&position))
    }

    /// The selection, even when it covers nothing yet.
    #[cfg(test)]
    pub fn selection(&self) -> Option<&Selection> {
        self.selection.as_ref()
    }

    /// Sets the selection, for previews.
    #[cfg(feature = "previews")]
    pub fn set_selection(&mut self, selection: Selection) {
        self.selection = Some(selection);
    }

    /// True when some text is selected: not a press that has not moved.
    pub fn has_selection(&self) -> bool {
        self.selection.as_ref().is_some_and(|s| !s.is_collapsed())
    }

    pub fn dragging(&self) -> bool {
        self.drag.is_some()
    }

    /// Drops the selection and any drag. True when something was there.
    pub fn clear(&mut self) -> bool {
        let had = self.selection.is_some() || self.drag.is_some();
        self.selection = None;
        self.drag = None;
        had
    }

    /// The range of `key` that is selected, for painting. Nothing is looked up while there is no selection.
    pub fn selected_range(&self, key: &PieceKey, text: &str) -> Option<Range<usize>> {
        let selection = self.selection.as_ref()?;
        self.lookups.set(self.lookups.get() + 1);
        range_in(selection, key, text)
    }

    /// How many times `selected_range` did work.
    #[cfg(test)]
    pub fn lookups(&self) -> usize {
        self.lookups.get()
    }

    /// The pieces of a message in reading order.
    pub fn pieces_of(&self, message: &str) -> Vec<PieceText> {
        let start = PieceKey::new(message, &[]);
        self.pieces
            .range(start..)
            .take_while(|(key, _)| &*key.message == message)
            .map(|(key, piece)| PieceText { key: key.clone(), text: piece.text.to_string(), kind: piece.kind.clone() })
            .collect()
    }

    /// The selected text as plain text, and the message it is in.
    pub fn selected_text(&self) -> Option<(Arc<str>, String)> {
        let selection = self.selection.as_ref().filter(|s| !s.is_collapsed())?;
        let message = selection.anchor.piece.message.clone();
        let text = copy_text(&self.pieces_of(&message), selection);
        Some((message, text))
    }

    /// Selects the whole message that has the selection. False when nothing is selected.
    pub fn select_all(&mut self) -> bool {
        let Some(message) = self.selection.as_ref().map(|s| s.anchor.piece.message.clone()) else { return false };
        match select_all(&self.pieces_of(&message)) {
            Some(all) => {
                self.selection = Some(all);
                true
            }
            None => false,
        }
    }

    /// Where the selection ends, in window coordinates: the top left of the line that holds the end.
    pub fn end_position(&self) -> Option<Point<Pixels>> {
        let selection = self.selection.as_ref().filter(|s| !s.is_collapsed())?;
        let (_, end) = selection.ordered();
        let piece = self.pieces.get(&end.piece)?;
        piece.layout.position_for_index(clamp(&piece.text, end.offset))
    }

    /// The piece under the pointer, which is the one whose text it is over and that nothing covers.
    fn piece_at(&self, position: Point<Pixels>, window: &Window) -> Option<PieceKey> {
        self.pieces
            .iter()
            .find(|(_, piece)| piece.hitbox.bounds.contains(&position) && piece.hitbox.is_hovered(window))
            .map(|(key, _)| key.clone())
    }

    /// The piece of `message` nearest to the pointer: the one it is over, else the closest one by height and then by width. A drag
    /// that leaves the message ends at its start or its end.
    fn nearest(&self, message: &Arc<str>, position: Point<Pixels>) -> Option<PieceKey> {
        let start = PieceKey { message: message.clone(), path: Vec::new() };
        let mut best: Option<(PieceKey, (f32, f32))> = None;
        for (key, piece) in self.pieces.range(start..) {
            if key.message != *message {
                break;
            }
            let b = piece.hitbox.bounds;
            let gap = |value: Pixels, low: Pixels, high: Pixels| f32::from(if value < low { low - value } else if value > high { value - high } else { Pixels::ZERO });
            let score = (gap(position.y, b.top(), b.bottom()), gap(position.x, b.left(), b.right()));
            if best.as_ref().is_none_or(|(_, s)| score.0 < s.0 || (score.0 == s.0 && score.1 < s.1)) {
                best = Some((key.clone(), score));
            }
        }
        best.map(|(key, _)| key)
    }

    /// The place in the text the pointer is at, and whether it is over a glyph. Over the right half of a character it is the end of
    /// that character, as in a text editor.
    fn offset_at(piece: &Piece, position: Point<Pixels>) -> (usize, bool) {
        let hit = piece.layout.index_for_position(position);
        let offset = match hit {
            Ok(ix) => {
                let ix = clamp(&piece.text, ix);
                let width = piece.text[ix..].graphemes(true).next().map_or(0, str::len);
                match (width, piece.layout.position_for_index(ix), piece.layout.position_for_index(ix + width)) {
                    (1.., Some(from), Some(to)) if from.y == to.y && position.x > (from.x + to.x) / 2.0 => ix + width,
                    _ => ix,
                }
            }
            Err(nearest) => clamp(&piece.text, nearest),
        };
        (offset, hit.is_ok())
    }

    /// A point inside the character at `offset`, in window coordinates, for tests to press and drag at.
    #[cfg(test)]
    pub fn point_at(&self, key: &PieceKey, offset: usize) -> Option<Point<Pixels>> {
        use gpui::px;
        let piece = self.pieces.get(key)?;
        let at = piece.layout.position_for_index(offset)?;
        Some(point(at.x + px(1.0), at.y + piece.layout.line_height() / 2.0))
    }

    /// The shields of the last frame, for tests.
    #[cfg(test)]
    pub fn shields(&self) -> &[Bounds<Pixels>] {
        &self.shields
    }

    /// A left press. True when it landed on message text, which it selects as the click count and the shift key say.
    pub fn press(&mut self, event: &MouseDownEvent, window: &Window) -> bool {
        let Some(key) = self.piece_at(event.position, window) else { return false };
        let piece = &self.pieces[&key];
        let (offset, over_glyph) = Self::offset_at(piece, event.position);
        let link = over_glyph
            .then(|| piece.layout.index_for_position(event.position).ok())
            .flatten()
            .and_then(|ix| piece.links.iter().position(|(range, _)| range.contains(&ix)))
            .map(|ix| (key.clone(), ix));
        let range = (event.click_count >= 2).then(|| click_range(&piece.kind, &piece.text, offset, event.click_count));
        let point = SelectionPoint { piece: key.clone(), offset };
        let mut drag = Drag { message: key.message.clone(), clicks: event.click_count, origin: None, press: point.clone(), link, moved: false };
        let same_message = self.selection.as_ref().is_some_and(|s| *s.anchor.piece.message == *key.message);
        if event.modifiers.shift && same_message {
            self.selection = Some(extend(self.selection.as_ref(), point));
            drag.moved = true;
            drag.link = None;
        } else if let Some(range) = range {
            self.selection = Some(Selection {
                anchor: SelectionPoint { piece: key.clone(), offset: range.start },
                head: SelectionPoint { piece: key.clone(), offset: range.end },
            });
            drag.origin = Some((key, range));
            drag.link = None;
        } else {
            self.selection = Some(Selection { anchor: point.clone(), head: point });
        }
        self.drag = Some(drag);
        true
    }

    /// The pointer moved with the button down. True when the selection changed. Returns at once when no press is active.
    pub fn drag_to(&mut self, position: Point<Pixels>) -> bool {
        let Some(drag) = self.drag.as_ref() else { return false };
        let Some(key) = self.nearest(&drag.message, position) else { return false };
        let piece = &self.pieces[&key];
        let (offset, _) = Self::offset_at(piece, position);
        let point = SelectionPoint { piece: key.clone(), offset };
        let next = match &drag.origin {
            Some((origin_key, origin)) if *origin_key == key => {
                let unit = click_range(&piece.kind, &piece.text, offset, drag.clicks);
                let (anchor, head) = grow(origin, &unit);
                Selection {
                    anchor: SelectionPoint { piece: key.clone(), offset: anchor },
                    head: SelectionPoint { piece: key.clone(), offset: head },
                }
            }
            Some((origin_key, origin)) => {
                let anchor = if key < *origin_key { origin.end } else { origin.start };
                Selection { anchor: SelectionPoint { piece: origin_key.clone(), offset: anchor }, head: point.clone() }
            }
            None => match &self.selection {
                Some(selection) => Selection { anchor: selection.anchor.clone(), head: point.clone() },
                None => Selection { anchor: point.clone(), head: point.clone() },
            },
        };
        let moved = point != drag.press;
        let changed = self.selection.as_ref() != Some(&next);
        self.selection = Some(next);
        if let Some(drag) = self.drag.as_mut() {
            if moved {
                drag.moved = true;
                drag.link = None;
            }
        }
        changed
    }

    /// The button went up. Returns the address of a link when the press and the release were on it with no drag between.
    pub fn release(&mut self, position: Point<Pixels>) -> Option<String> {
        let drag = self.drag.take()?;
        if self.selection.as_ref().is_some_and(Selection::is_collapsed) {
            self.selection = None;
        }
        let (key, ix) = drag.link.filter(|_| !drag.moved && drag.clicks == 1)?;
        let piece = self.pieces.get(&key)?;
        let at = piece.layout.index_for_position(position).ok()?;
        let (range, url) = piece.links.get(ix)?;
        range.contains(&at).then(|| url.clone())
    }
}

/// The pointer over text: a hand over a link, the text cursor elsewhere.
pub(crate) fn cursor_for(links: &[(Range<usize>, String)], index: Option<usize>) -> CursorStyle {
    match index {
        Some(ix) if links.iter().any(|(range, _)| range.contains(&ix)) => CursorStyle::PointingHand,
        _ => CursorStyle::IBeam,
    }
}

/// One rectangle for each wrapped line the range touches, in window coordinates.
pub(crate) fn selection_rects(layout: &TextLayout, range: Range<usize>) -> Vec<Bounds<Pixels>> {
    let bounds = layout.bounds();
    let line_height = layout.line_height();
    let mut rects = Vec::new();
    let (mut base, mut top) = (0usize, bounds.origin.y);
    for wrapped in layout.line_layouts() {
        let len = wrapped.len();
        let unwrapped = &wrapped.unwrapped_layout;
        let rows = wrapped.wrap_boundaries.len() + 1;
        if range.end > base && range.start <= base + len {
            // Where each wrapped line of this paragraph starts, as an offset into it.
            let starts: Vec<usize> = std::iter::once(0)
                .chain(wrapped.wrap_boundaries.iter().map(|b| unwrapped.runs[b.run_ix].glyphs[b.glyph_ix].index))
                .collect();
            for (row, start) in starts.iter().enumerate() {
                let end = starts.get(row + 1).copied().unwrap_or(len);
                let from = range.start.saturating_sub(base).max(*start);
                let to = (range.end - base).min(end);
                if from < to {
                    let (left, right) = (unwrapped.x_for_index(from) - unwrapped.x_for_index(*start), unwrapped.x_for_index(to) - unwrapped.x_for_index(*start));
                    let y = top + line_height * row as f32;
                    rects.push(Bounds::from_corners(point(bounds.left() + left, y), point(bounds.left() + right, y + line_height)));
                }
            }
        }
        top += line_height * rows as f32;
        base += len + 1;
    }
    rects
}

/// Text with runs that can be selected and has links. It registers itself in the transcript's selection state.
pub(crate) struct SelectableText {
    id: ElementId,
    text: StyledText,
    plain: SharedString,
    links: Links,
    key: PieceKey,
    kind: PieceKind,
    state: Shared,
    colour: Hsla,
}

impl SelectableText {
    /// `plain` is the text of `text` without its runs, which is what a copy writes.
    pub fn new(id: impl Into<ElementId>, text: StyledText, plain: SharedString, links: Links, key: PieceKey, kind: PieceKind, state: Shared, colour: Hsla) -> Self {
        Self { id: id.into(), text, plain, links, key, kind, state, colour }
    }
}

impl Element for SelectableText {
    type RequestLayoutState = ();
    type PrepaintState = Hitbox;

    fn id(&self) -> Option<ElementId> {
        Some(self.id.clone())
    }

    fn source_location(&self) -> Option<&'static core::panic::Location<'static>> {
        None
    }

    fn request_layout(&mut self, _id: Option<&GlobalElementId>, inspector_id: Option<&InspectorElementId>, window: &mut Window, cx: &mut App) -> (LayoutId, ()) {
        self.text.request_layout(None, inspector_id, window, cx)
    }

    fn prepaint(&mut self, _id: Option<&GlobalElementId>, inspector_id: Option<&InspectorElementId>, bounds: Bounds<Pixels>, state: &mut (), window: &mut Window, cx: &mut App) -> Hitbox {
        self.text.prepaint(None, inspector_id, bounds, state, window, cx);
        let hitbox = window.insert_hitbox(bounds, HitboxBehavior::Normal);
        self.state.borrow_mut().register(
            self.key.clone(),
            Piece { text: self.plain.clone(), kind: self.kind.clone(), layout: self.text.layout().clone(), hitbox: hitbox.clone(), links: self.links.clone() },
        );
        hitbox
    }

    fn paint(&mut self, _id: Option<&GlobalElementId>, inspector_id: Option<&InspectorElementId>, bounds: Bounds<Pixels>, _: &mut (), hitbox: &mut Hitbox, window: &mut Window, cx: &mut App) {
        let layout = self.text.layout().clone();
        let range = self.state.borrow().selected_range(&self.key, &self.plain);
        match range {
            Some(range) => {
                // The run backgrounds (inline code) first, then the selection, then the glyphs, so the text stays readable on it.
                let _ = layout.paint_background(window, cx);
                for rect in selection_rects(&layout, range) {
                    window.paint_quad(fill(rect, self.colour));
                }
                let _ = layout.paint_foreground(window, cx);
            }
            None => self.text.paint(None, inspector_id, bounds, &mut (), &mut (), window, cx),
        }
        if hitbox.is_hovered(window) {
            let index = layout.index_for_position(window.mouse_position()).ok();
            window.set_cursor_style(cursor_for(&self.links, index), hitbox);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_pointer_is_a_hand_over_a_link_and_a_text_cursor_over_the_rest() {
        let links = vec![(4..9, "https://example.com".to_string())];
        assert_eq!(cursor_for(&links, Some(4)), CursorStyle::PointingHand);
        assert_eq!(cursor_for(&links, Some(8)), CursorStyle::PointingHand);
        assert_eq!(cursor_for(&links, Some(9)), CursorStyle::IBeam);
        assert_eq!(cursor_for(&links, Some(0)), CursorStyle::IBeam);
        assert_eq!(cursor_for(&links, None), CursorStyle::IBeam);
        assert_eq!(cursor_for(&[], Some(0)), CursorStyle::IBeam);
    }

    #[test]
    fn a_selection_state_with_no_selection_does_no_lookups_however_many_pieces_ask() {
        let state = shared();
        let state = state.borrow();
        let keys: Vec<_> = (0..300u32).flat_map(|m| (0..4u32).map(move |p| PieceKey::new(format!("m{m}"), &[p]))).collect();
        for _ in 0..100 {
            for key in &keys {
                assert_eq!(state.selected_range(key, "some text"), None);
            }
        }
        assert_eq!(state.lookups(), 0, "100 frames of 1,200 pieces without a selection looked nothing up");
    }

    #[test]
    fn with_a_selection_only_the_pieces_that_ask_are_looked_up() {
        let state = shared();
        state.borrow_mut().selection = Some(Selection {
            anchor: SelectionPoint { piece: PieceKey::new("m1", &[0]), offset: 1 },
            head: SelectionPoint { piece: PieceKey::new("m1", &[2]), offset: 3 },
        });
        let state = state.borrow();
        assert_eq!(state.selected_range(&PieceKey::new("m1", &[1]), "middle"), Some(0..6));
        assert_eq!(state.selected_range(&PieceKey::new("m9", &[0]), "other message"), None);
        assert_eq!(state.lookups(), 2);
        assert!(state.has_selection());
    }

    #[test]
    fn clearing_says_whether_there_was_a_selection() {
        let state = shared();
        assert!(!state.borrow_mut().clear());
        state.borrow_mut().selection = Some(Selection {
            anchor: SelectionPoint { piece: PieceKey::new("m", &[0]), offset: 0 },
            head: SelectionPoint { piece: PieceKey::new("m", &[0]), offset: 0 },
        });
        assert!(!state.borrow().has_selection(), "a press that did not move selects nothing");
        assert!(state.borrow_mut().clear());
        assert!(state.borrow().selection().is_none());
    }
}
