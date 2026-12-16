---
title: Alerts
description: Opt-in alerts for your pull requests, CI runs and Sentry issues, with a button to ask your pet about each one.
section: Features
order: 6
---

Alerts tell you when your PRs, CI runs or Sentry issues change. They're off by default. Once set up, open alerts show in the Alerts section of the ironpet window and drive your pet's mood and badge.

Each alert has two buttons: **Open** goes to the PR, run or issue, and **Ask** (with your pet's name) starts a chat to investigate it.

## GitHub alerts

GitHub alerts need the `gh` CLI, signed in. Turn them on by asking your agent:

- Ask your agent for them: ironpet window → Automations → **New automation…**

A GitHub alert can poll every host `gh` is logged in to for:

- your PRs' CI failing or passing,
- approvals,
- changes requested,
- new review requests.

## Sentry alerts

Run the setup script from the repository:

```bash
./scripts/configure_sentry.sh
```

It asks for your Sentry host, org, projects and an auth token with the `event:read` and `project:read` scopes. It checks the token, stores it in the Keychain, and saves the rest in `~/.ironpet/sentry.json`.

A Sentry alert watches new and escalating issues, using the host and org from `~/.ironpet/sentry.json` and the token in the Keychain. Alerts poll Sentry's REST API, which is cheap and exact. **Ask** on an alert then investigates through the Sentry MCP.

## Alerts are automations

PR, CI and Sentry alerts are ordinary script automations. You can read and change them in `~/.ironpet/automations.json`, pause them, or ask your pet to adjust them. See [Automations](/docs/automations/).

## Automation health

ironpet raises its own alert when an enabled automation has not started for more than twice its interval, for example after a script run got stuck. The alert is labelled "Automation health" and clears when the automation runs again. See [Overdue automations](/docs/automations/#overdue-automations).

## On your iPhone

The iPhone's Alerts screen (More → Alerts) lists the open alerts of the Mac it is paired with. They sync to the phone like the Inbox does, so the screen shows them when the Mac is off or out of reach, with the "Can't reach your Mac" bar and the time of the last sync. The phone keeps at most the 50 newest alerts, the number the Mac keeps. The phone gets what a row draws: the label, title, subtitle, link, mood, time and whether Ask is offered. It does not get an alert's full text or the prompt behind Ask. **Dismiss** and **Dismiss all** work without the Mac: the alert goes from the phone at once and from the Mac at the next sync, and an alert the same automation raises again shows again. Dismissing the alert of a permission request refuses that request on the Mac, as dismissing it on the Mac does. A Mac on an older version sends no alerts, so the phone shows none for it. **Ask** needs the Mac. Without it the screen says so.
