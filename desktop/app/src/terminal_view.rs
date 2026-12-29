//! The terminal of a dashboard's `terminal` node. The host starts the command in a pseudo-terminal (`GET /v1/terminal`), and this
//! view draws what the host sends with `alacritty_terminal`'s grid, takes the keyboard, and tells the host the size. The Mac's
//! `DashboardTerminalView` (SwiftTerm) is the reference. Dropping the view closes the socket, and the host hangs the process up.

use std::cell::Cell;
use std::rc::Rc;
use std::sync::mpsc::{channel, Receiver, Sender};
use std::time::Duration;

use alacritty_terminal::event::{Event, EventListener};
use alacritty_terminal::grid::{Dimensions, Scroll};
use alacritty_terminal::index::Point;
use alacritty_terminal::term::cell::Flags;
use alacritty_terminal::term::{Config, TermMode};
use alacritty_terminal::vte::ansi::{Color, Processor};
use alacritty_terminal::Term;
use gpui::{
    canvas, div, font, prelude::*, px, rgb, Bounds, Context, FocusHandle, Focusable, Hsla, KeyDownEvent, MouseButton, Pixels,
    ScrollEvent, SharedString, StyledText, TextRun, UnderlineStyle, Window,
};
use ironpet_shell_core::theme::Mode;
use ironpet_shell_core::tls::ServerTrust;
use ironpet_shell_core::terminal::{self, Key, Phase, Session, Step, TerminalLink};

use crate::chat_view::MONO;
use crate::ui;

const FONT_SIZE: f32 = 12.5;
const LINE_HEIGHT: f32 = 16.5;
/// The padding inside the card, on each side.
const PAD: f32 = 6.0;
/// The lines the person can scroll back.
const HISTORY: usize = 5000;
/// The most frames one tick feeds to the screen.
const MAX_FRAMES_PER_TICK: usize = 64;
const TICK: Duration = Duration::from_millis(16);

/// Collects what the terminal model wants written back to the process: answers to cursor and device queries.
struct Events(Sender<String>);

impl EventListener for Events {
    fn send_event(&self, event: Event) {
        if let Event::PtyWrite(text) = event {
            let _ = self.0.send(text);
        }
    }
}

struct GridSize {
    cols: usize,
    rows: usize,
}

impl Dimensions for GridSize {
    fn total_lines(&self) -> usize {
        self.rows
    }
    fn screen_lines(&self) -> usize {
        self.rows
    }
    fn columns(&self) -> usize {
        self.cols
    }
}

/// What it takes to reach the host and start the command.
pub struct Connect {
    pub base: String,
    pub trust: ServerTrust,
    pub token: Option<String>,
    pub dashboard: String,
    pub command: Vec<String>,
}

pub struct TerminalView {
    focus: FocusHandle,
    session: Session,
    connect: Option<Connect>,
    link: Option<TerminalLink>,
    term: Term<Events>,
    parser: Processor,
    writes: Receiver<String>,
    cols: usize,
    rows: usize,
    /// The size the host was last told, in the open message or a resize.
    told: (usize, usize),
    height: f32,
    /// Where the grid was drawn last, set while painting.
    bounds: Rc<Cell<Option<Bounds<Pixels>>>>,
    /// The width of a cell and the height of a line, measured at the first draw.
    metrics: Option<(f32, f32)>,
    scroll_carry: f32,
}

impl Focusable for TerminalView {
    fn focus_handle(&self, _: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

impl TerminalView {
    /// A terminal that starts `connect.command` on the host once it knows its size.
    pub fn new(connect: Connect, height: f32, cx: &mut Context<Self>) -> Self {
        let mut view = Self::bare(Some(connect), height, 80, 24, cx);
        view.start_ticking(cx);
        view
    }

    /// A terminal that shows `output` and talks to nobody, for the previews.
    #[cfg(feature = "previews")]
    pub fn preview(output: &[u8], cols: usize, rows: usize, height: f32, cx: &mut Context<Self>) -> Self {
        let mut view = Self::bare(None, height, cols, rows, cx);
        view.session.on(terminal::Incoming::Message(terminal::ServerMessage::Opened));
        view.feed(output);
        view
    }

    fn bare(connect: Option<Connect>, height: f32, cols: usize, rows: usize, cx: &mut Context<Self>) -> Self {
        let (tx, writes) = channel();
        let config = Config { scrolling_history: HISTORY, ..Config::default() };
        let term = Term::new(config, &GridSize { cols, rows }, Events(tx));
        let mut session = Session::new();
        if connect.is_none() {
            session.phase = Phase::Connecting;
        }
        Self {
            focus: cx.focus_handle(),
            session,
            connect,
            link: None,
            term,
            parser: Processor::new(),
            writes,
            cols,
            rows,
            told: (cols, rows),
            height,
            bounds: Rc::new(Cell::new(None)),
            metrics: None,
            scroll_carry: 0.0,
        }
    }

    fn start_ticking(&mut self, cx: &mut Context<Self>) {
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(TICK).await;
            let alive = this.update(cx, |this, cx| {
                if this.tick() {
                    cx.notify();
                }
            });
            if alive.is_err() {
                break;
            }
        })
        .detach();
    }

    /// Reads what the host sent, opens the socket once the size is known, and follows a change of size. True when the screen changed.
    fn tick(&mut self) -> bool {
        let mut changed = false;
        if let Some((cols, rows)) = self.measured() {
            if self.link.is_none() && self.session.phase == Phase::Connecting && self.connect.is_some() {
                self.resize_grid(cols, rows);
                let c = self.connect.as_ref().expect("checked above");
                let open = terminal::open_message(&c.dashboard, &c.command, cols, rows);
                self.link = Some(TerminalLink::open(&c.base, &c.trust, c.token.as_deref(), open));
                self.told = (cols, rows);
            } else if (cols, rows) != (self.cols, self.rows) && self.connect.is_some() {
                self.resize_grid(cols, rows);
                changed = true;
            }
        }
        let mut frames = Vec::new();
        if let Some(link) = &self.link {
            // A flood of output is read over several ticks, so one tick never holds the window for long.
            while frames.len() < MAX_FRAMES_PER_TICK {
                let Ok(incoming) = link.incoming.try_recv() else { break };
                frames.push(incoming);
            }
        }
        for incoming in frames {
            match self.session.on(incoming) {
                Step::Output(bytes) => self.feed(&bytes),
                Step::Changed | Step::None => {}
            }
            changed = true;
        }
        // A resize that came before the host answered `terminal.opened` reaches it once it is running.
        if self.session.phase == Phase::Running && (self.cols, self.rows) != self.told {
            if let Some(link) = &self.link {
                link.send_text(terminal::resize_message(self.cols, self.rows));
                self.told = (self.cols, self.rows);
            }
        }
        let mut answers = String::new();
        while let Ok(text) = self.writes.try_recv() {
            answers.push_str(&text);
        }
        if !answers.is_empty() {
            self.send(answers.as_bytes());
        }
        changed
    }

    fn measured(&self) -> Option<(usize, usize)> {
        let bounds = self.bounds.get()?;
        let (cell_width, line_height) = self.metrics?;
        let width = f32::from(bounds.size.width) - 2.0 * PAD;
        let height = f32::from(bounds.size.height) - 2.0 * PAD;
        if width < cell_width || height < line_height {
            return None;
        }
        Some((terminal::clamp((width / cell_width) as usize), terminal::clamp((height / line_height) as usize)))
    }

    fn resize_grid(&mut self, cols: usize, rows: usize) {
        self.cols = cols;
        self.rows = rows;
        self.term.resize(GridSize { cols, rows });
    }

    fn feed(&mut self, bytes: &[u8]) {
        self.parser.advance(&mut self.term, bytes);
    }

    fn send(&mut self, bytes: &[u8]) {
        if self.session.phase != Phase::Running {
            return;
        }
        if let Some(link) = &self.link {
            link.send_input(bytes);
        }
    }

    fn key_down(&mut self, event: &KeyDownEvent, _: &mut Window, cx: &mut Context<Self>) {
        let keys = &event.keystroke;
        let m = &keys.modifiers;
        let paste = (m.platform && keys.key == "v") || (m.control && m.shift && keys.key == "v");
        if paste {
            if let Some(text) = cx.read_from_clipboard().and_then(|item| item.text()) {
                let bracketed = self.term.mode().contains(TermMode::BRACKETED_PASTE);
                self.send(&terminal::paste_bytes(&text, bracketed));
                self.term.scroll_display(Scroll::Bottom);
                cx.notify();
            }
            cx.stop_propagation();
            return;
        }
        // The Command key belongs to the app, not to the program in the terminal.
        if m.platform {
            return;
        }
        let name = if keys.key == "space" { " " } else { keys.key.as_str() };
        let text = keys.key_char.as_deref();
        // On a Mac, Option makes another character (a letter with an accent), which is typed as it is. Elsewhere Alt is Meta.
        let alt = m.alt && !(cfg!(target_os = "macos") && text.is_some_and(|t| t != keys.key));
        let key = Key { name, text, control: m.control, alt, shift: m.shift };
        if let Some(bytes) = terminal::encode_key(&key, self.term.mode().contains(TermMode::APP_CURSOR)) {
            self.send(&bytes);
            self.term.scroll_display(Scroll::Bottom);
            cx.stop_propagation();
            cx.notify();
        }
    }

    fn wheel(&mut self, event: &ScrollEvent, _: &mut Window, cx: &mut Context<Self>) {
        let line = self.metrics.map_or(LINE_HEIGHT, |m| m.1);
        self.scroll_carry += f32::from(event.delta.pixel_delta(px(line)).y) / line;
        let lines = self.scroll_carry.trunc() as i32;
        if lines == 0 {
            return;
        }
        self.scroll_carry -= lines as f32;
        let mode = *self.term.mode();
        if mode.contains(TermMode::ALT_SCREEN) && mode.contains(TermMode::ALTERNATE_SCROLL) {
            // A full-screen program has no history. The wheel moves its cursor, as other terminals do.
            let arrow: &[u8] = match (lines > 0, mode.contains(TermMode::APP_CURSOR)) {
                (true, true) => b"\x1bOA",
                (true, false) => b"\x1b[A",
                (false, true) => b"\x1bOB",
                (false, false) => b"\x1b[B",
            };
            for _ in 0..lines.unsigned_abs() {
                self.send(arrow);
            }
        } else {
            self.term.scroll_display(Scroll::Delta(lines));
        }
        cx.stop_propagation();
        cx.notify();
    }
}

// Colours.

struct Theme {
    background: u32,
    foreground: u32,
    ansi: [u32; 16],
}

fn theme(mode: Mode) -> Theme {
    match mode {
        Mode::Dark => Theme {
            background: 0x14161a,
            foreground: 0xe4e6ea,
            ansi: [
                0x1d1f24, 0xe5534b, 0x57ab5a, 0xc69026, 0x539bf5, 0xb083f0, 0x39c5cf, 0xadbac7, 0x636e7b, 0xff938a, 0x6bc46d, 0xdaaa3f,
                0x6cb6ff, 0xdcbdfb, 0x56d4dd, 0xf0f3f6,
            ],
        },
        Mode::Light => Theme {
            background: 0xfbfbfc,
            foreground: 0x1f2328,
            ansi: [
                0x24292f, 0xcf222e, 0x116329, 0x7d4e00, 0x0969da, 0x8250df, 0x1b7c83, 0x6e7781, 0x57606a, 0xa40e26, 0x1a7f37, 0x633c01,
                0x218bff, 0xa475f9, 0x3192aa, 0x8c959f,
            ],
        },
    }
}

fn resolve(color: Color, theme: &Theme) -> u32 {
    match color {
        Color::Spec(c) => (u32::from(c.r) << 16) | (u32::from(c.g) << 8) | u32::from(c.b),
        Color::Indexed(i) => indexed(i, theme),
        Color::Named(name) => match name as usize {
            n @ 0..=15 => theme.ansi[n],
            // The dim variants follow the normal ones.
            n @ 259..=266 => theme.ansi[n - 259],
            257 => theme.background,
            _ => theme.foreground,
        },
    }
}

fn indexed(i: u8, theme: &Theme) -> u32 {
    match i {
        0..=15 => theme.ansi[i as usize],
        16..=231 => {
            let n = u32::from(i) - 16;
            let level = |v: u32| if v == 0 { 0 } else { 55 + 40 * v };
            (level(n / 36) << 16) | (level(n / 6 % 6) << 8) | level(n % 6)
        }
        _ => {
            let v = 8 + 10 * (u32::from(i) - 232);
            (v << 16) | (v << 8) | v
        }
    }
}

fn hsla(hex: u32) -> Hsla {
    rgb(hex).into()
}

/// One screen line as text and the runs that colour it.
#[derive(Default)]
struct Line {
    text: String,
    runs: Vec<TextRun>,
}

impl Line {
    fn push(&mut self, c: char, style: &TextRun) {
        let len = c.len_utf8();
        self.text.push(c);
        if let Some(last) = self.runs.last_mut() {
            if last.font == style.font
                && last.color == style.color
                && last.background_color == style.background_color
                && last.underline == style.underline
            {
                last.len += len;
                return;
            }
        }
        self.runs.push(TextRun { len, ..style.clone() });
    }
}

impl TerminalView {
    /// The screen as lines of text with colour runs.
    fn lines(&self, focused: bool) -> Vec<Line> {
        let theme = theme(ui::mode());
        let content = self.term.renderable_content();
        let mut lines: Vec<Line> = (0..self.rows).map(|_| Line::default()).collect();
        let cursor = (focused && content.display_offset == 0 && content.mode.contains(TermMode::SHOW_CURSOR)).then_some(content.cursor.point);
        let regular = font(MONO);
        for cell in content.display_iter {
            let row = cell.point.line.0 + content.display_offset as i32;
            if row < 0 || row as usize >= lines.len() || cell.flags.intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER) {
                continue;
            }
            let (mut fg, mut bg) = (resolve(cell.fg, &theme), resolve(cell.bg, &theme));
            if cell.flags.contains(Flags::INVERSE) {
                std::mem::swap(&mut fg, &mut bg);
            }
            let at_cursor = cursor.is_some_and(|p: Point| p == cell.point);
            if at_cursor {
                std::mem::swap(&mut fg, &mut bg);
            }
            let mut face = regular.clone();
            if cell.flags.contains(Flags::BOLD) {
                face = face.bold();
            }
            if cell.flags.contains(Flags::ITALIC) {
                face = face.italic();
            }
            let mut color = hsla(fg);
            if cell.flags.contains(Flags::DIM) {
                color.a = 0.6;
            }
            let shows_bg = bg != theme.background || at_cursor;
            let style = TextRun {
                len: 0,
                font: face,
                color,
                background_color: shows_bg.then(|| hsla(bg)),
                underline: cell.flags.intersects(Flags::ALL_UNDERLINES).then(|| UnderlineStyle {
                    thickness: px(1.0),
                    color: Some(color),
                    wavy: cell.flags.contains(Flags::UNDERCURL),
                }),
                strikethrough: None,
            };
            let c = if cell.flags.contains(Flags::HIDDEN) || cell.c == '\0' { ' ' } else { cell.c };
            lines[row as usize].push(c, &style);
        }
        lines
    }
}

impl gpui::Render for TerminalView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let colors = theme(ui::mode());
        let p = ui::palette();
        if self.metrics.is_none() {
            let system = window.text_system();
            let id = system.resolve_font(&font(MONO));
            let width = system.advance(id, px(FONT_SIZE), 'm').map(|s| f32::from(s.width)).unwrap_or(7.5);
            self.metrics = Some((width, LINE_HEIGHT));
        }
        let focused = self.focus.is_focused(window);
        let bounds = self.bounds.clone();
        let shell = div()
            .id("terminal")
            .key_context("DashboardTerminal")
            .track_focus(&self.focus)
            .on_key_down(cx.listener(Self::key_down))
            .on_scroll(cx.listener(Self::wheel))
            .on_mouse_down(MouseButton::Left, cx.listener(|this, _, window, cx| {
                window.focus(&this.focus, cx);
            }))
            .relative()
            .w_full()
            .h(px(self.height))
            .rounded(px(8.0))
            .overflow_hidden()
            .bg(rgb(colors.background))
            .text_color(rgb(colors.foreground))
            .child(canvas(move |b, _, _| bounds.set(Some(b)), |_, _, _, _| {}).absolute().size_full());
        if let Phase::Stopped(why) = &self.session.phase {
            return shell
                .p(px(PAD * 2.0))
                .text_size(crate::ui::tpx(12.0))
                .text_color(rgb(p.muted))
                .child(SharedString::from(why.clone()))
                .into_any_element();
        }
        let mut grid = div().absolute().top(px(PAD)).left(px(PAD)).right(px(PAD)).bottom(px(PAD)).flex().flex_col().overflow_hidden();
        for line in self.lines(focused) {
            let text = StyledText::new(SharedString::from(line.text));
            let text = if line.runs.is_empty() { text } else { text.with_runs(line.runs) };
            grid = grid.child(
                div().h(px(LINE_HEIGHT)).flex_none().w_full().overflow_hidden().whitespace_nowrap().font_family(MONO).text_size(crate::ui::tpx(FONT_SIZE)).child(text),
            );
        }
        let mut shell = shell.child(grid);
        if let Phase::Exited(status) = &self.session.phase {
            let text = match status {
                Some(0) => "The process ended.".to_string(),
                Some(code) => format!("The process ended with status {code}."),
                None => "The process was stopped.".to_string(),
            };
            shell = shell.child(
                div()
                    .absolute()
                    .bottom(px(4.0))
                    .right(px(8.0))
                    .px(px(6.0))
                    .py(px(2.0))
                    .rounded(px(5.0))
                    .bg(rgb(p.chip_bg))
                    .text_size(crate::ui::tpx(11.0))
                    .text_color(rgb(p.chip_text))
                    .child(SharedString::from(text)),
            );
        }
        shell.into_any_element()
    }
}
