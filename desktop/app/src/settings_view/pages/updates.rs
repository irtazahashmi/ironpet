//! Settings, General, Updates. On macOS: the version, the two Sparkle switches and Check now. On Windows and Linux: one switch for the
//! daily look at the latest release, and, when a newer one exists, a row with the link to its page. What decides each state is in
//! `ironpet_shell_core::updates` and `crate::updates`.

use gpui::{div, prelude::*, Context, Div};

use super::{button, group, line, muted, muted_value, SettingsView};
use crate::ui;
use crate::updates::View;

const NOTICE_NOTE: &str = "ironpet looks at the latest release once a day and tells you when a newer version exists. It downloads and installs nothing: you open the page and install it yourself.";
#[cfg(not(windows))]
const SELF_UPDATE_NOTE: &str = "ironpet checks the release list once a day and when you choose Check for Updates. A new version downloads in the background and its signature is checked. Restart to update asks for your password to install the package, then opens the new version. It waits while a meeting or voice recording or an agent turn runs.";
#[cfg(windows)]
const SELF_UPDATE_NOTE: &str = "ironpet checks the release list once a day and when you choose Check for Updates. A new version downloads in the background and its signature is checked. Restart to update stops the local server, replaces the files in the folder ironpet runs from and opens the new version with your data and settings. It waits while a meeting or voice recording or an agent turn runs.";
const SPARKLE_NOTE: &str = "ironpet asks the update feed once a day. A new version downloads in the background and installs when you quit, or when you choose Check for Updates.";

impl SettingsView {
    pub(super) fn updates_group(&self, cx: &mut Context<Self>) -> Div {
        let saved = self.state.read(cx).setup.as_ref().map(|s| s.settings.load()).unwrap_or_default();
        let p = ui::palette();
        match crate::updates::view() {
            View::Sparkle { version, off, ready } => {
                let restart = crate::updates::restart_shown(ready.as_deref(), off.as_deref(), saved.updates_off);
                let disabled = off.is_some();
                let check = ui::switch("switch-updates-check", !saved.updates_off, !disabled)
                    .on_click(cx.listener(|this, _, _, cx| this.toggle_updates(false, cx)));
                let install = ui::switch("switch-updates-install", !saved.updates_off && !saved.updates_install_off, !disabled && !saved.updates_off)
                    .on_click(cx.listener(|this, _, _, cx| this.toggle_updates(true, cx)));
                let mut rows = vec![
                    line("Version", None, muted_value(version)),
                    line("Check for updates automatically", None, check),
                    line("Download and install updates automatically", None, install),
                ];
                if !disabled {
                    let mut buttons = div().py_2().flex().items_center().gap_2().child(
                        button("check-updates-now", "Check now", p.text).on_click(cx.listener(|_, _, _, _| crate::updates::check_now())),
                    );
                    if restart {
                        buttons = buttons.child(
                            button("restart-and-update", "Restart and update", p.text).on_click(cx.listener(|_, _, _, _| crate::updates::install_now())),
                        );
                    }
                    rows.push(buttons);
                }
                let note = match (&ready, restart) {
                    (Some(version), true) => crate::updates::ready_note(version),
                    _ => off.unwrap_or_else(|| SPARKLE_NOTE.to_string()),
                };
                group(Some("Updates"), rows, Some(note))
            }
            View::SelfUpdate { version, line: state_line, button: restart, page } => {
                let switch = ui::switch("switch-updates-check", !saved.updates_off, true)
                    .on_click(cx.listener(|this, _, _, cx| this.toggle_updates(false, cx)));
                let mut rows = vec![
                    line("Version", None, muted_value(version)),
                    line("Check for updates automatically", None, switch),
                ];
                if !saved.updates_off && !state_line.is_empty() {
                    rows.push(muted(state_line).py_2());
                }
                let mut buttons = div().py_2().flex().items_center().gap_2();
                let mut any = false;
                if let (Some((text, enabled)), false) = (restart, saved.updates_off) {
                    any = true;
                    let id = "restart-to-update";
                    buttons = buttons.child(if enabled {
                        button(id, text, p.text).on_click(cx.listener(|_, _, _, _| crate::updates::install_now()))
                    } else {
                        button(id, text, p.muted)
                    });
                }
                if let (Some(url), false) = (page, saved.updates_off) {
                    any = true;
                    buttons = buttons.child(
                        button("open-release-page", "Open the download page", p.text).on_click(cx.listener(move |_, _, _, _| crate::tasks_view::open_in_browser(&url))),
                    );
                }
                if any {
                    rows.push(buttons);
                }
                group(Some("Updates"), rows, Some(SELF_UPDATE_NOTE.to_string()))
            }
            View::Notice { version, available, reason } => {
                let switch = ui::switch("switch-updates-check", !saved.updates_off, version.is_some())
                    .on_click(cx.listener(|this, _, _, cx| this.toggle_updates(false, cx)));
                let mut rows = vec![
                    line("Version", None, muted_value(version.clone().unwrap_or_else(|| "development build".into()))),
                    line("Tell me when a new version is available", None, switch),
                ];
                if let (Some(release), false) = (available, saved.updates_off) {
                    let url = release.url.clone();
                    rows.push(
                        div()
                            .py_2()
                            .flex()
                            .items_center()
                            .gap_3()
                            .child(div().flex_1().text_size(crate::ui::tpx(12.0)).child(format!("A new version is available: {}", release.version)))
                            .child(
                                button("open-release-page", "Open the download page", p.text)
                                    .on_click(cx.listener(move |_, _, _, _| crate::tasks_view::open_in_browser(&url))),
                            ),
                    );
                } else if version.is_none() {
                    rows.push(muted("This build has no release version, so it does not look for newer ones.").py_2());
                }
                if let (Some(reason), Some(_)) = (reason, &version) {
                    rows.push(muted(reason).py_2());
                }
                group(Some("Updates"), rows, Some(NOTICE_NOTE.to_string()))
            }
        }
    }

    /// Flips "Check for updates automatically" (or, with `install`, "Download and install automatically"), saves it and applies it.
    fn toggle_updates(&mut self, install: bool, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        let saved = setup.settings.update(|s| {
            if install {
                s.updates_install_off = !s.updates_install_off;
            } else {
                s.updates_off = !s.updates_off;
            }
        });
        crate::updates::apply(&saved);
        cx.notify();
    }
}
