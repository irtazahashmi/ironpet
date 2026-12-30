//! One function per first-run step. Each returns the chat column (the pet's bubbles and the step's controls) and the buttons at the
//! right of the footer. The words are in `ironpet_shell_core::onboarding_shell` and `onboarding_steps`.

use gpui::{div, prelude::*, px, rgb, svg, AnyElement, Context, Div, MouseButton, SharedString, Window};
use ironpet_shell_core::connections::FlowState;
use ironpet_shell_core::onboarding_shell::{self as copy, Mark};
use ironpet_shell_core::onboarding_steps::{self as steps, tile_connected, Question, VoiceChoice, TILES};
use ironpet_shell_core::login_item;
use ironpet_shell_core::shortcuts::Shortcut;
use ironpet_shell_core::setup::{missing_agents, AgentScreen, ModelList, PetDraw};

use super::parts::*;
use super::{OnboardingDone, OnboardingSettings, OnboardingView, Parts};
use crate::tasks_view::open_in_browser;
use crate::ui;

fn column() -> Div {
    div().w_full().flex().flex_col().gap(px(10.0))
}

/// One agent: its tile, name with a badge, a line under it, and what sits at the right.
fn agent_card(
    id: impl Into<gpui::ElementId>,
    tile: Div,
    name: &str,
    line: impl Into<SharedString>,
    badge: Option<(SharedString, Tone)>,
    selected: bool,
    right: Option<AnyElement>,
) -> gpui::Stateful<Div> {
    div()
        .id(id)
        .w_full()
        .flex()
        .items_center()
        .gap(px(12.0))
        .px(px(14.0))
        .py(px(11.0))
        .rounded(px(12.0))
        .border_2()
        .border_color(if selected { rgb(0x0a7aff) } else { gpui::rgba(0) })
        .bg(if selected { selected_bg() } else { card_bg() })
        .child(tile)
        .child(
            div()
                .flex_1()
                .min_w(px(0.0))
                .flex()
                .flex_col()
                .gap(px(2.0))
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(8.0))
                        .child(div().text_size(crate::ui::tpx(14.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(SharedString::from(name.to_string())))
                        .when_some(badge, |d, (text, tone)| d.child(badge_el(text, tone))),
                )
                .child(div().text_size(crate::ui::tpx(12.5)).text_color(dim_text()).whitespace_normal().child(line.into())),
        )
        .when_some(right, |d, r| d.child(r))
}

fn badge_el(text: SharedString, tone: Tone) -> Div {
    badge(text, tone)
}

impl OnboardingView {
    /// A grey footer button that runs `act` when it is on.
    fn footer_button(
        &self,
        id: &'static str,
        label: &'static str,
        enabled: bool,
        cx: &mut Context<Self>,
        act: impl Fn(&mut Self, &mut Context<Self>) + 'static,
    ) -> AnyElement {
        let b = grey_button(id, label, enabled);
        if enabled {
            b.on_click(cx.listener(move |this, _, _, cx| act(this, cx))).into_any_element()
        } else {
            b.into_any_element()
        }
    }

    /// The skip button of a step, with the skip icon when the Mac has one.
    fn skip_button(&self, label: &'static str, icon: bool, cx: &mut Context<Self>) -> AnyElement {
        let b = if icon { grey_button_icon("skip", "icons/play.svg", label, true) } else { grey_button("skip", label, true) };
        b.on_click(cx.listener(|this, _, _, cx| this.skip(cx))).into_any_element()
    }

    pub(super) fn step_welcome(&mut self, window: &mut Window, cx: &mut Context<Self>) -> Parts {
        let sprite = self.sprite(cx);
        let name = self.state.read(cx).chrome.pet_name.clone();
        let start = grey_button("begin", "Let's set up", true)
            .h(px(28.0))
            .px(px(11.0))
            .text_size(crate::ui::tpx(13.5))
            .on_click(cx.listener(|this, _, _, cx| {
                this.model.begin();
                cx.notify();
            }));
        let chat = column()
            .child(pet_row(&sprite, true, bubble_rich(window, &[("Hi, I'm ", false), (name.as_str(), true), (", your desktop pet!", false)])))
            .child(pet_row(&sprite, false, bubble(copy::WELCOME_LIVES)))
            .child(pet_row(&sprite, false, bubble(copy::WELCOME_SETUP)))
            .child(indent(div().flex().child(start)));
        let not_now = grey_button("not-now", "Not now", true).on_click(cx.listener(|this, _, _, cx| {
            this.model.leave();
            cx.emit(OnboardingDone);
            cx.notify();
        }));
        Parts { chat, footer: vec![not_now.into_any_element()] }
    }

    pub(super) fn step_agent(&mut self, window: &mut Window, cx: &mut Context<Self>) -> Parts {
        match self.model.agent_screen() {
            AgentScreen::Pick => self.agent_pick(cx),
            AgentScreen::Builtin => self.agent_builtin(window, cx),
            AgentScreen::Models => self.agent_models(cx),
        }
    }

    fn agent_pick(&mut self, cx: &mut Context<Self>) -> Parts {
        let sprite = self.sprite(cx);
        let model = &self.model;
        let platform = model.platform();
        let mut chat = column();
        if !model.loaded() {
            chat = chat.child(pet_row(&sprite, true, bubble("Looking for agents on this PC\u{2026}")));
        } else {
            let rows = model.agents();
            let builtin_picked = model.builtin_selected();
            chat = chat.child(pet_row(&sprite, true, bubble(copy::agent_intro(rows, platform))));
            let mut list = column();
            if !rows.is_empty() {
                list = list.child(group_label(format!("On {}", copy::computer(platform))));
            }
            for (ix, row) in rows.iter().enumerate() {
                let id = row.id.clone();
                let (word, good) = copy::agent_badge(row);
                let on = row.current && !builtin_picked;
                list = list.child(
                    agent_card(
                        ("agent", ix),
                        agent_tile(&row.id, &row.name, 36.0),
                        &row.name,
                        copy::agent_detail(row),
                        Some((word.into(), if good { Tone::Good } else { Tone::Quiet })),
                        on,
                        Some(radio_pill(copy::agent_pill(row), on).into_any_element()),
                    )
                    .cursor_pointer()
                    .on_click(cx.listener(move |this, _, _, cx| {
                        let id = id.clone();
                        this.run(cx, move |model, client| {
                            model.select_agent(client, &id);
                        });
                    })),
                );
            }
            let (title, detail, badge_text) = if rows.is_empty() {
                (copy::BUILTIN_ALONE_TITLE, copy::BUILTIN_ALONE_DETAIL, copy::BUILTIN_ALONE_BADGE)
            } else {
                (copy::BUILTIN_TITLE, copy::BUILTIN_DETAIL, copy::BUILTIN_BADGE)
            };
            list = list.child(
                agent_card(
                    "builtin",
                    agent_tile("builtin", copy::BUILTIN_TITLE, 36.0),
                    title,
                    detail,
                    Some((badge_text.into(), if rows.is_empty() { Tone::Good } else { Tone::Info })),
                    builtin_picked,
                    Some(radio_pill(if builtin_picked { "Selected" } else { "Use this" }, builtin_picked).into_any_element()),
                )
                .cursor_pointer()
                .on_click(cx.listener(|this, _, _, cx| {
                    this.model.select_builtin();
                    cx.notify();
                })),
            );
            let missing = missing_agents(rows);
            if !missing.is_empty() {
                list = list.child(group_label("Not installed"));
                let mut grid = div().w_full().flex().flex_wrap().gap(px(10.0));
                let hint = if rows.is_empty() { "Not installed" } else { "Install it, then pick it here or in Settings." };
                for (ix, (id, name)) in missing.into_iter().enumerate() {
                    grid = grid.child(
                        div().w(px((CONTENT - 10.0) / 2.0)).opacity(0.5).child(agent_card(
                            ("missing", ix),
                            agent_tile(id, name, 36.0),
                            name,
                            hint,
                            (!rows.is_empty()).then(|| ("Not installed".into(), Tone::Quiet)),
                            false,
                            None,
                        )),
                    );
                }
                list = list.child(grid);
            }
            let note_text = if rows.is_empty() { copy::AGENT_NONE_NOTE } else { copy::AGENT_NOTE };
            list = list.child(
                div()
                    .w_full()
                    .flex()
                    .items_center()
                    .justify_between()
                    .gap(px(12.0))
                    .child(div().flex_1().child(note(NoteIcon::Info, note_text)))
                    .child(
                        div()
                            .flex()
                            .gap(px(14.0))
                            .child(link("acp", copy::AGENT_ACP).on_click(cx.listener(|this, _, _, cx| this.open_agent_settings(cx)))),
                    ),
            );
            chat = chat.child(indent(list));
        }
        let ready = model.loaded() && model.agent_ready();
        let footer = vec![self.footer_button("continue", "Continue", ready, cx, |this, cx| this.continue_agent(cx))];
        Parts { chat, footer }
    }

    /// The built-in agent: its download goes on while the person picks a provider and pastes a key.
    fn agent_builtin(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> Parts {
        let sprite = self.sprite(cx);
        let p = ui::palette();
        let state = self.model.builtin().cloned().unwrap_or_default();
        let providers: Vec<(String, String)> = if state.providers.is_empty() {
            vec![("anthropic".into(), "Anthropic".into()), ("openai".into(), "OpenAI".into()), ("openrouter".into(), "OpenRouter".into())]
        } else {
            state.providers.iter().map(|p| (p.id.clone(), p.name.clone())).collect()
        };
        let provider = if state.provider.is_empty() { providers[0].0.clone() } else { state.provider.clone() };
        let provider_name = providers.iter().find(|(id, _)| *id == provider).map_or(provider.clone(), |(_, n)| n.clone());
        let mut status = card().p(px(14.0)).flex().flex_col().gap(px(8.0));
        match state.state.as_str() {
            "installing" => {
                let phase = state.phase.clone().unwrap_or_else(|| "Downloading the built-in agent".into());
                status = status
                    .child(
                        div()
                            .flex()
                            .text_size(crate::ui::tpx(12.5))
                            .child(div().flex_1().child(phase))
                            .child(div().text_color(dim_text()).child(state.detail.clone().unwrap_or_default())),
                    )
                    .child(bar(state.fraction.unwrap_or(0.0)));
            }
            "ready" => {
                let version = state.version.clone().filter(|v| !v.is_empty()).map(|v| format!(" {v}")).unwrap_or_default();
                status = status.child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(6.0))
                        .text_size(crate::ui::tpx(12.5))
                        .child(svg().path("icons/check.svg").size(px(12.0)).text_color(rgb(0x30d158)))
                        .child(format!("The built-in agent{version} is ready.")),
                );
            }
            "failed" => {
                status = status
                    .child(div().text_size(crate::ui::tpx(12.5)).text_color(rgb(p.bad)).whitespace_normal().child(state.message.clone().unwrap_or_else(|| "The download failed.".into())))
                    .child(div().flex().child(grey_button("retry-builtin", "Try again", true).on_click(cx.listener(|this, _, _, cx| {
                        this.run(cx, |model, client| model.install_builtin(client));
                    }))));
            }
            _ => status = status.child(div().text_size(crate::ui::tpx(12.5)).text_color(dim_text()).child(copy::BUILTIN_WAITING)),
        }
        let mut tabs = div().flex().rounded(px(7.0)).border_1().border_color(ui::divider()).overflow_hidden().w(px(360.0));
        for (ix, (id, name)) in providers.iter().enumerate() {
            let on = *id == provider;
            let pick = id.clone();
            tabs = tabs.child(
                div()
                    .id(("provider", ix))
                    .flex_1()
                    .h(px(22.0))
                    .flex()
                    .items_center()
                    .justify_center()
                    .text_size(crate::ui::tpx(12.5))
                    .cursor_pointer()
                    .when(on, |d| d.bg(faint(0x2e)).font_weight(gpui::FontWeight::SEMIBOLD))
                    .child(SharedString::from(name.clone()))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        let pick = pick.clone();
                        this.run(cx, move |model, client| model.pick_provider(client, &pick));
                    })),
            );
        }
        let saved = state.key_set();
        let key_card = card()
            .p(px(14.0))
            .flex()
            .flex_col()
            .gap(px(6.0))
            .child(div().text_size(crate::ui::tpx(12.0)).text_color(dim_text()).child(format!("{provider_name} API key")))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.0))
                    .child(div().flex_1().child(neutral_field(self.builtin_key.clone())))
                    .child(
                        grey_button("save-key", if saved { "Replace key" } else { "Save key" }, true).on_click(cx.listener(|this, _, _, cx| this.save_builtin_key(cx))),
                    ),
            )
            .when(saved, |c| {
                c.child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(5.0))
                        .text_size(crate::ui::tpx(12.0))
                        .text_color(rgb(0x30d158))
                        .child(svg().path("icons/check.svg").size(px(11.0)).text_color(rgb(0x30d158)))
                        .child(format!("A {provider_name} key is saved.")),
                )
            })
            .child(note(NoteIcon::Lock, copy::BUILTIN_KEY_NOTE));
        let chat = column()
            .child(pet_row(&sprite, true, bubble(copy::BUILTIN_BUBBLE)))
            .child(indent(status))
            .child(pet_row(&sprite, true, bubble(copy::BUILTIN_KEY_BUBBLE)))
            .child(indent(tabs))
            .child(indent(key_card));
        let footer = vec![self.footer_button("continue", "Continue", true, cx, |this, cx| this.continue_builtin(cx))];
        Parts { chat, footer }
    }

    /// The Chat and Meeting summaries pop-ups. The agent's sign-in steps and runtime offer sit under them when they apply.
    fn agent_models(&mut self, cx: &mut Context<Self>) -> Parts {
        let sprite = self.sprite(cx);
        let model = &self.model;
        let agent = model.agent_in_use();
        let (id, name) = agent.map_or_else(|| ("".to_string(), "Your agent".to_string()), |a| (a.id, a.name));
        let list = model.model_list().clone();
        let mut options: Vec<(String, String)> = vec![(String::new(), "Default".into())];
        options.extend(list.models().iter().map(|m| (m.id.clone(), m.name.clone())));
        let loading = list == ModelList::Loading;
        let row = |key: &'static str, (title, detail): (&'static str, &'static str), chosen: Option<String>, cx: &mut Context<Self>| {
            let control: AnyElement = if loading {
                div().w(px(190.0)).text_size(crate::ui::tpx(12.0)).text_color(dim_text()).child("Reading the list\u{2026}").into_any_element()
            } else {
                self.model_select(key, chosen.unwrap_or_default(), options.clone(), cx).into_any_element()
            };
            div()
                .flex()
                .items_center()
                .gap(px(14.0))
                .px(px(14.0))
                .py(px(14.0))
                .child(agent_tile(&id, &name, 34.0))
                .child(
                    div()
                        .flex_1()
                        .min_w(px(0.0))
                        .flex()
                        .flex_col()
                        .gap(px(3.0))
                        .child(div().text_size(crate::ui::tpx(13.5)).font_weight(gpui::FontWeight::SEMIBOLD).child(title))
                        .child(div().text_size(crate::ui::tpx(12.5)).text_color(dim_text()).whitespace_normal().child(detail)),
                )
                .child(control)
        };
        let chat_choice = model.chat_model().map(str::to_string);
        let summary_choice = model.summary_model().map(str::to_string);
        let table = card()
            .flex()
            .flex_col()
            .child(row("chat", copy::MODELS_CHAT, chat_choice, cx))
            .child(div().border_t_1().border_color(ui::divider()).child(row("summary", copy::MODELS_SUMMARY, summary_choice, cx)));
        let mut chat = column()
            .child(pet_row(&sprite, true, bubble(copy::models_line(&name, &list))))
            .child(indent(table))
            .child(indent(
                div()
                    .w_full()
                    .flex()
                    .items_center()
                    .justify_between()
                    .gap(px(12.0))
                    .child(div().flex_1().child(note(NoteIcon::Info, copy::models_note(&name, &list))))
                    .child(link("defaults", copy::MODELS_DEFAULTS).on_click(cx.listener(|this, _, _, cx| {
                        this.model.use_default_models();
                        cx.notify();
                    }))),
            ));
        if let Some(offer) = model.runtime() {
            chat = chat.child(indent(ui::runtime_card(
                offer,
                None,
                cx.listener(|this, _, _, cx| {
                    this.run(cx, |model, client| model.install_runtime(client));
                }),
            )));
        }
        let steps_to_show = model.sign_in_steps();
        if list == ModelList::Unavailable && id != "builtin" && !steps_to_show.is_empty() {
            let mut steps_card = card().p(px(14.0)).flex().flex_col().gap(px(8.0)).child(
                div().text_size(crate::ui::tpx(12.0)).text_color(dim_text()).child(format!("If {name} needs a sign-in, do this on this computer")),
            );
            for (ix, text) in steps_to_show.into_iter().enumerate() {
                steps_card = steps_card.child(
                    div()
                        .flex()
                        .gap(px(10.0))
                        .text_size(crate::ui::tpx(13.5))
                        .child(div().w(px(18.0)).text_color(dim_text()).child(format!("{}.", ix + 1)))
                        .child(div().flex_1().whitespace_normal().child(text)),
                );
            }
            chat = chat.child(indent(steps_card));
        }
        let footer = vec![self.footer_button("continue", "Continue", !loading, cx, |this, cx| this.finish_agent(cx))];
        Parts { chat, footer }
    }

    /// A pop-up of the model screen: the chosen entry with arrows, and the entries in a list under it while it is open.
    fn model_select(&self, key: &'static str, chosen: String, options: Vec<(String, String)>, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let label = options.iter().find(|(v, _)| *v == chosen).map_or_else(|| chosen.clone(), |(_, l)| l.clone());
        let open = self.menu == Some(key);
        let trigger = div()
            .id(SharedString::from(format!("model-select-{key}")))
            .w(px(190.0))
            .h(px(24.0))
            .px(px(9.0))
            .flex()
            .items_center()
            .justify_between()
            .rounded(px(6.0))
            .bg(faint(0x1c))
            .text_size(crate::ui::tpx(12.0))
            .font_weight(gpui::FontWeight::SEMIBOLD)
            .cursor_pointer()
            .on_click(cx.listener(move |this, _, window, cx| {
                this.menu = if this.menu == Some(key) { None } else { Some(key) };
                window.focus(&this.menu_focus, cx);
                cx.notify();
            }))
            .child(div().min_w(px(0.0)).overflow_hidden().child(label))
            .child(svg().path("icons/chevron-updown.svg").size(px(11.0)).text_color(rgb(p.muted)));
        let panel = open.then(|| {
            let mut menu = div()
                .id(SharedString::from(format!("model-menu-{key}")))
                .debug_selector({
                    let id = format!("model-menu-{key}");
                    move || id.clone()
                })
                .w(px(260.0))
                .p_1()
                .rounded(px(8.0))
                .bg(ui::popover_bg())
                .border_1()
                .border_color(ui::popover_edge())
                .shadow_md()
                .flex()
                .flex_col();
            for (ix, (value, text)) in options.into_iter().enumerate() {
                let picked = value == chosen;
                menu = menu.child(
                    div()
                        .id((SharedString::from(format!("model-{key}")), ix))
                        .h(px(26.0))
                        .px_2()
                        .flex()
                        .items_center()
                        .gap_2()
                        .rounded_md()
                        .text_size(crate::ui::tpx(13.0))
                        .cursor_pointer()
                        .hover(|s| s.bg(crate::ui::hover_fill()))
                        .child(div().w(px(12.0)).when(picked, |c| c.child(svg().path("icons/check.svg").size(px(11.0)).text_color(rgb(p.text)))))
                        .child(SharedString::from(text))
                        .on_click(cx.listener(move |this, _, _, cx| {
                            this.menu = None;
                            let choice = (!value.is_empty()).then(|| value.clone());
                            if key == "chat" {
                                this.model.set_chat_model(choice);
                            } else {
                                this.model.set_summary_model(choice);
                            }
                            cx.notify();
                        })),
                );
            }
            menu.into_any_element()
        });
        let view = cx.entity().downgrade();
        ui::dropdown(SharedString::from(format!("model-overlay-{key}")), trigger, ui::Edge::Right, panel, move |_, app| {
            let _ = view.update(app, |this, cx| {
                this.menu = None;
                cx.notify();
            });
        })
    }

    /// Open at login: the switch, and the system's refusal with a button for its list of startup apps.
    pub(super) fn step_login(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> Parts {
        let sprite = self.sprite(cx);
        let p = ui::palette();
        let platform = self.model.platform();
        let login = self.model.login().clone();
        let mut card_el = card().px(px(14.0)).py(px(12.0)).max_w(px(560.0)).flex().flex_col().gap(px(10.0)).child(
            div()
                .id("login-row")
                .flex()
                .items_center()
                .gap(px(10.0))
                .cursor_pointer()
                .child(div().text_size(crate::ui::tpx(13.5)).child(copy::LOGIN_SWITCH))
                .child(ui::switch(("login", 1usize), login.enabled, true))
                .tooltip(ui::tooltip(login_item::how_it_works(platform)))
                .on_click(cx.listener(|this, _, _, cx| {
                    let on = !this.model.login().enabled;
                    this.model.set_login(on);
                    cx.notify();
                })),
        );
        if let Some(error) = login.error.clone() {
            card_el = card_el.child(div().text_size(crate::ui::tpx(12.5)).text_color(rgb(p.bad)).whitespace_normal().child(error));
            if let (Some(label), Some(url)) = (login_item::settings_label(platform), login_item::settings_url(platform)) {
                card_el = card_el.child(div().flex().child(grey_button("login-settings", label, true).on_click(cx.listener(move |_, _, _, _| open_in_browser(url)))));
            }
        }
        let chat = column().pl(px(50.0)).child(pet_row(&sprite, true, bubble(copy::LOGIN_BUBBLE))).child(indent(card_el));
        let footer = vec![
            self.skip_button("Skip", false, cx),
            self.footer_button("continue", "Continue", true, cx, |this, cx| this.confirm_login(cx)),
        ];
        Parts { chat, footer }
    }

    pub(super) fn step_apps(&mut self, window: &mut Window, cx: &mut Context<Self>) -> Parts {
        let sprite = self.sprite(cx);
        let model = &self.model;
        let connections = model.connections();
        let later = |cx: &mut Context<Self>| link("later", "I'll do this later in Settings").on_click(cx.listener(|this, _, _, cx| this.skip(cx)));
        let mut chat = column().child(pet_row(&sprite, true, bubble(steps::APPS_BUBBLE)));
        match steps::apps_summary(connections) {
            Some(summary) => {
                chat = chat.child(pet_row(&sprite, true, bubble(summary)));
                if steps::connected_names(connections).len() < TILES.len() {
                    chat = chat.child(pet_row(&sprite, false, bubble("Want to add the others now? Each one opens its own sign-in page.")));
                }
            }
            None => {
                let (before, after) = steps::APPS_ABOUT.split_once("Composio").unwrap_or((steps::APPS_ABOUT, ""));
                chat = chat.child(pet_row(&sprite, false, bubble_rich(window, &[(before, false), ("Composio", true), (after, false)])));
            }
        }
        // The Composio step: shown for the first Composio app, then the flow goes on to the app's own page.
        if let Some(step) = connections.flow_step() {
            let waiting = matches!(connections.flow(), FlowState::SigningInComposio(_));
            let mut card_el = card()
                .p(px(14.0))
                .flex()
                .flex_col()
                .gap(px(10.0))
                .child(div().text_size(crate::ui::tpx(13.5)).font_weight(gpui::FontWeight::SEMIBOLD).child(step.title.clone()))
                .child(div().text_size(crate::ui::tpx(12.5)).text_color(faint(0x99)).whitespace_normal().child(step.body.clone()));
            if waiting {
                card_el = card_el.child(note(NoteIcon::Wait, connections.flow_message().unwrap_or_default()));
            } else if self.apps_key_open {
                card_el = card_el.child(div().flex().items_center().gap(px(8.0)).child(neutral_field(self.composio_key.clone())).child(
                    grey_button("composio-use-key", "Use key", true).on_click(cx.listener(|this, _, _, cx| this.use_composio_key(cx))),
                ));
            }
            let mut buttons = div().flex().justify_end().gap(px(8.0)).child(
                grey_button("composio-cancel", "Cancel", true).on_click(cx.listener(|this, _, _, cx| {
                    this.apps_key_open = false;
                    this.run(cx, |model, client| model.cancel_connect(client));
                })),
            );
            if !waiting && !self.apps_key_open {
                buttons = buttons
                    .child(grey_button("composio-api-key", step.api_key_title, true).on_click(cx.listener(|this, _, _, cx| {
                        this.apps_key_open = true;
                        cx.notify();
                    })))
                    .child(
                        grey_button("composio-continue", step.continue_title, true)
                            .on_click(cx.listener(|this, _, _, cx| this.run(cx, |model, client| model.continue_with_composio(client)))),
                    );
            }
            chat = chat.child(indent(card_el.child(buttons)));
        }
        let mut grid = div().w_full().flex().flex_wrap().gap(px(10.0));
        for (ix, tile) in TILES.iter().enumerate() {
            let slug = tile.slug;
            let connected = tile_connected(connections, slug);
            let opening = connections.flow_busy() && connections.flow_slug() == Some(slug);
            let state: AnyElement = if connected {
                div()
                    .flex()
                    .items_center()
                    .gap(px(4.0))
                    .text_size(crate::ui::tpx(12.0))
                    .text_color(rgb(0x30d158))
                    .child(svg().path("icons/check.svg").size(px(11.0)).text_color(rgb(0x30d158)))
                    .child("Connected")
                    .into_any_element()
            } else if opening {
                div().text_size(crate::ui::tpx(11.0)).text_color(faint(0x59)).child("Opening\u{2026}").into_any_element()
            } else {
                grey_button(("connect", ix), "Connect", true)
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.run(cx, move |model, client| model.connect_app(client, slug));
                    }))
                    .into_any_element()
            };
            let route = connections.tile_of(slug).map(|t| t.route_label()).unwrap_or("");
            grid = grid.child(
                div()
                    .w(px((CONTENT - 20.0) / 3.0))
                    .h(px(56.0))
                    .px(px(12.0))
                    .flex()
                    .items_center()
                    .gap(px(10.0))
                    .rounded(px(12.0))
                    .bg(card_bg())
                    .child(app_tile(slug))
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .flex()
                            .flex_col()
                            .child(div().text_size(crate::ui::tpx(13.5)).whitespace_normal().child(tile.name))
                            .child(div().text_size(crate::ui::tpx(10.5)).text_color(faint(0x99)).child(route)),
                    )
                    .child(state),
            );
        }
        chat = chat.child(indent(grid));
        let message = connections.flow_message().filter(|_| !connections.flow_shows_step()).or(connections.problem().map(str::to_string));
        if let Some(message) = message {
            chat = chat.child(indent(note(NoteIcon::Wait, message)));
        }
        chat = chat.child(indent(
            div()
                .w_full()
                .flex()
                .items_center()
                .justify_between()
                .gap(px(12.0))
                .child(div().flex_1().child(note(NoteIcon::Lock, steps::APPS_PRIVACY)))
                .child(div().flex().gap(px(12.0)).child(later(cx))),
        ));
        let can = self.model.can_continue();
        let footer = vec![
            self.skip_button("Skip apps", false, cx),
            self.footer_button("continue", "Continue", can, cx, |this, cx| this.go_next(cx)),
        ];
        Parts { chat, footer }
    }
}

/// The stand-in for an app's icon: a coloured square with its first letter.
fn app_tile(slug: &str) -> Div {
    let (fill, letter) = match slug {
        "gmail" => (0xea4335, "M"),
        "googlecalendar" => (0x4285f4, "31"),
        "slack" => (0x4a154b, "S"),
        "notion" => (0x191919, "N"),
        "outlook" => (0x0a64ad, "O"),
        "github" => (0x24292f, "G"),
        _ => (0x555b66, "?"),
    };
    letter_tile(30.0, fill, letter)
}

/// A labelled field of a card.
fn field(label: &'static str, input: gpui::Entity<crate::text_input::TextInput>) -> Div {
    div()
        .flex()
        .flex_col()
        .gap(px(4.0))
        .child(div().text_size(crate::ui::tpx(12.0)).text_color(dim_text()).child(label))
        .child(div().flex().child(neutral_field(input)))
}

impl OnboardingView {
    pub(super) fn step_voice(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> Parts {
        let sprite = self.sprite(cx);
        let model = &self.model;
        let choice = model.voice_choice();
        let speech = model.speech();
        let failed = speech.is_some_and(|s| s.models.iter().any(|m| m.required && m.state == "failed"));
        let panel = choice == Some(VoiceChoice::Host) && speech.is_some_and(|s| s.ready || s.downloading || failed);
        let mut chat = column().child(pet_row(&sprite, true, bubble(steps::VOICE_BUBBLE)));
        if let (true, Some(state)) = (panel, speech) {
            let mut downloads = card().p(px(14.0)).flex().flex_col().gap(px(10.0));
            for (ix, row) in copy::voice_rows(state).into_iter().enumerate() {
                let icon = if ix == 0 { "icons/microphone.svg" } else { "icons/sparkle.svg" };
                downloads = downloads.child(
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(5.0))
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .gap(px(8.0))
                                .text_size(crate::ui::tpx(12.5))
                                .child(svg().path(icon).size(px(12.0)).text_color(dim_text()))
                                .child(div().flex_1().child(format!("{} \u{b7} {}", row.title, row.model)))
                                .child(div().text_color(dim_text()).child(row.status)),
                        )
                        .child(bar(row.fraction)),
                );
            }
            let shortcut = {
                let saved = self.state.read(cx).setup.as_ref().map(|s| s.settings.load());
                saved.map_or_else(
                    || Shortcut::Voice.default_text().to_string(),
                    |settings| Shortcut::Voice.text(&settings),
                )
            };
            let ready = state.ready;
            let trying = self.trying_voice;
            let try_button = grey_button_icon("try-voice", "icons/play.svg", if trying { "Speaking\u{2026}" } else { "Try my voice" }, ready && !trying);
            let try_button = if ready && !trying {
                try_button.on_click(cx.listener(|this, _, _, cx| this.try_voice(cx)))
            } else {
                try_button
            };
            let side: AnyElement = match &self.try_error {
                Some(error) => div().flex_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(ui::palette().bad)).whitespace_normal().child(error.clone()).into_any_element(),
                None if !ready => div().flex_1().text_size(crate::ui::tpx(11.0)).text_color(faint(0x59)).child("Available when both downloads finish").into_any_element(),
                None => div().flex_1().into_any_element(),
            };
            downloads = downloads.child(
                div()
                    .pt(px(10.0))
                    .border_t_1()
                    .border_color(ui::divider())
                    .flex()
                    .items_center()
                    .gap(px(10.0))
                    .child(try_button)
                    .child(side)
                    .when(!shortcut.is_empty(), |d| {
                        d.child(div().text_size(crate::ui::tpx(11.0)).text_color(dim_text()).child(format!("Talk to me with {shortcut}")))
                    }),
            );
            if !state.downloading && !state.ready {
                downloads = downloads.child(div().flex().child(
                    grey_button("retry-download", "Retry download", true).on_click(cx.listener(|this, _, _, cx| {
                        this.run(cx, |model, client| model.download_speech(client));
                    })),
                ));
            }
            chat = chat
                .child(user_bubble(copy::VOICE_USER_BUBBLE))
                .child(pet_row(&sprite, true, bubble(copy::VOICE_DOWNLOADING_BUBBLE)))
                .child(indent(downloads));
        } else {
            let half = (CONTENT - 12.0) / 2.0;
            let card_for = |id: &'static str, on: bool| {
                div()
                    .id(id)
                    .w(px(half))
                    .flex_none()
                    .flex()
                    .flex_col()
                    .gap(px(8.0))
                    .p(px(14.0))
                    .rounded(px(12.0))
                    .border_2()
                    .border_color(if on { rgb(0x0a7aff) } else { faint(0x14) })
                    .bg(if on { selected_bg() } else { card_bg() })
            };
            let title = |icon: &'static str, text: &'static str, tint: u32| {
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.0))
                    .child(svg().path(icon).size(px(14.0)).text_color(rgb(tint)))
                    .child(div().text_size(crate::ui::tpx(14.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(text))
            };
            let dimmer = |text: &'static str| div().text_size(crate::ui::tpx(12.0)).text_color(dim_text()).whitespace_normal().child(text);
            let mut host = card_for("voice-host", choice == Some(VoiceChoice::Host))
                .cursor_pointer()
                .on_click(cx.listener(|this, _, _, cx| {
                    this.model.select_voice(VoiceChoice::Host);
                    cx.notify();
                }))
                .child(title("icons/desktop.svg", copy::VOICE_HOST_TITLE, 0x0a7aff).child(badge("Private", Tone::Good)))
                .child(dimmer(copy::VOICE_HOST_DETAIL));
            match speech {
                Some(state) if !state.models.is_empty() => {
                    let (plan, total) = copy::voice_plan(state);
                    for (ix, row) in plan.into_iter().enumerate() {
                        let icon = if ix == 0 { "icons/microphone.svg" } else { "icons/sparkle.svg" };
                        host = host.child(
                            div()
                                .flex()
                                .items_center()
                                .gap(px(8.0))
                                .child(svg().path(icon).size(px(12.0)).text_color(dim_text()))
                                .child(
                                    div()
                                        .flex_1()
                                        .flex()
                                        .flex_col()
                                        .child(div().text_size(crate::ui::tpx(12.5)).child(row.title))
                                        .child(div().text_size(crate::ui::tpx(10.5)).text_color(faint(0x66)).child(row.model)),
                                )
                                .child(div().text_size(crate::ui::tpx(12.0)).text_color(dim_text()).child(row.size)),
                        );
                    }
                    host = host.child(
                        div()
                            .mt(px(2.0))
                            .pt(px(8.0))
                            .border_t_1()
                            .border_color(ui::divider())
                            .flex()
                            .justify_between()
                            .text_size(crate::ui::tpx(12.0))
                            .font_weight(gpui::FontWeight::SEMIBOLD)
                            .child("Total download")
                            .child(total),
                    );
                }
                _ => host = host.child(dimmer("The host downloads the models once you continue.")),
            }
            let key_help = if model.voice_key_set() {
                "A key is saved on the host. Paste a new one to replace it."
            } else {
                copy::VOICE_API_KEY_NOTE
            };
            let selected_api = choice == Some(VoiceChoice::Server);
            let api = card_for("voice-server", selected_api)
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|this, _, _, cx| {
                        this.model.select_voice(VoiceChoice::Server);
                        cx.notify();
                    }),
                )
                .child(title("icons/dash-cloud.svg", copy::VOICE_API_TITLE, if selected_api { 0x0a7aff } else { ui::palette().muted }))
                .child(dimmer(copy::VOICE_API_DETAIL))
                .child(field("Base URL", self.voice_url.clone()))
                .child(field("Transcription model", self.voice_model.clone()))
                .child(field("API key", self.voice_key.clone()))
                .child(note(NoteIcon::Lock, key_help));
            chat = chat.child(indent(div().w_full().flex().gap(px(12.0)).child(host).child(api)));
        }
        let (label, enabled): (&'static str, bool) = match (panel, choice) {
            (true, _) => ("Continue", true),
            (false, Some(VoiceChoice::Host)) => ("Download and continue", true),
            (false, Some(VoiceChoice::Server)) => ("Save and continue", true),
            (false, None) => ("Continue", false),
        };
        let footer = vec![
            self.skip_button("Skip voice", true, cx),
            self.footer_button("continue", label, enabled, cx, move |this, cx| {
                if panel {
                    this.go_next(cx);
                } else {
                    this.confirm_voice(cx);
                }
            }),
        ];
        Parts { chat, footer }
    }

    pub(super) fn step_screen(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> Parts {
        let sprite = self.sprite(cx);
        let choices = self.model.screen().clone();
        let half = (CONTENT - 10.0) / 2.0;
        let info = |icon: &'static str, tint: u32, title: &'static str, text: String| {
            card()
                .w(px(half))
                .flex_none()
                .p(px(14.0))
                .flex()
                .flex_col()
                .gap(px(6.0))
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(8.0))
                        .child(svg().path(icon).size(px(14.0)).text_color(rgb(tint)))
                        .child(div().text_size(crate::ui::tpx(13.5)).font_weight(gpui::FontWeight::SEMIBOLD).child(title)),
                )
                .child(div().text_size(crate::ui::tpx(12.0)).text_color(dim_text()).whitespace_normal().child(text))
        };
        let switch_row = |id: &'static str, title: &'static str, help: &'static str, on: bool, enabled: bool, bold: bool| {
            div()
                .id(id)
                .flex()
                .items_center()
                .gap(px(12.0))
                .py(px(10.0))
                .child(
                    div()
                        .flex_1()
                        .min_w(px(0.0))
                        .flex()
                        .flex_col()
                        .gap(px(2.0))
                        .child(
                            div()
                                .text_size(crate::ui::tpx(13.5))
                                .when(bold, |d| d.font_weight(gpui::FontWeight::SEMIBOLD))
                                .child(title),
                        )
                        .child(div().text_size(crate::ui::tpx(11.5)).text_color(dim_text()).whitespace_normal().child(help)),
                )
                .child(ui::switch((id, 1usize), on, enabled))
        };
        let mut retention = div().flex().gap(px(6.0));
        for days in choices.retention_options() {
            let chosen = days == choices.retention_days;
            retention = retention.child(
                div()
                    .id(("retention", days as usize))
                    .h(px(22.0))
                    .px(px(8.0))
                    .flex()
                    .items_center()
                    .rounded(px(6.0))
                    .text_size(crate::ui::tpx(12.0))
                    .cursor_pointer()
                    .bg(if chosen { rgb(0x0a7aff) } else { faint(0x14) })
                    .text_color(if chosen { rgb(0xffffff) } else { rgb(ui::palette().text) })
                    .child(format!("{days} days"))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.model.set_retention(days);
                        cx.notify();
                    })),
            );
        }
        let toggles = card()
            .px(px(14.0))
            .flex()
            .flex_col()
            .child(
                switch_row("remember", "Remember my screen", steps::REMEMBER_HELP, choices.remember, true, true).on_click(
                    cx.listener(|this, _, _, cx| {
                        let on = !this.model.screen().remember;
                        this.model.set_remember(on);
                        cx.notify();
                    }),
                ),
            )
            .child(
                div().border_t_1().border_color(ui::divider()).child(
                    switch_row("images", "Also read text from images", steps::IMAGES_HELP, choices.read_images, choices.remember, false)
                        .on_click(cx.listener(|this, _, _, cx| {
                            let on = !this.model.screen().read_images;
                            this.model.set_read_images(on);
                            cx.notify();
                        })),
                ),
            )
            .child(
                div()
                    .border_t_1()
                    .border_color(ui::divider())
                    .py(px(10.0))
                    .flex()
                    .items_center()
                    .justify_between()
                    .child(div().text_size(crate::ui::tpx(13.5)).child("Keep captures for"))
                    .child(retention),
            );
        let mut chat = column()
            .child(pet_row(&sprite, true, bubble(steps::SCREEN_BUBBLE)))
            .child(indent(
                div()
                    .w_full()
                    .flex()
                    .gap(px(10.0))
                    .child(info("icons/search.svg", 0x0a7aff, "What it does", steps::SCREEN_DOES.to_string()))
                    .child(info("icons/shield-check.svg", 0x30d158, "What stays private", steps::screen_private(choices.retention_days))),
            ))
            .child(indent(toggles));
        if choices.remember {
            let mut perms = card().px(px(14.0)).flex().flex_col();
            let mut rows = vec![copy::PERMISSION_ACCESSIBILITY];
            if choices.read_images {
                rows.push(copy::PERMISSION_RECORDING);
            }
            for (ix, (title, line)) in rows.into_iter().enumerate() {
                perms = perms.child(
                    div()
                        .when(ix > 0, |d| d.border_t_1().border_color(ui::divider()))
                        .py(px(10.0))
                        .flex()
                        .items_center()
                        .gap(px(12.0))
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.0))
                                .flex()
                                .flex_col()
                                .gap(px(2.0))
                                .child(div().text_size(crate::ui::tpx(13.5)).font_weight(gpui::FontWeight::SEMIBOLD).child(title))
                                .child(div().text_size(crate::ui::tpx(11.5)).text_color(dim_text()).whitespace_normal().child(line)),
                        )
                        .child(badge(copy::PERMISSION_WHERE, Tone::Quiet)),
                );
            }
            chat = chat.child(indent(perms));
        }
        chat = chat.child(indent(note(NoteIcon::Info, steps::SCREEN_NEEDS)));
        let label = if choices.remember { "Turn on" } else { "Continue" };
        let footer = vec![
            self.skip_button("Skip", false, cx),
            self.footer_button("continue", label, true, cx, |this, cx| this.confirm_screen(cx)),
        ];
        Parts { chat, footer }
    }

    pub(super) fn step_about(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> Parts {
        let sprite = self.sprite(cx);
        let other_text = self.about_other.read(cx).text().to_string();
        let model = &self.model;
        let about = model.about();
        let live = about.question();
        let drafted = model.draft_count(&other_text);
        let mut chat = column();
        // The step's opening line and every answered question stay above, dimmed.
        let mut past = column().opacity(0.5);
        past = past.child(pet_row(&sprite, true, bubble(steps::ABOUT_INTRO)));
        for (question, answer) in about.history() {
            if Some(question) != live {
                past = past.child(pet_row(&sprite, false, bubble(question.prompt()))).child(user_bubble(answer.text()));
            }
        }
        chat = chat.child(past);
        if let Some(question) = live {
            chat = chat.child(pet_row(&sprite, true, bubble(if about.is_changing() { steps::ABOUT_CHANGING } else { question.prompt() })));
            let mut chips = div().w_full().flex().flex_wrap().gap(px(8.0));
            for (ix, label) in question.chips().iter().enumerate() {
                let label = label.to_string();
                let checked = question.multiple().then(|| model.picks().contains(&label));
                let pick = label.clone();
                chips = chips.child(
                    answer_chip(("chip", ix), label, checked, false, false).on_click(cx.listener(move |this, _, _, cx| this.chip(pick.clone(), cx))),
                );
            }
            chips = chips.child(answer_chip("chip-other", "Something else", None, true, false).on_click(cx.listener(|this, _, _, cx| {
                this.other_open = !this.other_open;
                cx.notify();
            })));
            chat = chat.child(indent(chips));
            if self.other_open {
                chat = chat.child(indent(div().flex().child(neutral_field(self.about_other.clone()))));
            }
            chat = chat.child(indent(note(NoteIcon::Info, steps::ABOUT_PRIVACY)));
        } else if model.choosing_change() {
            chat = chat.child(pet_row(&sprite, true, bubble(steps::ABOUT_CHANGE_PROMPT)));
            let mut chips = div().w_full().flex().flex_wrap().gap(px(8.0));
            for (ix, question) in Question::ALL.iter().enumerate() {
                let question = *question;
                chips = chips.child(
                    answer_chip(("change", ix), question.change_label(), None, false, false)
                        .on_click(cx.listener(move |this, _, _, cx| this.change_answer(question, cx))),
                );
            }
            chips = chips.child(answer_chip("change-cancel", "Never mind", None, false, false).on_click(cx.listener(|this, _, _, cx| {
                this.model.set_choosing_change(false);
                cx.notify();
            })));
            chat = chat.child(indent(chips));
        } else {
            let mut lines = card().max_w(px(BUBBLE_MAX)).px(px(14.0)).py(px(10.0)).flex().flex_col().gap(px(6.0));
            for line in about.summary() {
                lines = lines.child(
                    div()
                        .flex()
                        .gap(px(8.0))
                        .child(div().mt(px(7.0)).flex_none().size(px(5.0)).rounded_full().bg(rgb(0x0a7aff)))
                        .child(div().flex_1().min_w(px(0.0)).text_size(crate::ui::tpx(13.5)).whitespace_normal().child(line)),
                );
            }
            chat = chat
                .child(pet_row(&sprite, true, bubble(steps::ABOUT_THANKS)))
                .child(indent(lines))
                .child(indent(
                    div()
                        .flex()
                        .gap(px(8.0))
                        .child(answer_chip("confirm-about", "Sounds good", None, false, true).on_click(cx.listener(|this, _, _, cx| this.go_next_about(cx))))
                        .child(answer_chip("change-something", "Change something", None, false, false).on_click(cx.listener(|this, _, _, cx| {
                            this.model.set_choosing_change(true);
                            cx.notify();
                        }))),
                ))
                .child(indent(note(NoteIcon::Info, steps::ABOUT_SUMMARY_NOTE)));
        }
        let mut footer = Vec::new();
        if live.is_some() {
            footer.push(self.skip_button("Skip questions", true, cx));
            let multiple = live.is_some_and(Question::multiple);
            if multiple || drafted > 0 {
                let label: SharedString = if drafted > 0 { format!("Continue \u{b7} {drafted} picked").into() } else { "Continue".into() };
                let b = grey_button("continue", label, drafted > 0);
                footer.push(if drafted > 0 {
                    b.on_click(cx.listener(|this, _, _, cx| this.submit_about(cx))).into_any_element()
                } else {
                    b.into_any_element()
                });
            }
        } else if !model.choosing_change() {
            footer.push(self.skip_button("Not now", false, cx));
            footer.push(self.footer_button("continue", "Continue", true, cx, |this, cx| this.go_next_about(cx)));
        }
        Parts { chat, footer }
    }

    pub(super) fn step_pet(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> Parts {
        let sprite = self.sprite(cx);
        let model = &self.model;
        let mut grid = div().w_full().flex().flex_wrap().gap(px(10.0));
        for (ix, pet) in model.pets().iter().enumerate() {
            let id = pet.id.clone();
            let picture = self.pet_pictures.get(&pet.id).cloned().flatten().or_else(|| if pet.selected { sprite.clone() } else { None });
            grid = grid.child(
                div()
                    .id(("pet", ix))
                    .relative()
                    .w(px(157.0))
                    .flex()
                    .flex_col()
                    .items_center()
                    .gap(px(6.0))
                    .pt(px(12.0))
                    .pb(px(12.0))
                    .rounded(px(12.0))
                    .border_2()
                    .border_color(if pet.selected { rgb(0x0a7aff) } else { faint(0x14) })
                    .bg(if pet.selected { selected_bg() } else { card_bg() })
                    .cursor_pointer()
                    .on_click(cx.listener(move |this, _, _, cx| {
                        let id = id.clone();
                        this.run(cx, move |model, client| {
                            model.select_pet(client, &id);
                        });
                    }))
                    .child(avatar(&picture, 72.0, false))
                    .child(
                        div()
                            .text_size(crate::ui::tpx(12.5))
                            .when(pet.selected, |d| d.font_weight(gpui::FontWeight::SEMIBOLD))
                            .child(pet.name.clone()),
                    )
                    .when(pet.selected, |d| {
                        d.child(
                            div()
                                .absolute()
                                .top(px(8.0))
                                .right(px(8.0))
                                .size(px(18.0))
                                .rounded_full()
                                .bg(rgb(0x0a7aff))
                                .flex()
                                .items_center()
                                .justify_center()
                                .child(svg().path("icons/check.svg").size(px(10.0)).text_color(rgb(0xffffff))),
                        )
                    }),
            );
        }
        let (line, warn) = copy::pet_note(model.pet_draw(), &model.picked_pet_name());
        let icon = match (model.pet_draw(), warn) {
            (_, true) => NoteIcon::Warn,
            (PetDraw::Drawing(_), _) => NoteIcon::Wait,
            _ => NoteIcon::Info,
        };
        grid = grid.child(
            div()
                .w(px(324.0))
                .p(px(14.0))
                .flex()
                .flex_col()
                .gap(px(9.0))
                .rounded(px(12.0))
                .border_1()
                .border_dashed()
                .border_color(faint(0x30))
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(7.0))
                        .child(svg().path("icons/pencil.svg").size(px(12.0)).text_color(rgb(0x0a7aff)))
                        .child(div().text_size(crate::ui::tpx(13.5)).font_weight(gpui::FontWeight::SEMIBOLD).child("Create your own")),
                )
                .child(div().flex().child(neutral_field(self.pet_prompt.clone())))
                .child(note(icon, line)),
        );
        let chat = column().child(pet_row(&sprite, true, bubble(copy::PET_BUBBLE))).child(indent(grid));
        let footer = vec![
            self.footer_button("not-now", "Not now", true, cx, |this, cx| {
                this.model.continue_pet();
                this.enter(cx);
            }),
            self.footer_button("continue", "Continue", true, cx, |this, cx| {
                this.model.continue_pet();
                this.enter(cx);
            }),
        ];
        Parts { chat, footer }
    }

    pub(super) fn step_ready(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> Parts {
        let sprite = self.sprite(cx);
        let rows = self.model.ready_rows();
        let keys = {
            let saved = self.state.read(cx).setup.as_ref().and_then(|s| s.settings.load().hotkey);
            copy::shortcut_keys(saved.as_deref().unwrap_or(ironpet_shell_core::hotkey::DEFAULT_HOTKEY))
        };
        let mut chat = column().child(pet_row(
            &sprite,
            true,
            bubble(if rows.is_empty() { copy::READY_BUBBLE_EMPTY } else { copy::READY_BUBBLE }),
        ));
        if !rows.is_empty() {
            let mut table = card().flex().flex_col();
            for (ix, row) in rows.into_iter().enumerate() {
                let skipped = matches!(row.mark, Mark::Skipped(_));
                let mark: AnyElement = match row.mark {
                    Mark::Done => svg().path("icons/check.svg").size(px(14.0)).text_color(rgb(0x30d158)).into_any_element(),
                    Mark::Pending => svg().path("icons/import.svg").size(px(14.0)).text_color(dim_text()).into_any_element(),
                    Mark::Skipped(tab) => link(("setup", ix), "Set up in Settings")
                        .on_click(cx.listener(move |this, _, _, cx| {
                            this.model.finish();
                            cx.emit(OnboardingDone);
                            cx.emit(OnboardingSettings(tab));
                            cx.notify();
                        }))
                        .into_any_element(),
                };
                table = table.child(
                    div()
                        .flex()
                        .items_center()
                        .h(px(39.0))
                        .px(px(14.0))
                        .when(ix > 0, |d| d.border_t_1().border_color(ui::divider()))
                        .child(div().w(px(122.0)).flex_none().text_size(crate::ui::tpx(13.0)).text_color(dim_text()).child(row.label))
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.0))
                                .text_size(crate::ui::tpx(13.5))
                                .text_color(if skipped { faint(0x59) } else { rgb(ui::palette().text) })
                                .child(row.detail),
                        )
                        .child(mark),
                );
            }
            chat = chat.child(indent(table));
        }
        let mut chips = div().flex().gap(px(6.0));
        for key in keys {
            chips = chips.child(
                div()
                    .min_w(px(22.0))
                    .px(px(6.0))
                    .py(px(3.0))
                    .rounded(px(6.0))
                    .bg(faint(0x14))
                    .flex()
                    .justify_center()
                    .text_size(crate::ui::tpx(12.0))
                    .child(key),
            );
        }
        chat = chat.child(indent(
            card()
                .px(px(14.0))
                .py(px(12.0))
                .flex()
                .items_center()
                .justify_between()
                .child(div().text_size(crate::ui::tpx(13.5)).child(copy::SHORTCUT_HINT))
                .child(chips),
        ));
        let footer = vec![self.footer_button("finish", "Start", true, cx, |this, cx| {
            this.model.finish();
            if this.model.finished() {
                cx.emit(OnboardingDone);
            }
            cx.notify();
        })];
        Parts { chat, footer }
    }
}
