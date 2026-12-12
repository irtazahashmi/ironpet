//! `ironpet --render-previews <dir>`: draws the pet, chat and tray menu views from sample data and writes PNGs, with no host, no
//! display and no window shown. GPUI renders each window's last frame to an image. For the PR's screenshots only.

use std::path::PathBuf;
use std::sync::mpsc::channel;
use std::sync::Arc;
use std::time::Duration;

use gpui::{
    div, prelude::*, px, rgb, size, App, Bounds, Context, Render, Window,
    WindowBackgroundAppearance, WindowBounds, WindowKind, WindowOptions,
};
use image::{Rgba, RgbaImage};
use ironpet_shell_core::client::Client;
use ironpet_shell_core::menu::{tray_menu, MenuEntry};
use ironpet_shell_core::models::{ChatItem, ChatSnapshot, Pet};

use crate::backend::{Sheet, Update};
use crate::chat_view::ChatView;
use crate::pet_view::{PetView, PET_HEIGHT, PET_WIDTH};
use crate::state::AppState;

/// A made-up sprite sheet in the atlas layout: one round ghost per cell that bobs and blinks with the frame number.
fn sample_sheet() -> Sheet {
    let mut sheet = RgbaImage::new(1536, 2704);
    for row in 0..13u32 {
        for col in 0..8u32 {
            let (ox, oy) = (col * 192, row * 208);
            let bob = ((col as f32 * 0.9).sin() * 5.0) as i32;
            let (cx, cy) = (96i32, 112 + bob);
            for y in 0..208i32 {
                for x in 0..192i32 {
                    let (dx, dy) = (x - cx, y - cy);
                    let body =
                        dx * dx + dy * dy <= 64 * 64 && !(dy > 40 && (dx / 16) % 2 == 0 && dy > 52);
                    let eye = |ex: i32| {
                        (x - ex).pow(2) + (y - (cy - 10)).pow(2)
                            <= if col % 4 == 3 { 3 } else { 49 }
                    };
                    let pixel = if eye(cx - 24) || eye(cx + 24) {
                        Rgba([0x20, 0x1c, 0x3a, 0xff])
                    } else if body {
                        Rgba([0x8b, 0x7c, 0xf0, 0xff])
                    } else {
                        Rgba([0, 0, 0, 0])
                    };
                    sheet.put_pixel(ox + x as u32, oy + y as u32, pixel);
                }
            }
        }
    }
    Sheet::from_rgba(&sheet).expect("sample sheet has the atlas layout")
}

fn item(id: &str, kind: &str, order: i64, text: &str) -> ChatItem {
    ChatItem {
        id: id.into(),
        kind: kind.into(),
        order: Some(order),
        text: Some(text.into()),
    }
}

/// Reads the pet and its sprite sheet from a host through the same client calls the app uses, so the preview shows what a host serves.
fn sheet_from_host(base_url: &str, token: &str) -> Result<(Pet, Arc<Sheet>), String> {
    let client = Client::new(base_url, Some(token.to_string()));
    let pet = client.pet().map_err(|e| e.to_string())?;
    let id = pet
        .sprite
        .clone()
        .ok_or("the host's pet has no sprite sheet")?;
    let asset = client
        .asset_manifest()
        .map_err(|e| e.to_string())?
        .into_iter()
        .find(|a| a.id == id)
        .ok_or("the manifest has no sprite sheet")?;
    let bytes = client
        .download_asset(&asset.sha256)
        .map_err(|e| e.to_string())?;
    Ok((pet, Arc::new(Sheet::decode(&bytes)?)))
}

fn sample_state(cx: &mut App, host: Option<(Pet, Arc<Sheet>)>) -> gpui::Entity<AppState> {
    let (commands, _unused) = channel();
    cx.new(|cx| {
        let mut state = AppState::new(commands);
        let (pet, sheet) = host.unwrap_or_else(|| {
            (
                Pet { name: "Ghost".into(), mood: "idle".into(), badge: 0, tricks: vec![], sprite: Some("pet.sprite".into()) },
                Arc::new(sample_sheet()),
            )
        });
        state.apply(Update::Pet { pet, sheet: Some(sheet) }, cx);
        state.apply(
            Update::Chat(ChatSnapshot {
                title: "Chat".into(),
                state: "running".into(),
                running: true,
                activity: Some("Reading the failing test".into()),
                notice: None,
                items: vec![
                    item("1", "user", 1, "Why does the pairing test fail on Windows?"),
                    item("2", "assistant", 2, "The test starts the host on port 47322, and the Windows runner already uses that port for another job. I will pick a free port in the test instead."),
                    item("3", "user", 3, "Do that and rerun it."),
                    item("4", "assistant", 4, "Changing the test to bind port 0 and read the port back"),
                ],
                epoch: Some("e1".into()),
                seq: Some(4),
                delta: false,
                reset: false,
            }),
            cx,
        );
        state
    })
}

/// The tray menu model drawn as a list. The operating system draws the real menu, so this shows what the model offers.
struct MenuPreview {
    pet_visible: bool,
}

impl Render for MenuPreview {
    fn render(&mut self, _window: &mut Window, _cx: &mut Context<Self>) -> impl IntoElement {
        let mut list = div()
            .size_full()
            .flex()
            .flex_col()
            .bg(rgb(0xf3f3f3))
            .text_color(rgb(0x1b1b1b))
            .text_sm()
            .py_1();
        for entry in tray_menu(self.pet_visible) {
            list = match entry {
                MenuEntry::Item { label, .. } => list.child(div().px_4().py_1p5().child(label)),
                MenuEntry::Separator => list.child(div().my_1().h(px(1.0)).bg(rgb(0xd0d0d0))),
            };
        }
        list
    }
}

fn options(width: f32, height: f32, popup: bool) -> WindowOptions {
    WindowOptions {
        window_bounds: Some(WindowBounds::Windowed(Bounds::new(
            gpui::point(px(100.0), px(100.0)),
            size(px(width), px(height)),
        ))),
        titlebar: None,
        focus: false,
        kind: if popup {
            WindowKind::PopUp
        } else {
            WindowKind::Normal
        },
        window_background: if popup {
            WindowBackgroundAppearance::Transparent
        } else {
            WindowBackgroundAppearance::Opaque
        },
        ..Default::default()
    }
}

/// `--host <url> --token <token>` takes the pet and its sheet from a host. Without them the preview uses a made-up sheet.
pub fn run(dir: PathBuf) {
    std::fs::create_dir_all(&dir).expect("cannot create the preview folder");
    let args: Vec<String> = std::env::args().collect();
    let value = |flag: &str| {
        args.iter()
            .position(|a| a == flag)
            .and_then(|i| args.get(i + 1).cloned())
    };
    let host = match (value("--host"), value("--token")) {
        (Some(url), Some(token)) => match sheet_from_host(&url, &token) {
            Ok(found) => Some(found),
            Err(e) => {
                eprintln!("ironpet: cannot read the pet from {url}: {e}");
                std::process::exit(1);
            }
        },
        _ => None,
    };
    gpui_platform::application().run(move |cx: &mut App| {
        let state = sample_state(cx, host);
        let pet = cx.open_window(options(PET_WIDTH, PET_HEIGHT, true), {
            let state = state.clone();
            move |_, cx| cx.new(|cx| PetView::new(state, |_, _| {}, cx))
        });
        let chat = cx.open_window(options(440.0, 600.0, false), {
            let state = state.clone();
            move |window, cx| cx.new(|cx| ChatView::new(state, window, cx))
        });
        let menu = cx.open_window(options(180.0, 118.0, false), |_, cx| {
            cx.new(|_| MenuPreview { pet_visible: true })
        });
        cx.spawn(async move |cx| {
            // Let each window draw its first frame.
            cx.background_executor()
                .timer(Duration::from_millis(600))
                .await;
            let (Ok(pet), Ok(chat), Ok(menu)) = (pet.await, chat.await, menu.await) else {
                eprintln!("ironpet: a preview window did not open");
                std::process::exit(1);
            };
            let shots: [(&str, gpui::Result<RgbaImage>); 3] = [
                (
                    "pet",
                    cx.update(|cx| pet.update(cx, |_, w, _| w.render_to_image()))
                        .and_then(|r| r),
                ),
                (
                    "chat",
                    cx.update(|cx| chat.update(cx, |_, w, _| w.render_to_image()))
                        .and_then(|r| r),
                ),
                (
                    "tray-menu",
                    cx.update(|cx| menu.update(cx, |_, w, _| w.render_to_image()))
                        .and_then(|r| r),
                ),
            ];
            for (name, shot) in shots {
                match shot {
                    Ok(image) => {
                        image
                            .save(dir.join(format!("{name}.png")))
                            .expect("cannot write the preview");
                        if name == "pet" {
                            // The pet window is transparent, so also save it over a flat desktop colour to be visible in a PR.
                            let mut flat = RgbaImage::from_pixel(
                                image.width(),
                                image.height(),
                                Rgba([0x3b, 0x4a, 0x5f, 0xff]),
                            );
                            image::imageops::overlay(&mut flat, &image, 0, 0);
                            flat.save(dir.join("pet-on-desktop.png"))
                                .expect("cannot write the preview");
                        }
                        println!("wrote {name}.png ({}x{})", image.width(), image.height());
                    }
                    Err(e) => {
                        eprintln!("ironpet: cannot render {name}: {e}");
                        std::process::exit(1);
                    }
                }
            }
            cx.update(|cx| cx.quit());
        })
        .detach();
    });
}
