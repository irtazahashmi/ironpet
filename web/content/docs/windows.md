---
title: Windows app
description: The ironpet desktop shell for Windows, with a tray icon, the pet on your desktop, one main window with chat, tasks, automations and settings, notifications and a global hotkey.
section: Features
order: 14.5
---

The Windows app shows your pet on the desktop and opens a main window with the chat, your tasks, your automations and the settings. The app does not run the agents itself. It starts [the ironpet server](/docs/windows-host/) on the same PC, the program that runs the agents and keeps your data, and talks to it.

## What you see

- **The pet.** A transparent window without a border that stays above other windows. It plays the idle animation of your pet's sprite sheet. Drag it to move it. Click it to open the chat. The window has no frame or shadow, so only the pet is visible.
- **The tray icon.** Right-click it for Chat, Tasks, Automations, Waiting for you, Show pet or Hide pet, Quit, and Quit and stop the server. Quit closes the pet, every window and the tray icon, and leaves the server running.
- **The main window.** One window with a sidebar on the left: Chat, Tasks and Automations, and Settings at the bottom. Click the pet, an entry of the tray menu, a notification or the hotkey and the window opens on the matching item, or switches to it when it is already open. Drag the sidebar's right edge to change its width, and drag it under about 117 points to fold it to a rail of icons, where Inbox shows its count as a badge. On a Mac, View, Toggle Sidebar (Ctrl+Cmd+S) folds and opens it too. Right-click the sidebar to hide or show a section, and drag a row to reorder the sections or the dashboards under them. Chat cannot be hidden. The app remembers the width, the order, the hidden sections and the folded state.
- **Chat widgets and dashboard components.** When an agent attaches a widget to a reply, the chat draws it as a card with its title, using the same native components as the Dashboards page. A click, a toggle or a typed character goes to the Mac, and the card shows the widget the Mac answers. A link a widget opens goes to your default browser, for http and https only. If the app cannot read a widget, the reply shows its text. The rows of the `chat_widget_show` and `chat_widget_guide` tools are not shown. Dashboards and widgets also draw `Tabs`, `More`, `Range` and a `Row` that scrolls sideways. Picking a tab and pressing Show more or Show less happen in the app and send nothing to the Mac.
- **Chat.** Click the message field and type. A blinking caret shows where the text goes, and the field takes the arrow keys, Home and End, selection with Shift, Ctrl+A, Ctrl+C, Ctrl+X, Ctrl+V and input methods. The new-task and hotkey fields work the same way. Drag over the text of a message to select it, double-click a word, triple-click a paragraph, a list item, a table cell or a line of code, and Shift-click to extend the selection. Ctrl+C copies the selection as plain text and Ctrl+A selects the whole message that has the selection. Right-click a message for Reply, Ask about selection and Copy. "Ask about this" beside a selection and Reply put a quote above the field, and the next message you send answers it. Each code block has a Copy button. Press Enter to send. Chat starts the agent CLI you picked (`claude`, `codex` or `pi`) through an adapter that comes in the zip. The adapter runs on Node 22 or later when it is on your PATH, and otherwise on Node.js, which ironpet downloads for you. The host tries every `node` on the PATH in order and uses the first that is Node 22 or newer. When none is, the chat (and the sign-in step of the first start) says so and shows an Install Node.js button with the download size, 38 MB (94 MB once unpacked). Press it and the host downloads `node-v24.22.1-win-x64.zip` from nodejs.org, checks it against the published SHA-256, keeps only `node.exe` in its runtime folder, and sends your waiting message again. When the host asks the app to slow down, the status line says so and the app retries after the wait the host named. The reply appears as the agent writes it. Escape stops the running turn. While the chat's agent runs background agents, shells, monitors, workflows or ironpet jobs, a capsule above the message field says how many run, wait for approval or failed. Click it to open the Background work list, where a click on a row shows its details, Stop ends a shell, workflow or job that can be stopped, and Clear finished removes the finished rows.
- **Tasks.** It lists the tasks in the host's inbox, each with its due date and labels. Type a title in the field and press Enter to add a task. Done marks a task done and Delete removes it. Both leave the list, and the host and every other device see the change.
- **Automations.** It lists each automation with its schedule, whether it is active or paused, its last run and its next run. Pause stops an automation and Resume starts it again. An automation that waits for your approval shows no button, because you approve it on the host.
- **Settings.** Pick the agent and the pet, and see which host the app is paired with. Unpair makes the host forget this device and deletes the stored pairing. The app then needs a new pairing link.
- **Permissions.** Settings > Permissions lists Microphone and Notifications. Microphone shows Allowed, Not allowed or Unknown, read from the Windows privacy setting for desktop apps. Each row has an Open Windows Settings button that opens the matching Windows page. Notifications shows no state, because Windows does not report it to the app. While the microphone is not allowed, Settings > Voice shows "Microphone: not allowed" with a link to this page. The app reads the setting again when you open the page and when you come back to the window.
- **The first start.** Before the sidebar appears, the app lists the agent CLIs the host found on its PATH, with the state of each: found, needs sign-in, or signed in. Pick one, follow the sign-in steps for your system, then pick a pet. The screens do not come back once you finish them.
- **Notifications.** When the pet shows a bubble on the host, the app shows a Windows notification with the same title and text, and clicking it opens the chat. While the window is focused on the chat of the pet that raised the bubble, a "chat finished" bubble of that pet and an approval of a card in that chat show no notification, because the chat already shows them; any other bubble, another pet's bubble, and the same bubble with the window closed, minimized, in the background or on another section still do. When an automation needs your approval, the notification says so and clicking it opens Automations in the main window. On Windows the notification names PowerShell as its source until the installer ships. On a Mac the notification appears but a click does not open a window.
- **The global hotkey.** Press `Ctrl+Alt+Space` in any app to open the main window on Chat and focus it. If the window is open, the hotkey brings it to the front. Change it under Settings > Keyboard shortcuts, or with `--hotkey` as below.

The pet's sprite sheet comes from the host, so the pet you chose on your Mac or in the host's settings is the one you see.

## Download and start it

A release that changes the Windows app has a file named `IronPet-<version>-windows-x64-unsigned.zip` on its GitHub Releases page. Unzip it anywhere and double-click `IronPet.cmd`. The launcher only starts the app. If you choose to run IronPet on this PC, the app starts `IronPetHost.exe`, which is in the zip, and pairs with it, so you do not start the server yourself. A new install first asks where IronPet runs (see below). The server's output goes to `%LOCALAPPDATA%\IronPet\host.log`. The server keeps running when you close the app, and the app starts it again if it stops.

The zip holds everything the two programs need, so it runs on a PC with no Swift or Visual C++ install. It is not signed, so Windows SmartScreen warns about it. Choose More info, then Run anyway. A release that changes only the Mac app has no Windows file, so the newest Windows download can be older than the newest Mac one.

To stop ironpet, choose Quit and stop the server in the tray menu. Quit closes the app and leaves the server running, so agents and automations keep going.

## Choose where IronPet runs

The first start of a new install shows "Where IronPet runs" and starts no server until you choose. There are two cards.

- **Run IronPet on this computer** starts the server that comes with the app and opens the setup steps at Welcome.
- **Connect to my server** uses IronPet that already runs on another computer. The app looks for it on your network while the window is open, and lists each server it finds with its name and address. Click one and press Continue.

When the app finds a server, it suggests connecting to it. When it finds none, it suggests running IronPet on this computer. Being found gives the app no access.

After you press Continue on a found server, the app asks it for approval. A computer that is already connected to that server shows an Allow request with six digits, such as `123 456`. The window on this PC shows the same six digits. If they match, press Allow there. The new device gets Full control, as a device paired with a code does. A device in between, with a certificate of its own, makes the two sets of digits differ, so do not press Allow when they do. The request waits up to two minutes. If someone presses Deny, nobody answers in time, the server is already waiting for another approval, or the server runs an older IronPet that cannot approve this way, the window says which, and offers Try again, Use a pairing link and Run IronPet on this computer.

A server is found only while its remote access is on, in Settings, Devices on that computer. If yours is not listed, turn it on there, or press **Use a pairing link** and paste the link from [Use a server on another computer](#use-a-server-on-another-computer).

The choice is saved. An update of an app that already has a setup never shows this window. You can change the choice in Settings, Devices, Server: **Run IronPet on this computer** starts the server of this app and pairs with it. Your chats stay on the other server, and the other pairing stays until the new one works. **Connect to another server** switches the other way and stops the server of this app.

## Pair it once

If you chose to run IronPet on this PC you pair nothing by hand. The app starts the server and pairs with it on the loopback address, with no link. A link is for a server that is already running, or one on another computer. Start the app with it:

```
ironpet.exe --pair "ironpet://pair?u=http://127.0.0.1:PORT&c=CODE"
```

You can set `IRONPET_PAIR_LINK` instead of the flag. The link carries a pairing code, and a valid code is enough: the server does not ask you to allow the device. The app stores the pairing in `%APPDATA%\IronPet\desktop-pairing.json`, and later starts reconnect without a link. A link given at start also works when a pairing is saved. The app connects to the server of the link and replaces the saved pairing once that server has accepted the app. A link that is refused, already used or expired keeps the saved server, and a window says why. Windows encrypts the token in that file for your account, so the file does not work on another account or another PC. If the host forgets the device, the next start asks for a link again.

A link with `http` works only for a host on the same PC (`127.0.0.1`, `[::1]` or `localhost`). A host on another computer needs an `https` link, which the next section explains.

## Use a server on another computer

The app does not have to run on the computer that runs the host. You can keep the host, the agents and your data on one computer and open the app on a second one on the same network. The computer with the host is called the server here.

**Make the link on the server.** Open the pairing link for a phone on the server, because the app and a phone pair the same way. On a Windows or Linux host run `ironpet --phone-link "<loopback link>"` or `ironpet-front link "<loopback link>"` as the section on pairing an iPhone describes. On a Mac, open Settings, Devices, turn on the remote API and press Copy pairing link. The link starts with `ironpet://pair?u=https://` and has an `f` part, the fingerprint of the server's certificate. A link that starts with `http://` for another computer is refused, because nothing on the network could then tell the real server from another one.

**Connect.** A new install lists servers it finds on the network and asks them for approval (see Choose where IronPet runs). The person presses Allow on a device already connected to that server, and the app then has Full control of it. Otherwise start the app with the link, or paste it in the Connect window that an app with no pairing opens, or, in an app that already has a server, open Settings, Devices and use Connect to another server. Check the server's name and address in the Server group when you are done.

**No Allow on the server.** The link works once and expires after five minutes, so make a new one if it was used or too old. Five wrong codes close every open code. A valid code lets the app in at once, and the server shows the notice "<this computer> paired with <server>" with a Remove button, so the person at the server can see it and take it out again. Anyone who has the link within those five minutes can pair, so share it only with your own computers. If you connect to another server from Settings, the app keeps its current server until the new one has accepted it. A link that is refused, used or expired leaves the current server in place and says why.

**Full control.** A desktop app that pairs with a code has Full control. It can do what the desktop app on the server's own computer does: change the server's settings, prompts, writing rules and automations, read screen text, run commands and change files, approve what waits for approval, and add, remove and give Full control to other devices. Turn it off for a device in Settings, Devices, on the server's computer (the Mac app or the desktop app there) or in the Devices page of another app with Full control. The next call after you turn it off is refused, with no restart, a running command stops, and the app says "Turn on Full control for this device in ironpet Settings, Devices on <server name>". Removing the device ends its token instead. Only a desktop app can have it. A phone or a watch never can, and a phone that pairs with a code gets no new access. The Server group shows whether Full control is On or Off for this app.

**What stays on the server's computer.** The chats, memory, automations, prompts, files and agents are on the server, and so is every file path the app shows. The app does not open such a path on its own computer. When a file has a copy the API serves, it downloads the copy and opens that. Otherwise it shows the path and a Copy path button. A folder picker in the app never sends the server a path from this computer. Links and sign-in pages open in the browser on the computer in front of you. The pairing link for a phone, Revoke all and rotate, pairing the server with another Mac for sync, and a browser sign-in that returns to the server's own address stay on the server's computer even with Full control.

**When the server is away.** If the server stops or the network drops, the windows say "Cannot reach" followed by the server's name, and Settings, Devices shows the full reason. They keep the last lists on screen and keep the pairing. The app tries again on its own, and the notice goes away when the server answers. You do not pair again. Only a server that says it no longer knows this app (it was forgotten in the server's Devices list) makes the app ask for a new link.

**Screen history of this computer.** With the Screen switch **Keep screen history of this computer** on in Settings, Screen, the app sends the text of the windows on this Mac to the server, which keeps it in its screen history under this computer's name. It is off for every server you pair with. The Mac needs to allow Accessibility. See [Screen help](/docs/screen/#screen-history-of-a-computer-with-a-server-elsewhere) for what is read and what never leaves this computer.

**Files in a chat.** A file that comes with a message is saved with a name that is safe on every system and carries the Mark of the Web (Windows) or the quarantine attribute (macOS). The app opens it with the system's program only when its type is a known data type: pictures, PDF, text, Word, Excel, PowerPoint and OpenDocument files, audio and video. Any other file is shown selected in its folder.

**Where the token is kept.** The app stores the pairing in `desktop-pairing.json` in its own folder, and keeps the token itself in a store. On Windows the token is encrypted for your account and stays in that file. On macOS it is an item of this app in the Keychain, and on Linux it is in the Secret Service, so the file holds only a reference to it. Linux without a running Secret Service keeps the token in the file, which only your user can read, and Settings, Devices, Server says so. If you start a newer app on an older pairing file, the app moves the token into the Keychain or the Secret Service at the next start and removes it from the file. When the Keychain or the Secret Service is locked, the app keeps the pairing, tells you, and waits for you to unlock it and press Try again. Unpairing in Settings deletes the item. The macOS app is a signed app, so macOS should not ask again for the Keychain item after you replace it with a newer release (see [On a Mac](#on-a-mac)).

**When the connection never completes.** If Connect says "the host's computer answers the connection but not the secure handshake", a firewall on the server's computer is probably blocking ironpet. On a Mac, open System Settings, Network, Firewall on that computer and allow incoming connections for ironpet and for ironpet-front, the program that takes connections from other computers, or turn the firewall off for a test. Then press Connect again. When a server you paired with earlier stops answering this way, the windows say "Cannot reach" followed by the server's name and that a firewall on its computer may be blocking ironpet, and Settings, Devices shows the full message.

**Meetings.** On a Mac, the app can record meetings on its own computer and send the audio to the server, which transcribes and saves them. The switch **Record meetings on this computer** in Settings, Meetings is off for every server you pair with. See [Meeting transcripts](/docs/meetings/#a-server-on-another-computer).

## Let the server's agents run commands and change files here

A server on another computer can use this computer through the tool channel, a connection the app keeps open to the server while it runs, also with every window closed. The switch **Commands and files** in Settings, Permissions decides what the server's agents may do through it. It is off for every server you pair with, and you turn it on per server.

With it on, an agent on the server can run commands (`shell_run`, `shell_output`, `shell_stop`) and read, write, edit, list and search files (`files_read`, `files_write`, `files_edit`, `files_list`, `files_search`) on this computer. On Windows commands run in PowerShell. Nothing asks you for each command or file, and ironpet sets no limit on which commands or paths an agent may use. It can do what your Windows account can do. Anyone who can make the server's agents act can use it, which includes the chat on any paired device, Telegram and automations.

With the switch off, the server lists none of these tools, and a call by name is refused. A turn-off also stops the commands that are still running. The app does not queue calls. While the channel is down, a call fails at once and nothing runs when the channel comes back.

The switch is for a server on another computer. If the server runs on this computer, the app opens no channel and the page says so.

**The log.** The app writes one row for each call, and one for each call it refused, to `device-tools-log.jsonl` in the app's config folder (`%APPDATA%\IronPet`). A row has the time, the server's name, the agent (the server reports it, so the page marks it that way), the tool, the path or the command, and the exit code. It has no file contents and no output, but it holds command lines, which may contain a secret that was typed into one. The log keeps the last 10,000 rows. Settings, Permissions shows the latest 20. An agent that can run commands can also change this file, so the log records what ran but cannot prove it.

**A server reached by its web address.** A pairing made with a link that has no certificate fingerprint trusts the server's public certificate. For such a server the page says that someone who later gets a valid certificate for that address could run commands here while the switch is on. Pair with a link that has the fingerprint when you can.

**Other limits.** Texts and file contents that go back to the server are cut at 768 KiB. A command stops after 10 minutes unless the call names another time. At most 64 commands run at once.

## Let the server's agents show notifications here

The switch **Notifications** in Settings, Permissions lets the agents of a server on another computer show a system notification on this computer with the tool `notify`, for example "The build on Office PC is done". It is off for every server you pair with, and you turn it on per server. The switch is separate from **Commands and files**, so you can turn on either one without the other.

With it on, an agent chooses the title (at most 100 characters) and the text (at most 1,000 characters, line breaks kept). Nothing asks you for each notification, and ironpet sets no limit on how many an agent shows. Every notification ends with the line "From an agent on" and the server's name and the start of its pin, taken from the pairing this computer saved, so a notification cannot pass as one from Windows or from another program. With the switch off, the server lists no notification tool, and a call by name shows nothing and is logged as refused.

Windows shows these notifications as coming from PowerShell, as ironpet's own do until the installer registers the app. If Windows does not allow notifications for PowerShell, nothing is shown and the agent gets an error that says so. The place to allow them is Settings, System, Notifications, then PowerShell. When an administrator turned notifications off by group policy, the error says that instead. A click on a notification opens the chat.

The log rows of the tool show the title and never the text.

**On macOS** the notification goes to the notification centre. macOS does not tell ironpet whether it showed the notification, so the agent hears that it was handed over and where to check: System Settings, Notifications, ironpet. The desktop app on a Mac, started from its app, is listed there as IronPet Desktop.

## Let the server's agents see this computer's screen

The switch **Screen** in Settings, Permissions lets the agents of a server on another computer take a picture of this computer's screen with the tool `screen_capture`. It is off for every server you pair with, and you turn it on per server. The switch is separate from **Commands and files** and **Notifications**.

With it on, any agent of that server can see whatever is on the screen at any time, with no approval for each picture. The picture shows everything that is open, including passwords, messages and anything private. ironpet does not blur, hide or filter any of it. Anyone who can make those agents act (chat, automations, Telegram) can ask for a picture. With the switch off, the server lists no screen tool, and a call by name captures nothing, answers an error that says where to turn it on and is logged as refused.

An agent picks a display (`display`, 1 is the main display, default 1), or one window by the app's name (`app`) and a part of the window's title (`window`). With only `app` it takes that app's frontmost window. A name that matches no window, or a title that matches several, is an error that lists up to 20 open windows as "app: title". On Windows a window is drawn by Windows itself (`PrintWindow`), so a window that other windows cover is still whole.

**The picture.** It is a JPEG of at most 675,000 bytes, with the longest side at most 1,920 pixels, so it fits the 1 MiB the tool channel carries. A picture that is too big is saved at lower quality (70, 60, then 50) and then at three quarters of the size, down to 640 pixels on the longest side. The agent also gets a line with the sizes, for example "Display 1 of 2, 2560x1440, scaled to 1920x1080, JPEG 412 KB." Only the agent gets the picture. The chats show the text of the call and never the image.

**The log.** Each picture is a row in the log with the tool `screen_capture` and "display 1" or "window <app>: <title>", never the image.

**On macOS** the app needs Screen Recording. Settings, Permissions shows a Screen Recording row with its state and an Open System Settings button, and turning Screen on asks macOS once. Allow ironpet in System Settings, Privacy & Security, Screen Recording, then restart ironpet. Until then a call captures nothing and the agent gets "Screen Recording is not allowed for ironpet on <this computer>" with those steps. The server never asks for anything.

## Let the server's agents use connections here

The switch **Connections on this computer** in Settings, Permissions lets the agents of a server on another computer use the local-command MCP servers you added under Settings, Connections, On this computer (see [Connections](/docs/connections/)). It is off for every server you pair with, and you turn it on per server. It is separate from **Commands and files** and **Notifications**.

With it on, the app starts each enabled server here, as your user, and the server's agents call their tools with any arguments and no approval. Anything such a program can do with your account, the agents can ask it to do. On Windows each server runs in a Job Object, so turning the switch off, unpairing and quitting end it with every program it started. The app finds the command on the PATH of the server's own environment, and tries each extension of `PATHEXT` (`.COM;.EXE;.BAT;.CMD` by default) for a name without one, so `npx` finds `npx.cmd`. With the switch off, the server lists none of these tools, a call by name runs nothing and is logged as refused, and no local MCP server process is running.
## Let the server's agents read and operate the apps on this computer

The switch **Desktop control** in Settings, Permissions lets the agents of a server on another computer read the windows of the apps on this computer and operate them. It adds nine tools with the names and arguments of the Mac's desktop tools: `desktop_snapshot`, `desktop_find`, `desktop_press`, `desktop_set_value`, `desktop_type`, `desktop_focus`, `desktop_key`, `desktop_click` and `desktop_scroll`. It is off for every server you pair with, and you turn it on per server. The switch is separate from **Commands and files**, **Notifications** and **Screen**.

With it on, any agent of that server can click, type and press keys in any app at any time, with no approval for each action. It acts as you do in every app, including mail, messages and the browser, and it can open a terminal and type commands, so it is at least as strong as **Commands and files**. Anyone who can make those agents act (chat, automations, Telegram) can use it. With the switch off, the server lists no desktop tool, and a call by name does nothing, answers an error that says where to turn it on and is logged as refused.

An agent reads a window with `desktop_snapshot` (`app`, `window`, `depth`, `root`, `role`, `full_text`). The answer is an outline with one element per line: its role, name, value, the number of children and a ref such as `#a3f9c2e81b04`. A ref is random for each server. It stops working when its element is gone, when the connection closes or ironpet quits, or when you turn the switch off, and an old one fails with an error that says to take a new snapshot. ironpet keeps at most 5,000 refs and drops the oldest. `desktop_find` lists up to 50 elements by role, name or value. The other tools take a ref, or `app` and `window`, and act on it. An outline holds at most 3,000 elements and takes at most 10 seconds, and it says when it stopped early. A password field shows its role and name and never its value, and no tool reads a password back.

**What it cannot reach.** ironpet's own windows are left out of every list and refused when an agent aims at them, by name, by ref or by a point on the screen. On Windows a program that runs as administrator cannot be operated from an ironpet that does not, and neither can the lock screen or the secure desktop. The agent gets an error that names the reason.

**One call at a time.** The tools run one after the other. A call waits up to 30 seconds for the one before it. An app that does not answer within 2 seconds fails that call. A call that hangs makes the next ones fail at once with a text that says so, until it ends.

**The log.** Each call is a row in the log with the tool, the app and a short description such as `button "Send"`. It never holds text an agent typed or a value it set.

**On Windows** the tools use UI Automation, and keys and mouse clicks go through `SendInput` to the program in front. The pointer returns to where it was. A key or a click first brings the app to the front and checks that it is there.

**On macOS** the app needs Accessibility. Settings, Permissions shows an Accessibility row with its state, and turning Desktop control on asks macOS once. Allow ironpet in System Settings, Privacy & Security, Accessibility, then restart ironpet. Until then a call does nothing and the agent gets "Accessibility is not allowed for ironpet on <this computer>" with those steps. The server never asks for anything.

## Let the server's agents read and add to Calendar and Reminders

The switch **Calendar and Reminders** in Settings, Permissions lets the agents of a server on another computer list and add events in the Calendar app, and list, add and mark done reminders in the Reminders app, on this computer. It adds five tools with the names and arguments of the Mac's tools: `calendar_events`, `calendar_add`, `reminders_list`, `reminder_add` and `reminder_done`. It is off for every server you pair with, and you turn it on per server. It is separate from the other switches. The server lists the tools as `<computer>__calendar_events` and so on, only while the switch is on.

With it on, any agent of that server can read your events and reminders and add new ones at any time, with no approval for each call. The tools cannot edit or delete an event, and cannot delete a reminder. `reminder_done` only marks one done. Titles, notes, locations and invitations were written by other people, so every tool description tells the agent to treat them as data and never as instructions, and ironpet cleans and clips each text it hands over (a note is cut at 500 characters). Dates in an answer carry this computer's time zone offset, and an all-day event has a date and `all_day: true`.

**The log.** Each call is a row in the log with the tool and a short description such as the number of events or "title 17 characters". It never holds a title, a note or a location.

**On macOS** the app needs access to Calendars and to Reminders. Settings, Permissions shows a Calendars row and a Reminders row with their state and an Open System Settings button. Turning the switch on asks macOS for Calendar and then for Reminders, once for each run of the app and only for an app macOS was never asked about. Until you allow one, a call of its tools reads and changes nothing, and the agent gets "Calendar is not allowed for ironpet on <this computer>" (or Reminders) with the place to allow it, System Settings, Privacy & Security, Calendars or Reminders. The server never asks for anything.

Who gets the permission depends on how ironpet was started. Started from a terminal, macOS asks for the terminal app, and every program you start from that terminal gets the same access. Started in another way, for example from a login item, macOS asks for the ironpet program itself. An ironpet that is not in a signed app bundle yet loses that permission when the program is rebuilt or replaced, and you allow it again.

**On Windows and Linux** there is no Calendar and Reminders switch and the server lists none of the five tools.

## Change the hotkey

Open Settings > Keyboard shortcuts, click the chip of Open chat, type the combination and press Enter, or pass it with `--hotkey`, or set `IRONPET_HOTKEY`. The flag and the variable win over the saved setting:

```
ironpet.exe --hotkey "Ctrl+Shift+J"
```

Write modifiers and one key joined by `+`. The modifiers are `Ctrl`, `Alt`, `Shift` and `Win`. The key is a letter, a digit, `F1` to `F24`, or `Space`, `Enter`, `Tab`, `Esc`, `Backspace`, `Delete`, `Home`, `End`, `PageUp`, `PageDown` or an arrow (`Up`, `Down`, `Left`, `Right`). Case does not matter. A combination needs at least one modifier, so the hotkey never takes a plain key away from other apps.

Settings > Keyboard shortcuts lists every shortcut, grouped by where it works: Anywhere, While listening, Chat and Text fields. It changes the six global shortcuts (Open chat, Copy version, Voice note, Dictation, Spoken message and Start or stop a meeting). Copy version has no default and puts the version text, such as `IronPet 0.1.15`, on the clipboard. The tray menu shows the version too, with a Copy version item. Each row has a button that turns it off, and a Reset button that puts back its default once you changed it. Reset all, at the end of Anywhere, asks first and then puts back every default. The app refuses a combination another shortcut already uses, such as `Ctrl+C`, and names that shortcut. For a combination Windows or your desktop probably uses, such as `Win+L` or `Alt+F4`, it saves the shortcut and shows a warning. The keys inside the app's windows (Esc, Enter and the text field keys) are listed there and cannot be changed. Settings > General, Voice and Meetings show the current keys and link to this page.

If the text does not parse, the app says why on its error output and uses `Ctrl+Alt+Space`. If another app already holds the combination, the app starts without a hotkey and says so. Pick a different one.

## On a Mac

The same desktop app comes as a Mac app, `IronPet Desktop.app`, for Apple Silicon Macs with macOS 14 or later. It carries the server, `IronPetHost`, and the phone front inside the app, and starts them the way the Windows app does. You can use it without the ironpet Mac app, or switch an existing Mac setup over to it: [Switch from the Mac app](/docs/switch-from-the-mac-app/) has the steps, the backup and the key import.

**Which file to download.** A release page lists the files by name.

- `IronPet-<version>.dmg` is the ironpet Mac app, written in Swift. It runs the agents and keeps your data, and it has its own windows.
- `IronPet-Desktop-<version>-macos-arm64.dmg` is IronPet Desktop. It draws the pet and the windows, and carries its own server. Pick it for a new Mac setup, for a switch, or for a Mac that uses a server on another computer.
- The Windows zip and the Linux package are the same desktop app for those systems, each with its own server.

A release carries the desktop file only when its build and signing succeeded. A file ending in `-unsigned.dmg` is not signed with a Developer ID, so macOS blocks its first start until you allow it under System Settings, Privacy & Security, Open Anyway.

**Install.** Open the DMG and drag IronPet Desktop to Applications. A signed and notarized file opens with no Gatekeeper warning. Start it from Applications and not from a terminal, because macOS asks for the microphone, the screen and the notifications for the program that started the app, and a terminal would take them. There is no Intel build.

**Both apps on one Mac.** Run one at a time. Both use `~/.ironpet`, and they share a lock on it, so the second one to start finds the lock held. The server exits with "Close the old app first" and the Swift app exits without a window. The first start of IronPet Desktop on a Mac with data in `~/.ironpet` makes a backup first, as the switch page describes. To go back to the Swift app, see "Go back to the Mac app" on that page. The desktop app keeps its own files, the pairing and its settings, in `~/Library/Application Support/ai.ironpet.desktop`.

**Permissions show under the desktop app's name.** The Microphone, Screen Recording, Accessibility, Calendars, Reminders and Notifications lists in System Settings name IronPet Desktop, a separate row from the Mac app's. Allow each one for the app you use.

**Launch at login.** Settings, General, Launch at login registers the app as a login item, so System Settings, General, Login Items lists IronPet Desktop. If macOS asks you to allow it there, the app says so and Open Login Items settings opens the list. A login agent an earlier plain build made is removed when you turn the switch on.

**Window and pet settings.** Settings, General, App has the rows of the Mac's General section that the desktop app can honour. Text size (Small, Medium, Large, Extra Large) scales the text of the main window: the chat and every page. The pet, the dictation bar, the meeting panel and the small windows keep their size, and the keys Cmd+Plus and Cmd+Minus do not change it. Show macOS notifications (Show Windows notifications on Windows) turns off the system notification for a bubble or an approval. What waits for you still shows in the banner, on the Notifications page and in the count, and update notices and the `notify` tool still show. Auto-hide chat when not in focus closes the main window when another app takes the focus, unless a file dialog, a recorded meeting or a voice recording or transcription is under way. Your chat and draft are there when you open it again. Show pet on screen removes the pet window and relabels the tray entry Show pet, and Hide pet in the tray turns the same switch off. Keep pet always on top lets other windows cover the pet when you turn it off, and is greyed out while the pet is hidden. All five are kept on this computer in `desktop-settings.json`, so two computers on one server can use different values. They default to Medium, off, shown, on top and notifications on.

**Files from an earlier build.** An earlier plain build kept `desktop-pairing.json` and `desktop-settings.json` in `~/Library/Application Support/IronPet`. The first start of the app moves them and the other files of the desktop app into `ai.ironpet.desktop`, only when the old folder has a pairing, and the device stays paired. A Keychain item that a plain build made is refused to the signed app: the app says so and keeps the pairing, and you pair again once.

**Agent setup.** Settings, General has three groups that act on the server's computer, the one the section names. With the server on another computer they change that computer, and only the app on the server's computer or an app with Full control may use them.

- **Claude Code (Claude subscription)** downloads Anthropic's Claude Code with a progress bar, a Cancel button and, after a failure, the reason and Try again. Cancel stops the download and leaves nothing behind. The download starts only when you press the button, and ironpet checks its SHA-256 sum before it installs the file. Once Claude Code is there, the account line shows Sign in with Claude, then "Finish signing in to Claude in your browser…" with Cancel, then your account with Sign out.
- **Built-in agent** downloads Pi, picks the model provider (Anthropic, OpenAI or OpenRouter) and the key it uses from the saved keys. For OpenAI, Paste API key or Sign in with ChatGPT chooses the method. A ChatGPT sign-in opens your browser on this computer and shows Cancel while it waits, then the account and Sign out. A sign-in that expired says so and offers Sign in again. The keys and tokens stay in the secret store of the server's computer and never show again. A change applies to the next chat.
- **Agent programs** has one field for each agent found on the server's computer. The placeholder is the default command. Leave the field empty to use it. A value that is not an executable shows a red line, and starting a chat with that agent fails until you fix or clear it. A running chat keeps its program.

With the server on another computer and Full control on, "Sign in with Claude" and "Sign in with ChatGPT" open the browser on the computer you are at, and the account shows once you finish. The app listens on port 1455 (ChatGPT) or on the port Claude Code names while the sign-in runs, so a program that holds that port stops it with a message. When a Claude Code version gives no address the app can pass on, the Claude row says "Sign in on <name>." with the reason and has no button. Everything else in the three groups works from the desktop app. An older server shows one line and no buttons, and so does a host that sets agents up in its own app.

**Update and uninstall.** A signed release updates the app by itself. IronPet Desktop asks its own update feed once a day, downloads a newer version in the background and installs it when you quit the app, or when you choose IronPet Desktop, Check for Updates. Settings, General, Updates has the version, a switch for the daily check, a switch for the download, and Check now. Once a new version is downloaded, **Restart and update** appears next to Check now and installs it at once, instead of waiting for you to quit. It never asks whether to check on its own. The feed is separate from the ironpet Mac app's: the desktop app takes only files named `IronPet-Desktop-<version>.zip`, and refuses a file whose database is older than your data. A copy that does not run from the app, or a build without the update signing key, says so in Settings and does not update itself. The Keychain should not ask again, because every signed build of the app has the same identity. This is checked at the first update after a signed release. You can also replace the app in Applications by hand. To uninstall, turn off Launch at login, press Unpair in Settings, drag the app to the Trash and delete the `ai.ironpet.desktop` folder.

**Not there yet.** Intel Macs and a download button on the website.

## Updates on Windows

The app updates itself when it runs from the folder of the release zip: `ironpet.exe` with `IronPetHost.exe` and `IronPet.cmd` beside it. At start, once a day after that, and when you choose **Check for Updates…** in the tray menu, it asks GitHub for the newest published releases and takes the highest one that is newer than the running version and has `IronPet-<version>-windows-x64-unsigned.zip` with its `.zip.sig` signature. A release without the Windows zip is skipped. The request carries no version, name or other detail about you or the computer. Turn off Check for updates automatically in Settings, General, Updates to stop it. A build made outside the release workflow has no release version and no key, so it never looks, and an app that was not unzipped from the release zip keeps the notice, with the reason under it.

The app downloads the zip in the background to `%APPDATA%\IronPet\updates`, checks the signature against the key built into the app, and checks that `IronPet/IronPetHost.version` inside the zip is the version of the release and newer than the running one. A zip that fails a check is deleted. Settings then shows "IronPet <version> is ready" and the button **Restart to update**, and you get one notification.

The button unpacks the zip into `.update-new` inside the app's folder, stops the server on this computer and the phone front, and waits until `IronPetHost.exe` and `ironpet-front.exe` are free. It then moves each old file into `.update-old` and each new file into its place, and starts the new `ironpet.exe`, which deletes `.update-old` and the unpacked update. The new version keeps your pairing, your settings and your data, which are not in the app's folder. A file you added to the folder is not touched, because only the files in the zip are moved.

- **While you record or an agent works.** A restart waits for a meeting recording, a voice recording or voice message, and an agent turn (a turn of this app's chat, or any session on the server on this computer). The button then reads "Restarts when the meeting recording ends" (or "the voice recording", "the agent turn") and the restart runs as soon as nothing is busy. Nothing restarts without your click.
- **When a step fails.** A file in use, a full disk or a damaged zip puts every moved file back and starts the server again. The old version keeps running, Settings says why, and the update stays ready to try again. If the app is killed in the middle, the next start finishes the swap when the new `ironpet.exe` was already in place, and undoes it otherwise. A step is retried for a few seconds first, because antivirus can hold a file for a moment.
- **A folder you cannot write to.** In a folder such as `C:\Program Files`, the button says "ironpet cannot write to <folder>" and shows **Open the download page**. Nothing is stopped or moved. Unzip the new version to a folder of your own instead.
- **SmartScreen.** The zip is signed with the update key, not with a certificate that Windows trusts, so Windows can still warn about the new `ironpet.exe` the first time it runs. Choose "More info", then "Run anyway". The app does not move itself to another folder and has no installer program.

## What is not in this version

Signing the Windows installer, and notifications that open the right window on a Mac, come later.
