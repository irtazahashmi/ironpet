//! Headless tests of the question card: they apply snapshots, draw, click by selector and read the commands the app sends.

use std::sync::mpsc::{channel, Receiver};

use gpui::{px, size, Modifiers, TestAppContext, VisualTestContext, WindowHandle};
use ironpet_shell_core::models::FormAnswer;
use serde_json::json;

use super::*;
use crate::backend::Command;

fn sel(text: String) -> &'static str {
    Box::leak(text.into_boxed_str())
}

/// The form of Claude Code's AskUserQuestion, as the host sends it.
fn sample() -> serde_json::Value {
    json!({
        "id": "f1", "message": "Please answer the following questions.", "can_submit": false, "answers": {},
        "fields": [
            {"id": "question_0", "title": "Test runner", "detail": "Which runner?", "required": true, "type": "single",
             "options": [{"value": "XCTest", "title": "XCTest", "detail": "Used everywhere"}, {"value": "Swift Testing", "title": "Swift Testing", "detail": ""}]},
            {"id": "question_0_custom", "title": "Other", "detail": "Type your own", "required": false, "type": "text"},
            {"id": "question_1", "title": "Checks", "detail": "Which checks?", "required": false, "type": "multi",
             "options": [{"value": "lint", "title": "Lint", "detail": ""}, {"value": "build", "title": "Build", "detail": ""}, {"value": "test", "title": "Tests", "detail": ""}]},
            {"id": "question_1_custom", "title": "Other", "detail": "", "required": false, "type": "text"}
        ]
    })
}

/// A form of one page: a required choice and a yes or no.
fn flat() -> serde_json::Value {
    json!({
        "id": "f2", "message": "", "can_submit": false, "answers": {},
        "fields": [
            {"id": "mode", "title": "Mode", "required": true, "type": "single", "options": [{"value": "fast", "title": "Fast"}, {"value": "slow", "title": "Slow"}]},
            {"id": "loud", "title": "Loud", "required": false, "type": "boolean"}
        ]
    })
}

struct Rig {
    window: WindowHandle<ChatView>,
    vcx: VisualTestContext,
    state: Entity<AppState>,
    outbox: Receiver<Command>,
}

impl Rig {
    fn new(cx: &mut TestAppContext, snapshot: serde_json::Value) -> Rig {
        cx.update(|cx| {
            crate::text_input::bind_keys(cx);
            bind_keys(cx);
        });
        let (commands, outbox) = channel();
        let state = cx.new(|_| AppState::new(commands));
        let window = cx.add_window(|window, cx| ChatView::new(state.clone(), window, cx));
        let mut rig = Rig { window, vcx: VisualTestContext::from_window(window.into(), cx), state, outbox };
        ui::set_content_width(800.0);
        rig.vcx.simulate_resize(size(px(800.0), px(900.0)));
        rig.show(snapshot);
        rig
    }

    fn show(&mut self, snapshot: serde_json::Value) {
        let snapshot = serde_json::from_value(snapshot).unwrap();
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

    fn has(&mut self, selector: String) -> bool {
        self.vcx.debug_bounds(sel(selector)).is_some()
    }

    fn click(&mut self, selector: String) {
        let bounds = self.vcx.debug_bounds(sel(selector.clone())).unwrap_or_else(|| panic!("{selector} is not on screen"));
        self.vcx.simulate_click(bounds.center(), Modifiers::none());
        self.vcx.run_until_parked();
    }

    fn sent(&self) -> Vec<Command> {
        self.outbox.try_iter().collect()
    }

    fn text_of(&mut self, field: &str) -> Option<String> {
        self.window.update(&mut self.vcx, |view, _, cx| {
            view.forms.values().find_map(|ui| ui.input(field)).map(|input| input.read(cx).text().to_string())
        }).unwrap()
    }
}

fn with_form(form: serde_json::Value) -> serde_json::Value {
    json!({ "items": [], "running": true, "forms": [form] })
}

#[gpui::test]
fn a_paged_form_shows_the_first_question_with_its_options_an_arrow_and_skip(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, with_form(sample()));
    for id in ["form-card", "form-heading", "form-page", "form-next", "form-skip", "form-option-question_0-XCTest", "form-option-question_0-Swift Testing", "form-input-question_0_custom"] {
        assert!(rig.has(id.into()), "{id} is on the card");
    }
    assert!(!rig.has("form-submit".into()), "Submit waits for the last page");
    assert!(!rig.has("form-back".into()) || rig.vcx.debug_bounds("form-back").is_some(), "the back arrow is drawn, dimmed, on the first page");
    assert!(!rig.has("form-option-question_1-lint".into()), "the second question is on its own page");
    let label = rig.window.update(&mut rig.vcx, |view, _, _| view.forms["f1"].pager_label()).unwrap();
    assert_eq!(label, "1 of 2");
    rig.click("form-next".into());
    assert!(rig.has("form-option-question_1-lint".into()) && rig.has("form-input-question_1_custom".into()));
    assert!(rig.has("form-submit".into()) && rig.has("form-back".into()) && !rig.has("form-next".into()));
    assert!(!rig.has("form-option-question_0-XCTest".into()));
    let label = rig.window.update(&mut rig.vcx, |view, _, _| view.forms["f1"].pager_label()).unwrap();
    assert_eq!(label, "2 of 2");
}

#[gpui::test]
fn a_form_of_one_page_shows_every_field_and_submit_waits_for_can_submit(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, with_form(flat()));
    for id in ["form-option-mode-fast", "form-option-mode-slow", "form-switch-loud", "form-submit", "form-skip"] {
        assert!(rig.has(id.into()), "{id} is on the card");
    }
    assert!(!rig.has("form-next".into()) && !rig.has("form-page".into()), "one page has no arrows");
    rig.click("form-submit".into());
    assert!(rig.sent().is_empty(), "Submit does nothing while can_submit is false");
    let mut ready = flat();
    ready["can_submit"] = json!(true);
    rig.show(with_form(ready));
    rig.click("form-submit".into());
    assert!(matches!(rig.sent().as_slice(), [Command::SubmitForm { id, answers, .. }] if id == "f2" && answers.is_empty()));
}

#[gpui::test]
fn a_click_on_an_option_sends_the_answer_and_a_second_click_clears_it(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, with_form(sample()));
    rig.click("form-option-question_0-XCTest".into());
    match rig.sent().as_slice() {
        [Command::AnswerForm { agent, id, answers }] => {
            assert_eq!((agent.as_deref(), id.as_str()), (None, "f1"));
            assert_eq!(answers, &vec![("question_0".to_string(), Some(FormAnswer::Text("XCTest".into())))]);
        }
        other => panic!("one AnswerForm, got {} commands", other.len()),
    }
    rig.click("form-option-question_0-XCTest".into());
    match rig.sent().as_slice() {
        [Command::AnswerForm { answers, .. }] => assert_eq!(answers, &vec![("question_0".to_string(), None)]),
        _ => panic!("the second click clears the answer"),
    }
    rig.click("form-option-question_0-Swift Testing".into());
    rig.sent();
    rig.click("form-next".into());
    rig.click("form-option-question_1-lint".into());
    rig.click("form-option-question_1-test".into());
    let sent = rig.sent();
    let Some(Command::AnswerForm { answers, .. }) = sent.last() else { panic!("an answer") };
    assert_eq!(answers, &vec![("question_1".to_string(), Some(FormAnswer::List(vec!["lint".into(), "test".into()])))]);
    let mut flag = Rig::new(cx, with_form(flat()));
    flag.click("form-switch-loud".into());
    assert!(matches!(flag.sent().as_slice(), [Command::AnswerForm { answers, .. }] if answers == &vec![("loud".to_string(), Some(FormAnswer::Flag(true)))]));
}

#[gpui::test]
fn submit_on_the_last_page_sends_the_form_and_skip_skips_it(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, with_form(sample()));
    rig.click("form-next".into());
    rig.click("form-submit".into());
    assert!(rig.sent().is_empty(), "the required first question has no answer, so Submit goes back to it");
    assert!(rig.has("form-option-question_0-XCTest".into()));
    rig.click("form-option-question_0-XCTest".into());
    rig.sent();
    rig.click("form-next".into());
    rig.click("form-submit".into());
    assert!(matches!(rig.sent().as_slice(), [Command::SubmitForm { id, answers, .. }] if id == "f1" && answers.is_empty()));
    rig.click("form-skip".into());
    assert!(matches!(rig.sent().as_slice(), [Command::SkipForm { id, .. }] if id == "f1"));
}

#[gpui::test]
fn typed_text_is_sent_with_the_submit_survives_a_page_change_and_enter_sends_no_message(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, with_form(sample()));
    rig.click("form-option-question_0-XCTest".into());
    rig.click("form-input-question_0_custom".into());
    rig.vcx.simulate_input("use nextest");
    rig.vcx.simulate_keystrokes("enter");
    rig.vcx.run_until_parked();
    assert_eq!(rig.text_of("question_0_custom").as_deref(), Some("use nextest"), "Enter does not change the text");
    assert!(rig.sent().iter().all(|c| !matches!(c, Command::Send { .. })), "Enter in the box sends no chat message");
    rig.click("form-next".into());
    let sent = rig.sent();
    assert!(
        matches!(sent.as_slice(), [Command::AnswerForm { answers, .. }] if answers == &vec![("question_0_custom".to_string(), Some(FormAnswer::Text("use nextest".into())))]),
        "leaving a page commits its text"
    );
    rig.click("form-back".into());
    assert_eq!(rig.text_of("question_0_custom").as_deref(), Some("use nextest"), "the text is still there");
    rig.click("form-next".into());
    rig.click("form-submit".into());
    let sent = rig.sent();
    assert!(
        matches!(sent.last(), Some(Command::SubmitForm { answers, .. }) if answers == &vec![("question_0_custom".to_string(), Some(FormAnswer::Text("use nextest".into())))]),
        "the submit carries the text the host does not hold yet"
    );
}

#[gpui::test]
fn an_answered_form_leaves_the_foot_for_a_record_and_its_typed_text_is_dropped(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, with_form(sample()));
    rig.click("form-input-question_0_custom".into());
    rig.vcx.simulate_input("half");
    assert!(rig.has("form-card".into()));
    rig.show(json!({
        "items": [
            {"id": "r1", "kind": "form", "text": "Please answer the following questions.", "skipped": false,
             "lines": [{"question": "Test runner", "answer": "XCTest"}, {"question": "Checks", "answer": "lint"}]},
            {"id": "r2", "kind": "form", "text": "Again?", "skipped": true, "lines": []}
        ],
        "running": true,
        "forms": []
    }));
    for id in ["form-card", "form-submit", "form-skip", "form-next", "form-input-question_0_custom"] {
        assert!(!rig.has(id.into()), "{id} is gone");
    }
    assert!(rig.has("form-record-r1".into()) && rig.has("form-record-r2".into()), "each answered form leaves a record");
    assert!(rig.window.update(&mut rig.vcx, |view, _, _| view.forms.is_empty()).unwrap(), "the card's state, with its text, is dropped");
    // A later form with the same id starts empty.
    rig.show(with_form(sample()));
    assert_eq!(rig.text_of("question_0_custom").as_deref(), Some(""));
}

#[gpui::test]
fn a_waiting_form_hides_the_typing_dots_and_sits_above_the_composer_beside_an_approval(cx: &mut TestAppContext) {
    let mut rig = Rig::new(cx, json!({ "items": [{"id": "u1", "kind": "user", "text": "hi"}], "running": true }));
    assert!(rig.has("typing-dots".into()), "a running turn with no answer shows the dots");
    rig.show(json!({
        "items": [{"id": "u1", "kind": "user", "text": "hi"}], "running": true,
        "approvals": [{"id": "a1", "title": "Run ls?", "detail": "ls"}],
        "forms": [sample()]
    }));
    assert!(!rig.has("typing-dots".into()), "a question that waits hides the dots");
    let card = rig.vcx.debug_bounds("form-card").expect("the card");
    let composer = rig.vcx.debug_bounds("composer").expect("the composer");
    assert!(card.bottom() <= composer.top(), "the card sits above the composer");
    // The chat still ends clear of the foot, which is taller with the card.
    let (foot, scroll_bottom) = rig.window.update(&mut rig.vcx, |view, _, _| (view.foot, view.scroll.bounds().bottom())).unwrap();
    assert!(foot > px(150.0) && scroll_bottom == px(900.0), "the foot {foot:?} holds the card");
}
