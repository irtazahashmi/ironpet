//! Settings, Writing style: the rules that reply drafts and rewrites follow. Each rule has a switch, text that can be edited in place and a
//! delete button, and a rule can be added for all apps, one app or one website. The host holds the rules (`GET /v1/writing-style`).
//! No GUI code.

use serde::Deserialize;

use crate::pages::PagesHost;

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Rule {
    pub id: String,
    pub text: String,
    /// `all`, `app:<bundle id>` or `site:<host>`.
    #[serde(default = "all_scope")]
    pub scope: String,
    pub scope_name: Option<String>,
    /// `user`, `edits` or `sent`.
    #[serde(default)]
    pub source: String,
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub edited: bool,
}

fn all_scope() -> String {
    "all".into()
}

#[derive(Debug, Deserialize)]
pub struct RuleList {
    #[serde(default)]
    pub rules: Vec<Rule>,
}

/// The name of an app or website for a scope: "All apps", the app's own name or its bundle id, or the host.
pub fn scope_name(scope: &str, app_name: Option<&str>) -> String {
    if let Some(id) = scope.strip_prefix("app:") {
        return app_name
            .filter(|n| !n.is_empty())
            .unwrap_or(id)
            .to_string();
    }
    if let Some(host) = scope.strip_prefix("site:") {
        return host.to_string();
    }
    "All apps".into()
}

/// Where a rule came from, as the Mac words it.
pub fn source_label(source: &str) -> &'static str {
    match source {
        "edits" => "Learned from edits",
        "sent" => "From messages you sent",
        _ => "Added by you",
    }
}

impl Rule {
    /// The app or website the rule is for.
    pub fn scope_name(&self) -> String {
        scope_name(&self.scope, self.scope_name.as_deref())
    }

    /// The line under the rule's text: where it applies and where it came from.
    pub fn details(&self) -> String {
        let mut parts = vec![self.scope_name(), source_label(&self.source).to_string()];
        if self.edited && self.source != "user" {
            parts.push("edited".into());
        }
        parts.join(" \u{b7} ")
    }
}

/// An app or website that has a rule, for the Add rule choices.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScopeOption {
    pub scope: String,
    pub name: String,
}

/// The apps and websites of `rules`, once each, without all apps, sorted by name. A rule's own app name wins over the bundle id.
pub fn scope_options(rules: &[Rule]) -> Vec<ScopeOption> {
    let mut options: Vec<ScopeOption> = Vec::new();
    for rule in rules.iter().filter(|r| r.scope != "all") {
        let name = rule.scope_name();
        match options.iter_mut().find(|o| o.scope == rule.scope) {
            Some(existing) => {
                if rule.scope_name.as_deref().is_some_and(|n| !n.is_empty()) {
                    existing.name = name;
                }
            }
            None => options.push(ScopeOption {
                scope: rule.scope.clone(),
                name,
            }),
        }
    }
    options.sort_by_key(|o| o.name.to_lowercase());
    options
}

/// The scope of a website a person typed: the host without a scheme, a path or `www.`, in lower case. It needs a dot and no spaces, so
/// "slack" or "hello world" is not taken for a host.
pub fn website_scope(typed: &str) -> Option<String> {
    let typed = typed.trim();
    let without_scheme = typed.split("://").last().unwrap_or(typed);
    let host = without_scheme
        .split(['/', '?', '#'])
        .next()
        .unwrap_or("")
        .trim()
        .to_lowercase();
    let host = host.strip_prefix("www.").unwrap_or(&host).to_string();
    (host.contains('.') && !host.chars().any(char::is_whitespace) && !host.starts_with('.') && !host.ends_with('.'))
        .then(|| format!("site:{host}"))
}

/// One run of the reply shortcut, as `GET /v1/writing-style/drafts` lists it.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct Draft {
    #[serde(default)]
    pub id: i64,
    #[serde(default)]
    pub app_name: String,
    #[serde(default)]
    pub time: String,
    #[serde(default)]
    pub prompt: String,
    pub answer: Option<String>,
    pub draft: Option<String>,
    /// `written`, `no_reply` or `error`.
    #[serde(default)]
    pub outcome: String,
    pub detail: Option<String>,
}

impl Draft {
    /// The row's text: the draft, "No reply needed", or "Failed: why".
    pub fn summary(&self) -> String {
        match self.outcome.as_str() {
            "no_reply" => "No reply needed".into(),
            "error" => self.detail.as_ref().map_or_else(|| "Failed".to_string(), |d| format!("Failed: {d}")),
            _ => self.draft.clone().unwrap_or_else(|| "Draft written".into()),
        }
    }

    /// The row's second line: "Slack \u{b7} 2 minutes ago".
    pub fn details(&self, now: i64) -> String {
        let when = relative(&self.time, now);
        if when.is_empty() { self.app_name.clone() } else { format!("{} \u{b7} {when}", self.app_name) }
    }

    /// What the details page shows for the agent's answer.
    pub fn answer_text(&self) -> String {
        self.answer.clone().or_else(|| self.detail.clone()).unwrap_or_else(|| "The agent gave no answer.".into())
    }
}

/// "2 minutes ago", "1 hour ago", "yesterday", "3 days ago".
pub fn relative(iso: &str, now: i64) -> String {
    let Some(at) = crate::inbox::epoch(iso) else { return String::new() };
    let seconds = (now - at).max(0);
    let plural = |n: i64, unit: &str| format!("{n} {unit}{} ago", if n == 1 { "" } else { "s" });
    match seconds {
        0..=59 => "now".into(),
        60..=3599 => plural(seconds / 60, "minute"),
        3600..=86_399 => plural(seconds / 3600, "hour"),
        86_400..=172_799 => "yesterday".into(),
        _ => plural(seconds / 86_400, "day"),
    }
}

#[derive(Debug, Deserialize)]
pub struct DraftList {
    #[serde(default)]
    pub drafts: Vec<Draft>,
    #[serde(default)]
    pub limit: i64,
}

/// Which rules the filter pop-up of Settings, Writing style shows.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum Filter {
    /// "Every app and website".
    #[default]
    Every,
    /// "All apps only".
    AllApps,
    /// One app or website: its own rules and then the all-apps rules, as a draft there follows them.
    Scope(String),
}

impl Filter {
    /// The scope a new rule starts with in the Add Rule sheet.
    pub fn scope(&self) -> String {
        match self {
            Filter::Scope(scope) => scope.clone(),
            _ => "all".into(),
        }
    }
}

/// The rules the search and the filter leave, in the order the list shows them. Without a scope the all-apps rules come first and the
/// others by the name of their app or website. The host lists rules in the order they were added, which each group keeps. `query` matches
/// the text or the scope's name, ignoring case, and every word of it has to match.
pub fn listed(rules: &[Rule], filter: &Filter, query: &str) -> Vec<Rule> {
    let words: Vec<String> = query.split_whitespace().map(str::to_lowercase).collect();
    let matches = |rule: &Rule| {
        let haystack = format!("{} {}", rule.text, rule.scope_name()).to_lowercase();
        words.iter().all(|w| haystack.contains(w))
    };
    let all: Vec<&Rule> = rules.iter().filter(|r| r.scope == "all").collect();
    let picked: Vec<&Rule> = match filter {
        Filter::Every => {
            let mut others: Vec<&Rule> = rules.iter().filter(|r| r.scope != "all").collect();
            others.sort_by_key(|r| (r.scope_name().to_lowercase(), r.scope.clone()));
            all.into_iter().chain(others).collect()
        }
        Filter::AllApps => all,
        Filter::Scope(scope) => rules.iter().filter(|r| &r.scope == scope).chain(all).collect(),
    };
    picked.into_iter().filter(|r| matches(r)).cloned().collect()
}

/// The apps and websites the filter lists: those with a rule, and the filtered one until the person picks another.
pub fn filter_choices(rules: &[Rule], filter: &Filter) -> Vec<ScopeOption> {
    let mut options = scope_options(rules);
    if let Filter::Scope(scope) = filter {
        if !options.iter().any(|o| &o.scope == scope) {
            options.push(ScopeOption { scope: scope.clone(), name: scope_name(scope, None) });
        }
    }
    options
}

/// The text the list shows when no rule is left.
pub fn empty_text_for(rules: &[Rule], query: &str) -> String {
    if !query.trim().is_empty() {
        return format!("No rule matches \"{}\".", query);
    }
    if rules.is_empty() {
        return "No rules yet. Add one, or turn on screen capture and ironpet learns them from the messages you send.".into();
    }
    "No rules for this app or website.".into()
}

/// The rules the host lists and the last refusal.
#[derive(Debug, Clone, Default)]
pub struct WritingModel {
    rules: Vec<Rule>,
    message: Option<String>,
    loaded: bool,
    /// The recent drafts, or why the host lists none. Empty until the page has read them.
    pub drafts: Vec<Draft>,
    pub drafts_limit: i64,
    pub drafts_error: Option<String>,
}

impl WritingModel {
    pub fn new() -> Self {
        Self::default()
    }

    /// A model filled with rules, for previews.
    pub fn with_rules(rules: Vec<Rule>) -> Self {
        Self {
            rules,
            message: None,
            loaded: true,
            ..Self::default()
        }
    }

    pub fn rules(&self) -> &[Rule] {
        &self.rules
    }

    pub fn loaded(&self) -> bool {
        self.loaded
    }

    pub fn message(&self) -> Option<&str> {
        self.message.as_deref()
    }

    pub fn clear_message(&mut self) {
        self.message = None;
    }

    /// "1 rule" or "3 rules".
    pub fn count_text(&self) -> String {
        match self.rules.len() {
            1 => "1 rule".into(),
            n => format!("{n} rules"),
        }
    }

    pub fn options(&self) -> Vec<ScopeOption> {
        scope_options(&self.rules)
    }

    pub fn load(&mut self, host: &dyn PagesHost) {
        match host.writing_drafts() {
            Ok(list) => {
                self.drafts = list.drafts;
                self.drafts_limit = list.limit;
                self.drafts_error = None;
            }
            Err(e) => self.drafts_error = Some(e),
        }
        match host.writing_rules() {
            Ok(rules) => {
                self.rules = rules;
                self.loaded = true;
                self.message = None;
            }
            Err(e) => self.message = Some(e),
        }
    }

    fn replace(&mut self, rule: Rule) {
        if let Some(slot) = self.rules.iter_mut().find(|r| r.id == rule.id) {
            *slot = rule;
        }
        self.message = None;
    }

    pub fn set_enabled(&mut self, host: &dyn PagesHost, id: &str, on: bool) -> bool {
        match host.edit_writing_rule(id, None, Some(on)) {
            Ok(rule) => {
                self.replace(rule);
                true
            }
            Err(e) => {
                self.message = Some(e);
                false
            }
        }
    }

    /// Saves an edit. Blank text or the same text sends nothing; the caller puts the old text back.
    pub fn edit(&mut self, host: &dyn PagesHost, id: &str, text: &str) -> bool {
        let cleaned = text.trim();
        let Some(rule) = self.rules.iter().find(|r| r.id == id) else {
            return false;
        };
        if cleaned.is_empty() || cleaned == rule.text {
            return false;
        }
        match host.edit_writing_rule(id, Some(cleaned), None) {
            Ok(rule) => {
                self.replace(rule);
                true
            }
            Err(e) => {
                self.message = Some(e);
                false
            }
        }
    }

    pub fn delete(&mut self, host: &dyn PagesHost, id: &str) -> bool {
        match host.delete_writing_rule(id) {
            Ok(()) => {
                self.rules.retain(|r| r.id != id);
                self.message = None;
                true
            }
            Err(e) => {
                self.message = Some(e);
                false
            }
        }
    }

    /// Adds a rule the person wrote, for `scope` (`all`, `app:<id>` or `site:<host>`). The host answers 409 for a text the scope already has.
    pub fn add(&mut self, host: &dyn PagesHost, text: &str, scope: &str) -> bool {
        let text = text.trim();
        if text.is_empty() {
            self.message = Some("Write the rule first.".into());
            return false;
        }
        // A bundle id is no name. Stored as one, it would hide the app's real name for good, since a rule's own name wins.
        let name = self.options().into_iter().find(|o| o.scope == scope).map(|o| o.name);
        let name = name.filter(|n| scope.strip_prefix("app:") != Some(n.as_str()));
        match host.add_writing_rule(text, scope, name.as_deref()) {
            Ok(rule) => {
                self.rules.push(rule);
                self.message = None;
                true
            }
            Err(e) => {
                self.message = Some(e);
                false
            }
        }
    }

    /// What the list says when it has no rules.
    pub fn empty_text(&self) -> &'static str {
        "No rules yet. Add one, or turn on screen capture and ironpet learns them from the messages you send."
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pages::fake::{rule, FakePages};

    #[test]
    fn a_rule_says_where_it_applies_and_where_it_came_from() {
        let mut r = rule("r1", "Short and casual, no greeting", "app:com.tinyspeck.slackmacgap", "edits");
        r.scope_name = Some("Slack".into());
        r.edited = true;
        assert_eq!(r.details(), "Slack \u{b7} Learned from edits \u{b7} edited");
        let user = rule("r2", "Sign off with a first name", "all", "user");
        assert_eq!(user.details(), "All apps \u{b7} Added by you");
        let site = rule("r3", "Formal", "site:mail.example.com", "sent");
        assert_eq!(site.details(), "mail.example.com \u{b7} From messages you sent");
        assert_eq!(scope_name("app:com.apple.Notes", None), "com.apple.Notes");
    }

    #[test]
    fn the_scope_choices_list_each_app_once_by_its_own_name() {
        let mut slack = rule("r1", "a", "app:slack", "user");
        slack.scope_name = Some("Slack".into());
        let rules = vec![
            rule("r0", "x", "all", "user"),
            rule("r2", "b", "app:slack", "user"),
            slack,
            rule("r3", "c", "site:mail.example.com", "user"),
            rule("r4", "d", "app:zed", "user"),
        ];
        let names: Vec<_> = scope_options(&rules).into_iter().map(|o| (o.scope, o.name)).collect();
        assert_eq!(
            names,
            [
                ("site:mail.example.com".to_string(), "mail.example.com".to_string()),
                ("app:slack".to_string(), "Slack".to_string()),
                ("app:zed".to_string(), "zed".to_string()),
            ]
        );
    }

    #[test]
    fn the_filter_and_the_search_choose_and_order_the_rules() {
        let mut slack = rule("r1", "Short and casual", "app:slack", "sent");
        slack.scope_name = Some("Slack".into());
        let rules = vec![
            rule("r0", "Write in English", "all", "user"),
            slack,
            rule("r2", "Open with Hi", "site:mail.example.com", "sent"),
            rule("r3", "No em dashes", "all", "user"),
        ];
        let ids = |filter: Filter, query: &str| listed(&rules, &filter, query).into_iter().map(|r| r.id).collect::<Vec<_>>();
        assert_eq!(ids(Filter::Every, ""), ["r0", "r3", "r2", "r1"]);
        assert_eq!(ids(Filter::AllApps, ""), ["r0", "r3"]);
        assert_eq!(ids(Filter::Scope("app:slack".into()), ""), ["r1", "r0", "r3"]);
        assert_eq!(ids(Filter::Every, "slack casual"), ["r1"]);
        assert_eq!(ids(Filter::Every, "MAIL"), ["r2"]);
        assert_eq!(empty_text_for(&rules, "zzz"), "No rule matches \"zzz\".");
        assert_eq!(empty_text_for(&rules, ""), "No rules for this app or website.");
        // The filtered app stays in the pop-up after its last rule goes.
        let choices = filter_choices(&rules[..1], &Filter::Scope("app:zed".into()));
        assert_eq!(choices.len(), 1);
        assert_eq!(choices[0].name, "zed");
    }

    #[test]
    fn a_draft_row_says_what_came_of_the_run_and_when() {
        let run = |outcome: &str, draft: Option<&str>, detail: Option<&str>| Draft {
            app_name: "Slack".into(),
            time: "2026-12-14T09:38:00Z".into(),
            outcome: outcome.into(),
            draft: draft.map(str::to_string),
            detail: detail.map(str::to_string),
            ..Default::default()
        };
        let now = crate::inbox::epoch("2026-12-14T09:40:00Z").unwrap();
        assert_eq!(run("written", Some("Sounds good."), None).summary(), "Sounds good.");
        assert_eq!(run("written", None, None).summary(), "Draft written");
        assert_eq!(run("no_reply", None, None).summary(), "No reply needed");
        assert_eq!(run("error", None, Some("the agent did not answer in time")).summary(), "Failed: the agent did not answer in time");
        assert_eq!(run("error", None, None).summary(), "Failed");
        assert_eq!(run("written", None, None).details(now), "Slack \u{b7} 2 minutes ago");
        assert_eq!(relative("2026-12-14T08:40:00Z", now), "1 hour ago");
        assert_eq!(relative("2026-12-13T09:00:00Z", now), "yesterday");
        assert_eq!(relative("2026-12-10T09:00:00Z", now), "4 days ago");
        assert_eq!(run("error", None, None).answer_text(), "The agent gave no answer.");
    }

    #[test]
    fn a_typed_website_becomes_a_site_scope_or_nothing() {
        assert_eq!(website_scope("mail.example.com").as_deref(), Some("site:mail.example.com"));
        assert_eq!(website_scope(" https://www.Example.com/inbox?x=1 ").as_deref(), Some("site:example.com"));
        assert_eq!(website_scope("slack"), None);
        assert_eq!(website_scope("hello world.com"), None);
        assert_eq!(website_scope(""), None);
        assert_eq!(website_scope(".com"), None);
    }

    #[test]
    fn a_switch_an_edit_and_a_delete_each_call_the_host_once() {
        let host = FakePages::new();
        host.rules.borrow_mut().push(rule("r1", "Be brief", "all", "user"));
        host.rules.borrow_mut().push(rule("r2", "No emoji", "all", "edits"));
        let mut model = WritingModel::new();
        model.load(&host);
        assert_eq!(model.count_text(), "2 rules");
        assert!(model.set_enabled(&host, "r1", false));
        assert!(!model.rules()[0].enabled);
        // Blank or unchanged text sends nothing.
        assert!(!model.edit(&host, "r1", "   "));
        assert!(!model.edit(&host, "r1", "Be brief"));
        assert!(model.edit(&host, "r1", " Be very brief "));
        assert_eq!(model.rules()[0].text, "Be very brief");
        assert!(model.delete(&host, "r2"));
        assert_eq!(model.count_text(), "1 rule");
        assert_eq!(
            *host.calls.borrow(),
            ["edit_writing_rule r1 None Some(false)", "edit_writing_rule r1 Some(\"Be very brief\") None", "delete_writing_rule r2"]
        );
    }

    #[test]
    fn adding_a_rule_sends_the_scope_and_shows_a_refusal() {
        let host = FakePages::new();
        let mut slack = rule("r1", "Be brief", "app:slack", "user");
        slack.scope_name = Some("Slack".into());
        host.rules.borrow_mut().push(slack);
        let mut model = WritingModel::new();
        model.load(&host);
        assert!(!model.add(&host, "  ", "all"));
        assert_eq!(model.message(), Some("Write the rule first."));
        assert!(model.add(&host, " Casual ", "app:slack"));
        assert_eq!(*host.calls.borrow(), ["add_writing_rule Casual app:slack Some(\"Slack\")"]);
        assert_eq!(model.rules().len(), 2);
        *host.fail.borrow_mut() = Some("that rule is already there".into());
        assert!(!model.add(&host, "Casual", "all"));
        assert_eq!(model.message(), Some("that rule is already there"));
        assert_eq!(model.rules().len(), 2);
    }
}
