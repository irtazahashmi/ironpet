//! The first-run screens: choose an agent, sign it in, choose a pet.

use gpui::{div, prelude::*, px, rgb, Context, Entity, EventEmitter, SharedString, Window};
use ironpet_shell_core::setup::{AgentState, OnboardingModel, Platform, Step};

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
        let model = &self.model;
        let (number, title, intro): (usize, &str, &str) = match model.step() {
            Step::Agent => (
                1,
                "Choose your coding agent",
                "ironpet chats through an agent CLI that is already installed on this computer.",
            ),
            Step::SignIn => (
                2,
                "Sign in",
                "The agent signs in itself. Follow these steps, then continue.",
            ),
            Step::Pet => (
                3,
                "Choose your pet",
                "Pick the pet that lives on your desktop.",
            ),
        };

        let mut body = div().flex().flex_col().gap_2();
        match model.step() {
            Step::Agent => {
                if !model.loaded() {
                    body = body.child(muted("Looking for agents on this computer"));
                } else if model.agents().is_empty() {
                    body = body
                        .child(muted(
                            "No supported agent CLI was found. Install Claude Code, Codex or Cursor, then check again.",
                        ))
                        .child(
                            button("recheck", "Check again", ui::palette().text).on_click(cx.listener(
                                |this, _, _, cx| this.reload(cx),
                            )),
                        );
                }
                for (ix, row) in model.agents().iter().enumerate() {
                    let id = row.id.clone();
                    let colour = match row.state {
                        AgentState::Found => ui::palette().muted,
                        AgentState::NeedsSignIn => ui::palette().warn,
                        AgentState::SignedIn => ui::palette().good,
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
                            .bg(rgb(ui::palette().field_bg))
                            .cursor_pointer()
                            .hover(|s| s.bg(rgb(ui::palette().field_hover)))
                            .on_click(cx.listener(move |this, _, _, cx| {
                                let id = id.clone();
                                this.run(cx, move |model, client| model.choose_agent(client, &id));
                            }))
                            .child(div().flex_1().text_sm().child(row.name.clone()))
                            .child(pill(row.state.label(), colour)),
                    );
                }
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
                                    .text_color(rgb(ui::palette().muted))
                                    .child(format!("{}.", ix + 1)),
                            )
                            .child(div().flex_1().text_sm().whitespace_normal().child(step)),
                    );
                }
                body = body.child(
                    div()
                        .flex()
                        .gap_2()
                        .mt_3()
                        .child(button("back", "Back", ui::palette().muted).on_click(cx.listener(
                            |this, _, _, cx| {
                                this.model.back();
                                cx.notify();
                            },
                        )))
                        .child(
                            button("continue", "Continue", ui::palette().text).on_click(cx.listener(
                                |this, _, _, cx| {
                                    this.model.continue_to_pet();
                                    cx.notify();
                                },
                            )),
                        ),
                );
            }
            Step::Pet => {
                for (ix, pet) in model.pets().iter().enumerate() {
                    let id = pet.id.clone();
                    body = body.child(
                        div()
                            .id(("pet", ix))
                            .flex()
                            .items_center()
                            .px_3()
                            .py_2()
                            .rounded_md()
                            .bg(rgb(ui::palette().field_bg))
                            .cursor_pointer()
                            .hover(|s| s.bg(rgb(ui::palette().field_hover)))
                            .on_click(cx.listener(move |this, _, _, cx| {
                                let id = id.clone();
                                this.run(cx, move |model, client| model.choose_pet(client, &id));
                            }))
                            .child(div().flex_1().text_sm().child(pet.name.clone()))
                            .when(pet.selected, |row| row.child(pill("Current", ui::palette().good))),
                    );
                }
                body = body.child(
                    div()
                        .mt_3()
                        .child(button("back", "Back", ui::palette().muted).on_click(cx.listener(
                            |this, _, _, cx| {
                                this.model.back();
                                cx.notify();
                            },
                        ))),
                );
            }
        }

        let error: SharedString = model.error().unwrap_or_default().to_string().into();
        div()
            .size_full()
            .flex()
            .items_center()
            .justify_center()
            .bg(rgb(ui::palette().content_bg))
            .text_color(rgb(ui::palette().text))
            .child(
                div()
                    .w(px(520.0))
                    .flex()
                    .flex_col()
                    .gap_4()
                    .child(muted(format!("Step {number} of 3")))
                    .child(
                        div()
                            .text_xl()
                            .font_weight(gpui::FontWeight::SEMIBOLD)
                            .child(title.to_string()),
                    )
                    .child(muted(intro.to_string()))
                    .child(body)
                    .child(
                        div()
                            .h(px(20.0))
                            .text_xs()
                            .text_color(rgb(ui::palette().bad))
                            .child(error),
                    ),
            )
    }
}
