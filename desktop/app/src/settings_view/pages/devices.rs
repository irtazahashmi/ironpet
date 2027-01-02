//! Settings, Devices: the paired devices, the pairing code and QR code, the remote address, the screen and full control switches and the
//! host group.

use gpui::{div, prelude::*, px, rgb, Context, Div, Entity, SharedString};
use ironpet_shell_core::devices::{NO_DEVICES, SCREEN_TEXT_HELP};

use super::{Effect, SettingsView, TextInput, button, framed, group, group_with, id, line, muted, qr_block};
use crate::ui;

const REMOTE_NOTE: &str = "Off by default. When on, this app listens on the address you pick below over HTTPS, so a phone can pair with the host. A paired device with its own token can read and change your Inbox, and anything else that reaches the port is refused without one. On a public Wi-Fi, others on that network can reach the pairing endpoint, so keep it off there. Turning it off closes the port and every open connection, and paired devices stay paired. Phones can reach the host only while this app runs.";
const PAIR_CODE_NOTE: &str = "A phone that cannot scan shows six digits while it waits. Type them here and the phone gets its Allow request.";
const QR_NOTE: &str = "Scan this with the ironpet app on your phone. The code works once and expires in five minutes.";
const CUSTOM_ADDRESS_NOTE: &str = "An IPv4 address of this computer makes phones connect to it over HTTPS. Use the address your phone can reach, such as a Tailscale one.";

impl SettingsView {
    fn toggle_remote(&mut self, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        let mut saved = setup.settings.load();
        saved.remote_enabled = !saved.remote_enabled;
        let _ = setup.settings.save(&saved);
        crate::phone::apply(saved.remote_enabled);
        self.pages.devices.loopback = None;
        self.pages.devices.pairing_error = None;
        self.phone_link = None;
        cx.notify();
        self.ensure_pairing(cx);
    }

    pub(super) fn save_custom_address(&mut self, cx: &mut Context<Self>) {
        let text = self.inputs.remote_custom.read(cx).text().trim().to_string();
        self.set_address((!text.is_empty()).then_some(text), cx);
    }

    fn set_address(&mut self, address: Option<String>, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        let mut saved = setup.settings.load();
        saved.remote_address = address;
        let _ = setup.settings.save(&saved);
        self.make_phone_link(cx);
        cx.notify();
    }

    fn regenerate_pairing(&mut self, cx: &mut Context<Self>) {
        self.pages.devices.loopback = None;
        self.pages.devices.pairing_error = None;
        self.phone_link = None;
        self.ensure_pairing(cx);
    }

    pub(super) fn submit_pair_code(&mut self, cx: &mut Context<Self>) {
        let code = self.inputs.pair_code.read(cx).text().to_string();
        if code.trim().is_empty() {
            return;
        }
        self.run_pages(cx, move |pages, client| {
            pages.devices.submit_code(client, &code);
            Effect::None
        });
    }

    fn revoke_device(&mut self, id: String, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.devices.revoke(client, &id);
            Effect::None
        });
    }

    /// Revokes every other device and makes a new certificate. The front reads the new one when it starts again.
    fn revoke_others(&mut self, cx: &mut Context<Self>) {
        self.rotate_confirm = false;
        self.pages.devices.loopback = None;
        self.phone_link = None;
        self.run_pages(cx, |pages, client| {
            if pages.devices.revoke_others(client) {
                let enabled = crate::phone::status() != crate::phone::Status::Off;
                crate::phone::apply(enabled);
            }
            Effect::None
        });
    }

    pub(in crate::settings_view) fn devices_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let devices = &self.pages.devices;
        if !devices.loaded() {
            return if devices.message().is_some() { Vec::new() } else { vec![muted("Loading\u{2026}")] };
        }
        let saved = self.state.read(cx).setup.as_ref().map(|s| s.settings.load()).unwrap_or_default();
        let status = crate::phone::status();
        let mut sections: Vec<Div> = Vec::new();
        if crate::phone::available() {
            let status_text = match &status {
                crate::phone::Status::Off => div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child("Off"),
                crate::phone::Status::Listening { address, port } => div()
                    .flex()
                    .items_center()
                    .gap_1p5()
                    .text_size(crate::ui::tpx(12.0))
                    .text_color(rgb(p.good))
                    .child(gpui::svg().path("icons/check-circle.svg").size(px(12.0)).text_color(rgb(p.good)))
                    .child(format!("Listening on {address}:{port} (HTTPS)")),
                crate::phone::Status::Failed(message) => div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.warn)).child(message.clone()),
            };
            let switch = ui::switch("switch-remote", saved.remote_enabled || matches!(status, crate::phone::Status::Listening { .. }), true)
                .on_click(cx.listener(|this, _, _, cx| this.toggle_remote(cx)));
            sections.push(group(None, vec![line("Remote API", None, switch), line("Status", None, status_text)], Some(REMOTE_NOTE.to_string())));
            if let crate::phone::Status::Listening { .. } = status {
                sections.push(self.pair_group(&saved, cx));
            }
        }
        let now = self.now.unwrap_or_else(ironpet_shell_core::inbox::now);
        let offset = {
            use chrono::Offset;
            chrono::Local::now().offset().fix().local_minus_utc()
        };
        let mut rows: Vec<Div> = Vec::new();
        for row in devices.rows_at(now, offset) {
            // The Mac does not list itself among its paired devices.
            if devices.is_own(&row.id) {
                continue;
            }
            let device_id = row.id.clone();
            let on = row.screen;
            let switch = ui::switch(id("device-screen", &row.id), on, true)
                .on_click(cx.listener(move |this, _, _, cx| this.toggle_device_screen(device_id.clone(), !on, cx)));
            let mut controls = div().flex_none().flex().items_center().gap_2();
            if row.screen_switch {
                controls = controls.child(div().text_size(crate::ui::tpx(12.0)).child("Screen text")).child(switch);
            }
            let revoke_id = row.id.clone();
            controls = controls.child(
                button(id("revoke-device", &row.id), "Revoke", p.text)
                    .on_click(cx.listener(move |this, _, _, cx| this.revoke_device(revoke_id.clone(), cx))),
            );
            let mut text = div().flex_1().min_w(px(180.0)).flex().flex_col().gap_0p5().child(div().text_size(crate::ui::tpx(12.0)).child(row.title));
            // One block of details, as the Mac shows. A device that sent no dates falls back to its kind and last seen.
            if row.lines.is_empty() {
                text = text.child(muted(row.detail));
            }
            for line in row.lines {
                text = text.child(muted(line));
            }
            rows.push(div().flex().flex_wrap().items_center().gap_3().py_2().child(text).child(controls));
        }
        if rows.is_empty() {
            rows.push(muted(NO_DEVICES).py_2());
        }
        // Pair with a code: a row with its help and a button that opens the field.
        rows.push(self.pair_action_row(
            "Pair with a code",
            PAIR_CODE_NOTE,
            "Pair with a code\u{2026}",
            self.pair_code_open,
            "pair-code-open",
            self.inputs.pair_code.clone(),
            "pair-code-go",
            "Pair",
            cx,
            |this, cx| {
                this.pair_code_open = !this.pair_code_open;
                cx.notify();
            },
            |this, cx| this.submit_pair_code(cx),
        ));
        if let Some((ok, text)) = devices.pair_note.clone() {
            rows.push(div().py_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(if ok { p.good } else { p.warn })).child(text));
        }
        if devices.has_others() {
            if self.rotate_confirm {
                rows.push(
                    div()
                        .flex()
                        .flex_col()
                        .gap_1p5()
                        .py_2()
                        .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child("Revoke every device and make a new certificate?"))
                        .child(muted("Every other device must pair again, and QR codes made earlier stop working. This app stays paired."))
                        .child(
                            div()
                                .flex()
                                .gap_2()
                                .child(button("revoke-others-go", "Revoke all", p.bad).on_click(cx.listener(|this, _, _, cx| this.revoke_others(cx))))
                                .child(button("revoke-others-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                                    this.rotate_confirm = false;
                                    cx.notify();
                                }))),
                        ),
                );
            } else {
                rows.push(
                    div().flex().py_2().child(button("revoke-others", "Revoke all and rotate", p.bad).on_click(cx.listener(|this, _, _, cx| {
                        this.rotate_confirm = true;
                        cx.notify();
                    }))),
                );
            }
        }
        let machine = self.pages.form.text("remote.machineName").filter(|n| !n.trim().is_empty()).unwrap_or("this PC").to_string();
        sections.push(group_with(Some(format!("Devices paired with {machine}").into()), rows, Some(SCREEN_TEXT_HELP.to_string())));
        sections
    }

    /// One row of "Pair with a code": the title with its help, a button that opens the field, and the field with its own button.
    #[allow(clippy::too_many_arguments)]
    fn pair_action_row(
        &self,
        title: &'static str,
        help: &'static str,
        open_label: &'static str,
        open: bool,
        open_id: &'static str,
        input: Entity<TextInput>,
        go_id: &'static str,
        go_label: &'static str,
        cx: &mut Context<Self>,
        toggle: impl Fn(&mut Self, &mut Context<Self>) + 'static,
        go: impl Fn(&mut Self, &mut Context<Self>) + 'static,
    ) -> Div {
        let p = ui::palette();
        let mut row = div().flex().flex_col().gap_1p5().py_2().child(
            div()
                .flex()
                .items_center()
                .gap_3()
                .child(div().flex_1().min_w(px(0.0)).flex().flex_col().gap_0p5().child(div().text_size(crate::ui::tpx(12.0)).child(title)).child(muted(help)))
                .child(button(open_id, open_label, p.text).on_click(cx.listener(move |this, _, _, cx| toggle(this, cx)))),
        );
        if open {
            row = row.child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(framed(input))
                    .child(button(go_id, go_label, p.text).on_click(cx.listener(move |this, _, _, cx| go(this, cx)))),
            );
        }
        row
    }

    /// Pair this PC: the name, the address phones use, and the QR code with its buttons.
    fn pair_group(&self, saved: &ironpet_shell_core::desktop_settings::DesktopSettings, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let detected = crate::phone::detected_address();
        let mut options: Vec<(String, String)> = Vec::new();
        if let Some(ip) = &detected {
            options.push((String::new(), ip.clone()));
        }
        let chosen = saved.remote_address.clone().unwrap_or_default();
        if !chosen.is_empty() {
            options.push((chosen.clone(), chosen.clone()));
        }
        options.push(("__custom__".into(), "Add custom address\u{2026}".into()));
        let shown = if self.custom_address { "__custom__".to_string() } else { chosen.clone() };
        let network = self.select(SharedString::from("select-network"), &shown, options, true, cx, |this, value, cx| {
            if value == "__custom__" {
                this.custom_address = true;
                cx.notify();
            } else {
                this.custom_address = false;
                this.set_address((!value.is_empty()).then_some(value), cx);
            }
        });
        let refresh = button("refresh-network", "Refresh", p.text).on_click(cx.listener(|this, _, _, cx| this.regenerate_pairing(cx)));
        let mut rows = vec![
            line("Name", None, div().w(px(280.0)).flex().justify_end().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.text)).child(self.inputs.machine_name.input.clone())),
            line("Network", None, div().flex().items_center().gap_2().child(network).child(refresh)),
        ];
        if self.custom_address {
            rows.push(
                div()
                    .flex()
                    .flex_col()
                    .gap_1p5()
                    .py_2()
                    .child(framed(self.inputs.remote_custom.clone()))
                    .child(button("use-address", "Use this address", p.text).on_click(cx.listener(|this, _, _, cx| {
                        this.save_custom_address(cx);
                        this.custom_address = false;
                        cx.notify();
                    })))
                    .child(muted(CUSTOM_ADDRESS_NOTE)),
            );
        }
        match &self.phone_link {
            Some(Ok(link)) => {
                let copy_link = link.clone();
                let copied = self.link_copied;
                rows.push(
                    div()
                        .flex()
                        .gap_3()
                        .py_2()
                        .child(qr_block(link))
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.0))
                                .flex()
                                .flex_col()
                                .items_start()
                                .gap_2()
                                .child(div().w_full().whitespace_normal().text_size(crate::ui::tpx(11.0)).child(QR_NOTE))
                                .child(button("regenerate-code", "Regenerate code", p.text).on_click(cx.listener(|this, _, _, cx| this.regenerate_pairing(cx))))
                                .child(
                                    button("copy-link", if copied { "Copied" } else { "Copy pairing link" }, p.text).on_click(cx.listener(move |this, _, _, cx| {
                                        cx.write_to_clipboard(gpui::ClipboardItem::new_string(copy_link.clone()));
                                        this.link_copied = true;
                                        cx.notify();
                                    })),
                                ),
                        ),
                );
            }
            Some(Err(reason)) => rows.push(div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.warn)).child(reason.clone())),
            None => {
                if let Some(e) = &self.pages.devices.pairing_error {
                    rows.push(div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.warn)).child(e.clone()));
                    rows.push(div().py_1().child(button("regenerate-code", "Regenerate code", p.text).on_click(cx.listener(|this, _, _, cx| this.regenerate_pairing(cx)))));
                } else {
                    rows.push(muted("Making a pairing code\u{2026}").py_2());
                }
            }
        }
        rows.push(muted("Phone must be on this Wi-Fi or connected through Tailscale.").py_1());
        group(Some("Pair this PC"), rows, None)
    }

    /// The host this app is paired with, and the button that forgets the pairing.
    pub(super) fn host_group(&self, cx: &mut Context<Self>) -> Div {
        let host: SharedString = if self.model.host().is_empty() { "this host".into() } else { self.model.host().to_string().into() };
        group(
            Some("Host"),
            vec![line(
                format!("Paired with {host}"),
                None,
                button("unpair", "Unpair", ui::palette().bad).on_click(cx.listener(|this, _, _, cx| this.unpair(cx))),
            )],
            None,
        )
    }

    /// Moves a device's Screen text switch at once and sends the change. The host's answer settles it, and a refusal puts it back.
    pub(in crate::settings_view) fn toggle_device_screen(&mut self, device_id: String, on: bool, cx: &mut Context<Self>) {
        let Some(previous) = self.pages.devices.begin_screen(&device_id, on) else {
            return;
        };
        cx.notify();
        let Some(setup) = self.state.read(cx).setup.clone() else {
            self.pages.devices.finish_screen(&device_id, previous, Err("This app is not paired with a host.".into()));
            cx.notify();
            return;
        };
        let id = device_id.clone();
        let task = cx.background_spawn(async move {
            ironpet_shell_core::pages::PagesHost::set_device_screen(&*setup.client, &id, on)
        });
        cx.spawn(async move |this, cx| {
            let answer = task.await;
            let _ = this.update(cx, |this, cx| {
                this.pages.devices.finish_screen(&device_id, previous, answer);
                cx.notify();
            });
        })
        .detach();
    }
}
