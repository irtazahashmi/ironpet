//! The first-run screens: welcome, choose an agent, sign it in, apps, voice, screen, about you, choose a pet and a last screen. A progress bar and the pet's avatar
//! with a bubble sit over each step, as on the Mac.

use gpui::{
    div, img, prelude::*, px, rgb, Context, Div, Entity, EventEmitter, MouseButton, ScrollHandle,
    SharedString, Stateful, Window,
};
use ironpet_shell_core::atlas::AtlasRow;
use ironpet_shell_core::connections::{Account, MANAGE_URL};
use ironpet_shell_core::onboarding_steps::{
    self as steps, tile_connected, Question, VoiceChoice, TILES,
};
use ironpet_shell_core::setup::{missing_agents, AgentState, OnboardingModel, Platform, Step};

use crate::state::AppState;
use crate::tasks_view::open_in_browser;
use crate::text_input::{InputEvent, TextInput};
use crate::ui::{self, button, framed, muted, pill};

/// The width of the column the steps sit in.
const WIDTH: f32 = 560.0;

/// Sent once the pet is chosen. The main window then shows the sidebar and the chat.
pub struct OnboardingDone;

pub struct OnboardingView {
    state: Entity<AppState>,
    model: OnboardingModel,
    composio_key: Entity<TextInput>,
    voice_url: Entity<TextInput>,
    voice_model: Entity<TextInput>,
    voice_key: Entity<TextInput>,
    /// The "Something else" field of the About you question that is up.
    about_other: Entity<TextInput>,
    other_open: bool,
    /// The voice fields hold the host's values once.
    seeded: bool,
    about_scroll: ScrollHandle,
}

impl EventEmitter<OnboardingDone> for OnboardingView {}

impl OnboardingView {
    pub fn new(state: Entity<AppState>, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let mut view = Self::build(state, OnboardingModel::new(Platform::current()), cx);
        view.reload(cx);
        view
    }

    fn build(state: Entity<AppState>, model: OnboardingModel, cx: &mut Context<Self>) -> Self {
        let composio_key = cx.new(|cx| TextInput::masked("Composio API key", cx));
        let voice_url = cx.new(|cx| TextInput::new("http://localhost:8000/v1", cx));
        let voice_model = cx.new(|cx| TextInput::new("whisper-1", cx));
        let voice_key = cx.new(|cx| TextInput::masked("Optional", cx));
        let about_other = cx.new(|cx| TextInput::new("In your own words", cx));
        // Enter in a field sends it, as the button next to it does.
        cx.subscribe(&composio_key, |this, _, _: &InputEvent, cx| this.sign_in_composio(cx)).detach();
        cx.subscribe(&voice_key, |this, _, _: &InputEvent, cx| this.confirm_voice(cx)).detach();
        cx.subscribe(&about_other, |this, _, _: &InputEvent, cx| this.submit_about(cx)).detach();
        Self {
            state,
            model,
            composio_key,
            voice_url,
            voice_model,
            voice_key,
            about_other,
            other_open: false,
            seeded: false,
            about_scroll: ScrollHandle::new(),
        }
    }

    /// A view with a model that was filled before, for previews. `other` is the text of the open "Something else" field.
    #[cfg(feature = "previews")]
    pub fn with_model(
        state: Entity<AppState>,
        model: OnboardingModel,
        other: Option<&str>,
        cx: &mut Context<Self>,
    ) -> Self {
        let mut view = Self::build(state, model, cx);
        view.seed_voice(cx);
        if view.model.voice_choice() == Some(VoiceChoice::Server) {
            view.voice_key.update(cx, |i, cx| i.set_text("sk-preview-key", cx));
        }
        if let Some(text) = other {
            view.other_open = true;
            view.about_other.update(cx, |i, cx| i.set_text(text, cx));
        }
        view
    }

    /// Puts the host's server address and model into the voice fields, once.
    fn seed_voice(&mut self, cx: &mut Context<Self>) {
        if self.seeded || !self.model.form().loaded() || self.model.step() != Step::Voice {
            return;
        }
        self.seeded = true;
        let (url, name) = (self.model.voice_url().to_string(), self.model.voice_model().to_string());
        self.voice_url.update(cx, |i, cx| i.set_text(&url, cx));
        self.voice_model.update(cx, |i, cx| i.set_text(&name, cx));
    }

    /// Runs a model change against the host off the UI thread, then shows the changed model.
    fn run(
        &mut self,
        cx: &mut Context<Self>,
        work: impl FnOnce(&mut OnboardingModel, &ironpet_shell_core::client::Client) + Send + 'static,
    ) {
        let Some(setup) = self.state.read(cx).setup.clone() else {
            return;
        };
        let mut model = self.model.clone();
        let task = cx.background_spawn(async move {
            work(&mut model, &setup.client);
            model
        });
        cx.spawn(async move |this, cx| {
            let model = task.await;
            let _ = this.update(cx, |this, cx| {
                let finished = model.finished();
                this.model = model;
                if let Some(url) = this.model.take_open() {
                    open_in_browser(&url);
                }
                this.seed_voice(cx);
                // A key is sent once, so the field is empty again when the host took it.
                if this.model.connections().account() == Account::SignedIn {
                    this.composio_key.update(cx, |i, cx| {
                        i.take_text(cx);
                    });
                }
                if this.model.step() != Step::Voice {
                    this.voice_key.update(cx, |i, cx| {
                        i.take_text(cx);
                    });
                }
                if finished {
                    cx.emit(OnboardingDone);
                }
                cx.notify();
            });
        })
        .detach();
    }

    fn reload(&mut self, cx: &mut Context<Self>) {
        self.run(cx, |model, client| model.load(client));
    }

    /// Reads what the step that was just reached shows.
    fn enter(&mut self, cx: &mut Context<Self>) {
        self.other_open = false;
        self.about_other.update(cx, |i, cx| {
            i.take_text(cx);
        });
        cx.notify();
        self.run(cx, |model, client| model.enter(client));
    }

    fn go_next(&mut self, cx: &mut Context<Self>) {
        self.model.next();
        self.enter(cx);
    }

    fn go_back(&mut self, cx: &mut Context<Self>) {
        self.model.back();
        self.enter(cx);
    }

    /// Saves the answers to the host, then moves on. A refusal keeps the summary and shows the host's message.
    fn go_next_about(&mut self, cx: &mut Context<Self>) {
        self.run(cx, |model, client| {
            if model.confirm_about(client) {
                model.enter(client);
            }
        });
    }

    fn skip(&mut self, cx: &mut Context<Self>) {
        self.model.skip();
        self.enter(cx);
    }

    fn sign_in_composio(&mut self, cx: &mut Context<Self>) {
        let key = self.composio_key.read(cx).text().to_string();
        self.run(cx, move |model, client| {
            model.sign_in_composio(client, &key);
        });
    }

    fn confirm_voice(&mut self, cx: &mut Context<Self>) {
        let url = self.voice_url.read(cx).text().to_string();
        let name = self.voice_model.read(cx).text().to_string();
        let key = self.voice_key.read(cx).text().to_string();
        self.run(cx, move |model, client| {
            if model.confirm_voice(client, &url, &name, &key) {
                model.enter(client);
            }
        });
    }

    fn confirm_screen(&mut self, cx: &mut Context<Self>) {
        self.run(cx, |model, client| {
            model.confirm_screen(client);
        });
    }

    /// Applies an About you change. The "Something else" field is emptied when the chat moved to another question.
    fn about_change(&mut self, cx: &mut Context<Self>, change: impl FnOnce(&mut OnboardingModel)) {
        let before = self.model.about().phase();
        change(&mut self.model);
        if self.model.about().phase() != before {
            self.other_open = false;
            self.about_other.update(cx, |i, cx| {
                i.take_text(cx);
            });
        }
        cx.notify();
    }

    fn chip(&mut self, chip: String, cx: &mut Context<Self>) {
        self.about_change(cx, move |model| model.choose_chip(&chip));
    }

    fn submit_about(&mut self, cx: &mut Context<Self>) {
        let other = self.about_other.read(cx).text().to_string();
        self.about_change(cx, move |model| model.submit_draft(&other));
    }

    fn change_answer(&mut self, question: Question, cx: &mut Context<Self>) {
        let other = self.model.start_change(question);
        self.other_open = !other.is_empty();
        self.about_other.update(cx, |i, cx| i.set_text(&other, cx));
        cx.notify();
    }
}

/// A rounded answer choice. `checked` is None for a single choice and a tick state for a multiple one.
fn chip(id: impl Into<gpui::ElementId>, label: impl Into<SharedString>, checked: Option<bool>, dashed: bool, prominent: bool) -> Stateful<Div> {
    let p = ui::palette();
    let on = checked == Some(true) || prominent;
    let mark = match checked {
        Some(true) => "[x] ",
        Some(false) => "[ ] ",
        None => "",
    };
    let chip = div()
        .id(id)
        .px_3()
        .py_1p5()
        .rounded_full()
        .border_1()
        .text_sm()
        .cursor_pointer()
        .bg(rgb(if on { p.field_hover } else { p.field_bg }))
        .border_color(rgb(if on { p.accent } else { p.field_hover }))
        .text_color(rgb(if on { p.accent } else { p.text }))
        .child(format!("{mark}{}", label.into()));
    if dashed {
        chip.border_dashed()
    } else {
        chip
    }
}

/// What the pet says, on the left.
fn pet_bubble(text: impl Into<SharedString>) -> Div {
    div()
        .flex()
        .child(
            div()
                .max_w(px(WIDTH - 60.0))
                .px_3()
                .py_2()
                .rounded(px(14.0))
                .bg(rgb(ui::palette().field_bg))
                .text_sm()
                .whitespace_normal()
                .child(text.into()),
        )
}

/// What the person said, on the right.
fn user_bubble(text: impl Into<SharedString>) -> Div {
    let p = ui::palette();
    div().flex().justify_end().child(
        div()
            .max_w(px(WIDTH - 120.0))
            .px_3()
            .py_2()
            .rounded(px(14.0))
            .bg(rgb(p.accent))
            .text_color(rgb(p.on_accent))
            .text_sm()
            .whitespace_normal()
            .child(text.into()),
    )
}

/// A card with a title and a text, for the explanations of a step.
fn info_card(title: &'static str, text: impl Into<SharedString>) -> Div {
    let _p = ui::palette();
    div()
        .flex_1()
        .min_w(px(0.0))
        .flex()
        .flex_col()
        .gap_1()
        .p_3()
        .rounded_md()
        .bg(crate::ui::card_fill())
        .child(div().text_sm().font_weight(gpui::FontWeight::SEMIBOLD).child(title))
        .child(muted(text.into()).whitespace_normal())
}

/// A labelled field of a card.
fn field(label: &'static str, input: Entity<TextInput>) -> Div {
    div().flex().flex_col().gap_1().child(muted(label)).child(div().flex().child(framed(input)))
}

impl Render for OnboardingView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let model = &self.model;
        let step = model.step();
        let (title, intro): (&str, &str) = match step {
            Step::Welcome => (
                "Welcome to ironpet",
                "A small pet that watches your coding agents and chats with them. Setup takes a minute.",
            ),
            Step::Agent => (
                "Choose your coding agent",
                "ironpet chats through an agent CLI that is already installed on this computer.",
            ),
            Step::SignIn => (
                "Sign in",
                "The agent signs in itself. Follow these steps, then continue.",
            ),
            Step::Apps => ("Your apps", steps::APPS_BUBBLE),
            Step::Voice => ("Voice", steps::VOICE_BUBBLE),
            Step::Screen => ("Screen memory", steps::SCREEN_BUBBLE),
            Step::AboutYou => ("About you", steps::ABOUT_INTRO),
            Step::Pet => (
                "Choose your pet",
                "Pick the pet that lives on your desktop.",
            ),
            Step::Ready => (
                "You are ready",
                "ironpet is set up. Open the chat from the sidebar, or from any app with your global hotkey.",
            ),
        };
        let avatar = {
            let frame = self.state.read(cx).sheet.as_ref().and_then(|sheet| {
                sheet.frames(&AtlasRow::idle()).and_then(|f| f.first().cloned())
            });
            let slot = div().flex_none().size(px(36.0));
            match frame {
                Some(frame) => slot.child(img(frame).size(px(36.0))),
                None => slot.rounded_full().bg(rgb(p.field_bg)),
            }
        };

        let radio = |on: bool| {
            div()
                .flex_none()
                .size(px(16.0))
                .rounded_full()
                .border_1()
                .border_color(rgb(if on { p.accent } else { p.muted }))
                .flex()
                .items_center()
                .justify_center()
                .when(on, |r| r.child(div().size(px(8.0)).rounded_full().bg(rgb(p.accent))))
        };
        let back = |cx: &mut Context<Self>| {
            button("back", "Back", p.muted).on_click(cx.listener(|this, _, _, cx| this.go_back(cx)))
        };
        let primary = |id: &'static str, label: &'static str| {
            div()
                .id(id)
                .px_4()
                .py_1p5()
                .rounded_md()
                .bg(rgb(p.accent))
                .text_sm()
                .text_color(rgb(p.on_accent))
                .cursor_pointer()
                .child(label)
        };
        // A primary button that does nothing yet is drawn faint and has no click.
        let primary_if = |enabled: bool, id: &'static str, label: &'static str| {
            let button = primary(id, label);
            if enabled {
                button
            } else {
                button.opacity(0.4).cursor_default()
            }
        };
        let skip_button = |label: &'static str, cx: &mut Context<Self>| {
            button("skip", label, p.muted).on_click(cx.listener(|this, _, _, cx| this.skip(cx)))
        };

        let mut body = div().flex().flex_col().gap_2();
        let mut footer = div().flex().gap_2().mt_3().justify_end();
        match step {
            Step::Welcome => {
                footer = footer.child(primary("begin", "Continue").on_click(cx.listener(
                    |this, _, _, cx| {
                        this.model.begin();
                        cx.notify();
                    },
                )));
            }
            Step::Agent => {
                if !model.loaded() {
                    body = body.child(muted("Looking for agents on this computer"));
                } else if model.agents().is_empty() {
                    body = body
                        .child(muted(
                            "No supported agent CLI was found. Install Claude Code, Codex or Cursor, then check again.",
                        ))
                        .child(button("recheck", "Check again", p.text).on_click(
                            cx.listener(|this, _, _, cx| this.reload(cx)),
                        ));
                }
                for (ix, row) in model.agents().iter().enumerate() {
                    let id = row.id.clone();
                    let (label, colour) = match row.state {
                        AgentState::Found => ("Detected", p.good),
                        AgentState::NeedsSignIn => ("Needs sign-in", p.warn),
                        AgentState::SignedIn => ("Signed in", p.good),
                    };
                    body = body.child(
                        div()
                            .id(("agent", ix))
                            .flex()
                            .items_center()
                            .gap_3()
                            .px_3()
                            .py_2()
                            .rounded_md()
                            .bg(rgb(p.field_bg))
                            .cursor_pointer()
                            .hover(|s| s.bg(rgb(p.field_hover)))
                            .on_click(cx.listener(move |this, _, _, cx| {
                                let id = id.clone();
                                this.run(cx, move |model, client| model.choose_agent(client, &id));
                            }))
                            .child(radio(row.current))
                            .child(div().flex_1().text_sm().child(row.name.clone()))
                            .child(pill(label, colour)),
                    );
                }
                let missing = if model.loaded() { missing_agents(model.agents()) } else { vec![] };
                if !missing.is_empty() {
                    body = body.child(
                        div()
                            .mt_2()
                            .text_xs()
                            .font_weight(gpui::FontWeight::SEMIBOLD)
                            .text_color(rgb(p.muted))
                            .child("NOT INSTALLED"),
                    );
                    for name in missing {
                        body = body.child(
                            div()
                                .flex()
                                .items_center()
                                .gap_3()
                                .px_3()
                                .py_2()
                                .rounded_md()
                                .border_1()
                                .border_color(rgb(p.field_bg))
                                .text_sm()
                                .text_color(rgb(p.muted))
                                .child(div().flex_none().size(px(16.0)))
                                .child(div().flex_1().child(name))
                                .child(pill("Not installed", p.muted)),
                        );
                    }
                }
                footer = footer.child(back(cx));
            }
            Step::SignIn => {
                if let Some(offer) = model.runtime() {
                    body = body.child(ui::runtime_card(
                        offer,
                        None,
                        cx.listener(|this, _, _, cx| {
                            this.run(cx, |model, client| model.install_runtime(client));
                        }),
                    ));
                }
                for (ix, step) in model.sign_in_steps().into_iter().enumerate() {
                    body = body.child(
                        div()
                            .flex()
                            .gap_3()
                            .child(
                                div()
                                    .w(px(18.0))
                                    .text_sm()
                                    .text_color(rgb(p.muted))
                                    .child(format!("{}.", ix + 1)),
                            )
                            .child(div().flex_1().text_sm().whitespace_normal().child(step)),
                    );
                }
                footer = footer.child(back(cx)).child(primary("continue", "Continue").on_click(
                    cx.listener(|this, _, _, cx| this.go_next(cx)),
                ));
            }
            Step::Apps => {
                let connections = model.connections();
                let status = connections.status();
                match connections.account() {
                    Account::SignedIn => {
                        body = body.child(pet_bubble(steps::apps_summary(status)));
                        if steps::connected_names(status).len() < TILES.len() {
                            body = body.child(pet_bubble(
                                "Want to add the others now? Each one opens its own sign-in page.",
                            ));
                        }
                    }
                    Account::SigningIn => {
                        body = body.child(muted("Finish signing in in your browser on the host\u{2026}"));
                    }
                    Account::SignedOut => {
                        body = body.child(
                            div()
                                .flex()
                                .flex_col()
                                .gap_2()
                                .p_3()
                                .rounded_md()
                                .bg(crate::ui::card_fill())
                                .child(muted(steps::APPS_ABOUT).whitespace_normal())
                                .child(
                                    div()
                                        .flex()
                                        .gap_2()
                                        .child(framed(self.composio_key.clone()))
                                        .child(
                                            button("composio-sign-in", "Sign in with API key", p.accent)
                                                .on_click(cx.listener(|this, _, _, cx| this.sign_in_composio(cx))),
                                        ),
                                )
                                .child(
                                    div()
                                        .flex()
                                        .items_center()
                                        .gap_2()
                                        .child(
                                            div().flex_1().min_w(px(0.0)).child(muted(steps::APPS_PRIVACY).whitespace_normal()),
                                        )
                                        .child(
                                            button("composio-keys", "Get a key", p.text).on_click(
                                                cx.listener(|_, _, _, _| open_in_browser(MANAGE_URL)),
                                            ),
                                        ),
                                ),
                        );
                    }
                }
                let signed_in = connections.account() == Account::SignedIn;
                let mut grid = div().flex().flex_wrap().gap_2();
                for (ix, tile) in TILES.iter().enumerate() {
                    let slug = tile.slug;
                    let state: Div = if !signed_in {
                        div().child(pill("Sign in first", p.muted))
                    } else if tile_connected(status, slug) {
                        div().child(pill("Connected", p.good))
                    } else {
                        div().child(button(("connect", ix), "Connect", p.text).on_click(cx.listener(
                            move |this, _, _, cx| {
                                this.run(cx, move |model, client| model.connect_app(client, slug));
                            },
                        )))
                    };
                    grid = grid.child(
                        div()
                            .w(px((WIDTH - 8.0) / 2.0))
                            .flex()
                            .items_center()
                            .gap_2()
                            .px_3()
                            .py_2()
                            .rounded_md()
                            .bg(rgb(p.field_bg))
                            .opacity(if signed_in { 1.0 } else { 0.6 })
                            .child(div().flex_1().text_sm().child(tile.name))
                            .child(state),
                    );
                }
                body = body.child(grid);
                if signed_in {
                    body = body.child(
                        div()
                            .flex()
                            .flex_col()
                            .gap_2()
                            .child(muted("Connections live in your Composio account. Manage or remove them any time.").whitespace_normal())
                            .child(
                                div()
                                    .flex()
                                    .gap_2()
                                    .child(button("manage", "Manage in Composio", p.text).on_click(
                                        cx.listener(|_, _, _, _| open_in_browser(MANAGE_URL)),
                                    ))
                                    .child(button("check-apps", "Check again", p.text).on_click(
                                        cx.listener(|this, _, _, cx| {
                                            this.run(cx, |model, client| model.refresh_apps(client));
                                        }),
                                    )),
                            ),
                    );
                }
                footer = footer.child(back(cx)).child(skip_button("Skip apps", cx));
                let next = primary_if(model.can_continue(), "continue", "Continue");
                footer = footer.child(if model.can_continue() {
                    next.on_click(cx.listener(|this, _, _, cx| this.go_next(cx)))
                } else {
                    next
                });
            }
            Step::Voice => {
                let choice = model.voice_choice();
                let card = |id: &'static str, selected: bool| {
                    div()
                        .id(id)
                        .flex()
                        .flex_col()
                        .gap_1()
                        .p_3()
                        .rounded_md()
                        .border_2()
                        .border_color(rgb(if selected { p.accent } else { p.card_bg }))
                        .bg(crate::ui::card_fill())
                };
                let host_card = card("voice-host", choice == Some(VoiceChoice::Host))
                    .cursor_pointer()
                    .on_click(cx.listener(|this, _, _, cx| {
                        this.model.select_voice(VoiceChoice::Host);
                        cx.notify();
                    }))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap_2()
                            .child(div().text_sm().font_weight(gpui::FontWeight::SEMIBOLD).child("On the host"))
                            .child(pill("Private", p.good)),
                    )
                    .child(muted("Uses the speech models on the host. Works offline. Nothing you say leaves the host.").whitespace_normal())
                    .child(muted("The models are downloaded on the host, in its Settings, Voice.").whitespace_normal());
                let key_help = if model.voice_key_set() {
                    "A key is saved on the host. Paste a new one to replace it."
                } else {
                    "The host keeps the key and never sends it back. A local server needs none."
                };
                let server_card = card("voice-server", choice == Some(VoiceChoice::Server))
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(|this, _, _, cx| {
                            this.model.select_voice(VoiceChoice::Server);
                            cx.notify();
                        }),
                    )
                    .child(div().text_sm().font_weight(gpui::FontWeight::SEMIBOLD).child("A speech server"))
                    .child(
                        muted("Any OpenAI-compatible speech API. Faster to set up, but audio goes to that provider.")
                            .whitespace_normal(),
                    )
                    .child(div().mt_2().child(field("Base URL", self.voice_url.clone())))
                    .child(field("Transcription model", self.voice_model.clone()))
                    .child(field("API key", self.voice_key.clone()))
                    .child(muted(key_help).whitespace_normal());
                body = body.child(host_card).child(server_card);
                let label = if choice == Some(VoiceChoice::Server) { "Save and continue" } else { "Continue" };
                footer = footer.child(back(cx)).child(skip_button("Skip voice", cx));
                let next = primary_if(choice.is_some(), "continue", label);
                footer = footer.child(if choice.is_some() {
                    next.on_click(cx.listener(|this, _, _, cx| this.confirm_voice(cx)))
                } else {
                    next
                });
            }
            Step::Screen => {
                let choices = model.screen();
                let switch_row = |id: &'static str, title: &'static str, help: &'static str, on: bool, enabled: bool| {
                    let toggle = ui::switch(id, on, enabled);
                    div()
                        .flex()
                        .items_center()
                        .gap_3()
                        .py_2()
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.0))
                                .flex()
                                .flex_col()
                                .gap_0p5()
                                .child(div().text_sm().child(title))
                                .child(muted(help).whitespace_normal()),
                        )
                        .child(toggle)
                };
                let remember = switch_row("remember", "Remember my screen", steps::REMEMBER_HELP, choices.remember, true);
                let images = switch_row(
                    "images",
                    "Also read text from images",
                    steps::IMAGES_HELP,
                    choices.read_images,
                    choices.remember,
                );
                let mut retention = div().flex().flex_wrap().gap_1p5();
                for days in choices.retention_options() {
                    let chosen = days == choices.retention_days;
                    retention = retention.child(
                        button(("retention", days as usize), format!("{days} days"), if chosen { p.accent } else { p.text })
                            .on_click(cx.listener(move |this, _, _, cx| {
                                this.model.set_retention(days);
                                cx.notify();
                            })),
                    );
                }
                body = body
                    .child(
                        div()
                            .flex()
                            .gap_2()
                            .child(info_card("What it does", steps::SCREEN_DOES))
                            .child(info_card("What stays private", steps::screen_private(choices.retention_days))),
                    )
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .px_3()
                            .py_1()
                            .rounded_md()
                            .bg(crate::ui::card_fill())
                            .child(remember.id("remember-row").on_click(cx.listener(|this, _, _, cx| {
                                let on = !this.model.screen().remember;
                                this.model.set_remember(on);
                                cx.notify();
                            })))
                            .child(
                                images
                                    .id("images-row")
                                    .border_t_1()
                                    .border_color(rgb(p.field_bg))
                                    .on_click(cx.listener(|this, _, _, cx| {
                                        let on = !this.model.screen().read_images;
                                        this.model.set_read_images(on);
                                        cx.notify();
                                    })),
                            )
                            .child(
                                div()
                                    .py_2()
                                    .border_t_1()
                                    .border_color(rgb(p.field_bg))
                                    .flex()
                                    .flex_col()
                                    .gap_1p5()
                                    .child(div().text_sm().child("Keep captures for"))
                                    .child(retention),
                            ),
                    )
                    .child(muted(steps::SCREEN_NEEDS).whitespace_normal());
                footer = footer.child(back(cx)).child(skip_button("Skip", cx)).child(
                    primary("continue", if choices.remember { "Turn on" } else { "Continue" })
                        .on_click(cx.listener(|this, _, _, cx| this.confirm_screen(cx))),
                );
            }
            Step::AboutYou => {
                let about = model.about();
                let live = about.question();
                let mut chat = div().flex().flex_col().gap_2();
                let mut past = div().flex().flex_col().gap_2().opacity(0.5);
                for (question, answer) in about.history() {
                    if Some(question) != live {
                        past = past.child(pet_bubble(question.prompt())).child(user_bubble(answer.text()));
                    }
                }
                chat = chat.child(past);
                let other_text = self.about_other.read(cx).text().to_string();
                let drafted = model.draft_count(&other_text);
                if let Some(question) = live {
                    chat = chat.child(pet_bubble(if about.is_changing() { steps::ABOUT_CHANGING } else { question.prompt() }));
                    let mut chips = div().flex().flex_wrap().gap_1p5();
                    for (ix, label) in question.chips().iter().enumerate() {
                        let label = label.to_string();
                        let checked = question.multiple().then(|| model.picks().contains(&label));
                        let pick = label.clone();
                        chips = chips.child(
                            chip(("chip", ix), label, checked, false, false)
                                .on_click(cx.listener(move |this, _, _, cx| this.chip(pick.clone(), cx))),
                        );
                    }
                    chips = chips.child(chip("chip-other", "Something else", None, true, false).on_click(
                        cx.listener(|this, _, _, cx| {
                            this.other_open = !this.other_open;
                            cx.notify();
                        }),
                    ));
                    chat = chat.child(chips);
                    if self.other_open {
                        chat = chat.child(div().flex().child(framed(self.about_other.clone())));
                    }
                    chat = chat.child(muted(steps::ABOUT_PRIVACY).whitespace_normal());
                } else if model.choosing_change() {
                    chat = chat.child(pet_bubble(steps::ABOUT_CHANGE_PROMPT));
                    let mut chips = div().flex().flex_wrap().gap_1p5();
                    for (ix, question) in Question::ALL.iter().enumerate() {
                        let question = *question;
                        chips = chips.child(
                            chip(("change", ix), question.change_label(), None, false, false)
                                .on_click(cx.listener(move |this, _, _, cx| this.change_answer(question, cx))),
                        );
                    }
                    chips = chips.child(chip("change-cancel", "Never mind", None, false, false).on_click(
                        cx.listener(|this, _, _, cx| {
                            this.model.set_choosing_change(false);
                            cx.notify();
                        }),
                    ));
                    chat = chat.child(chips);
                } else {
                    let mut lines = div()
                        .flex()
                        .flex_col()
                        .gap_1p5()
                        .px_3()
                        .py_2()
                        .rounded(px(14.0))
                        .bg(rgb(p.field_bg));
                    for line in about.summary() {
                        lines = lines.child(
                            div()
                                .flex()
                                .gap_2()
                                .child(div().mt(px(6.0)).flex_none().size(px(5.0)).rounded_full().bg(rgb(p.accent)))
                                .child(div().flex_1().min_w(px(0.0)).text_sm().whitespace_normal().child(line)),
                        );
                    }
                    chat = chat
                        .child(pet_bubble(steps::ABOUT_THANKS))
                        .child(lines)
                        .child(
                            div()
                                .flex()
                                .gap_1p5()
                                .child(chip("confirm-about", "Sounds good", None, false, true).on_click(
                                    cx.listener(|this, _, _, cx| this.go_next_about(cx)),
                                ))
                                .child(chip("change-something", "Change something", None, false, false).on_click(
                                    cx.listener(|this, _, _, cx| {
                                        this.model.set_choosing_change(true);
                                        cx.notify();
                                    }),
                                )),
                        )
                        .child(muted(steps::ABOUT_SUMMARY_NOTE).whitespace_normal());
                }
                self.about_scroll.scroll_to_bottom();
                body = body.child(
                    div()
                        .id("about-chat")
                        .max_h(px(360.0))
                        .overflow_y_scroll()
                        .track_scroll(&self.about_scroll)
                        .child(chat),
                );
                footer = footer.child(back(cx));
                if live.is_some() {
                    footer = footer.child(skip_button("Skip questions", cx));
                    let multiple = live.is_some_and(Question::multiple);
                    if multiple || drafted > 0 {
                        let label = if drafted > 0 { format!("Continue \u{b7} {drafted} picked") } else { "Continue".to_string() };
                        let next = div()
                            .id("continue")
                            .px_4()
                            .py_1p5()
                            .rounded_md()
                            .bg(rgb(p.accent))
                            .text_sm()
                            .text_color(rgb(p.on_accent))
                            .child(label);
                        footer = footer.child(if drafted > 0 {
                            next.cursor_pointer().on_click(cx.listener(|this, _, _, cx| this.submit_about(cx)))
                        } else {
                            next.opacity(0.4)
                        });
                    }
                } else if !model.choosing_change() {
                    footer = footer.child(skip_button("Not now", cx)).child(
                        primary("continue", "Continue").on_click(cx.listener(|this, _, _, cx| this.go_next_about(cx))),
                    );
                }
            }
            Step::Pet => {
                for (ix, pet) in model.pets().iter().enumerate() {
                    let id = pet.id.clone();
                    body = body.child(
                        div()
                            .id(("pet", ix))
                            .flex()
                            .items_center()
                            .gap_3()
                            .px_3()
                            .py_2()
                            .rounded_md()
                            .bg(rgb(p.field_bg))
                            .cursor_pointer()
                            .hover(|s| s.bg(rgb(p.field_hover)))
                            .on_click(cx.listener(move |this, _, _, cx| {
                                let id = id.clone();
                                this.run(cx, move |model, client| model.choose_pet(client, &id));
                            }))
                            .child(radio(pet.selected))
                            .child(div().flex_1().text_sm().child(pet.name.clone()))
                            .when(pet.selected, |row| row.child(pill("Current", p.good))),
                    );
                }
                footer = footer.child(back(cx));
            }
            Step::Ready => {
                let agent = model.chosen().map(|a| a.name.clone()).unwrap_or_else(|| "your agent".into());
                let pet = model
                    .pets()
                    .iter()
                    .find(|p| p.selected)
                    .map(|p| p.name.clone())
                    .unwrap_or_else(|| "your pet".into());
                body = body
                    .child(div().text_sm().child(format!("Agent: {agent}")))
                    .child(div().text_sm().child(format!("Pet: {pet}")));
                for (label, answer) in model.summary() {
                    body = body.child(div().text_sm().whitespace_normal().child(format!(
                        "{label}: {}",
                        answer.unwrap_or("Skipped")
                    )));
                }
                body = body.child(muted("You can change all of these later in Settings."));
                footer = footer.child(back(cx)).child(primary("finish", "Start chatting").on_click(
                    cx.listener(|this, _, _, cx| {
                        this.model.finish();
                        if this.model.finished() {
                            cx.emit(OnboardingDone);
                        }
                        cx.notify();
                    }),
                ));
            }
        }

        let error: SharedString = model.error().unwrap_or_default().to_string().into();
        div()
            .id("onboarding")
            .size_full()
            .flex()
            .flex_col()
            .items_center()
            .overflow_y_scroll()
            .bg(rgb(p.content_bg))
            .text_color(rgb(p.text))
            .child(
                div()
                    .w(px(WIDTH))
                    .flex_none()
                    .my_auto()
                    .py_6()
                    .flex()
                    .flex_col()
                    .gap_4()
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap_1p5()
                            .child(
                                div()
                                    .h(px(4.0))
                                    .w_full()
                                    .rounded_full()
                                    .bg(rgb(p.field_bg))
                                    .child(
                                        div()
                                            .h_full()
                                            .w(px(WIDTH * step.fraction()))
                                            .rounded_full()
                                            .bg(rgb(p.accent)),
                                    ),
                            )
                            .child(muted(step.progress_label())),
                    )
                    .child(
                        div()
                            .flex()
                            .items_start()
                            .gap_3()
                            .child(avatar)
                            .child(
                                div()
                                    .flex_1()
                                    .min_w_0()
                                    .px_3()
                                    .py_2()
                                    .rounded(px(14.0))
                                    .bg(rgb(p.field_bg))
                                    .flex()
                                    .flex_col()
                                    .gap_1()
                                    .child(
                                        div()
                                            .text_base()
                                            .font_weight(gpui::FontWeight::SEMIBOLD)
                                            .child(title.to_string()),
                                    )
                                    .child(
                                        div()
                                            .text_sm()
                                            .text_color(rgb(p.muted))
                                            .whitespace_normal()
                                            .child(intro.to_string()),
                                    ),
                            ),
                    )
                    .child(body)
                    .child(footer)
                    .child(
                        div()
                            .min_h(px(20.0))
                            .text_xs()
                            .text_color(rgb(p.bad))
                            .whitespace_normal()
                            .child(error),
                    ),
            )
    }
}
