//! What the app reads about this computer's audio before a recording, for `capture_plan::decide` (S8): the Windows build number, whether
//! `pw-dump` answers, whether `parec` exists, and how many output streams the chosen app has.

use ironpet_shell_core::call_apps::CallApp;
use ironpet_shell_core::capture_plan::{Os, System};

pub fn read(app: Option<&'static CallApp>) -> System {
    #[cfg(windows)]
    {
        let _ = app;
        System { os: Os::Windows { build: crate::call_watch::windows_build() }, pipewire: false, pulseaudio: false, app_streams: 0 }
    }
    #[cfg(not(windows))]
    {
        use ironpet_shell_core::call_apps::output_streams;
        use ironpet_shell_core::linux_capture::{parec_exists, read_streams, Tools};
        let tools = Tools::default();
        let streams = read_streams(&tools);
        let app_streams = match (&streams, app) {
            (Ok(streams), Some(app)) => output_streams(streams, app).iter().filter(|s| s.running).count(),
            _ => 0,
        };
        System { os: Os::Linux, pipewire: streams.is_ok(), pulseaudio: parec_exists(&tools), app_streams }
    }
}
