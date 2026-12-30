//! The text of `desktop_snapshot` and `desktop_find`: an app's windows, an outline of one window, and a list of the elements that match.
//! It works on the `Node` tree a source read, and gives every line it shows a ref through a closure, so a line without a ref never exists.
//!
//! A line is `role "name" value="..." (N children) #ref`, indented two spaces a level. Text from other apps is cut at 100 characters
//! with its lines joined (2,000 with `full_text`, lines kept). A password field shows its role and its name, never a value.

use super::source::{DesktopWindow, Node};
use crate::device_tools::text;

/// The levels an outline shows by default, and with `root`.
pub const DEFAULT_DEPTH: usize = 4;
pub const ROOT_DEPTH: usize = 8;
pub const MAX_DEPTH: usize = 20;
/// What the walk of one read may take.
pub const MAX_ELEMENTS: usize = 3_000;
pub const MAX_SECONDS: u64 = 10;
/// The elements `desktop_find` and a role list show.
pub const MAX_MATCHES: usize = 50;
/// The characters of one text in an outline, and with `full_text`.
pub const CLIP: usize = 100;
pub const CLIP_FULL: usize = 2_000;
/// The windows the list names.
pub const MAX_WINDOWS: usize = 30;

/// The name of a role as the agent sees it: the AX role without `AX`, lowercased, on a Mac, and the vocabulary below on Windows.
pub fn role_name(raw: &str) -> String {
    if let Some(rest) = raw.strip_prefix("AX") {
        return rest.to_lowercase();
    }
    match raw {
        "Button" => "button",
        "CheckBox" => "checkbox",
        "RadioButton" => "radiobutton",
        "Edit" => "textfield",
        "Document" => "textarea",
        "ComboBox" => "combobox",
        "List" => "list",
        "ListItem" | "DataItem" | "TreeItem" => "row",
        "Tree" => "outline",
        "Table" | "DataGrid" => "table",
        "Hyperlink" => "link",
        "MenuItem" => "menuitem",
        "Menu" => "menu",
        "MenuBar" => "menubar",
        "Tab" => "tabgroup",
        "TabItem" => "tab",
        "Text" => "statictext",
        "Image" => "image",
        "Slider" => "slider",
        "Window" => "window",
        "Group" => "group",
        other => return other.to_lowercase(),
    }
    .to_string()
}

fn strip_ax(s: &str) -> String {
    let lower = s.trim().to_lowercase();
    lower.strip_prefix("ax").map(str::to_string).unwrap_or(lower)
}

/// Whether `wanted` names the role of `node`: by the agent's name for it, by the system's own name, or by its subrole.
pub fn role_matches(node: &Node, wanted: &str) -> bool {
    let wanted = strip_ax(wanted);
    wanted == role_name(&node.role) || wanted == strip_ax(&node.role) || node.subrole.as_deref().is_some_and(|s| strip_ax(s) == wanted)
}

fn clipped(text: &str, full: bool) -> String {
    let shown = if full { text::clean_lines_to(text, CLIP_FULL) } else { text::clean_to(text, CLIP) };
    shown.replace('"', "'")
}

pub fn name_text(node: &Node, full: bool) -> Option<String> { name_of(node, full) }

pub fn value_text(node: &Node, full: bool) -> Option<String> { value_of(node, full) }

fn name_of(node: &Node, full: bool) -> Option<String> {
    node.name.as_deref().map(|n| clipped(n, full)).filter(|n| !n.trim().is_empty())
}

fn value_of(node: &Node, full: bool) -> Option<String> {
    if node.secure {
        return None;
    }
    node.value.as_deref().map(|v| clipped(v, full)).filter(|v| !v.is_empty())
}

fn describe(node: &Node, full: bool) -> String {
    let mut line = role_name(&node.role);
    if let Some(name) = name_of(node, full) {
        line.push_str(&format!(" \"{name}\""));
    }
    if let Some(value) = value_of(node, full) {
        line.push_str(&format!(" value=\"{value}\""));
    }
    line
}

/// What an outline or a list says.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Rendered {
    pub lines: Vec<String>,
    /// Matches that were left out because the list is full.
    pub omitted: usize,
}

/// The outline of `root`, one element per line, indented two spaces a level. `assign` gives the element its ref.
pub fn outline(root: &Node, full_text: bool, assign: &mut dyn FnMut(&Node) -> String) -> Rendered {
    let mut out = Rendered::default();
    fn walk(node: &Node, level: usize, full: bool, out: &mut Rendered, assign: &mut dyn FnMut(&Node) -> String) {
        let mut line = format!("{}{}", "  ".repeat(level), describe(node, full));
        let hidden = node.child_count.saturating_sub(node.children.len());
        if hidden > 0 {
            line.push_str(&format!(" ({hidden} children)"));
        }
        line.push(' ');
        line.push_str(&assign(node));
        out.lines.push(line);
        for child in &node.children {
            walk(child, level + 1, full, out, assign);
        }
    }
    walk(root, 0, full_text, &mut out, assign);
    out
}

/// What `desktop_find` and a role list look for. Every filter that is set has to match.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Filter {
    pub role: Option<String>,
    /// The element's name contains this.
    pub name: Option<String>,
    /// The element's value contains this.
    pub value: Option<String>,
    /// The element's name or its value contains this.
    pub text: Option<String>,
}

impl Filter {
    fn matches(&self, node: &Node) -> bool {
        let contains = |hay: Option<&str>, needle: &str| hay.is_some_and(|h| h.to_lowercase().contains(&needle.to_lowercase()));
        // A password field's value is never read, so it never matches a value.
        let value = if node.secure { None } else { node.value.as_deref() };
        self.role.as_deref().is_none_or(|r| role_matches(node, r))
            && self.name.as_deref().is_none_or(|n| contains(node.name.as_deref(), n))
            && self.value.as_deref().is_none_or(|v| contains(value, v))
            && self.text.as_deref().is_none_or(|t| contains(node.name.as_deref(), t) || contains(value, t))
    }
}

/// The elements of `root` that match, one line each: `role "name" value="..." in <nearest named list, table, outline or grid> #ref`. At
/// most `MAX_MATCHES` get a line and a ref. The rest are counted.
pub fn find(root: &Node, filter: &Filter, full_text: bool, assign: &mut dyn FnMut(&Node) -> String) -> Rendered {
    let mut out = Rendered::default();
    fn walk(node: &Node, container: Option<&str>, filter: &Filter, full: bool, out: &mut Rendered, assign: &mut dyn FnMut(&Node) -> String) {
        if filter.matches(node) {
            if out.lines.len() < MAX_MATCHES {
                let mut line = describe(node, full);
                if let Some(container) = container {
                    line.push_str(&format!(" in {container}"));
                }
                line.push(' ');
                line.push_str(&assign(node));
                out.lines.push(line);
            } else {
                out.omitted += 1;
            }
        }
        let inner = match (role_name(&node.role).as_str(), name_of(node, false)) {
            ("list" | "table" | "outline" | "grid", Some(name)) => Some(name),
            _ => None,
        };
        let inner = inner.as_deref().or(container);
        for child in &node.children {
            walk(child, inner, filter, full, out, assign);
        }
    }
    walk(root, None, filter, full_text, &mut out, assign);
    out
}

/// The windows of an app, one per line, the chosen one marked.
pub fn windows_text(app: &str, windows: &[&DesktopWindow], chosen: &DesktopWindow) -> String {
    let mut out = format!("{} has {} window{}:", text::clean_to(app, 60), windows.len(), if windows.len() == 1 { "" } else { "s" });
    for w in windows.iter().take(MAX_WINDOWS) {
        let title = if w.title.trim().is_empty() { "(no title)".to_string() } else { format!("\"{}\"", text::clean_to(&w.title, CLIP).replace('"', "'")) };
        let mut marks = Vec::new();
        if w.id == chosen.id {
            marks.push("shown below");
        }
        if w.focused {
            marks.push("focused");
        }
        let marks = if marks.is_empty() { String::new() } else { format!(" ({})", marks.join(", ")) };
        out.push_str(&format!("\n  window {title}{marks}"));
    }
    if windows.len() > MAX_WINDOWS {
        out.push_str(&format!("\n  and {} more.", windows.len() - MAX_WINDOWS));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn node(role: &str, name: &str, children: Vec<Node>) -> Node {
        Node { role: role.into(), name: Some(name.to_string()).filter(|n| !n.is_empty()), child_count: children.len(), enabled: true, children, ..Node::default() }
    }

    fn with_value(mut n: Node, value: &str) -> Node {
        n.value = Some(value.into());
        n
    }

    /// Refs "#r1", "#r2" and so on, in the order they are asked for.
    struct Counter(usize);
    impl Counter {
        fn next(&mut self, _: &Node) -> String {
            self.0 += 1;
            format!("#r{}", self.0)
        }
    }

    fn mac_tree() -> Node {
        node("AXWindow", "Shopping list", vec![
            node("AXToolbar", "", vec![node("AXButton", "Add", vec![]), with_value(node("AXTextField", "Search", vec![]), "milk")]),
            node("AXList", "Items", vec![node("AXRow", "Eggs", vec![node("AXStaticText", "Eggs", vec![])]), node("AXRow", "Bread", vec![])]),
        ])
    }

    #[test]
    fn the_outline_has_a_line_for_each_element_with_role_name_value_and_ref_two_spaces_a_level() {
        let mut counter = Counter(0);
        let out = outline(&mac_tree(), false, &mut |n| counter.next(n));
        assert_eq!(out.lines, [
            "window \"Shopping list\" #r1",
            "  toolbar #r2",
            "    button \"Add\" #r3",
            "    textfield \"Search\" value=\"milk\" #r4",
            "  list \"Items\" #r5",
            "    row \"Eggs\" #r6",
            "      statictext \"Eggs\" #r7",
            "    row \"Bread\" #r8",
        ]);
    }

    #[test]
    fn children_that_are_not_shown_are_counted_on_their_parent() {
        let mut tree = node("AXWindow", "W", vec![]);
        let mut group = node("AXGroup", "", vec![]);
        group.child_count = 12;
        tree.children.push(group);
        tree.child_count = 1;
        let mut counter = Counter(0);
        assert_eq!(outline(&tree, false, &mut |n| counter.next(n)).lines, ["window \"W\" #r1", "  group (12 children) #r2"]);
    }

    #[test]
    fn text_is_cut_at_100_characters_with_its_lines_joined_and_full_text_gives_2000_with_lines_kept() {
        let long = format!("first line\nsecond {}", "x".repeat(200));
        let element = node("AXStaticText", &long, vec![]);
        let mut counter = Counter(0);
        let short = outline(&element, false, &mut |n| counter.next(n)).lines.remove(0);
        let shown = short.split('"').nth(1).unwrap();
        assert_eq!(shown.chars().count(), 100);
        assert!(shown.starts_with("first line second xxx") && shown.ends_with('\u{2026}'), "{shown}");
        let huge = node("AXStaticText", &format!("a\n{}", "y".repeat(5000)), vec![]);
        let full = outline(&huge, true, &mut |n| counter.next(n)).lines.remove(0);
        let body = full.split('"').nth(1).unwrap();
        assert_eq!(body.chars().count(), 2000);
        assert!(body.starts_with("a\nyyy"), "lines are kept");
        let value = with_value(node("AXTextArea", "", vec![]), &"z".repeat(300));
        let line = outline(&value, false, &mut |n| counter.next(n)).lines.remove(0);
        assert_eq!(line.split('"').nth(1).unwrap().chars().count(), 100, "{line}");
    }

    #[test]
    fn a_password_field_shows_its_role_and_name_and_no_value() {
        let mut field = with_value(node("AXTextField", "Password", vec![]), "hunter2");
        field.secure = true;
        let mut counter = Counter(0);
        let tree = node("AXWindow", "Sign in", vec![field.clone()]);
        let lines = outline(&tree, true, &mut |n| counter.next(n)).lines;
        assert_eq!(lines[1], "  textfield \"Password\" #r2");
        assert!(!lines.join("\n").contains("hunter2"));
        let found = find(&tree, &Filter { value: Some("hunter".into()), ..Filter::default() }, true, &mut |n| counter.next(n));
        assert!(found.lines.is_empty(), "a password never matches by value");
        let by_role = find(&tree, &Filter { role: Some("textfield".into()), ..Filter::default() }, true, &mut |n| counter.next(n));
        assert_eq!(by_role.lines, ["textfield \"Password\" #r3"]);
    }

    #[test]
    fn find_lists_matches_with_the_nearest_named_list_and_filters_by_role_name_and_value() {
        let mut counter = Counter(0);
        let by_role = find(&mac_tree(), &Filter { role: Some("row".into()), ..Filter::default() }, false, &mut |n| counter.next(n));
        assert_eq!(by_role.lines, ["row \"Eggs\" in Items #r1", "row \"Bread\" in Items #r2"]);
        let by_name = find(&mac_tree(), &Filter { name: Some("ADD".into()), ..Filter::default() }, false, &mut |n| counter.next(n));
        assert_eq!(by_name.lines, ["button \"Add\" #r3"]);
        let by_value = find(&mac_tree(), &Filter { value: Some("ilk".into()), ..Filter::default() }, false, &mut |n| counter.next(n));
        assert_eq!(by_value.lines, ["textfield \"Search\" value=\"milk\" #r4"]);
        let both = find(&mac_tree(), &Filter { role: Some("AXButton".into()), name: Some("nothing".into()), ..Filter::default() }, false, &mut |n| counter.next(n));
        assert!(both.lines.is_empty() && both.omitted == 0);
        let text = find(&mac_tree(), &Filter { role: Some("row".into()), text: Some("bre".into()), ..Filter::default() }, false, &mut |n| counter.next(n));
        assert_eq!(text.lines, ["row \"Bread\" in Items #r5"]);
    }

    #[test]
    fn find_stops_at_50_lines_and_counts_the_rest_and_gives_no_ref_to_the_rest() {
        let rows: Vec<Node> = (0..73).map(|i| node("AXRow", &format!("Row {i}"), vec![])).collect();
        let tree = node("AXWindow", "W", rows);
        let mut refs = 0;
        let out = find(&tree, &Filter { role: Some("row".into()), ..Filter::default() }, false, &mut |_| {
            refs += 1;
            format!("#r{refs}")
        });
        assert_eq!((out.lines.len(), out.omitted, refs), (50, 23, 50));
    }

    #[test]
    fn the_windows_role_vocabulary_and_a_filter_by_either_name() {
        let pairs = [
            ("Button", "button"), ("CheckBox", "checkbox"), ("RadioButton", "radiobutton"), ("Edit", "textfield"), ("Document", "textarea"),
            ("ComboBox", "combobox"), ("List", "list"), ("ListItem", "row"), ("DataItem", "row"), ("TreeItem", "row"), ("Tree", "outline"),
            ("Table", "table"), ("DataGrid", "table"), ("Hyperlink", "link"), ("MenuItem", "menuitem"), ("Menu", "menu"), ("MenuBar", "menubar"),
            ("Tab", "tabgroup"), ("TabItem", "tab"), ("Text", "statictext"), ("Image", "image"), ("Slider", "slider"), ("Window", "window"),
            ("Group", "group"), ("ToolBar", "toolbar"), ("Pane", "pane"),
        ];
        for (uia, name) in pairs {
            assert_eq!(role_name(uia), name, "{uia}");
        }
        assert_eq!(role_name("AXButton"), "button");
        assert_eq!(role_name("AXStaticText"), "statictext");
        let edit = node("Edit", "Name", vec![]);
        assert!(role_matches(&edit, "textfield") && role_matches(&edit, "edit") && role_matches(&edit, "Edit") && !role_matches(&edit, "button"));
        let mut field = node("AXTextField", "Name", vec![]);
        field.subrole = Some("AXSearchField".into());
        assert!(role_matches(&field, "textfield") && role_matches(&field, "AXTextField") && role_matches(&field, "searchfield"));
    }

    #[test]
    fn the_windows_list_marks_the_shown_and_the_focused_window() {
        let w = |title: &str, id, focused| DesktopWindow { app: "Notes".into(), title: title.into(), id, pid: 5, focused, frame: Default::default(), bundle_id: String::new() };
        let (a, b, c) = (w("Shopping list", 1, true), w("Recipes", 2, false), w("", 3, false));
        let text = windows_text("Notes", &[&a, &b, &c], &b);
        assert_eq!(text, "Notes has 3 windows:\n  window \"Shopping list\" (focused)\n  window \"Recipes\" (shown below)\n  window (no title)");
        assert_eq!(windows_text("Notes", &[&a], &a), "Notes has 1 window:\n  window \"Shopping list\" (shown below, focused)");
    }
}
