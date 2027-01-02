//! Settings, Integrations: the Telegram bot, its allowed people, and the other connections.

use gpui::{div, prelude::*, rgb, Context, Div, Stateful};

use super::{Effect, Field, SettingsView, button, framed, glyph, id, muted};
use crate::ui;

impl SettingsView {
    pub(super) fn save_telegram_token(&mut self, cx: &mut Context<Self>) {
        let token = self.inputs.tg_token.read(cx).text().to_string();
        if token.trim().is_empty() {
            return;
        }
        self.run_pages(cx, move |pages, client| {
            if pages.telegram.save_token(client, &token) {
                Effect::Clear(Field::TelegramToken)
            } else {
                Effect::None
            }
        });
    }

    fn remove_telegram_token(&mut self, cx: &mut Context<Self>) {
        self.run_pages(cx, |pages, client| {
            pages.telegram.save_token(client, "");
            Effect::None
        });
    }

    /// Saves what is typed, then asks Telegram who the token belongs to.
    fn test_telegram(&mut self, cx: &mut Context<Self>) {
        let token = self.inputs.tg_token.read(cx).text().to_string();
        self.run_pages(cx, move |pages, client| {
            let typed = !token.trim().is_empty();
            if typed && !pages.telegram.save_token(client, &token) {
                return Effect::None;
            }
            pages.telegram.run_test(client);
            if typed {
                Effect::Clear(Field::TelegramToken)
            } else {
                Effect::None
            }
        });
    }

    pub(super) fn add_telegram_user(&mut self, cx: &mut Context<Self>) {
        let text = self.inputs.tg_user.read(cx).text().to_string();
        let Some(id) = ironpet_shell_core::telegram::parse_user_id(&text) else { return };
        self.run_pages(cx, move |pages, client| {
            if pages.telegram.add_user(client, id) {
                Effect::Clear(Field::TelegramUser)
            } else {
                Effect::None
            }
        });
    }

    fn remove_telegram_user(&mut self, id: i64, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.telegram.remove_user(client, id);
            Effect::None
        });
    }

    fn decide_telegram(&mut self, id: i64, allow: bool, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.telegram.decide(client, id, allow);
            Effect::None
        });
    }

    /// The Telegram switch starts or stops the bot's polling on the host, so the state is read again.
    fn toggle_telegram(&mut self, cx: &mut Context<Self>) {
        self.local_error = None;
        self.run_pages(cx, |pages, client| {
            pages.form.toggle(client, "telegram.enabled");
            pages.telegram.load(client);
            Effect::None
        });
    }

    /// One integration: a header with its title, a short status and a switch, and the settings under it when it is open.
    #[allow(clippy::too_many_arguments)]
    fn accordion(&self, key: &'static str, title: &str, status: (String, u32), open: bool, switch: Stateful<Div>, body: Vec<Div>, toggle: impl Fn(&mut Self, &mut Context<Self>) + 'static, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let chevron = if open { "icons/chevron-down.svg" } else { "icons/chevron-right.svg" };
        let header = div()
            .flex()
            .items_center()
            .gap_2()
            .py_2()
            .child(
                div()
                    .id(id("accordion", key))
                    .flex_1()
                    .flex()
                    .items_center()
                    .gap_2()
                    .cursor_pointer()
                    .child(glyph(chevron, 12.0, p.muted))
                    .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(title.to_string()))
                    .child(div().text_size(crate::ui::tpx(11.0)).font_weight(gpui::FontWeight::MEDIUM).text_color(rgb(status.1)).child(status.0))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        toggle(this, cx);
                        cx.notify();
                    })),
            )
            .child(switch);
        let mut card = div().flex().flex_col().rounded_md().bg(crate::ui::card_fill()).px_3().child(header);
        if open {
            card = card.child(div().flex().flex_col().gap_2().pb_3().children(body));
        }
        card
    }

    /// Integrations: MCP sign-ins and Telegram, each in an accordion as the Mac draws them.
    pub(super) fn integrations_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        use ironpet_shell_core::telegram as tg;
        if let Some(wait) = self.waiting() {
            return wait;
        }
        let p = ui::palette();
        let mcp_on = self.pages.form.bool("integrations.shareMCPSignIns");
        let mut mcp_switch = ui::switch("switch-mcp", mcp_on, true);
        mcp_switch = mcp_switch.on_click(cx.listener(move |this, _, _, cx| {
            if mcp_on {
                this.toggle("integrations.shareMCPSignIns", cx);
            } else {
                this.mcp_confirm = true;
                cx.notify();
            }
        }));
        let mut mcp_body = vec![muted(tg::MCP_NOTE)];
        if self.mcp_confirm {
            mcp_body.push(
                div()
                    .flex()
                    .flex_col()
                    .gap_1p5()
                    .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(tg::MCP_CONFIRM_TITLE))
                    .child(muted(tg::MCP_CONFIRM_TEXT))
                    .child(
                        div()
                            .flex()
                            .gap_2()
                            .child(button("mcp-go", "Turn On", p.text).on_click(cx.listener(|this, _, _, cx| {
                                this.mcp_confirm = false;
                                this.toggle("integrations.shareMCPSignIns", cx);
                            })))
                            .child(button("mcp-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                                this.mcp_confirm = false;
                                cx.notify();
                            }))),
                    ),
            );
        }
        let mcp = self.accordion(
            "mcp",
            "MCP sign-ins",
            (if mcp_on { "On" } else { "Off" }.to_string(), if mcp_on { p.good } else { p.muted }),
            mcp_on || self.mcp_confirm,
            mcp_switch,
            mcp_body,
            |_, _| {},
            cx,
        );

        let model = &self.pages.telegram;
        let Some(state) = model.state.clone() else {
            let reason = model.error.clone().unwrap_or_else(|| "Telegram is not available on this host.".into());
            let telegram = self.accordion(
                "telegram",
                "Telegram",
                ("Unavailable".into(), p.muted),
                true,
                ui::switch("switch-telegram", false, false),
                vec![muted(reason)],
                |_, _| {},
                cx,
            );
            return vec![mcp, telegram];
        };
        let (label, tone, detail) = tg::badge(&state);
        let colour = match tone {
            tg::Badge::Good => p.good,
            tg::Badge::Bad => p.bad,
            tg::Badge::Warn => p.warn,
            tg::Badge::Quiet => p.muted,
        };
        let switch = ui::switch("switch-telegram", state.enabled, true)
            .on_click(cx.listener(|this, _, _, cx| {
                this.tg_open = true;
                this.toggle_telegram(cx);
            }));
        let mut body = vec![muted(tg::TELEGRAM_NOTE)];
        if let Some(detail) = detail.filter(|_| tone != tg::Badge::Quiet) {
            body.push(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(colour)).child(detail));
        }
        if state.keychain_access_needed {
            body.push(muted("The host cannot read the saved bot token until its secret store is unlocked."));
        }
        if let Some(picker) = self.api_key_picker("telegram", "Bot token", cx) {
            // With the server's list of keys the token is picked from the drop-down, and Test asks Telegram who it belongs to.
            body.push(picker);
            body.push(div().flex().child(button("tg-test", "Test", p.text).on_click(cx.listener(|this, _, _, cx| this.test_telegram(cx)))));
        } else {
            let mut token_row = div()
                .flex()
                .items_center()
                .gap_2()
                .child(div().flex_1().child(framed(self.inputs.tg_token.clone())))
                .child(button("tg-save", "Save", p.text).on_click(cx.listener(|this, _, _, cx| this.save_telegram_token(cx))));
            if state.has_token {
                token_row = token_row.child(button("tg-remove", "Remove", p.bad).on_click(cx.listener(|this, _, _, cx| this.remove_telegram_token(cx))));
            }
            token_row = token_row.child(button("tg-test", "Test", p.text).on_click(cx.listener(|this, _, _, cx| this.test_telegram(cx))));
            body.push(token_row);
            body.push(muted(if state.has_token { "A token is saved on the host. Paste a new one to replace it." } else { "No token is saved." }));
        }
        if let Some(e) = &model.token_error {
            body.push(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(e.clone()));
        }
        if let Some((ok, text)) = &model.test {
            body.push(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(if *ok { p.good } else { p.bad })).child(text.clone()));
        }
        if !state.pending.is_empty() {
            body.push(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child("Waiting for approval"));
            for request in &state.pending {
                let id_value = request.id;
                body.push(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .child(
                            div()
                                .flex_1()
                                .child(div().text_size(crate::ui::tpx(12.0)).child(request.name.clone()))
                                .child(muted(tg::user_detail(request.username.as_deref(), request.id))),
                        )
                        .child(button(id("tg-allow", &request.id.to_string()), "Allow", p.text).on_click(cx.listener(move |this, _, _, cx| this.decide_telegram(id_value, true, cx))))
                        .child(button(id("tg-deny", &request.id.to_string()), "Deny", p.text).on_click(cx.listener(move |this, _, _, cx| this.decide_telegram(id_value, false, cx)))),
                );
            }
        }
        body.push(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child("Allowed users"));
        if state.users.is_empty() {
            body.push(muted("Nobody yet. Message your bot /start and allow the request."));
        }
        for user in &state.users {
            let id_value = user.id;
            body.push(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(
                        div()
                            .flex_1()
                            .child(div().text_size(crate::ui::tpx(12.0)).child(user.name.clone()))
                            .child(muted(tg::user_detail(user.username.as_deref(), user.id))),
                    )
                    .child(button(id("tg-remove-user", &user.id.to_string()), "Remove", p.text).on_click(cx.listener(move |this, _, _, cx| this.remove_telegram_user(id_value, cx)))),
            );
        }
        let valid = tg::parse_user_id(self.inputs.tg_user.read(cx).text()).is_some();
        body.push(
            div()
                .flex()
                .items_center()
                .gap_2()
                .child(div().flex_1().child(framed(self.inputs.tg_user.clone())))
                .child(
                    button("tg-add", "Add", if valid { p.text } else { p.muted })
                        .on_click(cx.listener(|this, _, _, cx| this.add_telegram_user(cx))),
                ),
        );
        body.push(muted(tg::ALLOWED_NOTE));
        body.push(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child("Set up"));
        body.push(muted(tg::SETUP_NOTE));
        let telegram = self.accordion("telegram", "Telegram", (label.to_string(), colour), self.tg_open, switch, body, |this, _| this.tg_open = !this.tg_open, cx);
        vec![mcp, telegram]
    }
}
