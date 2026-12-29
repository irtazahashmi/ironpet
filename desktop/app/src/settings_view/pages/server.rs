//! Settings, Devices, Server: which server this app uses, whether it answers, whether this app has Full control there, and Connect to
//! another server. The rows and the switch logic are in `ironpet_shell_core::server`. This file draws them and wires the clicks.

use gpui::{div, prelude::*, px, rgb, Context, Div, SharedString};
use ironpet_shell_core::server::{ServerStatus, Tone};

use super::{button, framed, group, line, muted, SettingsView};
use crate::connect::{connect, server_label, CONNECT_HELP, WAITING};
use crate::ui;

const RUN_HERE: &str = "Run IronPet on this computer";

/// What the Server group shows and the Connect field's progress.
#[derive(Default)]
pub(in crate::settings_view) struct ServerPanel {
    /// The last answer of `GET /v1/devices/me`. Unknown until it arrives.
    pub status: Option<ServerStatus>,
    /// The link field is open.
    pub open: bool,
    pub busy: bool,
    /// The line under the field: whether it is good news, and the text.
    pub note: Option<(bool, String)>,
    /// How the pairing token is kept, read with the server's answer.
    pub keeping: Option<ironpet_shell_core::secret::TokenKeeping>,
    /// The server process's folder permissions, read when the server is on this computer and this is a Mac.
    pub permissions: Vec<ironpet_shell_core::models::ServerPermission>,
}

impl SettingsView {
    /// Reads the server's answer about this app again, off the main thread.
    pub(in crate::settings_view) fn refresh_server(&mut self, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else {
            return;
        };
        let task = cx.background_spawn(async move {
            let keeping = ironpet_shell_core::pairing::PairingStore::default_path().map(|p| ironpet_shell_core::pairing::PairingStore::system(p).token_keeping());
            let status = ServerStatus::load(Some(&setup.host_name), &setup.client);
            // The server's own folder permissions are listed for the app on its computer only, and only a Mac shows them.
            let permissions = if status.same_machine == Some(true) && ironpet_shell_core::permissions::Kind::current() == ironpet_shell_core::permissions::Kind::Mac {
                setup.client.server_permissions().unwrap_or_default()
            } else {
                Vec::new()
            };
            (status, keeping, permissions)
        });
        cx.spawn(async move |this, cx| {
            let (status, keeping, permissions) = task.await;
            let _ = this.update(cx, |this, cx| {
                this.server.status = Some(status);
                this.server.keeping = keeping;
                this.server.permissions = permissions;
                cx.notify();
            });
        })
        .detach();
    }

    /// What the Server group shows: the last read of the server, corrected by the app's own view of the connection.
    pub(in crate::settings_view) fn current_status(&self, cx: &mut Context<Self>) -> ServerStatus {
        let state = self.state.read(cx);
        let setup = state.setup.clone();
        let mut status = self
            .server
            .status
            .clone()
            .or_else(|| setup.as_ref().map(|s| ServerStatus::from_parts(Some(&s.host_name), s.client.base_url())))
            .unwrap_or_else(|| ServerStatus::from_parts(None, ""));
        // The app's own view of the connection is newer than the last read of this page.
        if state.unpaired {
            status.reachable = Some(true);
            status.detail = Some("The server no longer knows this app. Connect again.".into());
        } else if !state.online {
            status.reachable = Some(false);
            status.detail = state.offline_detail.clone();
        } else if status.reachable == Some(false) {
            // The page was read while the server was away, and the events socket has since reconnected.
            status.reachable = Some(true);
            status.detail = None;
        }
        status
    }

    /// Test hook: types `link` into the Connect field and presses Connect.
    #[cfg(feature = "e2e-hooks")]
    pub fn e2e_connect(&mut self, link: &str, cx: &mut Context<Self>) {
        self.server.open = true;
        self.inputs.server_link.update(cx, |input, cx| input.set_text(link, cx));
        self.connect_server(cx);
    }

    /// Test hook: the Server rows as the page shows them, and the last note under the Connect field.
    #[cfg(feature = "e2e-hooks")]
    pub fn e2e_server_rows(&self, cx: &mut Context<Self>) -> (Vec<(String, String)>, Option<String>) {
        let rows = self.current_status(cx).rows().into_iter().map(|r| (r.label.to_string(), r.value)).collect();
        (rows, self.server.note.as_ref().map(|(_, t)| t.clone()))
    }

    /// Test hook: presses Start as the Meetings page does, with the first-recording notice already confirmed. `app` is `room` or none.
    #[cfg(feature = "e2e-hooks")]
    pub fn e2e_meeting_start(&mut self, room: bool, cx: &mut Context<Self>) {
        if let Some(setup) = self.state.read(cx).setup.clone() {
            setup.settings.update(|s| s.meeting_consent_shown = true);
        }
        self.press_start_meeting(room.then_some(ironpet_shell_core::meeting_live::ROOM_APP), cx);
    }

    /// Test hook: the switch "Record meetings on this computer" as the page's handler flips it, and what Start and the page say now.
    #[cfg(feature = "e2e-hooks")]
    pub fn e2e_meeting_switch(&mut self, on: bool, cx: &mut Context<Self>) {
        let key = ironpet_shell_core::device_tools::service::global().pairing_key();
        let now_on = key.as_deref().is_some_and(|k| super::meetings_switch().is_some_and(|s| s.is_on(k)));
        if key.is_some() && now_on != on {
            self.toggle_meetings_here(cx);
        }
    }

    #[cfg(feature = "e2e-hooks")]
    pub fn e2e_meeting_state(&self, cx: &mut Context<Self>) -> serde_json::Value {
        let (route, name, _) = self.meeting_route(cx);
        serde_json::json!({
            "route": format!("{route:?}"),
            "refusal": self.meeting_refusal.as_ref().map(|(t, b)| serde_json::json!({"text": t, "show_switch_button": b})),
            "pill": crate::meeting_client::status().map(|l| serde_json::json!({
                "title": l.title, "seconds": l.seconds,
                "place": ironpet_shell_core::meeting_recorder::place_text(&l.server_name)})),
            "waiting": crate::meeting_client::waiting_text(&name),
            "notice": crate::meeting_client::notice(),
        })
    }

    /// The group at the top of Devices: the server's name, address, whether it answers, Full control, and Connect to another server.
    pub(in crate::settings_view) fn server_group(&self, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let status = self.current_status(cx);
        let mut rows: Vec<Div> = Vec::new();
        for row in status.rows() {
            let colour = match row.tone {
                Tone::Plain => p.text,
                Tone::Good => p.good,
                Tone::Warn => p.warn,
            };
            rows.push(line(
                row.label,
                None,
                div().max_w(px(380.0)).text_size(crate::ui::tpx(12.0)).text_color(rgb(colour)).child(SharedString::from(row.value)),
            ));
        }
        if let Some(keeping) = &self.server.keeping {
            let line = muted(keeping.description());
            rows.push(if matches!(keeping, ironpet_shell_core::secret::TokenKeeping::MovePending) { line.text_color(rgb(p.warn)) } else { line }.py_1());
        }
        if let Some(line) = ironpet_shell_core::pairing::leftover() {
            rows.push(muted(line).text_color(rgb(p.warn)).py_1());
        }
        let open = self.server.open;
        let busy = self.server.busy;
        let mut connect_row = div().flex().flex_col().gap_1p5().py_2().child(
            div()
                .flex()
                .items_center()
                .gap_3()
                .child(
                    div()
                        .flex_1()
                        .min_w(px(0.0))
                        .flex()
                        .flex_col()
                        .gap_0p5()
                        .child(div().text_size(crate::ui::tpx(12.0)).child("Connect to another server"))
                        .child(muted(CONNECT_HELP)),
                )
                .child(button("server-connect-open", "Connect\u{2026}", p.text).on_click(cx.listener(|this, _, _, cx| {
                    this.server.open = !this.server.open;
                    cx.notify();
                }))),
        );
        if open {
            connect_row = connect_row.child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(framed(self.inputs.server_link.clone()))
                    .child(
                        button("server-connect-go", if busy { "Waiting\u{2026}" } else { "Connect" }, p.text)
                            .on_click(cx.listener(|this, _, _, cx| this.connect_server(cx))),
                    ),
            );
        }
        rows.push(connect_row);
        // Back to a server of this app, when the app uses another computer's server and has a server program to run.
        if !status.same_computer && (cfg!(feature = "previews") || ironpet_shell_core::local_server::local().has_server()) {
            rows.push(
                div().flex().items_center().gap_3().py_2().child(
                    div()
                        .flex_1()
                        .min_w(px(0.0))
                        .flex()
                        .flex_col()
                        .gap_0p5()
                        .child(div().text_size(crate::ui::tpx(12.0)).child(RUN_HERE))
                        .child(muted(ironpet_shell_core::first_start::run_here_detail(&status.name))),
                )
                .child(button("server-run-here", if busy { "Starting\u{2026}" } else { RUN_HERE }, p.text).on_click(cx.listener(|this, _, _, cx| this.run_here(cx)))),
            );
        }
        if let Some((ok, text)) = self.server.note.clone() {
            rows.push(div().py_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(if ok { p.good } else { p.warn })).child(SharedString::from(text)));
        }
        group(Some("Server"), rows, status.full_control_hint())
    }

    /// "Run IronPet on this computer": starts the server of this app and pairs with it. The remote pairing stays until that works.
    pub(in crate::settings_view) fn run_here(&mut self, cx: &mut Context<Self>) {
        if self.server.busy {
            return;
        }
        self.server.busy = true;
        self.server.note = Some((true, "Starting IronPet on this computer\u{2026}".into()));
        cx.notify();
        let task = cx.background_spawn(async move {
            ironpet_shell_core::local_server::local()
                .switch_to_local(&ironpet_shell_core::server::this_device_name(), || ironpet_shell_core::device_tools::service::global().close())
                .map_err(|e| e.to_string())
        });
        let state = self.state.clone();
        cx.spawn(async move |this, cx| {
            let result = task.await;
            if let Ok(pairing) = &result {
                ironpet_shell_core::desktop_settings::SettingsStore::remember_server_choice(true);
                let _ = state.update(cx, |state, cx| state.use_server(pairing, cx));
                crate::server_boot::supervise();
            }
            let _ = this.update(cx, |this, cx| {
                this.server.busy = false;
                match result {
                    Ok(pairing) => {
                        let name = server_label(&pairing);
                        this.server.note = Some((true, format!("Connected to {name}.")));
                        this.server.status = None;
                        this.model.set_host(name);
                        this.pages = ironpet_shell_core::pages::PagesModel::new();
                        this.queue.clear();
                        this.load_tab(cx);
                        this.refresh_server(cx);
                    }
                    Err(e) => this.server.note = Some((false, e)),
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// Test hook: presses "Run IronPet on this computer".
    #[cfg(feature = "e2e-hooks")]
    pub fn e2e_run_here(&mut self, cx: &mut Context<Self>) {
        self.run_here(cx);
    }

    /// Pairs with the server of the typed link. The old pairing stays until the new one works.
    pub(in crate::settings_view) fn connect_server(&mut self, cx: &mut Context<Self>) {
        let link = self.inputs.server_link.read(cx).text().trim().to_string();
        if self.server.busy || link.is_empty() {
            return;
        }
        self.server.busy = true;
        self.server.note = Some((true, WAITING.into()));
        cx.notify();
        let state = self.state.clone();
        connect(&state, link, cx, |this, result, cx| {
            this.server.busy = false;
            match result {
                Ok(pairing) => {
                    let name = server_label(&pairing);
                    this.server.note = Some((true, format!("Connected to {name}.")));
                    this.server.open = false;
                    this.server.status = None;
                    this.model.set_host(name);
                    this.inputs.server_link.update(cx, |input, cx| input.set_text("", cx));
                    // Everything the pages loaded came from the old server.
                    this.pages = ironpet_shell_core::pages::PagesModel::new();
                    this.queue.clear();
                    this.load_tab(cx);
                    this.refresh_server(cx);
                }
                Err(e) => this.server.note = Some((false, e)),
            }
            cx.notify();
        });
    }
}
