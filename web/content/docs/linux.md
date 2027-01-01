---
title: Linux app
description: The ironpet desktop shell on Linux, with a tray icon and global shortcuts on X11 and Wayland.
section: Features
order: 14.6
---

The Linux app is the same desktop shell as the [Windows app](/docs/windows/), built for Linux. It does not run the agents itself. The package carries [the ironpet server](/docs/windows-host/), and the app starts it on first launch and talks to it. You can also pair the app with a server on another computer.

## What was tested

The x86_64 package (0.1.15) was installed with `apt-get install` in a fresh `ubuntu:24.04` amd64 container and started on a virtual X server (Xvfb) with no window manager, so no real desktop and no real CPU ran it (the container's x86_64 programs ran under QEMU user-mode emulation on an Arm Mac). There the first start showed "Where IronPet runs", **Run IronPet on this computer** started the server and paired the app, Chat, Inbox, Automations and Settings opened, one chat message reached the server, which found the Claude Code adapter for a stub `claude` and then offered a Node.js runtime (the container has no Node), and after the app was stopped and started again it opened with the saved pairing and no first-start screen. The container has no D-Bus session, so there was no tray icon and no notification, and the Secret Service was not tried. The runs on a real desktop used an arm64 build of the same package in a virtual machine with Ubuntu 24.04 and GNOME, once in an X11 (Xorg) session and once in a Wayland session. KDE and other desktops are untested.

In the virtual machine, in both the X11 and the Wayland session, the app started from the application menu (Activities search) with its name and icon, paired with a server on another computer, and chatted with it. After a restart of the app it opened with the saved pairing and did not ask for a link again. After a restart of the virtual machine this was run in the X11 session only. In both sessions the pairing token was in the Secret Service and not in `desktop-pairing.json`. The global shortcuts, dictation and the screen tool were not tried.

## Download and install

The package is for Ubuntu 24.04 or newer on an x86_64 computer with a CPU that has AVX2. Each release has two files on its GitHub Releases page: `IronPet-<version>-linux-amd64.deb` and `IronPet-<version>-linux-amd64.deb.sha256`. Download both into one folder, then check the file, install it and start the app:

```
sha256sum -c IronPet-<version>-linux-amd64.deb.sha256
sudo apt install ./IronPet-<version>-linux-amd64.deb
```

`sha256sum` prints `OK` when the file is complete. `apt` installs the libraries the app needs, including the Vulkan driver, and puts IronPet in the application menu. Open Activities, type IronPet and press Enter. The first start asks where IronPet runs. Choose **Run IronPet on this computer** and the app starts its own server and pairs with it, or choose **Connect to my server** to use one that the app finds on your network ([Choose where IronPet runs](/docs/windows/#choose-where-ironpet-runs) has the steps). No server starts before you choose.

The package is not signed with an apt key. Check it against the `.sha256` file from the same release page. Each release also has `IronPet-<version>-linux-amd64.deb.sig`, the signature the app checks before it updates itself (see Updates below).

**Your own server.** `IronPetHost` and `ironpet-front` are in `/usr/lib/ironpet`, and the chat adapters for Claude Code, Codex and Pi are in `/usr/lib/ironpet/acp`. The package does not install the agents (`claude`, `codex`, `pi`); chat starts the one you picked from your `PATH`. The app starts the server detached, with its log in `~/.ironpet/host.log`, and the server keeps running when you close the app. Choose **Quit and stop the server** in the tray menu to stop it. Your data is in `~/.ironpet`.

**Connect to a server on another computer.** The app can instead talk to an ironpet server on another computer. [Use a server on another computer](/docs/windows/#use-a-server-on-another-computer) explains how to make the pairing link and how to allow the app on the server. Paste the link in the Connect window. The app keeps the pairing, so later starts open without a link. The token is kept in the Secret Service of your desktop (GNOME Keyring), and `desktop-pairing.json` in `~/.config/IronPet` holds only a reference to it. If your session has no Secret Service, the app tells you so in Settings, Devices, Server.

**Uninstall.** `sudo apt remove ironpet` removes the app and the server. Stop the server first with **Quit and stop the server**, because it keeps running after the app closes. Your pairing and settings stay in `~/.config/IronPet` and your data in `~/.ironpet` until you delete those folders.

**Why a .deb.** Ubuntu 24.04 does not install `libfuse2`, which every AppImage needs, so an AppImage would not start on a clean desktop without an extra package. A `.deb` installed with `apt` pulls in the libraries it declares, and the Vulkan driver the app draws with has to come from the system either way. The package also puts the menu entry and the icon where the desktop looks for them.

## What does not work on Linux yet

- **Less than the Mac server does.** The server in the package runs your agents, chats, automations, memory, inbox and journal. It has on-device speech once you download the models (see [Voice](/docs/voice/#on-a-windows-or-linux-server)), and it does not read its own screen. The desktop app on Linux has no voice agent, but the server does run it for a desktop app on a Mac or Windows (see below). It does keep the screen history that desktop apps send it, when you turn on Screen capture in the server's Settings (off by default), and the journal, the weekly review and the writing style learning use that history. The server does not record meetings itself. The desktop app on the same or another computer records them, see [Meeting transcripts](/docs/meetings/#recording-on-windows-and-linux). Each feature page has a Systems line.
- **Notifications need a notification service.** The app shows its notifications (bubbles, approvals that wait for you, update notices) through the desktop's notification service on D-Bus. A click opens the matching window. Buttons such as Approve and Reject show when the service lists "actions"; without it the notification ends with "Answer in IronPet" and you answer in the app. The body is shown as plain text. When no service answers, the app writes one line per notification to the log, which is the terminal output of `ironpet`.
- **No reply drafts.** Fill this field is not available on Linux. Settings > General says "Reply drafts are not available on Linux." and the shortcut is not registered.
- **Only x86_64.** There is no arm64 package.
- **A CPU with AVX2.** The speech models need it. On an older CPU the app or the speech helper stops with an illegal instruction.
- **Global shortcuts on Wayland.** GNOME on Ubuntu 24.04 does not offer the GlobalShortcuts portal, so the six shortcuts are unavailable in a GNOME Wayland session. In an X11 session the app registers them on the X server and printed no error, but pressing them was not tried. See Global shortcuts below.

## The voice agent with a server on Linux

A server on Linux runs the voice agent for the desktop app on a Mac or on Windows, on another computer. The server needs no screen, no display server and nobody signed in, because it never touches its own computer. The desktop app listens on its own computer, and every action goes through that app's tools, as with a server on Windows. The avatar, the card, the marker, the ink of the `draw` tool, the task chip, pause and stop work the same.

- The agent's model is an Anthropic or OpenAI key set on the server. The ChatGPT plan (Codex) is not offered on a Linux server.
- The server reads your recording with its own speech models (Settings, Models, on the server) or with a voice key. With neither, the request ends with a card that says "On-device voice is not set up. Download the models in Settings, Models." and nothing runs.
- Turn it on in the desktop app, in Settings, Desktop agent, with **Use the voice agent on this computer** for that server, and give the app Desktop control. The desktop app on Linux itself has no voice agent yet. See [The desktop agent](/docs/desktop/#the-voice-agent-with-a-server-on-another-mac).

## Updates

The app updates itself when it is the installed package (`/usr/bin/ironpet`) and `pkexec` is on the computer. At start, once a day after that, and when you choose **Check for Updates…** in the tray menu, it asks GitHub for the newest published releases and takes the highest one that is newer than the running version and has `IronPet-<version>-linux-amd64.deb` with its `.deb.sig` signature. It downloads the package in the background to `~/.config/IronPet/updates`, checks the signature against the key built into the app, and checks that the version inside the package is the version of the release. Settings, General, Updates then shows "IronPet <version> is ready" and the button **Restart to update**.

The button runs `pkexec /usr/lib/ironpet/install-update`, a root-owned script of the package. It copies the downloaded file to a folder only root can write, checks that the copy is the file the app verified, and installs the copy with `apt-get install -y`. If the file changed after its check, nothing is installed and Settings says so. The system asks for your password the way it does for any administrative action. When the install is done the app stops the server on this computer, starts the new version and quits. The new version keeps your pairing, your settings and your data.

- **While you record or an agent works.** A restart waits for a meeting recording, a voice recording or voice message, and an agent turn (a turn of this app's chat, or any session on the server on this computer). The button then reads "Restarts when the meeting recording ends" (or "the voice recording", "the agent turn") and the restart runs as soon as nothing is busy. Nothing restarts without your click.
- **If you close the password prompt.** Nothing changes. The message says "The update was cancelled. Nothing changed." and the button works again. If apt fails, Settings shows its last line, and the next check downloads the package again.
- **If the file changed after its check.** The helper installs nothing, the download is deleted, and Settings says "The update file changed after its check. Nothing was installed."
- **If the signature or the version is wrong.** The app installs nothing, deletes the download, says why and shows the link to the release page. A release that has the package but no `.sig` file is refused the same way. A failed check or download is tried again within the hour.
- **When the app cannot update itself.** A build without an update key, a copy that was not installed from the package, and a computer without `pkexec` keep the earlier behavior: once a day the app shows "A new version is available" with a button that opens the release page. Settings says why. Install the newer `.deb` over the old one yourself.

Turn the check off with **Check for updates automatically** in the same place. **Check for Updates…** works with it off.

## Window and pet settings

Settings, General, App has Text size, Pet size, Auto-hide chat when not in focus and Show pet on screen, as on the other systems. One row is missing. Keep pet always on top is not shown, because the window manager decides how windows stack and the app leaves it alone. Show system notifications is there and switches the notifications of bubbles and approvals. See [Window and pet settings](/docs/windows/) for what each row does.

## Permissions

Settings > Permissions says that Linux asks ironpet for no permissions. On Wayland it adds that dictated text cannot be pasted into other apps and stays on the clipboard.

The same page has the switch **Commands and files**, which lets the agents of a server on another computer run commands (in `sh`) and read and change files on this computer. It is off until you turn it on for that server. The [Windows app page](/docs/windows/) says what it allows and where the log is. On Linux the log is `device-tools-log.jsonl` in `~/.config/ironpet`. The same switch lets an automation of the server run its commands here: an automation with a `device` field set to this computer runs `sh(command, {device: true})` and its shell action in `sh`, for at most 55 seconds. See [Commands on a desktop app](/docs/automations/#commands-on-a-desktop-app).

The switch **Notifications** lets the agents of a server on another computer show a system notification on this computer. It is off until you turn it on for that server, and it is separate from **Commands and files**. The notification goes over D-Bus to the notification service of your desktop (GNOME Shell, KDE Plasma, dunst and others), so ironpet asks no permission for it. Each notification ends with "From an agent on" and the server's name and pin, and its title is cut to 100 characters and its text to 1,000. If the notification service reads markup in the text, ironpet escapes it, so a link or tag from an agent shows as plain characters. When no notification service answers on the session bus, nothing is shown and the agent gets an error with the D-Bus message. The [Windows app page](/docs/windows/) has the rest.

The switch **Screen** lets the agents of a server on another computer take a picture of this computer's screen with the tool `screen_capture`. It is off until you turn it on for that server. With it on, any agent of that server sees whatever is on the screen at any time, with no approval, including passwords and messages, and ironpet blurs and filters nothing. The picture is a JPEG with the longest side at most 1,920 pixels and at most 675,000 bytes. The [Windows app page](/docs/windows/) has the rest.

- **X11.** ironpet reads the screen with the X server's `GetImage`. A display is one monitor (RandR), and a window is picked by the app's class name and a part of its title, with the windows taken from the window manager's `_NET_CLIENT_LIST_STACKING`. The picture of a window is the screen cut to the window's frame, so a window on top of it shows too.
- **Wayland.** No program can read the screen or pick another program's window here, so ironpet asks the desktop portal's Screenshot interface (`org.freedesktop.portal.Screenshot`), not interactive. The first time, the portal may ask the person at this computer. It gives the whole desktop as one picture, so there is one display, and `app` and `window` answer an error that Wayland does not let ironpet pick a window. ironpet reads the file the portal writes and deletes it.
- **No portal.** On Wayland with no portal that answers, the tool is not listed, and the Screen block in Settings, Permissions says so. Install `xdg-desktop-portal` and the portal of your desktop, then restart ironpet.

The switch **Connections on this computer** lets the agents of a server on another computer use the local-command MCP servers you added under Settings, Connections, On this computer. It is off until you turn it on for that server, and it is separate from the other two. With it on, the app starts each enabled server as your user in its own process group, and the agents call its tools with any arguments and no approval. Turning the switch off, unpairing and quitting stop the group with everything it started. A program that starts a new session (`setsid`) leaves the group. The program is found on the `PATH` of your login shell (`$SHELL -lc`), read once, since an app started from the desktop has a short one. The [Windows app page](/docs/windows/) has the rest.


### Desktop control

The switch **Desktop control** lets the agents of a server on another computer read and operate the apps on this computer, with the nine `desktop_*` tools. It is off until you turn it on for that server, and it is separate from the other switches. The [Windows app page](/docs/windows/#let-the-servers-agents-read-and-operate-the-apps-on-this-computer) says what it allows, how refs work and what the log holds. What works on Linux depends on the session.

| Session | Reading and pressing, typing, setting a value, focusing | `desktop_key` | `desktop_click` and `desktop_scroll` |
|---|---|---|---|
| X11 with a window manager that keeps the EWMH window list (GNOME on Xorg, KDE, Xfce, Cinnamon, MATE) | AT-SPI | XTest | XTest |
| Wayland on GNOME or KDE Plasma 6 (the RemoteDesktop portal is there) | AT-SPI | The RemoteDesktop portal | Refused, with the reason below |
| Wayland with no RemoteDesktop portal (Sway, Hyprland and others) | AT-SPI | Refused, with a text that names the missing portal | Refused, with the reason below |
| No accessibility bus | No tool is listed | | |

- **Reading and acting on elements** go through AT-SPI, the accessibility bus of the desktop, in every session. `desktop_snapshot` lists the roles AT-SPI names (`Button`, `Text`, `PasswordText`), with names and values. `desktop_press` runs the element's click, press, activate or jump action. `desktop_set_value` sets the text of an editable field or the number of a slider. `desktop_type` inserts at the caret, and sends key events when the field has no text interface. `desktop_focus` gives an element the keyboard focus. An app that does not answer within 2 seconds fails that call.
- **X11.** A key or a click first asks the window manager to bring the window to the front and waits up to a second for it. Keys and clicks go through the XTest extension to the window in front. A click moves the pointer to the point, presses and releases the button, and puts the pointer back where it was.
- **Wayland keys.** The first time you turn Desktop control on, or the first `desktop_key` arrives, the desktop's RemoteDesktop portal asks the person at this computer to allow the keyboard. The app keeps the portal's restore token in `remote-desktop-token` in the app's data folder, so after a restart of the app it does not ask again. If the portal does not accept the token (an older portal, or a grant you revoked), the app drops it and asks again. Where the portal is older than version 2, the grant lasts only while the app runs. A `desktop_key` call while the prompt is open waits up to 25 seconds, then fails with a text that says to allow it on this computer.
- **Wayland pointer.** Wayland does not let a program aim the pointer, so `desktop_click` and `desktop_scroll` are refused with "Wayland does not let ironpet aim the pointer, so it cannot click or scroll there. Use desktop_press on a ref instead." Windows have no position on Wayland either, so an agent cannot aim at a point.
- **Bringing a window to front on Wayland.** Wayland does not let ironpet raise another app's window. A call passes when the window is in front already, or after ironpet asked the app to take the focus. Otherwise it fails and asks the person to bring the window to the front on this computer.
- **Chromium and Electron apps.** Chromium, Chrome, and apps built on Electron publish no accessibility tree until accessibility is turned on for them, for example by starting them with `--force-renderer-accessibility`. ironpet never changes an accessibility setting, so those windows show little or nothing.
- **No accessibility bus.** The Desktop control block in Settings, Permissions says "This session has no accessibility bus, so ironpet cannot read or operate other apps." and has no switch. The server lists no desktop tool for this computer.
- **What is never read.** Password fields (`PasswordText`) are listed with no value, and their text is never asked for. Keys and typed text are refused while the keyboard focus is in one. Password managers such as KeePassXC, ironpet's own windows, private browser windows and the pages of blocked hosts are refused before anything is read or sent. A browser's address comes from the `DocURI` of its web document.
- **The voice agent.** The desktop app on Linux has no voice agent yet, so Settings, Desktop agent says it is not available on Linux.

### Screen history of this computer

With a server on another computer, Settings, Screen has the switch **Keep screen history of this computer**, off until you turn it on. The app then reads the text of the window in front through AT-SPI, the accessibility bus of the desktop, and sends it, with the time you were active in each window, to the server. Linux asks for no permission for this, and ironpet never changes your accessibility settings.

- **What is read.** Apps that expose their text on the accessibility bus, which most GTK, Qt and browser windows do. The window in front comes from the window manager on X11 and from the bus's window events on Wayland. An app that exposes no text is listed by name in Settings, Screen, On this computer as not readable. There is no screenshot fallback, and on Wayland the app takes no portal screenshot for this.
- **No accessibility bus.** In a session without one, Settings says so and nothing is read.
- **Never read.** Password fields, password managers (KeePassXC, Seahorse and others), polkit and other security prompts, private browser windows and the lock screen.
- **A server on this computer.** The package's server cannot read the screen, so the app reads for it when the server's Screen capture switch is on. There is no second switch.

See [Screen help](/docs/screen/#screen-history-of-a-computer-with-a-server-elsewhere) for the rest.

## Files in a chat

The app opens a file that comes with a message with the system's program only when its type is a known data type: pictures, PDF, text, Word, Excel, PowerPoint and OpenDocument files, audio and video. Any other file is shown selected in its folder. Linux has no Mark of the Web, so the file carries none. The [Windows app page](/docs/windows/) has the rest.

## Tray

The app shows a tray icon through StatusNotifierItem, the protocol that AppIndicator also uses. The icon is a blue circle. Its menu has the same entries as the tray on Windows:

- Chat
- Tasks
- Automations
- Waiting for you
- Hide pet, or Show pet when the pet window is closed
- Quit
- Quit and stop the server

The tray needs a session D-Bus and a desktop that shows StatusNotifierItem icons.

- KDE Plasma shows them without any setup.
- Plain GNOME does not. Install the AppIndicator extension (AppIndicator and KStatusNotifierItem Support) and enable it, then start the app again.
- Without a StatusNotifierItem host or a session bus, the app keeps running without a tray icon. It prints one line to stderr that says why. Open the chat from the pet window instead.

## Settings

Settings opens as a dialog over the view of the main window. Press `Ctrl+,` in any view, or press Settings at the bottom of the sidebar. The close button and Esc close it.

## Global shortcuts

The six shortcuts of Settings > Keyboard shortcuts (Open chat, which is Ctrl+Alt+Space by default, Copy version, which has no default, Voice note, Dictation, Spoken message and Start or stop a meeting) work from any app. You change a shortcut, turn it off, reset it to its default, or reset all six at once on that page, and the app refuses a combination another shortcut already uses. How they register depends on the session type, which the app reads from `XDG_SESSION_TYPE` (`WAYLAND_DISPLAY` and `DISPLAY` when that is unset).

| Session | How the shortcuts register |
|---|---|
| X11 | The app grabs each key combination on the X server. Another app that already holds a combination keeps it, and the line in the terminal log names the one that failed. |
| Wayland | The app asks the XDG GlobalShortcuts portal (`org.freedesktop.portal.GlobalShortcuts`). It sends the combination from Settings as the preferred trigger. |
| Neither | No shortcut registers. |

On Wayland the desktop owns the binding. It may show a dialog the first time, and the person may pick another key than the one in Settings. Settings shows the trigger the desktop actually bound. Wayland does not let a program grab keys itself, and a grab through XWayland would only see keys while an XWayland window has the focus, so the app never uses it there.

Where the portal is missing, or the desktop refuses the bind, Settings > Keyboard shortcuts says "This shortcut is not available on this desktop" under each shortcut. The rest of the app works, and you open the chat from the pet.

Dictation types into other apps with `xdotool` on X11. On Wayland the text stays on the clipboard, because no program can type into another there.
