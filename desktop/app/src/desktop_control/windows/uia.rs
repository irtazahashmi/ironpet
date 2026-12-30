//! UI Automation blocks for the voice agent: the context menu of an element and the front window's menu bar. They run on the UI
//! Automation worker thread, as every `Uia` call does.

use std::time::Duration;

use ironpet_shell_core::device_tools::desktop::{Budget, Cancel, MenuBarEntry, Node, OpenedMenu, Point, Rect, SourceError};
use windows::core::Interface;
use windows::Win32::System::Variant::VARIANT;
use windows::Win32::UI::Accessibility::*;
use windows_sys::Win32::Foundation::{HWND, POINT};
use windows_sys::Win32::System::Threading::GetCurrentProcessId;
use windows_sys::Win32::UI::WindowsAndMessaging::{GetAncestor, WindowFromPoint, GA_ROOT};

use super::input;
use super::{blocked, failure, Uia};

/// One item of the front window's menu bar, kept until the next list.
pub(super) struct MenuItemRef {
    element: IUIAutomationElement,
    hwnd: isize,
    app: String,
    name: String,
    pid: u32,
}

impl Uia {
    /// Whether the element with the keyboard focus is a password field, whose keys and text the agent never sends.
    pub(super) fn focused_secure(&self) -> bool {
        // SAFETY: a documented call on the automation object of this thread.
        unsafe { self.automation.GetFocusedElement().ok().and_then(|e| e.CurrentIsPassword().ok()).is_some_and(|b| b.as_bool()) }
    }

    /// The element at a point of the screen with its process, or None when nothing is there.
    pub(super) fn element_at(&mut self, point: Point) -> Result<Option<(u32, Node)>, SourceError> {
        let at = POINT { x: point.x.round() as i32, y: point.y.round() as i32 };
        // SAFETY: documented calls with a point.
        let element = match unsafe { self.automation.ElementFromPoint(windows::Win32::Foundation::POINT { x: at.x, y: at.y }) } {
            Ok(element) => element,
            Err(_) => return Ok(None),
        };
        // SAFETY: a live element.
        let pid = unsafe { element.CurrentProcessId() }.map_err(failure)? as u32;
        if pid == unsafe { GetCurrentProcessId() } {
            return Err(SourceError::OwnWindow);
        }
        if blocked(pid) {
            return Err(SourceError::Elevated);
        }
        // SAFETY: documented calls on the window under the point.
        let top = unsafe {
            let hwnd = WindowFromPoint(at);
            if hwnd.is_null() { hwnd } else { GetAncestor(hwnd, GA_ROOT) }
        };
        // SAFETY: a live element and the cache request of this thread.
        let cached = unsafe { element.BuildUpdatedCache(&self.cache) }.map_err(failure)?;
        let budget = Budget::new(1, Duration::from_secs(1));
        Ok(Some((pid, self.read(&cached, top as isize, 1, &budget))))
    }

    /// The items of the menu bar of the window `hwnd`, which belongs to the process `pid`. Windows has no menu bar of a system: an app
    /// that draws its own (a browser) has none to list, and the list is then empty.
    pub(super) fn list_menu_bar(&mut self, hwnd: HWND, app: String, pid: u32) -> Result<Vec<MenuBarEntry>, SourceError> {
        self.menu_items.clear();
        let window = self.window_element(hwnd)?;
        // SAFETY: a documented call that builds a condition on the control type.
        let condition = unsafe { self.automation.CreatePropertyCondition(UIA_ControlTypePropertyId, &VARIANT::from(UIA_MenuBarControlTypeId.0)) }.map_err(failure)?;
        // SAFETY: a live element and a condition and cache request of this thread.
        let Ok(bar) = (unsafe { window.FindFirstBuildCache(TreeScope_Descendants, &condition, &self.cache) }) else { return Ok(Vec::new()) };
        // SAFETY: a live element and a condition and cache request of this thread.
        let kids = unsafe { bar.FindAllBuildCache(TreeScope_Children, &self.every, &self.cache) }.map_err(failure)?;
        let count = unsafe { kids.Length() }.unwrap_or(0);
        for i in 0..count {
            // SAFETY: an index below the length the collection gave.
            let Ok(kid) = (unsafe { kids.GetElement(i) }) else { continue };
            // SAFETY: the element was fetched with the cache request that holds the name.
            let name = unsafe { kid.CachedName() }.ok().map(|n| n.to_string()).filter(|n| !n.trim().is_empty());
            if let Some(name) = name {
                self.menu_items.push(MenuItemRef { element: kid, hwnd: hwnd as isize, app: app.clone(), name, pid });
            }
        }
        Ok(self.menu_items.iter().map(|i| MenuBarEntry { pid: i.pid, app: i.app.clone(), name: i.name.clone(), status_item: false }).collect())
    }

    /// Opens the item `index` of the last list and reads the menu it shows, `depth` levels down.
    pub(super) fn open_menu_item(&mut self, index: usize, depth: usize, budget: &Budget, cancel: &Cancel) -> Result<OpenedMenu, SourceError> {
        let (element, hwnd, app, name, pid) = {
            let item = self.menu_items.get(index).ok_or_else(|| SourceError::failed("Take a new list of the menu bar first."))?;
            (item.element.clone(), item.hwnd, item.app.clone(), item.name.clone(), item.pid)
        };
        cancel.check()?;
        // SAFETY: a live element and patterns asked for by their own ids. A menu that opens already answers with an error here.
        unsafe {
            if let Ok(p) = element.GetCurrentPatternAs::<IUIAutomationExpandCollapsePattern>(UIA_ExpandCollapsePatternId) {
                let _ = p.Expand();
            } else if let Ok(p) = element.GetCurrentPatternAs::<IUIAutomationInvokePattern>(UIA_InvokePatternId) {
                let _ = p.Invoke();
            }
        }
        // SAFETY: documented calls that build conditions.
        let menu_type = unsafe { self.automation.CreatePropertyCondition(UIA_ControlTypePropertyId, &VARIANT::from(UIA_MenuControlTypeId.0)) }.map_err(failure)?;
        let mut menu = None;
        for _ in 0..5 {
            std::thread::sleep(Duration::from_millis(100));
            // SAFETY: a live element and a condition and cache request of this thread.
            menu = unsafe { element.FindFirstBuildCache(TreeScope_Children, &menu_type, &self.cache) }.ok();
            if menu.is_none() {
                // A classic menu is a window of its own, a child of the desktop that belongs to the same process.
                // SAFETY: documented calls on the desktop element.
                menu = unsafe {
                    let same_process = self.automation.CreatePropertyCondition(UIA_ProcessIdPropertyId, &VARIANT::from(pid as i32)).ok();
                    let both = same_process.and_then(|p| self.automation.CreateAndCondition(&menu_type, &p).ok());
                    both.and_then(|c| self.automation.GetRootElement().ok().and_then(|root| root.FindFirstBuildCache(TreeScope_Children, &c, &self.cache).ok()))
                };
            }
            if menu.is_some() {
                break;
            }
        }
        let menu = menu.ok_or_else(|| SourceError::failed("The item opened no menu."))?;
        // SAFETY: the element was fetched with the cache request that holds the rectangle.
        let frame = unsafe { menu.CachedBoundingRectangle() }.ok().map(|r| Rect::new(f64::from(r.left), f64::from(r.top), f64::from(r.right - r.left), f64::from(r.bottom - r.top)));
        let tree = self.read(&menu, hwnd, depth.max(1), budget);
        self.open_menu = Some(menu);
        Ok(OpenedMenu { app, pid, name, frame, tree })
    }

    /// Closes the menu `open_menu_item` opened with Esc, once for each open level, and stops when it is gone.
    pub(super) fn close_open_menu(&mut self, cancel: &Cancel) {
        let Some(menu) = self.open_menu.take() else { return };
        for _ in 0..4 {
            // SAFETY: a live element, which answers an error once the menu is gone.
            if cancel.is_set() || unsafe { menu.CurrentProcessId() }.is_err() || unsafe { menu.CurrentIsOffscreen() }.is_ok_and(|b| b.as_bool()) {
                return;
            }
            super::input::press_escape();
            std::thread::sleep(Duration::from_millis(80));
        }
    }

    /// Opens the context menu of the element: `ShowContextMenu` where the element has it, else a right click at its center.
    pub(super) fn show_menu(&self, handle: u64, cancel: &Cancel) -> Result<String, SourceError> {
        cancel.check()?;
        let (element, _) = self.element(handle)?;
        // SAFETY: a live element. An element that cannot show its own menu answers an error, and the right click follows.
        let shown = unsafe { element.cast::<IUIAutomationElement3>().and_then(|e| e.ShowContextMenu()) };
        if shown.is_ok() {
            return Ok("ShowContextMenu".into());
        }
        // SAFETY: a live element.
        let rect = unsafe { element.CurrentBoundingRectangle() }.map_err(failure)?;
        if rect.right <= rect.left || rect.bottom <= rect.top {
            return Err(SourceError::failed("This element has no size on the screen, so there is nowhere to right-click."));
        }
        let center = Point { x: f64::from(rect.left + rect.right) / 2.0, y: f64::from(rect.top + rect.bottom) / 2.0 };
        input::right_click_at(center, cancel)
    }
}
