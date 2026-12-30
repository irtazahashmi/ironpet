//! Screen history of this computer, for a server on another computer: the system reader the shell-core loop uses, and the made-up
//! screen of the end-to-end check. shell-core decides what is read and sent (`ironpet_shell_core::screen_history`).

use std::sync::Arc;

/// Gives the screen history service its reader and the power state, where this system has them (macOS, Windows, Linux).
pub fn install() {
    let service = ironpet_shell_core::screen_history::service::global();
    #[cfg(feature = "e2e-hooks")]
    if let Some(path) = std::env::var_os("IRONPET_E2E_SCREEN").filter(|v| !v.is_empty()) {
        service.set_source(Arc::new(test_source::FileSource::new(path.into())));
        return;
    }
    #[cfg(any(target_os = "macos", windows, target_os = "linux"))]
    {
        service.set_source(crate::desktop_control::screen_history_source());
        service.set_power(Arc::new(crate::desktop_control::power_state));
    }
    #[cfg(not(any(target_os = "macos", windows, target_os = "linux")))]
    let _ = (&service, Arc::new(()));
}

/// A made-up window and its text, read from a JSON file in place of Accessibility. Only the end-to-end build has it:
/// `{"app_id", "app_name", "title", "url"?, "lines": [..], "secure_lines"?: [..]}`. The file is read on every pass, so the check
/// changes the screen by writing the file. A `secure_lines` entry becomes a password field, which is never read.
#[cfg(feature = "e2e-hooks")]
mod test_source {
    use std::path::PathBuf;

    use ironpet_shell_core::screen_history::{FrontApp, InputAges, ScreenNode, ScreenSource, WindowRead};
    use serde_json::Value;

    pub struct FileSource {
        path: PathBuf,
    }

    impl FileSource {
        pub fn new(path: PathBuf) -> Self {
            Self { path }
        }

        fn read(&self) -> Option<Value> {
            serde_json::from_str(&std::fs::read_to_string(&self.path).ok()?).ok()
        }
    }

    fn text(value: &Value, key: &str) -> Option<String> {
        value[key].as_str().map(str::to_string)
    }

    impl ScreenSource for FileSource {
        fn trusted(&self) -> bool {
            true
        }
        fn locked(&self) -> bool {
            false
        }
        fn frontmost(&self) -> Option<FrontApp> {
            let v = self.read()?;
            Some(FrontApp { bundle_id: text(&v, "app_id")?, name: text(&v, "app_name").unwrap_or_default() })
        }
        fn front_title(&self) -> Option<String> {
            text(&self.read()?, "title")
        }
        fn input_ages(&self) -> InputAges {
            InputAges::default()
        }
        fn read_focused_window(&self, app: &FrontApp) -> Option<WindowRead> {
            let v = self.read()?;
            let mut children: Vec<ScreenNode> = v["lines"].as_array().into_iter().flatten().filter_map(Value::as_str).map(|l| ScreenNode::with_value("StaticText", l)).collect();
            for secret in v["secure_lines"].as_array().into_iter().flatten().filter_map(Value::as_str) {
                let mut node = ScreenNode::with_value("TextField", secret);
                node.secure = true;
                children.push(node);
            }
            Some(WindowRead { app: app.clone(), title: text(&v, "title"), url: text(&v, "url"), root: ScreenNode::new("Window").with_children(children) })
        }
    }
}
