---
title: Connections
description: Sign in to Composio once and let every agent use Gmail, Calendar, Slack and other apps.
section: Features
order: 20
---

**Settings → Connections** links your agents to the apps you use through [Composio](https://composio.dev). It is off until you sign in.

## Signing in

Press **Sign up or sign in with Composio**. Your browser opens Composio's page, where you can sign in or create an account. When you finish, IronPet shows you as signed in. There is nothing to copy or paste, and IronPet runs no server in between.

The sign-in is kept in the Keychain (`ironpet.composio`) and renewed on its own, so it still works after a restart. **Sign out** deletes it, and agents started afterwards cannot reach Composio.

If you prefer your own Composio API key, pick one in the **Use my own API key** drop-down, or choose **Add new key…** to save one. See [API keys](/docs/api-keys/).

## Using your apps

While you are signed in, every chat agent, background job and automation session gets Composio's tools. Ask for what you want, for example "what needs a reply today?".

If the agent needs an app you have not connected, a link appears in the chat. Approve it in your browser and the agent continues. The connect screens show Composio, not IronPet, and Composio stores the connections. The **Apps** list in Settings shows what is connected and has a **Connect** button for the rest. **Disconnect** removes the connection right away if you use your own Composio API key, and shows an error if Composio refuses. If you signed in with Composio, it opens Composio's page, where connections are removed.

## What asks first

Actions that send, post, delete or pay ask you before they run in background jobs and automations. Reading and drafting do not. In a chat, your agent's mode decides when it asks, as it does for every tool.

Composio's free plan has a monthly limit on tool calls. When you reach it, IronPet shows Composio's message as it is.
