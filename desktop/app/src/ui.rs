//! Colours and small pieces shared by the main window's screens. The palettes follow the Mac app's dark and light themes.

use std::sync::atomic::{AtomicBool, Ordering};

use gpui::{div, prelude::*, px, rgb, Div, Entity, SharedString, Stateful};
use ironpet_shell_core::theme::Mode;

/// The small box a hover help shows in, as the Mac shows a control's help.
pub struct TextTip(SharedString);

impl gpui::Render for TextTip {
    fn render(&mut self, _: &mut gpui::Window, _: &mut gpui::Context<Self>) -> impl IntoElement {
        let p = palette();
        div()
            .max_w(px(320.0))
            .px_2()
            .py_1()
            .rounded(px(6.0))
            .bg(rgb(p.sidebar_bg))
            .border_1()
            .border_color(divider())
            .shadow_md()
            .text_size(crate::ui::tpx(12.0))
            .text_color(rgb(p.text))
            .child(self.0.clone())
    }
}

/// A builder for `.tooltip(...)`: the text shows when the pointer rests on the element.
pub fn tooltip(text: impl Into<gpui::SharedString>) -> impl Fn(&mut gpui::Window, &mut gpui::App) -> gpui::AnyView + 'static {
    let text: gpui::SharedString = text.into();
    move |_, cx| {
        let text = text.clone();
        cx.new(|_| TextTip(text)).into()
    }
}

/// One set of colours. The dark set follows the Mac app's dark theme, the light set its light theme.
#[derive(Clone, Copy)]
pub struct Palette {
    pub sidebar_bg: u32,
    pub content_bg: u32,
    /// Fields, buttons and pills.
    pub field_bg: u32,
    /// A field or button under the pointer.
    pub field_hover: u32,
    pub accent: u32,
    /// Text on the accent colour and on the person's chat bubble.
    pub on_accent: u32,
    pub text: u32,
    pub muted: u32,
    pub good: u32,
    pub warn: u32,
    pub bad: u32,
    /// A label chip.
    pub chip_bg: u32,
    pub chip_text: u32,
}

pub const DARK: Palette = Palette {
    sidebar_bg: 0x15171c,
    content_bg: 0x1b1d23,
    field_bg: 0x2e2a29,
    field_hover: 0x3f3a38,
    accent: 0x0a6cf0,
    on_accent: 0xffffff,
    text: 0xe0e0e0,
    muted: 0x9aa5b1,
    good: 0x9ece6a,
    warn: 0xe0af68,
    bad: 0xf7768e,
    chip_bg: 0x23406b,
    chip_text: 0xb4d1ff,
};

pub const LIGHT: Palette = Palette {
    sidebar_bg: 0xececee,
    content_bg: 0xf6f6f8,
    field_bg: 0xe6e5e4,
    field_hover: 0xd9d8d6,
    accent: 0x0a6cf0,
    on_accent: 0xffffff,
    text: 0x1d1f24,
    muted: 0x5c6470,
    // The Mac's system green, orange and red in light. They are lighter than the 4.5:1 text colours, so the status dots and labels
    // that use them keep the Mac's look; the words they sit beside carry the meaning too.
    good: 0x34c759,
    warn: 0xff9500,
    bad: 0xff3b30,
    chip_bg: 0xbdd3f2,
    chip_text: 0x12305e,
};

static LIGHT_MODE: AtomicBool = AtomicBool::new(false);

/// Switches every view to the palette of `mode`. The caller redraws the windows.
pub fn set_mode(mode: Mode) {
    LIGHT_MODE.store(mode == Mode::Light, Ordering::Relaxed);
}

/// The Appearance setting (0 System, 1 Light, 2 Dark), as the last load or change of the settings left it. The small windows (call
/// offer, meeting panel, speaker prompt) read it, so they follow the setting when the main window is closed.
static THEME_CHOICE: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(0);

pub fn set_theme_choice(choice: ironpet_shell_core::theme::ThemeChoice) {
    use ironpet_shell_core::theme::ThemeChoice;
    THEME_CHOICE.store(match choice { ThemeChoice::System => 0, ThemeChoice::Light => 1, ThemeChoice::Dark => 2 }, Ordering::Relaxed);
}

pub fn theme_choice() -> ironpet_shell_core::theme::ThemeChoice {
    use ironpet_shell_core::theme::ThemeChoice;
    match THEME_CHOICE.load(Ordering::Relaxed) {
        1 => ThemeChoice::Light,
        2 => ThemeChoice::Dark,
        _ => ThemeChoice::System,
    }
}

/// Whether the system reports a light appearance for this window.
pub fn system_is_light(window: &gpui::Window) -> bool {
    matches!(window.appearance(), gpui::WindowAppearance::Light | gpui::WindowAppearance::VibrantLight)
}

/// The palette mode a window draws in: the Appearance setting, with "System" resolved from this window's own appearance. Sets the
/// mode every view reads, as the main window does at the start of each frame. The small windows call it at the start of their
/// render and redraw when the system appearance changes (`redraw_on_appearance_change`).
pub fn follow_appearance(window: &gpui::Window) -> Mode {
    let mode = theme_choice().resolve(system_is_light(window));
    set_mode(mode);
    mode
}

/// Redraws a small window when the system switches between light and dark.
pub fn redraw_on_appearance_change<T: 'static>(window: &mut gpui::Window, cx: &mut gpui::Context<T>) {
    cx.observe_window_appearance(window, |_, _, cx| cx.notify()).detach();
}

thread_local! {
    /// The factor of the Text size setting. 1.0 is Medium. GPUI draws every window on the main thread, so the factor belongs to that
    /// thread. A test that draws a window at another size then does not change what the tests on other threads draw.
    static TEXT_SCALE: std::cell::Cell<f32> = const { std::cell::Cell::new(1.0) };
}

/// Sets the Text size every main window page draws with. The caller redraws the windows.
pub fn set_text_scale(scale: f32) {
    TEXT_SCALE.with(|s| s.set(scale));
}

pub fn text_scale() -> f32 {
    TEXT_SCALE.with(|s| s.get())
}

/// A font size or line height in pixels at the chosen Text size. The main window's pages use it for every `text_size` and
/// `line_height` (a test fails on a plain `px`); the pet, the pill and the other small windows keep fixed sizes.
pub fn tpx(size: f32) -> gpui::Pixels {
    px(size * text_scale())
}

/// How many file dialogs the app has open. A dialog takes the focus from the main window, which must not read that as the person
/// leaving for another app ("Auto-hide chat when not in focus").
static DIALOGS_OPEN: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// Held while a file dialog the app opened is on screen.
pub struct DialogHold(());

impl DialogHold {
    pub fn new() -> Self {
        DIALOGS_OPEN.fetch_add(1, Ordering::Relaxed);
        Self(())
    }
}

impl Drop for DialogHold {
    fn drop(&mut self) {
        DIALOGS_OPEN.fetch_sub(1, Ordering::Relaxed);
    }
}

pub fn dialog_open() -> bool {
    DIALOGS_OPEN.load(Ordering::Relaxed) > 0
}

pub fn is_light() -> bool {
    LIGHT_MODE.load(Ordering::Relaxed)
}

pub fn mode() -> Mode {
    if LIGHT_MODE.load(Ordering::Relaxed) {
        Mode::Light
    } else {
        Mode::Dark
    }
}

/// The palette in use now. Views read it while they render, so a change shows on the next frame.
pub fn palette() -> Palette {
    palette_for(mode())
}

pub fn palette_for(mode: Mode) -> Palette {
    match mode {
        Mode::Light => LIGHT,
        Mode::Dark => DARK,
    }
}

/// The text caret: the palette's accent, as the macOS insertion point follows the accent colour. In dark mode the accent is one step
/// lighter, because `0x0a6cf0` reaches only 2.99:1 on the field fill and the caret needs 3:1. The 3:1 clause of the brief wins over
/// "the accent exactly" (accepted by the orchestrator, 31 Dec).
pub fn caret_colour_for(mode: Mode) -> u32 {
    match mode {
        Mode::Light => palette_for(mode).accent,
        Mode::Dark => 0x2a7ef3,
    }
}

/// The fill of a button or pill: white with a thin border in the light theme, as on the Mac (its Open buttons in the Inbox render).
pub fn button_fill() -> gpui::Rgba {
    match mode() {
        Mode::Dark => gpui::rgba(0xffffff1f),
        Mode::Light => gpui::rgb(0xffffff),
    }
}

/// The fill of a text field. It is translucent, so the backdrop shows through, but opaque enough that text on it reads over the
/// doodles (82% in dark, 78% in light).
pub fn field_fill() -> gpui::Rgba {
    field_fill_for(mode())
}

pub fn field_fill_for(mode: Mode) -> gpui::Rgba {
    match mode {
        Mode::Dark => gpui::rgba(0x2a2c31d1),
        Mode::Light => gpui::rgba(0xffffffc7),
    }
}

/// A quiet control: a filter button, a toolbar button, the "Ask about this" pill. GPUI cannot blur the backdrop, so the control gets
/// enough fill for its label to read over the doodles (70% in dark, 65% white in light). It is never above `field_fill()`.
pub fn quiet_fill() -> gpui::Rgba {
    quiet_fill_for(mode())
}

pub fn quiet_fill_for(mode: Mode) -> gpui::Rgba {
    match mode {
        Mode::Dark => gpui::rgba(0x2a2c31b3),
        Mode::Light => gpui::rgba(0xffffffa6),
    }
}

/// The message field and the round buttons beside it. They use the text field's fill so the placeholder and typed text read over the
/// doodles. The thin edge of `composer_edge` still draws. No blur, no shadow: GPUI cannot blur what is behind.
pub fn composer_fill() -> gpui::Rgba {
    composer_fill_for(mode())
}

pub fn composer_fill_for(mode: Mode) -> gpui::Rgba {
    field_fill_for(mode)
}

/// The edge of the message field: the same 1 px edge as `divider()`.
pub fn composer_edge() -> gpui::Rgba {
    composer_edge_for(mode())
}

pub fn composer_edge_for(mode: Mode) -> gpui::Rgba {
    divider_for(mode)
}

/// The thin line around a text field.
pub fn field_edge() -> gpui::Rgba {
    match mode() {
        Mode::Dark => gpui::rgba(0xffffff1c),
        Mode::Light => gpui::rgba(0x0000001a),
    }
}

/// A control under the pointer. It is never more see-through than the control at rest (`field_fill`).
pub fn field_hover_fill() -> gpui::Rgba {
    field_hover_fill_for(mode())
}

pub fn field_hover_fill_for(mode: Mode) -> gpui::Rgba {
    match mode {
        Mode::Dark => gpui::rgba(0x3a3d43e0),
        Mode::Light => gpui::rgba(0xe8e8ecd9),
    }
}

/// The fill of the voice mode capsule and the disabled send capsule: the text colour at 10%. The Mac's
/// `Color.primary.opacity(0.1)` in `ChatView.inlineSendButton`.
pub fn voice_mode_fill() -> gpui::Rgba {
    match mode() {
        Mode::Dark => gpui::rgba(0xffffff1a),
        Mode::Light => gpui::rgba(0x0000001a),
    }
}

/// A row under the pointer, and the pill behind a count.
pub fn hover_fill() -> gpui::Rgba {
    match mode() {
        Mode::Dark => gpui::rgba(0xffffff17),
        Mode::Light => gpui::rgba(0x0000000f),
    }
}

/// The background of a menu or popover. These values and the next four are the Mac's `chat-settings` popover and `Clean up memory`
/// sheet as the preview renderer draws them (`--only chrome-ref`), sampled per theme. They are opaque, because the content under a
/// menu must not show through.
pub fn popover_bg() -> gpui::Rgba {
    popover_bg_for(mode())
}

pub fn popover_bg_for(mode: Mode) -> gpui::Rgba {
    match mode {
        Mode::Dark => gpui::rgb(0x323232),
        Mode::Light => gpui::rgb(0xececec),
    }
}

/// The grouped block of rows inside a popover: the Project, Agent, Model and Mode pickers sit in it with no fill of their own.
pub fn popover_picker() -> gpui::Rgba {
    popover_picker_for(mode())
}

pub fn popover_picker_for(mode: Mode) -> gpui::Rgba {
    match mode {
        Mode::Dark => gpui::rgb(0x3b3b3b),
        Mode::Light => gpui::rgb(0xe2e2e2),
    }
}

/// A button in a popover or a dialog, such as Open Settings, Done and Run again.
pub fn popover_button() -> gpui::Rgba {
    popover_button_for(mode())
}

pub fn popover_button_for(mode: Mode) -> gpui::Rgba {
    match mode {
        Mode::Dark => gpui::rgb(0x656565),
        Mode::Light => gpui::rgb(0xffffff),
    }
}

/// The hairline around a popover or a dialog.
pub fn popover_edge() -> gpui::Rgba {
    popover_edge_for(mode())
}

pub fn popover_edge_for(mode: Mode) -> gpui::Rgba {
    match mode {
        Mode::Dark => gpui::rgba(0xffffff0d),
        Mode::Light => gpui::rgba(0x0000000d),
    }
}

/// The dialog colours are the popover's: the Mac's sheets and popovers share one material.
pub fn dialog_bg() -> gpui::Rgba {
    popover_bg()
}

pub fn dialog_button() -> gpui::Rgba {
    popover_button()
}

pub fn dialog_edge() -> gpui::Rgba {
    popover_edge()
}

/// A dialog's button: Done, Run again, Cancel, Approve. The caller gives the id and the `on_click`.
pub fn dialog_button_view(id: impl Into<gpui::ElementId>, label: impl Into<SharedString>) -> Stateful<Div> {
    let p = palette();
    claims_press(div().id(id))
        .h(px(22.0))
        .px_2p5()
        .flex()
        .items_center()
        .rounded_md()
        .bg(dialog_button())
        .text_size(crate::ui::tpx(11.0))
        .text_color(rgb(p.text))
        .cursor_pointer()
        .child(label.into())
}

/// A text button inside a dialog: `button` with the dialog's button colour as its fill.
pub fn dialog_text_button(id: impl Into<gpui::ElementId>, label: impl Into<SharedString>, colour: u32) -> Stateful<Div> {
    button(id, label, colour).bg(dialog_button())
}

/// The dimmed layer under a dialog. It fills its parent, takes every press and centres what it holds.
pub fn dialog_scrim() -> Div {
    div().absolute().top_0().left_0().size_full().occlude().flex().items_center().justify_center().bg(gpui::rgba(0x00000066))
}

/// The card of a dialog, `width` wide, in the dialog colours.
pub fn dialog_card(width: f32) -> Div {
    div().w(px(width)).p_4().rounded(px(12.0)).bg(dialog_bg()).border_1().border_color(dialog_edge()).shadow_lg()
}

/// The Settings dialog is the Mac's Settings window: 190 px of sections and 540 px of page wide and 600 px high. A smaller window
/// keeps a 24 px margin around it.
pub const SETTINGS_DIALOG: (f32, f32) = (760.0, 600.0);
const SETTINGS_MARGIN: f32 = 24.0;

pub fn settings_dialog_size(viewport: gpui::Size<gpui::Pixels>) -> (f32, f32) {
    (
        SETTINGS_DIALOG.0.min(f32::from(viewport.width) - 2.0 * SETTINGS_MARGIN).max(0.0),
        SETTINGS_DIALOG.1.min(f32::from(viewport.height) - 2.0 * SETTINGS_MARGIN).max(0.0),
    )
}

/// A dialog over the screen: a title row, then the parts. Every dialog of the app draws through this or `dialog_card`.
pub fn dialog(title: gpui::AnyElement, parts: Vec<gpui::AnyElement>) -> gpui::AnyElement {
    dialog_scrim()
        .child(dialog_card(460.0).h(px(400.0)).flex().flex_col().gap_2().child(title).children(parts))
        .into_any_element()
}

thread_local! {
    static CONTENT_WIDTH: std::cell::Cell<f32> = const { std::cell::Cell::new(0.0) };
}

/// The width of the area beside the sidebar. The main window sets it before the screens of a frame draw.
pub fn set_content_width(width: f32) {
    CONTENT_WIDTH.with(|w| w.set(width));
}

/// The width of the area beside the sidebar, as the main window last set it.
pub fn content_width() -> f32 {
    CONTENT_WIDTH.with(|w| w.get())
}

/// The side padding of a scroll area whose content is at most `max` wide and centred, and at least `least`. The scroll area itself
/// stays as wide as the window.
pub fn gutter_for(max: f32, least: f32) -> gpui::Pixels {
    gutter_in(CONTENT_WIDTH.with(|w| w.get()), max, least)
}

/// The side padding of a scroll area in a pane `pane` wide. A screen with a panel beside its list passes the list pane's width, not
/// the window's, so the list keeps its column when the pane has room and fills the pane otherwise.
pub fn gutter_in(pane: f32, max: f32, least: f32) -> gpui::Pixels {
    px(((pane - max) / 2.0).max(least))
}

/// The side padding that keeps a list or a page to the Mac's 768 px column.
pub fn gutter(least: f32) -> gpui::Pixels {
    gutter_for(768.0, least)
}

/// The fill of a card or row: mostly opaque (78%), so its text reads over the pattern, which still shows faintly through.
pub fn card_fill() -> gpui::Rgba {
    card_fill_for(mode())
}

pub fn card_fill_for(mode: Mode) -> gpui::Rgba {
    match mode {
        Mode::Dark => gpui::rgba(0x2a2c31c7),
        Mode::Light => gpui::rgba(0xffffffc7),
    }
}

/// A card under the pointer: the lighter step of `card_fill`, never more see-through than the card at rest.
pub fn card_hover_fill() -> gpui::Rgba {
    field_hover_fill()
}

/// The shadow under the card beside the pet: black at 28% (Mac `BubbleView.standard`), 3 px down, 8 px blur.
pub fn bubble_shadow() -> Vec<gpui::BoxShadow> {
    vec![gpui::BoxShadow {
        color: gpui::hsla(0.0, 0.0, 0.0, 0.28),
        offset: gpui::point(px(0.0), px(3.0)),
        blur_radius: px(8.0),
        spread_radius: px(0.0),
        inset: false,
    }]
}

/// The divider colour under a view's header and between panels: a faint line over the backdrop.
pub fn divider() -> gpui::Rgba {
    divider_for(mode())
}

pub fn divider_for(mode: Mode) -> gpui::Rgba {
    match mode {
        Mode::Dark => gpui::rgba(0xffffff2e),
        Mode::Light => gpui::rgba(0x0000002e),
    }
}

/// The fill of a title bar: the sidebar's fill, `backdrop::veil`.
pub fn bar_fill_for(mode: Mode) -> gpui::Rgba {
    gpui::rgba(crate::backdrop::veil(mode))
}

/// A group heading in a list: small, medium weight and dim, in capitals. Every view uses it.
pub fn group_title(text: impl Into<SharedString>) -> Div {
    let text: SharedString = text.into();
    div()
        .flex_none()
        .pt_2()
        .px_1()
        .text_size(crate::ui::tpx(10.0))
        .font_weight(gpui::FontWeight::MEDIUM)
        .text_color(gpui::rgba((palette().muted << 8) | 0xcc))
        .child(SharedString::from(text.to_uppercase()))
}

/// The height of a page header. On the Mac it is also the height of the title bar.
pub const HEADER_HEIGHT: f32 = 52.0;

/// The bar at the top of a view. It is the Mac's title bar: it spans the whole width of the view and has the sidebar's fill
/// (`backdrop::veil`) with the `divider()` hairline below it. No gradient, blur or shadow.
pub fn bar() -> Div {
    div()
        .relative()
        .debug_selector(|| "title-bar".to_string())
        .flex_none()
        .flex()
        .items_center()
        .h(px(HEADER_HEIGHT))
        // A fixed side padding. The content under the bar keeps its own column; the bar does not follow it.
        .px(px(HEADER_PAD))
        .bg(bar_fill_for(mode()))
        .border_b_1()
        .border_color(divider())
}

/// The side padding of the title bar, and the distance of its right-hand buttons from the window's edge.
pub const HEADER_PAD: f32 = 16.0;

/// Puts a title bar over the top of the page it sits in. The page must be `relative`, and its scroll area pads its top with
/// `under_header`.
pub fn pinned(header: Div) -> Div {
    header.absolute().top_0().left_0().w_full()
}

/// The error or notice line of a page. It floats over the bottom edge, so the page's list reaches the window's edge and the line
/// takes no room while it is empty.
pub fn status_line(text: impl Into<SharedString>) -> Option<Div> {
    let text: SharedString = text.into();
    if text.is_empty() {
        return None;
    }
    Some(
        div()
            .absolute()
            .bottom_0()
            .left_0()
            .w_full()
            .px(gutter(12.0))
            .py_1()
            .text_xs()
            .text_color(rgb(palette().bad))
            .child(text),
    )
}

/// The top padding of a scroll area that runs under the title bar: the bar's height and the space the content keeps below it.
pub fn under_header(gap: f32) -> gpui::Pixels {
    px(HEADER_HEIGHT + gap)
}

pub fn view_header(title: impl Into<SharedString>) -> Div {
    bar().gap_3().overflow_hidden().child(
        // The title keeps its width. The toolbar controls after it shrink first.
        div()
            .flex_none()
            .whitespace_nowrap()
            .text_size(crate::ui::tpx(15.0))
            .font_weight(gpui::FontWeight::BOLD)
            .child(title.into()),
    )
}

/// The header of a detail page: a back arrow and the name of the view it came from at the left, then `actions` at the right. It is
/// the pinned title bar, so the page's body holds no back link and no action buttons. Esc goes back too: the page's root handles it.
pub fn detail_header(
    back_label: impl Into<SharedString>,
    on_back: impl Fn(&gpui::ClickEvent, &mut gpui::Window, &mut gpui::App) + 'static,
    actions: Vec<gpui::AnyElement>,
) -> Div {
    let p = palette();
    let label: SharedString = back_label.into();
    let back = div()
        .id("back")
        .debug_selector(|| "detail-back".to_string())
        .flex_none()
        .flex()
        .items_center()
        .gap_1p5()
        .h(px(28.0))
        .pl_1()
        .pr_2()
        .rounded_md()
        .cursor_pointer()
        .hover(|s| s.bg(field_hover_fill()))
        .role(gpui::Role::Button)
        .aria_label(format!("Back to {label}"))
        .whitespace_nowrap()
        .text_size(crate::ui::tpx(15.0))
        .font_weight(gpui::FontWeight::BOLD)
        .child(gpui::svg().path("icons/chevron-left.svg").size(px(16.0)).flex_none().text_color(rgb(p.text)))
        .child(label)
        .on_click(on_back);
    let actions = div().debug_selector(|| "detail-actions".to_string()).flex_none().flex().items_center().gap_2().children(actions);
    bar().gap_2().child(back).child(div().flex_1()).child(actions)
}

/// Whether a key press is Esc, which goes back from a detail page as the Mac's `.cancelAction`.
pub fn is_escape(event: &gpui::KeyDownEvent) -> bool {
    event.keystroke.key == "escape" && !event.keystroke.modifiers.modified()
}

/// A group of rows on one rounded panel, as the automation details draw it: radius 10, a hairline border and a faint fill.
pub fn panel_card() -> Div {
    div()
        .flex_none()
        .flex()
        .flex_col()
        .rounded(px(10.0))
        .border_1()
        .border_color(divider())
        .bg(gpui::rgba((palette().field_bg << 8) | 0x66))
        .overflow_hidden()
}

/// The small caps title bar above a panel.
pub fn panel_title(title: impl Into<SharedString>) -> Div {
    let p = palette();
    let title: SharedString = title.into();
    div()
        .flex_none()
        .min_h(px(22.0))
        .px_3()
        .flex()
        .items_center()
        .rounded_md()
        .bg(gpui::rgba((p.field_bg << 8) | 0x55))
        .text_size(crate::ui::tpx(11.0))
        .font_weight(gpui::FontWeight::SEMIBOLD)
        .text_color(rgb(p.muted))
        .child(SharedString::from(title.to_uppercase()))
}

/// The search field of a header: a magnifier and the input, 210 px wide.
pub fn search_box(input: Entity<crate::text_input::TextInput>) -> Div {
    let p = palette();
    div()
        .flex_shrink(1.0)
        .w(px(180.0))
        .min_w(px(48.0))
        .overflow_hidden()
        .h(px(26.0))
        .px_2()
        .flex()
        .items_center()
        .gap_2()
        .rounded_lg()
        .bg(quiet_fill())
        .border_1()
        .border_color(field_edge())
        .text_size(crate::ui::tpx(13.0))
        .text_color(rgb(p.text))
        .child(
            gpui::svg()
                .path("icons/search.svg")
                .size(px(14.0))
                .flex_none()
                .text_color(rgb(p.muted)),
        )
        .child(div().flex_1().min_w(px(0.0)).child(input))
}

pub fn heading(text: &'static str) -> Div {
    div()
        .text_size(crate::ui::tpx(13.0))
        .font_weight(gpui::FontWeight::SEMIBOLD)
        .text_color(rgb(palette().text))
        .child(text)
}

pub fn muted(text: impl Into<SharedString>) -> Div {
    div()
        .text_size(crate::ui::tpx(11.0))
        .text_color(rgb(palette().muted))
        .child(text.into())
}

/// Keeps a press on a control in a page header from moving the window or zooming it on a double click. On the Mac the header is the
/// title bar, and the main view starts a window move from any press there that nobody claimed.
pub fn claims_press<T: gpui::InteractiveElement>(element: T) -> T {
    if cfg!(target_os = "macos") {
        element.on_mouse_down(gpui::MouseButton::Left, |_, _, _| crate::text_input::PRESSED_IN_FIELD.set(true))
    } else {
        element
    }
}

/// A click on a button inside a clickable row. GPUI hands a click to the child and then to every parent with an `on_click`, so a
/// button in a row would also run the row's handler. `on_own_click` stops the click at the button.
pub trait OwnClick: gpui::StatefulInteractiveElement + Sized {
    fn on_own_click(self, listener: impl Fn(&gpui::ClickEvent, &mut gpui::Window, &mut gpui::App) + 'static) -> Self {
        self.on_click(move |event, window, cx| {
            cx.stop_propagation();
            listener(event, window, cx);
        })
    }
}

impl<T: gpui::StatefulInteractiveElement> OwnClick for T {}

/// Which edge of its control an overlay lines up with.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Edge {
    Left,
    Right,
}

/// The layer every popover, dropdown menu and picker list draws in. It is a zero-size box that the caller places at the point the
/// panel hangs from, such as the control's bottom corner. The panel is drawn on top of everything, with `anchor` of the panel on that
/// point, inside the window with an 8 px margin, and takes no room in the layout. A press outside the panel calls `on_close`, unless
/// `ignore` says the press belongs to the control. Esc calls `on_close` while the keyboard focus is inside the panel. The owner's own
/// Esc handler covers the case where the focus is elsewhere.
pub fn overlay_layer(
    id: impl Into<gpui::ElementId>,
    anchor: gpui::Anchor,
    panel: impl IntoElement,
    ignore: Option<std::rc::Rc<dyn Fn(&gpui::Point<gpui::Pixels>) -> bool>>,
    on_close: impl Fn(&mut gpui::Window, &mut gpui::App) + 'static,
) -> Div {
    let on_close = std::rc::Rc::new(on_close);
    let esc = on_close.clone();
    let above = matches!(anchor, gpui::Anchor::BottomLeft | gpui::Anchor::BottomRight | gpui::Anchor::BottomCenter);
    let panel = div()
        .id(id)
        .occlude()
        .when(!above, |d| d.pt(px(4.0)))
        .when(above, |d| d.pb(px(4.0)))
        .on_mouse_down_out(move |event, window, cx| {
            if ignore.as_ref().is_some_and(|ignore| ignore(&event.position)) {
                return;
            }
            on_close(window, cx);
        })
        .on_key_down(move |event, window, cx| {
            if event.keystroke.key == "escape" {
                cx.stop_propagation();
                esc(window, cx);
            }
        })
        .child(panel);
    div()
        .absolute()
        .w(px(0.0))
        .h(px(0.0))
        .child(gpui::deferred(gpui::anchored().anchor(anchor).snap_to_window_with_margin(px(8.0)).child(panel)).with_priority(1))
}

/// A context menu at a point, such as the pointer's: drawn on top of everything and kept inside the window. The caller supplies the
/// layer that closes it on a press outside.
pub fn overlay_at(at: gpui::Point<gpui::Pixels>, panel: impl IntoElement) -> impl IntoElement {
    gpui::deferred(gpui::anchored().position(at).snap_to_window_with_margin(px(8.0)).child(panel)).with_priority(1)
}

/// A control with a panel under it: a dropdown menu, a picker list or a popover. `panel` is `Some` while it is open. The panel
/// hangs from the control's bottom `edge` and floats above the content, so nothing behind it moves.
pub fn dropdown(
    id: impl Into<gpui::ElementId>,
    trigger: impl IntoElement,
    edge: Edge,
    panel: Option<gpui::AnyElement>,
    on_close: impl Fn(&mut gpui::Window, &mut gpui::App) + 'static,
) -> Div {
    let wrapper = div().relative().child(trigger);
    let Some(panel) = panel else { return wrapper };
    let bounds: std::rc::Rc<std::cell::Cell<Option<gpui::Bounds<gpui::Pixels>>>> = Default::default();
    let measure = bounds.clone();
    let anchor = match edge {
        Edge::Left => gpui::Anchor::TopLeft,
        Edge::Right => gpui::Anchor::TopRight,
    };
    let inside: std::rc::Rc<dyn Fn(&gpui::Point<gpui::Pixels>) -> bool> = std::rc::Rc::new(move |at| bounds.get().is_some_and(|b| b.contains(at)));
    let layer = overlay_layer(id, anchor, panel, Some(inside), on_close).top(gpui::relative(1.0));
    let layer = match edge {
        Edge::Left => layer.left(px(0.0)),
        Edge::Right => layer.right(px(0.0)),
    };
    wrapper.child(gpui::canvas(move |b, _, _| measure.set(Some(b)), |_, _, _, _| {}).absolute().top_0().left_0().size_full()).child(layer)
}

/// A rounded button. The caller gives it an id and an `on_click`.
pub fn button(
    id: impl Into<gpui::ElementId>,
    label: impl Into<SharedString>,
    colour: u32,
) -> Stateful<Div> {
    claims_press(div().id(id))
        .px_3()
        .py_1()
        .rounded_md()
        .bg(button_fill())
        .when(mode() == Mode::Light, |s| s.border_1().border_color(gpui::rgba(0x00000026)))
        .text_size(crate::ui::tpx(12.0))
        .text_color(rgb(colour))
        .cursor_pointer()
        .hover(|s| s.bg(crate::ui::field_hover_fill()))
        .child(label.into())
}

/// A button filled with the accent colour and white text: the Mac's `.borderedProminent`, the primary button of a bubble.
pub fn primary_button(id: impl Into<gpui::ElementId>, label: impl Into<SharedString>) -> Stateful<Div> {
    let p = palette();
    claims_press(div().id(id))
        .px_3()
        .py_1()
        .rounded_md()
        .bg(rgb(p.accent))
        .text_size(crate::ui::tpx(12.0))
        .text_color(rgb(p.on_accent))
        .cursor_pointer()
        .hover(|s| s.opacity(0.85))
        .child(label.into())
}

/// A button of a bubble, by its style: primary is filled with the accent, the others are plain (`.bordered`), a destructive one
/// with red text.
pub fn bubble_button(
    id: impl Into<gpui::ElementId>,
    label: impl Into<SharedString>,
    style: ironpet_shell_core::notify::ButtonStyle,
) -> Stateful<Div> {
    use ironpet_shell_core::notify::ButtonStyle;
    match style {
        ButtonStyle::Primary => primary_button(id, label),
        ButtonStyle::Destructive => button(id, label, palette().bad),
        ButtonStyle::Normal => button(id, label, palette().text),
    }
}

/// A field with a frame. The input draws itself inside.
pub fn framed(input: Entity<crate::text_input::TextInput>) -> Div {
    div()
        .flex_1()
        .min_w(px(0.0))
        .px_3()
        .py_1p5()
        .rounded_md()
        .bg(crate::ui::field_fill())
        .text_size(crate::ui::tpx(12.0))
        .text_color(rgb(palette().text))
        .child(input)
}

/// A pill with a short word, such as an agent's state.
pub fn pill(text: impl Into<SharedString>, colour: u32) -> Div {
    div()
        .px_2()
        .h(px(20.0))
        .flex()
        .items_center()
        .rounded_full()
        .bg(button_fill())
        .when(mode() == Mode::Light, |s| s.border_1().border_color(gpui::rgba(0x00000026)))
        .text_xs()
        .text_color(rgb(colour))
        .child(text.into())
}

/// An on and off switch. The caller gives it an id and an `on_click`, and ignores the click while `enabled` is false.
pub fn switch(id: impl Into<gpui::ElementId>, on: bool, enabled: bool) -> Stateful<Div> {
    let p = palette();
    claims_press(div().id(id))
        .flex()
        .items_center()
        .flex_none()
        .w(px(38.0))
        .h(px(22.0))
        .px(px(3.0))
        .rounded_full()
        .bg(rgb(if on { p.accent } else { p.field_hover }))
        .when(on, |s| s.justify_end())
        .opacity(if enabled { 1.0 } else { 0.4 })
        .when(enabled, |s| s.cursor_pointer())
        .child(
            div()
                .size(px(16.0))
                .rounded_full()
                .bg(rgb(if on { p.on_accent } else { p.muted })),
        )
}

/// What the chat and the first-run screen show while an agent waits for a downloadable runtime: the line, the size, and the Install
/// button. A press while the download runs does nothing, so the caller wires `on_install` as it is.
pub fn runtime_card(
    offer: &ironpet_shell_core::models::RuntimeOffer,
    error: Option<&str>,
    on_install: impl Fn(&gpui::ClickEvent, &mut gpui::Window, &mut gpui::App) + 'static,
) -> Div {
    let installing = offer.installing;
    let install = button(
        "install-runtime",
        offer.button(),
        if installing {
            palette().muted
        } else {
            palette().text
        },
    );
    div()
        .flex()
        .flex_col()
        .gap_2()
        .p_3()
        .rounded_md()
        .bg(crate::ui::field_fill())
        .child(div().text_sm().whitespace_normal().child(offer.prompt()))
        .when_some(error.map(str::to_string), |card, e| {
            card.child(div().text_xs().text_color(rgb(palette().bad)).child(e))
        })
        .child(div().flex().child(if installing {
            install
        } else {
            install.on_click(on_install)
        }))
}

/// Test helper: the back control and the actions of a detail page sit inside the pinned title bar, back first.
#[cfg(test)]
pub(crate) fn assert_detail_header(vcx: &mut gpui::VisualTestContext, also_inside: &[&'static str]) {
    let bar = vcx.debug_bounds("title-bar").expect("the title bar is drawn");
    let back = vcx.debug_bounds("detail-back").expect("the back arrow is drawn");
    let actions = vcx.debug_bounds("detail-actions").expect("the actions are drawn");
    let inside = |b: gpui::Bounds<gpui::Pixels>| bar.contains(&b.origin) && bar.contains(&b.bottom_right());
    assert!(inside(back), "the back arrow is in the bar: {back:?} in {bar:?}");
    assert!(inside(actions), "the actions are in the bar: {actions:?} in {bar:?}");
    assert!(back.right() <= actions.left(), "the back arrow is at the left and the actions at the right");
    assert!(back.left() < bar.left() + px(40.0), "the back arrow starts at the bar's left edge");
    for name in also_inside {
        let b = vcx.debug_bounds(name).unwrap_or_else(|| panic!("{name} is drawn"));
        assert!(inside(b) && actions.contains(&b.origin), "{name} is an action in the bar: {b:?}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn luminance(rgb: u32) -> f64 {
        let channel = |shift: u32| {
            let c = f64::from((rgb >> shift) & 0xff) / 255.0;
            if c <= 0.03928 {
                c / 12.92
            } else {
                ((c + 0.055) / 1.055).powf(2.4)
            }
        };
        0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    fn contrast(a: u32, b: u32) -> f64 {
        let (hi, lo) = (
            luminance(a).max(luminance(b)),
            luminance(a).min(luminance(b)),
        );
        (hi + 0.05) / (lo + 0.05)
    }

    #[test]
    fn text_is_readable_on_every_background_in_both_palettes() {
        for (name, p) in [("dark", DARK), ("light", LIGHT)] {
            for bg in [p.content_bg, p.sidebar_bg, p.field_bg] {
                for (what, fg, least) in [
                    ("text", p.text, 4.5),
                    ("muted", p.muted, 4.5),
                    ("good", p.good, if name == "light" { 1.5 } else { 4.5 }),
                    ("bad", p.bad, if name == "light" { 2.5 } else { 4.5 }),
                    ("warn", p.warn, if name == "light" { 1.5 } else { 4.5 }),
                ] {
                    let ratio = contrast(fg, bg);
                    assert!(ratio >= least, "{name} {what} on {bg:06x} is {ratio:.2}:1");
                }
            }
            assert!(contrast(p.on_accent, p.accent) >= 4.5, "{name} accent text");
            assert!(contrast(p.chip_text, p.chip_bg) >= 4.5, "{name} chip text");
        }
    }

    #[test]
    fn the_caret_is_the_accent_and_shows_on_every_field_background() {
        for (mode, p) in [(Mode::Dark, DARK), (Mode::Light, LIGHT)] {
            if mode == Mode::Light {
                assert_eq!(caret_colour_for(mode), p.accent, "the caret is the accent");
            } else {
                assert_ne!(caret_colour_for(mode), p.accent, "dark lifts the accent one step");
            }
            for (name, bg) in [("content", p.content_bg), ("sidebar", p.sidebar_bg), ("field", p.field_bg)] {
                let ratio = contrast(caret_colour_for(mode), bg);
                assert!(ratio >= 3.0, "{mode:?} caret on {name} {bg:06x} is {ratio:.2}:1");
            }
        }
    }

    #[test]
    fn surfaces_are_opaque_enough_to_read_and_hover_is_never_fainter_than_rest() {
        assert!(composer_fill_for(Mode::Dark).a >= 0.6 && field_fill_for(Mode::Dark).a >= 0.6);
        assert!(quiet_fill_for(Mode::Dark).a >= 0.5);
        assert!(card_fill_for(Mode::Dark).a >= 0.6);
        for mode in [Mode::Dark, Mode::Light] {
            assert!(composer_edge_for(mode).a > 0.0, "{mode:?} the edge is still drawn");
            assert!(quiet_fill_for(mode).a <= field_fill_for(mode).a, "{mode:?} quiet fill");
            assert!(field_hover_fill_for(mode).a >= field_fill_for(mode).a, "{mode:?} field hover");
            assert!(card_fill_for(mode).a >= 0.6, "{mode:?} card");
            assert!(field_hover_fill_for(mode).a >= card_fill_for(mode).a, "{mode:?} card hover");
            let veil = gpui::rgba(crate::backdrop::veil(mode));
            assert_eq!(composer_fill_for(mode), field_fill_for(mode), "{mode:?} message field fill is the text field's");
            assert_eq!(bar_fill_for(mode), veil, "{mode:?} title bar fill is the sidebar's");
            assert_eq!(composer_edge_for(mode), divider_for(mode), "{mode:?} message field edge");
        }
    }

    #[test]
    fn popovers_follow_the_macs_colours_in_each_theme() {
        assert_eq!(popover_bg_for(Mode::Dark), gpui::rgb(0x323232));
        assert_eq!(popover_bg_for(Mode::Light), gpui::rgb(0xececec));
        assert_eq!(popover_picker_for(Mode::Dark), gpui::rgb(0x3b3b3b));
        assert_eq!(popover_button_for(Mode::Light), gpui::rgb(0xffffff));
    }

    #[test]
    fn the_appearance_setting_is_kept_for_the_small_windows() {
        use ironpet_shell_core::theme::ThemeChoice;
        for choice in [ThemeChoice::Light, ThemeChoice::Dark, ThemeChoice::System] {
            set_theme_choice(choice);
            assert_eq!(theme_choice(), choice);
        }
    }

    #[test]
    fn each_mode_picks_its_palette() {
        assert_eq!(palette_for(Mode::Light).content_bg, LIGHT.content_bg);
        assert_eq!(palette_for(Mode::Dark).content_bg, DARK.content_bg);
    }

    #[test]
    fn a_pane_beside_a_panel_gets_its_own_gutter_and_not_the_windows() {
        // A 1,400 px window with a 340 px panel leaves a 1,060 px pane: the 768 column is centred in it.
        assert_eq!(gutter_in(1060.0, 768.0, 12.0), px(146.0));
        // At 768 + 2 x 12 the column just fits, and under it the pane is filled with the least padding.
        assert_eq!(gutter_in(792.0, 768.0, 12.0), px(12.0));
        assert_eq!(gutter_in(600.0, 768.0, 12.0), px(12.0));
        assert_eq!(gutter_in(600.0, 768.0, 16.0), px(16.0));
        // The window's own gutter is the same rule with the window's width.
        set_content_width(1400.0);
        assert_eq!(gutter(12.0), gutter_in(1400.0, 768.0, 12.0));
        set_content_width(0.0);
    }

    #[test]
    fn the_gutter_centres_a_768_column_and_never_drops_under_its_least() {
        // 1,600 points wide with a 160 point sidebar: (1,440 - 768) / 2.
        set_content_width(1440.0);
        assert_eq!(gutter(16.0), px(336.0));
        assert_eq!(gutter_for(840.0, 12.0), px(300.0));
        // Narrower than the column: the least is kept.
        set_content_width(700.0);
        assert_eq!(gutter(16.0), px(16.0));
        assert_eq!(gutter_for(840.0, 12.0), px(12.0));
        // Exactly the cap.
        set_content_width(768.0);
        assert_eq!(gutter(0.0), px(0.0));
    }

    #[test]
    fn tpx_multiplies_a_size_by_the_text_scale_of_this_thread() {
        set_text_scale(1.3);
        assert_eq!(tpx(10.0), px(13.0));
        set_text_scale(0.9);
        assert_eq!(tpx(20.0), px(18.0));
        set_text_scale(1.0);
        assert_eq!(tpx(12.0), px(12.0));
    }

    /// Every file of the main window draws its text through `tpx`, so the Text size reaches it. The small windows below keep fixed
    /// sizes on purpose: the pet, the dictation bar, the reply overlay, the desktop agent, the meeting panel, the speaker prompt, the
    /// Connect window and the server windows. Previews draw those too.
    #[test]
    fn a_main_window_file_sizes_text_with_tpx_and_not_with_a_plain_px() {
        const FIXED_SIZE_FILES: [&str; 12] = [
            "pet_view.rs",
            "call_offer_view.rs",
            "pet_bubble.rs",
            "pill.rs",
            "reply_overlay.rs",
            "meeting_panel.rs",
            "speaker_prompt.rs",
            "connect.rs",
            "server_boot.rs",
            "windows.rs",
            "previews.rs",
            "desktop_agent/",
        ];
        fn rust_files(dir: &std::path::Path, out: &mut Vec<std::path::PathBuf>) {
            for entry in std::fs::read_dir(dir).unwrap() {
                let path = entry.unwrap().path();
                if path.is_dir() {
                    rust_files(&path, out);
                } else if path.extension().is_some_and(|e| e == "rs") {
                    out.push(path);
                }
            }
        }
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let mut files = Vec::new();
        rust_files(&root, &mut files);
        // The needles are built here, so this file does not match itself.
        let needles = [format!("{}(px(", "text_size"), format!("{}(px(", "line_height")];
        let mut offenders = Vec::new();
        for file in files {
            let name = file.strip_prefix(&root).unwrap().to_string_lossy().replace('\\', "/");
            if FIXED_SIZE_FILES.iter().any(|fixed| name == *fixed || (fixed.ends_with('/') && name.starts_with(fixed))) {
                continue;
            }
            let text = std::fs::read_to_string(&file).unwrap();
            for (number, line) in text.lines().enumerate() {
                if line.trim_start().starts_with("//") {
                    continue;
                }
                if needles.iter().any(|n| line.contains(n.as_str())) {
                    offenders.push(format!("{name}:{}", number + 1));
                }
            }
        }
        assert!(offenders.is_empty(), "use crate::ui::tpx(..) for text sizes and line heights of the main window: {offenders:?}");
    }
}
