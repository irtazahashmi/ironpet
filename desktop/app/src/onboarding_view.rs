//! The first-run window, as the Mac draws it: a header with the paw, the name and a dot pager, the pet's chat bubbles with the
//! step's controls under them, and a footer with the privacy line and the buttons. Each step is a function in `steps.rs`.

pub(crate) mod parts;
mod steps;

use gpui::{
    div, prelude::*, px, rgb, svg, AnyElement, Context, Entity, EventEmitter, ScrollHandle, SharedString, Window,
};
use ironpet_shell_core::atlas::AtlasRow;
use ironpet_shell_core::onboarding_shell::{privacy_line, Place};
use ironpet_shell_core::onboarding_steps::Question;
#[cfg(feature = "previews")]
use ironpet_shell_core::onboarding_steps::VoiceChoice;
use ironpet_shell_core::setup::{AgentScreen, OnboardingModel, Platform, SettingsTab, Step};

use crate::state::AppState;
use crate::tasks_view::open_in_browser;
use crate::text_input::{InputEvent, TextInput};
use crate::ui;
use parts::{faint, Sprite, COLUMN};

/// Sent once the first run is over. The main window then shows the sidebar and the chat.
pub struct OnboardingDone;

/// A "Set up in Settings" link of the last step was pressed. It follows `OnboardingDone`, and the main window shows that page.
pub struct OnboardingSettings(pub SettingsTab);

pub struct OnboardingView {
    state: Entity<AppState>,
    model: OnboardingModel,
    composio_key: Entity<TextInput>,
    /// The Composio step shows its API key field.
    apps_key_open: bool,
    voice_url: Entity<TextInput>,
    voice_model: Entity<TextInput>,
    voice_key: Entity<TextInput>,
    /// The "Something else" field of the About you question that is up.
    about_other: Entity<TextInput>,
    other_open: bool,
    /// The voice fields hold the host's values once.
    seeded: bool,
    /// The body scrolls as one. About you keeps it at the bottom, where the question is.
    body_scroll: ScrollHandle,
    /// The "Create your own" description on the Pet step.
    pet_prompt: Entity<TextInput>,
    /// Previews draw the paw where the pet's picture would be, as the Mac's previews do.
    paw_only: bool,
    /// The API key of the built-in agent's provider.
    builtin_key: Entity<TextInput>,
    /// The model pop-up that is open: "chat" or "summary".
    menu: Option<&'static str>,
    /// Takes the keyboard focus while a model pop-up is open, so Esc closes it.
    menu_focus: gpui::FocusHandle,
    /// A read of the host's background work is already waiting.
    polling: bool,
    /// The idle frame of each pet of the grid, by the pet's id, cut from the sheet the host serves for it.
    pet_pictures: std::collections::HashMap<String, Sprite>,
    /// "Try my voice" is waiting for the host's server.
    trying_voice: bool,
    try_error: Option<String>,
    speaker: Option<crate::voice_io::Speaker>,
}

impl EventEmitter<OnboardingDone> for OnboardingView {}
impl EventEmitter<OnboardingSettings> for OnboardingView {}

impl OnboardingView {
    pub fn new(state: Entity<AppState>, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let mut view = Self::build(state, OnboardingModel::new(Platform::current()), cx);
        view.reload(cx);
        view
    }

    fn build(state: Entity<AppState>, model: OnboardingModel, cx: &mut Context<Self>) -> Self {
        let composio_key = cx.new(|cx| TextInput::masked("Composio API key", cx));
        let voice_url = cx.new(|cx| TextInput::new("https://api.openai.com/v1", cx));
        let voice_model = cx.new(|cx| TextInput::new("whisper-1", cx));
        let voice_key = cx.new(|cx| TextInput::masked("Optional", cx));
        let about_other = cx.new(|cx| TextInput::new("In your own words", cx));
        let builtin_key = cx.new(|cx| TextInput::masked(ironpet_shell_core::onboarding_shell::BUILTIN_KEY_PLACEHOLDER, cx));
        let pet_prompt = cx.new(|cx| TextInput::new(ironpet_shell_core::onboarding_shell::PET_FIELD, cx));
        // Enter in a field sends it, as the button next to it does.
        cx.subscribe(&composio_key, |this, _, _: &InputEvent, cx| this.use_composio_key(cx)).detach();
        cx.subscribe(&voice_key, |this, _, _: &InputEvent, cx| this.confirm_voice(cx)).detach();
        cx.subscribe(&about_other, |this, _, _: &InputEvent, cx| this.submit_about(cx)).detach();
        cx.subscribe(&builtin_key, |this, _, _: &InputEvent, cx| this.save_builtin_key(cx)).detach();
        cx.subscribe(&pet_prompt, |this, _, _: &InputEvent, cx| this.create_pet(cx)).detach();
        Self {
            state,
            model,
            composio_key,
            apps_key_open: false,
            voice_url,
            voice_model,
            voice_key,
            about_other,
            other_open: false,
            seeded: false,
            body_scroll: ScrollHandle::new(),
            pet_prompt,
            paw_only: false,
            builtin_key,
            menu: None,
            menu_focus: cx.focus_handle(),
            polling: false,
            pet_pictures: std::collections::HashMap::new(),
            trying_voice: false,
            try_error: None,
            speaker: None,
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
        view.paw_only = true;
        // The sample carries a sheet for every pet, so each tile shows a pet's idle frame, as the host's sheets do.
        let frame = crate::previews::sample_sheet().frames(&AtlasRow::idle()).and_then(|f| f.first().cloned());
        let ids: Vec<String> = view.model.pets().iter().map(|p| p.id.clone()).collect();
        for id in ids {
            view.pet_pictures.insert(id, frame.clone());
        }
        view.seed_voice(cx);
        if view.model.voice_choice() == Some(VoiceChoice::Server) {
            view.voice_key.update(cx, |i, cx| i.set_text("sk-preview-key", cx));
        }
        if let Some(text) = other {
            if view.model.step() == Step::Pet {
                view.pet_prompt.update(cx, |i, cx| i.set_text(text, cx));
            } else {
                view.other_open = true;
                view.about_other.update(cx, |i, cx| i.set_text(text, cx));
            }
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
                if this.model.step() != Step::Voice {
                    this.voice_key.update(cx, |i, cx| {
                        i.take_text(cx);
                    });
                }
                if this.model.agent_screen() != AgentScreen::Builtin || this.model.step() != Step::Agent {
                    this.builtin_key.update(cx, |i, cx| {
                        i.take_text(cx);
                    });
                }
                if finished {
                    cx.emit(OnboardingDone);
                }
                this.poll(cx);
                this.load_pet_pictures(cx);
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
        self.menu = None;
        self.run(cx, |model, client| {
            model.enter(client);
            model.enter_agent(client);
        });
    }

    /// Reads the host's background work again in a second while something shows it: the built-in agent's download, the speech models
    /// and the pet that is being drawn.
    fn poll(&mut self, cx: &mut Context<Self>) {
        if self.polling || !self.model.needs_poll() || self.state.read(cx).setup.is_none() {
            return;
        }
        self.polling = true;
        cx.spawn(async move |this, cx| {
            cx.background_executor().timer(std::time::Duration::from_millis(1000)).await;
            let _ = this.update(cx, |this, cx| {
                this.polling = false;
                this.run(cx, |model, client| model.refresh_live(client, client));
            });
        })
        .detach();
    }

    /// Cuts the first idle frame of each pet's sheet. The host lists every sheet in its asset manifest, and the view downloads the ones
    /// it has no picture of yet.
    fn load_pet_pictures(&mut self, cx: &mut Context<Self>) {
        if self.paw_only || self.model.step() != Step::Pet {
            return;
        }
        let missing: Vec<String> =
            self.model.pets().iter().filter(|p| !self.pet_pictures.contains_key(&p.id)).map(|p| p.id.clone()).collect();
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        if missing.is_empty() {
            return;
        }
        // Marked at once, so a second call while the download runs does not start another.
        for id in &missing {
            self.pet_pictures.insert(id.clone(), None);
        }
        let task = cx.background_spawn(async move {
            let Ok(manifest) = setup.client.asset_manifest() else { return Vec::new() };
            let mut found = Vec::new();
            for id in missing {
                let Some(asset) = manifest.iter().find(|a| a.kind == "spritesheet" && parts::sheet_matches(&id, &a.name)) else { continue };
                let Ok(bytes) = setup.client.download_asset(&asset.sha256) else { continue };
                if let Ok(sheet) = crate::backend::Sheet::decode(&bytes) {
                    found.push((id, sheet.frames(&AtlasRow::idle()).and_then(|f| f.first().cloned())));
                }
            }
            found
        });
        cx.spawn(async move |this, cx| {
            let found = task.await;
            let _ = this.update(cx, |this, cx| {
                for (id, frame) in found {
                    this.pet_pictures.insert(id, frame);
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// "+ Another ACP agent": the Mac opens Settings, General. This app has one window, and Settings shows in it once the first run is
    /// over, so the first run ends here. The agent, models and every other step already saved their choices when they were confirmed.
    fn open_agent_settings(&mut self, cx: &mut Context<Self>) {
        self.model.leave();
        cx.emit(OnboardingDone);
        cx.emit(OnboardingSettings(SettingsTab::General));
        cx.notify();
    }

    fn continue_agent(&mut self, cx: &mut Context<Self>) {
        self.model.continue_agent();
        self.enter(cx);
    }

    fn continue_builtin(&mut self, cx: &mut Context<Self>) {
        self.model.continue_builtin();
        self.enter(cx);
    }

    /// Continue on the model screen: the host takes the agent and the models.
    fn finish_agent(&mut self, cx: &mut Context<Self>) {
        self.run(cx, |model, client| {
            if model.finish_agent(client, client) {
                model.enter(client);
            }
        });
    }

    fn save_builtin_key(&mut self, cx: &mut Context<Self>) {
        let key = self.builtin_key.read(cx).text().to_string();
        let provider = self.model.builtin().map(|b| b.provider.clone()).filter(|p| !p.is_empty()).unwrap_or_else(|| "anthropic".into());
        if key.trim().is_empty() {
            return;
        }
        self.run(cx, move |model, client| {
            model.save_builtin_key(client, &provider, &key);
        });
    }

    /// Continue on Open at login: writes the entry this system starts apps from.
    fn confirm_login(&mut self, cx: &mut Context<Self>) {
        let login = ironpet_shell_core::login_item::SystemLogin;
        if self.model.confirm_login(&login) {
            self.enter(cx);
        } else {
            cx.notify();
        }
    }

    /// "Try my voice": the host's server speaks one line, and this computer plays it.
    fn try_voice(&mut self, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        if self.trying_voice {
            return;
        }
        self.trying_voice = true;
        self.try_error = None;
        let task = cx.background_spawn(async move { ironpet_shell_core::pages::PagesHost::voice_preview(&*setup.client) });
        cx.spawn(async move |this, cx| {
            let answer = task.await;
            let _ = this.update(cx, |this, cx| {
                this.trying_voice = false;
                match answer {
                    Ok(preview) if preview.ok => match crate::voice_io::Speaker::open() {
                        Ok(speaker) => {
                            for wav in &preview.wavs {
                                if let Err(e) = speaker.play(wav) {
                                    this.try_error = Some(e);
                                    break;
                                }
                            }
                            this.speaker = Some(speaker);
                        }
                        Err(e) => this.try_error = Some(e),
                    },
                    Ok(preview) => this.try_error = Some(preview.message),
                    Err(e) => this.try_error = Some(e),
                }
                cx.notify();
            });
        })
        .detach();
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

    /// Sends the "Create your own" description to the agent.
    fn create_pet(&mut self, cx: &mut Context<Self>) {
        let text = self.pet_prompt.read(cx).text().to_string();
        if text.trim().is_empty() {
            return;
        }
        self.run(cx, move |model, client| model.create_pet(client, &text));
    }

    fn skip(&mut self, cx: &mut Context<Self>) {
        self.model.skip();
        self.enter(cx);
    }

    /// "Use key" in the Composio step. The key is sent once and the field is emptied.
    fn use_composio_key(&mut self, cx: &mut Context<Self>) {
        let key = self.composio_key.update(cx, |i, cx| i.take_text(cx));
        self.apps_key_open = false;
        self.run(cx, move |model, client| model.use_api_key(client, &key));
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

/// What a step puts on the screen: the chat column, and the buttons at the right of the footer.
pub(super) struct Parts {
    pub chat: gpui::Div,
    pub footer: Vec<AnyElement>,
}

impl OnboardingView {
    /// The first frame of the pet's idle row, or None when the host has not sent the sprite or the view is a preview.
    fn sprite(&self, cx: &Context<Self>) -> Sprite {
        if self.paw_only {
            return None;
        }
        self.state.read(cx).sheet.as_ref().and_then(|sheet| sheet.frames(&AtlasRow::idle()).and_then(|f| f.first().cloned()))
    }

    /// The paw and the name at the left, the dots and the step's name in the middle.
    fn header(&self, step: Step) -> impl IntoElement {
        let p = ui::palette();
        let mut dots = div().flex().items_center().gap(px(6.0));
        for dot in Step::ALL {
            let fill = if dot == step {
                rgb(0x0a7aff)
            } else if dot.number() < step.number() {
                faint(0x59)
            } else {
                faint(0x26)
            };
            dots = dots.child(div().h(px(7.0)).w(px(if dot == step { 22.0 } else { 7.0 })).rounded_full().bg(fill));
        }
        div().flex_none().h(px(ui::HEADER_HEIGHT)).w_full().when(cfg!(target_os = "macos"), |d| d.px(px(78.0))).flex().justify_center().child(
            div()
                .relative()
                .h_full()
                .w_full()
                .max_w(px(COLUMN + 44.0))
                .child(
                    div()
                        .absolute()
                        .left_0()
                        .right_0()
                        .top(px(13.0))
                        .flex()
                        .flex_col()
                        .items_center()
                        .gap(px(5.0))
                        .child(dots)
                        .child(div().text_size(crate::ui::tpx(10.5)).text_color(rgb(p.muted)).child(SharedString::from(step.indicator()))),
                )
                .child(
                    div()
                        .absolute()
                        .left_0()
                        .top(px(13.0))
                        .flex()
                        .items_center()
                        .gap(px(7.0))
                        .text_size(crate::ui::tpx(14.0))
                        .font_weight(gpui::FontWeight::SEMIBOLD)
                        .child(svg().path("icons/paw.svg").size(px(15.0)).text_color(rgb(p.text)))
                        .child("IronPet"),
                ),
        )
    }
}

impl Render for OnboardingView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let step = self.model.step();
        let sprite = self.sprite(cx);
        let Parts { chat, footer } = match step {
            Step::Welcome => self.step_welcome(window, cx),
            Step::Agent => self.step_agent(window, cx),
            Step::Apps => self.step_apps(window, cx),
            Step::Voice => self.step_voice(window, cx),
            Step::Screen => self.step_screen(window, cx),
            Step::AboutYou => self.step_about(window, cx),
            Step::Pet => self.step_pet(window, cx),
            Step::Login => self.step_login(window, cx),
            Step::Ready => self.step_ready(window, cx),
        };
        if step == Step::AboutYou {
            self.body_scroll.scroll_to_bottom();
        }
        let error: SharedString = self.model.error().unwrap_or_default().to_string().into();
        let mut inner = div().w_full().flex().flex_col().items_center();
        let hero = matches!(step, Step::Welcome | Step::Ready);
        if hero {
            inner = inner.child(div().mt(px(24.0)).child(parts::avatar(&sprite, 120.0, false)));
        }
        inner = inner.child(
            div()
                .w_full()
                .max_w(px(COLUMN))
                .pt(px(if hero { 35.0 } else { 24.0 }))
                .pb(px(24.0))
                .flex()
                .flex_col()
                .gap(px(10.0))
                .child(chat)
                .when(!error.is_empty(), |c| {
                    c.child(div().ml(px(parts::INDENT)).text_size(crate::ui::tpx(12.0)).text_color(rgb(p.bad)).whitespace_normal().child(error))
                }),
        );
        let left: AnyElement = if step == Step::Welcome {
            let place = match &self.state.read(cx).setup {
                Some(setup) => Place::of(setup.same_computer(), &setup.host_name),
                None => Place::ThisComputer,
            };
            let line = privacy_line(self.model.platform(), &place);
            div().text_size(crate::ui::tpx(10.5)).text_color(faint(0x66)).child(SharedString::from(line)).into_any_element()
        } else {
            div()
                .id("back")
                .flex()
                .items_center()
                .gap(px(4.0))
                .text_size(crate::ui::tpx(12.5))
                .text_color(rgb(p.muted))
                .cursor_pointer()
                .child(svg().path("icons/chevron-left.svg").size(px(12.0)).text_color(rgb(p.muted)))
                .child("Back")
                .on_click(cx.listener(|this, _, _, cx| this.go_back(cx)))
                .into_any_element()
        };
        let mut right = div().flex().items_center().gap(px(8.0));
        for button in footer {
            right = right.child(button);
        }
        div()
            .id("onboarding")
            .track_focus(&self.menu_focus)
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, _, cx| {
                // Esc closes an open model list and nothing else.
                if event.keystroke.key == "escape" && this.menu.take().is_some() {
                    cx.stop_propagation();
                    cx.notify();
                }
            }))
            .size_full()
            .flex()
            .flex_col()
            .bg(parts::window_bg())
            .text_color(rgb(p.text))
            .child(self.header(step))
            .child(
                div()
                    .id("onboarding-body")
                    .flex_1()
                    .min_h(px(0.0))
                    .overflow_y_scroll()
                    .track_scroll(&self.body_scroll)
                    .child(inner),
            )
            .child(
                div()
                    .flex_none()
                    .h(px(65.0))
                    .px(px(20.0))
                    .flex()
                    .items_center()
                    .justify_between()
                    .border_t_1()
                    .border_color(ui::divider())
                    .child(left)
                    .child(right),
            )
    }
}
