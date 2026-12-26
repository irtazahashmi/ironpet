---
title: Connect apps
description: Sign in to Composio once, then connect Gmail, Calendar, Slack and any of 2,580 other apps for every agent to use.
section: Features
order: 20
---

**Settings → Connect apps** links your agents to the apps you use through [Composio](https://composio.dev). The Windows and Linux app has the same page. Connecting an app needs the Composio sign-in below.

## Signing in

Press **Sign up or sign in with Composio**. Your browser opens Composio's page, where you can sign in or create an account. When you finish, IronPet shows you as signed in. There is nothing to copy or paste, and IronPet runs no server in between.

The sign-in is kept in the Keychain (`ironpet.composio`) and renewed on its own, so it still works after a restart. **Sign out** deletes it, and agents started afterwards cannot reach Composio.

If you prefer your own Composio API key, pick one in the **Use my own API key** drop-down, or choose **Add new key…** to save one. See [API keys](/docs/api-keys/).

## Connecting an app

Below the Composio account, the page shows 41 popular apps in eight groups: Email and calendar, Chat and meetings, Docs and files, Projects and tasks, Developer tools, Design, Sales, support and payments, and Social and video. Each tile has the app's icon, one line on what an agent can do there, and a **Connect**, **Connected** or **Disconnect** control. Each group shows six tiles. **View all** opens the rest, and the group buttons above the grid show one group at a time.

Press **Connect**. IronPet first asks Composio whether the app is already connected. If it is, the tile shows **Connected** and nothing opens. If not, your browser opens Composio's page, where you approve the app. When you come back to IronPet the tile changes to **Connected**, with no restart. While the page is open IronPet also checks every few seconds for up to three minutes.

Without a Composio sign-in the page still lists the apps. **Connect** then shows a prompt to sign in and opens nothing.

## Search

The search field covers all 2,580 apps Composio offers. It matches the app's name and its Composio name, puts names that start with your text first, and shows up to 50 results. The list of apps is part of IronPet, so searching sends nothing to Composio, and an app without a bundled icon shows its first letter.

Some apps need more than a click. Before you press **Connect**, a result can say:

- **Needs an API key.** Composio asks for a key from that app when you connect.
- **Needs your own OAuth app.** Composio has no sign-in of its own for this app, so you register one with the app's provider.
- **Sign-in may need extra steps.** The app uses a sign-in that registers a client on the fly, and some of them ask for more than one approval.

Apps with a plain browser sign-in show no mark.

## Connected apps

The **N connected** button next to the search field opens the list of connected apps, each with its account (the email Composio shows) and **Disconnect**. An app can have more than one account, and each is listed. An app you connected through a chat appears here too, even when it is not one of the 41.

**Disconnect** removes every account of the app from Composio right away, whether you signed in with the browser or use your own API key. If Composio refuses, IronPet shows its message and opens Composio's page, where connections can be removed by hand.

## Using your apps

Every chat agent, background job and automation session gets three tools for your apps, however many you connect: `apps_search`, `apps_describe` and `apps_call`. They cover apps connected directly, custom servers and Composio, so the agent never needs to know which route an app takes. Ask for what you want, for example "what needs a reply today?", and the agent searches your connected apps for a tool that does it.

When no connected app can do what you ask, the agent says so and, if the app is in the catalogue, shows a **Connect** link under the search. The link opens Settings → Connect apps at that app's connect step. For an app that goes through Composio, the connect link from Composio still appears in the chat. The connect screens show Composio, not IronPet, and Composio stores those connections.

If one of your custom servers is down, the search still answers from your other apps and names the server it could not reach.

## What asks first

IronPet asks before a tool sends, posts, deletes or pays, in chats, background jobs and automations alike, whatever mode the agent runs in. The card names the tool, its app and its arguments, and offers Allow once, Always allow and Deny. Deny tells the agent that you declined and nothing runs. Always allow remembers that one tool of that app and nothing else. Tools of apps connected through Composio offer Allow once and Deny only.

Reading and drafting do not ask. For an app connected directly, a tool the server marks destructive or not read-only asks, unless its name says draft. A tool the server marks read-only runs. With no hints, a name that only reads (`list_issues`, `get_page`) runs, and a name with a changing word such as create, update, edit, set, add, move or archive asks even when it also holds a word like `view` or `list` (`notion-update-view`, `create_list`). Every tool of a custom server asks until you allow it, because IronPet does not trust what a custom server says about itself. The agent's own permission request for `apps_call` is answered by IronPet without a card, so one call never shows two.

Composio's free plan has a monthly limit on tool calls. When you reach it, IronPet shows Composio's message as it is.
