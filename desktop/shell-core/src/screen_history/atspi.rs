//! The Linux reader of screen history, as far as it needs no system call: the AT-SPI role names mapped to the text walk's roles, and a
//! `ScreenSource` over a `Platform`. The real platform (the accessibility bus, X11, logind, `/sys`) is in the app crate. A test gives it
//! a fake one, so the rules here run on every system.
//!
//! - Active window: X11 gives it from `_NET_ACTIVE_WINDOW`, Wayland from the `window:activate` events of the accessibility bus. Neither
//!   walks the desktop. Only a capture the scheduler asks for walks the one active window, with a budget.
//! - A password field (role `PasswordText`) is never read. An app that exposes no tree comes back empty, so the Runner lists it by name.
//! - Without an accessibility bus nothing is read, and `unavailable_reason` says so. The app never changes the system's accessibility
//!   settings to get one.

use std::time::Duration;

use super::{text, FrontApp, InputAges, ScreenNode, ScreenSource, WindowRead};

/// One accessible object, reduced to what the text walk needs. `role` is the AT-SPI role name (`Label`, `Entry`, `PasswordText`).
#[derive(Debug, Clone, PartialEq, Default)]
pub struct AtNode {
    pub role: String,
    pub name: Option<String>,
    /// The content of a text object, from the Text interface. Not read for a password field.
    pub text: Option<String>,
    /// For a web document: its address.
    pub url: Option<String>,
    /// Not showing on screen.
    pub hidden: bool,
    pub children: Vec<AtNode>,
}

impl AtNode {
    pub fn new(role: &str) -> Self {
        Self { role: role.to_string(), ..Self::default() }
    }

    pub fn named(role: &str, name: &str) -> Self {
        Self { role: role.to_string(), name: Some(name.to_string()), ..Self::default() }
    }

    pub fn with_text(role: &str, text: &str) -> Self {
        Self { role: role.to_string(), text: Some(text.to_string()), ..Self::default() }
    }

    pub fn with_children(mut self, children: Vec<AtNode>) -> Self {
        self.children = children;
        self
    }
}

/// The text walk's role for an AT-SPI role name.
pub fn screen_role(role: &str) -> &'static str {
    match role {
        "Label" | "Static" | "Paragraph" | "ListItem" | "TableCell" | "TreeItem" | "Caption" | "Footer" | "Comment" | "Description" | "TableColumnHeader" | "TableRowHeader" => "StaticText",
        "Heading" => "Heading",
        "Entry" | "SpinButton" => "TextField",
        "Text" | "DocumentText" | "DocumentFrame" | "Terminal" | "DocumentEmail" => "TextArea",
        "PasswordText" => "SecureTextField",
        "ComboBox" => "ComboBox",
        "Link" => "Link",
        "DocumentWeb" => "WebArea",
        "PushButton" | "ToggleButton" | "PushButtonMenu" => "Button",
        "MenuItem" | "CheckMenuItem" | "RadioMenuItem" | "TearOffMenuItem" => "MenuItem",
        "Menu" | "PopupMenu" => "Menu",
        "MenuBar" => "MenuBar",
        "ToolBar" | "TitleBar" | "ToolTip" => "Toolbar",
        "PageTabList" => "TabGroup",
        "PageTab" => "Tab",
        "CheckBox" | "Switch" => "CheckBox",
        "RadioButton" => "RadioButton",
        "Slider" => "Slider",
        "ScrollBar" => "ScrollBar",
        "Image" | "Icon" | "Separator" | "Canvas" => "Image",
        "ProgressBar" | "LevelBar" => "ProgressIndicator",
        _ => "Group",
    }
}

/// Whether the platform asks an object of this role for its content through the Text interface, which is one more call per object.
pub fn reads_text_interface(role: &str) -> bool {
    matches!(role, "Text" | "Entry" | "Paragraph" | "Heading" | "DocumentText" | "DocumentFrame" | "DocumentEmail" | "Terminal" | "Label" | "Static" | "TableCell" | "ListItem")
}

/// The walk's tree for an accessible tree. A password field has no text in it, whatever the platform filled in.
pub fn to_screen_node(node: &AtNode) -> ScreenNode {
    let role = screen_role(&node.role);
    let secure = role == "SecureTextField";
    let is_input = matches!(role, "TextField" | "TextArea" | "ComboBox");
    let content = if secure { None } else { node.text.clone() };
    // A text object reads by its content. A label reads by its name, and by its content when it has no name.
    let (title, value) = if is_input {
        (None, content.or_else(|| if role == "ComboBox" { node.name.clone() } else { None }))
    } else {
        (node.name.clone().filter(|n| !n.trim().is_empty()).or(content), None)
    };
    ScreenNode {
        role: role.to_string(),
        subrole: None,
        title,
        value,
        description: None,
        url: node.url.clone(),
        hidden: node.hidden,
        secure,
        children: node.children.iter().map(to_screen_node).collect(),
    }
}

/// The window in front, as the platform names it.
#[derive(Debug, Clone, PartialEq)]
pub struct Front {
    pub app_id: String,
    pub app_name: String,
    pub title: String,
    /// What the platform needs to find the window again (the bus name and path of its accessible object, or the X window).
    pub handle: String,
}

/// The system calls the source needs.
pub trait Platform: Send + Sync {
    /// Why nothing can be read: no accessibility bus. `None` when there is one.
    fn bus_problem(&self) -> Option<String>;
    /// The window in front. Cheap: it is asked once a second.
    fn front(&self) -> Option<Front>;
    /// The tree of that window, within the budget. `None` when the app exposes no tree or does not answer.
    fn read(&self, front: &Front, elements: usize, time: Duration) -> Option<AtNode>;
    fn locked(&self) -> bool;
    /// Seconds since the last input, where the system says (the X11 screen saver extension). `None` on Wayland.
    fn idle_seconds(&self) -> Option<f64>;
    /// `(on battery, battery saver)`.
    fn power(&self) -> (bool, bool);
}

const ELEMENTS: usize = 4000;
const TIME: Duration = Duration::from_millis(1500);

pub struct AtspiSource<P: Platform> {
    platform: P,
}

impl<P: Platform> AtspiSource<P> {
    pub fn new(platform: P) -> Self {
        Self { platform }
    }

    pub fn power(&self) -> (bool, bool) {
        self.platform.power()
    }
}

impl<P: Platform> ScreenSource for AtspiSource<P> {
    fn trusted(&self) -> bool {
        self.platform.bus_problem().is_none()
    }

    fn unavailable_reason(&self) -> Option<String> {
        self.platform.bus_problem()
    }

    fn locked(&self) -> bool {
        self.platform.locked()
    }

    fn frontmost(&self) -> Option<FrontApp> {
        self.platform.front().map(|f| FrontApp { bundle_id: f.app_id, name: f.app_name })
    }

    fn front_title(&self) -> Option<String> {
        self.platform.front().map(|f| f.title)
    }

    fn input_ages(&self) -> InputAges {
        InputAges { key: self.platform.idle_seconds(), scroll: None, click: None }
    }

    fn read_focused_window(&self, app: &FrontApp) -> Option<WindowRead> {
        let front = self.platform.front()?;
        if front.app_id != app.bundle_id {
            // Another app came to the front since the pass began.
            return None;
        }
        // An app with no tree comes back empty, so it is listed as not readable.
        let tree = self.platform.read(&front, ELEMENTS, TIME);
        let root = tree.as_ref().map_or_else(|| ScreenNode::new("Window"), to_screen_node);
        let url = text::page_url(&root);
        Some(WindowRead { app: app.clone(), title: Some(front.title), url, root })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::screen_history::{Host, Privacy, Runner, SendError};
    use std::sync::Mutex;

    struct Fake {
        bus: Option<String>,
        front: Mutex<Option<Front>>,
        tree: Mutex<Option<AtNode>>,
        reads: Mutex<usize>,
    }

    impl Platform for std::sync::Arc<Fake> {
        fn bus_problem(&self) -> Option<String> {
            self.bus.clone()
        }
        fn front(&self) -> Option<Front> {
            self.front.lock().unwrap().clone()
        }
        fn read(&self, _: &Front, _: usize, _: Duration) -> Option<AtNode> {
            *self.reads.lock().unwrap() += 1;
            self.tree.lock().unwrap().clone()
        }
        fn locked(&self) -> bool {
            false
        }
        fn idle_seconds(&self) -> Option<f64> {
            None
        }
        fn power(&self) -> (bool, bool) {
            (false, false)
        }
    }

    fn fake(bus: Option<&str>, app: &str, name: &str, title: &str, tree: Option<AtNode>) -> std::sync::Arc<Fake> {
        std::sync::Arc::new(Fake {
            bus: bus.map(str::to_string),
            front: Mutex::new(Some(Front { app_id: app.into(), app_name: name.into(), title: title.into(), handle: "h".into() })),
            tree: Mutex::new(tree),
            reads: Mutex::new(0),
        })
    }

    #[derive(Clone, Default)]
    struct Taken(std::sync::Arc<Mutex<Vec<String>>>);

    impl Host for Taken {
        fn send(&self, batch: &[crate::screen_history::Capture], _: &[crate::screen_history::ActiveSpan]) -> Result<(), SendError> {
            for c in batch {
                self.0.lock().unwrap().extend(c.lines.iter().cloned());
            }
            Ok(())
        }
    }

    fn run(platform: &std::sync::Arc<Fake>, seconds: u64) -> (Taken, crate::screen_history::Stats) {
        let taken = Taken::default();
        let mut runner = Runner::new(AtspiSource::new(platform.clone()), taken.clone(), Privacy::default());
        for t in 0..seconds {
            runner.tick(t as f64, 1_800_000_000 + t, "2027-01-15T08:00:00Z");
        }
        (taken, runner.stats())
    }

    // S8
    #[test]
    fn a_session_without_an_accessibility_bus_reads_nothing_and_says_why() {
        let platform = fake(Some("This session has no accessibility bus, so no window text can be read."), "firefox", "Firefox", "Trip", Some(AtNode::named("Label", "Hotel")));
        let (taken, stats) = run(&platform, 30);
        assert_eq!(*platform.reads.lock().unwrap(), 0);
        assert!(taken.0.lock().unwrap().is_empty());
        assert_eq!(stats.summary(1_800_000_030), "This session has no accessibility bus, so no window text can be read.");
    }

    // S8
    #[test]
    fn an_app_that_exposes_no_tree_sends_nothing_and_is_listed_by_name() {
        let platform = fake(None, "org.example.canvas", "Canvas", "Drawing", None);
        let (taken, stats) = run(&platform, 15);
        assert!(taken.0.lock().unwrap().is_empty());
        assert_eq!(stats.unreadable_apps(1_800_000_020), vec!["Canvas"]);
    }

    // S1
    #[test]
    fn the_text_of_the_window_in_front_is_read_and_a_password_field_never() {
        let tree = AtNode::new("Frame").with_children(vec![
            AtNode::named("PushButton", "Save"),
            AtNode::named("Label", "Hotel Aurora 184 EUR per night"),
            AtNode::with_text("Paragraph", "Breakfast is included"),
            AtNode::with_text("Entry", "Ask about parking"),
            AtNode { role: "PasswordText".into(), text: Some("made-up-secret".into()), name: Some("Password".into()), ..AtNode::default() },
            AtNode { hidden: true, ..AtNode::named("Label", "behind another tab") },
        ]);
        let platform = fake(None, "org.example.hotels", "Hotels", "Hotel Aurora", Some(tree.clone()));
        let (taken, _) = run(&platform, 15);
        let lines = taken.0.lock().unwrap().clone();
        assert_eq!(lines, vec!["Hotel Aurora 184 EUR per night", "Breakfast is included", "Ask about parking"]);
        assert!(!lines.iter().any(|l| l.contains("made-up-secret")));
    }

    // S3
    #[test]
    fn a_password_manager_and_a_polkit_prompt_are_never_read() {
        for (app, title) in [("keepassxc", "Database"), ("seahorse", "Keys"), ("polkit-gnome-authentication-agent-1", "Authenticate")] {
            let platform = fake(None, app, app, title, Some(AtNode::new("Frame").with_children(vec![AtNode::named("Label", "made-up secret entry")])));
            let (taken, _) = run(&platform, 15);
            assert_eq!(*platform.reads.lock().unwrap(), 0, "{app} is not even walked");
            assert!(taken.0.lock().unwrap().is_empty());
        }
    }

    // S3
    #[test]
    fn a_private_browser_window_is_read_to_nothing() {
        let tree = AtNode::new("Frame").with_children(vec![AtNode { url: Some("https://example.com/x".into()), ..AtNode::new("DocumentWeb") }.with_children(vec![AtNode::named("Label", "made-up private page")])]);
        let platform = fake(None, "firefox", "Firefox", "Shopping - Private Browsing", Some(tree));
        let (taken, _) = run(&platform, 15);
        assert!(taken.0.lock().unwrap().is_empty());
    }

    #[test]
    fn a_web_document_gives_the_page_and_its_address() {
        let tree = AtNode::new("Frame").with_children(vec![AtNode { url: Some("https://example.com/hotels".into()), ..AtNode::new("DocumentWeb") }
            .with_children(vec![AtNode::with_text("Paragraph", "Hotel Aurora 184 EUR per night")])]);
        let platform = fake(None, "firefox", "Firefox", "Hotels", Some(tree));
        let source = AtspiSource::new(platform);
        let read = source.read_focused_window(&FrontApp { bundle_id: "firefox".into(), name: "Firefox".into() }).unwrap();
        assert_eq!(read.url.as_deref(), Some("https://example.com/hotels"));
        assert_eq!(text::read(&read.root).lines, vec!["Hotel Aurora 184 EUR per night"]);
    }

    #[test]
    fn a_window_that_changed_hands_during_the_pass_is_not_read() {
        let platform = fake(None, "firefox", "Firefox", "Hotels", Some(AtNode::new("Frame")));
        let source = AtspiSource::new(platform);
        assert!(source.read_focused_window(&FrontApp { bundle_id: "gedit".into(), name: "Text Editor".into() }).is_none());
    }
}
