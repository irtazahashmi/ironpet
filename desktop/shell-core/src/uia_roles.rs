//! UI Automation control types as the Swift side reads them. `CaptureText` and `ReplyDraft.conversation` decide what a window says by
//! the role names Accessibility gives on a Mac, without the `AX` prefix (`StaticText`, `TextArea`, `TextField`, `WebArea`,
//! `SecureTextField`, `Link`, `Heading`). A Windows tree with the names UI Automation uses (`Text`, `Edit`, `Document`) would read as no
//! text at all, so every node goes through this map before it is sent to the server.
//!
//! The roles the Swift code treats in a special way:
//! - text, whose own value or name is content: `StaticText`, `Heading`, `TextArea`, `TextField`, `SearchField`, `ComboBox`
//! - input, whose text is what the user typed and not part of the conversation: `TextArea`, `TextField`, `SearchField`, `ComboBox`
//! - chrome, dropped with everything inside: `Button`, `MenuItem`, `Menu`, `MenuBar`, `Toolbar`, `TabGroup`, `Tab`, `RadioButton`,
//!   `CheckBox`, `Switch`, `Slider`, `ScrollBar`, `Image`, `Incrementor`, `Splitter`, `ProgressIndicator`, `Handle` and others
//! - landmarks and live regions, which mark text that is not the conversation (`LandmarkNavigation`, `LandmarkBanner`,
//!   `LandmarkComplementary`, `ApplicationStatus`, `ApplicationAlert`, `ApplicationLog`, and `aria-live` other than off)
//! - `WebArea` with a page address, from which the server reads the address of the page
//! - `SecureTextField`, whose value is never read, here or there
//!
//! This module is pure: the Windows source fills `UiaNode` and tests fill it by hand.

use serde_json::{json, Map, Value};

/// How many elements of a window go to the server. The same budget as the Mac's background capture.
pub const MAX_NODES: usize = 6_000;
/// The deepest nesting that is kept.
pub const MAX_DEPTH: usize = 80;
/// The longest value or name of one element that is sent. A field with more than this is a document, and the first part says enough.
pub const MAX_TEXT: usize = 8_000;
/// The most text, in characters, that one tree carries. The compose route takes a body of 1 MiB, and 6,000 elements of 8,000 characters
/// would not fit. It is the Mac's `CaptureText.maxCharacters`: a window with more is a log or a document.
pub const MAX_TREE_TEXT: usize = 120_000;
/// An edit control up to this high (in device independent pixels, 96 to the inch) is a single line, as a search box or a form field is.
/// A message box of a chat app or a mail body is taller.
pub const SINGLE_LINE_DIP: f64 = 32.0;

/// One element as the Windows source reads it.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct UiaNode {
    /// The control type name (`Button`, `Edit`, `Text`, `Document`, `Group`, `Pane`, `Window`, ...), as `control_type_name` makes it.
    pub control: String,
    pub name: Option<String>,
    /// The Value pattern's value. Never set for a password field.
    pub value: Option<String>,
    pub secure: bool,
    pub focused: bool,
    /// The height in device independent pixels, when the element has a bounding rectangle.
    pub height_dip: Option<f64>,
    /// The ARIA role a browser reports (`navigation`, `banner`, `complementary`, `alert`, `log`, `status`, ...).
    pub aria_role: Option<String>,
    /// The live setting of a web element, `polite` or `assertive`. Nothing for `off`.
    pub live: Option<String>,
    pub children: Vec<UiaNode>,
}

/// The Mac's role name for a control type, and a subrole when the ARIA role gives one.
pub fn ax_role(node: &UiaNode) -> (&'static str, Option<&'static str>) {
    if node.secure {
        return ("SecureTextField", None);
    }
    if let Some(subrole) = aria_subrole(node.aria_role.as_deref()) {
        // A landmark or live region keeps the role of its control type, and the subrole marks it as not conversation.
        return (control_role(&node.control, node), Some(subrole));
    }
    (control_role(&node.control, node), None)
}

fn control_role(control: &str, node: &UiaNode) -> &'static str {
    match control {
        "Button" | "SplitButton" => "Button",
        "CheckBox" => "CheckBox",
        "RadioButton" => "RadioButton",
        "ComboBox" => "ComboBox",
        "Edit" => {
            if node.height_dip.is_some_and(|h| h <= SINGLE_LINE_DIP) { "TextField" } else { "TextArea" }
        }
        "Hyperlink" => "Link",
        "Image" => "Image",
        "Text" => "StaticText",
        "Document" => {
            if page_address(node).is_some() { "WebArea" } else { "Group" }
        }
        "List" => "List",
        "ListItem" | "DataItem" | "TreeItem" => "Group",
        "Menu" => "Menu",
        "MenuBar" => "MenuBar",
        "MenuItem" => "MenuItem",
        "ProgressBar" => "ProgressIndicator",
        "ScrollBar" => "ScrollBar",
        "Slider" => "Slider",
        "Spinner" => "Incrementor",
        // Bars of controls: the title bar, the tool bar, the status bar, column headers and the app bar hold labels, not content.
        "StatusBar" | "ToolBar" | "TitleBar" | "AppBar" | "Header" | "HeaderItem" => "Toolbar",
        "Tab" => "TabGroup",
        "TabItem" => "Tab",
        "ToolTip" => "Group",
        "Tree" => "Outline",
        "Thumb" => "Handle",
        "Table" | "DataGrid" => "Table",
        "Separator" => "Splitter",
        "Window" => "Window",
        // Group, Pane, Custom, Calendar, SemanticZoom and anything this build does not know.
        _ => "Group",
    }
}

fn aria_subrole(aria: Option<&str>) -> Option<&'static str> {
    match aria?.to_ascii_lowercase().as_str() {
        "navigation" => Some("LandmarkNavigation"),
        "banner" => Some("LandmarkBanner"),
        "complementary" => Some("LandmarkComplementary"),
        "status" => Some("ApplicationStatus"),
        "alert" => Some("ApplicationAlert"),
        "log" => Some("ApplicationLog"),
        // A tooltip is text that shows while the pointer is over something, not a message.
        "tooltip" => Some("ApplicationStatus"),
        _ => None,
    }
}

/// The address a browser's page element reports as its value. Chrome, Edge and Firefox give the page address as the value of the
/// `Document` element of the page.
pub fn page_address(node: &UiaNode) -> Option<&str> {
    if node.control != "Document" {
        return None;
    }
    let value = node.value.as_deref()?.trim();
    let lower = value.to_ascii_lowercase();
    (lower.starts_with("http://") || lower.starts_with("https://")).then_some(value)
}

/// A tree as the compose route reads it, and the first page address in it.
#[derive(Debug, Clone, PartialEq)]
pub struct Wire {
    pub tree: Value,
    pub url: Option<String>,
    /// How many elements went into `tree`.
    pub nodes: usize,
}

/// Turns the tree into the JSON the compose route takes: `{role, subrole?, title?, value?, url?, focused?, aria_live?, children}`. A
/// password field has neither a name nor a value. An element's name is its `title`, as the Mac's `AXTitle` is.
pub fn to_wire(root: &UiaNode) -> Wire {
    let mut budget = MAX_NODES;
    let mut chars = MAX_TREE_TEXT;
    let mut url = None;
    let tree = node_json(root, 0, &mut budget, &mut chars, &mut url).unwrap_or_else(|| json!({"role": "Window"}));
    Wire { tree, url, nodes: MAX_NODES - budget }
}

/// `text` cut to `MAX_TEXT` and to what is left of the tree's text, which it uses up.
fn take(text: &str, chars: &mut usize) -> String {
    let kept: String = text.chars().take(MAX_TEXT.min(*chars)).collect();
    *chars -= kept.chars().count();
    kept
}

fn node_json(node: &UiaNode, depth: usize, budget: &mut usize, chars: &mut usize, url: &mut Option<String>) -> Option<Value> {
    if *budget == 0 {
        return None;
    }
    *budget -= 1;
    let (role, subrole) = ax_role(node);
    let mut object = Map::new();
    object.insert("role".into(), role.into());
    if let Some(subrole) = subrole {
        object.insert("subrole".into(), subrole.into());
    }
    if node.secure {
        // Neither the name nor the value of a password field leaves the app.
        if node.focused {
            object.insert("focused".into(), true.into());
        }
        object.insert("children".into(), Value::Array(Vec::new()));
        return Some(Value::Object(object));
    }
    if let Some(address) = page_address(node) {
        if url.is_none() {
            *url = Some(address.to_string());
        }
        object.insert("url".into(), address.into());
    } else if let Some(value) = node.value.as_deref().filter(|v| !v.is_empty()) {
        let kept = take(value, chars);
        if !kept.is_empty() {
            object.insert("value".into(), kept.into());
        }
    }
    if let Some(name) = node.name.as_deref().filter(|n| !n.trim().is_empty()) {
        let kept = take(name, chars);
        if !kept.is_empty() {
            object.insert("title".into(), kept.into());
        }
    }
    if node.focused {
        object.insert("focused".into(), true.into());
    }
    if let Some(live) = node.live.as_deref().filter(|l| !l.is_empty() && !l.eq_ignore_ascii_case("off")) {
        object.insert("aria_live".into(), live.to_ascii_lowercase().into());
    }
    let mut children = Vec::new();
    if depth < MAX_DEPTH {
        for child in &node.children {
            match node_json(child, depth + 1, budget, chars, url) {
                Some(value) => children.push(value),
                None => break,
            }
        }
    }
    object.insert("children".into(), Value::Array(children));
    Some(Value::Object(object))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn node(control: &str) -> UiaNode {
        UiaNode { control: control.into(), ..Default::default() }
    }

    fn named(control: &str, name: &str) -> UiaNode {
        UiaNode { name: Some(name.into()), ..node(control) }
    }

    fn role(node: &UiaNode) -> &'static str {
        ax_role(node).0
    }

    #[test]
    fn the_control_types_that_hold_text_get_the_roles_the_swift_side_reads_as_text() {
        assert_eq!(role(&node("Text")), "StaticText");
        assert_eq!(role(&node("Hyperlink")), "Link");
        assert_eq!(role(&node("ComboBox")), "ComboBox");
        let tall = UiaNode { height_dip: Some(60.0), ..node("Edit") };
        let short = UiaNode { height_dip: Some(24.0), ..node("Edit") };
        let unknown = node("Edit");
        assert_eq!(role(&tall), "TextArea", "a message box is a text area");
        assert_eq!(role(&short), "TextField", "a search box is a single line");
        assert_eq!(role(&unknown), "TextArea", "without a size an edit is a text area, so it is not shortened to one line");
    }

    #[test]
    fn controls_are_chrome_and_containers_are_groups() {
        for (control, ax) in [
            ("Button", "Button"),
            ("SplitButton", "Button"),
            ("CheckBox", "CheckBox"),
            ("RadioButton", "RadioButton"),
            ("MenuItem", "MenuItem"),
            ("MenuBar", "MenuBar"),
            ("ToolBar", "Toolbar"),
            ("TitleBar", "Toolbar"),
            ("StatusBar", "Toolbar"),
            ("Tab", "TabGroup"),
            ("TabItem", "Tab"),
            ("Image", "Image"),
            ("ScrollBar", "ScrollBar"),
            ("Slider", "Slider"),
            ("ProgressBar", "ProgressIndicator"),
            ("Group", "Group"),
            ("Pane", "Group"),
            ("Custom", "Group"),
            ("ListItem", "Group"),
            ("List", "List"),
            ("Window", "Window"),
            ("Control99999", "Group"),
        ] {
            assert_eq!(role(&node(control)), ax, "{control}");
        }
    }

    #[test]
    fn a_password_field_is_secure_with_no_name_and_no_value() {
        let password = UiaNode { secure: true, focused: true, name: Some("Password".into()), value: Some("hunter2".into()), ..node("Edit") };
        assert_eq!(ax_role(&password), ("SecureTextField", None));
        let wire = to_wire(&UiaNode { children: vec![password], ..node("Window") });
        let field = &wire.tree["children"][0];
        assert_eq!(field["role"], "SecureTextField");
        assert_eq!(field["focused"], true);
        assert!(field.get("value").is_none() && field.get("title").is_none(), "{field}");
        assert!(!wire.tree.to_string().contains("hunter2"));
        assert!(!wire.tree.to_string().contains("Password"));
    }

    #[test]
    fn a_browsers_document_is_a_web_area_with_the_address_and_other_documents_are_groups() {
        let page = UiaNode { value: Some("https://mail.example.test/inbox".into()), name: Some("Inbox".into()), ..node("Document") };
        assert_eq!(role(&page), "WebArea");
        let wire = to_wire(&UiaNode { children: vec![page], ..node("Window") });
        assert_eq!(wire.url.as_deref(), Some("https://mail.example.test/inbox"));
        assert_eq!(wire.tree["children"][0]["role"], "WebArea");
        assert_eq!(wire.tree["children"][0]["url"], "https://mail.example.test/inbox");
        assert!(wire.tree["children"][0].get("value").is_none(), "the address is not text of the page");
        // A document of a word processor has no address.
        let text = UiaNode { value: Some("Quarterly plan".into()), ..node("Document") };
        assert_eq!(role(&text), "Group");
        assert_eq!(to_wire(&text).url, None);
        // A page address that is not a web address is no address either.
        let file = UiaNode { value: Some("file:///C:/notes.txt".into()), ..node("Document") };
        assert_eq!(role(&file), "Group");
    }

    #[test]
    fn landmarks_and_live_regions_are_marked_as_not_conversation() {
        for (aria, subrole) in [
            ("navigation", "LandmarkNavigation"),
            ("banner", "LandmarkBanner"),
            ("complementary", "LandmarkComplementary"),
            ("status", "ApplicationStatus"),
            ("alert", "ApplicationAlert"),
            ("log", "ApplicationLog"),
        ] {
            let landmark = UiaNode { aria_role: Some(aria.into()), ..node("Group") };
            assert_eq!(ax_role(&landmark), ("Group", Some(subrole)), "{aria}");
        }
        let main = UiaNode { aria_role: Some("main".into()), ..node("Group") };
        assert_eq!(ax_role(&main), ("Group", None));
        let polite = UiaNode { live: Some("Polite".into()), ..node("Group") };
        let off = UiaNode { live: Some("off".into()), ..node("Group") };
        let wire = to_wire(&UiaNode { children: vec![polite, off], ..node("Window") });
        assert_eq!(wire.tree["children"][0]["aria_live"], "polite");
        assert!(wire.tree["children"][1].get("aria_live").is_none());
    }

    #[test]
    fn the_name_of_an_element_is_its_title_and_the_value_stays_the_value() {
        let message = UiaNode { value: None, ..named("Text", "Can you send the slides?") };
        let boxed = UiaNode { value: Some("On it".into()), focused: true, height_dip: Some(80.0), ..named("Edit", "Message to Ana") };
        let wire = to_wire(&UiaNode { children: vec![message, boxed], ..node("Window") });
        assert_eq!(wire.tree["children"][0]["role"], "StaticText");
        assert_eq!(wire.tree["children"][0]["title"], "Can you send the slides?");
        let field = &wire.tree["children"][1];
        assert_eq!((field["role"].as_str(), field["value"].as_str(), field["title"].as_str()), (Some("TextArea"), Some("On it"), Some("Message to Ana")));
        assert_eq!(field["focused"], true);
    }

    #[test]
    fn the_text_of_a_tree_is_cut_so_the_body_stays_under_the_servers_limit() {
        let long = "x".repeat(MAX_TEXT);
        let rows = (MAX_TREE_TEXT / MAX_TEXT) + 10;
        let big = UiaNode { children: (0..rows).map(|_| named("Text", &long)).collect(), ..node("Window") };
        let wire = to_wire(&big);
        let kept: usize = wire.tree["children"].as_array().unwrap().iter().filter_map(|c| c["title"].as_str()).map(|t| t.chars().count()).sum();
        assert_eq!(kept, MAX_TREE_TEXT, "the text of the whole tree is capped");
        assert!(wire.tree.to_string().len() < 1 << 20, "the body fits the server's 1 MiB limit");
    }

    #[test]
    fn the_tree_is_cut_to_the_budget_and_the_depth() {
        let many = UiaNode { children: (0..MAX_NODES + 100).map(|i| named("Text", &format!("line {i}"))).collect(), ..node("Window") };
        let wire = to_wire(&many);
        assert_eq!(wire.nodes, MAX_NODES);
        assert_eq!(wire.tree["children"].as_array().unwrap().len(), MAX_NODES - 1, "the window counts as one element");
        let mut deep = named("Text", "bottom");
        for _ in 0..MAX_DEPTH + 30 {
            deep = UiaNode { children: vec![deep], ..node("Group") };
        }
        let wire = to_wire(&deep);
        let mut level = &wire.tree;
        let mut depth = 0;
        while let Some(next) = level["children"].as_array().and_then(|c| c.first()) {
            level = next;
            depth += 1;
        }
        assert!(depth <= MAX_DEPTH, "{depth}");
        let long = UiaNode { value: Some("x".repeat(MAX_TEXT + 500)), ..node("Edit") };
        assert_eq!(to_wire(&long).tree["value"].as_str().unwrap().chars().count(), MAX_TEXT);
    }
}
