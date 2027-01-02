//! The questions an agent asks in the chat (an ACP elicitation form, such as Claude Code's AskUserQuestion): how a form's fields
//! group into pages, which page still needs an answer, the card's heading and the body each answer call sends. The Mac card and the
//! iPhone card are the reference (`ElicitationPager.swift`). No GUI code, so a test can drive it.

use std::collections::{BTreeMap, HashMap};

use serde::{Deserialize, Deserializer};

use crate::models::{Form, FormAnswer, FormField};

/// `forms` of a chat read. An entry that does not decode (no `id`, a wrong type) is dropped, and a field that is missing or is not a
/// list is an empty list, so the chat read never fails because of a form.
pub fn lossy<'de, D>(deserializer: D) -> Result<Vec<Form>, D::Error>
where
    D: Deserializer<'de>,
{
    let value = Option::<serde_json::Value>::deserialize(deserializer)?;
    let Some(serde_json::Value::Array(entries)) = value else {
        return Ok(Vec::new());
    };
    Ok(entries.into_iter().filter_map(|entry| serde_json::from_value(entry).ok()).collect())
}

/// True for `question_<n>` and `question_<n>_custom`.
fn is_question_id(id: &str) -> bool {
    let Some(rest) = id.strip_prefix("question_") else { return false };
    let digits = rest.strip_suffix("_custom").unwrap_or(rest);
    !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit())
}

/// The positions of the fields on each page, one page per question. A `question_<n>_custom` field joins the page of the field right
/// before it, so a question and its Other box stay together. Only AskUserQuestion forms are paged: when any id is not
/// `question_<n>` or `question_<n>_custom`, all fields share one page.
pub fn pages(ids: &[&str]) -> Vec<Vec<usize>> {
    if !ids.iter().all(|id| is_question_id(id)) {
        return vec![(0..ids.len()).collect()];
    }
    let mut result: Vec<Vec<usize>> = Vec::new();
    for (position, id) in ids.iter().enumerate() {
        let joins = id.ends_with("_custom")
            && result
                .last()
                .and_then(|page| page.first())
                .is_some_and(|&first| *id == format!("{}_custom", ids[first]));
        match (joins, result.last_mut()) {
            (true, Some(page)) => page.push(position),
            _ => result.push(vec![position]),
        }
    }
    result
}

impl Form {
    /// The fields of each page. A form with no fields has one empty page.
    pub fn pages(&self) -> Vec<Vec<&FormField>> {
        let ids: Vec<&str> = self.fields.iter().map(|f| f.id.as_str()).collect();
        let mut grouped: Vec<Vec<&FormField>> = pages(&ids).into_iter().map(|page| page.into_iter().map(|i| &self.fields[i]).collect()).collect();
        if grouped.is_empty() {
            grouped.push(Vec::new());
        }
        grouped
    }

    /// The first page with a required field that has no answer, or `None` when every required field is answered. `typed` holds text
    /// that was entered and wins over the host's answers.
    pub fn first_incomplete_page(&self, typed: &HashMap<String, String>) -> Option<usize> {
        self.pages().iter().position(|page| {
            page.iter().any(|field| {
                if !field.required {
                    return false;
                }
                if let Some(text) = typed.get(&field.id) {
                    return text.trim().is_empty();
                }
                match self.answers.get(&field.id) {
                    Some(FormAnswer::Text(text)) => text.trim().is_empty(),
                    Some(FormAnswer::List(list)) => list.is_empty(),
                    Some(FormAnswer::Flag(_)) => false,
                    None => true,
                }
            })
        })
    }

    /// The card's heading: the message, or "The agent has a question", led by the agent's name when the app shows several agents.
    pub fn heading(&self, shows_agent: bool) -> String {
        let title = if self.message.trim().is_empty() { "The agent has a question" } else { self.message.as_str() };
        match self.agent_name.as_deref() {
            Some(name) if shows_agent && !name.is_empty() => format!("{name}: {title}"),
            _ => title.to_string(),
        }
    }
}

/// What a field's title reads on the card: a required field ends with " *".
pub fn field_title(field: &FormField) -> String {
    if field.required {
        format!("{} *", field.title)
    } else {
        field.title.clone()
    }
}

/// The body of an answer or submit call: `{"answers": {field: value}}`, where a value of `None` clears the answer.
pub fn answers_body(answers: &[(String, Option<FormAnswer>)]) -> serde_json::Value {
    let map: BTreeMap<&str, serde_json::Value> = answers
        .iter()
        .map(|(field, value)| (field.as_str(), value.as_ref().map_or(serde_json::Value::Null, |v| serde_json::to_value(v).unwrap_or_default())))
        .collect();
    serde_json::json!({ "answers": map })
}

/// Which page of a form the card shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Pager {
    count: usize,
    index: usize,
}

impl Pager {
    pub fn new(count: usize) -> Self {
        Self { count: count.max(1), index: 0 }
    }

    pub fn count(&self) -> usize {
        self.count
    }

    pub fn index(&self) -> usize {
        self.index
    }

    /// A form with one page has no arrows and no indicator.
    pub fn is_paged(&self) -> bool {
        self.count > 1
    }

    pub fn can_go_back(&self) -> bool {
        self.index > 0
    }

    pub fn can_go_forward(&self) -> bool {
        self.index + 1 < self.count
    }

    pub fn is_last(&self) -> bool {
        !self.can_go_forward()
    }

    /// "1 of 2".
    pub fn label(&self) -> String {
        format!("{} of {}", self.index + 1, self.count)
    }

    pub fn back(&mut self) {
        if self.can_go_back() {
            self.index -= 1;
        }
    }

    pub fn forward(&mut self) {
        if self.can_go_forward() {
            self.index += 1;
        }
    }

    pub fn show(&mut self, page: usize) {
        self.index = page.min(self.count - 1);
    }

    /// The same pager for a form whose page count changed, with the index kept in range.
    pub fn resized(mut self, count: usize) -> Self {
        self.count = count.max(1);
        self.index = self.index.min(self.count - 1);
        self
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::ChatSnapshot;
    use serde_json::json;

    /// The form Claude Code's AskUserQuestion makes, as the host sends it.
    pub(crate) fn sample() -> Form {
        serde_json::from_value(json!({
            "id": "f1",
            "message": "Please answer the following questions.",
            "can_submit": false,
            "answers": {},
            "fields": [
                {"id": "question_0", "title": "Test runner", "detail": "Which test runner?", "required": true, "type": "single",
                 "options": [{"value": "XCTest", "title": "XCTest", "detail": "Used everywhere"}, {"value": "Swift Testing", "title": "Swift Testing", "detail": ""}]},
                {"id": "question_0_custom", "title": "Other", "detail": "Type your own answer", "required": false, "type": "text"},
                {"id": "question_1", "title": "Checks", "detail": "Which checks?", "required": false, "type": "multi",
                 "options": [{"value": "lint", "title": "Lint", "detail": ""}, {"value": "build", "title": "Build", "detail": ""}, {"value": "test", "title": "Tests", "detail": ""}]},
                {"id": "question_1_custom", "title": "Other", "detail": "", "required": false, "type": "text"}
            ]
        }))
        .unwrap()
    }

    #[test]
    fn an_ask_user_question_form_has_one_page_per_question_and_the_other_box_joins_its_question() {
        assert_eq!(pages(&["question_0", "question_0_custom", "question_1", "question_1_custom"]), vec![vec![0, 1], vec![2, 3]]);
        assert_eq!(pages(&["question_0", "question_1"]), vec![vec![0], vec![1]]);
        // A custom box that does not follow its own question starts a page.
        assert_eq!(pages(&["question_1_custom", "question_0"]), vec![vec![0], vec![1]]);
    }

    #[test]
    fn any_other_id_puts_every_field_on_one_page() {
        assert_eq!(pages(&["name", "question_0"]), vec![vec![0, 1]]);
        assert_eq!(pages(&["question_", "question_0"]), vec![vec![0, 1]]);
        assert_eq!(pages(&["question_x"]), vec![vec![0]]);
        assert_eq!(pages(&[]), Vec::<Vec<usize>>::new());
    }

    #[test]
    fn a_form_groups_its_fields_into_pages() {
        let form = sample();
        let pages = form.pages();
        assert_eq!(pages.len(), 2);
        assert_eq!(pages[0].iter().map(|f| f.id.as_str()).collect::<Vec<_>>(), ["question_0", "question_0_custom"]);
        assert_eq!(Form::default().pages().len(), 1);
    }

    #[test]
    fn the_first_page_with_an_unanswered_required_field_is_found() {
        let mut form = sample();
        let none = HashMap::new();
        assert_eq!(form.first_incomplete_page(&none), Some(0));
        form.answers.insert("question_0".into(), FormAnswer::Text("XCTest".into()));
        assert_eq!(form.first_incomplete_page(&none), None);
        form.fields[2].required = true;
        assert_eq!(form.first_incomplete_page(&none), Some(1));
        form.answers.insert("question_1".into(), FormAnswer::List(vec![]));
        assert_eq!(form.first_incomplete_page(&none), Some(1));
        form.answers.insert("question_1".into(), FormAnswer::List(vec!["lint".into()]));
        assert_eq!(form.first_incomplete_page(&none), None);
    }

    #[test]
    fn typed_text_wins_over_the_hosts_answer() {
        let mut form = sample();
        form.fields[1].required = true;
        form.answers.insert("question_0".into(), FormAnswer::Text("XCTest".into()));
        form.answers.insert("question_0_custom".into(), FormAnswer::Text("old".into()));
        let blank = HashMap::from([("question_0_custom".to_string(), "  ".to_string())]);
        assert_eq!(form.first_incomplete_page(&blank), Some(0));
        let typed = HashMap::from([("question_0_custom".to_string(), "use nextest".to_string())]);
        assert_eq!(form.first_incomplete_page(&typed), None);
    }

    #[test]
    fn the_heading_is_the_message_led_by_the_agents_name_only_when_several_agents_show() {
        let mut form = sample();
        form.agent_name = Some("Ada".into());
        assert_eq!(form.heading(false), "Please answer the following questions.");
        assert_eq!(form.heading(true), "Ada: Please answer the following questions.");
        form.message = " ".into();
        assert_eq!(form.heading(false), "The agent has a question");
        form.agent_name = None;
        assert_eq!(form.heading(true), "The agent has a question");
    }

    #[test]
    fn a_required_field_title_ends_with_a_star() {
        let form = sample();
        assert_eq!(field_title(&form.fields[0]), "Test runner *");
        assert_eq!(field_title(&form.fields[1]), "Other");
    }

    #[test]
    fn answers_map_to_the_json_the_host_reads() {
        let body = answers_body(&[
            ("a".into(), Some(FormAnswer::Text("x".into()))),
            ("b".into(), Some(FormAnswer::List(vec!["y".into(), "z".into()]))),
            ("c".into(), Some(FormAnswer::Flag(true))),
            ("d".into(), None),
        ]);
        assert_eq!(body, json!({"answers": {"a": "x", "b": ["y", "z"], "c": true, "d": null}}));
    }

    #[test]
    fn the_pager_moves_within_its_pages() {
        let mut pager = Pager::new(2);
        assert!(pager.is_paged() && !pager.can_go_back() && pager.can_go_forward() && !pager.is_last());
        assert_eq!(pager.label(), "1 of 2");
        pager.forward();
        pager.forward();
        assert_eq!(pager.label(), "2 of 2");
        assert!(pager.is_last());
        pager.back();
        assert_eq!(pager.index(), 0);
        pager.show(9);
        assert_eq!(pager.index(), 1);
        assert_eq!(pager.resized(1).index(), 0);
        assert!(!Pager::new(0).is_paged());
    }

    #[test]
    fn a_snapshot_keeps_the_forms_that_decode_and_drops_the_rest() {
        let snapshot: ChatSnapshot = serde_json::from_value(json!({
            "items": [],
            "forms": [
                {"id": "f1", "fields": [{"id": "q", "type": "hologram"}], "answers": {"q": true, "r": ["a"], "s": "t"}},
                {"message": "no id"},
                "junk"
            ]
        }))
        .unwrap();
        assert_eq!(snapshot.forms.len(), 1);
        assert_eq!(snapshot.forms[0].fields[0].kind, "hologram");
        assert_eq!(snapshot.forms[0].answers["q"], FormAnswer::Flag(true));
        let not_a_list: ChatSnapshot = serde_json::from_value(json!({"items": [], "forms": "x"})).unwrap();
        assert!(not_a_list.forms.is_empty());
    }
}
