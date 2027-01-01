//! Headless tests of selecting, copying and quoting in the chat: they press, drag and type on a window of the test platform and
//! read the clipboard and the commands the app sends.

use std::cell::RefCell;
use std::rc::Rc;
use std::sync::mpsc::{channel, Receiver};

use gpui::{point, px, size, Modifiers, MouseButton, MouseDownEvent, MouseUpEvent, Point, TestAppContext, VisualTestContext, WindowHandle};
use ironpet_shell_core::text_selection::PieceKey;

use super::*;
use crate::backend::Command;

const COPY: &str = if cfg!(target_os = "macos") { "cmd-c" } else { "ctrl-c" };
const ALL: &str = if cfg!(target_os = "macos") { "cmd-a" } else { "ctrl-a" };

/// The reply of the first scenario: two paragraphs, a list, a quote, a table and a code block.
const REPLY: &str = "First paragraph with **bold** and a [docs](https://example.com) link.\n\nSecond paragraph here.\n\n- one\n- two\n\n> a quoted line\n\n| Name | Size |\n|---|---|\n| a | 1 |\n\n```rust\nfn main() {\n    run();\n}\n```";

struct Rig {
    window: WindowHandle<ChatView>,
    vcx: VisualTestContext,
    state: Entity<AppState>,
    outbox: Receiver<Command>,
}

impl Rig {
    fn new(cx: &mut TestAppContext, items: &[serde_json::Value]) -> Rig {
        cx.update(|cx| {
            crate::text_input::bind_keys(cx);
            bind_keys(cx);
        });
        let (commands, outbox) = channel();
        let state = cx.new(|_| AppState::new(commands));
        let mut rig = {
            let window = cx.add_window(|window, cx| ChatView::new(state.clone(), window, cx));
            Rig { window, vcx: VisualTestContext::from_window(window.into(), cx), state, outbox }
        };
        ui::set_content_width(800.0);
        rig.vcx.simulate_resize(size(px(800.0), px(900.0)));
        rig.show(items);
        rig
    }

    /// Replaces the items of the chat and draws.
    fn show(&mut self, items: &[serde_json::Value]) {
        let snapshot = serde_json::from_value(serde_json::json!({ "items": items })).unwrap();
        self.state.update(&mut self.vcx, |state, cx| {
            let key = state.pets.selected_key();
            state.pets.apply_snapshot(&key, snapshot);
            cx.notify();
        });
        self.draw();
    }

    fn draw(&mut self) {
        self.window.update(&mut self.vcx, |_, _, cx| cx.notify()).unwrap();
        self.vcx.run_until_parked();
    }

    fn view<T>(&mut self, f: impl FnOnce(&mut ChatView, &mut Window, &mut Context<ChatView>) -> T) -> T {
        self.window.update(&mut self.vcx, |view, window, cx| f(view, window, cx)).unwrap()
    }

    /// A window point inside the character at `offset` of the piece.
    fn at(&mut self, message: &str, path: &[u32], offset: usize) -> Point<Pixels> {
        let key = PieceKey::new(message, path);
        self.view(|view, _, _| view.select.borrow().point_at(&key, offset)).unwrap_or_else(|| panic!("piece {message} {path:?} is on screen"))
    }

    fn text_of(&mut self, message: &str, path: &[u32]) -> String {
        let key = PieceKey::new(message, path);
        self.view(|view, _, _| view.select.borrow().pieces_of(message).into_iter().find(|p| p.key == key).map(|p| p.text)).unwrap_or_default()
    }

    /// Presses at `from`, moves to `to` in a few steps and releases.
    fn drag(&mut self, from: Point<Pixels>, to: Point<Pixels>) {
        self.vcx.simulate_mouse_down(from, MouseButton::Left, Modifiers::none());
        for step in 1..=4 {
            let t = step as f32 / 4.0;
            let at = point(from.x + (to.x - from.x) * t, from.y + (to.y - from.y) * t);
            self.vcx.simulate_mouse_move(at, MouseButton::Left, Modifiers::none());
        }
        self.vcx.simulate_mouse_up(to, MouseButton::Left, Modifiers::none());
        self.vcx.run_until_parked();
    }

    fn click(&mut self, at: Point<Pixels>, count: usize, modifiers: Modifiers) {
        self.vcx.simulate_event(MouseDownEvent { position: at, modifiers, button: MouseButton::Left, click_count: count, first_mouse: false });
        self.vcx.simulate_event(MouseUpEvent { position: at, modifiers, button: MouseButton::Left, click_count: count });
    }

    fn clipboard(&mut self) -> Option<String> {
        self.vcx.read_from_clipboard().and_then(|item| item.text())
    }

    fn selected(&mut self) -> Option<String> {
        self.view(|view, _, _| view.select.borrow().selected_text().map(|(_, text)| text))
    }
}

fn message(id: &str, kind: &str, order: i64, text: &str) -> serde_json::Value {
    serde_json::json!({ "id": id, "kind": kind, "order": order, "text": text })
}

#[gpui::test]
fn a_drag_from_a_paragraph_to_a_code_block_copies_plain_text(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[message("a1", "assistant", 1, REPLY)]);
    let code = rig.text_of("a1", &[5]);
    assert_eq!(code, "fn main() {\n    run();\n}");
    let (from, to) = (rig.at("a1", &[0], 6), rig.at("a1", &[5], 19));
    rig.drag(from, to);
    assert_eq!(
        rig.selected().unwrap(),
        "paragraph with bold and a docs link.\nSecond paragraph here.\n- one\n- two\na quoted line\nName\tSize\na\t1\nfn main() {\n    run"
    );
    rig.vcx.simulate_keystrokes(COPY);
    assert_eq!(rig.clipboard().unwrap(), rig.selected().unwrap());
    // Select all covers the whole message and copies it, with no markdown marks.
    rig.vcx.simulate_keystrokes(ALL);
    rig.vcx.simulate_keystrokes(COPY);
    let all = rig.clipboard().unwrap();
    assert!(all.starts_with("First paragraph with bold and a docs link.\n") && all.ends_with("run();\n}"), "{all:?}");
    assert!(!all.contains("**") && !all.contains('`') && !all.contains("> ") && !all.contains("example.com"), "{all:?}");
}

#[gpui::test]
fn a_drag_selects_text_in_a_user_message_and_in_a_reply(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[message("u1", "user", 1, "tell me about selection"), message("a1", "assistant", 2, "Sure, here is how it works.")]);
    let (from, to) = (rig.at("u1", &[0], 8), rig.at("u1", &[0], 13));
    rig.drag(from, to);
    assert_eq!(rig.selected().unwrap(), "about");
    let (from, to) = (rig.at("a1", &[0], 6), rig.at("a1", &[0], 10));
    rig.drag(from, to);
    assert_eq!(rig.selected().unwrap(), "here");
    // The first selection is gone: one selection at a time.
    rig.vcx.simulate_keystrokes(COPY);
    assert_eq!(rig.clipboard().unwrap(), "here");
}

#[gpui::test]
fn a_double_click_selects_a_word_a_triple_click_its_unit_and_a_shift_click_extends(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[message("a1", "assistant", 1, REPLY)]);
    // The word.
    let word = rig.at("a1", &[1], 9);
    rig.click(word, 2, Modifiers::none());
    assert_eq!(rig.selected().unwrap(), "paragraph");
    // The paragraph, the list item, the table cell and the code line.
    let at = rig.at("a1", &[1], 4);
    rig.click(at, 3, Modifiers::none());
    assert_eq!(rig.selected().unwrap(), "Second paragraph here.");
    let at = rig.at("a1", &[2, 1], 1);
    rig.click(at, 3, Modifiers::none());
    assert_eq!(rig.selected().unwrap(), "- two", "an item taken from its start keeps its marker");
    let at = rig.at("a1", &[4, 1, 0], 0);
    rig.click(at, 3, Modifiers::none());
    assert_eq!(rig.selected().unwrap(), "a");
    let at = rig.at("a1", &[5], 16);
    rig.click(at, 3, Modifiers::none());
    assert_eq!(rig.selected().unwrap(), "    run();");
    // A shift click after a selection extends it from its anchor.
    let first = rig.at("a1", &[1], 0);
    let to = rig.at("a1", &[1], 6);
    rig.drag(first, to);
    assert_eq!(rig.selected().unwrap(), "Second");
    let to = rig.at("a1", &[2, 0], 2);
    rig.click(to, 1, Modifiers { shift: true, ..Modifiers::none() });
    assert_eq!(rig.selected().unwrap(), "Second paragraph here.\n- on");
    // Dragging after a double click grows by whole words.
    let word = rig.at("a1", &[1], 9);
    rig.vcx.simulate_event(MouseDownEvent { position: word, modifiers: Modifiers::none(), button: MouseButton::Left, click_count: 2, first_mouse: false });
    let later = rig.at("a1", &[1], 18);
    rig.vcx.simulate_mouse_move(later, MouseButton::Left, Modifiers::none());
    rig.vcx.simulate_mouse_up(later, MouseButton::Left, Modifiers::none());
    assert_eq!(rig.selected().unwrap(), "paragraph here");
}

#[gpui::test]
fn a_click_on_a_link_opens_it_and_a_drag_from_it_selects_text_and_opens_nothing(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[message("a1", "assistant", 1, REPLY)]);
    let opened = Rc::new(RefCell::new(Vec::<String>::new()));
    let seen = opened.clone();
    rig.view(|view, _, _| view.select.borrow_mut().opener = Rc::new(move |url| seen.borrow_mut().push(url.to_string())));
    let text = rig.text_of("a1", &[0]);
    let docs = text.find("docs").unwrap();
    let on_link = rig.at("a1", &[0], docs + 1);
    rig.click(on_link, 1, Modifiers::none());
    assert_eq!(*opened.borrow(), ["https://example.com"]);
    assert!(rig.selected().is_none(), "a click selects nothing");
    // A drag that starts on the link selects and does not open.
    let end = rig.at("a1", &[0], docs + 4 + 3);
    rig.drag(on_link, end);
    assert_eq!(opened.borrow().len(), 1, "no second open");
    assert_eq!(rig.selected().unwrap(), "ocs li");
    // A press on a link and a release on another place is no click either.
    let away = rig.at("a1", &[1], 3);
    let inside = rig.at("a1", &[0], docs + 2);
    rig.drag(inside, away);
    assert_eq!(opened.borrow().len(), 1);
}

#[gpui::test]
fn a_click_on_a_file_link_asks_the_app_to_open_that_server_path(cx: &mut TestAppContext) {
    let reply = "Open [the notes](/Users/x/notes.md) or the [docs](https://example.com).";
    let mut rig = Rig::new(cx, &[message("a1", "assistant", 1, reply)]);
    let opened = Rc::new(RefCell::new(Vec::<String>::new()));
    let seen = opened.clone();
    rig.view(|view, _, _| view.select.borrow_mut().opener = Rc::new(move |url| seen.borrow_mut().push(url.to_string())));
    let text = rig.text_of("a1", &[0]);
    let at = rig.at("a1", &[0], text.find("notes").unwrap() + 1);
    rig.click(at, 1, Modifiers::none());
    assert_eq!(rig.state.read_with(&rig.vcx, |s, _| s.opened_server_paths.clone()), [("/Users/x/notes.md".to_string(), false)]);
    assert!(opened.borrow().is_empty(), "a server path is not a web address");
    let at = rig.at("a1", &[0], text.find("docs").unwrap() + 1);
    rig.click(at, 1, Modifiers::none());
    assert_eq!(*opened.borrow(), ["https://example.com"]);
    assert_eq!(rig.state.read_with(&rig.vcx, |s, _| s.opened_server_paths.len()), 1);
}

#[gpui::test]
fn a_reply_with_pictures_of_server_files_draws_each_state_and_keeps_its_text(cx: &mut TestAppContext) {
    let reply = "Before.\n\n![glass](/Users/x/glass.png)\n\n![key](/Users/x/.ssh/id_rsa)\n\nAfter.";
    let mut rig = Rig::new(cx, &[message("a1", "assistant", 1, reply)]);
    rig.view(|view, _, _| {
        view.preview_server_images_for_test("/Users/x/glass.png", Some(image::RgbaImage::new(40, 30)));
        view.preview_server_images_for_test("/Users/x/.ssh/id_rsa", None);
    });
    rig.draw();
    assert_eq!(rig.text_of("a1", &[0]), "Before.");
    assert_eq!(rig.text_of("a1", &[3]), "After.");
}

#[gpui::test]
fn the_selection_stays_on_the_same_characters_while_the_chat_grows_and_scrolls(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[message("u1", "user", 1, "hello there"), message("a1", "assistant", 2, "Alpha beta gamma.\n\nSecond block.")]);
    let (from, to) = (rig.at("a1", &[0], 6), rig.at("a1", &[0], 16));
    rig.drag(from, to);
    assert_eq!(rig.selected().unwrap(), "beta gamma");
    // A new reply streams in, and the selected message itself grows with a block after it.
    rig.show(&[
        message("u1", "user", 1, "hello there"),
        message("a1", "assistant", 2, "Alpha beta gamma.\n\nSecond block.\n\nThird block.\n\nFourth."),
        message("u2", "user", 3, "next"),
        message("a2", "assistant", 4, &"filler line\n\n".repeat(60)),
    ]);
    assert_eq!(rig.selected().unwrap(), "beta gamma");
    // The chat scrolls.
    let scroll = rig.view(|view, _, _| view.scroll.clone());
    scroll.set_offset(point(px(0.0), px(-200.0)));
    rig.draw();
    assert_eq!(rig.selected().unwrap(), "beta gamma");
    // The message's text changes so that the end of the selection no longer exists. It is clamped to the end.
    rig.show(&[message("u1", "user", 1, "hello there"), message("a1", "assistant", 2, "Alpha beta")]);
    assert_eq!(rig.selected().unwrap(), "beta");
    rig.vcx.simulate_keystrokes(COPY);
    assert_eq!(rig.clipboard().unwrap(), "beta");
    // A message that is gone leaves a selection with nothing to copy and no panic.
    rig.show(&[message("u1", "user", 1, "hello there")]);
    assert_eq!(rig.selected().unwrap_or_default(), "");
}

#[gpui::test]
fn a_press_elsewhere_clears_the_selection_and_a_typed_letter_goes_to_the_composer(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[message("a1", "assistant", 1, "Alpha beta gamma.")]);
    let select = |rig: &mut Rig| {
        let (from, to) = (rig.at("a1", &[0], 0), rig.at("a1", &[0], 5));
        rig.drag(from, to);
        assert_eq!(rig.selected().unwrap(), "Alpha");
    };
    // The blank transcript, the header and the composer each clear it.
    for (name, at) in [("blank transcript", point(px(790.0), px(300.0))), ("header", point(px(300.0), px(20.0))), ("composer", point(px(300.0), px(870.0)))] {
        select(&mut rig);
        rig.click(at, 1, Modifiers::none());
        assert!(rig.selected().is_none(), "a press on the {name} clears the selection");
    }
    // The transcript has the keyboard after a press in the text. A letter goes to the composer, which takes the keyboard.
    select(&mut rig);
    assert!(rig.view(|view, window, _| view.transcript_focus.is_focused(window)));
    rig.vcx.simulate_input("x");
    assert!(rig.selected().is_none());
    let typed = rig.view(|view, window, cx| (view.input.read(cx).text().to_string(), view.input.read(cx).focus_handle(cx).is_focused(window)));
    assert_eq!(typed, ("x".to_string(), true));
    // Escape clears the selection and does not stop the turn.
    select(&mut rig);
    rig.vcx.simulate_keystrokes("escape");
    assert!(rig.selected().is_none());
    // While the composer has the keyboard, its own select all and copy work on its text.
    rig.click(point(px(300.0), px(870.0)), 1, Modifiers::none());
    rig.vcx.simulate_keystrokes(ALL);
    rig.vcx.simulate_keystrokes(COPY);
    assert_eq!(rig.clipboard().unwrap(), "x");
}

#[gpui::test]
fn the_row_menu_replies_asks_and_copies_for_user_and_reply_rows_only(cx: &mut TestAppContext) {
    let mut rig = Rig::new(
        cx,
        &[
            message("u1", "user", 1, "please **explain**"),
            message("a1", "assistant", 2, "Some **raw** answer text."),
            serde_json::json!({ "id": "t1", "kind": "tool", "order": 3, "text": "Ran `ls`", "ok": true }),
            message("e1", "error", 4, "it failed"),
        ],
    );
    let right_click = |rig: &mut Rig, at: Point<Pixels>| {
        rig.vcx.simulate_mouse_down(at, MouseButton::Right, Modifiers::none());
        rig.vcx.simulate_mouse_up(at, MouseButton::Right, Modifiers::none());
    };
    let open = |rig: &mut Rig| rig.view(|view, _, _| view.menu.is_some());
    // A tool step and an error row have no menu.
    let scroll = rig.view(|view, _, _| view.scroll.clone());
    for row in [2, 3] {
        let at = scroll.bounds_for_item(row).unwrap().center();
        right_click(&mut rig, at);
        assert!(!open(&mut rig), "row {row} has no menu");
    }
    // A reply row has one, with Reply, Ask about selection and Copy at the pointer.
    let on_reply = rig.at("a1", &[0], 3);
    right_click(&mut rig, on_reply);
    assert!(open(&mut rig));
    rig.draw();
    for item in ["menu-reply", "menu-ask", "menu-copy"] {
        assert!(rig.vcx.debug_bounds(item).is_some(), "{item} is in the menu");
    }
    let top_left = rig.vcx.debug_bounds("menu-reply").unwrap().origin;
    assert!((top_left.x - on_reply.x).abs() < px(12.0) && (top_left.y - on_reply.y).abs() < px(40.0), "{top_left:?} near {on_reply:?}");
    // Copy with no selection copies the message as the host sent it, markdown included.
    let copy = rig.vcx.debug_bounds("menu-copy").unwrap().center();
    rig.click(copy, 1, Modifiers::none());
    assert_eq!(rig.clipboard().unwrap(), "Some **raw** answer text.");
    assert!(!open(&mut rig), "choosing an item closes the menu");
    // With a selection in that message, Copy copies it.
    let (from, to) = (rig.at("a1", &[0], 5), rig.at("a1", &[0], 8));
    rig.drag(from, to);
    right_click(&mut rig, on_reply);
    rig.draw();
    let copy = rig.vcx.debug_bounds("menu-copy").unwrap().center();
    rig.click(copy, 1, Modifiers::none());
    assert_eq!(rig.clipboard().unwrap(), "raw");
    // Reply quotes the whole message, Ask about selection the selection.
    let on_user = rig.at("u1", &[0], 2);
    right_click(&mut rig, on_user);
    rig.draw();
    let ask = rig.vcx.debug_bounds("menu-ask").unwrap().center();
    rig.click(ask, 1, Modifiers::none());
    let quote = rig.view(|view, _, _| view.reply.clone()).unwrap();
    assert_eq!((quote.item_id.as_str(), quote.sender.as_str(), quote.text.as_str(), quote.selection), ("u1", "You", "please **explain**", None));
    right_click(&mut rig, on_reply);
    rig.draw();
    let reply = rig.vcx.debug_bounds("menu-reply").unwrap().center();
    rig.click(reply, 1, Modifiers::none());
    let quote = rig.view(|view, _, _| view.reply.clone()).unwrap();
    assert_eq!((quote.item_id.as_str(), quote.text.as_str()), ("a1", "Some **raw** answer text."));
    // A press outside the menu closes it, and so does Escape.
    right_click(&mut rig, on_reply);
    rig.draw();
    assert!(open(&mut rig));
    rig.click(point(px(790.0), px(300.0)), 1, Modifiers::none());
    assert!(!open(&mut rig));
    right_click(&mut rig, on_reply);
    rig.draw();
    rig.vcx.simulate_keystrokes("escape");
    assert!(!open(&mut rig));
    // With nothing to close or clear, Escape still stops the turn, whether the transcript or the composer has the keyboard.
    while rig.outbox.try_recv().is_ok() {}
    rig.vcx.simulate_keystrokes("escape");
    assert!(matches!(rig.outbox.try_recv(), Ok(Command::Stop { .. })), "Escape in the transcript stops the turn");
    rig.click(point(px(300.0), px(870.0)), 1, Modifiers::none());
    rig.vcx.simulate_keystrokes("escape");
    assert!(matches!(rig.outbox.try_recv(), Ok(Command::Stop { .. })), "Escape in the composer stops the turn");
}

#[gpui::test]
fn a_code_blocks_copy_button_writes_the_code_and_reads_copied_for_one_and_a_half_seconds(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[message("a1", "assistant", 1, REPLY)]);
    let copied = |rig: &mut Rig| rig.view(|view, _, _| view.copied.clone());
    assert!(copied(&mut rig).is_none());
    let button = rig.vcx.debug_bounds("code-copy").expect("the code block has a Copy button").center();
    rig.click(button, 1, Modifiers::none());
    assert_eq!(rig.clipboard().unwrap(), "fn main() {\n    run();\n}");
    assert!(copied(&mut rig).is_some());
    rig.vcx.executor().advance_clock(std::time::Duration::from_millis(1000));
    rig.vcx.run_until_parked();
    assert!(copied(&mut rig).is_some(), "still Copied after one second");
    rig.vcx.executor().advance_clock(std::time::Duration::from_millis(600));
    rig.vcx.run_until_parked();
    assert!(copied(&mut rig).is_none(), "Copy again after one and a half");
    // A second press restarts the label: the older timer does not end it early.
    rig.click(button, 1, Modifiers::none());
    rig.vcx.executor().advance_clock(std::time::Duration::from_millis(1000));
    rig.click(button, 1, Modifiers::none());
    rig.vcx.executor().advance_clock(std::time::Duration::from_millis(1000));
    rig.vcx.run_until_parked();
    assert!(copied(&mut rig).is_some());
    rig.vcx.executor().advance_clock(std::time::Duration::from_millis(600));
    rig.vcx.run_until_parked();
    assert!(copied(&mut rig).is_none());
}

#[gpui::test]
fn the_ask_button_shows_after_the_drag_near_its_end_and_a_click_quotes_the_selection(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[message("u1", "user", 1, "hello"), message("a1", "assistant", 2, "Alpha beta gamma delta epsilon.")]);
    rig.state.update(&mut rig.vcx, |state, _| state.chrome.pet_name = "Ghost".into());
    let shown = |rig: &mut Rig| rig.vcx.debug_bounds("ask-about-selection").is_some();
    assert!(!shown(&mut rig), "no selection, no button");
    let (from, to) = (rig.at("a1", &[0], 6), rig.at("a1", &[0], 16));
    // Held, the button is hidden. Released, it shows.
    rig.vcx.simulate_mouse_down(from, MouseButton::Left, Modifiers::none());
    rig.vcx.simulate_mouse_move(to, MouseButton::Left, Modifiers::none());
    rig.draw();
    assert!(!shown(&mut rig), "hidden while the mouse is pressed");
    rig.vcx.simulate_mouse_up(to, MouseButton::Left, Modifiers::none());
    rig.draw();
    assert!(shown(&mut rig));
    // 70 right of the end of the selection and 24 below it, and the button's own bounds take presses.
    let button = rig.vcx.debug_bounds("ask-about-selection").unwrap();
    let (end, view) = rig.view(|view, _, _| (view.select.borrow().end_position().unwrap(), view.scroll.bounds()));
    let (x, y) = ironpet_shell_core::text_selection::ask_button_centre((f32::from(end.x), f32::from(end.y)), (f32::from(view.left()), f32::from(view.top())), (f32::from(view.size.width), f32::from(view.size.height)));
    let centre = button.center();
    assert!((f32::from(centre.x - view.left()) - x).abs() < 1.0 && (f32::from(centre.y - view.top()) - y).abs() < 1.0, "{centre:?} for {x} {y}");
    assert_eq!(rig.view(|view, _, _| view.select.borrow().shields().len()), 1);
    rig.click(centre, 1, Modifiers::none());
    let quote = rig.view(|view, _, _| view.reply.clone()).unwrap();
    assert_eq!((quote.item_id.as_str(), quote.sender.as_str(), quote.text.as_str()), ("a1", "Ghost", "beta gamma"));
    assert_eq!(quote.selection.as_deref(), Some("beta gamma"));
    assert!(rig.selected().is_none(), "the selection is cleared");
    assert!(rig.view(|view, window, cx| view.input.read(cx).focus_handle(cx).is_focused(window)), "the composer has the keyboard");
    assert!(!shown(&mut rig));
}

#[gpui::test]
fn the_ask_button_hides_while_the_end_of_the_selection_is_scrolled_out_of_view(cx: &mut TestAppContext) {
    let mut items = vec![message("a1", "assistant", 1, "Alpha beta gamma delta.")];
    items.extend((2..40).map(|n| message(&format!("m{n}"), "assistant", n, "filler text of one line")));
    let mut rig = Rig::new(&mut *cx, &items);
    let scroll = rig.view(|view, _, _| view.scroll.clone());
    scroll.set_offset(point(px(0.0), px(0.0)));
    rig.draw();
    let (from, to) = (rig.at("a1", &[0], 0), rig.at("a1", &[0], 5));
    rig.drag(from, to);
    rig.draw();
    let shown = |rig: &mut Rig| rig.vcx.debug_bounds("ask-about-selection").is_some();
    assert!(shown(&mut rig), "at the top the end is in view");
    scroll.scroll_to_bottom();
    rig.draw();
    assert!(!shown(&mut rig), "scrolled away, the end is out of view");
    assert_eq!(rig.selected().unwrap(), "Alpha", "the selection itself stays");
}

#[gpui::test]
fn a_reply_sends_the_message_id_and_the_selected_text_and_the_quote_goes_away(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[message("a1", "assistant", 1, "Alpha beta gamma delta.")]);
    let sent = |rig: &mut Rig| {
        let mut sends = Vec::new();
        while let Ok(command) = rig.outbox.try_recv() {
            if let Command::Send { text, reply, .. } = command {
                sends.push((text, reply));
            }
        }
        sends
    };
    // A part of the message.
    let (from, to) = (rig.at("a1", &[0], 6), rig.at("a1", &[0], 10));
    rig.drag(from, to);
    let ask = rig.vcx.debug_bounds("ask-about-selection").unwrap().center();
    rig.click(ask, 1, Modifiers::none());
    rig.vcx.simulate_input("why");
    rig.vcx.simulate_keystrokes("enter");
    assert_eq!(sent(&mut rig), [("why".to_string(), Some(ReplyTo { item_id: "a1".into(), selection_text: Some("beta".into()) }))]);
    assert!(rig.view(|view, _, _| view.reply.is_none()), "the quote disappears once sent");
    finish_sends(&mut rig);
    // The whole message: no selection text.
    rig.view(|view, window, cx| view.quote("a1", false, window, cx));
    rig.vcx.simulate_input("and then?");
    rig.vcx.simulate_keystrokes("enter");
    assert_eq!(sent(&mut rig), [("and then?".to_string(), Some(ReplyTo { item_id: "a1".into(), selection_text: None }))]);
    finish_sends(&mut rig);
    // The X removes the quote without sending.
    rig.view(|view, window, cx| view.quote("a1", false, window, cx));
    rig.draw();
    let x = rig.vcx.debug_bounds("reply-cancel").unwrap().center();
    rig.click(x, 1, Modifiers::none());
    assert!(rig.view(|view, _, _| view.reply.is_none()));
    assert!(sent(&mut rig).is_empty());
    // A message with no quote has no reply.
    rig.vcx.simulate_input("plain");
    rig.vcx.simulate_keystrokes("enter");
    assert_eq!(sent(&mut rig), [("plain".to_string(), None)]);
}

#[gpui::test]
fn a_change_of_the_shown_pet_clears_the_quote_and_the_selection(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[message("a1", "assistant", 1, "Alpha beta gamma delta.")]);
    let pets: Vec<ironpet_shell_core::pet_records::PetRecord> = [("agent-1", 1, "Ghost"), ("agent-2", 2, "Bunny")]
        .into_iter()
        .map(|(id, number, name)| serde_json::from_value(serde_json::json!({"id": id, "number": number, "name": name, "agentCli": "claude", "enabled": true})).unwrap())
        .collect();
    let pets = ironpet_shell_core::pet_chats::sidebar_pets(&pets);
    rig.state.update(&mut rig.vcx, |state, cx| {
        state.apply(crate::backend::Update::Pets { pets, faces: Vec::new() }, cx);
        state.pets.select("agent-1");
        cx.notify();
    });
    rig.draw();
    let (from, to) = (rig.at("a1", &[0], 0), rig.at("a1", &[0], 5));
    rig.drag(from, to);
    rig.view(|view, _, _| view.reply = Some(ReplyDraft { item_id: "a1".into(), sender: "Ghost".into(), text: "x".into(), selection: None }));
    rig.state.update(&mut rig.vcx, |state, cx| {
        state.pets.select("agent-2");
        cx.notify();
    });
    rig.draw();
    assert!(rig.view(|view, _, _| view.reply.is_none()), "the quote is gone");
    assert!(rig.selected().is_none(), "so is the selection");
}

#[gpui::test]
fn an_opened_tool_step_selects_and_copies_its_full_text_and_the_chevron_still_folds_it(cx: &mut TestAppContext) {
    let step = serde_json::json!({ "id": "s1", "kind": "tool", "order": 1, "text": "Ran `cargo test --workspace` and it printed a long line of output that wraps", "ok": true });
    let mut rig = Rig::new(cx, &[step]);
    rig.view(|view, _, cx| {
        view.open_tools.insert("s1".into());
        view.open_steps.insert("s1".into());
        cx.notify();
    });
    rig.draw();
    let text = rig.text_of("s1", &[0]);
    assert!(text.starts_with("Ran `cargo test --workspace` and it printed"), "{text:?}");
    let (from, to) = (rig.at("s1", &[0], 0), rig.at("s1", &[0], text.len()));
    rig.drag(from, to);
    assert_eq!(rig.selected().unwrap(), text);
    rig.vcx.simulate_keystrokes(COPY);
    assert_eq!(rig.clipboard().unwrap(), text);
    assert!(rig.view(|view, _, _| view.open_steps.contains("s1")), "the drag did not fold the step");
    assert!(rig.view(|view, _, _| view.open_tools.contains("s1")), "nor the row");
    // The chevron folds it.
    let fold = rig.vcx.debug_bounds("step-chevron").unwrap().center();
    rig.click(fold, 1, Modifiers::none());
    assert!(rig.view(|view, _, _| !view.open_steps.contains("s1")), "the chevron folds the step");
}

#[gpui::test]
fn a_chat_of_300_messages_renders_100_frames_without_parsing_or_selection_work(cx: &mut TestAppContext) {
    let items: Vec<_> = (0..300)
        .map(|n| {
            if n % 2 == 0 {
                message(&format!("u{n}"), "user", n, "a question with some words")
            } else {
                message(&format!("a{n}"), "assistant", n, "An answer with a [link](https://example.com) and `code`.\n\n```rust\nlet x = 1;\n```")
            }
        })
        .collect();
    let mut rig = Rig::new(cx, &items);
    rig.draw();
    let parses = rig.view(|view, _, _| view.markdown.parses);
    let (registered, lookups) = rig.view(|view, _, _| (view.select.borrow().registrations, view.select.borrow().lookups()));
    let started = std::time::Instant::now();
    for _ in 0..100 {
        rig.draw();
    }
    eprintln!("100 frames of 300 messages: {:?}", started.elapsed());
    let (parses_after, registered_after, lookups_after) = rig.view(|view, _, _| (view.markdown.parses, view.select.borrow().registrations, view.select.borrow().lookups()));
    assert_eq!(parses_after, parses, "no message was parsed again in 100 frames");
    assert_eq!(lookups_after, lookups, "with no selection the selection model looked nothing up");
    assert!(registered_after > registered, "each frame registers its pieces");
}

/// The host answers every message on its way, so the composer takes the next one.
fn finish_sends(rig: &mut Rig) {
    rig.state.update(&mut rig.vcx, |state, _| {
        let agent = state.pets.selected_agent();
        let ids: Vec<_> = state.pets.slot(&agent).chat.pending().iter().map(|p| p.client_id.clone()).collect();
        for id in ids {
            let result = ironpet_shell_core::models::SendResult { outcome: "started".into(), item_id: None };
            state.pets.slot(&agent).chat.send_finished(&id, Ok(result));
        }
    });
}

// The buttons beside a message's time, the reading state and the gap at the end of the chat.

use ironpet_shell_core::voice_link::{Incoming, Outgoing, VoiceLink};

/// Turns on speech and gives the view a connected voice socket that the test holds the other end of.
fn with_speech(rig: &mut Rig, on: bool) -> Receiver<Outgoing> {
    let (out_tx, out_rx) = channel();
    let (_in_tx, in_rx) = channel::<Incoming>();
    // The sender of the incoming side is dropped: the pump sees a disconnected channel and no events.
    rig.view(|view, _, _| view.voice.set_speech_for_test(on, Some(VoiceLink { outgoing: out_tx, incoming: in_rx })));
    rig.draw();
    out_rx
}

fn over(rig: &mut Rig, row: usize) {
    let scroll = rig.view(|view, _, _| view.scroll.clone());
    let bounds = scroll.bounds_for_item(row).unwrap();
    rig.vcx.simulate_mouse_move(point(bounds.left() + px(120.0), bounds.center().y), None::<MouseButton>, Modifiers::none());
    rig.draw();
}

fn away(rig: &mut Rig) {
    rig.vcx.simulate_mouse_move(point(px(790.0), px(880.0)), None::<MouseButton>, Modifiers::none());
    rig.draw();
}

fn chat() -> Vec<serde_json::Value> {
    vec![message("u1", "user", 1, "please explain"), message("a1", "assistant", 2, "Some answer text.")]
}

#[test]
fn which_buttons_a_row_gets() {
    assert_eq!(row_buttons("a1", false, true), RowButtons { reply: true, speak: true });
    assert_eq!(row_buttons("a1", false, false), RowButtons { reply: true, speak: false });
    assert_eq!(row_buttons("u1", true, true), RowButtons { reply: true, speak: false });
    assert_eq!(row_buttons("pending-3", true, true), RowButtons { reply: false, speak: false });
    assert_eq!(row_buttons("pending-3", false, true), RowButtons { reply: false, speak: false });
}

#[gpui::test]
fn hovering_a_row_shows_reply_and_a_click_quotes_the_message(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &chat());
    assert!(rig.vcx.debug_bounds("reply-button").is_none(), "no button without the pointer");
    over(&mut rig, 0);
    assert!(rig.vcx.debug_bounds("reply-button").is_some(), "a user row shows Reply");
    over(&mut rig, 1);
    let reply = rig.vcx.debug_bounds("reply-button").expect("an assistant row shows Reply");
    rig.click(reply.center(), 1, Modifiers::none());
    let quote = rig.view(|view, _, _| view.reply.clone()).unwrap();
    assert_eq!(quote.item_id, "a1");
    let focused = rig.view(|view, window, cx| view.input.read(cx).focus_handle(cx).is_focused(window));
    assert!(focused, "the composer has the keyboard");
}

#[gpui::test]
fn showing_the_buttons_moves_nothing(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &chat());
    with_speech(&mut rig, true);
    let scroll = rig.view(|view, _, _| view.scroll.clone());
    let before: Vec<_> = (0..2).map(|row| scroll.bounds_for_item(row).unwrap()).collect();
    let text = rig.at("a1", &[0], 3);
    for row in 0..2 {
        over(&mut rig, row);
        let now: Vec<_> = (0..2).map(|r| scroll.bounds_for_item(r).unwrap()).collect();
        assert_eq!(now, before, "row {row} hovered");
        assert_eq!(rig.at("a1", &[0], 3), text);
    }
    away(&mut rig);
    assert!(rig.vcx.debug_bounds("reply-button").is_none() && rig.vcx.debug_bounds("speak-button").is_none(), "hidden buttons cannot be hit");
}

#[gpui::test]
fn read_aloud_sends_the_item_stays_while_read_and_stops_on_a_second_click(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &chat());
    let out = with_speech(&mut rig, true);
    over(&mut rig, 0);
    assert!(rig.vcx.debug_bounds("speak-button").is_none(), "a user message cannot be read");
    over(&mut rig, 1);
    let speak = rig.vcx.debug_bounds("speak-button").expect("Read aloud after Reply");
    let reply = rig.vcx.debug_bounds("reply-button").unwrap();
    assert!(speak.left() > reply.right() - px(1.0), "Read aloud comes after Reply");
    rig.click(speak.center(), 1, Modifiers::none());
    let sent: Vec<String> = out.try_iter().filter_map(|o| if let Outgoing::Text(t) = o { Some(t) } else { None }).collect();
    assert_eq!(sent, vec![ironpet_shell_core::voice::tts_speak_message("a1")]);
    assert_eq!(rig.view(|view, _, _| view.voice.reading_item()), Some("a1".to_string()));
    // The button stays without the pointer, and a click stops the reading.
    away(&mut rig);
    let speak = rig.vcx.debug_bounds("speak-button").expect("the button stays while the message is read");
    rig.click(speak.center(), 1, Modifiers::none());
    let sent: Vec<String> = out.try_iter().filter_map(|o| if let Outgoing::Text(t) = o { Some(t) } else { None }).collect();
    assert_eq!(sent, vec![ironpet_shell_core::voice::tts_stop_message()]);
    assert_eq!(rig.view(|view, _, _| view.voice.reading_item()), None);
    away(&mut rig);
    assert!(rig.vcx.debug_bounds("speak-button").is_none());
}

#[gpui::test]
fn without_speech_a_row_has_only_reply(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &chat());
    over(&mut rig, 1);
    assert!(rig.vcx.debug_bounds("reply-button").is_some());
    assert!(rig.vcx.debug_bounds("speak-button").is_none());
    let at = rig.at("a1", &[0], 3);
    rig.vcx.simulate_mouse_down(at, MouseButton::Right, Modifiers::none());
    rig.vcx.simulate_mouse_up(at, MouseButton::Right, Modifiers::none());
    rig.draw();
    assert!(rig.vcx.debug_bounds("menu-copy").is_some());
    assert!(rig.vcx.debug_bounds("menu-speak").is_none());
}

#[gpui::test]
fn the_menu_reads_an_assistant_or_widget_message_but_not_a_user_one(cx: &mut TestAppContext) {
    let widget = serde_json::json!({
        "id": "w1", "kind": "assistant", "order": 3, "text": "Rain",
        "widget": { "tree": { "type": "column", "children": [{ "type": "text", "text": "Rain" }] }, "title": "Weather", "revision": 1 }
    });
    let mut items = chat();
    items.push(widget);
    let mut rig = Rig::new(cx, &items);
    let out = with_speech(&mut rig, true);
    let scroll = rig.view(|view, _, _| view.scroll.clone());
    let right_click = |rig: &mut Rig, at: Point<Pixels>| {
        rig.vcx.simulate_mouse_down(at, MouseButton::Right, Modifiers::none());
        rig.vcx.simulate_mouse_up(at, MouseButton::Right, Modifiers::none());
        rig.draw();
    };
    let on_user = rig.at("u1", &[0], 2);
    right_click(&mut rig, on_user);
    assert!(rig.vcx.debug_bounds("menu-copy").is_some() && rig.vcx.debug_bounds("menu-speak").is_none(), "no Read Aloud for a user message");
    rig.click(point(px(790.0), px(300.0)), 1, Modifiers::none());
    let on_reply = rig.at("a1", &[0], 3);
    right_click(&mut rig, on_reply);
    let copy = rig.vcx.debug_bounds("menu-copy").unwrap();
    let speak = rig.vcx.debug_bounds("menu-speak").expect("Read Aloud on an assistant message");
    assert!(speak.top() > copy.top(), "after Copy");
    rig.click(speak.center(), 1, Modifiers::none());
    let sent: Vec<String> = out.try_iter().filter_map(|o| if let Outgoing::Text(t) = o { Some(t) } else { None }).collect();
    assert_eq!(sent, vec![ironpet_shell_core::voice::tts_speak_message("a1")]);
    // While it is read the item says Stop Reading, and the widget row has its own entry.
    let on_reply = rig.at("a1", &[0], 3);
    right_click(&mut rig, on_reply);
    assert!(rig.vcx.debug_bounds("menu-speak").is_some());
    rig.click(point(px(790.0), px(300.0)), 1, Modifiers::none());
    let card = scroll.bounds_for_item(2).unwrap();
    right_click(&mut rig, point(card.left() + px(120.0), card.center().y));
    assert!(rig.vcx.debug_bounds("menu-speak").is_some(), "a widget row has Read Aloud");
    rig.click(point(px(790.0), px(300.0)), 1, Modifiers::none());
    // A widget row has no hover buttons.
    // (The first message is still being read, and its button stays, so stop that first.)
    rig.view(|view, _, cx| view.stop_reading(cx));
    over(&mut rig, 2);
    assert!(rig.vcx.debug_bounds("reply-button").is_none() && rig.vcx.debug_bounds("speak-button").is_none());
}

#[gpui::test]
fn a_screen_request_attaches_a_picture_without_sending_and_a_missing_permission_shows_its_notice_and_button(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[message("m0", "user", 0, "hello")]);
    let file = std::env::temp_dir().join(format!("ironpet-ask-{}.png", std::process::id()));
    image::RgbaImage::new(60, 30).save(&file).unwrap();
    rig.state.update(&mut rig.vcx, |state, cx| {
        state.chat_requests.push(crate::state::ChatRequest::Attach(file.clone()));
        cx.notify();
    });
    rig.draw();
    let _ = std::fs::remove_file(&file);
    assert!(rig.view(|view, _, _| view.attachments.chips().len() == 1), "the picture is a chip");
    assert!(rig.view(|view, _, cx| view.input.read(cx).text().is_empty()), "nothing was typed");
    assert!(rig.state.read_with(&rig.vcx, |s, _| s.chat_requests.is_empty()), "the request was taken");
    assert!(rig.vcx.debug_bounds("open-screen-recording").is_none());

    rig.state.update(&mut rig.vcx, |state, cx| {
        state.chat_requests.push(crate::state::ChatRequest::ScreenPermission);
        cx.notify();
    });
    rig.draw();
    assert!(rig.view(|view, _, _| view.screen_permission));
    assert_eq!(SCREEN_PERMISSION_NOTICE, "Allow Screen Recording for ironpet, then try again.");
    assert_eq!(SCREEN_PERMISSION_BUTTON, "Open System Settings");
    assert!(rig.vcx.debug_bounds("open-screen-recording").is_some(), "the button shows");
}

#[gpui::test]
fn the_end_of_the_chat_keeps_the_same_gap_above_the_composer(cx: &mut TestAppContext) {
    let items: Vec<_> = (0..30)
        .map(|n| message(&format!("m{n}"), if n % 2 == 0 { "user" } else { "assistant" }, n, "A line of text in a message."))
        .collect();
    let mut rig = Rig::new(cx, &items);
    let scroll = rig.view(|view, _, _| view.scroll.clone());
    let gap = |rig: &mut Rig| {
        scroll.scroll_to_bottom();
        rig.draw();
        let foot = rig.view(|view, _, _| view.foot);
        let last = scroll.bounds_for_item(scroll.children_count() - 1).unwrap().bottom() + scroll.offset().y;
        px(900.0) - foot - last
    };
    let ends = |_: &mut Rig| scroll.offset().y == -scroll.max_offset().y;
    let want = END_GAP;
    let room = gap(&mut rig);
    assert!((room - want).abs() < px(0.5), "{room:?} after the last message");
    assert!(ends(&mut rig));
    // The typing dots take the place of the end.
    let snapshot = |running: bool, approval: bool| {
        let mut value = serde_json::json!({ "items": items, "running": running, "state": if running { "running" } else { "idle" } });
        if approval {
            value["approvals"] = serde_json::json!([{ "id": "p1", "title": "Run this command?", "detail": "npm test" }]);
        }
        value
    };
    let apply = |rig: &mut Rig, value: serde_json::Value| {
        let snapshot = serde_json::from_value(value).unwrap();
        rig.state.update(&mut rig.vcx, |state, cx| {
            let key = state.pets.selected_key();
            state.pets.apply_snapshot(&key, snapshot);
            cx.notify();
        });
        rig.draw();
    };
    // The last item is an assistant message, so a running turn shows no dots: end with a user message instead.
    let mut with_user = items.clone();
    with_user.push(message("m30", "user", 30, "one more thing"));
    let value = |running: bool, approval: bool| {
        let mut v = snapshot(running, approval);
        v["items"] = serde_json::json!(with_user);
        v
    };
    apply(&mut rig, value(true, false));
    let room = gap(&mut rig);
    assert!((room - TYPING_GAP).abs() < px(0.5), "{room:?} after the typing dots");
    // The dots keep their gap with a taller composer, the status line and the background work line above it.
    let file = std::env::temp_dir().join(format!("ironpet-gap-{}.png", std::process::id()));
    image::RgbaImage::new(60, 30).save(&file).unwrap();
    rig.view(|view, _, cx| view.attach_paths(vec![file.clone()], cx));
    rig.vcx.run_until_parked();
    let _ = std::fs::remove_file(&file);
    let room = gap(&mut rig);
    assert!((room - TYPING_GAP).abs() < px(0.5), "{room:?} with a taller composer");
    let before = rig.view(|view, _, _| view.foot);
    rig.view(|view, _, cx| {
        view.attach_error = Some("The file is too large.".into());
        cx.notify();
    });
    let room = gap(&mut rig);
    assert!(rig.view(|view, _, _| view.foot) > before, "the status line adds a line above the composer");
    assert!((room - TYPING_GAP).abs() < px(0.5), "{room:?} with the status line");
    let before = rig.view(|view, _, _| view.foot);
    let mut running = value(true, false);
    running["background"] = serde_json::json!([{ "id": "sh-1", "kind": "shell", "title": "npm run dev", "state": "running", "now": "ready", "started_at": "2026-12-26T10:00:00Z", "can_stop": true }]);
    apply(&mut rig, running);
    assert!(rig.vcx.debug_bounds("background-capsule").is_some(), "the background work line shows");
    assert!(rig.view(|view, _, _| view.foot) > before, "the background line adds room above the composer");
    let room = gap(&mut rig);
    assert!((room - TYPING_GAP).abs() < px(0.5), "{room:?} with the background work line");
    // An approval card ends the dots, and the last message keeps its gap above the card.
    apply(&mut rig, value(true, true));
    let room = gap(&mut rig);
    assert!((room - want).abs() < px(0.5), "{room:?} with an approval card");
}

// The capsule at the field's trailing edge (the Mac's `ComposerAction`) and where a finished voice note goes.

fn type_into_field(rig: &mut Rig, text: &str) {
    rig.view(|view, _, cx| view.input.update(cx, |input, cx| input.set_text(text, cx)));
    rig.draw();
}

#[gpui::test]
fn an_empty_field_shows_voice_mode_and_typing_turns_it_into_the_send_arrow(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &chat());
    with_speech(&mut rig, true);
    assert!(rig.vcx.debug_bounds("voice-mode").is_some(), "the voice mode button is in the input row");
    assert!(rig.vcx.debug_bounds("send").is_none());
    type_into_field(&mut rig, "hello");
    assert!(rig.vcx.debug_bounds("send").is_some(), "text turns it into the send arrow");
    assert!(rig.vcx.debug_bounds("voice-mode").is_none());
    type_into_field(&mut rig, "");
    assert!(rig.vcx.debug_bounds("voice-mode").is_some());
}

#[gpui::test]
fn a_server_that_cannot_speak_has_no_voice_mode_button_and_a_disabled_send_arrow(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &chat());
    with_speech(&mut rig, false);
    assert!(rig.vcx.debug_bounds("voice-mode").is_none());
    let send = rig.vcx.debug_bounds("send").expect("the send arrow shows, disabled");
    rig.click(send.center(), 1, Modifiers::none());
    assert!(rig.outbox.try_recv().is_err(), "a disabled arrow sends nothing");
}

#[gpui::test]
fn voice_mode_shows_end_and_a_running_turn_adds_stop_beside_it(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &chat());
    with_speech(&mut rig, true);
    rig.view(|view, _, _| view.voice.start_conversation_for_test());
    rig.draw();
    assert!(rig.vcx.debug_bounds("stop").is_none());
    let end = rig.vcx.debug_bounds("voice-mode").expect("End voice mode shows while voice mode runs");
    rig.click(end.center(), 1, Modifiers::none());
    assert!(!rig.view(|view, _, _| view.voice.in_conversation()), "a click ends voice mode");
    rig.draw();
    assert!(rig.vcx.debug_bounds("voice-mode").is_some(), "the start button is back");
}

fn a_voice_note_arrives(rig: &mut Rig, text: &str) {
    rig.view(|view, _, cx| view.run_actions(vec![ironpet_shell_core::voice::Action::Insert(text.into())], cx));
    rig.draw();
}

#[gpui::test]
fn a_finished_voice_note_is_sent_when_the_setting_is_on_and_lands_in_the_field_when_it_is_off(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[]);
    assert!(rig.state.read_with(&rig.vcx, |state, _| state.send_after_dictation), "on by default");
    a_voice_note_arrives(&mut rig, "check the build");
    match rig.outbox.try_recv() {
        Ok(Command::Send { text, .. }) => assert_eq!(text, "check the build"),
        _ => panic!("the voice note was sent at once"),
    }
    assert_eq!(rig.view(|view, _, cx| view.input.read(cx).text().to_string()), "");
    finish_sends(&mut rig);

    rig.state.update(&mut rig.vcx, |state, cx| state.set_send_after_dictation(false, cx));
    a_voice_note_arrives(&mut rig, "and the lint");
    assert!(rig.outbox.try_recv().is_err(), "with the setting off nothing is sent");
    assert_eq!(rig.view(|view, _, cx| view.input.read(cx).text().to_string()), "and the lint");
}

#[gpui::test]
fn pasted_and_typed_text_is_never_sent_by_itself(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[]);
    type_into_field(&mut rig, "typed or pasted");
    assert!(rig.outbox.try_recv().is_err());
    assert_eq!(rig.view(|view, _, cx| view.input.read(cx).text().to_string()), "typed or pasted");
}

#[gpui::test]
fn the_chat_menu_has_the_switch_and_it_changes_the_setting(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[]);
    rig.view(|view, _, _| view.popover = Some(ironpet_shell_core::chat_options::OptionsModel::with_options(Default::default())));
    rig.draw();
    let switch = rig.vcx.debug_bounds("send-after-dictation").expect("the menu has Send voice notes automatically");
    rig.click(switch.center(), 1, Modifiers::none());
    assert!(!rig.state.read_with(&rig.vcx, |state, _| state.send_after_dictation), "a click turns it off");
    rig.draw();
    let switch = rig.vcx.debug_bounds("send-after-dictation").unwrap();
    rig.click(switch.center(), 1, Modifiers::none());
    assert!(rig.state.read_with(&rig.vcx, |state, _| state.send_after_dictation), "and on again");
}

fn options_with_models(models: &[(&str, &str)]) -> ironpet_shell_core::chat_options::ChatOptions {
    use ironpet_shell_core::chat_options::{ChatOptions, Choice};
    ChatOptions {
        agents: vec![Choice { id: "claude".into(), name: "Claude Code".into(), detail: String::new() }],
        models: models.iter().map(|(id, name)| Choice { id: (*id).into(), name: (*name).into(), detail: String::new() }).collect(),
        agent: Some("claude".into()),
        ..Default::default()
    }
}

#[gpui::test]
fn the_chat_menu_has_a_voice_model_row_after_model(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[]);
    let options = options_with_models(&[("sonnet", "Sonnet"), ("opus", "Opus")]);
    rig.view(|view, _, _| view.popover = Some(ironpet_shell_core::chat_options::OptionsModel::with_options(options)));
    rig.draw();
    let model = rig.vcx.debug_bounds("chat-section-Model").expect("the menu has the Model row");
    let voice = rig.vcx.debug_bounds("chat-section-Voice model").expect("the menu has the Voice model row");
    assert!(voice.origin.y > model.origin.y, "Voice model follows Model");
    let mode_less_rows = ["chat-section-Project", "chat-section-Agent"].map(|id| rig.vcx.debug_bounds(id).expect(id).origin.y);
    assert!(mode_less_rows.iter().all(|y| *y < model.origin.y), "Project and Agent stay above");
    // A click lists "Same as chat", a divider and the models.
    rig.click(voice.center(), 1, Modifiers::none());
    rig.draw();
    assert!(rig.vcx.debug_bounds("chat-choices").is_some(), "the row opens its list");
}

#[gpui::test]
fn an_agent_with_no_models_shows_the_voice_model_row_as_not_available(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, &[]);
    rig.view(|view, _, _| view.popover = Some(ironpet_shell_core::chat_options::OptionsModel::with_options(options_with_models(&[]))));
    rig.draw();
    assert!(rig.vcx.debug_bounds("chat-section-Model").is_none(), "no models, no Model row");
    let voice = rig.vcx.debug_bounds("chat-section-Voice model").expect("the Voice model row stays");
    rig.click(voice.center(), 1, Modifiers::none());
    rig.draw();
    assert!(rig.vcx.debug_bounds("chat-choices").is_none(), "there is nothing to pick from");
}
