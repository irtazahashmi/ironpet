//! Which computer a file, a folder or a link is on, and what the app does about it. The server sends paths that are words on its own
//! computer. When the server is on this computer such a path is a path here. When it is on another computer, the app never hands it to
//! a local program: it fetches a copy through the API or says that the file is on the server.

/// What the app was asked to open.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FileTarget<'a> {
    /// A file or folder the server named, with nothing in the API that serves its bytes.
    ServerPath(&'a str),
    /// A read-only file the API serves at `route`. `path` is its place on the server, which is a path here only on the same computer.
    ServerRecord { path: &'a str, route: &'a str },
    /// A web address or a sign-in page. The browser is on the computer in front of the person, whichever computer the server is on.
    Url(&'a str),
}

/// What to do with a target.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Open {
    /// Hand this path to the system opener on this computer.
    Local(String),
    /// Download the route into the app's own temp folder, then open the copy.
    Fetch(String),
    /// Run nothing. Show this text with a Copy path button.
    OnServer(OnServer),
    /// Hand this address to the browser on this computer.
    Browser(String),
}

/// The message for a file that stays on the server.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OnServer {
    pub text: String,
    pub path: String,
}

/// The one place that decides. `same_computer` is `Pairing::is_same_computer()`.
pub fn decide(target: FileTarget<'_>, same_computer: bool, server_name: &str) -> Open {
    match target {
        FileTarget::Url(url) => Open::Browser(url.to_string()),
        FileTarget::ServerPath(path) | FileTarget::ServerRecord { path, .. } if same_computer => Open::Local(path.to_string()),
        FileTarget::ServerRecord { route, .. } => Open::Fetch(route.to_string()),
        FileTarget::ServerPath(path) => Open::OnServer(on_server(path, server_name)),
    }
}

/// "This file is on <server name>: <path>".
pub fn on_server(path: &str, server_name: &str) -> OnServer {
    OnServer {
        text: format!("This file is on {}: {path}", server_label(server_name)),
        path: path.to_string(),
    }
}

/// A line under a field that takes a folder or path the server uses, such as a chat's project folder. `None` when the server is on this
/// computer, where the path is also a path here.
pub fn path_field_hint(same_computer: bool, server_name: &str) -> Option<String> {
    (!same_computer).then(|| format!("These folders are on {}, not on this computer.", server_label(server_name)))
}

/// A label for a field that takes a path the server uses: "Project" becomes "Project on <server name>" for a server elsewhere.
pub fn path_field_label(label: &str, same_computer: bool, server_name: &str) -> String {
    if same_computer {
        label.to_string()
    } else {
        format!("{label} on {}", server_label(server_name))
    }
}

fn server_label(server_name: &str) -> &str {
    let name = server_name.trim();
    if name.is_empty() {
        "the server"
    } else {
        name
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_path_on_the_same_computer_is_opened_here() {
        assert_eq!(decide(FileTarget::ServerPath("/Users/me/.ironpet/settings.json"), true, "Mac"), Open::Local("/Users/me/.ironpet/settings.json".into()));
        let record = FileTarget::ServerRecord { path: "/a/script.js", route: "/v1/x" };
        assert_eq!(decide(record, true, "Mac"), Open::Local("/a/script.js".into()));
    }

    #[test]
    fn a_path_on_another_computer_is_never_opened_here() {
        let Open::OnServer(on) = decide(FileTarget::ServerPath("C:\\Users\\me\\a.json"), false, "Office PC") else { panic!("not on the server") };
        assert_eq!(on.text, "This file is on Office PC: C:\\Users\\me\\a.json");
        assert_eq!(on.path, "C:\\Users\\me\\a.json");
        let Open::OnServer(unnamed) = decide(FileTarget::ServerPath("/a"), false, " ") else { panic!() };
        assert_eq!(unnamed.text, "This file is on the server: /a");
    }

    #[test]
    fn a_file_the_api_serves_is_fetched_when_the_server_is_elsewhere() {
        let record = FileTarget::ServerRecord { path: "/a/script.js", route: "/v1/dashboards/d/script" };
        assert_eq!(decide(record, false, "Mac"), Open::Fetch("/v1/dashboards/d/script".into()));
    }

    #[test]
    fn a_link_goes_to_the_browser_here_whichever_computer_the_server_is_on() {
        for same in [true, false] {
            assert_eq!(decide(FileTarget::Url("https://example.com/x"), same, "Mac"), Open::Browser("https://example.com/x".into()));
        }
    }

    #[test]
    fn a_path_field_says_where_its_folders_are_only_for_a_server_elsewhere() {
        assert_eq!(path_field_hint(true, "Mac"), None);
        assert_eq!(path_field_hint(false, "Office PC").as_deref(), Some("These folders are on Office PC, not on this computer."));
        assert_eq!(path_field_label("Project", true, "Mac"), "Project");
        assert_eq!(path_field_label("Project", false, "Office PC"), "Project on Office PC");
        assert_eq!(path_field_label("Project", false, ""), "Project on the server");
    }
}
