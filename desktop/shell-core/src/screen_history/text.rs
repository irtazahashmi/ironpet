//! The text of a window read from its accessibility tree, as `CaptureText.swift` reads it: static text, headings, text areas and
//! fields, without the controls around them. A password field and anything hidden is never read, and the value of a secure field
//! is not even in the tree this module gets.

/// One element, reduced to what the text walk needs. Roles have the `AX` prefix removed.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct ScreenNode {
    pub role: String,
    pub subrole: Option<String>,
    pub title: Option<String>,
    pub value: Option<String>,
    pub description: Option<String>,
    /// For a web area: the page address.
    pub url: Option<String>,
    pub hidden: bool,
    /// A password field. The source never reads its value.
    pub secure: bool,
    pub children: Vec<ScreenNode>,
}

impl ScreenNode {
    pub fn new(role: &str) -> Self {
        Self { role: role.to_string(), ..Self::default() }
    }

    pub fn with_value(role: &str, value: &str) -> Self {
        Self { role: role.to_string(), value: Some(value.to_string()), ..Self::default() }
    }

    pub fn with_children(mut self, children: Vec<ScreenNode>) -> Self {
        self.children = children;
        self
    }

    fn is_secure(&self) -> bool {
        self.secure || self.subrole.as_deref() == Some("SecureTextField") || self.role == "SecureTextField"
    }
}

const CHROME_ROLES: &[&str] = &[
    "Button", "MenuItem", "MenuBar", "MenuBarItem", "Menu", "MenuButton", "PopUpButton", "Toolbar", "TabGroup", "Tab", "RadioButton",
    "RadioGroup", "CheckBox", "Switch", "Slider", "ScrollBar", "Image", "DisclosureTriangle", "ValueIndicator", "Incrementor",
    "Splitter", "ColorWell", "SegmentedControl", "BusyIndicator", "ProgressIndicator", "LevelIndicator", "Handle", "GrowArea",
    "Ruler", "RulerMarker", "Matte", "DockItem", "Dock",
];

const CHROME_SUBROLES: &[&str] = &["Toolbar", "TabButton", "CloseButton", "MinimizeButton", "ZoomButton", "FullScreenButton", "ToggleButton", "Switch"];

const TEXT_ROLES: &[&str] = &["StaticText", "Heading", "TextArea", "TextField", "SearchField", "ComboBox"];

const INPUT_ROLES: &[&str] = &["TextArea", "TextField", "SearchField", "ComboBox"];

/// At most this much text per capture.
pub const MAX_CHARACTERS: usize = 120_000;

/// The lines of a window and the lines among them that came from an input field.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct WindowText {
    pub lines: Vec<String>,
    pub inputs: Vec<String>,
}

fn non_empty(text: &Option<String>) -> Option<&str> {
    text.as_deref().filter(|t| !t.trim().is_empty())
}

pub fn read(root: &ScreenNode) -> WindowText {
    let mut out = WindowText::default();
    let mut size = 0usize;
    walk(root, &mut out, &mut size);
    out
}

fn add(text: Option<&str>, input: bool, out: &mut WindowText, size: &mut usize) {
    let Some(text) = text else { return };
    for piece in text.lines() {
        let line = piece.trim();
        if line.is_empty() || out.lines.last().is_some_and(|last| last == line) || *size >= MAX_CHARACTERS {
            continue;
        }
        out.lines.push(line.to_string());
        if input {
            out.inputs.push(line.to_string());
        }
        *size += line.chars().count() + 1;
    }
}

fn walk(node: &ScreenNode, out: &mut WindowText, size: &mut usize) {
    if node.is_secure() || node.hidden || CHROME_ROLES.contains(&node.role.as_str()) {
        return;
    }
    if node.subrole.as_deref().is_some_and(|s| CHROME_SUBROLES.contains(&s)) {
        return;
    }
    if TEXT_ROLES.contains(&node.role.as_str()) {
        let is_input = INPUT_ROLES.contains(&node.role.as_str());
        if node.role == "Heading" {
            // The value of a heading is its level, so a heading reads by its name.
            let by_value = non_empty(&node.value).filter(|v| v.trim().parse::<i64>().is_err());
            add(non_empty(&node.title).or(non_empty(&node.description)).or(by_value), false, out, size);
            return;
        }
        let text = non_empty(&node.value).or(if is_input { None } else { non_empty(&node.title).or(non_empty(&node.description)) });
        add(text, is_input, out, size);
        return;
    }
    let before = out.lines.len();
    for child in &node.children {
        walk(child, out, size);
    }
    if node.role == "Link" && out.lines.len() == before {
        add(non_empty(&node.title).or(non_empty(&node.description)), false, out, size);
    }
}

/// The first page address of a web area in the tree.
pub fn page_url(root: &ScreenNode) -> Option<String> {
    if root.role == "WebArea" {
        if let Some(url) = root.url.as_deref().filter(|u| !u.is_empty()) {
            return Some(url.to_string());
        }
    }
    root.children.iter().find_map(page_url)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn it_reads_text_and_skips_controls_hidden_nodes_and_password_fields() {
        let mut secure = ScreenNode::with_value("TextField", "hunter2-made-up");
        secure.subrole = Some("SecureTextField".into());
        let mut flagged = ScreenNode::with_value("TextField", "another-made-up-secret");
        flagged.secure = true;
        let mut hidden = ScreenNode::with_value("StaticText", "hidden line");
        hidden.hidden = true;
        let tree = ScreenNode::new("Window").with_children(vec![
            ScreenNode::with_value("StaticText", "Quarterly marmalade budget"),
            ScreenNode::with_value("Button", "Save"),
            hidden,
            secure,
            flagged,
            ScreenNode::new("Group").with_children(vec![ScreenNode::with_value("TextArea", "A draft reply")]),
        ]);
        let text = read(&tree);
        assert_eq!(text.lines, vec!["Quarterly marmalade budget", "A draft reply"]);
        assert_eq!(text.inputs, vec!["A draft reply"]);
    }

    #[test]
    fn a_line_that_repeats_directly_is_kept_once_and_headings_read_by_name() {
        let mut heading = ScreenNode::new("Heading");
        heading.title = Some("Plan".into());
        heading.value = Some("2".into());
        let tree = ScreenNode::new("Window").with_children(vec![
            heading,
            ScreenNode::with_value("StaticText", "same"),
            ScreenNode::with_value("StaticText", "same"),
            ScreenNode::with_value("StaticText", "two\nlines"),
        ]);
        assert_eq!(read(&tree).lines, vec!["Plan", "same", "two", "lines"]);
    }

    #[test]
    fn a_link_with_no_text_inside_names_itself_and_a_web_area_gives_the_address() {
        let mut link = ScreenNode::new("Link");
        link.title = Some("Release notes".into());
        let mut web = ScreenNode::new("WebArea").with_children(vec![link]);
        web.url = Some("https://example.com/notes".into());
        let tree = ScreenNode::new("Window").with_children(vec![web]);
        assert_eq!(read(&tree).lines, vec!["Release notes"]);
        assert_eq!(page_url(&tree).as_deref(), Some("https://example.com/notes"));
    }
}
