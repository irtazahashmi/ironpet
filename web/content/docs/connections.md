---
title: Connect apps
description: Connect Gmail, Calendar, Slack, Linear and any of 2,580 other apps with your own account, directly or through Composio, and add your own MCP server.
section: Features
order: 20
---

**Settings → Connect apps** links your agents to the apps you use. Every app is in one catalogue and connects with your own account. A tile says **Direct** or **Through Composio** in small text under the app's name.

- **Direct.** IronPet signs in to the app's own server in your browser, and the app issues a sign-in only IronPet holds. Notion, Linear, Jira, Confluence, Sentry, Stripe, Intercom and Canva connect this way. Composio is not involved.
- **Through Composio.** [Composio](https://composio.dev) is a service that holds the access to the app. Gmail, Slack, GitHub and most other apps connect this way, and it needs a Composio sign-in once.

An app that Composio already reports as connected stays **Through Composio**, even when the catalogue would connect it directly, so an update never drops a working connection.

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

In the connected list a custom server can be turned off, edited and removed. When IronPet cannot reach it, the row says why, and the rest of the page keeps working.

## Using your apps

Every chat agent, background job and automation session can use your connected apps. Ask for what you want, for example "what needs a reply today?". IronPet keeps each sign-in in the Keychain and forwards the agents' calls to the app. No agent gets a credential.

If the agent needs an app you have not connected, a link appears in the chat. Press it and the connect step opens.

## What asks first

Actions that send, post, delete or pay ask you before they run in background jobs and automations. Reading and drafting do not. In a chat, your agent's mode decides when it asks, as it does for every tool.

Composio's free plan has a monthly limit on tool calls. When you reach it, IronPet shows Composio's message as it is.
