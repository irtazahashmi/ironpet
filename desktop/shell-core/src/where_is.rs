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

/// The most bytes of one picture the server sends for a chat image, the same as `RemoteFilePreview.maxImageBytes` and an attachment.
pub const MAX_IMAGE_BYTES: u64 = 20 << 20;

/// The path a chat link or image names when it is a file on the server's computer: an absolute path (`/Users/x/a.png`,
/// `C:\\Users\\x\\a.png`), a path under the home folder (`~/a.png`) or a `file:` address of one. A web address, a relative path and
/// anything else is not.
pub fn server_file(link: &str) -> Option<String> {
    let link = link.trim();
    if let Some(rest) = link.strip_prefix("file://") {
        let rest = rest.strip_prefix("localhost").unwrap_or(rest);
        let path = percent_decode(rest);
        // `file:///C:/x` carries a slash before the drive letter.
        let path = match path.as_bytes() {
            [b'/', drive, b':', ..] if drive.is_ascii_alphabetic() => path[1..].to_string(),
            _ => path,
        };
        return server_file(&path).filter(|p| !p.starts_with("file:"));
    }
    let bytes = link.as_bytes();
    let absolute = (link.starts_with('/') && !link.starts_with("//")) || link.starts_with("~/");
    let drive = bytes.len() > 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' && (bytes[2] == b'\\' || bytes[2] == b'/');
    (absolute || drive).then(|| link.to_string())
}

fn percent_decode(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(value) = u8::from_str_radix(&text[i + 1..i + 3], 16) {
                out.push(value);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// True when a path looks like a file and not a folder: its last part has an extension. The preview route refuses folders, so a
/// path without one is left to the notice that says where it is.
pub fn looks_like_file(path: &str) -> bool {
    let name = path.trim_end_matches(['/', '\\']).rsplit(['/', '\\']).next().unwrap_or("");
    name.rfind('.').is_some_and(|dot| dot > 0 && dot + 1 < name.len()) && !path.ends_with(['/', '\\'])
}

/// The route that sends a file of the server's computer (`GET /v1/files/preview?path=`). Every character but the unreserved ones and `/`
/// is escaped, so a `+` or `&` in a name reaches the server as it is.
pub fn preview_route(path: &str) -> String {
    let mut out = String::from("/v1/files/preview?path=");
    for byte in path.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' | b'/' => out.push(byte as char),
            _ => out.push_str(&format!("%{byte:02X}")),
        }
    }
    out
}

/// Where a picture of a chat message comes from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ImageSource {
    /// A file on this computer, which is also the server's.
    Local(String),
    /// A file on the server's computer, which the app asks for at this route.
    Fetch(String),
}

/// Which picture a chat shows for an image address, or none for an address that is not a file on the server (a web address stays a link).
pub fn image_source(src: &str, same_computer: bool) -> Option<ImageSource> {
    let path = server_file(src)?;
    Some(if same_computer { ImageSource::Local(path) } else { ImageSource::Fetch(preview_route(&path)) })
}

/// What the chat shows under a message when the server refuses a file or cannot send it: the reason the server gave (too large, a key or
/// `.env` file, missing), or a line of our own when it did not answer.
pub fn file_error_text(error: &crate::client::ClientError) -> String {
    use crate::client::ClientError;
    match error {
        ClientError::Api { message, .. } if !message.trim().is_empty() => message.trim().to_string(),
        ClientError::Api { status, .. } => format!("The server could not send the file (error {status})."),
        ClientError::Transport(_) => "The server did not answer, so the file could not be fetched.".to_string(),
        ClientError::Decode(_) => "The server sent something that is not a file.".to_string(),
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
    fn a_link_names_a_server_file_only_when_it_is_an_absolute_path() {
        for ok in ["/Users/x/glass.png", "~/notes.md", "C:\\Users\\x\\a.png", "C:/x/a.png"] {
            assert_eq!(server_file(ok).as_deref(), Some(ok), "{ok}");
        }
        assert_eq!(server_file("file:///Users/x/my%20file.png").as_deref(), Some("/Users/x/my file.png"));
        assert_eq!(server_file("file:///C:/x/a.png").as_deref(), Some("C:/x/a.png"));
        for no in ["https://example.com/a.png", "mailto:a@b.c", "notes.md", "./a.png", "../a.png", "//host/share/a.png", "javascript:alert(1)", ""] {
            assert_eq!(server_file(no), None, "{no}");
        }
    }

    #[test]
    fn a_path_with_an_extension_is_a_file_and_the_rest_may_be_a_folder() {
        assert!(looks_like_file("/Users/x/glass.png"));
        assert!(looks_like_file("C:\\x\\a.txt"));
        assert!(!looks_like_file("/Users/x/projects"));
        assert!(!looks_like_file("/Users/x/projects/"));
        assert!(!looks_like_file("/Users/x/.config"));
    }

    #[test]
    fn the_preview_request_escapes_everything_but_the_unreserved_characters_and_slashes() {
        assert_eq!(preview_route("/Users/x/glass.png"), "/v1/files/preview?path=/Users/x/glass.png");
        assert_eq!(preview_route("/a b/c&d+e.png"), "/v1/files/preview?path=/a%20b/c%26d%2Be.png");
    }

    #[test]
    fn a_server_elsewhere_gets_its_pictures_through_the_preview_route_and_this_computer_reads_them() {
        assert_eq!(image_source("/Users/x/glass.png", false), Some(ImageSource::Fetch("/v1/files/preview?path=/Users/x/glass.png".into())));
        assert_eq!(image_source("/Users/x/glass.png", true), Some(ImageSource::Local("/Users/x/glass.png".into())));
        assert_eq!(image_source("https://example.com/a.png", false), None);
        assert_eq!(MAX_IMAGE_BYTES, 20 * 1024 * 1024);
    }

    #[test]
    fn a_refused_file_shows_the_reason_the_server_sent() {
        use crate::client::ClientError;
        let refused = ClientError::Api { status: 403, code: "forbidden".into(), message: "the Mac does not send keys or .env files to the phone".into(), retry_after: None };
        assert_eq!(file_error_text(&refused), "the Mac does not send keys or .env files to the phone");
        let silent = ClientError::Api { status: 404, code: "not_found".into(), message: " ".into(), retry_after: None };
        assert_eq!(file_error_text(&silent), "The server could not send the file (error 404).");
        assert!(file_error_text(&ClientError::Transport("x".into())).contains("did not answer"));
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
