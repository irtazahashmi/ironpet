---
title: Chat
description: Talk to Cursor, Claude Code, Codex and other agents through your pet, and approve what they do.
section: Features
order: 5
---

Press <kbd>⌥⌘G</kbd> or click your pet to open the ironpet window on Chat. The chat talks to a coding agent over the [Agent Client Protocol](https://agentclientprotocol.com) (ACP) in your current project, using the agent's own sign-in.

## Which agents

Chat works with Cursor, Claude Code, Codex, Gemini CLI, OpenCode and any other agent from the [ACP registry](https://github.com/agentclientprotocol/registry) that you have installed. ironpet starts the agent from your own install, for example `cursor-agent acp` or `gemini --acp`. Claude Code, Codex and Pi have no ACP mode of their own, so ironpet runs a small bundled adapter on your Node 22 or newer, which drives your installed `claude`, `codex` or `pi`.

If an agent says you need to sign in, ironpet shows a button. For an agent that signs in over ACP it starts the sign-in there, and for a terminal sign-in it opens Terminal with the command the agent gave.

## Claude Code with a Claude subscription (no API key)

If you already have a Claude Pro, Max or Team subscription — for example, through **Claude Desktop** — you can use ironpet Chat with no API key and no manual terminal setup.

- **One-click setup.** Pick **Claude Code (Claude subscription)** in onboarding (preselected automatically when Claude Desktop is installed and no coding agent is found), switch to **Claude Code** in the chat's agent picker, or open Settings → General → **Claude Code (Claude subscription)**.
- **Verified download.** If `claude` is not already on your `PATH`, ironpet shows the source and size and asks before it downloads Anthropic's official native binary from `downloads.claude.ai/claude-code-releases`, checks it against the published SHA-256 `manifest.json`, and keeps it in `~/.ironpet/agents/claude`. If your Mac has no Node 22 or newer, it also downloads Bun into `~/.ironpet/runtime`. If you already installed `claude` yourself (or set a path in Settings → General → Agent programs), ironpet keeps using yours.
- **Browser sign-in.** Click **Sign in with Claude** to sign in through your browser on `claude.ai` (`claude auth login --claudeai`). ironpet never sees or stores your OAuth tokens or cookies. A **Sign in in Terminal** link is available as a fallback.
- **Updates.** For ironpet's managed copy, ironpet checks `downloads.claude.ai/claude-code-releases/stable` once a day when it starts and installs updates in the background after verifying SHA-256. A failed checksum leaves the working build untouched.

## The built-in agent

A Mac with no coding agent can still use chat. Pick **Built-in agent** in the agent list, or open Settings → General → Built-in agent. ironpet downloads Pi, an open source coding agent (github.com/badlogic/pi-mono), and runs it for you. You install nothing yourself and need no terminal, Node or Homebrew.

- **Download.** The first time you use it, ironpet shows the size (about 90 MB, or about 50 MB when your Mac already has Node 20 or newer) and asks before it downloads. It fetches the release for your Mac's chip, checks it against the SHA-256 the release publishes, and unpacks it into `~/.ironpet/agents/builtin`. If the checksum does not match, ironpet refuses the file, deletes it and offers **Try again**. If the Mac is offline, the card says so and offers **Try again**, or you can pick another agent from the list.
- **Updates.** ironpet looks for a newer Pi release once a day when it starts and installs it in the background. A download that fails its checksum leaves the working build in place.
- **Model provider, API key, or ChatGPT sign-in.** Choose Anthropic, OpenAI or OpenRouter in Settings → General → Built-in agent (or during onboarding). For OpenAI, you can either paste an API key or click **Sign in with ChatGPT** to use your ChatGPT Plus or Pro subscription (covers chat, meeting summaries, background jobs, and automations). For Anthropic, Claude Max and Ultra plans include monthly API credits usable with a Console API key (`https://platform.claude.com/settings/keys`). API keys and ChatGPT OAuth tokens are stored only in the Keychain (item `ironpet.builtin-agent`), never in a file, and reach Pi through an environment variable when a chat starts. Once a key is saved, the field shows it masked (its prefix and last 4 characters) with Replace and Remove buttons. Remove asks first.
- **Tools.** It gets the same ironpet tools as other agents: memory, tasks, automations, the screen and connected apps.
- **Apart from your own Pi.** Its settings, sessions and program live under `~/.ironpet/agents/builtin`. It never reads or changes `~/.pi`, and a Pi you installed never sees the built-in agent's files.

Signing in with a subscription instead of an API key is not supported, and the built-in agent does not run on the iPhone.

## Picking an agent, a model and a project

The chat has an agent picker and a model picker. The models come from the agent. ironpet detects the project folder you're working in. When you open the chat from an app that isn't about code, such as a browser or Slack, your pet asks which project the question is about, or you can pick **No project** for a general question. Work that isn't about code runs in `~/.ironpet/scratch`.

### A separate model for voice

The chat settings also have a **Voice model** picker, with the same models as the chat model plus **Same as chat** (the default). A message you say runs on the voice model: voice mode, a voice note or dictation sent to the chat, and a message you speak on the iPhone. A typed message runs on the chat model. Use it to answer spoken questions on a fast model such as Haiku while typed work stays on a stronger one such as Opus.

Both kinds of message stay in one conversation, so the agent sees the spoken exchange when you type next. Only the model changes from turn to turn. When a turn runs on the voice model, the message shows "Answered by" and the model's name. A turn on the chat model shows nothing extra. The picker is disabled for an agent that does not list its models, because ironpet cannot switch it between turns. A change applies to the next spoken message, with no restart. Switching the agent clears the voice model, since model names belong to one agent.

A spoken message sent while a typed turn runs waits for that turn to end instead of joining it, because a running turn cannot change model.

With several pets on, each pet runs its own chat, and the chat header switches between them. See [Pets](/docs/pets/).

## Approvals

File edits and shell commands wait for **Allow** or **Deny** whenever the agent asks for permission. The card appears in the chat, or right in your pet's bubble when the chat is closed. <kbd>⌘↩</kbd> allows.

ironpet adds no rules of its own. Whatever the agent asks about shows up as a card with the agent's own options, such as allow once, allow always or approve a plan. ironpet answers none of them itself.

Each card is an ACP `session/request_permission` request that you answer. An agent that never sends one runs its tools without a card, and ironpet can't change that. For example, `cursor-agent acp` runs commands on its own allow-list without asking, and asks for nothing at all when set to Run Everything. Check each agent's own permission settings before you rely on the cards. See [Privacy](/docs/privacy/).

## Modes

The chat's **Mode** picker lists the permission modes the agent itself offers. For Claude Code that's default, plan, acceptEdits, auto and bypassPermissions, for example. The chat starts in the mode you configured in that agent and remembers your pick per agent. ironpet adds no modes. An agent that offers no modes shows no picker.

## Steering and the queue

While a turn is running, a message you type goes into that turn when the agent supports steering. Otherwise it waits in the queue until the turn ends. **Stop** cancels the turn (ACP `session/cancel`).

## Saved chats

Chats are saved in `~/.ironpet/threads` and can be reopened from **Previous chats**. Reopening a long chat shows its newest messages first and loads older ones as you scroll up. Find (Cmd-F) counts matches in the whole chat, not only the loaded part, and stepping to an older match loads the messages down to it. Reopening one loads the agent's own session again (ACP `session/load`). The agent process stays alive between messages. The chat that was open when the app quit reopens at launch.

## Chats from your other devices

When this Mac is paired with other Macs or phones (see [Server with server](/docs/iphone/#server-with-server)), every chat on any of them syncs to every device. Each chat belongs to the device that runs it, and only that device's agent answers in it.

- **Where they show.** **Previous chats** in agent 1's chat window lists this Mac's chats and the chats synced from the other devices, newest first. The chat of another pet, picked in the sidebar, lists only its own.
- **The device label.** The chat that is open on each device right now shows that device's icon and name on the right of its row. The header of an open chat from another device names that device. A device that is not paired with this Mac, such as a phone paired only with your other Mac, is labelled with the name it gave itself, once its chats have come through.
- **Chatting in another Mac's chat.** While the Mac that runs the chat is paired with this one and reachable (it synced in the last 2 minutes), you type as usual. The message goes to that Mac, which opens the chat and has its agent answer there, and the reply streams into your window. On both Macs the message is marked with this Mac's name. If that Mac is in the middle of a turn, your message waits and goes as soon as the turn ends. **Stop** stops the turn on that Mac. You can't attach files there.
- **Read-only chats.** A note above the input says why you can't send, and **New chat** starts a chat on this Mac:
  - A chat that runs on a phone: "This chat runs on <iPhone>. Continue it there." A phone has no server, so nothing can send into its chats.
  - A Mac that has not synced for over 2 minutes: "<Mac> is unreachable since <time>. This chat is read-only."
  - A device that is not paired with this Mac: "<device> is not paired with this Mac. This chat is read-only." Messages are never relayed through another Mac.
  - A paired Mac that this Mac has not reached yet: "<Mac> has not been reached yet. This chat is read-only."
  - A Mac reached in the last 2 minutes that has not given this Mac a token yet: "<Mac> has not given this Mac access to its chats yet. This chat is read-only until the two sync." This happens right after you pair two Macs, until their next sync. While **Settings → Devices** shows **Keychain access needed**, this Mac cannot read the token of a Mac it paired to. That Mac's chats show this note, then the unreachable note once 2 minutes have passed since the last sync. Press **Allow Keychain access** to chat in them again.
  - A Mac that stopped being available at the moment this Mac started to chat with it: "<Mac> cannot be reached from this Mac now. This chat is read-only." The chat checks again within 10 seconds, then shows one of the notes above or lets you send.
- **Images.** A screenshot stays on the device that took it. Another device loads it from there when you open the chat and that device is reachable. Otherwise a placeholder says "The image is on <device>."
- **Tool steps.** A tool step that ran on another device than the one that runs the chat says "Ran on <device name>" at the right of its row. Steps that ran on the chat's own device have no label, and neither do steps saved before IronPet recorded where they ran. Which tools another device offers, and what happens when it is off, is in [Tools across devices](/docs/iphone/#tools-across-devices).
- **Deleting.** Only the device that runs a chat can delete it, and the delete reaches every device. **Delete a chat** lists only this Mac's chats.
- **What syncs.** The title, the messages, and the final text of each reply, once. A reply that is still streaming reaches the other devices when it is finished; only a Mac or phone chatting in that chat sees it stream. Each device also syncs its name and which chat it has open.

## Attachments and context

- Opening chat with text selected in another app attaches that selection as a removable chip, when Accessibility is already allowed.
- <kbd>⇧⌥⌘G</kbd> and <kbd>⌃⌥⌘G</kbd> open a chat with a screenshot attached. See [Screen help](/docs/screen/).
- Hold <kbd>fn</kbd> with [Wispr Flow](https://wisprflow.ai) while the chat is open, and the dictation is sent automatically. With voice notes on, use the microphone beside the input for a voice note, the waveform inside the input for voice mode, or press <kbd>⌃⇧V</kbd> to talk to the chat. Right-click one of your messages and choose **Correct a word** to fix a misheard term and add it to your word list. See [Voice](/docs/voice/).
- A paste over 4000 characters or 60 lines becomes a `pasted-text.txt` attachment instead of staying in the input. Both limits are in Settings → General.

## Widgets

A widget is a small interface the agent draws under one of its replies, such as a table you can sort, a chart with a range picker or a list with buttons. The agent draws one when a view says more than text would. The reply keeps its text, which is what Copy, Read Aloud and the other clients use.

- A toggle, picker, text field or sort control changes the widget on the spot. That sends no message and starts no turn.
- A button may send a message. When it does, the text appears in the chat as your own message and the agent answers it, or it waits in the queue while the agent is busy.
- A button may open a web link in your browser. Only `http` and `https` links open.
- If a click fails, a short note appears under the widget for a few seconds.
- A widget is saved with the chat, so it is still there when you reopen the thread.

A widget cannot run commands, use the network or read ironpet data. It runs as a script on your Mac with no capabilities, and the only things it can do besides drawing are to send a message as you and to open a web link. It cannot ask for a password.

The iPhone, the desktop app and any client that does not draw widgets yet show the text version of the reply.

Claude Code may ask once before the first widget, because showing one is an ironpet tool call. Choose **Allow always** to stop it asking.

## Long chats

Claude Code keeps every session in one file that only grows. When that file passes 50 MB and the chat is idle, ironpet asks the old session for a short summary and continues in a fresh agent session. The chat stays one thread, with one line saying a fresh session started. Other agents are not rolled over. See `chat.sessionRolloverMB` in [Configuration](/docs/configuration/).

## MCP servers

Your pet's chat can use the MCP servers you have in Cursor (`~/.cursor/mcp.json`). The Cursor CLI stores MCP sign-ins per folder, so normally you sign in with `cursor-agent mcp login <name>` in each project.

Turn on right-click → Integrations → **Share MCP sign-ins across folders** to sign in once. Your pet then copies your sign-ins into whichever folder a chat runs in. It's off by default because it copies OAuth tokens; see [SECURITY.md](https://github.com/irtazahashmi/ironpet/blob/main/SECURITY.md).

Read-only MCP tools (`get…`, `list…`, `search…`, `find…`) run freely. Any other MCP tool waits for **Allow / Deny**, and whatever the agent asks about shows a card.

## Using ironpet's tools from another agent

ironpet's chat agents get MCP tools for automations, the Inbox, memory and more. To add them to another agent, for example Claude Code, run:

```bash
claude mcp add ironpet -- /Applications/IronPet.app/Contents/MacOS/IronPet mcp
```

Other agents take the same command and argument in their MCP settings. ironpet doesn't edit their config files.

## Background work and jobs

When the chat's agent spawns background work — subagents, background shells, monitors, workflows, or ironpet [background jobs](/docs/automations/#background-jobs) — a pill appears centered above the chat input showing how many are running, waiting for approval, or failed. It stays hidden while nothing needs attention.

Click the pill to open the **Background work** list (a popover on Mac and in the desktop app, a sheet on iPhone):

- Click a row to expand its progress, recent steps, or the last 40 lines of a shell or monitor's output file (with a button to open the file).
- Stop a running shell, workflow or background job directly from its row. Subagents and monitors can't be stopped from the list.
- Finished rows disappear 10 seconds after they end (or when you close the list); unseen failures stay until you open the list. **Clear finished** removes completed, stopped and failed rows at once.

For larger work you want to hand off cleanly — such as "fix the flaky login test in ironpet" — the chat agent can start a dedicated background job instead of running it inline in the chat. See [Automations](/docs/automations/#background-jobs).
