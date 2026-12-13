//! The first-run screens: welcome, choose an agent, sign it in, choose a pet and a last screen. A progress bar and the pet's avatar
//! with a bubble sit over each step, as on the Mac.

use gpui::{div, img, prelude::*, px, rgb, Context, Entity, EventEmitter, SharedString, Window};
use ironpet_shell_core::atlas::AtlasRow;
use ironpet_shell_core::setup::{missing_agents, AgentState, OnboardingModel, Platform, Step};

use crate::state::AppState;
use crate::ui::{self, button, muted, pill};

/// Sent once the pet is chosen. The main window then shows the sidebar and the chat.
pub struct OnboardingDone;

pub struct OnboardingView {
    state: Entity<AppState>,
    model: OnboardingModel,
}

impl EventEmitter<OnboardingDone> for OnboardingView {}

impl OnboardingView {
    pub fn new(state: Entity<AppState>, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let mut view = Self {
            state,
            model: OnboardingModel::new(Platform::current()),
        };
        view.reload(cx);
        view
    }

    /// A view with a model that was filled before, for previews.
    #[cfg(feature = "previews")]
    pub fn with_model(state: Entity<AppState>, model: OnboardingModel) -> Self {
        Self { state, model }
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
            button("back", "Back", p.muted).on_click(cx.listener(|this, _, _, cx| {
                this.model.back();
                cx.notify();
            }))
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
                    cx.listener(|this, _, _, cx| {
                        this.model.continue_to_pet();
                        cx.notify();
                    }),
                ));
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
                    .child(div().text_sm().child(format!("Pet: {pet}")))
                    .child(muted("You can change both later in Settings."));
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
            .size_full()
            .flex()
            .items_center()
            .justify_center()
            .bg(rgb(p.content_bg))
            .text_color(rgb(p.text))
            .child(
                div()
                    .w(px(520.0))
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
                                            .w(px(520.0 * step.fraction()))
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
                            .h(px(20.0))
                            .text_xs()
                            .text_color(rgb(p.bad))
                            .child(error),
                    ),
            )
    }
}
