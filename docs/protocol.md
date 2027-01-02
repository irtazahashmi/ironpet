# ironpet JSON-RPC contract

This document is the contract between IronPetCore and every client of it: the Mac window, the iPhone app, the CLI, and any
out-of-process client. Tests in `Tests/IronPetCoreTests/Contract/` check it against the code, so a method, an event or an error
that the code has and this page lacks fails the build.

Data crosses the boundary, not behaviour. A call takes one plain `Codable` value and returns one, or fails with an `APIError`.
JSON-RPC 2.0 carries those values unchanged.

## Transports

The message format is the same on every transport. Only the framing differs.

| Transport | Who uses it | Framing |
|---|---|---|
| stdio | Local clients that start the host as a child process | Newline-delimited JSON. One message per line, UTF-8, `\n` ends it. A message never contains a raw newline, because JSON escapes it. |
| HTTP | Remote clients | Each method maps to the `/v1` route in its row below. The route's own body and status codes apply, as described in "Differences between RPC and REST". |
| WebSocket | Remote clients that want events | `GET /v1/events` streams the events below. |

Status: the method table and the envelope exist in core PR 11 (`RPCDispatcher` and `JSONRPCRequest` and its siblings in IronPetKit).
Core PR 12 adds the session handshake and serves it on the remote event socket. The stdio host executable comes later, and no other method is
served over a transport yet.

## Envelope

Every message is a JSON-RPC 2.0 object. `jsonrpc` is always `"2.0"`.

```json
{"jsonrpc":"2.0","id":1,"method":"inbox.done","params":{"id":"meeting-1-call"}}
{"jsonrpc":"2.0","id":1,"result":null}
{"jsonrpc":"2.0","id":1,"error":{"code":-32001,"message":"no inbox item \"meeting-1-call\"","data":{"code":"not_found"}}}
{"jsonrpc":"2.0","method":"suggestions.changed","params":{"seq":12,"at":"2026-11-06T21:20:00Z"}}
```

- `id` is a number or a string that the client picks. The response repeats it. A response to a line that could not be read has `"id": null`.
- A method that returns nothing sends `"result": null`. A response has `result` or `error`, never both.
- Keys come out sorted. Dates are ISO 8601 UTC strings with no fractional seconds, such as `2026-11-06T21:20:00Z`. Enums are their raw string, except `AgentStatus`, which is its number.
- `params` is the `Codable` request value. The decoder wants every field that is not optional, so a request type with fields like `includeDone` needs them in `params` even when they are `false`. An omitted optional field means "not given".
- Methods are named `<facade>.<method>`, with the lowerCamel facade property of `IronPetAPI` and the Swift method name.

## Handshake

Implemented in core PR 12. `session.hello` is the first request on a connection:

```json
{"jsonrpc":"2.0","id":1,"method":"session.hello","params":{
  "protocol":1,
  "client":{"name":"ironpet-ios","version":"1.4.0"},
  "lastSeq":120}}
```

| Field | Meaning |
|---|---|
| `protocol` | The contract version the client speaks. This document is version 1. |
| `client.name`, `client.version` | Who is calling, for the access log. |
| `lastSeq` | Optional. The last event `seq` the client saw, so the host can say whether it missed any. |

The result:

```json
{"jsonrpc":"2.0","id":1,"result":{
  "protocol":1,
  "server":{"name":"IronPetCore","version":"1.4.0"},
  "node":{"id":"node_9f3c1e5a07b2c4d8","agent":"agent_default"},
  "session":"b1c0...",
  "capabilities":["agentrecords","agents","alerts","automations","bubbles","chat","inbox","meetings","node","notifications","session","settings","today"],
  "seq":130,
  "gap":false}}
```

`node.id` is the id of the install that answered: `node_` and 16 random hex digits, made once when the database is first opened and kept in
`ironpet.db`, so it is the same after a restart. `node.agent` is the agent the host attributes its changes to. Until the agent registry exists
that is always `agent_default`, which is agent 1 (see `agentrecords`). `node` is absent when the host has no database to keep an id in.

`capabilities` lists the facades this host serves, in name order. It is not what the client can do for the host (see "Clients and capabilities").
`memory` and `screen` appear once the host has attached them. `seq` is the newest event number. `gap` is true when the host no longer held every event
after `lastSeq`, so the client must read each area again. Without `lastSeq`, `gap` is false.

A `protocol` the host does not speak fails with `invalid` and `data: {"code": "invalid", "supported": [1]}`. A failed hello opens no session.

### Over the remote event socket

`GET /v1/events` is the connection of a paired phone. The host opens a session when the WebSocket upgrades, with the device's id and name and the
kind `ios`, and ends it when the socket closes, whatever the reason. The phone may then send `session.hello` as a text frame, and gets the
JSON-RPC response as a text frame between the events. The hello names the program in the session it already has, so it does not open a second
one. A phone that never sends it still has a session and still gets the frames it got before. The socket takes no other method: any other
request gets `Method not found`, and a frame longer than 16 KiB closes the socket.

A phone also sends a chat message as a text frame, so a typed message needs no HTTPS request. The Mac announces this in its first frame,
`{"kind":"hello","seq":n,"capabilities":["chat.send"]}`. A phone does not send the frame to a Mac whose hello lacks the capability, and uses
`POST /v1/chat/current/messages` instead.

The frames are:

- Phone to Mac: `{"kind":"chat.send","client_id":"<UUID the phone made>","text":"...","reply":{"item_id","selection_text"?}?,"spoken"?,"voice_input"?,"agent_id"?,"thread_id"?}`. `voice_input` is true when the user dictated the text, and the Mac adds the spoken marker for the agent (see SPEC.md, "Spoken marker").
  `agent_id` names the agent whose open chat takes the message, agent 1 when it is left out. `thread_id` sends it into that session instead,
  as `POST /v1/chat/threads/:id/messages` does (see "Sessions by id").
- Mac to phone, taken: `{"kind":"chat.ack","client_id","outcome","item_id"?,"seq","thread_id"?}`, where `outcome` is the same word `POST /v1/chat/current/messages` returns.
- Mac to phone, refused: `{"kind":"chat.nack","client_id","code","message"}`, for a bad `client_id`, an empty text, an unknown agent, or a
  session that is busy (`conflict`), unknown (`not_found`) or another device's (`read_only`). The message was not sent.

`item_id` is the new user message, and is absent when the message waits in the queue. `seq` is the event bus position when the Mac took
the message. The Mac keeps the last 512 acks for each device by `client_id`. A second `chat.send` with the same id, or `POST
/v1/chat/current/messages` with `client_id` in its body, returns the first outcome and creates no message. A refused send is not kept, so
its retry runs again. Attachments still go through `POST /v1/uploads` and the HTTPS send.

A message the phone could not send for lack of a connection waits on the phone and goes out after the next `connected`, `resumed` or `resync`, in order. A voice message recorded offline, or sent while photos are staged in the composer, does not use `voice.start` with `mode: "send"`. The phone sends `voice.start` with `mode: "draft"`, the saved audio frames and `voice.end`, the Mac answers `voice.transcript` and adds nothing to the chat, and the phone then sends the text, with its photos, as one message whose `client_id` is the voice stream id. Transcribing twice has no effect on the chat, and the ledger above makes the send once, so a replay after a lost reply creates no second message. No new frame or capability is involved, so an older Mac takes the same stream.

A phone that reconnects resumes from the last event it applied. It saves the highest event `seq` it applied, and the `epoch` of the Mac
launch that numbered it, on the phone. `GET /v1/events?since=<seq>&epoch=<epoch>` sends them back. The Mac's hello is
`{"kind":"hello","seq":n,"epoch":"<id of this launch>","capabilities":["chat.send","events.resume"]}`, and `events.resume` means the Mac answers a
`since` in one of two ways:

- It replays every event above `since` in order, with no throttling, then sends `{"kind":"resumed","seq":n,"replayed":k}`, and the live stream follows. The phone reads nothing again.
- It sends `{"kind":"resync","seq":n}` and no events when `since` is below the oldest event it still holds, above its newest event, or `epoch` is not its own. The phone reads each area once and goes on from `seq`.

The Mac holds the last 4,000 events (`APIEventBus.capacity`), which covers a gap of more than an hour at 46 events a minute, and an event merged into a newer one for the same message does not count as lost.
It logs `events resume_from=K replayed=N` or `events resume_from=K too_old=true`, with no device or message text. The phone forgets the saved pair when it unpairs or pairs again. A phone sends no `since` on its
first connection, and a Mac whose hello lacks `events.resume` sends neither `resumed` nor `resync` after a replay, so the phone reads everything again
on every connect, as it did before. The queued messages of the outbox below go out after `resumed` or `resync`, so the replayed events are
applied first.

A phone that cannot reach the Mac keeps a typed message in an outbox in its own container and sends it after the next `hello` (after `resumed` or `resync` on a Mac that resumes), oldest
first, one at a time, each after the Mac answered the one before. A message waits at most 24 hours, and the outbox holds at most 100.
An older or refused message shows Retry and is not sent on its own. Each resend carries the `client_id` the message was made with, so
the 512-entry window above covers it. A message waits when the request fails in transport or the relay answers 502, 503 or 504, which means it could not reach the Mac. Any other status comes from the Mac and fails the message with Retry. Messages with attachments wait too, with their files, and upload again when they are sent.

### Over stdio

A host with no session of its own opens one when it gets `session.hello`. The stdio host executable comes after core PR 12, so no stdio client
exists yet.

## Clients and capabilities

Each connected client has a `ClientSession`, a plain value:

| Field | Meaning |
|---|---|
| `id` | The session's own id, new for each connection. |
| `deviceID` | The paired device's id. The app that hosts the core is `local`. |
| `name` | The device's name. |
| `kind` | `mac`, `ios`, `cli` or `windows`. `mac` and `windows` are desktop clients. |
| `capabilities` | Sorted names of what the client does when the host asks. |
| `lastInputAt` | When the person last used the client's keyboard or mouse. Absent when the client does not say. |
| `connectedAt` | When the session started. |
| `subscriptions` | Event names the client wants. Empty means every event. |
| `connection` | `inProcess` for the hosting app, `remote` for a device on a socket. |
| `client` | The program and version from `session.hello`, once sent. |

The hosting Mac app is a session from launch, with kind `mac`. Its capabilities are one for each platform adapter that is real: `screen` for screen capture, `presence`
for idle and lock, `secrets`, `processes`, `log`, `appInfo`, `clock`, `meetings`, `speech`, `petAssets`, `files`, `openURL`, `audio` and `permissions`, plus `desktop` once the desktop tools exist. An adapter
that is `Unsupported` adds nothing. A paired iPhone is a session of kind `ios` with no capabilities, for as long as its event socket is open.

The host sends its own requests to clients through `CapabilityRouter`, and only to a client that advertises the capability. With none connected it fails with
`unsupported` (-32006), naming the capability and the platform. Which client gets the request:

1. A client of the chat turn's origin device that advertises the capability. `ChatOrigin` carries the device id as `device`.
2. Otherwise the desktop client that advertises it and was active most recently, by `lastInputAt`, else by `connectedAt`.
3. Otherwise, or when two desktop clients are equally recent, the router returns the candidates and sends nothing. The caller asks the user which one they mean.
   Nothing is guessed.

"My screen" is this rule with the `screen` capability. A phone has none, so a chat turn from a phone means the most recent desktop.

The idle time that automations and the welcome-back summary read is the most recent `lastInputAt` of any desktop client. Lock, wake and microphone state stay with the machine they
describe.

## Errors

A failed call returns `error` with `code`, `message` and `data`. `message` is for a person. A client branches on `code`.

| JSON-RPC code | Name | When | `data` |
|---|---|---|---|
| -32700 | Parse error | The line is not JSON. `id` is `null`. | none |
| -32600 | Invalid request | The line is JSON but not a request, or `jsonrpc` is not `"2.0"`. | none |
| -32601 | Method not found | No such method. | `{"method": "<name>"}` |
| -32602 | Invalid params | `params` does not decode as the request type. | `{"field": "<path>"}`, such as `title` or `links[0].url` |
| -32001 | `not_found` | The id in the request names nothing. | `{"code": "not_found"}` |
| -32002 | `invalid` | A field is missing, out of range or not allowed. | `{"code": "invalid"}` |
| -32003 | `conflict` | The request is valid but the current state refuses it. | `{"code": "conflict"}` |
| -32004 | `unavailable` | The part of the app that serves the call is off, missing a permission or not running. | `{"code": "unavailable"}` |
| -32005 | `failed` | Anything else. A store error that is not an `APIError` also lands here. | `{"code": "failed"}` |
| -32006 | `unsupported` | No connected client advertises the capability the call needs, such as a screenshot when only a phone is connected. | `{"code": "unsupported", "capability": "<name>", "platform": "<name>"}` |

The six codes from -32001 to -32006 are `APIError.Code`. The REST routes answer `unsupported` with status 501. `data.code` repeats the `APIError` name, which is the string the Swift API and the REST
routes use. An `error` for a call that failed in Swift has the same `message` as the `APIError` the Swift caller sees.

## Events

The host sends one notification for each `APIEvent`. The method is the event name. A notification has no `id` and gets no answer.

```json
{"jsonrpc":"2.0","method":"chat.item","params":{"seq":412,"at":"2026-11-06T21:20:00Z","id":"7C0D..."}}
```

`params` holds `seq`, `at`, and `id` when one thing changed. An event carries no text of the user's. The client reads the area again with
the method in the last column. `seq` counts up from 1 for the life of the app. The host keeps the last 4,000 events, and keeps only the newest `chat.item` and `chat.state`
event for each id.

| Notification | Sent when | Read again with |
|---|---|---|
| `suggestions.changed` | An inbox item was added or removed. | `inbox.list` |
| `chat.item` | One chat message was added or changed. `id` is the message. | `chat.messages` |
| `chat.state` | The chat's running state, queue, approvals, forms or draft changed. | `chat.status`, `chat.snapshot` |
| `agents.changed` | An agent session started, changed or ended. | `agents.list` |
| `alerts.changed` | An alert was added or dismissed. | `alerts.list` |
| `bubble.shown` | The pet shows a bubble. `id` is the bubble. | `bubbles.list` |
| `bubble.dismissed` | A bubble went away. | `bubbles.list` |
| `notifications.changed` | The notification log changed. | `notifications.list` |
| `automations.changed` | An automation was added, changed or removed. | `automations.list` |
| `automation.needsApproval` | An automation waits for Approve. `id` is the automation. No buttons are sent. | `automations.get`, then `automations.approve` or `automations.reject` |
| `dashboards.changed` | A dashboard was added, edited, approved, removed or fed new data. `id` is the dashboard. | `dashboards.list`, `dashboards.view` |
| `desktop_agent.changed` | The voice agent's avatar, card or marker changed. `id` is the revision of the new view. The event has no text. | `GET /v1/desktop-agent` (the desktop app on the server's own computer only) |
| `meetings.changed` | A meeting was recorded, changed or deleted. | `meetings.list` |
| `settings.changed` | `config.json` changed. | `settings.get` |
| `pet.mood` | The pet's mood or badge changed. | `pet.state` (not yet on the wire, `GET /v1/pet`) |
| `pet.trick` | A client asked the pet for a trick on a server with no pet window. `id` is the trick's name, `agentId` the pet (left out for agent 1's). A desktop app that shows the pet plays it. The event is not replayed on reconnect, and an app drops one whose `at` is more than 10 s old. | none |
| `assets.changed` | A pet sheet or background changed. | `pet.manifest` (not yet on the wire, `GET /v1/assets/manifest`) |

Over HTTP the same events arrive as JSON objects with `seq`, `at`, `kind` and `id` on the WebSocket at `GET /v1/events`.

## Methods

One section per public facade of `IronPetAPI`. A row is a method a client can call now. Types are the Swift types in `Sources/IronPetCore/API`,
encoded as JSON with the rules in "Envelope".

### `inbox`

The Inbox: action items from meetings, and items that watchers and agents add. The REST routes keep the name `suggestions`.

| Method | Params | Result | REST route |
|---|---|---|---|
| `inbox.add` | `SuggestTaskRequest` | `[TaskSuggestion]` | none |
| `inbox.done` | `ID` | `null` | `POST /v1/suggestions/:id/accept` |
| `inbox.list` | none | `[TaskSuggestion]` | `GET /v1/suggestions` |
| `inbox.remove` | `RemoveSuggestionRequest` | `null` | `POST /v1/suggestions/:id/reject` |
| `inbox.reopen` | `ID` | `TaskSuggestion` | `POST /v1/suggestions/:id/reopen` |
| `inbox.resolve` | `ResolveSuggestionRequest` | `ResolvedSuggestion` | none |
| `inbox.resolvedToday` | none | `[ResolvedSuggestion]` | `GET /v1/suggestions/resolved` |

`inbox.reopen` puts an item that this run of the app marked done back in the list. A delete is final in sync, so the item comes back as a new record with the id `inbox_` and 12 hex digits (the FNV-1a hash of the old id and `/reopen`), the same title, description, due date, labels, sources, created time, link, origin and history notes, and no new note. The old id leaves `inbox.resolvedToday`. After a restart, or for an item done on another device, it fails with the `conflict` error "This task can't be reopened any more." `inbox.resolvedToday` lists the items resolved since local midnight, newest first.

`inbox.add` and `inbox.resolve` have no REST route because the phone does not add or resolve items. `inbox.add` answers with the item the request ended up in: a new item, an item that took the new text because its id was already in the inbox, or an item that gained a source because the draft named it in `sameAs` or carried the same url. It answers `[]` when the id's item is gone or the title is already in the inbox. Every `TaskSuggestion` has `sources`, each `{kind, ref, url?, label?}`, first the source that created it. `ResolveSuggestionRequest` is `{"id", "reason"}`, where `id` is an item id or the id the agent added it under, and `ResolvedSuggestion` keeps the reason, the time and the sources. `RemoveSuggestionRequest` is `{"id", "note"}`, and `note` is optional. There are no `tasks.*` methods: migration 590 dropped the task tables, with no export.

### `alerts`

Open items that deserve a look, such as a failed CI run.

| Method | Params | Result | REST route |
|---|---|---|---|
| `alerts.ask` | `ID` | `null` | `POST /v1/alerts/:id/ask` |
| `alerts.dismiss` | `ID` | `null` | `POST /v1/alerts/:id/dismiss` |
| `alerts.dismissAll` | none | `null` | `POST /v1/alerts/dismiss-all` |
| `alerts.get` | `ID` | `Signal` | none |
| `alerts.list` | none | `[Signal]` | `GET /v1/alerts` |

`alerts.ask` fails with `unavailable` until the host sets the facade's `askHandler`. The in-process host sets it when the chat is open.

### `agents`

Coding-agent sessions ironpet watches.

| Method | Params | Result | REST route |
|---|---|---|---|
| `agents.acknowledge` | `ID` | `null` | `POST /v1/agents/:id/acknowledge` |
| `agents.acknowledgeAll` | none | `null` | none |
| `agents.ask` | `ID` | `null` | `POST /v1/agents/:id/ask` |
| `agents.get` | `ID` | `AgentSession` | `GET /v1/agents/:id` |
| `agents.list` | `AgentScopeRequest` | `[AgentSession]` | `GET /v1/agents` |

`agents.focus` is not an RPC method. It needs a window on the computer that runs the host. The desktop app on that computer asks with `POST /v1/agents/:id/focus` (200 with `{"focused": id}`). Any other device gets 403. A host that cannot open windows (Linux, Windows) answers 503 `unavailable`. On a Mac the host runs the Mac app's code: AppleScript for iTerm2, and URL schemes or commands for the other terminals and editors.

The hook script and the CLI subcommands reach the host through its agent listener on 127.0.0.1, whose port and token are in `~/.ironpet/port` and `~/.ironpet/token`. It answers `POST /event` (the hook script), `GET /status`, `POST /mcp`, and `POST /automations`, `/tasks`, `/inbox`, `/memory` and `/notifications` (the CLI), each with the `X-Ironpet-Token` header and 401 without it. The host installs the agents' hooks at start, as the Mac app does.

`status` is the raw number of `AgentStatus` (0 idle, 1 running, 2 done, 3 failed, 4 needs input, as the Swift enum orders them). `agentId` is the id
of the agent that launched the session. It is left out when no hook said, which is agent 1. See "Agent owners".

### `dashboards`

User-defined dashboards: small apps the pet writes at the user's request. A dashboard is a manifest (title, icon, colour, whether the sidebar icon shows a count, the capabilities it needs) and a script that builds its view from native components. Each has its own storage. The Mac runs every script. `dashboards.view` returns the finished view, a tree of `DashboardNode`, and a dashboard written as a class that extends `Dashboard` keeps one running instance per open dashboard and client, started by the first `dashboards.view` and stopped by `dashboards.close` (a phone sends it when the screen closes or the app goes to the background), and a client reports a tap with `dashboards.click` and the handler id the node named. A class dashboard may define `canGoBack()` and `back(cx)`: the view then carries `can_go_back` (sent only when true), and while it is true a client sends `dashboards.back` for its back gesture instead of leaving the screen. The Mac runs the script's `back(cx)` under the click time limit, answers with a `RemoteDashboardClick` (`error` when the script failed), and the view changes through `dashboards.changed`. An older client ignores the field, and an older Mac never sends it, so no client sends `dashboards.back` to a Mac that lacks the route. A script that calls `await ironpet.confirm(text)` waits for a yes or no: the view then carries `confirm` (`id`, `text`), the client shows a confirmation dialog and answers with `dashboards.answer`, and a question still open when the dashboard closes resolves false. A `textfield` or `search` node names the handler of its change in `action` and of its Return in `submit`, and the client sends the text in `value` (up to 10 000 characters) next to the id. An `image` node carries `url` (only for a host the dashboard may reach) or `path` (relative to the dashboard's folder on the Mac, which a phone cannot read) and its alt text in `text`. A `progress` node carries `fraction` from 0 to 1, or none for the indeterminate form. Capabilities (`run`, `network`, `read`, `write`, `prompt`) are decided with `dashboards.approve` and `dashboards.deny`. A client that shows the request sends the `pending_tokens` of the `RemoteDashboard` it showed as `tokens`. The Mac decides only when that list is exactly what is undecided now, and answers `conflict` otherwise, so an edit that widened the request after it was shown is never approved unseen. The REST routes require `tokens`.

`dashboards.setAppearance` (`PATCH /v1/dashboards/:id`) takes `title`, `icon` and `color`, each optional, and at least one. A `title` is trimmed of whitespace and newlines and must be 1 to 60 characters, else the REST route answers 400. A rename keeps the id, the saved data, the approvals and the host, and the REST route answers the updated `RemoteDashboard`. A `dashboards.update` without a `title` keeps the name.

| Method | Params | Result | REST route |
|---|---|---|---|
| `dashboards.answer` | `DashboardAnswerRequest` | `Bool` | `POST /v1/dashboards/:id/answer` |
| `dashboards.back` | `ID` | `RemoteDashboardClick` | `POST /v1/dashboards/:id/back` |
| `dashboards.approve` | `DashboardDecisionRequest` | `RemoteDashboard` | `POST /v1/dashboards/:id/approve` |
| `dashboards.click` | `DashboardClickRequest` | `RemoteDashboardClick` | `POST /v1/dashboards/:id/click` |
| `dashboards.close` | `ID` | `null` | `POST /v1/dashboards/:id/close` |
| `dashboards.create` | `CreateDashboardRequest` | `RemoteDashboard` | none |
| `dashboards.data` | `ID` | `DashboardData` | none |
| `dashboards.delete` | `ID` | `null` | none |
| `dashboards.deny` | `DashboardDecisionRequest` | `RemoteDashboard` | `POST /v1/dashboards/:id/deny` |
| `dashboards.get` | `ID` | `DashboardDetail` | none |
| `dashboards.list` | none | `[RemoteDashboard]` | `GET /v1/dashboards` |
| `dashboards.post` | `DashboardPostRequest` | `DashboardData` | none |
| `dashboards.setAppearance` | `DashboardAppearanceRequest` | `null` | `PATCH /v1/dashboards/:id` |
| `dashboards.update` | `UpdateDashboardRequest` | `RemoteDashboard` | none |
| `dashboards.view` | `ID` | `RemoteDashboardView` | `GET /v1/dashboards/:id/view` |

`dashboards.post` merges an object into the dashboard's storage and answers `not_found` for a dashboard that was deleted, which is how a deleted dashboard's automations stop feeding it. `dashboards.update` and `dashboards.create` start with every capability they declare unapproved, and an edit that adds one leaves only the new one unapproved. A script call that needs an unapproved capability throws, and `dashboards.view` reports it in `error`.

### `automations`

Reminders, watchers and scheduled jobs.

| Method | Params | Result | REST route |
|---|---|---|---|
| `automations.approve` | `ID` | `null` | none |
| `automations.create` | `CreateAutomationRequest` | `Automation` | `POST /v1/automations` |
| `automations.delete` | `ID` | `null` | `DELETE /v1/automations/:id` |
| `automations.get` | `ID` | `Automation` | `GET /v1/automations/:id` |
| `automations.history` | `AutomationHistoryRequest` | `[AutomationRunInfo]` | `GET /v1/automations/:id/history` |
| `automations.list` | `AgentScopeRequest` | `[Automation]` | `GET /v1/automations` |
| `automations.logs` | `AutomationLogRequest` | `[AutomationLogEntry]` | `GET /v1/automations/:id/log` |
| `automations.reject` | `ID` | `null` | none |
| `automations.runNow` | `ID` | `AutomationRunResult` | `POST /v1/automations/:id/run-now` |
| `automations.setEnabled` | `SetEnabled` | `null` | `POST /v1/automations/:id/pause`, `POST /v1/automations/:id/resume` |
| `automations.setSchedule` | `SetAutomationScheduleRequest` | `null` | none |
| `automations.status` | `ID` | `AutomationStatus` | none |
| `automations.update` | `UpdateAutomationRequest` | `Automation` | `PATCH /v1/automations/:id` |

`automations.create` also takes an optional `agentId` beside `definition` and `by`. `Automation` has an optional `agentId`: the agent that owns it. See
"Agent owners".

`automations.setEnabled` takes `{"id", "enabled"}`. REST has two routes for it, pause and resume. `definition` and `changes` are JSON documents inside a string, as in Swift.

### `chat`

The open chat with Ghost.

| Method | Params | Result | REST route |
|---|---|---|---|
| `chat.answerForm` | `AnswerFormRequest` | `null` | `POST /v1/chat/forms/:id` |
| `chat.decide` | `DecideApprovalRequest` | `null` | `POST /v1/chat/approvals/:id` |
| `chat.find` | `ChatFindRequest` | `[ChatFindMatch]` | `GET /v1/chat/find` |
| `chat.messages` | `ChatMessagesRequest` | `ChatPage` | none |
| `chat.newChat` | `AgentScopeRequest` | `null` | `POST /v1/chat/new` |
| `chat.openThread` | `ChatOpenRequest` | `null` | `POST /v1/chat/open/:id` |
| `chat.send` | `SendChatRequest` | `ChatSendResult` | `POST /v1/chat/current/messages` |
| `chat.widgetClick` | `ChatWidgetClickCall` | `RemoteChatWidgetClick` | `POST /v1/chat/threads/:id/items/:item/widget/click` |
| `chat.setMode` | `SetMode` | `null` | none |
| `chat.skipForm` | `ChatFormTarget` | `null` | `POST /v1/chat/forms/:id/skip` |
| `chat.snapshot` | `AgentScopeRequest` | `ChatSnapshot` | `GET /v1/chat/current` |
| `chat.status` | `AgentScopeRequest` | `ChatStatus` | none |
| `chat.stop` | `AgentScopeRequest` | `ChatStopResult` | `POST /v1/chat/current/stop` |
| `chat.submitForm` | `ChatFormTarget` | `null` | `POST /v1/chat/forms/:id/submit` |
| `chat.threads` | `AgentScopeRequest` | `[ChatThreadInfo]` | `GET /v1/chat/threads` |

Every `chat.*` call takes an optional `agentId` and acts on that agent's chat, or on agent 1's when it is left out (see "Several agents").
`ChatOpenRequest` is `{"id","agentId"?}`, `ChatFormTarget` is `{"id","agentId"?}`, and `SendChatRequest`, `DecideApprovalRequest`,
`AnswerFormRequest` and `SetMode` carry `agentId` too.

`origin` is `{"client", "ref", "device", "sender"?}`. `client` is the kind of sender such as `ios`, `mac` (another Mac, since sync step 4) or `telegram`, `ref` is its own id for the conversation, and `device` is the paired device's id when there is one. `sender` is `{"device", "kind", "name"}` for a paired device, and a `ChatItem` the message made carries it as `sender`. "My screen" in the turn means that device's screen (see "Clients and capabilities"). `chat.send` with an empty text and no `origin` returns `{"outcome": "ignored"}`. With an `origin` it fails with `invalid`. `chat.thread` returns a tuple in Swift, so it is not on the wire yet.

### `memory`

Ghost's notes and search over past chats, meetings and the screen.

| Method | Params | Result | REST route |
|---|---|---|---|
| `memory.call` | `MemoryCall` | `JSON` | none |

`memory.call` runs one `memory_*` tool. `params` is `{"name", "arguments", "caller"}` where `name` is `memory_remember`, `memory_forget`, `memory_merge`, `memory_page`, `memory_links`, `memory_search` or `memory_get`, and `arguments` is that tool's input object (`memory_remember` takes `text` and `scope`, plus optional `person`, `entity`, `project`, `replaces` — an array of `claim_` refs or exact texts to supersede on the same page — and `reason`). The result is the tool's JSON output. A failure of the tool is `invalid` with the tool's message. It fails with `unavailable` until the host attaches the memory services.

The phone's Memory screen uses five REST routes that have no dispatcher method. `GET /v1/memory?filter=<all|people|projects|organizations|topics|tools>&q=<text>` answers `{pages, total, count_label, other_matches}` (current apps do not show `count_label`; older builds do), with the same chip and search rule as the Mac. `GET /v1/memory/pages/:ref` answers one page with its facts (pinned first), earlier facts and link groups, by the `page_` ref. `POST /v1/memory/facts/:ref/pin` takes `{"pinned": true|false}`. `DELETE /v1/memory/facts/:ref` and `DELETE /v1/memory/pages/:ref` forget a fact or every fact of a page. No route edits a fact, merges pages or starts the learning pass.

### `permissions`

The macOS permissions ironpet uses and whether each is allowed, for Settings → Permissions. `PermissionsAPI` lists a row for every permission that applies on this machine, runs the Allow button (asks macOS while a prompt is still possible, otherwise opens the System Settings pane) and reads every status again. The Mac app is its only client; no RPC method or REST route exists.

### `prompts`

The prompts ironpet sends to agents on its own: the chat context and rules, the automation run wrapper, the messages that ask the chat agent to create or fix an automation, the meeting summary and the mail and calendar checks. Each one's text is `~/.ironpet/prompts/<id>.md`, copied from the default the app ships the first time. `PromptsAPI` lists them with their default and whether a newer default is waiting, and saves, resets or keeps the user's text. Settings → Prompts and the desktop app are its clients; the REST routes are in "Routes for the desktop app". No RPC method exists.

### `writingstyle`

The writing rules reply drafts and rewrites follow, in `~/.ironpet/writing-style.json`. A rule has an id, a short text, a scope (`all`, `app:<bundle id>` or `site:<host>`), a source (`user`, `edits` or `sent`), `enabled`, `edited` and dates. `WritingStyleAPI` lists the rules, the enabled ones for a scope plus the all-apps rules, and adds, edits, switches and deletes them. A deleted rule's scope and text stay as a tombstone so learning does not add it again. Settings → Writing style and the desktop app are its clients; the REST routes are in "Routes for the desktop app". No RPC method exists. Learning writes through the store, and `changes` fires for those writes too.

### `settings`

`config.json`.

| Method | Params | Result | REST route |
|---|---|---|---|
| `settings.get` | none | `Config` | `GET /v1/settings` |
| `settings.patch` | `PatchSettingsRequest` | `Config` | `PATCH /v1/settings` |

`settings.patch` takes `{"patch": "<JSON merge patch as a string>"}`, as the Swift type does. It checks the whole patch before it changes anything.

### `today`

The morning brief and the evening recap.

| Method | Params | Result | REST route |
|---|---|---|---|
| `today.brief` | `BriefRequest` | `Brief` | `GET /v1/today` |

`kind` is `brief` or `recap`. `weekdays` and `day` are optional.

### `review`

The weekly review and the Time view. These are in-process calls for the Mac app and have no RPC methods yet: `timeToday`, `timeThisWeek`, `reviews`, `automate` and `unavailableReason`.

### `needsyou`

The live Needs you list at the top of the Mac Inbox: Herdr terminals labelled `hr.status=needs-you`, agent sessions stopped at a prompt, and the user's pull requests that are green or that ask for a review. Nothing is stored. `NeedsYouAPI` reads `hc` and `gh` through the host's process spawner, so it needs a Mac with those programs. The Mac app calls `entries`, `refresh`, `start`, `stop` and `focus` in process. A client over RPC or REST reads the list and focuses an entry with the two methods below. `needsYou.list` refreshes the list first, so the answer is at most `pullRequestInterval` (60 seconds) old for pull requests. It is empty on a computer without `hc` and `gh`. `needsYou.focus` brings the terminal or session forward on the server's computer, and a pull request has no focus, because its `url` is the page to open.

| Method | Params | Result | REST route |
|---|---|---|---|
| `needsYou.focus` | `ID` | `null` | `POST /v1/needs-you/:id/focus` |
| `needsYou.list` | none | `[RemoteNeedsYou]` | `GET /v1/needs-you` |

`RemoteNeedsYou` is `{id, kind, title, detail, url?}`. `kind` is `terminal`, `agent_prompt`, `pull_request_to_merge` or `pull_request_to_review`. `GET /v1/needs-you` wraps the list as `{"entries": [...]}`. An unknown id in `needsYou.focus` is `not_found`.

### `session`

The handshake, and the clients connected to the host.

| Method | Params | Result | REST route |
|---|---|---|---|
| `session.hello` | `HelloRequest` | `HelloResult` | none |

`HelloRequest` and `HelloResult` are the objects in "Handshake", with `protocol` for the version. It needs a connection, so a transport with none gets `unavailable`.

### `agentrecords`

The agents as records: name, pet, agent CLI, model, instructions and tool permissions. These are the agents themselves. `agents.*` above is
the coding-agent sessions ironpet watches, and keeps its own methods and routes. The two have different method prefixes (`agent.` and
`agents.`) and different REST prefixes (`/v1/agent-records` and `/v1/agents`).

| Method | Params | Result | REST route |
|---|---|---|---|
| `agent.create` | `CreateAgentRequest` | `AgentRecord` | `POST /v1/agent-records` |
| `agent.delete` | `ID` | `null` | `DELETE /v1/agent-records/:id` |
| `agent.get` | `ID` | `AgentRecord` | `GET /v1/agent-records/:id` |
| `agent.list` | none | `[AgentRecord]` | `GET /v1/agent-records` |
| `agent.update` | `UpdateAgentRequest` | `AgentRecord` | `PATCH /v1/agent-records/:id` |

`AgentRecord` is `{"id","number","name","pet","agentCli","model","cliModels","instructions","permissions","enabled","created","updated"}`. `pet` and `model`
are left out when unset (the bundled Ghost, and the CLI's own default model). `cliModels` maps each agent CLI to the model last picked for it.
Today there is one agent, agent 1, with `number` 1 and the id `agent_default`, the id every change was attributed to before agents existed.
An empty id also finds agent 1. `agent.get` with any other unknown id fails with `notFound`. Both methods fail with `unavailable` on a host
with no database. `GET /v1/agent-records` answers `{"agents":[AgentRecord]}`. The MCP tools `agents_list` and `agents_get` return the same
objects (`{"agents":[...]}` and one object), and the tools `agents_create`, `agents_update` and `agents_delete` write them.

`agent.create` takes `{"name","agentCli","pet"?,"model"?,"instructions"?}` and returns the new record, enabled, with the next `number` (a number is
never reused) and an id such as `agent_3f9a1c0b27d4`. `agent.update` takes `{"id"}` and any of `name`, `agentCli`, `pet`, `model`, `instructions`
and `enabled`. A field left out stays, and an empty `pet` or `model` clears it. `agent.delete` takes `{"id"}`. `agentCli` must be a catalog id.
`enabled` is left out by a node from before several agents, and a reader treats a missing value as `true`. Agent 1 cannot be disabled or deleted
(`invalid`), an unknown id is `notFound`, and deleting an agent that owns an enabled automation is `conflict`.

### Several agents

Each enabled agent runs its own chat process, and the node's supervisor starts, restarts and stops them. A new agent starts at once. A process
that ends during a turn is started again after 1 s, then 2, 4, 8 and so on up to 60 s, and the count starts over once a process has stayed up for
30 s. One agent's crash does not touch another's process or chat. Disabling an agent stops its process and removes its pet; its threads, sessions
and automations stay on disk, and enabling it starts a new process that lists them again. Deleting an agent removes its record only: its threads
and automations stay on disk under an id that no longer resolves, so nothing lists them, and agent 1's data is never touched. The scheduler,
screen capture and the memory pass stay single on the node.

A `chat.*` call, `GET /v1/chat/*` route or MCP chat tool names the agent with `agentId` (the query parameter `agentId` on a route), and agent 1
without it. An id no agent has is `notFound`. An agent that exists but is disabled has no process, so a call to its chat other than
`chat.threads` fails with `unavailable`. Events about an agent's chat (`chat.item`, `chat.state`) carry `agentId` in the event, left out for agent 1,
and only that agent's chat changed. The `chat.item` frames on the phone's socket carry it the same way.

The chat options popover of the desktop app (`GET /v1/chat/current`, `PATCH /v1/chat/options`) takes `agentId` like every chat route, so with a pet's chat on screen it reads and changes that pet's agent, model, folder and mode.

An approval or a question names who is asking: `ChatApprovalInfo` and `ChatFormInfo` have optional `agentId` and `agentName`, the agent of the chat
that raised them. The Mac shows the name on the card and in the bubble. A request from a job or an automation has neither, since it belongs to no chat.
The phone's chat JSON carries them as `agent_id` and `agent_name` on each entry of `approvals` and `forms`, and leaves them out when they are unset.

The hotkeys, dictation and speech stay with agent 1 until agents own devices. Each pet is a row in the one main window's sidebar, in place of the Chat row,
and picking a row shows that pet's chat in the same window.

### Agent owners

Chat threads, agent sessions and automations each have an owner, an agent id. A missing owner is agent 1, `agent_default`: a thread file, an
automation in `automations.json` or a session no hook attributed to an agent, written before owners existed, belongs to agent 1 and is not
rewritten. A file is written with its owner only when it is saved anyway.

`AgentScopeRequest` is `{"agentId"}`, and `agentId` is optional. `agents.list`, `automations.list` and `chat.threads` take it and return only that
agent's sessions, automations or threads. Without it the call is agent 1's, which is what the Mac's window shows, so a client that does not know
about agents sees what it saw before. An id no agent has fails with `notFound`. `ChatThreadInfo.agentId` is the thread's owner, left out for a thread
saved before owners existed. `GET /v1/agents`, `GET /v1/automations` and `GET /v1/chat/threads` take the same value as the query parameter `agentId`.

`automations.create` stores the owner it is given in `agentId`, and agent 1 when it is given none. The MCP tools do the same with the calling agent
instead of agent 1: the agent a stdio bridge speaks for (the `IRONPET_AGENT_ID` variable, sent as the `x-ironpet-agent` header), else the owner of
the automation whose session makes the call. `automations_list`, `status_sessions`, `status_overview` and the new `chat_threads_list` take an optional
`agentId` and default to the calling agent. A hook sends `x-ironpet-agent` to attribute its session to an agent.

ironpet ships no automations, so each one has an owner, agent 1 when `agentId` is missing. The memory pass is not an automation
and stays node-level.

An automation run uses its owner's CLI, model and permissions, and a result it posts to "the chat" goes to its owner's main chat. `permissions` on an
agent record maps a tool rule such as `Bash` or `Bash(git status:*)` to `allow` or `deny`. A `deny` always applies. An `allow` applies after the
automation's own `allowedTools`. Agent 1's model is the chat's model and automations have never used it, so an automation of agent 1 keeps the CLI's
default model unless it names one.

### `node`

Which install the host is, and the agent its changes are attributed to.

| Method | Params | Result | REST route |
|---|---|---|---|
| `node.info` | none | `NodeInfo` | none |

`NodeInfo` is `{"id":"node_9f3c1e5a07b2c4d8","agent":"agent_default"}`, the same object as `node` in the `session.hello` result. It fails with
`unavailable` on a host with no node id.

Every change to shared data records the node id and the agent id that made it, in `node_id` and `agent_id` columns. They are on memory claims and memory changes, automation runs and notifications. Rows written before the columns existed have both empty.

Record ids made from now on are a prefix and 12 random hex digits, such as `job_9f3c1e5a07b2`, so two nodes that never talk to each other do not
make the same id. Older ids with six digits, and the old keys (a job's `job-` id), still resolve with `get`.

### `bubbles`

The speech bubbles the pet shows.

| Method | Params | Result | REST route |
|---|---|---|---|
| `bubbles.dismiss` | `ID` | `null` | none |
| `bubbles.list` | none | `[BubbleInfo]` | `GET /v1/bubbles` |

`bubbles.press` is not on the wire yet. A `BubbleInfo` of a bubble that announces a stored notification (an automation's reminder or result) carries `notification_id`. A click on the bubble opens that notification on the Mac, and the desktop app opens it from the OS notification it shows for the bubble. A bubble that a pet other than agent 1 raised from its chat (an approval, a question or a finished task) carries `agent_id`, left out for agent 1's chat and for a bubble that belongs to no chat. A click on it opens that pet's chat: on the Mac through the same path as the pet's sidebar row, and in the desktop app by selecting that pet's row. A desktop app that gets no `agent_id`, or one for a pet that is turned off, opens the first pet's chat. The chat bubble has the one id `chat` for every pet, so a new one replaces the last and sets `agent_id` again.

### `notifications`

The notification log.

| Method | Params | Result | REST route |
|---|---|---|---|
| `notifications.get` | `ID` | `NotificationItem` | none |
| `notifications.list` | `ListNotificationsRequest` | `NotificationList` | none |
| `notifications.markAllRead` | none | `null` | none |
| `notifications.markRead` | `ID` | `null` | none |

### `meetings`

Recorded meetings.

| Method | Params | Result | REST route |
|---|---|---|---|
| `meetings.delete` | `ID` | `null` | `DELETE /v1/meetings/:id` |
| `meetings.get` | `ID` | `MeetingInfo` | none |
| `meetings.list` | none | `[MeetingInfo]` | `GET /v1/meetings` |
| `meetings.stop` | none | `null` | `POST /v1/meetings/stop` |

The other `MeetingsAPI` methods are not on the wire yet (see below).

`meetings.stop` fails with `conflict` when no meeting is being recorded.

The phone uploads an audio file over REST only, in parts that resume. `POST /v1/meeting-uploads` takes `{id, fileName, size}`, where `id` is a UUID the phone picks, and answers `{id, size, received}`; asking again with the same id returns the same upload. `PUT /v1/meeting-uploads/:id?offset=N` takes up to 4 MiB of raw bytes and answers the same object, or 409 when `N` is not `received`. `GET /v1/meeting-uploads/:id` answers where to continue. `POST /v1/meeting-uploads/:id/complete` answers 409 while bytes are missing and 400 with the Mac's own message for a file it refuses (type, 1 GB, 4 hours). Otherwise it answers `{accepted: id}`, which means the Mac holds every byte and the phone may delete its copy. The import runs after the answer.

A room recording made on the phone goes over REST as chunks. `PUT /v1/meeting-recordings/:id/chunks/:index` takes one WAV file (16 kHz, mono, 16-bit, 30 seconds) and answers `{id, index}`, which means the Mac holds the chunk and the phone may delete its copy. A chunk sent again changes nothing. `POST /v1/meeting-recordings/:id/complete` takes `{count, startedAt}`, where `startedAt` is Unix seconds, and answers 409 naming the missing chunks until `0..<count` are all here. Otherwise it answers `{accepted: id}` and the import runs after the answer. The Mac keeps the audio in the meeting.

A desktop app records a meeting on its own computer in two tracks and sends them to a server on another computer through the same two routes. `PUT .../chunks/:index` takes an optional query value `track`: `me` (the microphone), `them` (the chosen app's audio) or `room`, which is the default and what the phone sends, so a client that sends no track still gets a room meeting. Any other value is a 400. Chunks of `me` and `them` are kept as `mic-NNN.wav` and `them-NNN.wav`, like a call the server records itself. `complete` then takes `{counts: {me, them}, startedAt, app}` in place of `count`. `counts` has both `me` and `them`, or `room` alone. `app` is the name the transcript header shows, one line without parentheses, at most 60 characters. `complete` also takes an optional `speaker_timeline`, `[{t, name}]`: who the call window showed as speaking, `t` in seconds from the start of the recording, `name` one line of at most 80 characters, at most 100000 entries. The server keeps it as `call-timeline.json` in the meeting folder and names each voice of the `them` track after the name shown for more than half of its speaking time, at least 2 seconds. A recording of `room` ignores it. A desktop app on Windows or Linux sends it for Teams and for Google Meet in a browser, never for Zoom. A recording with two tracks is laid out as a call: transcription, speaker recognition and the summary run as for a recording of the server. A recording the server accepted is written down in `meeting-recordings/accepted/<id>.json` next to the meetings folder, so a `complete` that arrives again, also after a restart of the server, answers `{accepted: id}` and imports nothing a second time, and a chunk that arrives after it answers 200 and is dropped. The marker is deleted after 60 days. `GET /v1/meetings/state` has `client_recording: true` on a server that takes these tracks. A client that does not find the key does not record for that server.

### `assistant`

`AssistantAPI.callTool(_:_:fromVoice:)` runs the assistant's tools. Its arguments and result are `[String: Any]` and `Result<Any, JobError>`, and the tools are the MCP tools of the Mac app.

Not yet on the wire. The assistant tools are reached through the local MCP endpoint.

### `desktop`

`DesktopAPI.callTool`, `openURL(_:browser:)`, `press(ref:)` and `key(app:key:)` drive other apps on the Mac. The tool call returns `DesktopOutput`, which can hold an image.

Not yet on the wire. A call acts on the host Mac only. Core PR 12 adds the capability routing a remote client needs (see "Clients and capabilities"), but a desktop request
does not use it yet.

### `desktopagent` (the voice agent, `desktop_agent`)

On a Mac server the voice agent that controls the Mac runs in the server, with the Swift app's engine (`DesktopAgent` and the Live adapters). On a Windows or Linux server the same engine runs with no adapters, and every run acts through the tool channel of a desktop app, also the one on the server's own computer. A Linux server needs no screen, display server or signed-in user for it. The desktop app on the same computer records the request, draws the avatar, the card and the marker, and sends the user's answers. Every route below answers 401 without a token, 403 to any caller that is not the desktop app on the server's own computer (the rule of `POST /v1/agents/:id/focus`), and 503 `unavailable` ("this server has no voice agent") on a host with no engine attached or while Desktop control is off in Settings.

| Route | Does |
|---|---|
| (all `/v1/desktop-agent` routes) | The routes serve two kinds of caller. The desktop app on the server's own computer uses the server's own screen, microphone and keyboard. A desktop app on another computer, a device of kind `windows` that has an open tool channel (`/v1/tools/channel`), makes the server's voice agent act on that computer instead: every action goes to the app through its `desktop_*` tools. The server decides which of the two from its own records of the device and its channel, never from a field the client sends. Any other device gets `403` and says why, and that includes a phone, which opens a tool channel too. The agent has one owner at a time, the device that started the listening, the request or desktop mode, until the view is idle again and the mode is off. Another device's call to a route that starts or changes a run answers `409 conflict` ("The voice agent is working for another computer."). `GET /v1/desktop-agent` adds `owner` (`you` or `other`) to the view, and a viewer that is not the owner gets a view with no text, card, marker, ink or chip, only `revision` and `companion`. A run on another computer reads that computer's screen as text and, where the app allows pictures (Mac with Screen Recording, or Windows), as one JPEG of the display with the front window. The tools `capture`, `read_text`, `edit_text` and `trigger_rule` are not offered on a computer driven through the desktop app, and without a picture permission neither are `click_at`, `element_at` and `screenshot`. A password field is never typed into. If the tool channel drops, the request stops, its card says so and nothing is sent again. |
| `GET /v1/desktop-agent` | The view to draw now. `mode_on` is true while desktop mode is on: the microphone stays open between requests until the mode turns off. |
| `POST /v1/desktop-agent/listening` | The recording began: the avatar shows Listening. |
| `POST /v1/desktop-agent/start` | The recording ended. The body is the clip (`audio/wav`, 16 kHz mono) or JSON `{"transcript": "..."}`. Answers 202 `{"started": true}` at once and 409 `conflict` while another request runs. The request's states follow as events. |
| `POST /v1/desktop-agent/stop` | Stops what runs and answers a waiting question no. The body is optional. With `{"by": "esc"}` the task ends as stopped with Esc, otherwise as stopped with the shortcut. |
| `POST /v1/desktop-agent/approve`, `POST /v1/desktop-agent/deny` | The Yes and No of the card. With no question waiting they do nothing. |
| `POST /v1/desktop-agent/mode` | Desktop mode. `{"on": true}` turns it on (503 `unavailable` while Desktop control is off). `{"on": false, "reason": "..."}` turns it off and stops a running task. The reason is `shortcut`, `esc-twice`, `close-button`, `voice-shortcut`, `voice-mode`, `mic-failed`, `mic-stalled` or `meeting` (the app started a meeting recording on its own computer), and any other value answers 400. Answers 200 `{"on": <bool>}`. The server turns the mode off itself for a call that holds the microphone for 4 s, a meeting recording, a locked screen and a change of Desktop control in Settings, and publishes `mode_on: false` with the reason's card. |
| `POST /v1/desktop-agent/resume` | Continues a paused request. |
| `POST /v1/desktop-agent/new-conversation` | The pet menu's "New desktop conversation": the next request starts with no earlier requests. A run in progress is not touched. Answers 200. `GET /v1/desktop-agent` carries `earlierRequests`, the count of earlier requests the next one would carry along. |
| `POST /v1/desktop-agent/input` | What the user did on the computer a run acts on, from the desktop app on that computer. Body `{"event": "key" \| "escape" \| "esc_twice" \| "mouse_down" \| "scroll" \| "mouse_moved", "distance": <points, for mouse_moved only>}`. The server treats `key`, `mouse_down`, `scroll` and `mouse_moved` as the user's own input on that computer: the run pauses ("Paused. Press the shortcut to continue, or Esc twice to stop.") and a held pointer learns the user took the mouse, as a local run does. `escape` is one Esc. `esc_twice` stops the run with the reason "Esc twice": the app detects the two presses itself within 0.6 s, because two posts over a network can arrive further apart. The app posts at most one `mouse_moved` per 250 ms, with the distance travelled since the last one, and the other events at once. The body never carries a key code but Esc, a typed character or a pointer position. Only the device that owns the run may call it: another device gets `409 conflict`, a phone or a device that fails the voice agent gate gets `403`, and a device with no run of its own (none running, or the run is on the server's own computer) gets `204` and nothing changes. Marks that stay on screen after the answer keep the owner until they clear, so a scroll on that computer clears them. Input on the server's own computer no longer pauses or stops a run that acts on another computer. 400 for an unknown `event` or a `distance` below 0. |
| `POST /v1/desktop-agent/areas` | Body `{"areas": [{"x","y","width","height"}]}`: the screen frames of the desktop app's own avatar and card, so a click of the agent never lands on them. |
| `GET /v1/desktop-agent/log` | The Helper log: `{"rows": [...]}`, newest first, the last 20 requests of the past hour. A row is `{id, source, time, ago, words, actions, steps, cost?, ending, answer?}` with the texts the Mac's Helper log window shows. The desktop app on the server's own computer only (`403` otherwise, `503` when the server has no desktop agent). |
| `POST /v1/desktop-agent/heard` | A sentence said while a task runs in desktop mode. The body is the clip (`audio/wav`, 16 kHz mono). The server transcribes it, drops its own voice (the echo guard) and decides by the first words: a stop word stops the task, a wait word pauses it, and any other sentence is dropped. Answers 200 `{"outcome": "stopped" or "paused" or "ignored" or "own_voice"}`. `ignored` also covers desktop mode off, no task running, noise and a sentence with neither word. 400 for an empty body, 503 when the server has no desktop agent. The desktop app on the server's own computer only. |
| `POST /v1/desktop-agent/speech/:id` | The audio of the view's `speak` line: `{"ok": true, "chunks": ["<base64 WAV>", ...]}` in the order to play. `404` for an id that is not one of the last four lines. `{"ok": false, "message": "...", "chunks": []}` when the voice failed, and the line ends. |
| `POST /v1/desktop-agent/speech/:id/ended` | The client finished playing the line. Answers `{"ended": true}`. The server counts the 2 second echo tail from this call, and ends a line itself after 90 seconds or when desktop mode turns off. |
| `GET /v1/desktop-agent/triggers` | The voice triggers: `{"triggers": [{"id", "line", "enabled"}]}`, in the order they were made, with the same lines as the Mac's Settings list. The desktop app on the server's own computer only (`403` otherwise, `503` when the server has no desktop agent, `404` on a server from before these routes). |
| `POST /v1/desktop-agent/triggers/:id` | Body `{"enabled": true or false}`. A switched off trigger no longer runs. Answers the list as above. `404` for an unknown id, `400` for a body with no `enabled`. |
| `DELETE /v1/desktop-agent/triggers/:id` | Removes the trigger and answers the list. `404` for an unknown id. No route makes a trigger: they are made by voice in desktop mode. |

The view is `{revision, mode, look, title, detail, thinking, can_resume, companion, label?, card?, flame?, target?, speak?}`.

- `mode`: `idle`, `listening`, `working`, `paused`, `asking`, `finished` or `failed`.
- `look` is the avatar: `off` (hidden, inside the pet), `listening`, `hearing`, `gotIt`, `thinking`, `actingClick`, `actingTyping`, `asking`, `done`, `failed` or `stopped`.
- `card` is `{kind, text, buttons: [{title, role}], hint?}`. `kind` is `approval`, `question`, `failure`, `notice` or `task`. A `role` is `yes`, `no` or `settings`.
- `flame` is `{x, y}`, the point the flame flies to, in screen points with the origin at the top left. Absent while it rests.
- `speak` is `{id, text}`, a line the client reads aloud (see `speech/:id`). It is present only with Speak replies on and a speech model set, and each new line has a new `id`.
- `target` is the element the next action touches: `{shape: "outline"|"ring", frame?: {x,y,width,height}, point?: {x,y}, label, effect: "none"|"click"|"typing"|"drag"}`.
- `label` is the words under the flame (`DesktopStatusModel`), absent when the setting is off.

The order of the views follows the Swift app's avatar: `working` with the look `gotIt`, then `working` with `thinking` or an acting look, `asking` with an approval card while a risky step waits, `working` again after the answer, then `finished` or `failed` with the end look and card, and `idle` with the look `off` after the hold (1.4 s for done, 1.0 s for stopped, 6 s for a failure). Two Esc presses within 1.5 s stop the request. The server reads the user's own keys and mouse itself, with a listen-only event tap, and a key or a move of the mouse pauses the request. The Esc and the shortcut are therefore not routes.

### `pet`

`PetAPI.state()` returns `PetState` (`mood`, `badge`). Also `tricks()`, `perform(_:)`, `pets()`, `selectPet(_:)`, `backgroundList()`, `selectBackground(_:)`, `manifest()` and `assetData(_:)`.

Not yet on the wire. The requests and results are Codable, but the asset calls return `Data`, which JSON-RPC would carry as base64, and REST serves it as bytes (`GET /v1/assets/:sha256`). The REST routes `GET /v1/pet`, `POST /v1/pet/tricks/:name`, `GET /v1/settings/pets`, `POST /v1/settings/pet`, `POST /v1/settings/pets`, `POST /v1/settings/pets/build`, `POST /v1/settings/background` and `GET /v1/assets/manifest` serve it today. `POST /v1/settings/background` takes one JPEG, PNG or HEIC image of up to 20 MiB as the raw body, makes it the custom chat background and answers with the settings. The Mac checks the kind from the bytes and answers 415 for another kind and 413 for a larger body. The phone downloads the image from `GET /v1/assets/:sha256` (id `chat.background`), at most 2400 px on the long side.

### `journal`

`JournalAPI.days()`, `entry(day:)`, `entries(from:to:)`, `regenerate(day:)`, `summaryRequest(_:)` and `clear()` read and control the daily journal. `callTool` is the MCP form (`journal_get`). No methods on the wire and not in `session.hello`. Two read-only REST routes serve it, see "Routes for the desktop app".

### `screen`

`ScreenAPI.status`, `recent(limit:)`, `search(_:)`, `captureText(_:)`, `pause(for:)`, `resume()` and `clear()` read and control screen capture. `callTool` is the MCP form.

| Method | Params | Result | REST route |
|---|---|---|---|
| `screen.ingest` | `ScreenIngestRequest` | `ScreenIngestResult` | none |

The reading methods are not yet on the wire. `status` and `seenApps()` return types that are not Codable. The REST routes `GET /v1/screen/status`, `/changes`, `/captures/:id`, `/search` and `POST /v1/screen/pause` serve them today.

`screen.ingest` stores captures that a client took on its own screen. `params` is `{"captures": [...]}`, at most 50 of them. A capture is `app` (bundle id or package name),
`appName`, `trigger` (a capture trigger such as `app_switch` or `idle`), `lines`, `redacted`, and optionally `title`, `url`, `inputLines` and `at`. Redaction stays on the
client: a capture with `redacted: false` fails with `invalid`, and the host cannot check that the client did it. The host still runs its own redactor over what it
stores, and applies pause and the app deny lists as it does for its own captures. The result counts `stored`, `unchanged` and `skipped` captures. It fails with `unavailable` until
the host attaches screen capture, and with `unsupported` when the host's capture adapter stores nothing.
The remote event socket does not serve it, because the screen routes read captures and never write them.

### `usage`

`UsageAPI.summary(_:)` takes `UsageRequest` (`days`, `hourly`) and returns `UsageSummary`. It exists only when the host created a `UsageStore`.

Not yet on the wire. Served by `GET /v1/usage?range=7d`, which answers `{days, rows, today_cost, range_cost, has_cost}`. Each row also carries `seconds` (the turn length, or the audio length a transcription provider reported), `input_tokens`, `output_tokens`, `cache_read_tokens` and `cache_write_tokens` when they were reported. The answer also has `buckets` (`[{time, requests, tokens, cost}]`, one per day, each a map from feature to number, which the desktop app draws as the chart), `hourly` and `uncosted_events` (requests in the range that reported no cost). `hourly=true` with `range=1d` cuts `buckets` into the hours of today, as the Mac's Today range does. A phone ignores the keys it does not know.

### `sync`

`SyncAPI.vector(_:)`, `changes(since:limit:stream:)` and `push(_:)` exchange the change log with a paired phone. It exists once the host attaches its database.

Not on the RPC wire. Served by `POST /v1/sync/changes` and `POST /v1/sync/push`, both with snake-case JSON bodies.

- Both routes take the caller's node id in the `X-IronPet-Node` header. It is optional, a value that is not `node_` and letters, digits or `_` (at most 64 characters) fails with `invalid`, and the host keeps it for the paired device. Each answer that works records the caller's last successful sync in the host's `sync_peers`.
- `POST /v1/sync/changes` takes `{"vector": {node_id: sequence}, "limit": n, "stream": "chats"}` and answers a `SyncPage`: `changes` (ordered by node id, then sequence), `vector` (the request's vector raised to the last change of each node on the page), `more`, `have`, the host's own vector, `node`, the host's node id, and `stream`. `stream` is `records` (the default) or `chats`; each stream has its own vector, and any other value fails with `invalid`. A host before sync step 4 ignores `stream` and answers `records` with no `stream`, so a client skips chats with it. A `chats` page to a Mac that paired to the host carries `"peer_token_missing": true` when the host holds no token for that Mac that it can read without the Keychain dialog; that Mac then gives it a new one with `PUT /v1/sync/peer-token`. The field is left out otherwise. `limit` defaults to 200 and is held to 1000; a page also stops at 512 KiB of changes, but always carries one. Asking again with the page's `vector` repeats and skips nothing.
- `POST /v1/sync/push` takes `{"since": vector, "changes": [...], "stream": "chats"}`, where `since` (required) is the host's `have` the client read. It answers `{"accepted", "have"}`. A malformed batch (a `value` that is not JSON, a delete whose value is not `null`, an id that is not `<node_id>:<sequence>`), one with a change of the host's own node, one out of sequence order, or one that would make the host's vector name more than 64 nodes fails with `invalid`; a batch whose `since` is past what the host has of a node fails with `conflict` and nothing of it is kept.
- Meeting audio is not in the change log. It moves in slices after the records synced, under `/v1/sync/meetings/:ref/audio`, where `:ref` is the meeting's `meeting_` id. Each route needs a paired device's token, refuses a Mac that paired to this one with `403`, and takes the optional `X-IronPet-Node` header.
  - `GET /v1/sync/meetings/:ref/audio?offset=&length=` answers up to `length` bytes (at most 512 KiB, default 512 KiB) of the compressed file from `offset`, as `audio/mp4`, with the size of the whole file in `X-IronPet-Audio-Total`. A Mac that recorded the meeting makes the file from its WAV chunks on the first request. `404` when this Mac has no audio for the meeting, or it is still being recorded.
  - `GET /v1/sync/meetings/:ref/audio/state` answers `{"have", "complete"}`: the bytes of the file, or of the part that arrived. `404` when this Mac does not know the meeting.
  - `PUT /v1/sync/meetings/:ref/audio?offset=&total=` takes the raw slice as the body (`application/octet-stream`, at most 1 MiB) and answers the state. The sender starts at `have` from the state. A slice that starts past `have` fails with `conflict` and nothing is kept; one that starts before it adds only its new bytes. The file is moved into place when `have` reaches `total` (at most 1 GiB). `404` when the meeting is not known yet.
- A change is `id` (`<node_id>:<sequence>`), `record_type`, `record_id`, `field`, `op` (`set`, `append`, `delete`), `entry`, `value` (JSON text), `version`, `node_id` and `agent_id`.
- The `chats` stream carries `chat_thread`, `chat_current` and `device` changes (`device/<node>`: the device's own `name` and `kind`), and `records` every other type that is exchanged. A push with a change of the other stream fails with `invalid`. Meeting and screen text changes are not exchanged yet: they are left out of pages and vectors, and refused in a push.

### `jobhost`

`JobHostAPI` says which Mac runs the background jobs (inbox scan, inbox review, memory digest, journal and writing style learning). `hostNode` is the host's node id, `runsJobs` whether this Mac is the host, `choices()` the Macs this Mac knows as `JobHostChoice` (`node`, `name`, `isThisMac`, `isHost`), and `setHost(_:)` records a new host. The host is the synced setting `setting/job_host`, field `node`, where the later write wins. Until a Mac records one, it is the Mac with the lowest node id. It exists once the host attaches its database.

Not on the wire. Settings → Devices on the Mac reads and changes it, and the other Macs take the choice through the change log.

### `chatsessions`

`ChatSessionsAPI.list(limit:)` returns every chat session on the Mac, its own threads and those synced from paired devices, as `ChatSessionSummary`: `id`, `title`, `owner` (the node id of the device that runs it), `is_local` and `updated`. `current()` returns the chat each device has open, per agent, as `CurrentChatSession`: `node`, `agent` and `session`. The standalone phone answers the same from `CachedChatStore.sessions` and `currentSessions`.

Not on the RPC wire or a REST route yet: the Mac's chat window and remote mode will read it (sync step 4).

### `voice`

`VoiceAPI.status` returns `VoiceStatus`. `speak(_:)` and `preview(_:)` read text aloud on the Mac. `audio(_:)` returns an `AsyncThrowingStream` of audio chunks, and `transcribe(_:)` takes recorded audio.

Not yet on the wire. Audio does not fit a request and response, so it has its own WebSocket at `GET /v1/voice`.

## Routes for the desktop app

These routes serve the desktop app and the phone. They match what the Mac's own Settings pages and views do. `device_kind` is what a client says of itself when it pairs, so it proves nothing alone, and a phone and a desktop app have the same access, so the kind a client claims makes no difference between the two. Pairing admission (a valid code, or Allow on a trusted screen) is the one gate. A caller passes the desktop-only routes when it is a paired phone, a paired desktop app, or the desktop app on the server's own computer. `RemoteDesktopHost.isLocalDesktop` applies the rule for every desktop-only route and for `POST /v1/chat/runtime`. A watch and a Mac sync peer never pass.

**Same computer.** All three must hold (`RemoteDesktopHost.isSameMachineDesktop`), which the routes that only work on the server's computer need:

1. The device is of kind `windows`.
2. It paired through the loopback listener with no forwarding header, which the host records on the device (`local_pairing`). A device the user approved over the network, or through a TLS front such as `tailscale serve`, never has it.
3. The request itself arrives from a loopback address with no forwarding header: `Forwarded`, `Via`, `X-Real-IP`, `X-Client-IP`, `True-Client-IP`, `CF-Connecting-IP`, `X-Original-Forwarded-For`, any `X-Forwarded-*` or any `Tailscale-*` header.

**Full access.** A device of kind `phone` or `windows` passes with no scope, no switch and no per-device grant. The host reads the device row on every request, so revoking a device (Settings → Devices on the Mac, or `DELETE /v1/devices/:id`) refuses its next call without a reconnect, and stops a command it started. Removing a device deletes its token and its scopes, so its next call answers `401`, and a device that pairs again gets a new id. Nothing else the client sends (name, headers or body) changes the rule, and the kind is the client's own word, so a phone and a desktop app are the same to the host. A watch and a Mac sync peer never pass, even if a scope were written into the database by hand. Builds before this rule stored a `desktop` scope on a desktop app and let a phone hold a `control` scope. The stored rows stay in `remote_devices`, and the host ignores both for a phone and a desktop app. A Mac sync peer still has the `control` scope ("Run commands and change files on this Mac"), and a watch still has the `screen` scope ("Screen text").

Full access includes screen text and the command and file tools (`shell_run`, `files_write` and the others), which a phone and a desktop app get with no `screen` or `control` scope. Only the voice agent stays narrower: it needs a device of kind `windows` with an open tool channel, because a phone opens `/v1/phone-tools` too and the voice agent must never act through a phone.

The bundled TLS front (`desktop/front`) copies bytes and reads no HTTP, so it cannot add a forwarding header. The Windows host therefore opens a second loopback listener for it on the port after `remote.port`, and every connection on that listener counts as forwarded, whatever its address. The front's upstream is that port. A device that pairs through the front is never the local desktop app, and neither is the desktop app's own token on that listener, but a phone and a desktop app keep their access. If the second port is taken, the host logs it and phones cannot pair through the front. The Mac app opens no such listener.

The desktop app on the server's own computer, a paired desktop app and a paired phone read the screen text and the journal without the `screen` scope (the hourly limit still applies). A watch needs the scope.

- `GET /v1/devices` answers `{devices: [{id, name, kind, screen, full_control, this_device, last_seen?}]}`, the paired devices with the state of each one's Screen text switch and `full_control`, which is true for a phone or a desktop app and false for a watch or a Mac. `PUT /v1/devices/:id/screen` with `{enabled: bool}` turns Screen text on or off for that device (it matters for a watch only), like Settings → Devices on the Mac, and answers `{id, screen}`. A body without a boolean is `400`, an unknown id `404`.
- `PUT /v1/devices/:id/full-control` with `{granted: bool}` is kept for an old desktop app. It changes nothing and answers `{id, full_control: true}` for a phone or a desktop app, so the device keeps its access on its next call. The caller passes the same rule as the other routes here, except for its own device (`400`). A body without a boolean is `400`, an unknown id `404`, and a watch or a Mac `400`.
- `GET /v1/devices/me` also answers `full_control` (true for a phone or a desktop app) and `same_machine` (the caller passes the same-computer rule now), so a desktop app can say why a route was refused.

A caller that passes neither rule, a watch or a Mac sync peer, gets `403` with the code `desktop_only` (`mac_only` on `POST /v1/chat/runtime`). The message names the server: "Only a phone or a desktop app paired with <server name> can do this." A paired phone or desktop app gets `403` with the code `server_computer_only` on a route that stays on the server's computer, with the reason from the table below. A desktop app paired before the host recorded `local_pairing` pairs again once. The Mac app's own behaviour does not change.

`GET /v1/server` answers the server's state to the same-computer desktop app: `{version, build, schema, pid, phone: {enabled, address, port}, machineName, nodeId}`. `machineName` is the name the server announces and `nodeId` is its sync node id, the two values a phone matches a Bonjour announcement with. `schema` is the newest migration the server knows. `phone` is what the Mac app's phone listener would bind: `enabled` is false when `remote.enabled` is off or the front is a URL, `address` is the bind address, `port` is `remote.port`. `POST /v1/server/quit` answers `202`, then the server stops every agent process group it started (SIGTERM, then SIGKILL after 2 s) and exits 0. Both routes answer `403` with the code `server_computer_only` to any other paired device, and `401` without a token. SIGTERM ends the server the same way. After a SIGKILL, the next start reads `agent-groups.json` in the data folder and signals each recorded group whose leader still has the recorded start time and executable path.

- `GET /v1/journal/days` answers `{enabled, days}`, newest first. A day is `{day, finalized, updated, screen_recorded, top_apps: [{bundle_id, name}], times: [{name, minutes, label}], preview: [string], more}` with no body. `preview` holds the first three bullet lines of the entry in Markdown and `more` counts the bullets after them, for the Timeline cards. `GET /v1/journal/:day` (`yyyy-MM-dd`) adds `body`, the entry's Markdown. A day that is not a date is `400`, a day with no entry `404`. A host that never opened a journal database answers `{enabled: false, days: []}`. The journal summarises screen activity, so both reads need the device's `screen` scope and its hourly screen limit, like `/v1/screen/*`: `403` without the scope, `429` over the limit. Prompts and writing rules stay readable by any paired device.
- `GET /v1/prompts` and `GET /v1/prompts/:id` answer `{prompts: [...]}` and one prompt: `id`, `title`, `placeholders`, `required`, `text` (in use), `default_text`, `state` (`standard`, `edited` or `updated`) and, while `state` is `updated`, `update` (`previous`, `current`). `PUT /v1/prompts/:id` with `{text}` saves the text (`400` when it is blank), `POST /v1/prompts/:id/reset` restores the default and `POST /v1/prompts/:id/keep` keeps the user's text and drops the newer default. The three writes are desktop only.
- `GET /v1/writing-style` answers `{rules: [...]}`. A rule is `id`, `text`, `scope` (`all`, `app:<bundle id>` or `site:<host>`), `scope_name`, `source`, `enabled`, `edited`, `created` and `updated`. `GET /v1/writing-style/drafts` answers `{drafts: [{id, app, app_name, title, time, prompt, answer?, draft?, outcome, detail?}], limit}`, the latest runs of the reply shortcut newest first with the prompt sent and the agent's answer, where `outcome` is `written`, `no_reply` or `error`; it is desktop only and empty with screen capture off. `GET /v1/screen/apps` answers `{apps: [{id, name, captures}]}`, the apps capture has stored text of, for the desktop app's Add app menu; it is desktop only, needs the `screen` scope, and a host without capture answers `503`. `POST /v1/writing-style` with `{text, scope?, scope_name?}` adds a rule with the source `user` (`400` for an empty text or a bad scope, `409` for a text the scope already has or learning offers after a delete). `PATCH /v1/writing-style/:id` with `{text?, enabled?}` edits or switches a rule and `DELETE /v1/writing-style/:id` deletes it. The three writes are desktop only.
- `GET /v1/journal/apps/icon?id=<bundle id>` answers the PNG of an app that a journal entry names, for the Timeline's badges. It needs the `screen` scope for a watch, like the other journal reads. The host serves an icon only when it can look the app up (the Mac does, from the app bundle; the Windows and Linux host has none), and answers `404` for an app no entry names or one without an icon. The client then draws initials.
- `POST /v1/journal/:day/regenerate` writes a day's journal entry again now, as the Mac's "Write again" does, and answers `{outcome, message?}` where `outcome` is `written`, `unchanged`, `empty`, `skipped` or `failed`. Desktop only, because it spends the host's agent quota. A day that is not a date is `400`.
- `POST /v1/automations/:id/approve` and `POST /v1/automations/:id/reject` do what the Mac's Approve and Reject buttons do and answer the automation as `GET /v1/automations/:id` does. Only the desktop app on the server's computer may call them. `createdBy` does not change, so an automation a phone made stays marked as that phone's and is never auto-approved later. An unknown id is `404`.
- `GET /v1/settings/permissions` answers `{permissions: [{id, name, state, detail}]}`, the folder permissions of the server process: `full_disk_access`, `desktop`, `documents` and `downloads`, in that order. `state` is `granted`, `denied`, `not_asked` or `unknown`. The host reads them without causing a prompt. A host with no such permissions (Linux, Windows) answers an empty list. Only the desktop app on the server's computer may call it.
- `GET /v1/settings/skills` answers `{skills: [{name, summary, state, installed_for}], auto_update}`, the skills that ship with ironpet and their state on the server's computer, as the Mac's Settings → General → Skills section lists them. `state` is `not_installed`, `outdated` or `installed`, and `installed_for` holds the agent names, with `Codex and others` when the real copy in `~/.agents/skills` is current. `POST /v1/settings/skills/:name/install` installs or updates one skill for every agent found on that computer and answers `{skill, problems}`, where `problems` holds `"<agent>: <reason>"` for each agent that failed or was skipped (a failed install is still a 200). `DELETE /v1/settings/skills/:name` removes the links, copies and real copy that ironpet wrote and leaves a folder that is somebody else's, and answers `{skill}`. `PUT /v1/settings/skills/auto-update` with `{on}` writes `skills.autoUpdate`, installs the missing skills when it is on, and answers the list with `problems` by skill name. An unknown skill is `404 not_found`. A host with `skills.autoUpdate` on also updates and installs skills once at launch and shows a "Skills installed" bubble. A Windows host writes copies instead of links. Desktop only (a paired phone or desktop app, or the server's own desktop app), so the skills of the computer the server runs on are managed from anywhere. A server without these routes answers `404`, and the desktop app then says the server is too old.
- A desktop app on the server's computer presses every action of a bubble with a Mac-only decision through `POST /v1/bubbles/:id/actions/:action`, and `GET /v1/bubbles` lists those actions for it. A press runs the button once and closes the bubble.
- `DELETE /v1/automations/logs` deletes the automation log lines: all of them, or one automation's with `?id=`. It answers `{cleared: true}`. Desktop only, like the Mac's Clear on its log page.
- `GET /v1/automations/file` answers `{path, exists}`: the absolute path of `automations.json`, for the desktop app to open with the system's default app. Desktop only, because the path is only useful on the host's own machine.
- `GET /v1/settings` and `PATCH /v1/settings` keep the phone's short key list for every device. The desktop app may also read and write the keys the Mac's Settings pages and onboarding steps edit, listed in `RemoteDesktopHost.desktopKeys`: `memory.*` (digest minutes, learn from meetings and screen, reflect, reflect agent and model), `tasks.*` (inbox scan and review switches and minutes, meeting suggestions and their bubbles), `screenCapture.enabled`, `ocr`, `retentionDays` and `excludedApps`, `desktopControl.enabled`, `agentProvider` (`anthropic`, `openai` or `chatgpt`), `agentModel` (up to 128 characters, empty for the default), `companion` (`flame`, `star` or `heart`), `elementList`, `showStatusLabel`, `showTaskTime`, `agentEffort` and `agentEffortMax` (`low`, `medium` or `high`), `taskLimit.enabled` and `taskLimit.dollars` (0.01 to 1000), `agentEndPauseSeconds` (0.3 to 5, a number) and `saveFramesFolder` (up to 1024 characters), `speakReplies` (a boolean), `stopWords` and `waitWords` (lists of up to 20 phrases, which the server cleans as the Mac does), and `talkDuringTask`, which is read-only and true on a server that has the `heard` route, `wakeWord` (the start phrase, a boolean), `speech` (the agent's own speech to text: `provider` `onDevice` or `server`, `baseUrl` up to 500 characters and `model` up to 128, sent together as one object) and `voiceSettings`, which is read-only and true on a server that has `speech` and the trigger routes below, `journal.enabled` and `retentionDays`, `meetings.*` (the switches, summary agent and model, transcript characters, `ignoredMicApps`), `nudges.mode` and `nudges.workHours` (`enabled`, `start` and `end` as `HH:mm`, `weekdays`), `voice.enabled`, `baseUrl`, `model`, `holdToTalk` and `provider`, `voice.removeFillerWords`, `speech.enabled`, `voice`, `model` and `speed` (0.5 to 2), `chat.pasteAttachmentChars` and `pasteAttachmentLines`, and `automations.autoApprove`, `autoApproveBubbles`, `autoFix` and `logRetentionDays`. Turning `automations.autoApprove` on approves what already waits, as the Mac's switch does. `GET /v1/settings/file` answers `{path, exists}` for `config.json` on the host, which a desktop app on the same computer opens. Each value is checked for type and range with the Mac's own ranges. `desktopControl` in the answer also has `defaultModel` (the provider's default model name), `flameHome` (`{displayId, x, y}` or null), which is read only (`403` in a `PATCH`). `memory.lastError` in the answer is the reason the last memory pass failed, or null after one that worked, and is read only (a `PATCH` with it is `403`). A key outside the list is `403`, a wrong value `400`, and nothing is written when any key or value is wrong. The desktop app's `GET` carries those sections too. A secret is never in it: `voice.key_set` says whether the voice server's key is stored. `integrations.shareMCPSignIns` and `telegram.enabled` are keys too; turning `telegram.enabled` on or off starts or stops the bot's polling, and the allowed users change only through the Telegram routes. `PUT /v1/settings/voice-key` with `{key}` (up to 512 characters) stores it in the host's secret store, and an empty key removes it. The answer is `{key_set}`. `GET /v1/settings` also answers `shortcuts` to the desktop app, the map of the keyboard shortcuts the user changed (id to text such as `ctrl+opt+g`, read only), which the app uses for the keys that end a spoken conversation and a reply draft.
- The saved API keys (Settings → API keys on the Mac) have six routes, all desktop only, and answer `503` on a server with no secret store, such as the Mac app's own server. `GET /v1/api-keys` answers `{keys: [{id, title, used_by: [{use, name}]}], features: [{use, name, selected, choices}]}`. `features` lists every feature that takes a key. `selected` is a key id or null, and `choices` is the ids the feature may pick (the Telegram bot token is private to Telegram, and no other feature may pick it). `name` is the text the Mac shows, so a new feature needs no client change. `POST /v1/api-keys` with `{title, value, use?}` saves a key and, with `use`, selects it for that feature. `PATCH /v1/api-keys/:id` with `{title}` renames it. `PUT /v1/api-keys/:id/value` with `{value}` replaces the value, and every feature that uses the key takes the new one at its next request. `DELETE /v1/api-keys/:id` removes the key and its value, and the features that used it have none selected. `PUT /v1/api-keys/selected/:use` with `{id}` (a key id or null) picks the key for a feature. Each answers the `GET` body, and `DELETE` adds `affected`, the names of the features that lost their key. A title is up to 100 characters and a value up to 4096. A bad or repeated title, an empty value, an unknown feature and a key the feature may not pick answer `400`, an unknown key `404`, and a secret store that refuses the write `500`. No answer holds a value or any form of it, and the server logs no body of these routes.
- Settings, General has three groups for the desktop app, and each acts on the server's computer: Claude Code, the built-in agent and the agent programs. All ten routes are desktop only, and a host that attached no agent setup (the Mac app's own server) answers `503`. `GET /v1/settings/agent-setup` answers `{claude: {state: not_installed|installing|ready|failed, phase?, fraction?, detail?, version?, message?, source: managed|user|none, path?, size?, auth: unknown|checking|signed_out|signing_in|signed_in|failed, account?, auth_message?}, builtin: {the body of GET /v1/onboarding/builtin-agent, openai_auth: apiKey|chatgpt, chatgpt: {state: signed_out|signing_in|signed_in|expired, account?, error?}}, programs: [{id, name, default, value, problem?}]}`. Every other route answers the same body, so a client reads progress with the `GET`, once a second while something runs. A server that answers `404` is older, and one that answers `503` has no agent setup. `POST .../claude/download` starts the download of Claude Code, which the host checks against Anthropic's published SHA-256 before it uses it, and `DELETE` on it is Cancel: the download stops, nothing is placed and the state goes back to `not_installed`. `POST .../claude/sign-in` runs `claude auth login --claudeai`, which opens the browser of the server's computer, so the answer has no address. A desktop app on another computer sends `{relay: true}` instead. The host then reads the address Claude Code prints (an `https://` address with a `redirect_uri`) for up to 8 seconds. When that `redirect_uri` is `http://localhost:<port>/<path>` or `http://127.0.0.1:<port>/<path>` with a port from 1024 to 65535, the answer is the body plus `url` (to open on the app's computer), `redirect_id`, `port` and `path`, and the sign-in keeps running. The app listens on `127.0.0.1` and, when it can, `::1` on that port, catches the one return (a request for `path` whose `state` is the address's) and posts `http://localhost:<port><path>?<query>` to `POST /v1/redirects/:id`. The host checks that it is the same device, that the relay has not ended and that the path and port match, then sends the same path and query as a `GET` to its own `127.0.0.1:<port>`, where Claude Code's listener finishes the sign-in. Any other address (Claude's own page for pasting a code, a return that is not a loopback address, no address in time) ends the sign-in and answers the body plus `relay_unavailable`, a reason that holds no address, and the client shows "Sign in on <computer>" with it. A relay expires after 300 seconds: the sign-in ends and `claude.auth` is `failed` with `auth_message`. `DELETE` on it cancels the relay and Claude Code's process, and `POST .../claude/sign-out` signs out. `POST .../chatgpt/sign-in` starts the ChatGPT sign-in of the built-in agent and answers the body plus `url`, the address the client opens in its browser, or `null` when the sign-in could not start (`builtin.chatgpt.error` says why, for example that port 1455 is in use). The server listens for OpenAI's answer on `127.0.0.1:1455`. A desktop app on another computer sends `{redirect: "http://localhost:1455/auth/callback"}`, the only address OpenAI accepts and any other value is `400`. The host then does not listen itself, the answer also holds `redirect_id`, the app listens on `127.0.0.1` and, when it can, `::1` port 1455 and opens `url` in its own browser, and it posts the callback to `POST /v1/redirects/:id` as above. The host exchanges the code, so the credential is saved on the server only. `DELETE` on it cancels (and ends the relay), and `POST .../chatgpt/sign-out` removes the saved sign-in. The provider is chosen with `PUT /v1/onboarding/builtin-agent/key` and a body with only `provider`, the download with `POST /v1/onboarding/builtin-agent/install`, the key with `PUT /v1/api-keys/selected/builtinAnthropic|builtinOpenAI|builtinOpenRouter`, and the OpenAI method with `PATCH /v1/settings` and `chat.builtinOpenAIAuth` (`apiKey` or `chatgpt`). `PUT /v1/settings/agent-programs` with `{id, program}` sets the program ironpet runs for an agent that is not built in and answers `{programs}`. An empty or blank program removes the entry, so new chats use the agent's own command (`default`). A path that is no program is saved and shows as `problem`, as on the Mac. A chat that has started keeps its program. A built-in or unknown `id`, a program over 1024 characters and a program with a line break answer `400`. No answer holds a code, a token or a verifier, and a refusal of `POST /v1/redirects/:id` never repeats the callback address. The answers carry the state, the account's label and, for a sign-in, the address to open.
- `POST /v1/memory/cleanup` runs the Mac's "Clean up" and answers `{proposals: [{id, title, detail}], model_failed}`. Nothing changes until `POST /v1/memory/cleanup/apply` with `{id}` (answers `{message}`) or `POST /v1/memory/cleanup/skip` with `{id}` (answers `{skipped}`). A proposal belongs to the last run and is gone once approved or skipped, and an unknown id is `404`. Desktop only, because the run spends the host's agent quota.
- `GET /v1/memory/pages/:ref/details` answers what the Mac's page shows beyond the page: `{name, markdown, relation?, user_name?, duplicates: [{id, name, facts}]}`. `markdown` is what Export page saves. `user_name` is on the About me page only.
- `POST /v1/memory/pages/:ref/rename` with `{name}` renames the page and keeps the old name as an alias. On the About me page it sets the user's name, and an empty name clears it.
- `POST /v1/memory/pages/:ref/merge` with `{pages: [page ids]}` merges pages of the same type into this one and answers `{kept, facts, merged: [{name, facts, links}]}`. It cannot be undone.
- `POST /v1/memory/facts/:ref/edit` with `{text}` replaces one fact's text and is open to every paired device (see Phone write routes). `POST /v1/memory/user/remove` with `{value}` removes a wrong alias or address from the About me page.
- Reply drafts from a Windows desktop app are three desktop-only routes (the same computer, or any paired phone or desktop app; a watch or a Mac sync peer gets `403 desktop_only`). The app reads the front window and its focused field itself, so the server never sees a screen it did not receive. `POST /v1/reply-draft/compose` takes `{id, app_id, app_name, title?, url?, field: {text?, selection?, role?, subrole?, label?, placeholder?, title?, help?}, tree}` where `id` is the app's own, `app_id` is the lowercase program name without `.exe`, and `tree` is `{role, subrole?, title?, value?, description?, url?, dom_id?, hidden?, focused?, expanded?, has_popup?, aria_live?, children}` with the Mac's role names (`StaticText`, `TextArea`, `TextField`, `WebArea`, `SecureTextField`), cut to 6,000 nodes and 80 levels. It answers `{id, outcome, text?, mode?, message?}`, where `outcome` is `draft` (with `text` and `mode` of `reply`, `instruction` or `rewrite`), `no_reply`, `message` or `cancelled`. The server runs the same checks as the Mac before and after reading, and refuses with `403` and code `denied` and the Mac's line. One draft runs per device, and a new one cancels the old. `POST /v1/reply-draft/compose/:id/cancel` answers `{cancelled}` and stops the agent run. `POST /v1/reply-draft/compose/:id/result` takes `{state: written|copied|skipped, detail?}` and answers `{recorded: true}`, or `404` for an unknown id or another device's id. A server without these routes answers `404`, and the app says reply drafts need a newer ironpet on the server.
- The Notifications section of the Mac is four desktop-only routes. `GET /v1/notifications?type=&source=` answers `{notifications: [{id, created, source, type, title, summary, read, read_at?, link_count}], unread, sources, types: [{id, title}]}` newest first (`400` for an unknown `type`), `GET /v1/notifications/:id` answers `{notification, ref}` with the description and `links: [{kind, ref, label?}]` and the public `notif_` id, `POST /v1/notifications/:id/read` marks one read and `POST /v1/notifications/read-all` marks every one.
- `DELETE /v1/dashboards/:id` deletes a dashboard with its icon and saved data (`{deleted: true}`, `404` for an unknown id), and `GET /v1/dashboards/:id/script` answers `{path}`, the dashboard's code file on the host, for "Edit code". Both are desktop only.
- `POST /v1/dashboards/:id/reset-approval` (desktop only) forgets every decision on a dashboard, so it waits for Approve or Deny as a new one does, and answers the dashboard as the list shows it. A dashboard another Mac runs answers `unsupported`. `RemoteDashboard.has_denied` is true when the user refused something the dashboard declares, so a Capabilities sheet can say what is allowed.
- `POST /v1/dashboards/:id/post` takes `{data}`, an object merged into the dashboard's saved data, and answers the dashboard's data. A Mac that views a dashboard another Mac hosts sends an agent's or automation's write here (`dashboards_post`), and a Mac that does not host the dashboard answers `unavailable` instead of passing it on. `RemoteDashboard` carries `host` (the node that runs it) and `host_name`, and `RemoteDashboardView` carries `notice`, "Runs on <name>, not reachable", when the view is the host's last saved one and read-only. The routes under `/v1/dashboards/:id` (`view`, `click`, `back`, `answer`, `close`, `approve`, `deny`) relay to the hosting Mac only for the local desktop app: a device of kind `windows` that paired on this machine, sending from the loopback address with no forwarded header and not on the TLS front listener (the rule of the desktop-only routes). Any other request, a phone's included, is never relayed and gets the saved view with `notice`. A client that gets `notice` draws the view read-only and sends nothing until a view comes without it.
- `POST /v1/screen/captures` takes text a desktop app read on its own computer: `{captures: [{at, app_id, app_name, title?, url?, trigger, lines, input_lines?}]}`, at most 50 captures a call (`400` for none, for more, or for a missing `app_id`, `lines` or a `trigger` that is not one of `app_switch`, `window_focus`, `typing_pause`, `scroll_stop`, `click`, `idle`) and at most 720 calls an hour per device (`429` with `Retry-After`; these count apart from the reads of `/v1/screen/*`). `at` is ISO 8601 and the server's own time replaces one in the future or older than a day. The server checks pause, the app deny lists, private browser windows and the page address again, redacts and stores what is new, and labels the captures with the name of the calling device from its own record of the paired device; a `device` in the body is ignored. A call may also carry `spans: [{id, start, end, app_id, app_name, title?, url?}]`, the active time the app measured (`start` and `end` are ISO 8601), at most 50 a call, alone or with captures. A span passes the same pause, deny list, private window and address checks, its title is redacted and its address stripped, and the server stores it in its time ledger under the id `<paired device id>:<id>` with the device's name from its own record, so two computers cannot overwrite each other's spans and an `id` sent again with a later `end` rewrites its row. A span that ends before it starts, starts in the future or ended more than a day ago is dropped, an `end` in the future is the server's time and a `start` older than a day is cut to a day. It answers `{stored, unchanged, skipped, spans_stored}`. With Screen capture off on the host (`screenCapture.enabled`, off by default) nothing is stored and the answer is `200` with `enabled: false`, `stored: 0`, `spans_stored: 0` and every capture counted in `skipped`, so a client can stop sending without treating it as an error. A server from before spans ignores `spans`. Servers on Windows and Linux store these captures and spans too, as a Mac server does, and search, the Screen view, `screen_search`, `screen_window`, the journal, the time ledger, the weekly review and the writing style learning read them. A call needs captures, spans or both (`400` for neither). A watch and a Mac sync peer get `403 desktop_only`, and a host without capture `503`. `GET /v1/screen/search`, `/changes` and `/recent` take an optional `device` (a device name, or `this computer` for the server's own captures), and their hits, windows and rows carry `device` when the capture came from another computer. Older clients ignore it.
- `GET /v1/screen/recent?limit=` (default 50, at most 100) is the Mac's Screen list: `{captures: [{id, app, window, url?, text, time}], count, last_capture?, enabled, retention_days}`, newest first, `text` being the first line of the stored text (redacted when it was stored). It needs the same `screen` scope and hourly limit as the other screen routes, which the local desktop has without a grant, and no other device may read it (`403`). A host without capture answers `503`.
- `GET /v1/meetings/details` lists the meetings with what the Mac's Transcripts rows and page show beyond `GET /v1/meetings`: `device: {name, symbol}`, `room`, `folder` (the host's path, for the desktop app to open when it runs on the same machine), `audio: {state: none|ready|waiting|removed, device}`, `can_ask`, `can_delete`, `regenerate_blocked` and `summary_blocked` (the reason, when the rebuild cannot start) and `suggestions: {title, speakers}` for a room meeting. The top level adds `regeneration: {id, label}`, `import: {stage, error}`, `errors` (why a rebuild failed, by meeting id) and `import_extensions`. `GET /v1/meetings/:id/audio` serves the compressed audio as `audio/mp4`. `POST /v1/meetings/:id/title` with `{title}`, `POST /v1/meetings/:id/speaker` with `{label, name}` and `POST /v1/meetings/:id/suggestions/dismiss` do what the Mac's Suggestions card does. The desktop imports an audio file through the `meeting-uploads` routes.
- `POST /v1/memory/facts` with `{page, text}` adds a fact to a memory page (`me` is the user's own page) the way the Mac's pages do, and answers `{ref, page, text}`. It is open to every paired device (see Phone write routes). `GET /v1/memory/export` answers `{files: [{name, content}]}`: the Markdown of each page, which the host writes to its own export folder as the Mac does and reads back, so the desktop app saves the files wherever the person chooses and the host never writes to a path a client picks. `POST /v1/memory/forget-all`, `POST /v1/journal/clear` and `POST /v1/screen/captures/delete` need `{"confirm": true}` in the body and answer `400` without it, so a stray call does nothing. `POST /v1/screen/resume` resumes paused screen capture, which a phone cannot do (`POST /v1/screen/pause` has no resume for it). `POST /v1/inbox/review` starts "Review all now" and answers `{started: true}`. A Telegram user who sends /start to the bot shows as a bubble with id `telegram:<user id>`, Allow and Deny. `GET /v1/bubbles` lists its buttons and `POST /v1/bubbles/:id/actions/:action` presses them only for the desktop app on this computer; a phone sees it as `mac_only` without buttons, as before. `GET /v1/settings/voices` answers `{voices: [{id, label}]}`, the voices the speech server offers for the saved speech model (empty when it has no list). `POST /v1/settings/voice-preview` speaks one line with the saved voice, speed and speech model and answers `{ok, message, chunks}`, where `chunks` are the WAV audio of each sentence in base64 for the desktop app to play; the host plays nothing, and a server that cannot speak answers `ok: false` with its message. `GET /v1/voice/words` answers `{words: [{id, term, misheard}]}`, the personal word list (`id` is the term in lower case); `POST /v1/voice/words` with `{term, misheard}` adds an entry or merges the forms into the one with the same spelling, `PATCH /v1/voice/words/:id` replaces one (`409` when the new spelling belongs to another entry) and `DELETE /v1/voice/words/:id` removes one, each answering the whole list. `GET /v1/settings/speech-models` answers the on-device speech models of a host that can run them: `{supported, message, preparing, models: [{id, title, model_name, state, fraction, message, bytes_on_disk, estimated_bytes, required}], ready, downloading, total_bytes, missing_bytes, engines: [{id, name}]}`, where `state` is `notDownloaded`, `downloading`, `ready` or `failed`. `POST /v1/settings/speech-models/download` with an optional `{id}` starts that model or every missing required one, `/cancel` stops a running download (the partial files stay), `/remove` with `{confirm: true}` and an optional `{id}` deletes that model or all, and `/warm-up` with `{engine}` loads an engine that is ready; each answers the same state. `voice.transcriptionModel` is a key of `PATCH /v1/settings` (the language is always detected from the speech). A host that has no such models (the Windows and Linux host) answers `503`. `GET /v1/settings/models` answers what the Mac's Settings > Models lists: `{supported, message, preparing, groups: [{id, title, in_use_text, footer, rows: [{id, name, detail, size_bytes, state, fraction, message, runs_on, in_use_text, chosen, actions, memory_text, speed_level, ratings: [{code, label}], delete_confirmation}]}]}`. The groups are `speechToText`, `textToSpeech` and `speakerLabels`, and the row ids are `transcription`, `whisper`, `whisperLargeV3`, `speech`, `supertonic` and `speakers`. `actions` is a list of `download`, `cancel`, `retry`, `use` and `delete`. `in_use_text` on a group is set when a speech server does the work, and on a row it names what the model is used for. `delete_confirmation` is the text to ask before deleting, or `null` when nothing uses the model. `POST /v1/settings/models/download` and `/cancel` with `{id}` act on that one model only (`400` for an unknown id), `/delete` with `{id, confirm: true}` deletes only that model and answers `400` without `confirm`, and `/use` with `{id}` makes a downloaded speech-to-text model `voice.transcriptionModel` and a downloaded text-to-speech model the on-device speech model (`400` for speaker labels or a model that is not downloaded). Each answers the same state as the `GET`, and a host without on-device models answers `503` to all of them. `PUT /v1/settings/project-rules` with `{rules: [{pattern, project}]}` replaces the rules that file time under a project, drops blank and repeated patterns, keeps at most 50 and answers the saved list. `review.enabled`, `review.weekday` (1 is Sunday), `review.hour` and `review.minute` are keys of `PATCH /v1/settings`, and `GET /v1/settings` carries `review` with `projectRules`. `voiceMode.silenceSeconds` (5 to 120), `voiceMode.endPauseSeconds` (1 to 10) and `voiceMode.speakJobUpdates` are keys too. `POST /v1/devices/short-code` with `{code}` hands a phone's six-digit code to the host and answers `{matched, message}`. `POST /v1/devices/pair-mac` with `{link}` pairs the host to another Mac and starts syncing with it, answers `{name}` once the other Mac has allowed it, `400` for a bad or unencrypted link, and `503` on a host without sync. `GET /v1/settings/job-host` answers `{runs_jobs, choices: [{node, name, this_mac, host}]}` and `PUT` with `{node}` makes a machine the background jobs host; both answer `503` on a host without it. `GET /v1/settings/sessions` answers what the Mac's Settings, General shows for sessions: `{open_in, can_open, open_choices: [{id, name}], track_agents, can_watch, agents: [{id, name, present, watched, note, config_file}]}`. `open_choices` are the apps installed on the server's computer plus a saved choice that is gone (named from the built-in list, else its bundle id), and are empty when `can_open` is false (a host that cannot open windows). `agents` are the coding agents found on the server or already watched, in a fixed order, and are empty when `can_watch` is false (the Windows host). `PUT` takes exactly one of `{open_in}` (`auto` or a bundle id of 1 to 200 characters), `{track_agents}` (true or false) and `{watch: {id, on}}`, writes only the config (the host adds or removes the agent's hooks as it does for a change made on the Mac), answers the same state, and answers `400` for anything else; `track_agents` and `watch` answer `503` when `can_watch` is false. `POST /v1/devices/pairing` makes a new single-use pairing code (the older ones stop working) and answers `{link, expires}`, where `link` is the `ironpet://pair` link over `http://127.0.0.1:<port>` that the desktop app turns into the link a phone scans, with the address and certificate pin of its own TLS front. `DELETE /v1/devices/:id` revokes a paired device (`400` for the caller's own device, `404` for none). `POST /v1/devices/revoke-others` with `{confirm: true}` revokes every device except the caller's, makes a new certificate, and answers `{revoked, fingerprint}`. `GET /v1/devices` rows also carry `created` and `origin`, and `remote.machineName` is a key of `PATCH /v1/settings`, and so are `replyDraft.agent` and `replyDraft.model` (text or null) and `replyDraft.myNames` (a list of up to 50 texts); `GET /v1/settings` carries them as `replyDraft: {agent, model, myNames}`, which an older host leaves out. `GET /v1/settings/telegram` answers the Mac's Telegram accordion as `{enabled, status: {state: off|connecting|connected|failed, bot, message, at}, has_token, keychain_access_needed, pending: [{id, name, username}], users: [{id, name, username}]}`, and never the token. `PUT /v1/settings/telegram/token` with `{token}` (up to 512 characters) stores the bot token in the host's secret store and an empty token removes it. `POST /v1/settings/telegram/test` asks Telegram who the token belongs to and answers `{ok, message}`. `POST /v1/settings/telegram/pending/:id/allow` and `/deny` answer a pairing request (`404` when none waits), `POST /v1/settings/telegram/users` with `{id}` allows a user by id, and `DELETE /v1/settings/telegram/users/:id` removes one. Each of those answers the same state. A host that runs no Telegram bridge answers `503`. `GET /v1/settings/screen` answers `{last_skip, actions: [{title, at, line}]}`: why the last screen capture was skipped (`null` when none was, or the host has no capture) and the latest 20 desktop actions agents took, newest first, which the Mac's Screen page shows as Last skipped and Recent actions. `actions` is empty on a host with no desktop control, and `GET /v1/settings` says so with `host.desktop_control`. `GET /v1/settings/meetings` answers what the Mac's Meetings page shows besides its switches: `{recording_supported, speakers: [{id, name, seconds, line?, suggestion?, has_clip}], names, voices: [{id, name, seconds}], voices_locked, has_voice_file, can_regenerate_summary, regenerating_summary, keep_recordings, keep_options: [{id, label}]}`, where `speakers` are the unnamed voices of the last meeting and `names` are the names to offer while typing. `PUT /v1/settings/meetings/keep-recordings` with `{value}` (`7`, `30`, `90` or `forever`) sets how long each device keeps meeting audio. `POST /v1/settings/meetings/speakers/:id` with `{name}` names a voice of the last meeting, or with `{dismiss: true, mixed}` stops asking about it, and `GET /v1/settings/meetings/speakers/:id/clip` answers `{wav, seconds}`, the clip to play, as base64 WAV. `POST /v1/settings/meetings/regenerate-summary` summarises the last meeting again with those names (`409` when there is nothing to summarise). `PATCH /v1/settings/meetings/voices/:id` with `{name}` renames a stored voice and the speaker in its past meetings (`400` for an empty name or one another voice has), `DELETE /v1/settings/meetings/voices/:id` forgets one and `POST /v1/settings/meetings/voices/forget-all` with `{confirm: true}` forgets all. Each write answers the same state as the `GET`. A host that cannot record answers `503` to the speaker and voice routes, and its `GET` has `recording_supported: false`; Keep recordings is saved there too. `POST /v1/settings/voice-test` sends the Mac's quiet test clip to the saved voice server and answers `{ok, message}`; the key is read from the secret store and appears in neither the answer nor a log line. These routes are desktop only. A host without the part they act on answers `503` ("... is not available on this host"): the Windows and Linux host has no screen capture or meeting recording, and the desktop app's `GET /v1/settings` carries `host: {memory, journal, screen, meeting_recording, desktop_control}` so a page can say why a control does nothing.
- The first-run screens of the desktop app use these routes, all desktop only. The Mac app and the Windows and Linux host both attach the helpers behind them, so they work on a PC: the agent probe runs on the host's own process spawner, the built-in agent downloads the Pi release for the host's system (`pi-darwin-*.tar.gz` on a Mac, `pi-linux-*.tar.gz` on Linux and `pi-windows-x64.zip` on Windows, each checked against the release's SHA-256 sums) and keeps its key in the host's secret store, and a pet is drawn as a background job on the chat's agent and applied as the host's pet. A host that attached none of them answers `503` ("The first-run setup is not available on this host"). `GET /v1/onboarding/agent-models?agent=<id>` starts the agent, opens a session in a scratch folder and answers `{models: [{id, name}], available}`; `available` is false, with no models, when the agent cannot start, needs a sign-in or lists none, and an entry the agent calls its default is left out. `GET /v1/onboarding/builtin-agent` answers the built-in agent's download as `{state: not_installed|installing|ready|failed, phase?, detail?, fraction?, version?, message?, provider, providers: [{id, name, key_set}]}` and never a key. `POST /v1/onboarding/builtin-agent/install` starts the download of the Pi release, which the host checks against the release's published SHA-256 sums before it unpacks it, and answers the state at once. `PUT /v1/onboarding/builtin-agent/key` with `{provider, key}` (`anthropic`, `openai` or `openrouter`, a key of up to 512 characters) stores the key in the host's secret store, makes the provider the built-in agent's and answers the state; a blank key removes the saved one, and a body with only `provider` changes the provider and keeps every key. `POST /v1/onboarding/pet` with `{description}` draws a pet as a background job on the chat's agent, as the Mac's "Create your own" does, and answers `{state, description?, name?, reason?}` at once (`400` for a blank description). `GET /v1/onboarding/pet` answers the same shape: `idle`, `creating`, `ready` (the new pet is already the host's pet, `name` is its name) or `failed` (`reason` says why). The pet the person has stays until the new sheet is in use.
- Relayed browser sign-ins. A sign-in returns the browser to a loopback address, and a browser on another computer cannot reach the server's. `POST /v1/composio/sign-in`, `POST /v1/connections/apps/:slug/connect` and `POST /v1/connections/custom` (auth `oauth`) therefore take an optional `redirect` in the body, exactly `http://127.0.0.1:<port>/callback` with a port from 1024 to 65535 and no query, user or fragment (anything else is `400`). The desktop app listens there itself, on `127.0.0.1` only. A desktop app on the server's own computer ignores `redirect` and uses the host's listener. A paired phone or desktop app on another computer that sends a valid `redirect` gets a relay, and the answer adds `redirect_id`. Without `redirect` it gets `403 server_computer_only`. The server registers the app's address with the service, keeps the PKCE verifier and does the token exchange. The browser lands on the app's listener, which accepts only the `state` of the authorize URL, and the app posts the callback address to `POST /v1/redirects/:id` with `{url}`. The answer is `{}`. The id is `404` when unknown or started by another device, `409` when the relay already got a callback, was cancelled or expired, and `400` when the scheme, host, port or path differ from the registered `redirect`. A relay takes one callback and expires after 300 seconds with "The sign-in was not finished in time.". `DELETE /v1/connections/sign-ins/:id` and `DELETE /v1/composio/sign-in` end a waiting sign-in with "The sign-in was cancelled." and answer as `GET` does. The callback address holds the one-time code, so no answer and no log repeats it.
- The host keeps secrets in `~/.ironpet/secrets/`, one file each, encrypted with DPAPI on Windows and readable by the owner only elsewhere. No route answers a secret and none logs one.
- `GET /v1/composio` answers the Composio account: `state` (`signed_out`, `signing_in` or `signed_in`), `account`, `uses_api_key`, `can_disconnect`, `loading`, `error` and `apps: [{slug, name, connected, account, accounts, sign_in}]`. `accounts` is `[{id, label}]`, one per active account, where `label` is the email Composio shows or null. `sign_in` is `browser`, `none`, `dcr_oauth`, `own_app` or `api_key`. The apps are the picked apps plus the ones the host knows are connected (see `composio-apps.json` in the data folder), not the whole catalogue. `?refresh=1` reads the apps from Composio again, which the desktop app does when its window gets focus after Connect. `PUT /v1/composio/key` with `{key}` signs in with a Composio API key, stored in the secret store and never answered. `DELETE /v1/composio` signs out and clears the known-app file. `POST /v1/composio/apps/:slug/connect` lists the app first and answers `{connected: true}` when Composio already has an active account, and otherwise answers `{url}`, the page where the person approves the connection. `POST /v1/composio/apps/:slug/disconnect` removes every active account of the app, for a browser sign-in and for an API key, and answers the account like `GET /v1/composio`. When Composio refuses it answers `502` with Composio's text, and the desktop app then opens Composio's manage page. `can_disconnect` is true whenever the state is `signed_in`. `GET /v1/composio/catalog` answers `{categories: [{name, apps: [{slug, name, description, category, sign_in, mark, route, url}]}], total}`, the picked apps by category in display order, and `total` is the size of the whole catalogue. `GET /v1/composio/search?q=` answers `{apps: [{slug, name, description, category, sign_in, mark, route, url}]}`: up to 50 apps of the whole catalogue whose name or slug matches `q`, best match first, and an empty list for a blank `q`. `mark` is "Needs an API key" for `api_key`, "Needs your own OAuth app" for `own_app`, "Sign-in may need extra steps" for `dcr_oauth`, and null otherwise. The catalogue is compiled into the host, so these two routes make no request to Composio and work signed out. All eight routes, reads included, are desktop only, because the list of apps is account data. A host with no Composio account answers `503` for the account routes. `POST /v1/composio/sign-in` starts the browser sign-in the Mac page has and answers `{url}`, the Composio page the desktop app opens in the system browser. The host listens on a free port of `127.0.0.1` for the redirect, finishes the sign-in itself, and `GET /v1/composio` reports `signing_in` until it is `signed_in`, or `signed_out` with the `error` when the page was not finished within 5 minutes. It answers `409` while a sign-in waits and `503` on a host with no listener for the redirect. `route` of a catalogue entry is `direct` when the app has its own MCP server (`url`, otherwise null) and `composio` for the rest. The connections routes manage the apps connected straight to a server and the user's custom servers, and are desktop only too: `GET /v1/connections` answers `{connections: [{id, app, name, route, url, command, arguments, environment_names, auth, header_name, enabled, has_secret}], problems}`, where `route` is `direct` or `custom`, `auth` is `oauth`, `token`, `header` or `none`, and `has_secret` says whether a secret is stored. No route answers a secret value. `?check=1` also tries every turned-on custom server with an address and fills `problems` with `{id: message}`. `POST /v1/connections/apps/:slug/connect` answers `{connected: true}` for a direct app that is connected already, and otherwise `{sign_in, url}`: the host listens on a free port of `127.0.0.1`, the desktop app opens `url`, and the host finishes the sign-in when the browser comes back. `GET /v1/connections/sign-ins/:id` answers `{state, error, connection_id}` with `state` `waiting`, `done` or `failed`, and `DELETE` on it cancels a waiting sign-in (`failed`, `error` "cancelled"). A direct connect never contacts Composio. It answers `400` for an app with no direct server and `503` on a host with no listener. `DELETE /v1/connections/:id` revokes the sign-in where the server allows it, deletes the secret and the record, and `PATCH /v1/connections/:id` with `{enabled}` turns a connection on or off. Both answer `{connections}`. `POST /v1/connections/custom/test`, `POST /v1/connections/custom` and `PUT /v1/connections/custom/:id` take `{id?, name, url or command, arguments, auth, token, header_name, header_value, environment: {NAME: value}, confirmed}`. Test answers `{tools: [{name, description}]}` or `502` with the server's error, and runs a command only with `confirmed: true`. Add answers `{connection}`, or `{sign_in, url}` for `auth` `oauth`. Update answers `{connection}`. Secrets go to the secret store, never to `connections.json`. A blank `token`, `header_value` or environment value on a test with an `id`, or on an update, keeps the stored value, so an edit form never receives a secret. The user, through the local desktop app, can add or change any custom server. A paired phone or desktop app can add or change one that has a URL, and gets `403 server_computer_only` for one that runs a command or needs an OAuth sign-in.

### Route decisions

Every route that reaches `requireDesktop()`, `desktopOnly()`, `RemoteComposio` or `RemoteConnections` (`desktop`), `RemoteChat.runtime(desktop:)`, `authorizeScreen(implicit:)`, `RemoteResources.bubbles(desktop:)` or the dashboard `relay` is listed here with its decision. "Open to every paired client" means a paired phone or desktop app, or the desktop app on the server's own computer, may call it. "Open to every paired device" means the route has no desktop check at all, so a phone may call it too; it is listed because it runs through the same host code. "Server's computer only" means a paired phone or desktop app gets `403 server_computer_only`. These routes hand out a link that names the server's loopback address, would sign out the desktop app of the server's computer, join the server to another Mac for sync. `PairedClientRouteTableTests.testEveryGatedRouteIsInTheRouteTable` fails when a gated route in `RemoteServer.swift` or `RemoteAPIKeyRoutes.swift` is missing from this table.

| Route | Decision | Reason |
|---|---|---|
| `GET /v1/devices` | open to every paired client | the list shows `full_control` for each device. Reading it changes nothing. |
| `POST /v1/devices/pairing` | server's computer only | the link names the server's loopback address and carries no certificate, so only the desktop app on the server's computer can use it. |
| `DELETE /v1/devices/:id` | open to every paired client | the same as Revoke in Settings → Devices. The caller's own device answers `400`. A removed device's next call is `401`. |
| `POST /v1/devices/revoke-others` | server's computer only | it would sign out the desktop app of the server's computer too. |
| `POST /v1/automations/:id/approve` | open to every paired client | the same as the Approve button on the Mac. A watch or a Mac sync peer gets `403 desktop_only`. |
| `POST /v1/automations/:id/reject` | open to every paired client | the same as the Reject button on the Mac. Reject turns the automation off. |
| `GET /v1/settings/permissions` | open to every paired client | the permissions of the server process, as the Mac's Settings → Permissions shows them. |
| `PUT /v1/settings/project-rules` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/settings/screen` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/settings/skills` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/skills/:name/install` | open to every paired client | what the Mac's own Settings pages and views do. |
| `DELETE /v1/settings/skills/:name` | open to every paired client | what the Mac's own Settings pages and views do. |
| `PUT /v1/settings/skills/auto-update` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/settings/meetings` | open to every paired client | what the Mac's own Settings pages and views do. |
| `PUT /v1/settings/meetings/keep-recordings` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/meetings/speakers/:id` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/settings/meetings/speakers/:id/clip` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/meetings/regenerate-summary` | open to every paired client | what the Mac's own Settings pages and views do. |
| `PATCH /v1/settings/meetings/voices/:id` | open to every paired client | what the Mac's own Settings pages and views do. |
| `DELETE /v1/settings/meetings/voices/:id` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/settings/meetings/voice-key` | open to every paired client | what the Mac's own Settings pages do with "Copy voice key". The key opens every stored voiceprint, so no watch or Mac sync peer gets it. |
| `PUT /v1/settings/meetings/voice-key` | open to every paired client | what the Mac's own Settings pages do with "Enter voice key". |
| `POST /v1/settings/meetings/voices/forget-all` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/settings/job-host` | open to every paired client | what the Mac's own Settings pages and views do. |
| `PUT /v1/settings/job-host` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/settings/sessions` | open to every paired client | what the Mac's own Settings pages and views do. |
| `PUT /v1/settings/sessions` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/devices/pair-mac` | server's computer only | pairing for sync is set up on the server's computer, and a Mac that pairs with a link still waits for Allow. |
| `POST /v1/devices/short-code` | open to every paired client | the same as typing a phone's code in Settings → Devices on the Mac. |
| `PUT /v1/devices/:id/screen` | open to every paired client | the same as the Screen text switch in Settings → Devices on the Mac. |
| `PUT /v1/devices/:id/full-control` | open to every paired client | kept for an old desktop app: it writes nothing and answers `{id, full_control: true}` for a phone or a desktop app. The caller's own device answers `400`. |
| `GET /v1/devices/me` | open to every paired client | every device reads its own row. `full_control` and `same_machine` say what it may do. |
| `GET /v1/screen/status` | open to every paired client | a paired phone or desktop app reads it without the Screen text scope. A watch needs the scope. |
| `GET /v1/screen/changes` | open to every paired client | a paired phone or desktop app reads it without the Screen text scope. A watch needs the scope. |
| `GET /v1/screen/captures/:id` | open to every paired client | a paired phone or desktop app reads it without the Screen text scope. A watch needs the scope. |
| `GET /v1/screen/search` | open to every paired client | a paired phone or desktop app reads it without the Screen text scope. A watch needs the scope. |
| `GET /v1/screen/recent` | open to every paired client | a paired phone or desktop app reads it without the Screen text scope. A watch needs the scope. |
| `GET /v1/screen/apps` | open to every paired client | a paired phone or desktop app reads it without the Screen text scope. A watch needs the scope. |
| `POST /v1/screen/pause` | open to every paired client | a paired phone or desktop app reads it without the Screen text scope. A watch needs the scope. |
| `GET /v1/settings/file` | open to every paired client | answers a path on the server. A client on another computer cannot open it. |
| `GET /v1/automations/file` | open to every paired client | answers a path on the server. A client on another computer cannot open it. |
| `DELETE /v1/automations/logs` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/dashboards/:id/view` | open to every paired client | relays to the Mac that hosts the dashboard, as the Mac's own window does. |
| `POST /v1/dashboards/:id/click` | open to every paired client | relays to the Mac that hosts the dashboard, as the Mac's own window does. |
| `POST /v1/dashboards/:id/back` | open to every paired client | relays to the Mac that hosts the dashboard, as the Mac's own window does. |
| `POST /v1/dashboards/:id/answer` | open to every paired client | relays to the Mac that hosts the dashboard, as the Mac's own window does. |
| `POST /v1/dashboards/:id/close` | open to every paired client | relays to the Mac that hosts the dashboard, as the Mac's own window does. |
| `POST /v1/dashboards/:id/approve` | open to every paired client | relays to the Mac that hosts the dashboard, as the Mac's own window does. |
| `POST /v1/dashboards/:id/deny` | open to every paired client | relays to the Mac that hosts the dashboard, as the Mac's own window does. |
| `GET /v1/notifications` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/notifications/read-all` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/notifications/:id` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/notifications/:id/read` | open to every paired client | what the Mac's own Settings pages and views do. |
| `DELETE /v1/dashboards/:id` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/dashboards/:id/reset-approval` | open to every paired client | what the Mac's Capabilities sheet does with "Ask again". The dashboard waits for a decision again. |
| `GET /v1/dashboards/:id/script` | open to every paired client | answers a path on the server. A client on another computer cannot open it. |
| `GET /v1/meetings/details` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/meetings/:id/audio` | open to every paired client | the user's own recording, as in the Mac's Meetings page. Not part of Screen text. |
| `POST /v1/meetings/:id/title` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/meetings/:id/speaker` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/meetings/:id/suggestions/dismiss` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/settings` | open to every paired client | the desktop sections are added for a device that passes the rule. |
| `PATCH /v1/settings` | open to every paired client | the keys of the phone's settings and of the Mac's own Settings pages, each checked against its rule. |
| `GET /v1/journal/days` | open to every paired client | a paired phone or desktop app reads it without the Screen text scope. A watch needs the scope. |
| `GET /v1/journal/apps/icon` | open to every paired client | a paired phone or desktop app reads it without the Screen text scope. A watch needs the scope. |
| `GET /v1/journal/:day` | open to every paired client | a paired phone or desktop app reads it without the Screen text scope. A watch needs the scope. |
| `GET /v1/prompts` | open to every paired device | reading changes nothing and the Mac's own pages need it, so every paired device may read it, a watch too. Only the writes are desktop only. |
| `GET /v1/prompts/:id` | open to every paired device | reading changes nothing and the Mac's own pages need it, so every paired device may read it, a watch too. Only the writes are desktop only. |
| `PUT /v1/prompts/:id` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/prompts/:id/reset` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/prompts/:id/keep` | open to every paired client | what the Mac's own Settings pages and views do. |
| `PUT /v1/settings/voice-key` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/api-keys` | open to every paired client | what the Mac's own Settings, API keys page does. A value only goes in. |
| `POST /v1/api-keys` | open to every paired client | what the Mac's own Settings, API keys page does. A value only goes in. |
| `PUT /v1/api-keys/selected/:use` | open to every paired client | what the Mac's own Settings, API keys page does. A value only goes in. |
| `PATCH /v1/api-keys/:id` | open to every paired client | what the Mac's own Settings, API keys page does. A value only goes in. |
| `PUT /v1/api-keys/:id/value` | open to every paired client | what the Mac's own Settings, API keys page does. A value only goes in. |
| `DELETE /v1/api-keys/:id` | open to every paired client | what the Mac's own Settings, API keys page does. A value only goes in. |
| `GET /v1/settings/agent-setup` | open to every paired client | what the Mac's own Settings, General page does, on the server's computer. No answer holds a sign-in code or token. |
| `POST /v1/settings/agent-setup/claude/download` | open to every paired client | what the Mac's own Settings, General page does, on the server's computer. No answer holds a sign-in code or token. |
| `DELETE /v1/settings/agent-setup/claude/download` | open to every paired client | what the Mac's own Settings, General page does, on the server's computer. No answer holds a sign-in code or token. |
| `POST /v1/settings/agent-setup/claude/sign-in` | open to every paired client | what the Mac's own Settings, General page does, on the server's computer. No answer holds a sign-in code or token. |
| `DELETE /v1/settings/agent-setup/claude/sign-in` | open to every paired client | what the Mac's own Settings, General page does, on the server's computer. No answer holds a sign-in code or token. |
| `POST /v1/settings/agent-setup/claude/sign-out` | open to every paired client | what the Mac's own Settings, General page does, on the server's computer. No answer holds a sign-in code or token. |
| `POST /v1/settings/agent-setup/chatgpt/sign-in` | open to every paired client | what the Mac's own Settings, General page does, on the server's computer. No answer holds a sign-in code or token. |
| `DELETE /v1/settings/agent-setup/chatgpt/sign-in` | open to every paired client | what the Mac's own Settings, General page does, on the server's computer. No answer holds a sign-in code or token. |
| `POST /v1/settings/agent-setup/chatgpt/sign-out` | open to every paired client | what the Mac's own Settings, General page does, on the server's computer. No answer holds a sign-in code or token. |
| `PUT /v1/settings/agent-programs` | open to every paired client | what the Mac's own Settings, General page does, on the server's computer. No answer holds a sign-in code or token. |
| `GET /v1/composio` | open to every paired client | account data and connections the desktop app manages, as the Mac's Settings → Connections page does. |
| `GET /v1/composio/catalog` | open to every paired client | account data and connections the desktop app manages, as the Mac's Settings → Connections page does. |
| `GET /v1/composio/search` | open to every paired client | account data and connections the desktop app manages, as the Mac's Settings → Connections page does. |
| `POST /v1/composio/sign-in` | open to every paired client | a desktop app on another computer sends `redirect` and the server relays the sign-in (see Relayed browser sign-ins). Without `redirect` it gets `403 server_computer_only`. |
| `DELETE /v1/composio/sign-in` | open to every paired client | ends the sign-in that waits for the browser, so the button works again. |
| `PUT /v1/composio/key` | open to every paired client | account data and connections the desktop app manages, as the Mac's Settings → Connections page does. |
| `DELETE /v1/composio` | open to every paired client | account data and connections the desktop app manages, as the Mac's Settings → Connections page does. |
| `POST /v1/composio/apps/:slug/connect` | open to every paired client | account data and connections the desktop app manages, as the Mac's Settings → Connections page does. |
| `POST /v1/composio/apps/:slug/disconnect` | open to every paired client | account data and connections the desktop app manages, as the Mac's Settings → Connections page does. |
| `GET /v1/memory/pages/:ref/details` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/memory/pages/:ref/rename` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/memory/pages/:ref/merge` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/memory/user/remove` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/memory/cleanup` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/memory/cleanup/apply` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/memory/cleanup/skip` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/memory/export` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/memory/forget-all` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/journal/:day/regenerate` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/journal/clear` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/screen/captures/delete` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/screen/resume` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/screen/captures` | open to every paired client | text the desktop app read on its own computer and sends to keep in this server's screen history. A watch or a Mac sync peer gets 403. |
| `POST /v1/inbox/review` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/settings/voices` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/voice-preview` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/voice/words` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/voice/words` | open to every paired client | what the Mac's own Settings pages and views do. |
| `PATCH /v1/voice/words/:id` | open to every paired client | what the Mac's own Settings pages and views do. |
| `DELETE /v1/voice/words/:id` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/onboarding/agent-models` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/onboarding/builtin-agent` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/onboarding/builtin-agent/install` | open to every paired client | what the Mac's own Settings pages and views do. |
| `PUT /v1/onboarding/builtin-agent/key` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/onboarding/pet` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/onboarding/pet` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/settings/speech-models` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/speech-models/download` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/speech-models/cancel` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/speech-models/remove` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/speech-models/warm-up` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/settings/models` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/models/download` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/models/cancel` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/models/delete` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/models/use` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/settings/telegram` | open to every paired client | what the Mac's own Settings pages and views do. |
| `PUT /v1/settings/telegram/token` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/telegram/test` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/telegram/pending/:id/allow` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/telegram/pending/:id/deny` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/telegram/users` | open to every paired client | what the Mac's own Settings pages and views do. |
| `DELETE /v1/settings/telegram/users/:id` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/settings/voice-test` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/writing-style` | open to every paired device | reading changes nothing and the Mac's own pages need it, so every paired device may read it, a watch too. Only the writes are desktop only. |
| `GET /v1/writing-style/drafts` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/writing-style` | open to every paired client | what the Mac's own Settings pages and views do. |
| `PATCH /v1/writing-style/:id` | open to every paired client | what the Mac's own Settings pages and views do. |
| `DELETE /v1/writing-style/:id` | open to every paired client | what the Mac's own Settings pages and views do. |
| `GET /v1/connections` | open to every paired client | account data and connections the desktop app manages, as the Mac's Settings → Connections page does. |
| `POST /v1/connections/apps/:slug/connect` | open to every paired client | relayed like `POST /v1/composio/sign-in`. |
| `POST /v1/redirects/:id` | open to every paired client | the desktop app hands over the callback of a relayed sign-in it started. Another device's id is `404`. |
| `GET /v1/connections/sign-ins/:id` | open to every paired client | account data and connections the desktop app manages, as the Mac's Settings → Connections page does. |
| `DELETE /v1/connections/sign-ins/:id` | open to every paired client | account data and connections the desktop app manages, as the Mac's Settings → Connections page does. |
| `POST /v1/connections/custom/test` | open to every paired client | what the Mac's own Settings pages and views do. |
| `POST /v1/connections/custom` | open to every paired client | open. An OAuth sign-in is relayed like `POST /v1/composio/sign-in`. |
| `PUT /v1/connections/custom/:id` | open to every paired client | what the Mac's own Settings pages and views do. |
| `PATCH /v1/connections/:id` | open to every paired client | account data and connections the desktop app manages, as the Mac's Settings → Connections page does. |
| `DELETE /v1/connections/:id` | open to every paired client | account data and connections the desktop app manages, as the Mac's Settings → Connections page does. |
| `POST /v1/chat/runtime` | open to every paired client | approving the runtime download is the user's choice, made on a device the user allowed. Answers `mac_only` to a device that does not pass. |
| `GET /v1/bubbles` | open to every paired client | open. A bubble with a Mac-only decision keeps its buttons for a paired phone or desktop app; a watch or a Mac sync peer sees an empty `actions` list. |
| `POST /v1/bubbles/:id/actions/:action` | open to every paired client | open to a paired phone or desktop app, also for a bubble with a Mac-only decision (a request to pair without a code, the Remove of a paired notice, an automation's Approve and Reject, a chat tool or desktop control approval, Telegram). A watch or a Mac sync peer gets `404`. |

## Differences between RPC and REST

A method and its REST route do the same thing, but the two bodies are not the same JSON yet.

- RPC results and params are the in-process `Codable` values of IronPetCore, with camelCase keys (`includeDone`, `sourceRef`).
- REST bodies are the IronPetKit types that the iOS app decodes (`RemoteSuggestion` and the others), with the snake_case keys the Kit declares (`source_ref`). Core PR 10 moved the inbox and resource routes onto them.
- REST reports a failure with an HTTP status and `{"error": {"code", "message"}}`. RPC reports it as `error` above. The `code` string is the same `APIError` name in both.

Neither side changes in core PR 11. The conformance tests pin the RPC side only.

## Pairing with a code

`POST /v1/pair` takes `{code, device_name, device_kind?, node_id?, public_key?, peer?}` and answers `202` with `{pairing_id, secret, expires_in}`. The code is 128 random bits, works once and for 300 seconds, and five wrong codes close every open code. More than five attempts a minute get `429`. A wrong, used or old code gets `401` and adds no device.

For `device_kind` `phone` (the default) and `windows`, a valid code is the whole check. The first `GET /v1/pair/:id` with `X-Pairing-Secret` answers `{"status": "allowed", token, device_id, ...}`, with no Allow on the server's computer. A phone and a `windows` device both have full access from that moment, and neither holds a scope. The Mac and every paired phone and desktop app show the notice "<device> paired with <server>" with a Remove button (the bubble `remote-paired:<device id>`), except for the desktop app that paired on the server's own loopback listener. For `device_kind` `mac` the request waits for Allow as before, and `POST /v1/pair/ask` waits for Allow too.

## Pairing that starts on the phone

Two unauthenticated routes let a phone ask for a pairing without a code from the Mac (issue 704). Neither hands out a token.

1. `POST /v1/pair/ask`, request `{"device_name", "nonce_commit", "node_id"?, "short_code"?, "device_kind"?}`. `nonce_commit` is the lowercase hex SHA-256 of a nonce the phone chose, written as text. The nonce is 16 to 64 hex digits. `short_code` is the fallback's eight characters from `ABCDEFGHJKLMNPQRSTUVWXYZ23456789`. `device_kind` is `phone` (the default, also for null or a missing field) or `windows` for a desktop app. `mac`, `watch`, any other text and a value that is not a string get `400` and add nothing. Answer `202`: `{"pairing_id", "secret", "expires_in": 120, "mac_nonce", "device_kind"}`. `device_kind` is the kind the device gets on Allow, so a client can tell an older server that leaves it out. On Allow a `windows` device and a phone both have full access and hold no scope. The Allow bubble for either says that Allow gives the device full access to ironpet on this server.
2. `POST /v1/pair/:id/reveal` with the header `X-Pairing-Secret`, request `{"nonce"}`. The Mac checks that the SHA-256 of `nonce` equals the commitment. A wrong nonce ends the request, so there is one try. Answer `200` `{"status": "revealed"}`.

The phone polls `GET /v1/pair/:id` with `X-Pairing-Secret` as after `POST /v1/pair`, with the same answers.

The comparison digits are the first four bytes of `SHA-256("ironpet-pair|" + fingerprint + "|" + nonce + "|" + mac_nonce)` as a big-endian number modulo 1,000,000, written with six digits. `fingerprint` is the lowercase hex SHA-256 of the certificate. The phone uses the certificate it saw on the connection and the Mac uses its own. A device in the middle must present a certificate of its own, so the two sides compute different digits unless it can pick a nonce that makes them equal. The commitment stops that: the phone fixes its nonce before it sees the Mac's, and reveals it only after the Mac's nonce has arrived, so the device in the middle has to choose the Mac's nonce for the phone before it knows the phone's.

The Mac shows its Allow bubble, with the digits, after the reveal. With a `short_code` it also waits until the same code is typed under Settings → Devices → Pair with a code, whichever comes last. Allow before that does nothing. `400` is a bad body, and `429` with `Retry-After` is a limit.

Limits: 5 asks a minute, 3 open requests, 1 waiting Allow bubble, 120 seconds to live, and 5 typed codes a minute, after which typing is locked for the rest of the minute.

The Mac announces `_ironpet._tcp` over Bonjour while its HTTPS listener runs, with its computer name as the service name, its port, and a TXT record `v=1`. Nothing secret is in it.

## Choosing an agent and a pet from a client

The desktop shell's first-run screens and Settings use routes that already exist, and one added for the runtime download (`POST /v1/chat/runtime`, below).

- `GET /v1/chat/current` carries `agent` (`{id, name}`, the agent the chat uses), `options.agents` (`[{id, name}]`) and `notice`. A host without a Mac app lists in `options.agents` the agents whose program is on its PATH and starts none of them, so the list holds only installed agents. The default agent is missing from it on a machine without that CLI. `notice` is a sentence while the chat waits for something only the host can do. It names the machine the host runs on: "the Mac" on a Mac, "this PC" on Windows and "this computer" elsewhere, as in "Cursor needs you to sign in. Do it on this PC." A client takes a notice that contains "sign in" as "this agent needs a sign-in".
- `GET /v1/chat/current` also carries `runtime` (`{agent, name, size, installing, reason}`) while the chat waits for the runtime that runs the agent's adapter: `name` is "Node.js" on a Windows host and "Bun" on a Mac, `reason` says why the node on the PATH was not used. `POST /v1/chat/runtime` with `{"action": "install"}` starts the one-time download (`size` is the real download, "38 MB, 94 MB once unpacked" for Node.js) and the chat sends the waiting message again when it ends. `{"action": "decline"}` drops the offer. Only a device paired as `windows` may call it, because the approval belongs to the person at the host's machine. Any other device gets `403 mac_only`.
- `PATCH /v1/chat/options` with `{"agent": "<id>"}` changes the agent. It answers `409` while a turn runs and `400` for an id that is not in `options.agents`.
- `GET /v1/settings/pets?agent=` lists the pets of the gallery, each with `id`, `name`, `built_in`, `selected` and `sha256` (the hash of its sheet, which `GET /v1/assets/:sha256` serves), and answers `formats` (the sheet formats the host reads, `["PNG", "WebP"]` or `["PNG"]`) and `has_image` (whether the pet has an image of its own). `agent` is a pet's id. None, or the first pet, is the first pet, whose sheet is `pet.sprite`. For any other pet `selected` follows its record's `pet`. `POST /v1/settings/pet` with `{"id"}` picks one, `{"id", "agent"}` picks one for another pet, and `{"reset": true, "agent"?}` puts the pet back on its default image. An old client that sends `{"id"}` only keeps working. Every change publishes `assets.changed`. `POST /v1/settings/pets?agent=` takes one PNG or WebP sheet as the raw body (up to 20 MiB, `X-File-Name` is its name, percent encoded), copies it into the host's pets folder under an unused name and makes it the pet's image. The host checks the kind from the bytes: 415 names the formats it reads, 422 says the layout (1536 px wide, 8 columns of 192×208 cells), 413 is a body that is too large, and nothing changes in these cases. `POST /v1/settings/pets/build` with `{"description"}` installs the `ironpet-pets` skill where it is missing and answers `{"prompt": "/ironpet-pets <description>"}` for the client to send to the chat. It answers 400 for an empty description. A host with no pet folder serves Ghost, the Mac's default sheet, which it carries inside the executable.
- `DELETE /v1/devices/me` makes the host forget the calling device.

## REST routes

Every route `RemoteServer` registers, and the method that serves the same call. Routes with no method are about pairing, devices, uploads,
audio, or an area that is not on the wire yet.

| Route | RPC method |
|---|---|
| `POST /v1/pair` | none |
| `POST /v1/pair/ask` | none |
| `POST /v1/pair/:id/reveal` | none |
| `GET /v1/pair/:id` | none |
| `GET /v1/devices` | none |
| `PUT /v1/devices/:id/screen` | none |
| `PUT /v1/devices/:id/full-control` | none |
| `GET /v1/devices/me` | none |
| `DELETE /v1/devices/me` | none |
| `POST /v1/devices/watch` | none |
| `GET /v1/events` | none |
| `GET /v1/voice` | none |
| `GET /v1/phone-tools` | none |
| `GET /v1/terminal` | none |
| `GET /v1/suggestions` | `inbox.list` |
| `POST /v1/suggestions/:id/accept` | `inbox.done` |
| `POST /v1/suggestions/:id/reject` | `inbox.remove` |
| `POST /v1/suggestions/:id/reopen` | `inbox.reopen` |
| `GET /v1/suggestions/resolved` | `inbox.resolvedToday` |
| `GET /v1/needs-you` | `needsYou.list` |
| `POST /v1/needs-you/:id/focus` | `needsYou.focus` |
| `POST /v1/suggestions` | none |
| `POST /v1/suggestions/manual` | none |
| `POST /v1/suggestions/:id/edit` | none |
| `POST /v1/memory/facts` | none |
| `POST /v1/memory/facts/:ref/edit` | none |
| `PUT /v1/devices/me/agent` | none |
| `GET /v1/screen/status` | none |
| `GET /v1/screen/apps` | none |
| `GET /v1/screen/changes` | none |
| `GET /v1/screen/captures/:id` | none |
| `GET /v1/screen/search` | none |
| `POST /v1/screen/pause` | none |
| `GET /v1/tools` | none |
| `POST /v1/tools/call` | none |
| `POST /v1/tools/approvals/:id` | none |
| `GET /v1/dashboards` | `dashboards.list` |
| `GET /v1/dashboards/:id/view` | `dashboards.view` |
| `POST /v1/dashboards/:id/approve` | `dashboards.approve` |
| `POST /v1/dashboards/:id/deny` | `dashboards.deny` |
| `POST /v1/dashboards/:id/click` | `dashboards.click` |
| `POST /v1/dashboards/:id/answer` | `dashboards.answer` |
| `POST /v1/dashboards/:id/back` | `dashboards.back` |
| `POST /v1/dashboards/:id/close` | `dashboards.close` |
| `PATCH /v1/dashboards/:id` | `dashboards.setAppearance` |
| `GET /v1/automations` | `automations.list` |
| `POST /v1/automations` | `automations.create` |
| `POST /v1/automations/request` | none |
| `GET /v1/automations/:id` | `automations.get` |
| `PATCH /v1/automations/:id` | `automations.update` |
| `DELETE /v1/automations/:id` | `automations.delete` |
| `GET /v1/automations/:id/history` | `automations.history` |
| `GET /v1/automations/:id/log` | `automations.logs` |
| `POST /v1/automations/:id/pause` | `automations.setEnabled` |
| `POST /v1/automations/:id/resume` | `automations.setEnabled` |
| `POST /v1/automations/:id/approve` | `automations.approve` |
| `POST /v1/automations/:id/reject` | `automations.reject` |
| `GET /v1/settings/permissions` | none |
| `GET /v1/settings/skills` | none |
| `POST /v1/settings/skills/:name/install` | none |
| `DELETE /v1/settings/skills/:name` | none |
| `PUT /v1/settings/skills/auto-update` | none |
| `POST /v1/automations/:id/run-now` | `automations.runNow` |
| `GET /v1/memory` | none |
| `GET /v1/memory/pages/:ref` | none |
| `DELETE /v1/memory/pages/:ref` | none |
| `POST /v1/memory/facts/:ref/pin` | none |
| `DELETE /v1/memory/facts/:ref` | none |
| `GET /v1/meetings` | `meetings.list` |
| `GET /v1/meetings/state` | none. Besides the phone's fields it answers `recording_supported`, `elapsed_seconds`, `current_speaker` (null without a call roster) and `tracks` (`[{name, level}]` with `level` 0 to 1 while recording: `Me` and `Them`, or `Room`). |
| `POST /v1/meetings/stop` | `meetings.stop` |
| `POST /v1/meetings/start` | none. Only the desktop app on the server's own computer; a phone gets 404. Body `{"app"?: bundle id or "room"}`. 409 while a meeting is open, 400 for an app that is not running, 503 when meetings are off or the host cannot record. |
| `GET /v1/meetings/:id/summary` | none |
| `GET /v1/meetings/:id/transcript` | none |
| `POST /v1/meetings/:id/regenerate` | none |
| `POST /v1/meetings/:id/ask` | none |
| `POST /v1/meeting-uploads` | none |
| `GET /v1/meeting-uploads/:id` | none |
| `PUT /v1/meeting-uploads/:id` | none |
| `POST /v1/meeting-uploads/:id/complete` | none |
| `PUT /v1/meeting-recordings/:id/chunks/:index` | none |
| `POST /v1/meeting-recordings/:id/complete` | none |
| `DELETE /v1/meetings/:id` | `meetings.delete` |
| `GET /v1/settings` | `settings.get` |
| `PATCH /v1/settings` | `settings.patch` |
| `GET /v1/settings/file` | none |
| `GET /v1/settings/pets` | none |
| `POST /v1/settings/pet` | none |
| `POST /v1/settings/pets` | none |
| `POST /v1/settings/pets/build` | none |
| `POST /v1/settings/background` | none |
| `GET /v1/usage` | none |
| `GET /v1/journal/days` | none |
| `GET /v1/journal/:day` | none |
| `GET /v1/prompts` | none |
| `GET /v1/prompts/:id` | none |
| `PUT /v1/prompts/:id` | none |
| `POST /v1/prompts/:id/reset` | none |
| `POST /v1/prompts/:id/keep` | none |
| `GET /v1/writing-style` | none |
| `GET /v1/writing-style/drafts` | none |
| `POST /v1/writing-style` | none |
| `PATCH /v1/writing-style/:id` | none |
| `GET /v1/notifications` | none |
| `GET /v1/notifications/:id` | none |
| `POST /v1/notifications/:id/read` | none |
| `POST /v1/notifications/read-all` | none |
| `DELETE /v1/dashboards/:id` | none |
| `POST /v1/dashboards/:id/reset-approval` | none |
| `GET /v1/dashboards/:id/script` | none |
| `POST /v1/dashboards/:id/post` | none |
| `DELETE /v1/writing-style/:id` | none |
| `GET /v1/journal/apps/icon` | none |
| `POST /v1/journal/:day/regenerate` | none |
| `DELETE /v1/automations/logs` | none |
| `GET /v1/automations/file` | none |
| `PUT /v1/settings/voice-key` | none |
| `GET /v1/api-keys` | none |
| `POST /v1/api-keys` | none |
| `PUT /v1/api-keys/selected/:use` | none |
| `PATCH /v1/api-keys/:id` | none |
| `PUT /v1/api-keys/:id/value` | none |
| `DELETE /v1/api-keys/:id` | none |
| `GET /v1/settings/agent-setup` | none |
| `POST /v1/settings/agent-setup/claude/download` | none |
| `DELETE /v1/settings/agent-setup/claude/download` | none |
| `POST /v1/settings/agent-setup/claude/sign-in` | none |
| `DELETE /v1/settings/agent-setup/claude/sign-in` | none |
| `POST /v1/settings/agent-setup/claude/sign-out` | none |
| `POST /v1/settings/agent-setup/chatgpt/sign-in` | none |
| `DELETE /v1/settings/agent-setup/chatgpt/sign-in` | none |
| `POST /v1/settings/agent-setup/chatgpt/sign-out` | none |
| `PUT /v1/settings/agent-programs` | none |
| `GET /v1/memory/export` | none |
| `POST /v1/memory/forget-all` | none |
| `POST /v1/journal/clear` | none |
| `POST /v1/memory/cleanup` | none |
| `GET /v1/meetings/details` | none |
| `GET /v1/screen/recent` | none |
| `GET /v1/meetings/:id/audio` | none |
| `POST /v1/meetings/:id/title` | none |
| `POST /v1/meetings/:id/speaker` | none |
| `POST /v1/meetings/:id/suggestions/dismiss` | none |
| `GET /v1/memory/pages/:ref/details` | none |
| `POST /v1/memory/pages/:ref/rename` | none |
| `POST /v1/memory/pages/:ref/merge` | none |
| `POST /v1/memory/user/remove` | none |
| `POST /v1/memory/cleanup/apply` | none |
| `POST /v1/memory/cleanup/skip` | none |
| `POST /v1/screen/captures/delete` | none |
| `POST /v1/screen/resume` | none |
| `POST /v1/inbox/review` | none |
| `GET /v1/settings/voices` | none |
| `POST /v1/settings/voice-preview` | none |
| `GET /v1/voice/words` | none |
| `POST /v1/voice/words` | none |
| `PATCH /v1/voice/words/:id` | none |
| `DELETE /v1/voice/words/:id` | none |
| `GET /v1/settings/speech-models` | none |
| `POST /v1/settings/speech-models/download` | none |
| `POST /v1/settings/speech-models/cancel` | none |
| `POST /v1/settings/speech-models/remove` | none |
| `GET /v1/onboarding/agent-models` | none |
| `GET /v1/onboarding/builtin-agent` | none |
| `POST /v1/onboarding/builtin-agent/install` | none |
| `PUT /v1/onboarding/builtin-agent/key` | none |
| `GET /v1/onboarding/pet` | none |
| `POST /v1/onboarding/pet` | none |
| `POST /v1/settings/speech-models/warm-up` | none |
| `GET /v1/settings/models` | none |
| `POST /v1/settings/models/download` | none |
| `POST /v1/settings/models/cancel` | none |
| `POST /v1/settings/models/delete` | none |
| `POST /v1/settings/models/use` | none |
| `PUT /v1/settings/project-rules` | none |
| `POST /v1/devices/short-code` | none |
| `POST /v1/devices/pair-mac` | none |
| `GET /v1/settings/job-host` | none |
| `PUT /v1/settings/job-host` | none |
| `GET /v1/settings/sessions` | none |
| `PUT /v1/settings/sessions` | none |
| `POST /v1/devices/pairing` | none |
| `DELETE /v1/devices/:id` | none |
| `POST /v1/devices/revoke-others` | none |
| `GET /v1/settings/telegram` | none |
| `PUT /v1/settings/telegram/token` | none |
| `POST /v1/settings/telegram/test` | none |
| `POST /v1/settings/telegram/pending/:id/allow` | none |
| `POST /v1/settings/telegram/pending/:id/deny` | none |
| `POST /v1/settings/telegram/users` | none |
| `DELETE /v1/settings/telegram/users/:id` | none |
| `POST /v1/settings/voice-test` | none |
| `GET /v1/settings/screen` | none |
| `GET /v1/settings/meetings` | none |
| `PUT /v1/settings/meetings/keep-recordings` | none |
| `POST /v1/settings/meetings/speakers/:id` | none |
| `GET /v1/settings/meetings/speakers/:id/clip` | none |
| `POST /v1/settings/meetings/regenerate-summary` | none |
| `PATCH /v1/settings/meetings/voices/:id` | none |
| `DELETE /v1/settings/meetings/voices/:id` | none |
| `GET /v1/settings/meetings/voice-key` | none |
| `PUT /v1/settings/meetings/voice-key` | none |
| `POST /v1/settings/meetings/voices/forget-all` | none |
| `GET /v1/composio` | none |
| `GET /v1/composio/catalog` | none |
| `GET /v1/composio/search` | none |
| `POST /v1/composio/sign-in` | none |
| `DELETE /v1/composio/sign-in` | none |
| `PUT /v1/composio/key` | none |
| `DELETE /v1/composio` | none |
| `POST /v1/composio/apps/:slug/connect` | none |
| `POST /v1/composio/apps/:slug/disconnect` | none |
| `GET /v1/connections` | none |
| `POST /v1/connections/apps/:slug/connect` | none |
| `POST /v1/redirects/:id` | none |
| `GET /v1/connections/sign-ins/:id` | none |
| `DELETE /v1/connections/sign-ins/:id` | none |
| `POST /v1/connections/custom/test` | none |
| `POST /v1/connections/custom` | none |
| `PUT /v1/connections/custom/:id` | none |
| `PATCH /v1/connections/:id` | none |
| `DELETE /v1/connections/:id` | none |
| `POST /v1/sync/changes` | none |
| `POST /v1/sync/push` | none |
| `PUT /v1/sync/peer-token` | none |
| `GET /v1/sync/meetings/:ref/audio` | none |
| `GET /v1/sync/meetings/:ref/audio/state` | none |
| `PUT /v1/sync/meetings/:ref/audio` | none |
| `GET /v1/chat/current` | `chat.snapshot` |
| `GET /v1/chat/find` | `chat.find` |
| `GET /v1/chat/around` | none |
| `GET /v1/chat/messages/:id` | none |
| `GET /v1/chat/messages/:id/file` | none |
| `GET /v1/files/preview` | none |
| `GET /v1/files/list` | none |
| `GET /v1/chat/threads` | `chat.threads` |
| `GET /v1/chat/threads/:id` | none |
| `POST /v1/chat/threads/:id/messages` | none |
| `GET /v1/chat/threads/:id/items/:item/file` | none |
| `POST /v1/chat/current/messages` | `chat.send` |
| `POST /v1/chat/threads/:id/items/:item/widget/click` | `chat.widgetClick` |
| `POST /v1/chat/current/stop` | `chat.stop` |
| `POST /v1/chat/background/:id/stop` | none |
| `POST /v1/chat/background/clear` | none |
| `POST /v1/chat/open/:id` | `chat.openThread` |
| `POST /v1/chat/new` | `chat.newChat` |
| `POST /v1/chat/runtime` | `chat.installRuntime`, `chat.declineRuntime` |
| `PATCH /v1/chat/options` | `chat.setAgent`, `chat.setModel`, `chat.useFolder`, `chat.useNoProject`, `chat.setMode` |
| `POST /v1/chat/approvals/:id` | `chat.decide` |
| `POST /v1/chat/forms/:id` | `chat.answerForm` |
| `POST /v1/chat/forms/:id/submit` | `chat.submitForm` |
| `POST /v1/chat/forms/:id/skip` | `chat.skipForm` |
| `POST /v1/uploads` | none |
| `GET /v1/pet` | none |
| `POST /v1/pet/tricks/:name` | none |
| `POST /v1/pet/shown` | none |
| `GET /v1/bubbles` | `bubbles.list` |
| `POST /v1/bubbles/:id/actions/:action` | none |
| `GET /v1/agent-records` | `agent.list` |
| `GET /v1/agent-records/:id` | `agent.get` |
| `GET /v1/records/:id` | none |
| `POST /v1/agent-records` | `agent.create` |
| `PATCH /v1/agent-records/:id` | `agent.update` |
| `DELETE /v1/agent-records/:id` | `agent.delete` |
| `GET /v1/agents` | `agents.list` |
| `GET /v1/agents/:id` | `agents.get` |
| `POST /v1/agents/:id/acknowledge` | `agents.acknowledge` |
| `POST /v1/agents/:id/ask` | `agents.ask` |
| `GET /v1/alerts` | `alerts.list` |
| `POST /v1/alerts/dismiss-all` | `alerts.dismissAll` |
| `POST /v1/alerts/:id/dismiss` | `alerts.dismiss` |
| `POST /v1/alerts/:id/ask` | `alerts.ask` |
| `GET /v1/today` | `today.brief` |
| `GET /v1/assets/manifest` | none |
| `GET /v1/assets/:sha256` | none |
| `GET /v1/events` | none |
| `GET /v1/voice` | none |
| `GET /v1/phone-tools` | none |
| `GET /v1/terminal` | none |

`GET /v1/records/:id` has no RPC method. It resolves a public id from chat (`meeting_…`, `auto_…`, `screen_…`, and the other
record prefixes) and answers `{kind, ref, key}` plus the record's fields when the Mac can read that kind. A kind with no reader answers with the three keys only. An unknown id is 404.

`GET /v1/tools` lists a device's tools by its row on the Mac. A device of kind `phone` or `windows`, and a device of kind `mac` with the `control` scope (the Mac sync peer's own switch "Run commands and change files on this Mac", off by default, never set for a watch), also gets `files_write` (`path`, `content`), `files_edit` (`path`, `old_text`, `new_text`, `replace_all?`), `files_list` (`path`, `depth?`) and `files_search` (`pattern`, `path`, `glob?`, `ignore_case?`), and its `files_read` takes `offset` and `limit` and answers "lines a-b of N" with no folder or secret-file limit. It also gets `shell_run` (`command`, `cwd?`, `timeout_seconds?`, `wait_seconds?`, `run_id?`), `shell_output` (`id`, `wait_seconds?`, `from_start?`) and `shell_stop` (`id`). `shell_run` runs `$SHELL -c command` as the Mac's user with no approval, stdin empty, in `cwd` (absolute or `~/`, default the home folder). It waits up to `wait_seconds` (0 to 10, default 8), then answers with "Exit code N." or "Still running as <id> after N s", followed by `stdout:` and `stderr:` sections that keep the first 4 KiB and last 28 KiB of each stream with a "[N bytes cut]" marker. `isError` is false for any exit code and true for a refusal, a bad argument or a command that could not start. A `run_id` the same device sent before starts nothing and answers with that run's state and output from the start, so a client that lost the answer can send the call again. `shell_output` returns the output since the last read (everything kept with `from_start`), and returns early when there is new output or the run ends. `shell_stop` sends SIGTERM to the command's process group and SIGKILL after 2 s. A device sees only its own runs: another id answers `not_found` (404). A run is stopped when its device is revoked or a Mac peer loses the switch, and is forgotten an hour after it ended. `scope=job` lists none of them. A call of one of them by a Mac peer without the scope, or by a watch, answers 200 with `isError: true` and says where to turn the switch on, and the Mac logs it.

### The tool channel

`GET /v1/phone-tools` is a WebSocket that a paired device opens to its server with the device token, as for `/v1/events`. A phone opens it to each Mac it is paired with while its app is in front. A desktop app opens it to its server while it is connected, and the server can be a Mac or a host on another computer. The path keeps its name so an iPhone built before desktop clients opened it still works. A device has up to three sockets, and only one channel: a second channel for the same device replaces the first. The server closes the first with code 4001 and writes an access-log row for the route with status 409. Through the channel the server lists the device's tools and calls them, the reverse of `GET /v1/tools`.

The server's agents use them: the Mac's agent and the host's agent get each connected device's tools in their MCP `tools/list` as `<device>__<tool>`, with the description "Runs on <device name>." The prefix is the device's name as a lowercase slug. A device whose name another paired device also has gets the slug and the first four hex digits of its device id (`office_pc_1a2b`), and its description adds "(device 1a2b)", so a prefix does not change with the order devices connect in. The name comes from the server's own device row, never from a frame. A background job gets none of them, `GET /v1/tools` never lists them, and no other device can call them.

A device is reachable for tools only while its channel is open. A server that finds no open channel for a device fails the list or call at once with `not_reachable` (503): nothing was sent, run or queued. A call that was already sent and has no answer when the channel closes, is replaced or waits 60 s fails with `result_unknown` (504), because the device may have run it. The agent's result then says the connection dropped during the call and that it is not known whether the tool ran. A call is never sent again, not even after the device reconnects. Revoking a device closes its channel, and its waiting calls fail the same way.

Each frame is one JSON object in a text message of at most 1 MiB. The listener takes WebSocket frames of at most 16 KiB, so a device splits a longer message into a text frame followed by continuation frames of at most 16 KiB. A message over 1 MiB closes the socket with code 1009. The server's request carries an `id`, and the device's answer repeats it. A frame that answers no waiting call counts as a stray, and 16 strays in a row close the channel. The server sends no `tools.call` whose frame is over 1 MiB: the agent gets "the arguments are too large" and nothing is sent.

| Direction | Frame | Fields |
|---|---|---|
| Server to device | `tools.list` | `id` |
| Server to device | `tools.call` | `id`, `name`, `arguments`, `agent` (the asking agent's id), `server` (the server's name) |
| Server to device | `tools.cancel` | `id`, sent when the server stopped waiting (60 s) |
| Device to server | `tools.list.result` | `id`, `tools`: `[{name, description, inputSchema}]` |
| Device to server | `tools.call.result` | `id`, `result`: `{content: [{type: "text", text}], isError}` |
| Device to server | `error` | `id`, `code` (`unknown_tool`), `message` |

`agent` and `server` are for the device's own log. A client that does not know them ignores them.

The device runs a call under its own rules. The phone uses the same tools as its own agent (`calendar_events`, `reminder_add`, the inbox and memory tools, and the rest) under the iOS permission prompts, and cuts tool text at 12,000 bytes. A refusal, such as calendar access being off, is a result with `isError` set. The `ToolRun` for a call names the server as the asking node. It names a phone by its node id. For a desktop client it names the device id the server gave it, never a node id the client claimed, and it carries `ran_name`, the device's name, which a chat shows when it has no name for the node.

#### The desktop app as the device

The desktop app (`desktop/shell-core/src/device_tools/`) opens the channel to a server on another computer, and never to one on its own computer. It finds out which with `GET /v1/devices/me` (`same_machine`). It sends `Authorization: Bearer <device token>` and reconnects after 1, 2, 5, 15 and then 30 seconds. A link that stayed up for 30 seconds resets the wait. A channel that gets no frame for 60 seconds is closed and opened again. Close code 4001 means another connection of the same device took the channel, and the app waits 60 seconds before it tries again. A 401 or 403 on the upgrade stops the app from retrying.

The app lists these tools only while the switch "Commands and files" is on for the pairing: `shell_run`, `shell_output`, `shell_stop`, `files_read`, `files_write`, `files_edit`, `files_list` and `files_search`. The Mac's own tools of the same names have the same arguments and result texts. With the switch off `tools.list.result` has no tools, and a `tools.call` for one of these names answers a result with `isError` set that says where to turn it on. An unknown name answers an `error` frame with `unknown_tool`. The app runs at most 16 calls at once and answers more with an `error` frame (`busy`). `tools.cancel` makes the app drop the answer of that call, and it does not stop a command that is already running, which `shell_stop` does. The app sends each message as a text frame plus continuation frames of at most 16 KiB, and cuts a tool's text so the whole frame stays under 1 MiB.

The app also lists the tool `notify` (`title`, `text`) while the switch "Notifications" is on, which is a second switch with its own file. The tool `screen_capture` (`display`, `app`, `window`) has a third, "Screen", in `device-screen.json`. The nine tools `desktop_snapshot`, `desktop_find`, `desktop_press`, `desktop_set_value`, `desktop_type`, `desktop_focus`, `desktop_key`, `desktop_click` and `desktop_scroll` (the Mac's names and arguments) have a fourth, "Desktop control", in `device-desktop.json`. They are not listed on Linux. Ten more tools belong to the voice agent of a server on another Mac and are not listed to the server's other agents: `desktop_screen` (`display`, `app`, `window`, `region`, `long_edge`) answers a text block with the facts and a JPEG image block, and the facts are `kind`, `display_number`, `display_count`, `display` and `frame` in screen points, `width` and `height` of the JPEG, `source_width`, `source_height`, `scaled`, `jpeg_bytes`, `pointer` and `front`; `desktop_print` answers a 32 by 32 grey grid (`cells`, base64); `desktop_hover` (`ref` or `screen_x` and `screen_y`) and `desktop_pointer_back`; `desktop_drag` (`path`, two to 202 points in screen points); `desktop_system_key` (`name`, `count`); `desktop_show_menu` (`ref`); `desktop_menu_bar` (`name`, without it the items are listed) and `desktop_close_menu`; and `desktop_element_at` (`screen_x`, `screen_y`). `desktop_click` and `desktop_scroll` also take `screen_x` and `screen_y` in place of a ref. `desktop_read` also answers `screen_recording`. The picture tools need the voice agent switch (`device-voice-agent.json`) and Screen Recording, and every desktop tool refuses a window the privacy rules refuse with the text "That window is private, so ironpet reads and operates nothing in it." On macOS the app also lists the five tools `calendar_events`, `calendar_add`, `reminders_list`, `reminder_add` and `reminder_done` (the Mac's names and arguments, see `Sources/IronPetCore/DeviceApps/DeviceCalendarTools.swift`) while a fifth switch, "Calendar and Reminders", in `device-calendar.json`, is on. Windows and Linux list none of them, whatever that file says. A call is refused with the text "Calendar is not allowed for ironpet on <device>" (or Reminders) while macOS has not allowed that app, and no call ever asks macOS for access.

A `tools.call.result` may carry several content blocks. The desktop sends text blocks, and image blocks (`{"type": "image", "data": "<base64>", "mimeType": "image/jpeg"}`) with `image/png`, `image/jpeg`, `image/gif` or `image/webp` and some data. It replaces any other block with a text block "[a <type> block was left out]", and a result whose frame would pass 1 MiB with one error text block that gives its size. `screen_capture` answers a text block ("Display 1 of 2, 2560x1440, scaled to 1920x1080, JPEG 412 KB.") and one `image/jpeg` block of at most 675,000 bytes, so the frame, with its base64 and JSON, stays under 1 MiB. The longest side is at most 1920 px.

The server passes the image blocks of a desktop's result to its agent in the MCP `tools/call` answer, in order after the text, byte for byte. It first checks each one: the type must be `image/jpeg` or `image/png`, `data` must be valid base64 and decode to at most 1 MiB. At most 4 images pass for one result. A block that fails, or comes after the fourth, is dropped and the text gets a line "[an image was left out: <reason>]". A block of another type is never passed on as a block. A field of the wrong type in a block counts as missing. A phone's result has text only. The chats keep the text and never show an image, and the Mac-to-Mac route (`POST /v1/tools/call`) stays text only.

A `shell_run` has a run id. When the connection drops while it runs, the server tells the agent the result is unknown and gives the id. The command keeps running on the desktop, and `shell_output` with that id reads it after the channel is back. The desktop keeps the output of a finished run for an hour.

### Sessions by id

Since sync step 4 a paired device can chat in a given session of a Mac, not only in the open one.

- `POST /v1/chat/threads/:id/messages` takes the body of `POST /v1/chat/current/messages` (`text`, `upload_ids`, `reply`, `spoken`,
  `voice_input`, `client_id`) and answers `{"outcome", "thread_id", "item_id"?}`. The session's own agent takes it, whatever `agentId` says. A session that
  is not open is opened first, as `POST /v1/chat/open/:id` does, so the Mac answers `409 conflict` while a turn runs or a question waits,
  and the device sends again later. Into the open session, a message during a turn is queued or steered as on the open chat. With
  `client_id`, a resend returns the first answer and sends nothing. `item_id` is the new user message, only with a `client_id`.
- `GET /v1/chat/threads/:id/items/:item/file` answers the image of a `screenshot` message in the session as raw bytes, `no-store`, with the
  same refusals as `GET /v1/chat/messages/:id/file`. The open session is read as it is now, another one from its file.
- A session another device runs (a thread synced to this Mac) answers `403 read_only` on both. An unknown one is `404`.

### Chat widgets

An agent in the Mac chat can attach a widget to an assistant message with its `chat_widget_show` tool: a script, data and a text version. The Mac runs the script in the dashboards engine with no capability (no commands, network, IronPet data, terminal, web view, sheet, password field, image address or file, timers or class form), saves the view on the message and keeps the widget's state. The message's `text` is the version for a client that does not draw widgets, so such a client, and any client that ignores unknown keys, shows the message as it always did.

- An item of kind `assistant` can carry `widget`: `{"tree": DashboardNode, "title"?: string, "revision": int}`. The tree is the one `GET /v1/dashboards/:id/view` sends, and a client draws the types it knows. The script and its data never leave the Mac. A widget this client cannot read is left out and the item keeps its text. Because the view can reach 64 KiB, a `chat.item` event does not carry a message with a widget inline: the client reads it with `GET /v1/chat/messages/:id`.
- `POST /v1/chat/threads/:id/items/:item/widget/click` takes `{"handler", "value"?, "revision"}`: `handler` is the id a node named in `action` or `submit`, `value` is the text of an input (`true` or `false` for a toggle), and `revision` is the one the client drew. The Mac runs the handler and answers `RemoteChatWidgetClick`: `{"widget", "effects", "problem"?}`. `widget` is the widget as it is now, which the client draws in place of its own. `revision` goes up by one when a click changed the widget. A click on an older revision runs nothing and answers the current widget with `problem` "the widget changed; try again". A handler that fails, runs too long (2 s) or breaks a limit (state 16 KiB, view 64 KiB, 400 nodes, depth 16) leaves the widget as it was and sets `problem` to the reason.
- `effects` lists what the client does itself: `{"kind": "open", "value": url}` for a link. A prompt the widget asks for (`ironpet.prompt(text)`) is already sent: the Mac adds `text` to the widget's thread as the clicking device's message, the way `POST /v1/chat/threads/:id/messages` does, so it queues behind a running turn. A thread that is not open opens first, unless the chat is busy with a turn, in which case `problem` says so.
- The same refusals as the other session routes apply: `404` for an unknown thread, message, or message without a widget, and `403 read_only` for a session another device runs. A request with no `handler` or no `revision` is `400`.
- Limits an agent meets: script 32 KiB, data 32 KiB, 5 widgets per turn. `chat_widget_show` is for the user's own chat, so it is not in `tools/list` for an automation's or a background job's session, and it works only while a turn runs.

Each message carries the device that sent it, as `sender: {"device_id", "kind", "name"}` on the item: `kind` is `phone` or `mac`, `name`
is the device's name on the Mac that ran the turn, and `origin` is `ios` or `mac`. The session syncs with its messages, so every device
shows the same sender.

`PUT /v1/sync/peer-token` takes `{"token", "device_id", "endpoint", "pin"?}` from a Mac that paired to this one: a token for that Mac, the
id of its row there, where it listens and its certificate's SHA-256. This Mac keeps it in the Keychain and calls that Mac's chat with it.
Only a device of kind `mac` with a node id that syncs to this Mac may send it (`403` otherwise); `endpoint` is `https`, or `http` on
loopback only. A Mac whose address is a plain `http` front gives no token. A Mac sends it after a sync when the other Mac holds no token of
its own, as for a pair made before step 4. A Mac that pairs sends the same object as `peer` in `POST /v1/pair`, and the other Mac keeps it
when the user allows the pairing. That token has the access of any device token except the sync routes and `PUT /v1/sync/peer-token`,
which answer it `403`, since the sync runs from the Mac that pasted the link. Removing the pair on either Mac revokes both tokens.

### Reading the chat over REST

`GET /v1/chat/current` takes two optional query parameters.

- `limit` (1 to 200) returns the newest `limit` visible messages in `items`, oldest first. `before` (a message id) returns the `limit` messages
  before that message. An unknown `before` returns no items. The answer always has `has_more`, which says whether older messages exist.
- A request with no `limit` gets the newest 200 messages (`RemoteChat.defaultLimit`), not the whole thread. A phone from before paging
  showed the whole thread and now shows the newest 200 of it. A newer phone sends `limit` itself.

**Reading a long chat.** No read returns a whole transcript. The Mac opens a saved thread on its newest page and keeps the older messages in its
store (`<id>.d/header.json` holds the thread's fields and `count`, and `<id>.d/` holds the messages in files of 50). `chat.messages` takes the same
cursor as the routes: `limit` (1 to 200, 50 without one) and `before` (a message id), and answers `ChatPage`, `{items, hasMore}`. An unknown
`before` is `notFound`. `GET /v1/chat/threads/:id` reads a saved thread the same way.

- `GET /v1/chat/find?q=<text>&thread=<id>` counts a search over the whole open chat, or over the saved thread `thread`, from the Mac's store
  instead of the page the phone holds. It answers `{count, matches: [{item_id, segment, occurrence}]}` in reading order, over the messages a
  person or the agent wrote. `chat.find` answers the same matches as `[ChatFindMatch]` and, with `messagesOnly` false, also searches tool
  steps, notices and forms, as the Mac's window does.
- `GET /v1/chat/around?through=<id>&before=<id>&thread=<id>` answers `{items, has_more}`: the messages from a few above `through` up to
  `before`, for a phone that holds the newest page and jumps to an old match. An id that is not in the chat gives no items. `thread` is
  optional.

**Reading only what changed.** Every answer carries `epoch` (names the Mac launch) and `seq` (the last event it covers). A phone that sends them back as `epoch` and `after` gets `delta: true` and in `items` only the messages that were added or edited after that event, in thread order, with no `has_more`. If the Mac cannot honour the cursor (another launch, a gap in the event buffer, or a change with no message id such as a removal) it answers the newest page with `reset: true`, as for a read with no cursor. A Mac that does not know these parameters ignores them and answers a page, so an older Mac still works. The phone keeps the shown messages, replaces each id it already has and appends new ones.

The answer carries an `ETag` and `Cache-Control: no-cache`. The ETag stands for the page asked for (`limit` and `before`) and the number of
chat events the Mac has published since it launched, so it changes whenever the chat changes and also after the Mac restarts. A request
whose `If-None-Match` equals it gets `304` with no body, and the Mac builds nothing for it. The Mac builds the body of a changed chat off the
main actor, so a long chat does not hold up `/v1/pet`, `/v1/today` or `/v1/suggestions`.

A phone should not retry a timed-out chat read: the Mac is slow, and a retry asks it to do the same work again.

## Speech helper

`ironpet-speech` is a program that runs the speech models of a Windows or Linux server: whisper.cpp for speech to text, Supertonic-3 for text to speech and a WeSpeaker model for voice embeddings. The server starts it on the first request that needs it, keeps it running, and ends it by closing its stdin. It is not a route of the remote API. A client never talks to it, and it listens on no port.

**Transport.** The server writes one JSON object per line to the helper's stdin and reads one per line from its stdout. Each request has a numeric `id` and an `op`. An answer carries the same `id` and either `result` or `error`. Several requests can be open at once, and answers can come in any order. A line that is not JSON, or has no numeric `id`, is answered with `id: null` and a `bad_request` error. The helper writes diagnostics from whisper.cpp to stderr, which the server discards.

**Files.** Audio goes by file path, because the server and the helper share a computer. The helper reads WAV files (PCM 16, 24 or 32 bit, or float, any rate, any channel count, mixed to mono and resampled to 16 kHz) and writes a 16-bit mono PCM WAV at the model's rate (44,100 Hz for Supertonic-3). The model files are in `<data folder>/speech-models/<model>/`. The data folder is `IRONPET_ROOT`, or the server's usual folder.

| `op` | Request fields | `result` |
|---|---|---|
| `transcribe` | `wav`, `model` (`whisper-small` or `whisper-turbo`), optional `prompt` (a word list, as whisper's initial prompt) | `{language, segments: [{start, end, text, no_speech_prob, avg_logprob}]}`. `language` is the ISO 639-1 code whisper detected, such as `de` or `sr`. Serbian comes back in Cyrillic, and the server converts it to Latin script. Times are seconds from the start of the file. |
| `synthesize` | `text` (one piece of at most 70 characters), `voice` (`F1` to `F5`, `M1` to `M5`), `speed`, `lang` (a Supertonic-3 language tag, or `na`), `out` (the file to write) | `{out}` |
| `embed` | `wav`, `ranges: [[start, end], ...]` in seconds | `{embeddings}`, one 256 number unit vector per range, or `null` for a range under 0.4 seconds |
| `download` | `model` (`whisper-small`, `whisper-turbo`, `supertonic-3` or `speakers`) | `{done: true, id}` after zero or more progress lines |
| `cancel` | `target` (a model id) | `{cancelled}`: whether a download of that model was running. The download then ends with a `cancelled` error. |
| `remove` | `model` | `{removed}` |
| `status` | none | `{supported, loaded, models: [{id, state, bytes, bytes_on_disk, message}]}`. `state` is `notDownloaded`, `downloading`, `ready` or `failed`. |
| `unload` | none | `{unloaded: true}` |

A `download` request answers with progress lines first: `{id, progress: {bytes, total, file}}`, at most four a second. Files already on disk with the right size are skipped, and a partial file continues with a `Range` request. Every file is checked against the SHA-256 and size in the helper's catalog, which pins each URL to a revision. A file that does not match is deleted and the download fails.

**Errors.** `{id, error: {code, message}}`. `code` is `bad_request` (a field is missing or a model id is unknown), `not_set_up` (the model is not downloaded), `unsupported` (this build does not run on this computer), `busy` (the model is already downloading, or is downloading while a `remove` asks to delete it), `cancelled` or `failed`. `message` is a sentence a person can read.

**Network.** The helper opens a connection only to answer a `download`, and only to the pinned URLs of its catalog. Transcription, synthesis and embedding never touch the network, so audio and text stay on the server's computer. The helper unloads its models after ten minutes without a request, and it exits when its stdin closes.

## Conformance tests

`swift test --filter Contract` runs these checks, on macOS and on Linux.

- `ContractGoldenTests` sends each request in `Tests/IronPetCoreTests/Contract/Fixtures/*.json` through `RPCDispatcher.handle(line:)` against an `IronPetAPI` built on in-memory stores,
  and compares the response with the golden one. Keys are sorted. Ids a request captured become `$name`, other UUIDs `<uuid>`, times `<date>`, and temp folders `<tmp>`.
  A mismatch names the method and the field, such as `inbox.add (add): response.result[0].title: the golden file has this field and the API does not`.
- `ContractErrorTests` covers the error shapes that no method raises with in-memory stores, and the envelope.
- `ContractDocTests` fails when this page lacks an event, an `APIError` case, a facade, a method, or a `/v1` route.

After a deliberate API change, run `UPDATE_GOLDENS=1 swift test --filter ContractGoldenTests`, read the diff of the fixtures, and update this page.

## Phone agent routes

Phones before the one-server release ran their own agent loop on the phone and called the Anthropic or OpenAI API from there. Current
phones have no agent and do not call these routes. The server keeps them so an old phone still works.
`POST /v1/suggestions` and `PUT /v1/devices/me/agent` are legacy routes for those phones. Both need the device token. They are not RPC
methods, because their meaning depends on the calling device.

`POST /v1/suggestions` adds one inbox item that an old phone's agent queued while the Mac was out of reach. The body is
`{id, title, notes?, due?, url?}`. `id` is made on the phone when the agent adds the item (`phone-` and a UUID) and is sent with every
delivery. It is the item's key, so the Mac adds an id it has not seen and ignores one it has, also after the user removed the item. The
answer is `{added, id?}`. `added` is false for an id or a title the inbox already has, and `id` is the inbox item's own id when it was
added. A title the Mac cannot store is `400` with the reason, and the phone stops sending that item. The item's source is `agent` and
its reference names the device, as `iphone:<device id>`. The phone keeps a queue keyed by those ids, so a later device sync (issue #374)
can take it over.

`POST /v1/suggestions/:id/reopen` (body `{}`) puts an item that the server marked done in this run back in the list. It answers `200` with the reopened item in the same JSON as `POST /v1/suggestions/manual`, with its new `id`, and `409` with `{"error": {"code": "conflict", "message": "This task can't be reopened any more."}}` when the server no longer remembers the item. An older server answers `404` for the route. Like `accept` it needs only a paired device's token.

`GET /v1/suggestions/resolved` answers `{"resolved": [{id, title, reason, resolved, resolved_by?, created, due?, sources}]}`: the items resolved since local midnight on the server's computer, newest first. `resolved` and `created` are ISO 8601, and each source is `{kind, ref, url?, label?}`. An older server answers `404`.

`GET /v1/needs-you` answers `{"entries": [{id, kind, title, detail, url?}]}` and `POST /v1/needs-you/:id/focus` answers `{"focused": id}`, or `404` for an id the list does not have. Both need only a paired device's token, as `accept` does. An older server answers `404`.

`PUT /v1/devices/me/agent` registers an old phone's agent as an agent of the Mac, or updates the one this device registered. The body is
`{name, provider, model?}` with `provider` `anthropic` or `openai`. The answer is the agent record, with `deviceId` set to the calling
device. `GET /v1/agent-records` lists it and `agents_list` returns it. The Mac starts no process for it, shows no pet for it, offers no
chat with it and does not let it become the active agent. The record goes when the device is unpaired or revoked.

### Phone write routes

The phone's edit queue sends each edit once, later, with only what changed. These routes take a device token and nothing more.

- `POST /v1/suggestions/manual` takes `{title, notes?, due?, labels?, id?}`. `id` is optional and must look like `inbox_` followed by at least six lowercase hex digits (`400` otherwise). When the inbox already holds an item with that id, the answer is that item and nothing is added, so a delivery that is sent twice adds one item. Without `id` the server makes one, and two requests add two items.
- `POST /v1/suggestions/:id/edit` takes any of `title`, `notes`, `due` and `labels`. A key that is absent keeps what the item has. An empty `due` clears the date, an empty `notes` clears the description and an empty `labels` list removes the labels. `title` may be absent, but an empty or blank title is `400`. A body with all four keys, which the desktop app and older phones send, replaces all four as before. An older server answers `400 title is required` when `title` is absent.
- `POST /v1/memory/facts` takes `{page, text, id?}` and `POST /v1/memory/facts/:ref/edit` takes `{text}`. Before this change both were desktop-only (`403 desktop_only` for a phone). `id` must look like `claim_` followed by hex digits (`400` otherwise). A request with an `id` whose text the page already holds answers that fact, so a retried delivery adds one note. The server does not store the id: it matches on the text, ignoring case and spacing, and a request without `id` still answers `400` for a fact the page already has.
- The other writes the queue sends already take a device token: `POST /v1/suggestions/:id/accept`, `/reject` and `/reopen`, `POST /v1/alerts/:id/dismiss`, `POST /v1/memory/facts/:ref/pin` and `DELETE /v1/memory/facts/:ref`.
