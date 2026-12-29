---
title: Connect apps
description: Connect Gmail, Calendar, Slack, Linear and any of 2,580 other apps with your own account, directly or through Composio, and add your own MCP server.
section: Features
order: 20
---

**Settings → Connect apps** links your agents to the apps you use. Every app is in one catalogue and connects with your own account. A tile says **Direct** or **Through Composio** in small text under the app's name. The Windows and Linux app has the same page. Its host runs the browser sign-ins and keeps every secret, and the app never sees one. When the host runs on another computer and the app has Full control, the sign-in page opens in the browser on your computer. The app catches the browser's return on a port that only your computer can reach and passes it to the host, which finishes the sign-in. Press **Cancel** or wait five minutes to end a sign-in that you did not finish.

- **Direct.** IronPet signs in to the app's own server in your browser, and the app issues a sign-in only IronPet holds. Notion, Linear, Jira, Confluence, Sentry, Stripe, Intercom and Canva connect this way. Composio is not involved.
- **Through Composio.** [Composio](https://composio.dev) is a service that holds the access to the app. Gmail, Slack, GitHub and most other apps connect this way, and it needs a Composio sign-in once.

An app that Composio already reports as connected stays **Through Composio**, even when the catalogue would connect it directly, so an update never drops a working connection.

## This Mac

The **This Mac** section above the apps connects the Calendar and Reminders apps on this Mac. Press **Connect** on a row. If macOS has not been asked yet, it shows its own prompt once, and the row connects only when you allow it. If macOS refused access earlier, nothing is asked, the row says so and **Open System Settings** opens the right pane.

A connected app gives your agents these tools:

- `calendar_events` lists the events in a range, up to 62 days, with times in your time zone. All-day events come with a date.
- `calendar_add` adds an event to a calendar you name, or to the default one.
- `reminders_list` lists open reminders, or completed ones too, from one list or all of them.
- `reminder_add` adds a reminder. A due time also sets an alarm at that time. A due date alone sets no alarm.
- `reminder_done` marks a reminder done.

The tools that add or finish something ask you first, and **Always allow** stops the question for that tool. The two read tools never ask. Agents cannot edit or delete events and cannot delete reminders. Event and reminder text comes from other people, so agents treat it as data and not as instructions.

**Disconnect** removes the app's tools at once and forgets its **Always allow** choices. The macOS permission stays on until you turn it off in System Settings → Privacy & Security. Suggest recording room meetings in Settings → Meetings uses the Calendar permission on its own, and connecting or disconnecting Calendar does not change it.

## Connecting an app

The page shows 41 popular apps in eight groups: Email and calendar, Chat and meetings, Docs and files, Projects and tasks, Developer tools, Design, Sales, support and payments, and Social and video. Each tile has the app's icon, one line on what an agent can do there, and a **Connect**, **Connected** or **Disconnect** control. Each group shows six tiles. **View all** opens the rest, and the group buttons above the grid show one group at a time.

Press **Connect**.

- A direct app opens its own sign-in in your browser. When you approve it, the tile shows **Connected**.
- The first Composio app opens a short step that says what Composio is and that Composio holds the access. **Continue with Composio** opens Composio's sign-in, where you can also create an account. **Use an API key** takes your own Composio key instead. When Composio is signed in, the app's own sign-in page opens on its own. You do not press Connect again.
- Later Composio apps skip the step. IronPet asks Composio whether the app is already connected. If it is, the tile shows **Connected** and nothing opens.

While the app's page is open, IronPet checks every few seconds for up to three minutes, and again when you come back to IronPet.

A **Connect &lt;App&gt;** link in a chat opens Settings on this page and starts the same step for that app.

## Search

The search field covers all 2,580 apps. It matches the app's name and its catalogue name, puts names that start with your text first, and shows up to 50 results. The list of apps is part of IronPet, so searching sends nothing to Composio, and an app without a bundled icon shows its first letter.

Some Composio apps need more than a click. Before you press **Connect**, a result can say:

- **Needs an API key.** Composio asks for a key from that app when you connect.
- **Needs your own OAuth app.** Composio has no sign-in of its own for this app, so you register one with the app's provider.
- **Sign-in may need extra steps.** The app uses a sign-in that registers a client on the fly, and some of them ask for more than one approval.

## Connected apps

The **N connected** button next to the search field opens the connected list. It shows direct apps, Composio apps with each account (the email Composio shows), and your custom servers. An app can have more than one Composio account, and each is listed. An app you connected through a chat appears here too, even when it is not one of the 41.

**Disconnect** on a direct app revokes the sign-in at the app when the app offers that, then deletes it from the Keychain. On a Composio app it removes every account from Composio right away. If Composio refuses, IronPet shows its message and opens Composio's page, where connections can be removed by hand.

### Composio account

While a Composio sign-in or a selected API key is in use, the list ends with a **Composio account** row. It shows the account, the API key picker when a key is used, and **Sign out**. Sign out asks first and names the connected apps that go through Composio, because they stop working until you sign in again. Direct apps and custom servers are not affected. Without a sign-in or a key, the row is not there.

## Custom servers

**Add custom server**, in the header and at the end of the connected list, connects any MCP server. Enter a name and one of these:

- **A server address** (it must start with `https://`) with a browser sign-in, a token, a header name and value, or no sign-in.
- **A local command** with its arguments and environment values.

**Test** connects and lists the tools it found, or shows the error. **Save** stays off until the fields as they are now passed the test. A browser sign-in cannot be tested before it happens, so for that choice the button is **Sign in and save** and the sign-in is the test.

A local command shows its full command line and asks before it first runs. Only you can add one: no agent tool and no remote request can create it. Tokens, header values and environment values are kept in the Keychain (`ironpet.connections`), never in `~/.ironpet/connections.json`.

### Where a local command runs

On the Mac that runs the server, a local command runs on that Mac, as above. In the desktop app (Windows, Linux or macOS) the answer depends on where its server is. When the server is on the same computer, a local command goes to the server and runs there, as on the Mac.

When the desktop app is paired with a server on another computer, a local command you add runs on **this computer**, never on the server. It goes to the group **On this computer** at the end of the page, not to the server's list. The form says "Run this command on this computer?" before its first test, and **Test** starts the command here, lists its tools and stops it again. No switch is needed for that, because you pressed the button. Each server in the group has a name, its full command line, a **Turn on** or **Turn off** button, **Edit**, **Remove**, its state (Starting, Running with its tool count, or Stopped with the reason) and the names of its environment variables. A value is never shown, and a blank field keeps the saved one when you edit.

Nothing in the group runs until you turn on **Connections on this computer** under Settings, Permissions. With that switch on, the agents of the server see the tools of these servers as `<computer>__<server>_<tool>` and call them. The switch is off for every new pairing and only you can turn it on, on this computer. Turning it off, unpairing, switching to another server and quitting stop every one of these servers and the programs they started.

Unlike the custom servers that live on the server, these tools run **with no approval** while the switch is on. The agents choose every argument, and the program runs as your user. Add only commands you trust, and turn the switch off when you do not need it. If a server stops, a call answers that it stopped, with the end of its error output, and a later call asks for a start in the background, at most once a minute. That call answers at once that the server is starting again, and the call after it reaches the server. A server that takes long to start does not hold up the others: its tools appear when it is ready. The agents see at most 100 tools from this computer in all, and the group says how many were left out.

Environment values stay on this computer, in the place that keeps the pairing token: the Keychain on macOS and the Secret Service on Linux. Windows keeps them in a file encrypted for your account, and Linux with no Secret Service running keeps them in a file only your user can read. A line under the group's note says which one is in use. Removing a server deletes its values. A build before this one kept them in `device-connections-secrets.json`, and the app moves them into the store at the first start. If a locked Keychain or Secret Service refuses a read, that server does not start and its row says why. `device-connections.json` holds the names, commands and variable names, and no value. The log under Settings, Permissions has a row for each call with the tool and the server's name, and holds no arguments and no results.

In the connected list a custom server can be turned off, edited and removed. When IronPet cannot reach it, the row says why, and the rest of the page keeps working.

## Using your apps

Every chat agent, background job and automation session gets three tools for your apps, however many you connect: `apps_search`, `apps_describe` and `apps_call`. They cover apps connected directly, custom servers and Composio, so the agent never needs to know which route an app takes. Ask for what you want, for example "what needs a reply today?", and the agent searches your connected apps for a tool that does it.

When no connected app can do what you ask, the agent says so and, if the app is in the catalogue, shows a **Connect** link under the search. The link opens Settings → Connect apps at that app's connect step. For an app that goes through Composio, the connect link from Composio still appears in the chat. The connect screens show Composio, not IronPet, and Composio stores those connections.

If one of your custom servers is down, the search still answers from your other apps and names the server it could not reach. IronPet keeps each sign-in in the Keychain and forwards the agents' calls to the app. No agent gets a credential.

## What asks first

IronPet asks before a tool sends, posts, deletes or pays, in chats, background jobs and automations alike, whatever mode the agent runs in. The card names the tool, its app and its arguments, and offers Allow once, Always allow and Deny. Deny tells the agent that you declined and nothing runs. Always allow remembers that one tool of that app and nothing else. Tools of apps connected through Composio offer Allow once and Deny only.

Reading and drafting do not ask. For an app connected directly, a tool the server marks destructive or not read-only asks, unless its name says draft. A tool the server marks read-only runs. With no hints, a name that only reads (`list_issues`, `get_page`) runs, and a name with a changing word such as create, update, edit, set, add, move or archive asks even when it also holds a word like `view` or `list` (`notion-update-view`, `create_list`). Every tool of a custom server asks until you allow it, because IronPet does not trust what a custom server says about itself. The agent's own permission request for `apps_call` is answered by IronPet without a card, so one call never shows two.

Composio's free plan has a monthly limit on tool calls. When you reach it, IronPet shows Composio's message as it is.
