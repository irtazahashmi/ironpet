---
title: The ironpet server
description: The program that keeps your data and runs your agents on macOS, Linux and Windows. The desktop app starts it, and this page lists its folders, ports, lock and commands.
section: Features
order: 30
---

`IronPetHost` is the ironpet server. It has no window. It keeps your chats, Inbox, tasks and automations, reopens the chat that was open when it last stopped, starts your agent CLIs, and serves the same local API as the Mac app. The desktop app, an iPhone and the command line pair with it.

The desktop app for macOS, Linux and Windows carries the server in its download and starts it for you, so you rarely start it by hand. This page is for the times you do, for a server without a display, and for finding what the server keeps on disk. The URL of this page is still `/docs/windows-host/`.

Which features each system has is on the page of each feature, in its Systems line. The server runs the same code on all three systems. What differs is the part that needs the system itself: on a Mac the server also holds the engines for reading its own screen, meeting recording, desktop control and the voice agent (a Windows or Linux server runs the voice agent through the desktop app). On-device speech runs on all three: a Mac uses Core ML models, and a Windows or Linux server runs the helper `ironpet-speech` with models that you download. A Linux or Windows server does not read its own screen. It keeps the screen text and active time that desktop apps send it (`POST /v1/screen/captures`), and search, the journal, the time ledger, the weekly review and the writing style learning use them, when Screen capture is on in the server's Settings. It is off by default, and with it off the server stores nothing that an app sends. [Switch from the Mac app](/docs/switch-from-the-mac-app/) covers moving an existing Mac setup over.

## Where it keeps data

| System | Data folder | API port (this computer only) | Phone port |
|---|---|---|---|
| macOS | `~/.ironpet` | 47380 | 47380, on the address the Mac app would use |
| Linux | `~/.ironpet` | 47380 | 47382, on every address |
| Windows | `%LOCALAPPDATA%\IronPet` | 47380 | 47382, on every address |

Set the environment variable `IRONPET_ROOT` to use another folder. The server creates it on the first start. The API port is `remote.port` in `config.json`. The phone front, `ironpet-front`, forwards to the server on the API port plus one (47381), and the phone port is the API port plus two unless the server reports an address and port of its own. On a Mac the phone port is the one the Mac app used, so a phone paired with the Mac app keeps its address and certificate. The phone front runs while **Settings, Devices, Remote API** is on in the desktop app. On a Mac it also runs when the Mac app's remote API was on, because the server then reports that address and port. The desktop app remembers the address, port, name and node id of the last usable answer. A front that listens keeps running when the app restarts or the server restarts and the answer is not usable yet, and a front that is not running starts with the remembered values. The app looks again every 5 seconds after an unusable answer and every 60 seconds after a usable one, so an address that appears later, such as a Tailscale address, is picked up without a restart. `front.log` in the app's folder says why the app started, kept or stopped the front. Set `IRONPET_FRONT_PORT` to change the phone port on Linux and Windows.

The desktop app keeps its own files, the pairing and its settings, elsewhere: `~/Library/Application Support/ai.ironpet.desktop` on a Mac, `%APPDATA%\IronPet` on Windows and `~/.config/IronPet` on Linux.

## How the desktop app starts it

The app starts the server when it has no pairing yet or when its pairing names this computer. It looks for `IronPetHost` next to itself (`IronPet Desktop.app/Contents/MacOS` on a Mac, `/usr/lib/ironpet` for the Linux package, the folder of the Windows zip), or at `IRONPET_SERVER_EXE`. A pairing with another computer starts nothing here.

- The server starts as its own process with its log in the data folder (`host.log`). The first start passes `--auto-allow` and pairs the app on the loopback address, so there is no link to paste. The app waits up to 5 minutes for the server to listen (a first start opens the database and makes the backup), and after 2 seconds it shows a "Starting the server" window that names the log, which closes when the server is ready. A server that stops at its start is started up to 3 times, then the "The server keeps stopping" window names the count and the log. If you close the app during a first start, the next start finds that server by `server.pid` in the app's config folder and uses its link while it is less than 4 minutes old (the code lives 5 minutes). An older one is stopped and started again with a new code. The app never starts a second server while the one in `server.pid` runs, and when a server of the app is still closing, the app waits up to 60 seconds for it to let go of the data before it starts a new one.
- The server keeps running when you quit the app. Choose **Quit and stop the server** in the tray or app menu to stop the server, the phone front and the agent processes together.
- While the app runs it starts a crashed server again. After five starts in five minutes that each stop, a window says so and names the log.
- A server of another version than the app is asked to quit and replaced. The app and the server of one release report the same version, so an app restart does not stop a running server of its own version. A development build never replaces a running server.
- Windows: `IronPet.cmd` only starts the app. The app starts the server.

## Commands you can run

`IronPetHost --schema-version` prints the database schema this build writes and exits. The release scripts use it to tell the app which schema to expect, and it opens nothing.

While a server runs, the desktop app on the same computer can ask it two things with its device token. `GET /v1/server` answers `version`, `build`, `schema`, `pid`, the phone address and port, the machine name and the node id. `POST /v1/server/quit` makes the server stop its agents and exit. A desktop app on another computer gets `server_computer_only` from both.

## Starting it

```
IronPetHost [--port N] [--bind 127.0.0.1|none] [--name NAME] [--auto-allow]
```

- The port is `remote.port` from `config.json`, the same default as the Mac app. `--port` overrides it.
- The host listens for plain HTTP on `127.0.0.1` only. The desktop app and the command line use that. `--bind` accepts only `127.0.0.1` or `none`, and any other address is an error.
- The host has no HTTPS of its own, so an iPhone cannot pair with it directly. It writes its self-signed certificate (`cert.der`) and private key (`key.pem`) to the `tls` folder in the data folder, for the desktop app's TLS front (see below). The key file is readable by your user only.

When it is listening, it prints one line you can wait for, a pairing link and the certificate folder:

```
ironpet host listening port=47380 secure=none kind=windows front=47381
pairing loopback ironpet://pair?u=http%3A%2F%2F127.0.0.1%3A47380&c=...
tls folder C:\Users\you\AppData\Local\IronPet\tls
```

`kind` is `windows`, `mac` or `cli` for Linux. `front=none` means the host has no front port. When it tried to bind one and failed, the line before it names the port and the system error.

A code works once.

## Pairing an iPhone

An iPhone pairs over HTTPS and pins the server's certificate. The phone front, `ironpet-front`, does the TLS part. The desktop app starts it while **Settings, Devices, Remote API** is on, ends TLS with the server's certificate and forwards the traffic to the server on `127.0.0.1`. The server never listens on the network. The phone port is in the table above.

The front keeps running when you quit the app, so a phone still reaches the server. **Quit and stop the server** stops it too. The front announces itself on the local network as `_ironpet._tcp`, with the computer's name, so the iPhone lists this computer under **Pair with another server** and finds it again after its address changes. The announcement holds the name, the port and the server's node id, and nothing secret. The iPhone still needs your approval on the server. On a Mac, macOS asks once whether the app may use the local network.

To pair a phone, give the app the pairing link the host printed. It prints the link for the phone, with this computer's address, the phone port and the certificate's fingerprint:

```
ironpet --phone-link "ironpet://pair?u=http%3A%2F%2F127.0.0.1%3A47380&c=..."
ironpet://pair?u=https%3A%2F%2F192.168.1.20%3A47382&c=...&f=...
```

Open that link on the iPhone, or turn it into a QR code. `IRONPET_LAN_HOST` replaces the address when the PC has several. Windows Defender Firewall asks once whether to allow the app on private networks, and a Mac with its firewall on asks once for `ironpet-front`. Allow it, or the phone times out.

Without a display, run `ironpet-front` instead of the app. It is the same front: `ironpet-front [--tls-folder DIR] [--host-port N] [--listen ADDR:PORT]` prints `front listening addr=... fingerprint=...` and runs until you stop it, and `ironpet-front link <link>` prints the phone link.

## Allowing a device

A phone or a desktop app that sends a valid pairing code is let in at once. The host prints a line with its id, and you can type `remove <id>` on the host's standard input to take it out again. A Mac that pairs with a link, and a device that asks to pair without a code, still prints a request, and you type `allow <id>` or `deny <id>`. `--auto-allow` skips that question, and the host refuses to start with it when `--bind` names a network address. Use it only for a test on one machine.

### A desktop app or phone on another computer

The desktop app on the same computer as the host can change its settings, prompts, writing rules and automations. A desktop app or a phone on another computer has the same access from the moment it pairs with a valid code. It also reads screen text, runs commands and changes files, and approves what waits for approval. There is no switch for it. To take the access away, remove the device: type `remove <id>` on the host, or press **Revoke** in **Settings → Devices** of the desktop app or the Mac app. A watch and a Mac that syncs with the host do not get this access, and a call of theirs is refused with `desktop_only`. The pairing link for a phone, Revoke all and rotate, and pairing the host with another Mac stay on the host's own computer.

## Agents

The host starts agent CLIs the way the Mac app does, through ACP. It finds them on `PATH`, including `.exe` and `.cmd` files, and it does not read a login shell. Claude Code and Codex need Node 22 or newer, because ironpet drives them through its bundled adapters. The host tries every `node` on `PATH` in order and uses the first that is new enough. When there is none, the chat of a paired Windows app offers to download Node.js (`node-v24.22.1-win-x64.zip` from nodejs.org, 38 MB, 94 MB once unpacked). The host checks the download against the published SHA-256 and keeps only `node.exe` in its `runtime` folder. When a step fails, the chat shows the reason, the Install button stays, and `host.err.log` gets a line.

### Composio tools

While you are signed in to Composio, the host gives its agents Composio's tools through ironpet's own MCP server, the way the Mac app does. Every agent session gets one MCP entry, which runs `IronPetHost mcp`. That bridge posts to a second listener the host opens on a free port of `127.0.0.1`, which serves the MCP routes only. The host writes the port to `port` (it leaves the file alone when it names a port that answers, as when the Mac app shares the folder, and removes it on exit only while it holds the host's own port) and a random token to `token` in its data folder, and the listener answers 401 to a request without the token. The host lists Composio's tools there and passes each call to Composio with the credential it holds, so no agent session is given the credential, and it is in no process argument. Anyone who can read the data folder's `token` file can call these tools. On Windows the file inherits the folder's access list, which is the current user's profile. On macOS and Linux the host creates it with mode 0600.

## Shell commands in automations

A Windows machine has no `sh`. A shell source or shell action in an automation runs with `cmd.exe /d /s /c`, so write it in cmd syntax. PowerShell is not used. Poll and stream automations run the same way.

On Windows, stopping a stream ends the shell process but not a program it started, because the host has no process groups.

## Port, lock and agent processes

The port is `--port`, else the `IRONPET_PORT` environment variable, else `remote.port` from `config.json`. The host retries a busy port for 10 seconds, then exits with the reason. When the host starts without `--name`, it names itself from `remote.machineName`, or from the computer name, and makes no network lookup of its own.

On macOS and Linux the host takes `instance.lock` in the data folder before it opens anything, and exits with status 3 when another ironpet holds it. The Mac app takes the same lock, so the server and the Mac app never run on one data folder at once. On Windows the lock does nothing yet, and there is no Mac app there.

Two more exit statuses mean the data folder is not safe to open. Status 4 means the backup the server makes before it first opens a Mac folder failed, and the folder is unchanged. Status 5 means the data is newer than this build knows, so update the app. The desktop app shows a window for each. [Switch from the Mac app](/docs/switch-from-the-mac-app/) describes the backup.

The host records each agent process group in `agent-groups.json` and stops them on quit or SIGTERM. After a crash the next start stops the groups the dead host left. Windows has no process groups here, so on Windows this does nothing.
