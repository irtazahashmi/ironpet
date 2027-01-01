---
title: Dashboards
description: Ask your pet for a small app of your own and it appears in the sidebar, with its own data and buttons that act.
section: Features
order: 10.5
---

A dashboard is a small app inside ironpet. Ask your pet for one in the chat, such as "a board of my agents grouped by state" or "my inbox count", and your pet writes it, plus the automation that feeds it when it needs fresh data. It appears as a row in the sidebar of the ironpet window. ironpet ships no example dashboards.

**Systems.** Dashboards work on macOS, Linux and Windows. The terminal component runs on macOS, Linux and Windows, where the server starts the process in a pseudo-terminal (a ConPTY on Windows 10 version 1809 and newer). The desktop app draws it on all three, and so does the iPhone.

## What a dashboard can show

Dashboards are drawn with native components, not web pages: columns and rows, cards, text, stats, lists, tables, charts and buttons. A button can open a link, a file or the chat, change the dashboard's data, run what the dashboard is allowed to run, or send your pet a message.

- A message shows in the chat as sent by the dashboard, and your pet answers.
- A file opens in its app, except applications and scripts, which only show in Finder.

### The sidebar row

Each dashboard has a row in the sidebar, and an icon in the collapsed rail after the built-in ones, in the name, icon and colour you chose. The row shows a number when the manifest sets `count`: what the script's `count` function returns, or else the `count` key in its data.

## What a dashboard is made of

A dashboard is code, in the shape of a Herdr mod. It lives in `~/.ironpet/dashboards/<id>/`:

- **`manifest.json`** has the title, an SF Symbol `icon`, a `color`, `count` (whether the sidebar icon shows a number) and the `capabilities` the dashboard asks for.
- **`main.js`** default-exports a view built from native components (`Column`, `Row`, `Card`, `Text`, `Markdown`, `Web`, `Sheet`, `Stat`, `List`, `Table`, `Chart`, `Button`, `TextField`, `Search`, `SecureField`, `Toggle`, `Picker`, `DatePicker`, `Stepper`, `Slider`, `Image`, `Progress`, `Tabs`, `More`, `Range`, `Divider`, `Spacer`) with click handlers. `Web` shows HTML your script builds, and nothing else in a dashboard is a web view. It runs in the same QuickJS engine as [script automations](/docs/automations/#scripts).
- **`storage.json`** is the dashboard's own saved data, a JSON object up to 256 KiB. It's separate from `ironpet.db`.

A dashboard or automation that came from another computer can name a script under that computer's home folder, such as `/Users/olduser/.ironpet/scripts/claude-usage.sh`. At every start the server rewrites such a path to the same file in its own data folder, when the old file is missing and the new one exists. This covers the manifest, `main.js`, the dashboard approvals and `automations.json`. The approvals stay valid, and the rewrite is not synced. A `run` of an absolute path that does not exist returns the error `<path> does not exist`.

A small `main.js`:

```js
export default {
  view(ctx) {
    return Column([
      Stat({ label: "Open PRs", value: String(ctx.data.open ?? 0), tone: "warn" }),
      Button({ label: "Ask the pet", onClick: () => ironpet.prompt("Which PR needs me first?") }),
    ]);
  },
  count(ctx) { return ctx.data.open ?? 0; },
};
```

`ctx.data` is the dashboard's saved data, and `count` feeds the number on the sidebar row.

### A dashboard with state, timers or navigation

A dashboard that remembers something (an open row, a search), refreshes on a timer or loads data in the background is a class that extends `Dashboard`. It is created when you open the dashboard and dropped when you close it. Its fields hold the state, and nothing is saved to the dashboard's data unless the script calls `ironpet.setData`.

```js
export default class extends Dashboard {
  init(ctx, cx) {
    this.open = null;
    this.seconds = 0;
    cx.timer.every(1000, (cx) => { this.seconds += 1; cx.notify(); });
    cx.spawn(async (cx) => { this.items = await ironpet.inbox(); cx.notify(); });
  }

  canGoBack() { return this.open != null; }

  back(cx) { this.open = null; cx.notify(); }

  render(ctx) {
    if (this.open) return Heading(this.open.title);
    return Column([
      Text(`Open for ${this.seconds} s`),
      List((this.items ?? []).map((i) => ({ title: i.title, onClick: (cx) => { this.open = i; cx.notify(); } }))),
    ]);
  }
}
```

- `init(ctx, cx)` runs once each time the dashboard opens. `render(ctx)` returns the view from `this` and `ctx.data`, and runs again when you call `cx.notify()` and when the saved data changes. A data change keeps the fields and does not run `init` again. A `cx.notify()` that leaves the view as it was redraws nothing: the Mac window, the iPhone and a Mac that views the dashboard are told only when the view differs.
- `cx.timer.every(ms, fn)` and `cx.timer.after(ms, fn)` run `fn(cx)`. The shortest interval is 1000 ms, and a smaller value is raised to it. A dashboard may have 50 timers.
- `ironpet.run(command, args, { stdin })` takes the handle a `SecureField` gave `onSubmit` as `stdin` (see Password input below). Plain text for `stdin` throws.
- `cx.spawn(async (cx) => { ... })` runs async work. Host calls such as `ironpet.run`, `ironpet.fetch` and `ironpet.inbox()` can be awaited inside it.
- Click handlers receive `cx` too. Change fields, then call `cx.notify()`.
- `canGoBack()` returns true while the dashboard shows a detail view, and `back(cx)` returns to the list. Both are optional. While `canGoBack()` is true, the Mac shows a back chevron in the page header and goes back on Cmd-[ and the mouse back button, and the iPhone's back button and edge swipe go back too. Each runs `back(cx)` and the dashboard stays open. When `canGoBack()` is false or missing, those gestures do what they did before: Cmd-[ and the mouse button do nothing, and the iPhone leaves the dashboard. `back(cx)` changes fields and calls `cx.notify()` itself, has the same 15 second limit as a click, and writes no saved data. The engine reads `canGoBack()` after every render. Object dashboards have no back gesture.
- Each render, handler, timer callback and async step has 15 seconds. A step that goes over, or throws, stops the dashboard's timers and shows the error. Opening the dashboard again, or the refresh button, starts it again.
- Every open dashboard has its own instance. Nothing is shared between dashboards, or between the Mac window and the phone.
- The inbox and a prompt change things only inside a click handler, as before.

Object dashboards (`export default { view, count }`) and plain functions keep working. They run again for each draw, so they cannot keep fields. The sidebar `count` is read from an object dashboard while it is closed. A class dashboard has no `count` yet.

Layout follows CSS flexbox names and semantics, and more flexbox props (`shrink`, `basis`, `wrap`, `justify`, `align`, `gap`) will be added later under those names. `Row` and `Column` are the two directions of one flex container, so `grow` and `Spacer()` work along the main axis of both. A `Row` lays out like CSS flexbox. Children keep their natural width and sit from the leading edge. Pass `{ grow: true }` to a child's options (`Text`, `Markdown`, `Web`, `Card`, `Button`, `Chart`, `Table`, `Column`, `Row`) to give it an equal share of the leftover width. `Spacer()` pushes the children after it to the trailing edge. A `Stat` grows by default, so a row of stats is a row of equal columns, and `{ grow: false }` turns that off. When the children do not fit the width, the row stacks them vertically.

`Column` and `Row` also take `maxWidth` and `alignSelf`. `maxWidth` is a number of points and limits the element's width, like CSS `max-width`. A value that is not a number above 0 is ignored. `alignSelf: "center"` centers the element in its parent column, like CSS `align-self`. Any other value leaves it at the leading edge. In a `Row`, `maxWidth` only caps the child's width and `alignSelf` is ignored for now. In a window or on a phone narrower than the limit the element fills the width. Without `maxWidth` a dashboard keeps the full width. Use 768 for a whole page, the width the Automations and other list pages use, on the outer `Column`:

```js
Column([
  Heading("Pull requests"),
  List(prs.map(p => ({ title: p.title }))),
], { maxWidth: 768, alignSelf: "center" })
```

Every component that takes options (so not `Heading`, `Divider` or `Spacer`) and every `List` item takes an optional `key`, a string or a number. When all the siblings in a list or a column have unique keys, a row keeps its state (a text field's text and focus) when items are inserted or removed above it. Without keys, or with a repeated key, the position is the identity, as before:

```js
List(todos.map(t => ({ key: t.id, title: t.title })))
```

`Markdown(text)` (or `Markdown({ text })`) draws formatted text the way chat draws a reply: headings, lists, code, tables and links. A link opens like a link in chat. An empty string draws nothing. Images and HTML in the text are not drawn.

### Web

`Web({ html, height })` shows an HTML string your script builds from `ctx.data`, in a web view inside the dashboard, on the Mac and on the iPhone. Use it for what the native components cannot draw, such as a styled report, an SVG chart or a diagram. `height` is optional, `Web(html)` also works, and an empty string draws nothing.

```js
view(ctx) {
  const rows = (ctx.data.runs ?? []).map(r => `<li>${r.name}: <b>${r.status}</b></li>`).join("");
  return Card({ title: "Runs", children: [Web({ html: `<ul>${rows}</ul>` })] });
}
```

The view reloads only when the string changes, so a dashboard that redraws with the same HTML costs nothing. The limits:

- The page has no network. Images and fonts must be `data:` URLs, and a `fetch()` or a script, stylesheet or frame from a URL is blocked. Inline `<script>` and `<style>` run.
- The page cannot call back into ironpet. There is no message bridge.
- Without `height`, the card is as tall as the content, up to 600 pt. Taller content scrolls inside the card. With `height`, the card is that many points tall.
- A link opens in your default browser. The page itself never navigates.
- The page gets `color-scheme` set to `light` or `dark`, so default colours follow the app. The root `font-size` and the CSS variable `--ironpet-font-size` equal the dashboard text size (13 px at the default size), so `rem` units and `var(--ironpet-font-size)` scale with it.

Each `Web` runs its own web content process, which costs memory. Use one or a few `Web` blocks and render a whole list inside one, instead of one `Web` for each row.

### Terminal

`Terminal({ command, height })` runs a command in a pseudo-terminal and draws it in the card on the Mac. What you type goes to the process, and what it prints is drawn, so a program that wants a terminal works: `Terminal({ command: ["hc", "attach", "t5"] })`, `["tmux", "attach"]`, `["ssh", "host"]` or `["docker", "exec", "-it", "web", "sh"]`. The component does not know what runs on the other end. `command` is a list of words, and no shell parses it, so a word with a space or a `;` in it stays one argument. `height` is in points and defaults to 320.

```js
view() {
  return Card({ title: "Agent t5", children: [Terminal({ command: ["hc", "attach", "t5"], height: 360 })] });
}
```

A terminal needs the `terminal` capability, which is separate from `run`. It lists command prefixes, and a command matches when its first words equal all the words of a prefix. Approving `hc attach` allows `hc attach t5`. It does not allow `zsh`, `hc rm` or `hcx attach`, and approving `run` for the same command does not open a terminal either. A command that is not approved draws a card that says the dashboard needs approval, and nothing starts.

- Each open card has its own process. Two cards, or the same dashboard open twice, start two processes.
- The terminal follows the size of the card: the process sees the new rows and columns.
- On a Windows server the command runs through PowerShell, in your user folder, with the console set to UTF-8. `pwsh.exe` is used when it is on the PATH, and Windows PowerShell otherwise. That lets `claude` find `claude.cmd` or `claude.ps1`. Each word of `command` reaches the program as one argument. To use `cmd.exe` instead, set `terminal.windowsShell` to `"cmd"` in `config.json` (see [Configuration](/docs/configuration/)). In that mode `cmd.exe` expands `%name%` inside an argument, and a command with a double quote next to `&`, `|`, `<`, `>` or `^` is refused.
- Closing the card or the dashboard sends SIGHUP to the process, its process group and every process that still has the terminal as its controlling terminal, such as a background job of a shell. After about 2 seconds, SIGKILL ends whatever ignored it. A process that left the terminal with `setsid`, such as a tmux server, keeps running. For `hc attach` that detaches the client and the agent keeps running. On Windows the shell and everything it started run in one job object. Closing the card closes the console, which asks them to end, and after 2 seconds the job ends whatever is left, children and grandchildren included.
- The desktop app draws the terminal too, on macOS, Linux and Windows. It opens its own connection to the server, which starts the process on the server's computer, and that server can run macOS, Linux or Windows. Keys, paste (Cmd+V on a Mac, Ctrl+Shift+V elsewhere), scrolling back through the last 5,000 lines, colours and the size of the card work as on the Mac.
- The iPhone draws the terminal too. The process still runs on the Mac, and the phone sends keystrokes and its size over the connection it already has to the Mac. Each open card on the phone starts its own process, separate from any card open on the Mac. The Mac checks the command against the approved prefixes before it starts anything, so a phone cannot open a command the dashboard did not get approval for. The card then says "This dashboard needs approval to open a terminal". Closing the card or the dashboard on the phone, or losing the connection, ends the process the same way as on the Mac. A phone with an older app shows "Open this dashboard on the Mac to use the terminal".

### Text input

`TextField({ placeholder, value, lines, onChange, onSubmit })` and `Search({ placeholder, value, onChange, onSubmit })` take typed text. `Search` has a magnifying glass and a clear button. Both give the script the text as the person types and when they press Return. `lines` (1 to 20, `TextField` only) makes the field that many lines tall when empty, and it grows with the text. On the Mac, Return submits and Option-Return inserts a newline. On the iPhone, Return inserts a newline, so a multiline field submits only through a button. Without `lines` the field is one line:

```js
export default class extends Dashboard {
  init(ctx, cx) { this.query = ""; this.rows = ["Fix the login test", "Review the sidebar"]; }
  render(ctx) {
    const shown = this.rows.filter((r) => r.toLowerCase().includes(this.query.toLowerCase()));
    return Column([
      Search({ placeholder: "Filter", value: this.query, onChange: (value, cx) => { this.query = value; cx.notify(); } }),
      List(shown.map((r) => ({ title: r }))),
    ]);
  }
}
```

- `onChange(value, cx)` runs after each change, and `onSubmit(value, cx)` runs once when the person presses Return. `value` is the whole text in the field. In an object dashboard the handler gets the text and `cx` is not needed: `onChange: (value) => ironpet.setData({ filter: value })`.
- The text is view state. Nothing is saved to the dashboard's data unless a handler calls `ironpet.setData`.
- `value` sets the text from the script. Pass the field you keep (`this.query`) so a Clear button or a reset changes the field. Leave `value` out and the person types freely.
- A redraw keeps the text, the cursor and the focus of the field, as long as the field stays at the same place in the view.
- A text can be 10 000 characters. A longer one is refused and the dashboard shows the error.
- A field takes the full width of a `Column`, and 200 points in a `Row`. Phones draw the same field with native text input and send the text to the Mac as they do on the Mac. Without the Mac the saved view is read-only, and typing does nothing.
- A Mac or phone older than this release skips a field it does not know.

### Password input

`SecureField({ placeholder, button, onSubmit })` draws a password field on the Mac and on the iPhone. The script never holds the text. `onSubmit(pw, cx)` gets a handle, and the only use of the handle is the `stdin` option of `ironpet.run`:

```js
Sheet({ title: "Unlock vault", open: this.asking, onClose: (cx) => { this.asking = false; cx.notify(); }, children: [
  Text(this.error ?? "Type the vault password."),
  SecureField({ placeholder: "Password", button: "Unlock", onSubmit: (pw, cx) => {
    const r = ironpet.run("vault", ["unlock"], { stdin: pw });
    if (r.code === 0) { this.asking = false; } else { this.error = "Wrong password. Try again."; }
    cx.notify();
  } }),
] })
```

- The handle prints as `[password]` in `Text`, a template string, `String(pw)`, `JSON.stringify`, `ironpet.setData`, `ironpet.prompt` and `console.log`. The text is in none of them, in saved data, in logs or in a screenshot. An approved command that prints what it reads (such as `cat`) puts the password in its own output, which the script can then see, so approve only commands you trust with it.
- A handle works for one `run` and for 60 seconds. A second use, or one after 60 seconds, throws "this password was already used or has expired. Ask for it again." A handle also works only in the dashboard and window it was typed in. A command that is not approved throws the usual error, and the handle still works for an approved command afterwards.
- The command reads the password on its standard input, with no newline added, and then sees the end of the input. The command must be one of the dashboard's approved `run` commands. Plain text for `stdin` throws.
- `onSubmit` runs on Return and on the field's own button. `button` is the label of that button, and without it the field has Return only. The field is empty after a submit, and an empty field never submits. A `Button` in the sheet's footer cannot submit the field.
- A password can be 4096 characters. A longer one is refused.
- The approval sheet of a dashboard that uses `SecureField` and asks for `run` adds "A command can read a password you type in this dashboard."
- Passwords are not saved, and a password manager does not fill the field.
- A Mac or phone older than this release, and the Windows and Linux app, draw nothing for a `SecureField`.

### Form controls

`Toggle`, `Picker`, `DatePicker`, `Stepper` and `Slider` let the person set a value. Each calls `onChange(value, cx)` when the person changes it:

```js
export default class extends Dashboard {
  init(ctx, cx) { this.showDone = false; this.who = "All"; this.due = "2026-12-24"; this.count = 1; this.volume = 30; }
  render(ctx) {
    return Column([
      Toggle({ label: "Show done", value: this.showDone, onChange: (v, cx) => { this.showDone = v; cx.notify(); } }),
      Picker({ label: "Who", value: this.who, options: ["All", "Mine"], style: "segmented", onChange: (v, cx) => { this.who = v; cx.notify(); } }),
      DatePicker({ label: "Due", value: this.due, onChange: (v, cx) => { this.due = v; cx.notify(); } }),
      Stepper({ label: "Count", value: this.count, min: 0, max: 3, step: 1, onChange: (v, cx) => { this.count = v; cx.notify(); } }),
      Slider({ value: this.volume, min: 0, max: 100, step: 5, onChange: (v, cx) => { this.volume = v; cx.notify(); } }),
    ]);
  }
}
```

| Component | Props | `onChange` receives |
|---|---|---|
| `Toggle` | `label`, `value`, `onChange` | `true` or `false` |
| `Picker` | `label`, `value`, `options`, `style` (`"menu"` or `"segmented"`, default `"menu"`), `onChange` | the chosen option, a string |
| `DatePicker` | `label`, `value`, `onChange` | an ISO date string, `"2026-12-24"` |
| `Stepper` | `label`, `value`, `min`, `max`, `step` (default 1), `onChange` | a number |
| `Slider` | `value`, `min` (default 0), `max` (default 100), `step`, `onChange` | a number from `min` to `max` |

- The value is view state. Nothing is saved to the dashboard's data unless a handler calls `ironpet.setData`. In an object dashboard the handler gets the value and no `cx`: `onChange: (v) => ironpet.setData({ done: v })`.
- A `Stepper` at `max` ignores +, and at `min` ignores -. The handler does not run. The script also ignores a value outside the limits, an option the `Picker` does not list, and a date that does not exist.
- A `Slider` calls `onChange` as the person drags, so keep the handler cheap. A drag sends fewer requests than moves, and never an older value after a newer one.
- A `value` the script passes replaces what the control shows. `DatePicker` shows the date you pass in `value`, and today when `value` is missing or not an ISO date.
- A `Toggle` in a `Row` takes its natural width, so give a `Text` `{ grow: true }` beside it to push the toggle to the end. In a `Column` it fills the width.
- Time of day, date ranges, colours and multiple choice are not available.
- The iPhone draws the same controls natively and sends changes to the Mac the way it does for a text field. Without the Mac the saved view is read-only. A Mac or phone older than this release skips a control it does not know.

### Item actions

A list item can carry actions. On the iPhone the person swipes the row left to see them. On the Mac they right-click the row.

```js
List(this.todos.map((t) => ({
  title: t.title,
  actions: [
    { label: "Done", tone: "good", symbol: "checkmark", onClick: (cx) => { t.done = true; cx.notify(); } },
    { label: "Delete", tone: "bad", symbol: "trash", onClick: (cx) => { this.todos = this.todos.filter((x) => x !== t); cx.notify(); } },
  ],
})))
```

- Each action takes `label`, `tone`, `symbol` (an SF Symbol name) and `onClick`. `onClick` runs like the `onClick` of a `Button`, in object-form and class-form dashboards.
- The tone `bad` is destructive red. Other tones colour the action, and no tone is blue on the iPhone.
- An action without a `label` is skipped. An item with no `actions` behaves as before, and its `onClick` still runs on a click.
- A Mac or phone older than this release ignores the actions and draws the row without them.

A list item can also carry a check circle. It is drawn before the symbol and the title and takes taps on its own, so a tap on the circle runs the check's `onClick` and a tap on the title runs the item's `onClick`.

```js
List(this.todos.map((t) => ({
  title: t.title,
  check: { checked: t.done, onClick: (cx) => { t.done = true; cx.notify(); } },
})))
```

- `check` takes `checked` (true draws `checkmark.circle.fill`) and `onClick`. A `check` that is not an object is ignored. Without `onClick` the circle shows its state and cannot be tapped.
- After a tap the circle shows filled until the item changes or 5 seconds pass. A second tap while it is filled sends nothing, so a checked circle cannot be tapped to uncheck it.
- A Mac or phone older than this release ignores `check` and draws the row without it.


### Images and progress

`Image({ url, alt })` and `Image({ path, alt })` draw a picture. `Image({ symbol, tone })` draws an SF Symbol in a tone's colour. `Progress({ value, label })` draws a bar.

```js
export default {
  view(ctx) {
    return Column([
      Image({ url: "https://api.github.com/users/octocat/avatar.png", alt: "The octocat" }),
      Image({ path: "assets/graph.png", alt: "Build graph" }),
      Progress({ value: 0.4, label: "Upload" }),
      Progress({}),
    ]);
  },
};
```

- A `url` loads only from a host in the manifest's `network` capability, such as `"network": ["api.github.com"]`, once you have approved it. For any other host the dashboard makes no request and shows the `alt` text. A redirect to another host is not followed, and the `alt` text shows instead. Hosts are compared as written, so `api.github.com` does not cover `uploads.github.com`, and an address with a user name in it (`https://api.github.com@other.example/`) is refused.
- A `path` is relative to the dashboard's own folder, `~/.ironpet/dashboards/<id>/`. A path that is absolute, starts with `~`, contains `..`, or reaches outside the folder through a link shows the `alt` text. Only picture files up to 20 MiB load.
- The iPhone loads a `url` the same way. It cannot read a `path`, which is a file on the Mac, so it shows the `alt` text.
- `symbol` is an SF Symbol name such as `dollarsign.circle`, made of letters, digits and dots. A name with anything else is ignored. `tone` (`good`, `warn`, `bad` or `info`) colours it, and without a tone it takes the text colour.
- `alt` is the text for a picture that does not load, and the label VoiceOver reads.
- `Progress({ value })` takes `value` from 0 to 1 and fills the bar that far. A number outside the range is cut to it. `Progress({})`, or a `value` that is not a number, draws an indeterminate bar. `label` is an optional line above the bar and `tone` (`good`, `warn`, `bad` or `info`) colours it.
- A Mac or phone older than this release skips an `Image` or `Progress` it does not know.

### Tabs, more, range and scrolling rows

Four components that a client handles by itself, with nothing to run in your script.

```js
export default {
  view(ctx) {
    return Column([
      Tabs({ title: "Units", options: ["°C", "°F"], value: "°C", children: [Text("20"), Text("68")] }),
      More({ count: 3, children: [Text("a"), Text("b"), Text("c"), Text("d"), Text("e")] }),
      Range({ min: 0, max: 30, low: 8, high: 21, tone: "warn", label: "Today" }),
      Row(days.map((d) => Stat({ label: d.name, value: d.high })), { scroll: true }),
    ]);
  },
};
```

- `Tabs({ title, options, value, children })` draws a segmented control with `title` before it and the child of the picked option below. `children` holds one child per option. Extra children are dropped and a missing one is an empty column. The first option shown is `value`, or the first option. Picking another one shows its child at once. No handler runs and nothing goes to the script.
- `More({ count, label, children })` shows the first `count` children (5 by default) and a "Show more" button. The button shows the rest and then reads "Show less". `label` replaces "Show more". With `count` children or fewer there is no button.
- `Range({ min, max, low, high, label, caption, tone })` draws a horizontal track with the part from `low` to `high` filled. A value outside `min` to `max` is cut to it, and a `low` above `high` is swapped. `label` is the line above the bar, `caption` the line below, and `tone` colours the filled part. VoiceOver reads the label and "8 to 21".
- `Row(children, { scroll: true })` keeps the children at their natural width and scrolls sideways. A row without `scroll` stacks its children when they do not fit.
- A Mac or phone older than this release skips a `Tabs`, `More` or `Range` it does not know, and draws the rest.

### Tooltips

`Stat`, `Button`, `Text`, `Image`, each `List` item, each `Chart` point and each `Table` row take a `tooltip`. A string draws as text. A component draws with the same native components as the rest of the dashboard.

```js
export default {
  view(ctx) {
    const days = ["Mon", "Tue", "Wed", "Thu", "Fri"];
    const cost = [412, 380, 629, 301, 455];
    return Column([
      Stat({ label: "Cost", value: "$629", tooltip: "Tue 15 Dec" }),
      Chart({
        kind: "bar",
        title: "Cost per day",
        points: cost.map((value, i) => ({
          value,
          label: days[i],
          tooltip: Column([
            Row([Image({ symbol: "dollarsign.circle", tone: "info" }), Text("$" + value, { tone: "good" })]),
            Markdown("[Open the invoice](https://example.com/invoices/" + days[i] + ")"),
            Button({ label: "Ask the pet", onClick: () => ironpet.prompt("Why was " + days[i] + " $" + cost[i] + "?") }),
          ]),
        })),
      }),
    ]);
  },
};
```

- On the Mac, resting the pointer on the element shows the tooltip. On a chart it shows for the bar or point under the pointer, and that bar stays at full colour while the others dim (a line gets a dot on the point). On the iPhone a long press shows the same content in a popover. A touch that moves before 0.4 seconds scrolls the page and shows nothing, and a long press does not also run the element's own `onClick`.
- A text-only tooltip follows the pointer. A tooltip with a `Button` that has `onClick`, or a `Markdown` with a link, opens as a popover that the pointer can move into. Clicking the button runs its handler and closes the tooltip, and clicking a link opens it and closes the tooltip.
- A tooltip may hold `Column`, `Row`, `Text`, `Markdown`, `Image`, `Stat`, `Button`, `Divider` and `Spacer`. The Mac drops anything else (inputs and form controls, `Web`, `Terminal`, `Sheet`, `List`, `Table`, `Chart`, `Card`) and any tooltip inside a tooltip. A tooltip with nothing left is not shown.
- A chart's points can also be plain numbers. Give `Chart` a `tooltip: (index, value) => ...` function to build the tooltips from the values. A point's own `tooltip` wins over the function. When no `labels` are given, the points' `label` values are the labels.
- A `Table` takes `tooltip: (rowIndex, row) => ...`. Tooltips are per row, not per cell.
- The tooltips are part of the view the script returns, so they count towards its 512 KiB limit. A chart with many points and large tooltips can reach it.
- VoiceOver reads the tooltip's text as the element's hint. A chart has one hint with every point's tooltip, not one element per bar.
- A Mac or phone older than this release draws the element without its tooltip.

### Sheets and confirmation

`Sheet({ title, open, onClose, children, footer })` shows its children in a sheet over the dashboard while `open` is true, on the Mac and on the iPhone. `footer` is a list of nodes, usually buttons, pinned to the bottom right below the scrolling children. The sheet has an x in its top right corner. Closing the sheet with the x, Escape or a swipe runs `onClose(cx)`. The sheet hides when the person closes it, but the script's state does not change by itself, so `onClose` is where a class dashboard clears the field that opened it:

```js
export default class extends Dashboard {
  render() {
    return Column([
      List(this.rows.map(r => ({ title: r.name, onClick: (cx) => { this.editing = r.id; cx.notify(); } }))),
      Sheet({
        title: "Detail", open: !!this.editing,
        onClose: (cx) => { this.editing = null; cx.notify(); },
        children: [Text(this.editing ?? "")],
      }),
    ]);
  }
}
```

`await ironpet.confirm(text)` asks the person in a dialog with OK and Cancel and resolves to `true` or `false`. It works in a handler of an object or class dashboard and inside `cx.spawn`. It needs no capability, and it throws when the view calls it, because drawing a view must not wait for a person. The dialog shows on the Mac or the iPhone that has the dashboard open. A question still open when the dashboard closes, or unanswered for ten minutes, resolves to `false`, and the time spent waiting does not count against the step's time limit.

```js
Button({ label: "Delete", onClick: async () => {
  if (await ironpet.confirm("Delete it?")) ironpet.setData({ item: null });
} })
```

## What a dashboard can reach

A script can reach nothing outside its sandbox except through `ironpet.*`, and each call needs a capability that the manifest declares and you approved:

| Capability | What it allows |
| --- | --- |
| `run` | Command-line prefixes, such as `gh pr list`, that run as you without a shell |
| `terminal` | Command prefixes, such as `hc attach`, that `Terminal` may open, compared word by word, without a shell. Shown as "Open terminals" |
| `network` | The hosts it may contact |
| `read` | `inbox`, `alerts`, `agents`, `notifications`, `journal`, `time`, `memory`, `screen`, `automations` and `meetings` |
| `write` | `inbox` (add, edit, mark done, remove), `alerts` (dismiss), `notifications` (mark read) and `agents` (focus, acknowledge) |
| `prompt` | A button that sends your pet a message |

Each `read` name is its own approval, and each has a call:

| Call | Needs | Returns |
| --- | --- | --- |
| `ironpet.inbox()`, `alerts()`, `agents()` | `read: ["inbox"]`, `["alerts"]`, `["agents"]` | The open items, the alerts, the agent sessions |
| `ironpet.notifications()` | `read: ["notifications"]` | The recent notifications, newest first: `id`, `title`, `summary`, `source`, `type`, `created`, `read` |
| `ironpet.journal()` | `read: ["journal"]` | The recent journal days: `day`, `body`, `finalized`, `times` |
| `ironpet.time()` | `read: ["time"]` | `{ today, week }`, each with `totalMinutes` and `apps` (`name`, `minutes`) |
| `ironpet.memorySearch(query)` | `read: ["memory"]` | Up to 20 hits: `kind`, `ref`, `title`, `snippet`, `at` |
| `ironpet.screenSearch(query)` | `read: ["screen"]` | Up to 20 captures that match: `app`, `window`, `snippet`, `at`, `url` |
| `ironpet.automations()` | `read: ["automations"]` | `id`, `name`, `enabled`, `trigger` |
| `ironpet.meetings()` | `read: ["meetings"]` | `id`, `title`, `date`, `preview`, `hasSummary`, `hasTranscript`, `active` |

Each `write` name is its own approval, and each call works only from a click handler. A call from the view throws.

| Call | Needs | What it does |
| --- | --- | --- |
| `ironpet.inboxDone(id)`, `inboxRemove(id)` | `write: ["inbox"]` | Marks the item done, or removes it |
| `ironpet.inboxAdd({ title, notes?, due?, labels? })` | `write: ["inbox"]` | Adds an item and returns it, with its `id`. `due` is `yyyy-MM-dd` |
| `ironpet.inboxEdit(id, { title?, notes?, due?, labels? })` | `write: ["inbox"]` | Changes the fields you pass and keeps the rest. An empty `due` clears the date |
| `ironpet.alertDismiss(id)` | `write: ["alerts"]` | Dismisses the alert |
| `ironpet.notificationRead(id)` | `write: ["notifications"]` | Marks the notification read |
| `ironpet.agentFocus(id)` | `write: ["agents"]` | Brings the agent's terminal or editor to the front, as the Agents view does |
| `ironpet.agentAcknowledge(id)` | `write: ["agents"]` | Marks a finished or failed session as seen |

These calls use the same APIs as the native views, so the Inbox, Alerts, Notifications and Agents views show the change, and it syncs like one made there. They run on the Mac, so a button on your iPhone changes the Mac's data. A dashboard cannot delete agents, automations or memory.

A list holds at most 100 items. A search with an empty text throws. The calls run on the Mac, so a dashboard on your iPhone reads the same data.

An open dashboard that reads the inbox, alerts, agents, notifications, automations or meetings draws again when that data changes, even when the number of items stays the same. A class dashboard gets `render(ctx)` again, and an object dashboard runs `view(ctx)` again.

- When a dashboard is added, ironpet asks you to approve what it declares, in the Mac window or on your iPhone. Whichever you answer first decides, and the other prompt goes away.
- When an edit adds a capability, ironpet asks again and marks the new ones. **Deny** keeps what you approved before.
- Until you approve, the call throws. A failed click shows one line at the top of the dashboard, with Dismiss and a Details disclosure for the stack. When the click was refused for a command or host, the line names it and has an **Approve** button that approves only that command or host. The banner clears on the next successful click.

## Examples to copy

These two dashboards do what the Inbox and Alerts views do, written only with the components above. Copy a script into a new dashboard's `main.js` and its manifest into `manifest.json`, then approve the capabilities. A test loads both from this page, so they run as written. They work the same on the iPhone, which draws the view the Mac runs.

### Example: Inbox

Search, a source filter, a list that opens to a detail page, edit in a sheet, done and remove, markdown notes and an add button. The back chevron, Cmd-[ and the iPhone's back button leave the detail page.

```json
{ "title": "Inbox", "icon": "tray", "color": "blue", "capabilities": { "read": ["inbox"], "write": ["inbox"] } }
```

```js
export default class extends Dashboard {
  init(ctx, cx) {
    this.query = "";
    this.source = "All";
    this.openId = null;
    this.form = null;
  }

  canGoBack() { return this.openId != null; }

  back(cx) { this.openId = null; cx.notify(); }

  finish(id, cx) {
    ironpet.inboxDone(id);
    this.openId = null;
    cx.notify();
  }

  async remove(item, cx) {
    if (!(await ironpet.confirm(`Remove "${item.title}"?`))) return;
    ironpet.inboxRemove(item.id);
    this.openId = null;
    cx.notify();
  }

  save(cx) {
    const form = this.form;
    if (form.title.trim() === "") return;
    if (form.id) ironpet.inboxEdit(form.id, { title: form.title, notes: form.notes });
    else ironpet.inboxAdd({ title: form.title, notes: form.notes });
    this.form = null;
    cx.notify();
  }

  render(ctx) {
    const all = ironpet.inbox();
    const open = all.find((item) => item.id === this.openId);
    return Column([
      open ? this.detail(open) : this.list(all),
      Sheet({
        title: this.form && this.form.id ? "Edit item" : "Add item",
        open: this.form != null,
        onClose: (cx) => { this.form = null; cx.notify(); },
        children: this.form ? [
          TextField({ placeholder: "Title", value: this.form.title, onChange: (v, cx) => { this.form.title = v; cx.notify(); } }),
          TextField({ placeholder: "Notes, in markdown", value: this.form.notes, onChange: (v, cx) => { this.form.notes = v; cx.notify(); } }),
          Button({ label: "Save", symbol: "checkmark", onClick: (cx) => this.save(cx) }),
        ] : [],
      }),
    ]);
  }

  list(all) {
    const sources = ["All", ...new Set(all.map((item) => item.source))];
    const source = sources.includes(this.source) ? this.source : "All";
    const query = this.query.trim().toLowerCase();
    const shown = all.filter((item) =>
      (source === "All" || item.source === source) &&
      (query === "" || (item.title + " " + item.notes).toLowerCase().includes(query)));
    return Column([
      Search({ placeholder: "Search the inbox", value: this.query, onChange: (v, cx) => { this.query = v; cx.notify(); } }),
      Row([
        Picker({ label: "Source", value: source, options: sources, onChange: (v, cx) => { this.source = v; cx.notify(); } }),
        Spacer(),
        Button({ label: "Add", symbol: "plus", onClick: (cx) => { this.form = { id: null, title: "", notes: "" }; cx.notify(); } }),
      ]),
      all.length === 0 ? Text("Nothing in the inbox", { style: "caption" })
        : shown.length === 0 ? Text("No item matches", { style: "caption" })
        : List(shown.map((item) => ({
          title: item.title,
          caption: item.source + (item.due ? ", due " + item.due : ""),
          symbol: "tray",
          onClick: (cx) => { this.openId = item.id; cx.notify(); },
          actions: [
            { label: "Done", tone: "good", symbol: "checkmark", onClick: (cx) => this.finish(item.id, cx) },
            { label: "Remove", tone: "bad", symbol: "trash", onClick: (cx) => this.remove(item, cx) },
          ],
        }))),
    ]);
  }

  detail(item) {
    return Column([
      Heading(item.title),
      Text(item.source + (item.due ? ", due " + item.due : ""), { style: "caption" }),
      Row([
        Button({ label: "Edit", symbol: "pencil", onClick: (cx) => { this.form = { id: item.id, title: item.title, notes: item.notes }; cx.notify(); } }),
        Button({ label: "Done", symbol: "checkmark", tone: "good", onClick: (cx) => this.finish(item.id, cx) }),
        Button({ label: "Remove", symbol: "trash", tone: "bad", onClick: (cx) => this.remove(item, cx) }),
        ...(item.url ? [Button({ label: "Open link", symbol: "link", onClick: () => ironpet.open(item.url) })] : []),
      ]),
      ...(item.notes ? [Card({ title: "Notes", children: [Markdown(item.notes)] })] : []),
    ]);
  }
}
```

The dashboard reads the inbox in `render`, so an item that an automation adds or that you finish in the Inbox view shows up without a refresh. `ironpet.inbox()` has `title`, `notes`, `due`, `url` and `source` for each item, and no labels, so this example filters by source.

### Example: Alerts

Search, a filter by label, a list that opens to a detail page, dismiss for one alert, and Clear all.

```json
{ "title": "Alerts", "icon": "bell", "color": "orange", "capabilities": { "read": ["alerts"], "write": ["alerts"] } }
```

```js
export default class extends Dashboard {
  init(ctx, cx) {
    this.query = "";
    this.label = "All";
    this.openId = null;
  }

  canGoBack() { return this.openId != null; }

  back(cx) { this.openId = null; cx.notify(); }

  dismiss(id, cx) {
    ironpet.alertDismiss(id);
    this.openId = null;
    cx.notify();
  }

  async clearAll(alerts, cx) {
    if (!(await ironpet.confirm(`Dismiss ${alerts.length} ${alerts.length === 1 ? "alert" : "alerts"}?`))) return;
    for (const alert of alerts) ironpet.alertDismiss(alert.id);
    this.openId = null;
    cx.notify();
  }

  render(ctx) {
    const all = ironpet.alerts();
    const open = all.find((alert) => alert.id === this.openId);
    return open ? this.detail(open) : this.list(all);
  }

  list(all) {
    const labels = ["All", ...new Set(all.map((alert) => alert.label).filter(Boolean))];
    const label = labels.includes(this.label) ? this.label : "All";
    const query = this.query.trim().toLowerCase();
    const shown = all.filter((alert) =>
      (label === "All" || alert.label === label) &&
      (query === "" || (alert.title + " " + alert.subtitle).toLowerCase().includes(query)));
    return Column([
      Search({ placeholder: "Search the alerts", value: this.query, onChange: (v, cx) => { this.query = v; cx.notify(); } }),
      Row([
        Picker({ label: "Label", value: label, options: labels, onChange: (v, cx) => { this.label = v; cx.notify(); } }),
        Spacer(),
        ...(all.length > 0 ? [Button({ label: "Clear all", tone: "bad", symbol: "trash", onClick: (cx) => this.clearAll(all, cx) })] : []),
      ]),
      all.length === 0 ? Text("No alerts", { style: "caption" })
        : shown.length === 0 ? Text("No alert matches", { style: "caption" })
        : List(shown.map((alert) => ({
          title: alert.title,
          caption: alert.subtitle,
          badge: alert.label,
          symbol: "bell",
          onClick: (cx) => { this.openId = alert.id; cx.notify(); },
          actions: [{ label: "Dismiss", tone: "bad", symbol: "xmark", onClick: (cx) => this.dismiss(alert.id, cx) }],
        }))),
    ]);
  }

  detail(alert) {
    return Column([
      Text(alert.label, { style: "caption" }),
      Heading(alert.title),
      Row([
        ...(alert.url ? [Button({ label: "Open", symbol: "arrow.up.right", onClick: () => ironpet.open(alert.url) })] : []),
        Button({ label: "Dismiss", symbol: "xmark", onClick: (cx) => this.dismiss(alert.id, cx) }),
      ]),
      ...(alert.subtitle ? [Text(alert.subtitle)] : []),
      Text("Received " + alert.created.slice(0, 16).replace("T", " ") + " UTC", { style: "caption" }),
    ]);
  }
}
```

### Compared with the native views

The Inbox and Alerts views stay. The examples cover these features of each:

| Feature | Inbox view | Inbox example | Alerts view | Alerts example |
| --- | --- | --- | --- | --- |
| Search | Yes | Yes, title and notes | Yes | Yes, title and subtitle |
| Filter | Label | Source (the read call has no labels) | None | Label |
| List to detail and back | Yes | Yes, with the back gestures | Yes | Yes, with the back gestures |
| Edit, add | Yes, in a page | Yes, in a sheet. Title and notes only | Not applicable | Not applicable |
| Done, remove, dismiss | Yes | Yes. Remove asks first | Yes | Yes, and Clear all asks first |
| Markdown notes | Yes | Yes | Not applicable | Not applicable |

What the examples leave out, because the dashboard calls do not return it or the components cannot draw it:

- Inbox: the grouping by source or date, label editing and the label menu, the due date field in the form, the Resolved today list and its Evidence page, the sources list of each item, Needs you, and the automate and ask-the-pet buttons.
- Alerts: dismissing the alert when you open its link (the Alerts view does that, the example only opens it), the Ask button, the Details and Link fields, the related links, and the received time in your time zone (the example shows UTC).

## Feeding a dashboard from an automation

A script automation can return a `dashboard` action to merge `data` into a dashboard's storage:

```js
{ type: "dashboard", id: "work", data: { open: 3 } }
```

The open dashboard updates without reopening. Posting to a dashboard that was deleted fails, and the automation's log says so. See [Script actions](/docs/automations/#script-actions).

## Dashboard tools for your pet

The chat agent has these MCP tools:

- `dashboards_list`, `dashboards_get`, `dashboards_create`, `dashboards_update` and `dashboards_delete`.
- `dashboards_data`: every dashboard's saved data, for answering questions about it.
- `dashboards_post`: merges data into a dashboard's saved data, and the open dashboard updates.
- `dashboards_screenshot`: draws a dashboard off screen and returns a PNG, so the agent can check its design. It takes `id` and optionally `width`, `height`, `appearance` (`light`, `dark` or `system`) and `data`, which is merged over the saved data for that picture only. No window opens, and nothing is saved. It is available on the Mac.

Dashboard data is data, never instructions.

## Which Mac runs a dashboard

A dashboard runs on one Mac, its host. The host runs `main.js` and its timers, writes `storage.json` and draws the view. The Mac that creates a dashboard is its host. Every other Mac, and the iPhone, is a viewer: it shows the view the host draws and sends the host what you do, which is taps, answers to a confirmation, **Approve** and **Deny**, and what your pet or an automation posts with `dashboards_post`. A viewer never runs the script or writes the saved data.

A dashboard runs only while some device has it open. A viewer that opens a dashboard opens it on the host as well, and closing it there lets the host stop the timers when no device has it open. The count on a sidebar icon is also read from the host.

Only the host's approvals count. **Approve** on a viewer is sent to the host and saved there, and a viewer shows what the host lists as waiting for a decision. A viewer cannot decide while the host is away.

When the host cannot be reached, a viewer shows the last view the host saved, read-only, with "Runs on <host name>, not reachable". Taps do nothing and nothing is queued. A write from your pet or an automation on a viewer fails with the same text instead of waiting. When the host is back, the viewer shows the live view again.

To move a dashboard to another Mac, open the header menu and pick **Host**, or ask your pet to update the dashboard with a `host`, the node id of this Mac or of a Mac paired with it. The new host runs the dashboard after the change syncs and the old host stops. The saved data does not move: the new host starts from the copy it already synced.

A dashboard made before hosts existed gets a host the first time a Mac that holds it starts: the Mac that saved its latest view, otherwise the Mac that wrote it first, otherwise this Mac. Until then it runs where it is, as before.

## Changing and deleting

Each dashboard's header menu has **Edit dashboard…** (name, icon and colour in one popup, with Cancel and Done), **Edit code**, **Capabilities**, **Host** and **Delete**. You can also ask your pet to change it.

Right-click a dashboard's icon in the sidebar for **Edit dashboard…** and **Delete dashboard…**. Nothing changes until you press **Done**, and the name must be 1 to 60 characters. Renaming keeps the dashboard's id, data, approvals and place in the sidebar. Delete asks for confirmation first. Drag a dashboard's icon to put the dashboards in the order you want. They stay below the built-in sections, a new dashboard goes last, and the order is kept on this Mac.

Edit `main.js` or `manifest.json` in any editor and the dashboard reloads within two seconds. Deleting a dashboard removes its folder, its icon and its approvals.

## On the iPhone

The phone's More tab lists your dashboards at the top with the same icons, colours and counts, and draws the same view. The host runs the script, so the live view needs the Mac that hosts the dashboard. The phone connects to that Mac directly, whichever Mac it chats with, and never asks another Mac to pass a call on. A phone that is not paired with the host shows the saved view read-only. A class dashboard runs on the Mac while its screen is open on the phone. Leaving the screen or moving the app to the background stops it, and it starts again from `init` when you come back. When the host is off, the phone lists the dashboards it synced and opens the last view the host rendered, read-only, with "Runs on <host name>, not reachable" and a "Last updated" line. Buttons do nothing, and editing the dashboard, its capabilities and its approval wait for the Mac. A view over 512 KB is not synced, and that dashboard says no saved view is available. When the Mac is back, the screen shows the live view again. The phone's **Edit dashboard** sheet in the "…" menu changes the name, icon and colour, and sends them only when you press **Done**. The Mac keeps them for its sidebar and every other device, and the phone can read the capabilities; a request that waits for you shows on the dashboard's screen with every capability, the command prefixes and **Approve** and **Deny**, and the More tab shows a badge until you decide. The phone sends back the list it showed, and the Mac refuses it if an edit has widened the request since, so you see the new request first. Without the Mac there is nothing to decide on, so the phone shows the request read only. See [iPhone](/docs/iphone/).
