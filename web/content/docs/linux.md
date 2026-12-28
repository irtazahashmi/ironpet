---
title: Linux app
description: The ironpet desktop shell on Linux, with a tray icon and global shortcuts on X11 and Wayland.
section: Features
order: 14.6
---

The Linux app is the same desktop shell as the [Windows app](/docs/windows/), built for Linux. It does not run the agent itself. It talks to the ironpet host.

Nobody has run the Linux app on a real desktop yet. KDE, GNOME with the AppIndicator extension, and X11 and Wayland sessions are all untested. The app builds and its tests pass on a Linux server in CI, and that is all that has been checked.

## Permissions

Settings > Permissions says that Linux asks ironpet for no permissions. On Wayland it adds that dictated text cannot be pasted into other apps and stays on the clipboard.

The same page has the switch **Commands and files**, which lets the agents of a server on another computer run commands (in `sh`) and read and change files on this computer. It is off until you turn it on for that server. The [Windows app page](/docs/windows/) says what it allows and where the log is. On Linux the log is `device-tools-log.jsonl` in `~/.config/ironpet`.

The switch **Notifications** lets the agents of a server on another computer show a system notification on this computer. It is off until you turn it on for that server, and it is separate from **Commands and files**. The notification goes over D-Bus to the notification service of your desktop (GNOME Shell, KDE Plasma, dunst and others), so ironpet asks no permission for it. Each notification ends with "From an agent on" and the server's name and pin, and its title is cut to 100 characters and its text to 1,000. If the notification service reads markup in the text, ironpet escapes it, so a link or tag from an agent shows as plain characters. When no notification service answers on the session bus, nothing is shown and the agent gets an error with the D-Bus message. The [Windows app page](/docs/windows/) has the rest.

The switch **Screen** lets the agents of a server on another computer take a picture of this computer's screen with the tool `screen_capture`. It is off until you turn it on for that server. With it on, any agent of that server sees whatever is on the screen at any time, with no approval, including passwords and messages, and ironpet blurs and filters nothing. The picture is a JPEG with the longest side at most 1,920 pixels and at most 675,000 bytes. The [Windows app page](/docs/windows/) has the rest.

- **X11.** ironpet reads the screen with the X server's `GetImage`. A display is one monitor (RandR), and a window is picked by the app's class name and a part of its title, with the windows taken from the window manager's `_NET_CLIENT_LIST_STACKING`. The picture of a window is the screen cut to the window's frame, so a window on top of it shows too.
- **Wayland.** No program can read the screen or pick another program's window here, so ironpet asks the desktop portal's Screenshot interface (`org.freedesktop.portal.Screenshot`), not interactive. The first time, the portal may ask the person at this computer. It gives the whole desktop as one picture, so there is one display, and `app` and `window` answer an error that Wayland does not let ironpet pick a window. ironpet reads the file the portal writes and deletes it.
- **No portal.** On Wayland with no portal that answers, the tool is not listed, and the Screen block in Settings, Permissions says so. Install `xdg-desktop-portal` and the portal of your desktop, then restart ironpet.

The switch **Connections on this computer** lets the agents of a server on another computer use the local-command MCP servers you added under Settings, Connections, On this computer. It is off until you turn it on for that server, and it is separate from the other two. With it on, the app starts each enabled server as your user in its own process group, and the agents call its tools with any arguments and no approval. Turning the switch off, unpairing and quitting stop the group with everything it started. A program that starts a new session (`setsid`) leaves the group. The program is found on the `PATH` of your login shell (`$SHELL -lc`), read once, since an app started from the desktop has a short one. The [Windows app page](/docs/windows/) has the rest.
The switch **Desktop control**, which lets the agents of a server read and operate the apps on this computer, is not available on Linux yet. Settings, Permissions says so and shows no switch, and the server lists no desktop tool for this computer. The [Windows app page](/docs/windows/) describes it.

## Tray

The app shows a tray icon through StatusNotifierItem, the protocol that AppIndicator also uses. The icon is a blue circle. Its menu has the same entries as on Windows:

- Chat
- Tasks
- Automations
- Hide pet, or Show pet when the pet window is closed
- Quit

The tray needs a session D-Bus and a desktop that shows StatusNotifierItem icons.

- KDE Plasma shows them without any setup.
- Plain GNOME does not. Install the AppIndicator extension (AppIndicator and KStatusNotifierItem Support) and enable it, then start the app again.
- Without a StatusNotifierItem host or a session bus, the app keeps running without a tray icon. It prints one line to stderr that says why. Open the chat from the pet window instead.

## Global shortcuts

The five shortcuts of Settings > Keyboard shortcuts (Open chat, which is Ctrl+Alt+Space by default, Voice note, Dictation, Spoken message and Start or stop a meeting) work from any app. You change a shortcut, turn it off, reset it to its default, or reset all five at once on that page, and the app refuses a combination another shortcut already uses. How they register depends on the session type, which the app reads from `XDG_SESSION_TYPE` (`WAYLAND_DISPLAY` and `DISPLAY` when that is unset).

| Session | How the shortcuts register |
|---|---|
| X11 | The app grabs each key combination on the X server. Another app that already holds a combination keeps it, and the line in the terminal log names the one that failed. |
| Wayland | The app asks the XDG GlobalShortcuts portal (`org.freedesktop.portal.GlobalShortcuts`). It sends the combination from Settings as the preferred trigger. |
| Neither | No shortcut registers. |

On Wayland the desktop owns the binding. It may show a dialog the first time, and the person may pick another key than the one in Settings. Settings shows the trigger the desktop actually bound. Wayland does not let a program grab keys itself, and a grab through XWayland would only see keys while an XWayland window has the focus, so the app never uses it there.

Where the portal is missing, or the desktop refuses the bind, Settings > Keyboard shortcuts says "This shortcut is not available on this desktop" under each shortcut. The rest of the app works, and you open the chat from the pet.

Dictation types into other apps with `xdotool` on X11. On Wayland the text stays on the clipboard, because no program can type into another there.
