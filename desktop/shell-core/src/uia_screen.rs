//! Windows UI Automation control types, mapped to the roles of the screen history text walk (`screen_history::text`), and the page
//! address of a browser window. Pure functions over the `Node` tree the Windows desktop source reads, so they run in the Mac tests too.

use crate::device_tools::desktop::Node;
use crate::screen_history::ScreenNode;

/// The text walk's role for a UI Automation control type name (`Text`, `Edit`, `Hyperlink`...). Controls that only operate the app
/// (buttons, menus, tabs, bars) map to the walk's chrome roles, so their labels are not read as content.
pub fn screen_role(control_type: &str) -> &'static str {
    match control_type {
        "Text" | "ListItem" | "DataItem" | "TreeItem" | "HeaderItem" => "StaticText",
        "Edit" => "TextField",
        "ComboBox" => "ComboBox",
        "Hyperlink" => "Link",
        "Button" | "SplitButton" => "Button",
        "MenuItem" => "MenuItem",
        "Menu" => "Menu",
        "MenuBar" => "MenuBar",
        "ToolBar" | "TitleBar" | "ToolTip" | "AppBar" => "Toolbar",
        "Tab" => "TabGroup",
        "TabItem" => "Tab",
        "RadioButton" => "RadioButton",
        "CheckBox" => "CheckBox",
        "Slider" => "Slider",
        "ScrollBar" => "ScrollBar",
        "Image" | "Separator" => "Image",
        "ProgressBar" => "ProgressIndicator",
        "Spinner" => "Incrementor",
        "Thumb" => "Handle",
        _ => "Group",
    }
}

/// A web address from what a browser shows in its address bar or gives as the value of its page: it has a scheme or looks like
/// `host/path` without spaces. Text with a space is a search, not an address.
pub fn web_address(text: &str) -> Option<String> {
    let text = text.trim();
    if text.is_empty() || text.contains(char::is_whitespace) {
        return None;
    }
    if let Some((scheme, _)) = text.split_once("://") {
        return (!scheme.is_empty() && scheme.chars().all(|c| c.is_ascii_alphanumeric() || c == '+' || c == '-' || c == '.')).then(|| text.to_string());
    }
    // Chrome and Edge leave "https://" off. A bare word with no dot is a search term, not a host.
    let host = text.split(['/', '?', '#']).next().unwrap_or("");
    let host = host.split(':').next().unwrap_or("");
    (host.contains('.') || host == "localhost").then(|| format!("https://{text}"))
}

fn is_address_bar(node: &Node) -> bool {
    if node.role != "Edit" {
        return false;
    }
    let name = node.name.as_deref().unwrap_or("").to_lowercase();
    name.contains("address") || name.contains("search or enter") || name.contains("search with") || name.contains("location")
}

/// The address a browser window shows: the value of its address bar, or of its page document (Chrome and Edge give the page address as
/// the value of the document).
pub fn page_address(root: &Node) -> Option<String> {
    fn find(node: &Node, want_bar: bool) -> Option<String> {
        if !node.secure {
            let is_candidate = if want_bar { is_address_bar(node) } else { node.role == "Document" };
            if is_candidate {
                if let Some(address) = node.value.as_deref().and_then(web_address) {
                    return Some(address);
                }
            }
        }
        node.children.iter().find_map(|child| find(child, want_bar))
    }
    find(root, false).or_else(|| find(root, true))
}

/// The walk's tree for a UI Automation tree. A password field is marked secure and carries no value. A document that holds text (a
/// text editor) reads as a text area, and one that holds a web address is the page, whose children are its content.
pub fn to_screen_node(node: &Node) -> ScreenNode {
    let mut role = screen_role(&node.role);
    let mut url = None;
    let mut value = if node.secure { None } else { node.value.clone() };
    if node.role == "Document" {
        match value.as_deref().and_then(web_address) {
            Some(address) => {
                role = "WebArea";
                url = Some(address);
                value = None;
            }
            None if value.as_deref().is_some_and(|v| !v.trim().is_empty()) && node.children.is_empty() => role = "TextArea",
            None => value = None,
        }
    }
    // A control with children keeps its value to itself unless it is an input: a list item or a group does not repeat its parts.
    if node.role == "ListItem" || node.role == "DataItem" || node.role == "TreeItem" || node.role == "HeaderItem" {
        value = None;
    }
    ScreenNode {
        role: role.to_string(),
        subrole: None,
        title: node.name.clone(),
        value,
        description: None,
        url,
        hidden: false,
        secure: node.secure,
        children: node.children.iter().map(to_screen_node).collect(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::screen_history::text;

    fn node(role: &str, name: Option<&str>, value: Option<&str>, children: Vec<Node>) -> Node {
        Node { role: role.into(), name: name.map(str::to_string), value: value.map(str::to_string), children, ..Node::default() }
    }

    #[test]
    fn text_edits_and_links_are_content_and_controls_are_not() {
        let tree = node(
            "Window",
            Some("Hotels"),
            None,
            vec![
                node("Button", Some("Save"), None, vec![]),
                node("Text", Some("Hotel Aurora 184 EUR per night"), None, vec![]),
                node("Edit", Some("Notes"), Some("Ask about breakfast"), vec![]),
                node("Hyperlink", Some("Release notes"), None, vec![]),
                node("TabItem", Some("Tab one"), None, vec![]),
            ],
        );
        let words = text::read(&to_screen_node(&tree));
        assert_eq!(words.lines, vec!["Hotel Aurora 184 EUR per night", "Ask about breakfast", "Release notes"]);
        assert_eq!(words.inputs, vec!["Ask about breakfast"]);
    }

    #[test]
    fn a_password_field_is_never_read() {
        let mut password = node("Edit", Some("Password"), Some("made-up-secret"), vec![]);
        password.secure = true;
        let tree = node("Window", None, None, vec![node("Text", Some("Sign in"), None, vec![]), password]);
        let words = text::read(&to_screen_node(&tree));
        assert_eq!(words.lines, vec!["Sign in"]);
        assert!(!format!("{:?}", to_screen_node(&tree)).contains("made-up-secret"));
    }

    #[test]
    fn a_list_item_reads_by_its_name_once() {
        let item = node("ListItem", Some("Invoice March"), Some("ignored"), vec![node("Text", Some("Invoice March"), None, vec![])]);
        let words = text::read(&to_screen_node(&node("List", None, None, vec![item])));
        assert_eq!(words.lines, vec!["Invoice March"]);
    }

    #[test]
    fn a_browser_document_with_a_web_address_is_the_page() {
        let page = node("Document", Some("Trip"), Some("https://example.com/hotels"), vec![node("Text", Some("Hotel Aurora"), None, vec![])]);
        let tree = node("Window", None, None, vec![page]);
        let screen = to_screen_node(&tree);
        assert_eq!(text::page_url(&screen).as_deref(), Some("https://example.com/hotels"));
        assert_eq!(text::read(&screen).lines, vec!["Hotel Aurora"]);
        assert_eq!(page_address(&tree).as_deref(), Some("https://example.com/hotels"));
    }

    #[test]
    fn a_text_editor_document_reads_as_text() {
        let editor = node("Document", Some("Text editor"), Some("Shopping list\nmilk"), vec![]);
        assert_eq!(text::read(&to_screen_node(&editor)).lines, vec!["Shopping list", "milk"]);
    }

    #[test]
    fn the_address_bar_gives_the_address_and_a_search_does_not() {
        let bar = |value: &str| node("Window", None, None, vec![node("Edit", Some("Address and search bar"), Some(value), vec![])]);
        assert_eq!(page_address(&bar("example.com/hotels?id=4")).as_deref(), Some("https://example.com/hotels?id=4"));
        assert_eq!(page_address(&bar("https://example.com/a")).as_deref(), Some("https://example.com/a"));
        assert_eq!(page_address(&bar("best hotels in Lisbon")), None);
        assert_eq!(page_address(&bar("hotels")), None);
        let other = node("Window", None, None, vec![node("Edit", Some("Subject"), Some("example.com/x"), vec![])]);
        assert_eq!(page_address(&other), None, "only an address bar is read for it");
    }

    #[test]
    fn a_password_in_the_address_bar_position_is_not_used() {
        let mut bar = node("Edit", Some("Address and search bar"), Some("https://example.com/"), vec![]);
        bar.secure = true;
        assert_eq!(page_address(&node("Window", None, None, vec![bar])), None);
    }
}
