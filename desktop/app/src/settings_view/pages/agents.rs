//! Settings, General: Claude Code, the built-in agent and the agent programs of the server's computer, as the Mac's General page has
//! them. What each row says and which buttons it has is decided in `ironpet_shell_core::agent_setup`. This file draws the rows.

use gpui::{div, prelude::*, px, relative, rgb, Context, Div, Stateful};
use ironpet_shell_core::agent_setup::{self as setup, AuthRow, ChatGptRow, DownloadButton, Phase, SetupAction, Status};
use ironpet_shell_core::onboarding_shell::Place;
use ironpet_shell_core::setup::Platform;

use super::{button, framed, group_with, id, line, muted, segment, segmented, text_line, Effect, SettingsView, Synced};
use crate::text_input::{InputEvent, TextInput};
use crate::ui;

impl SettingsView {
    /// The three groups, or the one line of a server that cannot set agents up from here, or nothing while the first read runs.
    pub(super) fn agent_setup_groups(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let (platform, place) = self.models_place(cx);
        match &self.pages.agent_setup.phase {
            Phase::Loading => Vec::new(),
            Phase::Unsupported(status) => {
                vec![group_with(None, vec![text_line(setup::unsupported_text(*status, platform, &place))], None)]
            }
            Phase::Loaded(state) => {
                let relay = self.state.read(cx).setup.as_ref().map(|s| ironpet_shell_core::sign_in_relay::should_relay(s.client.base_url())).unwrap_or(false);
                let mut groups = vec![self.claude_group(state, platform, &place, relay, cx), self.builtin_group(state, platform, &place, relay, cx)];
                groups.push(self.programs_group(state, platform, &place));
                groups
            }
        }
    }

    /// Runs a button of the groups. A ChatGPT sign-in answers the address that this computer's browser opens.
    pub(super) fn agent_setup_run(&mut self, action: SetupAction, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.agent_setup.run(client, &action);
            match pages.agent_setup.take_open_url() {
                Some(url) => Effect::Open(url),
                None => Effect::None,
            }
        });
    }

    /// Saves the program typed for an agent when its field commits and the text changed.
    fn save_program(&mut self, agent: &str, cx: &mut Context<Self>) {
        let Some(synced) = self.inputs.programs.get(agent) else { return };
        let text = synced.input.read(cx).text().trim().to_string();
        let saved = self.pages.agent_setup.loaded().and_then(|s| s.programs.iter().find(|r| r.id == agent)).map(|r| r.value.clone()).unwrap_or_default();
        if text == saved {
            return;
        }
        self.agent_setup_run(SetupAction::Program { id: agent.to_string(), program: text }, cx);
    }

    /// One field for each program row. The typed text stays while another row changes.
    pub(super) fn sync_program_inputs(&mut self, cx: &mut Context<Self>) {
        let rows = self.pages.agent_setup.loaded().map(|s| s.programs.clone()).unwrap_or_default();
        self.inputs.programs.retain(|key, _| rows.iter().any(|r| &r.id == key));
        for row in &rows {
            if !self.inputs.programs.contains_key(&row.id) {
                let input = cx.new(|cx| TextInput::new(row.default.clone(), cx).commit_on_blur());
                let agent = row.id.clone();
                cx.subscribe(&input, move |this, _, _: &InputEvent, cx| this.save_program(&agent, cx)).detach();
                self.inputs.programs.insert(row.id.clone(), Synced::new(input));
            }
            if let Some(synced) = self.inputs.programs.get_mut(&row.id) {
                synced.sync(&row.value, false, cx);
            }
        }
    }

    fn setup_button(&self, key: &str, label: &str, colour: u32, action: SetupAction, cx: &mut Context<Self>) -> Stateful<Div> {
        button(id("agent-setup", key), label.to_string(), colour).on_click(cx.listener(move |this, _, _, cx| this.agent_setup_run(action.clone(), cx)))
    }

    fn download_buttons(&self, key: &str, spec: DownloadButton, start: SetupAction, cancel: Option<SetupAction>, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let mut row = div().flex().items_center().gap_2();
        if spec.enabled {
            row = row.child(self.setup_button(&format!("{key}-start"), spec.title, p.text, start, cx));
        } else {
            row = row.child(div().px_3().py_1().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(spec.title));
        }
        if let (true, Some(action)) = (spec.cancel, cancel) {
            row = row.child(self.setup_button(&format!("{key}-cancel"), "Cancel", p.text, action, cx));
        }
        row
    }

    /// The status line of a download, with a bar while it runs.
    fn status_block(status: &Status, extra: Option<String>) -> Div {
        let p = ui::palette();
        let small = |text: String, colour: u32| div().text_size(crate::ui::tpx(11.0)).text_color(rgb(colour)).child(text);
        let mut block = div().flex().flex_col().gap_1();
        match status {
            Status::Progress { fraction, text } => {
                if let Some(fraction) = fraction {
                    block = block.child(
                        div().h(px(4.0)).w_full().rounded_full().bg(ui::field_fill()).child(
                            div().h_full().rounded_full().bg(rgb(p.accent)).w(relative(fraction.clamp(0.0, 1.0) as f32)),
                        ),
                    );
                }
                let text = match fraction {
                    Some(fraction) => format!("{text} ({}%)", setup::percent(*fraction)),
                    None => text.clone(),
                };
                block = block.child(small(text, p.muted));
            }
            Status::Failed(message) => block = block.child(small(message.clone(), p.bad)),
            Status::Info(text) => block = block.child(small(text.clone(), p.muted)),
        }
        if let Some(extra) = extra {
            block = block.child(small(extra, p.muted));
        }
        block
    }

    fn row_with(left: Div, right: Div) -> Div {
        div().flex().items_center().gap_3().py_2().child(div().flex_1().min_w(px(0.0)).child(left)).child(div().flex_none().child(right))
    }

    fn claude_group(&self, state: &setup::AgentSetup, platform: Platform, place: &Place, relay: bool, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let c = &state.claude;
        let mut rows = Vec::new();
        let right = match setup::claude_button(c) {
            Some(spec) => self.download_buttons("claude", spec, SetupAction::ClaudeDownload, Some(SetupAction::ClaudeCancelDownload), cx),
            None => div(),
        };
        rows.push(Self::row_with(Self::status_block(&setup::claude_status(c), setup::claude_size(c)), right));
        if c.state == "ready" {
            let small = |text: String, colour: u32| div().text_size(crate::ui::tpx(11.0)).text_color(rgb(colour)).child(text);
            let (left, right) = match setup::claude_auth(c, platform, place, relay) {
                AuthRow::Checking(text) => (small(text.into(), p.muted), div()),
                AuthRow::SigningIn(text) => {
                    (small(text.into(), p.muted), div().child(self.setup_button("claude-sign-in-cancel", "Cancel", p.text, SetupAction::ClaudeCancelSignIn, cx)))
                }
                AuthRow::SignedIn { account } => {
                    (small(account, p.good), div().child(self.setup_button("claude-sign-out", "Sign out", p.text, SetupAction::ClaudeSignOut, cx)))
                }
                AuthRow::SignedOut { message, button, elsewhere } => {
                    let mut left = div().flex().flex_col().gap_1();
                    if let Some(message) = message {
                        left = left.child(small(message, p.bad));
                    }
                    left = left.child(small(elsewhere.unwrap_or_else(|| "Not signed in to Claude.".into()), p.muted));
                    let right = match button {
                        Some(title) => div().child(self.setup_button("claude-sign-in", title, p.text, SetupAction::ClaudeSignIn, cx)),
                        None => div(),
                    };
                    (left, right)
                }
            };
            rows.push(Self::row_with(left, right));
        }
        if let Some(error) = &self.pages.agent_setup.error {
            rows.push(text_line(error.clone()).text_color(rgb(p.bad)));
        }
        group_with(Some("Claude Code (Claude subscription)".into()), rows, Some(setup::claude_footer(platform, place)))
    }

    fn builtin_group(&self, state: &setup::AgentSetup, platform: Platform, place: &Place, relay: bool, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let b = &state.builtin;
        let mut rows = Vec::new();
        let spec = setup::builtin_button(b);
        rows.push(Self::row_with(Self::status_block(&setup::builtin_status(b), None), self.download_buttons("builtin", spec, SetupAction::BuiltinDownload, None, cx)));
        if !b.providers.is_empty() {
            let options: Vec<(String, String)> = b.providers.iter().map(|x| (x.id.clone(), x.name.clone())).collect();
            let select = self.select(id("select", "builtin-provider"), &b.provider, options, true, cx, |this, value, cx| {
                this.agent_setup_run(SetupAction::Provider(value), cx)
            });
            rows.push(line("Model provider", None, select));
        }
        if b.provider == "openai" {
            let choices = setup::OPENAI_AUTH_CHOICES
                .into_iter()
                .map(|(value, title)| {
                    segment(id("builtin-openai-auth", value), title, b.openai_auth == value, true).on_click(cx.listener(move |this, _, _, cx| {
                        this.agent_setup_run(SetupAction::OpenAiAuth(value.to_string()), cx)
                    }))
                })
                .collect();
            rows.push(super::stacked("OpenAI authentication", None, segmented(choices)));
        }
        if setup::uses_chatgpt(b) {
            rows.push(self.chatgpt_row(&b.chatgpt, platform, place, relay, cx));
        } else if let Some((feature, label)) = setup::key_feature(&b.provider) {
            if let Some(picker) = self.api_key_picker(feature, label, cx) {
                rows.push(picker);
            }
            if b.provider == "anthropic" {
                let link = div()
                    .id("builtin-get-key")
                    .text_size(crate::ui::tpx(12.0))
                    .text_color(rgb(p.accent))
                    .cursor_pointer()
                    .child("Get a key")
                    .on_click(|_, _, _| crate::tasks_view::open_in_browser(setup::ANTHROPIC_KEYS_URL));
                rows.push(Self::row_with(muted(setup::ANTHROPIC_CREDITS_NOTE), div().child(link)));
            }
        }
        group_with(Some("Built-in agent".into()), rows, Some(setup::builtin_footer(platform, place)))
    }

    fn chatgpt_row(&self, info: &setup::ChatGptInfo, platform: Platform, place: &Place, relay: bool, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let small = |text: String, colour: u32| div().text_size(crate::ui::tpx(11.0)).text_color(rgb(colour)).child(text);
        let sign_in = |this: &Self, title: &str, cx: &mut Context<Self>| this.setup_button("chatgpt-sign-in", title, p.text, SetupAction::ChatGptSignIn, cx);
        let sign_out = |this: &Self, cx: &mut Context<Self>| this.setup_button("chatgpt-sign-out", "Sign out", p.text, SetupAction::ChatGptSignOut, cx);
        let (left, right) = match setup::chatgpt_row(info, platform, place, relay) {
            ChatGptRow::SigningIn(text) => {
                (small(text.into(), p.muted), div().child(self.setup_button("chatgpt-cancel", "Cancel", p.text, SetupAction::ChatGptCancelSignIn, cx)))
            }
            ChatGptRow::SignedIn { account } => (small(account, p.good), div().child(sign_out(self, cx))),
            ChatGptRow::Expired { text, button, elsewhere } => {
                let mut left = div().flex().flex_col().gap_1().child(small(text, p.bad));
                if let Some(line) = elsewhere {
                    left = left.child(small(line, p.muted));
                }
                let mut right = div().flex().items_center().gap_2();
                if let Some(title) = button {
                    right = right.child(sign_in(self, title, cx));
                }
                (left, right.child(sign_out(self, cx)))
            }
            ChatGptRow::SignedOut { error, button, elsewhere } => {
                let mut left = div().flex().flex_col().gap_1();
                if let Some(error) = error {
                    left = left.child(small(error, p.bad));
                }
                left = left.child(small(elsewhere.unwrap_or_else(|| "Not signed in to ChatGPT.".into()), p.muted));
                let right = match button {
                    Some(title) => div().child(sign_in(self, title, cx)),
                    None => div(),
                };
                (left, right)
            }
        };
        Self::row_with(left, right)
    }

    fn programs_group(&self, state: &setup::AgentSetup, platform: Platform, place: &Place) -> Div {
        let p = ui::palette();
        let mut rows = Vec::new();
        if state.programs.is_empty() {
            rows.push(muted(setup::no_agents_text(platform, place)).py_2());
        }
        for row in &state.programs {
            let Some(synced) = self.inputs.programs.get(&row.id) else { continue };
            let mut body = div().flex().flex_col().child(line(row.name.clone(), None, div().w(px(280.0)).child(framed(synced.input.clone()))));
            if let Some(problem) = &row.problem {
                body = body.child(div().pb_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(problem.clone()));
            }
            rows.push(body);
        }
        group_with(Some("Agent programs".into()), rows, Some(setup::programs_footer(platform, place)))
    }
}
