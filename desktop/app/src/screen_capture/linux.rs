//! Linux. On X11 the root window is read with `GetImage`: a display is a monitor's rectangle (RandR), and a window is its rectangle
//! cut out of the screen, so a window on top of it shows too. On Wayland no program can read the screen or pick another's window, so
//! a display is taken through the desktop portal's Screenshot interface, not interactive, and the file it returns is read and then
//! deleted. The portal may ask the person at the computer the first time. Both parts are pure Rust, with no system library.

use image::RgbaImage;
use ironpet_shell_core::device_tools::screen::{linux_support, DisplayInfo, ScreenPermission, ScreenSource, Support, WindowInfo};
use ironpet_shell_core::permissions::Kind;
use x11rb::connection::Connection;
use x11rb::protocol::randr::ConnectionExt as _;
use x11rb::protocol::xproto::{AtomEnum, ConnectionExt as _, ImageFormat, Window};
use x11rb::rust_connection::RustConnection;

pub struct LinuxScreen {
    wayland: bool,
    /// Whether a portal with the Screenshot interface answered when the app started. Only read on Wayland.
    portal: bool,
}

impl LinuxScreen {
    pub fn new() -> Self {
        let wayland = Kind::current() == Kind::LinuxWayland;
        Self { wayland, portal: wayland && wayland_portal::answers() }
    }
}

impl ScreenSource for LinuxScreen {
    fn support(&self) -> Support {
        linux_support(self.wayland, self.portal)
    }

    fn permission(&self) -> ScreenPermission {
        ScreenPermission::Unknown
    }

    fn request(&self) {}

    fn displays(&self) -> Result<Vec<DisplayInfo>, String> {
        if self.wayland {
            // The portal gives the whole desktop as one picture.
            return Ok(vec![DisplayInfo { width: 0, height: 0 }]);
        }
        Ok(x11::monitors()?.iter().map(|m| DisplayInfo { width: u32::from(m.width), height: u32::from(m.height) }).collect())
    }

    fn windows(&self) -> Result<Vec<WindowInfo>, String> {
        if self.wayland {
            return Err("Wayland does not let ironpet pick a window.".into());
        }
        x11::windows()
    }

    fn capture_display(&self, index: usize) -> Result<RgbaImage, String> {
        if self.wayland {
            return wayland_portal::screenshot();
        }
        x11::capture_display(index)
    }

    fn capture_window(&self, window: &WindowInfo) -> Result<RgbaImage, String> {
        if self.wayland {
            return Err("Wayland does not let ironpet pick a window.".into());
        }
        x11::capture_window(window.id as Window)
    }
}

/// A rectangle of the screen.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Area {
    pub x: i16,
    pub y: i16,
    pub width: u16,
    pub height: u16,
}

/// `area` cut to the screen `0, 0, width, height`. None when nothing of it is on the screen.
pub fn clip(area: Area, width: u16, height: u16) -> Option<Area> {
    let (left, top) = (i32::from(area.x).max(0), i32::from(area.y).max(0));
    let right = (i32::from(area.x) + i32::from(area.width)).min(i32::from(width));
    let bottom = (i32::from(area.y) + i32::from(area.height)).min(i32::from(height));
    (right > left && bottom > top).then(|| Area { x: left as i16, y: top as i16, width: (right - left) as u16, height: (bottom - top) as u16 })
}

mod x11 {
    use super::*;

    fn connect() -> Result<(RustConnection, usize), String> {
        RustConnection::connect(None).map_err(|e| format!("no X11 display answered: {e}"))
    }

    /// The monitors, the primary one first. A server without RandR gives the whole screen as one display.
    pub fn monitors() -> Result<Vec<Area>, String> {
        let (conn, number) = connect()?;
        let screen = &conn.setup().roots[number];
        let found = conn.randr_get_monitors(screen.root, true).ok().and_then(|cookie| cookie.reply().ok());
        let mut monitors: Vec<(bool, Area)> = found
            .map(|reply| reply.monitors.iter().map(|m| (m.primary, Area { x: m.x, y: m.y, width: m.width, height: m.height })).collect())
            .unwrap_or_default();
        if monitors.is_empty() {
            monitors.push((true, Area { x: 0, y: 0, width: screen.width_in_pixels, height: screen.height_in_pixels }));
        }
        monitors.sort_by_key(|(primary, _)| !*primary);
        Ok(monitors.into_iter().map(|(_, area)| area).collect())
    }

    fn atom(conn: &RustConnection, name: &str) -> Result<u32, String> {
        Ok(conn.intern_atom(false, name.as_bytes()).map_err(|e| e.to_string())?.reply().map_err(|e| e.to_string())?.atom)
    }

    /// The pixels of `area` of the root window.
    fn grab(conn: &RustConnection, number: usize, area: Area) -> Result<RgbaImage, String> {
        let setup = conn.setup();
        let screen = &setup.roots[number];
        let reply = conn
            .get_image(ImageFormat::Z_PIXMAP, screen.root, area.x, area.y, area.width, area.height, !0)
            .map_err(|e| e.to_string())?
            .reply()
            .map_err(|e| format!("X11 did not give the picture: {e}"))?;
        let format = setup.pixmap_formats.iter().find(|f| f.depth == reply.depth).ok_or("X11 gave a picture in a format ironpet cannot read")?;
        if format.bits_per_pixel != 32 || setup.image_byte_order != x11rb::protocol::xproto::ImageOrder::LSB_FIRST {
            return Err(format!("X11 gave a picture of {} bits a pixel, which ironpet cannot read", format.bits_per_pixel));
        }
        super::super::bgra_to_rgba(&reply.data, usize::from(area.width), usize::from(area.height), usize::from(area.width) * 4)
    }

    pub fn capture_display(index: usize) -> Result<RgbaImage, String> {
        let area = *monitors()?.get(index).ok_or("that display is gone")?;
        let (conn, number) = connect()?;
        grab(&conn, number, area)
    }

    fn text_property(conn: &RustConnection, window: Window, property: u32, kind: u32) -> Option<Vec<u8>> {
        let reply = conn.get_property(false, window, property, kind, 0, 1024).ok()?.reply().ok()?;
        (!reply.value.is_empty()).then_some(reply.value)
    }

    /// The windows with a title, the frontmost first (`_NET_CLIENT_LIST_STACKING` lists them bottom to top). A window manager that
    /// does not keep that list gives no windows.
    pub fn windows() -> Result<Vec<WindowInfo>, String> {
        let (conn, number) = connect()?;
        let root = conn.setup().roots[number].root;
        let stacking = atom(&conn, "_NET_CLIENT_LIST_STACKING")?;
        let list = conn
            .get_property(false, root, stacking, AtomEnum::WINDOW, 0, 4096)
            .map_err(|e| e.to_string())?
            .reply()
            .map_err(|e| e.to_string())?;
        let ids: Vec<Window> = list.value32().map(|v| v.collect()).unwrap_or_default();
        let (name, utf8, hidden_state, state) =
            (atom(&conn, "_NET_WM_NAME")?, atom(&conn, "UTF8_STRING")?, atom(&conn, "_NET_WM_STATE_HIDDEN")?, atom(&conn, "_NET_WM_STATE")?);
        let mut out = Vec::new();
        for id in ids.into_iter().rev() {
            let hidden = conn
                .get_property(false, id, state, AtomEnum::ATOM, 0, 64)
                .ok()
                .and_then(|c| c.reply().ok())
                .and_then(|r| r.value32().map(|mut v| v.any(|a| a == hidden_state)))
                .unwrap_or(false);
            if hidden {
                continue;
            }
            let title = text_property(&conn, id, name, utf8).or_else(|| text_property(&conn, id, AtomEnum::WM_NAME.into(), AtomEnum::STRING.into()));
            let Some(title) = title.map(|t| String::from_utf8_lossy(&t).into_owned()).filter(|t| !t.trim().is_empty()) else { continue };
            // WM_CLASS is "instance\0class\0". The class is the app's name.
            let class = text_property(&conn, id, AtomEnum::WM_CLASS.into(), AtomEnum::STRING.into())
                .map(|c| String::from_utf8_lossy(&c).split('\0').filter(|p| !p.is_empty()).last().unwrap_or("").to_string())
                .filter(|c| !c.is_empty())
                .unwrap_or_else(|| "unknown".into());
            out.push(WindowInfo { app: class, title, id: u64::from(id) });
        }
        Ok(out)
    }

    /// The screen's pixels where the window is. Windows on top of it show too.
    pub fn capture_window(id: Window) -> Result<RgbaImage, String> {
        let (conn, number) = connect()?;
        let screen = &conn.setup().roots[number];
        let geometry = conn.get_geometry(id).map_err(|e| e.to_string())?.reply().map_err(|_| "the window is gone".to_string())?;
        let origin = conn
            .translate_coordinates(id, screen.root, 0, 0)
            .map_err(|e| e.to_string())?
            .reply()
            .map_err(|_| "the window is gone".to_string())?;
        let area = Area { x: origin.dst_x, y: origin.dst_y, width: geometry.width, height: geometry.height };
        let area = clip(area, screen.width_in_pixels, screen.height_in_pixels).ok_or("the window is outside the screen")?;
        grab(&conn, number, area)
    }
}

mod wayland_portal {
    use super::*;

    /// Whether the desktop portal answers with its Screenshot interface. Asked once, with a few seconds to answer.
    pub fn answers() -> bool {
        let (tx, rx) = std::sync::mpsc::channel();
        let spawned = std::thread::Builder::new().name("ironpet-portal-probe".into()).spawn(move || {
            let found = tokio::runtime::Builder::new_current_thread().build().is_ok_and(|runtime| {
                runtime.block_on(async { ashpd::desktop::screenshot::ScreenshotProxy::new().await.is_ok() })
            });
            let _ = tx.send(found);
        });
        spawned.is_ok() && rx.recv_timeout(std::time::Duration::from_secs(5)).unwrap_or(false)
    }

    /// The whole desktop, through the portal. The file it writes is read and deleted.
    pub fn screenshot() -> Result<RgbaImage, String> {
        let runtime = tokio::runtime::Builder::new_current_thread().build().map_err(|e| e.to_string())?;
        let uri = runtime.block_on(async {
            let request = ashpd::desktop::screenshot::Screenshot::request().interactive(false).modal(false).send().await.map_err(|e| e.to_string())?;
            let shot = request.response().map_err(|e| format!("the desktop portal did not give a picture: {e}"))?;
            Ok::<String, String>(shot.uri().as_str().to_string())
        })?;
        let path = file_path(&uri).ok_or("the desktop portal gave a picture that is not a file")?;
        let decoded = image::ImageReader::open(&path).and_then(|r| r.with_guessed_format()).map_err(|e| e.to_string()).and_then(|r| r.decode().map_err(|e| e.to_string()));
        // The portal's file holds the whole screen: it goes whether or not it could be read.
        let _ = std::fs::remove_file(&path);
        Ok(decoded?.to_rgba8())
    }

    /// The path of a `file://` address, with its percent escapes decoded.
    pub fn file_path(uri: &str) -> Option<std::path::PathBuf> {
        let rest = uri.strip_prefix("file://")?;
        let rest = rest.strip_prefix("localhost").unwrap_or(rest);
        let bytes = rest.as_bytes();
        let mut out = Vec::with_capacity(bytes.len());
        let mut i = 0;
        while i < bytes.len() {
            if bytes[i] == b'%' && i + 3 <= bytes.len() {
                let hex = std::str::from_utf8(&bytes[i + 1..i + 3]).ok()?;
                out.push(u8::from_str_radix(hex, 16).ok()?);
                i += 3;
            } else {
                out.push(bytes[i]);
                i += 1;
            }
        }
        let path = std::path::PathBuf::from(String::from_utf8(out).ok()?);
        path.is_absolute().then_some(path)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_area_is_cut_to_the_screen() {
        let screen = (1920, 1080);
        assert_eq!(clip(Area { x: 100, y: 50, width: 800, height: 600 }, screen.0, screen.1), Some(Area { x: 100, y: 50, width: 800, height: 600 }));
        assert_eq!(clip(Area { x: -40, y: -10, width: 200, height: 100 }, screen.0, screen.1), Some(Area { x: 0, y: 0, width: 160, height: 90 }));
        assert_eq!(clip(Area { x: 1800, y: 1000, width: 400, height: 400 }, screen.0, screen.1), Some(Area { x: 1800, y: 1000, width: 120, height: 80 }));
        assert_eq!(clip(Area { x: 2000, y: 0, width: 100, height: 100 }, screen.0, screen.1), None);
        assert_eq!(clip(Area { x: -500, y: 0, width: 100, height: 100 }, screen.0, screen.1), None);
    }

    #[test]
    fn the_portals_file_address_becomes_a_path_with_its_escapes_decoded() {
        let path = wayland_portal::file_path;
        assert_eq!(path("file:///tmp/Screenshot%20from%202026.png"), Some("/tmp/Screenshot from 2026.png".into()));
        assert_eq!(path("file:///run/user/1000/doc/a.png"), Some("/run/user/1000/doc/a.png".into()));
        assert_eq!(path("https://example.com/a.png"), None);
        assert_eq!(path("file://relative.png"), None);
        assert_eq!(path("file:///tmp/%zz.png"), None);
    }
}
