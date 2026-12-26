//! The selection model of the chat: where a selection starts and ends, which text it covers, and how it is copied. A message is
//! split into pieces (a paragraph, a list item, a table cell, a code block), each with a key that sorts in reading order. No GUI
//! code, so a test can drive it. The Mac's `ChatTextView` and `MarkdownText.plainText` are the reference.

use std::ops::Range;
use std::sync::Arc;

use unicode_segmentation::UnicodeSegmentation;

/// One piece of text in a message. The path is in document order, compared one number after the other: the block, then the list
/// item, or the table row (the header is row 0) and column, or the path inside a quote. A block that streams in later does not
/// change the path of the blocks before it.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct PieceKey {
    pub message: Arc<str>,
    pub path: Vec<u32>,
}

impl PieceKey {
    pub fn new(message: impl Into<Arc<str>>, path: &[u32]) -> Self {
        Self { message: message.into(), path: path.to_vec() }
    }
}

/// A place in a piece: a byte offset on a character boundary.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct SelectionPoint {
    pub piece: PieceKey,
    pub offset: usize,
}

/// What the person dragged: where the press began and where the pointer is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Selection {
    pub anchor: SelectionPoint,
    pub head: SelectionPoint,
}

impl Selection {
    /// The start and the end, whichever way the person dragged.
    pub fn ordered(&self) -> (&SelectionPoint, &SelectionPoint) {
        if self.anchor <= self.head {
            (&self.anchor, &self.head)
        } else {
            (&self.head, &self.anchor)
        }
    }

    pub fn is_collapsed(&self) -> bool {
        self.anchor == self.head
    }

    /// The message the selection is in.
    pub fn message(&self) -> &str {
        &self.anchor.piece.message
    }
}

/// How a piece is written when it is copied.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PieceKind {
    Text,
    /// An item of a list. A copy that takes the item from its start begins with `indent` and `marker`, such as `- ` or `2. `.
    ListItem { indent: u8, marker: String },
    /// A cell of a table. Cells of one row are joined with a tab.
    Cell { row: u32, column: u32 },
    /// A code block. A triple click selects a line.
    Code,
}

/// The plain text of a piece, for copying and for the word and line ranges.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PieceText {
    pub key: PieceKey,
    pub text: String,
    pub kind: PieceKind,
}

/// The nearest character boundary at or before `offset`, and never past the end.
pub fn clamp(text: &str, offset: usize) -> usize {
    let mut at = offset.min(text.len());
    while !text.is_char_boundary(at) {
        at -= 1;
    }
    at
}

/// The word at `offset`, as the text's word boundaries (Unicode UAX 29) cut it. At the end of the text it is the last word.
/// A run of spaces or punctuation is a word of its own, as a double click on it selects it on the Mac.
pub fn word_range(text: &str, offset: usize) -> Range<usize> {
    if text.is_empty() {
        return 0..0;
    }
    let offset = clamp(text, offset);
    let mut last = 0..0;
    for (start, word) in text.split_word_bound_indices() {
        last = start..start + word.len();
        if offset < last.end {
            return last;
        }
    }
    last
}

/// The line of `text` at `offset`, without its line break.
pub fn line_range(text: &str, offset: usize) -> Range<usize> {
    let offset = clamp(text, offset);
    let start = text[..offset].rfind('\n').map_or(0, |n| n + 1);
    let end = text[offset..].find('\n').map_or(text.len(), |n| offset + n);
    start..end
}

/// What a double click (2) or a triple click (3 or more) selects: a word, then a line of a code block or the whole piece.
pub fn click_range(kind: &PieceKind, text: &str, offset: usize, clicks: usize) -> Range<usize> {
    match (clicks, kind) {
        (0 | 1, _) => clamp(text, offset)..clamp(text, offset),
        (2, _) => word_range(text, offset),
        (_, PieceKind::Code) => line_range(text, offset),
        _ => 0..text.len(),
    }
}

/// After a double or triple click the drag grows the selection by whole words or lines: the result is `origin`, taken together
/// with the unit under the pointer (`target`), as an anchor and a head.
pub fn grow(origin: &Range<usize>, target: &Range<usize>) -> (usize, usize) {
    if target.start < origin.start {
        (origin.end, target.start)
    } else if target.end > origin.end {
        (origin.start, target.end)
    } else {
        (origin.start, origin.end)
    }
}

/// A shift click: the selection from its anchor to `point`. Without a selection the click is the anchor.
pub fn extend(selection: Option<&Selection>, point: SelectionPoint) -> Selection {
    match selection {
        Some(selection) if selection.anchor.piece.message == point.piece.message => {
            Selection { anchor: selection.anchor.clone(), head: point }
        }
        _ => Selection { anchor: point.clone(), head: point },
    }
}

/// The selected range of one piece, or none when the selection does not reach it or covers nothing of it. A point past the end of
/// the text, which a message that changed can leave, counts as the end.
pub fn range_in(selection: &Selection, key: &PieceKey, text: &str) -> Option<Range<usize>> {
    let (start, end) = selection.ordered();
    if *key < start.piece || *key > end.piece {
        return None;
    }
    let from = if *key == start.piece { clamp(text, start.offset) } else { 0 };
    let to = if *key == end.piece { clamp(text, end.offset) } else { text.len() };
    (from < to).then_some(from..to)
}

/// The selection that covers the whole of a message: from the start of its first piece to the end of its last. `pieces` are in
/// reading order.
pub fn select_all(pieces: &[PieceText]) -> Option<Selection> {
    let (first, last) = (pieces.first()?, pieces.last()?);
    Some(Selection {
        anchor: SelectionPoint { piece: first.key.clone(), offset: 0 },
        head: SelectionPoint { piece: last.key.clone(), offset: last.text.len() },
    })
}

/// An empty table cell between the two ends of the selection. It has no characters, but its tab keeps later cells in their column.
fn empty_cell_in(selection: &Selection, piece: &PieceText) -> Option<Range<usize>> {
    let (start, end) = selection.ordered();
    (piece.text.is_empty() && matches!(piece.kind, PieceKind::Cell { .. }) && piece.key > start.piece && piece.key < end.piece).then_some(0..0)
}

/// The selected text as plain text: the characters between the two ends, with a line break between pieces, a tab between the cells
/// of a row, and the marker of each list item that is taken from its start. `pieces` are the pieces of the message in reading order.
pub fn copy_text(pieces: &[PieceText], selection: &Selection) -> String {
    let mut out = String::new();
    let mut before: Option<&PieceKind> = None;
    for piece in pieces {
        let Some(range) = range_in(selection, &piece.key, &piece.text).or_else(|| empty_cell_in(selection, piece)) else { continue };
        if let Some(previous) = before {
            let same_row = matches!((previous, &piece.kind), (PieceKind::Cell { row: a, .. }, PieceKind::Cell { row: b, .. }) if a == b);
            out.push(if same_row { '\t' } else { '\n' });
        }
        if let (PieceKind::ListItem { indent, marker }, 0) = (&piece.kind, range.start) {
            out.push_str(&"  ".repeat(usize::from(*indent)));
            out.push_str(marker);
        }
        out.push_str(&piece.text[range]);
        before = Some(&piece.kind);
    }
    out
}

/// The place of the "Ask about this" button, as its centre in the transcript's own coordinates: 70 right of and 24 below the end
/// of the selection, kept 80 from the left and right edges and 20 from the top and bottom, as the Mac does. `end` and `origin` are
/// window coordinates, `size` is the transcript's width and height.
pub fn ask_button_centre(end: (f32, f32), origin: (f32, f32), size: (f32, f32)) -> (f32, f32) {
    let clamp = |v: f32, margin: f32, extent: f32| v.max(margin).min((extent - margin).max(margin));
    (clamp(end.0 - origin.0 + 70.0, 80.0, size.0), clamp(end.1 - origin.1 + 24.0, 20.0, size.1))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key(path: &[u32]) -> PieceKey {
        PieceKey::new("m", path)
    }

    fn piece(path: &[u32], text: &str, kind: PieceKind) -> PieceText {
        PieceText { key: key(path), text: text.into(), kind }
    }

    fn at(path: &[u32], offset: usize) -> SelectionPoint {
        SelectionPoint { piece: key(path), offset }
    }

    /// The reply of the S1 scenario: two paragraphs, a list, a quote, a table and a code block.
    fn reply() -> Vec<PieceText> {
        let item = |ix: u32, text: &str| piece(&[2, ix], text, PieceKind::ListItem { indent: 0, marker: "- ".into() });
        let cell = |row: u32, column: u32, text: &str| piece(&[4, row, column], text, PieceKind::Cell { row, column });
        vec![
            piece(&[0], "First paragraph with bold text and docs.", PieceKind::Text),
            piece(&[1], "Second paragraph.", PieceKind::Text),
            item(0, "one"),
            item(1, "two"),
            piece(&[3, 0], "A quoted line", PieceKind::Text),
            cell(0, 0, "Name"),
            cell(0, 1, "Size"),
            cell(1, 0, "a"),
            cell(1, 1, "1"),
            piece(&[5], "fn main() {\n    run();\n}", PieceKind::Code),
        ]
    }

    #[test]
    fn an_empty_table_cell_in_a_selection_keeps_its_tab() {
        let cell = |column: u32, text: &str| piece(&[0, 0, column], text, PieceKind::Cell { row: 0, column });
        let pieces = vec![cell(0, "a"), cell(1, ""), cell(2, "c")];
        let selection = Selection { anchor: at(&[0, 0, 0], 0), head: at(&[0, 0, 2], 1) };
        assert_eq!(copy_text(&pieces, &selection), "a\t\tc");
    }

    #[test]
    fn a_drag_from_a_paragraph_to_a_code_block_copies_plain_text_between_the_two_ends() {
        let pieces = reply();
        let selection = Selection { anchor: at(&[0], 6), head: at(&[5], 19) };
        assert_eq!(
            copy_text(&pieces, &selection),
            "paragraph with bold text and docs.\nSecond paragraph.\n- one\n- two\nA quoted line\nName\tSize\na\t1\nfn main() {\n    run"
        );
    }

    #[test]
    fn the_same_drag_backwards_copies_the_same_text() {
        let pieces = reply();
        let forward = Selection { anchor: at(&[0], 6), head: at(&[5], 19) };
        let backward = Selection { anchor: at(&[5], 19), head: at(&[0], 6) };
        assert_eq!(copy_text(&pieces, &forward), copy_text(&pieces, &backward));
    }

    #[test]
    fn a_list_item_gets_its_marker_only_when_it_is_taken_from_its_start() {
        let pieces = reply();
        let from_the_middle = Selection { anchor: at(&[2, 0], 1), head: at(&[2, 1], 3) };
        assert_eq!(copy_text(&pieces, &from_the_middle), "ne\n- two");
        let nested = vec![piece(&[0, 0], "deep", PieceKind::ListItem { indent: 2, marker: "3. ".into() })];
        assert_eq!(copy_text(&nested, &Selection { anchor: at(&[0, 0], 0), head: at(&[0, 0], 4) }), "    3. deep");
    }

    #[test]
    fn a_table_copies_its_cells_in_rows_with_tabs_whatever_order_they_were_drawn_in() {
        let pieces = reply();
        let all = Selection { anchor: at(&[4, 0, 0], 0), head: at(&[4, 1, 1], 1) };
        assert_eq!(copy_text(&pieces, &all), "Name\tSize\na\t1");
        // Row-major order: the second cell of the header comes before the first cell of the next row.
        assert!(key(&[4, 0, 1]) < key(&[4, 1, 0]));
    }

    #[test]
    fn a_block_that_streams_in_later_does_not_change_the_keys_before_it() {
        let before = reply();
        let mut after = reply();
        after.push(piece(&[6], "added later", PieceKind::Text));
        let selection = Selection { anchor: at(&[1], 0), head: at(&[2, 1], 3) };
        assert_eq!(copy_text(&before, &selection), copy_text(&after, &selection));
    }

    #[test]
    fn a_quote_inside_a_list_sorts_after_the_item_before_it() {
        assert!(key(&[2, 0]) < key(&[2, 1, 0]));
        assert!(key(&[2, 1, 0]) < key(&[2, 2]));
        assert!(key(&[3]) < key(&[3, 0]));
    }

    #[test]
    fn a_double_click_selects_the_word_and_nothing_else() {
        let text = "Hello, wörld again";
        assert_eq!(&text[word_range(text, 2)], "Hello");
        assert_eq!(&text[word_range(text, 8)], "wörld");
        // Both ends of the word belong to it, and the offset inside the multi-byte letter does not panic.
        assert_eq!(&text[word_range(text, 7)], "wörld");
        assert_eq!(&text[word_range(text, 9)], "wörld");
        assert_eq!(&text[word_range(text, text.len())], "again");
        assert_eq!(word_range("", 3), 0..0);
        assert_eq!(&text[word_range(text, 5)], ",");
    }

    #[test]
    fn a_triple_click_selects_a_line_of_a_code_block_and_the_whole_of_any_other_piece() {
        let code = "let a = 1;\nlet b = 2;\n\nend";
        assert_eq!(&code[click_range(&PieceKind::Code, code, 14, 3)], "let b = 2;");
        assert_eq!(&code[click_range(&PieceKind::Code, code, 22, 3)], "");
        assert_eq!(&code[click_range(&PieceKind::Code, code, 24, 3)], "end");
        assert_eq!(click_range(&PieceKind::Text, "one two", 2, 3), 0..7);
        assert_eq!(click_range(&PieceKind::Cell { row: 0, column: 0 }, "cell", 1, 4), 0..4);
        assert_eq!(click_range(&PieceKind::Text, "one two", 5, 2), 4..7);
        assert_eq!(click_range(&PieceKind::Text, "one two", 5, 1), 5..5);
    }

    #[test]
    fn dragging_after_a_double_click_grows_by_whole_words() {
        // The origin is the word at 4..7. A target before it keeps the end as the anchor, one after it keeps the start.
        assert_eq!(grow(&(4..7), &(0..3)), (7, 0));
        assert_eq!(grow(&(4..7), &(8..12)), (4, 12));
        assert_eq!(grow(&(4..7), &(5..6)), (4, 7));
    }

    #[test]
    fn a_shift_click_extends_from_the_anchor_and_keeps_it_when_the_click_is_before_it() {
        let first = Selection { anchor: at(&[0], 4), head: at(&[0], 8) };
        let extended = extend(Some(&first), at(&[1], 2));
        assert_eq!((extended.anchor.clone(), extended.head.clone()), (at(&[0], 4), at(&[1], 2)));
        let back = extend(Some(&extended), at(&[0], 1));
        assert_eq!((back.anchor.clone(), back.head.clone()), (at(&[0], 4), at(&[0], 1)));
        let none = extend(None, at(&[0], 3));
        assert!(none.is_collapsed());
        // Another message starts a new selection.
        let other = extend(Some(&first), SelectionPoint { piece: PieceKey::new("x", &[0]), offset: 2 });
        assert!(other.is_collapsed());
    }

    #[test]
    fn a_point_that_no_longer_exists_is_clamped_to_the_end_without_panicking() {
        assert_eq!(clamp("héllo", 2), 1);
        assert_eq!(clamp("héllo", 99), 6);
        assert_eq!(clamp("", 5), 0);
        // The text of the piece got shorter after the selection was made.
        let selection = Selection { anchor: at(&[0], 2), head: at(&[0], 40) };
        assert_eq!(range_in(&selection, &key(&[0]), "short text"), Some(2..10));
        assert_eq!(range_in(&selection, &key(&[0]), "ab"), None);
        let pieces = vec![piece(&[0], "short", PieceKind::Text)];
        assert_eq!(copy_text(&pieces, &selection), "ort");
    }

    #[test]
    fn a_piece_outside_the_selection_has_no_range() {
        let selection = Selection { anchor: at(&[1], 0), head: at(&[2, 0], 2) };
        assert_eq!(range_in(&selection, &key(&[0]), "before"), None);
        assert_eq!(range_in(&selection, &key(&[1]), "whole"), Some(0..5));
        assert_eq!(range_in(&selection, &key(&[3]), "after"), None);
    }

    #[test]
    fn select_all_covers_the_first_piece_to_the_last() {
        let pieces = reply();
        let all = select_all(&pieces).unwrap();
        let text = copy_text(&pieces, &all);
        assert!(text.starts_with("First paragraph") && text.ends_with("run();\n}"));
        assert!(select_all(&[]).is_none());
    }

    #[test]
    fn the_ask_button_sits_70_right_and_24_below_the_end_and_stays_inside_the_transcript() {
        assert_eq!(ask_button_centre((300.0, 200.0), (0.0, 50.0), (800.0, 600.0)), (370.0, 174.0));
        // Near the right edge it stops 80 from it, near the top 20 from it.
        assert_eq!(ask_button_centre((790.0, 60.0), (0.0, 50.0), (800.0, 600.0)), (720.0, 34.0));
        assert_eq!(ask_button_centre((10.0, -100.0), (0.0, 50.0), (800.0, 600.0)), (80.0, 20.0));
        assert_eq!(ask_button_centre((300.0, 900.0), (0.0, 50.0), (800.0, 600.0)).1, 580.0);
        // A transcript narrower than the margins does not make the bounds cross.
        assert_eq!(ask_button_centre((10.0, 10.0), (0.0, 0.0), (100.0, 30.0)), (80.0, 20.0));
    }
}
