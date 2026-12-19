---
title: Desktop control
description: Let the agents you run in ironpet read and operate other Mac apps through Accessibility, with approval for anything risky.
section: Features
order: 8.5
---

Desktop control lets the agents you run in ironpet read and operate other Mac apps: read a window, press a button, fill a field, pick an option, press a key, click and scroll. It works through Accessibility, so there's nothing to install and no separate permission. It uses the Accessibility access ironpet already has.

It's off by default. Turn it on under **Settings → Screen → Desktop control**. macOS asks for Accessibility if ironpet doesn't have it yet.

| Setting | Key | Notes |
| --- | --- | --- |
| Desktop control | `desktopControl.enabled` | Default off |

Agents use it for what only an app's window can do. When a command, an API or a file does the job, they use that instead.

## The tools

Agents get sixteen `desktop_*` MCP tools. The bundled `ironpet-desktop` skill tells them how to use them.

| Tool | What it does |
| --- | --- |
| `desktop_do(task)` | Hands a whole task to the [desktop agent](#desktop-agent) and waits for it to end. Returns a summary and the actions it took. Returns an error when the user stops it or refuses a question, and when the agent is busy with another request. It works on the front window, and it needs the model you picked for the desktop agent (see below) |
| `desktop_activity(limit?)` | Read-only. Returns what the desktop agent did lately, newest first: up to 20 requests from the last hour (`limit` 1 to 20, default 10). Each has its time, whether you spoke it or `desktop_do` sent it, your words, the action lines, how it ended (running, done, failed, stopped, declined) and the answer. A request that is running comes first, with the actions so far. It holds the same lines as [Earlier requests](#earlier-requests), so no typed text, query strings or password field names |
| `desktop_helper_stop()` | Stops the desktop agent, turns desktop mode off and hides its helper, the same as clicking the x on the helper. The main agent calls it only when you asked in your latest message. The request that runs stops, a question that waits is answered no, desktop mode turns off and the microphone closes. It changes nothing in other apps, needs no approval and works with Desktop control off. The next request or the shortcut brings the helper back. |
| `desktop_snapshot(app, window?, root?, role?, text?, depth?, full_text?)` | Reads a window live and returns an outline, one element per line, with a ref on every line. `root` (a ref) reads a subtree, and `role` lists the elements with that role. The outline cuts each element's text at 100 characters. `full_text` returns up to 2,000 characters per element with the line breaks kept, and a `root` that is a single element returns its whole text without it. Use `full_text` with `role` or `root` so the result stays small |
| `desktop_find(app, window?, role?, name?, value?)` | Lists the elements that match, each with a ref |
| `desktop_press(ref)` | Performs the element's press action, or its default action (confirm, pick, open) |
| `desktop_set_value(ref, text)` | Sets the value of a text field or other settable element. Like `desktop_type`, it reads the value back and falls back to key events when a web page ignores the write |
| `desktop_type(ref, text)` | Focuses the element and inserts text at the caret, or appends it when only the whole value can be set. It reads the value back and, when a web page ignores the write, sends the text as key events. The result says which method worked and fails when the text did not land |
| `desktop_focus(ref)` | Focuses an element, or raises a window |
| `desktop_select(ref, text?)` | Picks the option with that text in a popup, combo box, list, table or outline. Without `text`, selects the element itself |
| `desktop_check(ref, checked)` | Makes a checkbox, switch or radio button checked or unchecked. Does nothing when it's already in that state |
| `desktop_expand(ref, expand)` | Expands or collapses a disclosure triangle, outline row or popup. Does nothing when it's already in that state |
| `desktop_key(app, key, window?)` | Presses a key or combo, such as `return`, `escape`, `shift+tab`, `cmd+l` or `cmd+tab`. The app comes to the front first, then the key goes to the Mac as a keyboard sends it: each modifier down, the key down and up, each modifier up. System shortcuts work too, so `cmd+tab` and ``cmd+` `` switch apps or windows, and the next action reads the front app first and refuses an excluded one. If the app cannot be brought to the front, nothing is pressed. The function keys f1 to f12 are real function keys and do what they do on your Mac. Volume, brightness and media keys are `system_key` in `desktop_do`. |
| `desktop_click(ref or app, window?, x?, y?, button?, count?, modifiers?)` | Clicks with the mouse, for controls that ignore `desktop_press`, such as the drop-downs of web pages. With `ref` it clicks the centre of the element. With `app` and `x`, `y` it clicks that point, in points from the window's top-left corner. `button` is `left` or `right`, `count` 2 is a double click, and `modifiers` lists `cmd`, `shift`, `opt` or `ctrl` |
| `desktop_scroll(ref or app, window?, x?, y?, direction, amount?)` | Scrolls the mouse wheel over an element or over a window (its centre unless `x`, `y` are given). `direction` is `up`, `down`, `left` or `right`, and `amount` counts lines (default 3, at most 20) |
| `desktop_open_url(url, browser?, tab?, profile?)` | Opens an http or https address (a bare domain such as `apple.com` gets `https://`) in a new tab (or, with `tab: "current"`, in the front tab, which asks macOS for Automation permission for that browser the first time) of the named browser, else the frontmost browser, else the default one. `profile` is a browser profile by its name, or "other" for the one not in front; it works in Chrome, Brave and Edge, which ironpet reads from the browser's `Local State` file, and it starts the browser with that profile's folder |
| `desktop_screenshot(app, window?)` | Takes a picture of one window, not the whole screen. Needs Screen Recording |

A ref belongs to the last read of a window and works only while its element is unchanged, so an agent reads the window again after it acts. A tool that gets a stale or unknown ref says so and asks for a new snapshot. Two identical elements get refs ending in `~2`, `~3` and so on.

Actions use Accessibility, except `desktop_key`, typed text, `desktop_click`, `desktop_scroll`, the desktop agent's drag (see below) and `desktop_open_url`. Agents try `desktop_press` first and click only when an element ignores it.

Keys, typed text, clicks, scrolls and drags go to the Mac as if you had typed and clicked. The app comes to the front first and ironpet checks that it is there. For a click or a scroll the real pointer moves to the target, the event goes out, and the pointer goes back to where it was, unless you moved it in the meantime. A menu a click opened stays open. A point that another app's window covers, or that lies under the helper's own card, is refused and the result says so. ironpet marks its own events, so they do not pause the request, but your own mouse or keyboard still does. Its own Esc (it closes a menu with one) does not stop the request or count towards turning desktop mode off. While the helper moves the pointer, its flame and x do not take the click. A drag raises the window, moves to the start, presses, holds the button for 50 milliseconds, then sends points along the line at least 4 points apart (8 to 37 of them, within 150 milliseconds; every point carries how far the pointer moved, as apps that track a drag by distance need), holds 50 milliseconds at the end, releases and puts the pointer back. A freehand line takes a `path` of up to 200 points, and the pointer goes through every point in order, 4 points apart and 8 milliseconds between points, with no smoothing. A click holds the button for 60 milliseconds, and a double click waits 120 milliseconds between its two clicks. Both ends of a drag follow the rules of a click and are checked again right before the button goes down, and the button is always released when the drag stops or fails. After the button is up, the helper compares the whole area of the drag (a box around every point of its path, 24 points larger on each side) with a picture of the same area taken just before the press, at the screen's own resolution, once the screen has settled (up to one second), and ignores hidden windows and ironpet's own windows. A stroke, an ellipse or a freehand line anywhere in the area counts as a change, and the result says "The drag changed the picture along its path. Look at the picture to check it is what you meant." When nothing changed and the area was fully visible and freshly captured, the result is the error "drag had no effect: nothing moved at the start or the end point. Do not repeat this drag; try another way or tell the user it did not work.", and the drag is not reported as done. When the helper cannot be sure (no capture, an old capture, or most of the area hidden), it says "ironpet could not tell whether the drag did anything. Look at the picture and decide." and never calls that no effect. After a drag the helper looks at the picture and decides whether it is what you meant, and for a drawing it compares every part you asked for with the picture before it says done. The helper does not make the same drag again within that task (the same start, end and path points within 8 pixels), and does not repeat a click at the same point that changed nothing, unless the screen changed since or you spoke. It refuses the repeat with an error, writes "Refused a repeat of a drag that had no effect (start to end)" in the Helper log, and tries another way, such as opening the item and changing it in its editor, or says it could not. For troubleshooting, the Helper log window has a button "Try drag variants..." when Save the helper's pictures is on in Settings. It takes the last drag that had no effect and, after you confirm ("Each try moves the real pointer. Use a test event; a try that works moves it."), sends it twelve ways that differ in event source, timing, hover, flags, click state, a selecting click first, an AXPress first and where the button goes down. It stops at the first way that changes the picture, so a test event is moved once, and Esc stops it between tries. Before and after pictures (with the same hidden windows blanked as the helper's own pictures) and a JSON of each try go to `/Users/Shared/pr1092-frames/drag-probe/`, and the Helper log gets one line per try, such as "Drag variant 4 (non-coalesced flag bit): moved". Every drag adds an entry to the log with its start and end point, the screenshot pixels, the display (id, frame, scale), the role under the start point and the times the button went down and up. After a scroll, refs can be stale, so the agent reads the window again.

## Safety

These rules apply whatever the settings say:

- Password fields are read for their role only and never operated, and no key is sent while one has the focus.
- System keys skip the per-app checks because they are a fixed list of eleven names that types, sends and quits nothing, and they go to no app.
- Password managers, apps on the screen capture exclusion list, private browser windows and sites on the blocked-host list are never read or operated. The helper does apply a different rule to addresses than screen capture does: it reads and acts on local files, browser settings, developer tools, extension pages and pages whose address it cannot read, and it still never types into a password field. The page's picture and elements go to your model like any other page. What the helper stores about such a page says "a browser page", with no address, path or element name, and a saved picture of it is skipped with "Frame not saved: page not storable." Screen capture keeps its own rules unchanged. See [Never captured](/docs/screen/#never-captured). A password manager's web vault whose address the helper cannot read is no longer told apart by its site: the helper sees it, including any secret it shows as plain text. Password fields are still painted over, and the vault's apps and private windows are still refused.
- Nothing works while screen capture is paused or the screen is locked.
- An action on an element, or in a window, whose text says send, pay, delete, submit or buy (and forms of those words, plus purchase, check out and transfer) waits for you to press **Approve** in a bubble. **Reject**, or no answer in two minutes, fails the action.
- `desktop_key` always waits for **Approve** for <kbd>⌘↩</kbd>, <kbd>⌘Q</kbd> and <kbd>⌘W</kbd>. It also waits for <kbd>↩</kbd> or any other <kbd>⌘</kbd> combo when the focused window or element says send, pay, delete, submit or buy. A plain letter, <kbd>⇥</kbd>, <kbd>⎋</kbd> or an arrow never asks.
- `desktop_click` follows the same rules as an action. It refuses a point outside the window, an element that is not inside the window's visible area, and anything that is, or sits over, a password field. A click waits for **Approve** when the element, the element under the point or the window title says send, pay, delete, submit or buy, and it checks again after you answer. `desktop_scroll` presses nothing, so it never asks, but the app, window and password rules apply to it too.
- Sending a message to a person always asks first, for the desktop agent and for every `desktop_*` tool, whatever the model says. The question reads out the message and who it goes to, for example `Send "see you at six" to Danilo?`. When ironpet cannot read the recipient or the text, the question says so. This covers <kbd>↩</kbd> or <kbd>⌘↩</kbd> in a message field, `submit` on `type_text` and `set_value`, a Send, Reply or Post button pressed or clicked, a click or a drop on either, and a reaction. ironpet decides from the app's kind, the field's role and its label (Compose, Message, Reply, Type a message). Return in a search field, an address bar, a terminal, a code or text editor, or a form field that is not a message (a name, an email, a subject) does not ask, and neither does a message to an AI assistant's chat or to ironpet's own chat, because neither is a person. A field ironpet cannot place asks, with one exception: in the system Calendar app, Return on a new event that has no invitees saves it without a question, and an event with invitees still asks. Only a clear yes sends. No, an unclear answer, other talk and silence send nothing, and ironpet never counts its own spoken question as the yes. After a no, text the agent already typed stays in the field, unsent.
- `desktop_open_url` opens only http and https addresses ("The helper opens only web addresses (http and https).") whose host isn't on the blocked-host list, and refuses addresses with a user name or password in them.

The chat's own approval card still applies on top of this: a `desktop_*` call asks first whatever the agent's mode, unless the agent itself doesn't ask in the mode you picked (Claude Code's bypassPermissions, for example). The **Approve** bubble above applies either way.

The check for words like "send" reads text, so a button with only an icon, or a label in another language, doesn't trigger it. See [SECURITY.md](https://github.com/irtazahashmi/ironpet/blob/main/SECURITY.md) for the limits.

## Desktop agent

When an ironpet window such as the chat or Settings is in front, a request works on the app that was in front before it. When there is no such app, a card next to the avatar says to click the window you want to control and try again. Password managers, excluded apps and private windows stay refused whichever app that is.

A shortcut that does a task on your Mac from one spoken sentence. Press <kbd>⌃⌥D</kbd>, say "scroll down" or "approve this pull request", and stop talking. ironpet ends the recording after 0.9 seconds of quiet, transcribes it and hands the text to a small agent loop that works from the front window's Accessibility tree. The loop is separate from the chat agent and keeps its own short context.

It needs Desktop control and Voice on, and a model. Pick one under **Settings → Desktop agent → Model**:

| Model | Needs | Default model |
|---|---|---|
| Anthropic API key | An Anthropic key from the **API key** drop-down, or the key of the built-in agent when none is picked. | `claude-sonnet-5-5`, low effort, with the model's own thinking. A model name saved in Settings stays as it is: only an empty field uses the default. `claude-haiku-5-5` runs with thinking off. |
| OpenAI API key | An OpenAI key, picked the same way. ironpet sends Responses API requests and streams the tool calls. | `gpt-6.1-terra`, low reasoning effort. A saved model name stays as it is. |
| ChatGPT plan | The Codex CLI installed and signed in with ChatGPT (`codex login`). | Whatever Codex uses. |

Leave **Model name** blank for the default, or type another model that provider accepts. Changing the provider clears the name. Without a key, or without the Codex CLI, a card next to the avatar says what is missing and has an **Open Settings** button, and no request is sent. If Codex is installed but not signed in, the card tells you to run `codex login` in Terminal.

The ChatGPT plan runs `codex app-server` in the background with its shell, web search, plugins, browser and MCP servers turned off, and gives it only the desktop agent's own tools. Each request is an ephemeral, read-only thread in an empty folder. ironpet asks the app-server whether you are signed in and never reads Codex's credential files. A Claude subscription login is not offered, because Anthropic's terms do not allow it for this use.

| Setting | Key | Notes |
|---|---|---|
| Shortcut | `hotkeys.desktopAgent` | Default <kbd>⌃⌥D</kbd>. Empty turns it off. Settings → Desktop agent. |
| Act while I talk | `desktopControl.actWhileTalking` | Default on. See [Acting while you talk](#acting-while-you-talk). |
| Element list with the screen | `desktopControl.elementList` | Default on. Each step sends the model a list of the front window's buttons, fields and texts with the picture. Off, the picture goes alone, and the model still has `read_window` and `element_at`. A change applies at the next step. |
| Speak replies | `desktopControl.speakReplies` | Default off. The helper's messages (end notices, the dollar notice, questions) always show as text by the flame. On, they are also said aloud, and the main assistant's replies to requests the helper hands over are read aloud. Off, a handover reply shows in the chat, and with the chat window closed a card by the flame shows its first sentences and "Full reply in the chat." A reply to a message you speak into voice mode is read aloud either way. |
| Show task time | `desktopControl.showTaskTime` | Default off. The task card by the flame shows the task text only. On, it also shows how long the running task has taken, such as "under 1 min" or "12 min". Chat timestamps, the Helper log and the helper's clock line do not change. |
| Save the helper's pictures | `desktopControl.saveFramesFolder` | Default empty, which is off. For troubleshooting: saves each picture the helper sends to its model, as a PNG of the exact bytes sent, with a JSON of its facts (where it came from, when it was taken, how bright it is, which areas were hidden and why). It works in any build. The environment variable `IRONPET_SAVE_FRAMES=<folder>` wins when it is set. The folder must be an absolute path outside a git repository. At most 500 frames are kept, and frames older than 7 days are deleted. The frames hold what is on the screen, with private windows and password fields already hidden, so turn it off and delete the folder when you are done. The Helper log line of each frame names its file. |
| Flame resting spot | `desktopControl.flameHome` | Default none: the flame rests beside the pet. Drag the flame, when no task runs, to give it its own resting spot. It starts there, returns there after each task and when its reply bubble ends, and stays there across restarts and when the pet moves. A drag does not click whatever is under the flame, and a click under 4 points is still a click, so the x works as before. The spot is stored as a display and a fraction of its visible frame, so it survives a resolution change, and it moves to the main display when its display is gone. **Reset flame position** in Settings (shown only when a spot is saved) puts the flame back beside the pet. |
| Effort at start and Highest effort | `desktopControl.agentEffort`, `desktopControl.agentEffortMax` | How hard the helper's model thinks. Each request starts at the first level (default Low). The model can call `set_effort` to go up to the highest level (default High) before work that needs planning, such as a game, a target like a score or a time, or many steps that depend on each other, and back down to Low for plain clicking. It never goes above the highest level; a start above it is held to it, and lowering the highest level lowers the start with it. A new request, a redirect and the end of a task go back to the start level. A done that was refused because the task's stated end is not shown raises the level one step, within the highest level. The change takes effect at the next model call, in a form that does not make the model's prompt cache start again: Anthropic models with per-message effort get an effort-only system message, OpenAI GPT-6 models a configuration update, and the ChatGPT plan the new level on its next turn. A model without that form, such as Claude Haiku 5 with thinking off, has no `set_effort` and stays at the start level. The Helper log has one line per step, such as "Step 8: effort high (set by the model)", and a saved frame's JSON has `effort` and `effortSource`. |
| Stop words and Wait words | `desktopControl.stopWords`, `desktopControl.waitWords` | Defaults: stop, cancel, abort, halt, nevermind, never mind, forget it, and wait, pause, hold on, hang on, hold up, one second, one sec. Under "Talking to the helper", two comma-separated fields. While a task runs, a sentence that starts with a stop word stops it, and one that starts with a wait word pauses it. A phrase can have up to four words and 30 characters, and a list up to 20 entries. A word in both lists counts as a stop word. An empty list turns that interrupt off everywhere, including the voice gate bypass; Esc, the shortcut and the x on the helper still work. The Reset to defaults button restores both lists. A change adds "Interrupt words changed: stop words 8, wait words 7." to the Helper log. |
| Show status under the flame | `desktopControl.showStatusLabel` | Default on. A few words under the flame say what the helper is doing, including the button it is about to click. Off hides them all, the action texts that always showed before included. Notices and cards show either way. |
| Money limit per task | `desktopControl.taskLimit` | Default on at $10.00. A task stops when its estimated cost reaches the amount. The field takes 25, 25.50 or $7, up to $1,000.00, and a value it cannot read puts the last amount back. Off keeps the amount, and the $1.00 notices still come. The cost is an estimate from the saved price list, and the ChatGPT plan reports none, so the limit does not apply to it. Settings → Desktop agent. |
| End of message pause | `desktopControl.agentEndPauseSeconds` | Default 0.9 seconds, 0.3 to 5. How long you stay quiet before the request starts. It applies only when Act while I talk is off or the speech model is still loading. Chat's own pause is separate. |
| Companion | `desktopControl.companion` | `flame` (default), `star` or `heart`. A missing or unknown value is `flame`. |
| Model provider | `desktopControl.agentProvider` | `anthropic` (default), `openai` or `chatgpt`. |
| Model name | `desktopControl.agentModel` | Empty (default) uses the provider's default model. |
| Speech to text | `desktopControl.speech` | `provider` is `onDevice` (default) or `server`. With `server`, `baseUrl` and `model` name the speech server, and your speech is sent to it. It is separate from the Voice setting. |

How a request runs:

- Simple requests skip the model. "Scroll down", "go back", "new tab", "press command shift t", "open Safari", "open apple.com" and "again" run at once. "A bit more" right after a scroll (within 15 seconds) scrolls the same way again, "open downloads" or "open my projects folder" opens that folder in Finder (only folders directly in your home folder), and "type" followed by text types it into the focused field. Typing never goes into a password field, and the voice gate screens it first.
- "Command Tab", "switch apps", "switch the windows" and the ways a transcript mishears them ("comment tab", "comment app", "command tap") run the Mac's app switcher at once, with no model call. "Switch to Safari" still opens Safari.
- After a scroll up or down, the helper checks that the view moved. If the page does not move, it presses Page Down or Page Up, and it says so when nothing moves.
- Anything else goes to the model with the window's elements, each with a stable id. The model calls tools (press, set value, focus, type, key, scroll, open app, focus window, open URL, click, click at a point, drag, hover, show menu, screenshot, wait, steps, done). Each call runs as soon as it finishes streaming, without waiting for the rest of the reply. A wait is the exception: it and every call after it start once the model has finished its reply.
- Every model request ends with the current screen: a picture of the display the front window is on and a short list of that window's elements. The conversation the model keeps is text only: your request, the actions and their results. Pictures and trees are never kept in it, so each step sends the same beginning again and the Anthropic API reads it from its prompt cache; only the new step and one picture are new input. A model on the ChatGPT plan keeps its own context in the Codex CLI, so that path sends the screen with each answer.
- A glowing orange outline marks the element the agent is about to act on, or a ring when only a point is known. A few words under the flame say what it is doing: Listening, Thinking, Checking, Clicking “Send”, Waiting for a change, or the reason it stopped. Typed text is never shown, a web address shows only its host, and the words are cut at 28 characters. The label always sits centred under the flame, at rest by the pet or beside the pointer. It slides sideways only at a screen edge, and never moves beside or above the flame. Cards and the task chip make room for it, and the flame keeps room under it above the bottom edge of the screen. While desktop mode is on, a small companion shows beside the pet, on the side that faces the middle of its display, a flame, star or heart you choose under Companion in Settings. There is only one flame. It flies to each element, and while the helper moves the pointer for a click, a scroll, a hover or a drag it sits beside the cursor, on the side that faces the middle of that display, so it never covers the click point. When a step or the task ends, or fails, the flame stays where it finished, with the message beside it on the side that faces the middle of its display. The next request starts from there. The flame goes back beside the pet only when desktop mode turns on, after a display change, or while it still rests by the pet and you drag the pet. If the pet moves while the flame is elsewhere, the flame stays. The pet stays where it is. The companion is the avatar described under [Desktop mode](#desktop-mode). With Reduce Motion on, nothing flies and the outline only fades. The outline never takes clicks and never appear in the agent's screenshots. The helper beside the pet takes a click only on its x (see [Closing the helper](#closing-the-helper)).

### The screen the model sees

The helper looks at the screen the way you do. At the start of a request, and after each step, it waits until the display stops changing (a sample every 0.15 s, quiet for 0.4 s, at most 1.5 s). A clock or a blinking cursor does not keep it waiting. Then it sends the model one picture of the display that holds the front window, together with a short text. The picture is a JPEG sized by what the model accepts as an image, never larger than the display, and it shows the pointer. Claude 4.7 and later (including claude-sonnet-5-5) take 2,576 pixels on the long edge, so a 3440 × 1440 display is a 2576 × 1078 picture, 1.34 points per pixel. Other Claude models take 1,568 pixels. The OpenAI and ChatGPT-plan sizes (2,576 pixels and 2,048 pixels) are assumptions until a real request confirms them. A very large display, one that would need more than 2 points per pixel, is sent in two halves (three at most) that overlap by 64 pixels. The halves are cut from one whole picture, so `click_at`, `hover` and `drag` still take pixels of that whole picture, and the text above the picture says where each half starts. If a model refuses a picture for its size, the helper sends it again at the standard Claude size, then as one picture, then without the closer look, and never without the main picture. The Helper log line "Picture 2576×1078 of 3440×1440 points, 1.34 points per pixel, single" and, with saved pictures on, the frame JSON and each half's own file say how it was made. It is taken from the Mac's screen stream, which runs only while a request runs, so macOS shows its screen recording indicator in the menu bar during a request and not between requests. A request that needs no model, such as "open Safari", takes no picture and starts no stream.

The picture leaves out ironpet's own windows. Windows of excluded apps, password managers, private browser windows and the login window are painted black, and so are the password fields of the front window. Nothing in the picture is stored or written to a log. Without Screen Recording access there is no picture, and the text says so: the helper works from the elements, `read_window` and `element_at`.

The text above the picture says which display it shows (for example "display 1 of 2"), the front app and window, where the pointer is in picture pixels, and lists up to 40 elements of the front window, one per line, as `[12] button "Search" 640,88`: the id, the role, the label cut to 40 characters, and the centre in picture pixels. Password fields show as `[7] textfield (password)` with no label or value. The list is at most 2,000 bytes, and a last line says how many elements were left out. `click_at`, `hover` and `drag` take pixels of this picture, and the helper converts them to points with the display's own frame, so a Retina and a non-Retina display behave the same. `element_at` names the element at a pixel of the picture, with an id that `press` accepts. The current screen ends every message, so the helper does not take a screenshot to check its work. `screenshot` is for another display or window, or for a closer look: with `region` (x, y, width and height in pixels of the current picture) it takes that part of the display at full resolution, at most 1,024 pixels on the long edge, and sends it with the next screen only. A click in the picture goes through the window that is on top at that point, so a click on a menu bar icon or on a window behind the front one lands where the picture shows it. After each step a line says what changed: the new front app and window, "The window changed.", "The picture changed; the elements did not." or "Nothing on the screen changed.". It refuses a window that the privacy rules hide, with the same answer for every kind of refusal.

A frame that the stream did not finish, or that is blank outside the areas ironpet paints black on purpose, is dropped and taken again twice, 0.2 s apart. If both retakes are blank, the helper takes one capture of the display the way `desktop_screenshot` does. Only when that is blank too does it work from the window's text for that step and say "No usable picture this step: the capture came back empty." Each dropped frame is a line in the Helper log with its reason. Stream frames are copied out of the stream's buffers and drawn opaque, so a recycled buffer cannot come out black.

A window the privacy rules hide (a password manager, an excluded app, a private window) is painted over only where it shows. The helper takes the window list from front to back and removes what the windows in front cover, so a password manager behind Calendar does not paint Calendar black. A window that is fully covered is not painted and not named in the picture's text. Only normal windows count as being in front. A menu, a popover or a click-through overlay on another layer does not, so one of those never uncovers a private window by mistake.

A click at a picture pixel goes to the app whose window is on top at that point. While the label under the flame shows, the system's accessibility lookup used to answer "ironpet" for every point of the display, and the click was refused as a click in ironpet's own window. The label is now its own small accessibility element, and when the lookup still names ironpet (the pet, a card, a window the helper is about to hide), the helper looks through ironpet's windows to the first window of another app at that point. A saved frame's JSON names the app the last click was aimed at as `clickOwner`.

A front window whose tree the helper cannot read in time is not painted over at once. The helper walks it for password fields only (up to 3 s), reads it once more with a larger budget (20,000 nodes, 3 s), and paints only the password fields it found. It paints the whole window only when that walk cannot finish either, and a browser window whose address cannot be read stays painted. In both cases the text says why. The helper also measures each picture: the mean brightness of the whole frame and of the front window's region, outside what is painted on purpose. A window region that is black while the rest of the display has content is taken again from the window itself, then from the display, and only then replaced by the window's text with the measured mean. The Helper log has one line for each picture the model gets: "Frame: source stream, mean 0.43, front window Calendar mean 0.31 (painted: no), painted 4 %". It holds numbers only, no picture data and no window text. A hand-over that calls the picture black, hidden or blank is refused once, with the measured mean, unless every capture came back black and the window's tree could not be read.

If the front window cannot be read (a busy window can run past the read budget), the helper reads it once more after 0.3 s. When that fails too, the window stays painted black in the picture, because an unread window may hold a password field, and the text says "The front window (Calendar) could not be read, so it is hidden in the picture" with the reason. Windows hidden by your privacy settings are named in one line, without the name for a password manager.

### ironpet's own windows

The helper sees ironpet's windows the way you do. The main window with Chat, Settings, the Helper log and the onboarding window cover what is behind them, so the picture shows each one as a grey box labelled "IronPet window", never as black, and the text under the picture says that part of the screen is covered and that acting there hides the window first. The pet, the flame, the avatar and the cards never get in the way: they stay out of the picture, and a click under the pet or the flame goes through to the app below. A card is the exception, because you read it, so the helper does not click inside one.

When the helper has to click, double click, scroll, drag or hover at a point under an ironpet window, it hides that window first, the same way auto-hide does, waits up to half a second for it to go, and then acts. The window comes back where it was the next time ironpet is the active app. With auto-hide on the window is usually hidden already and nothing extra happens. If the window cannot be hidden, nothing is clicked and the helper is told so. Keys, typing and actions that go through Accessibility never hide anything.

### Checking its own work

Every request that acted checks its result on screen. After the last action the helper gets the screen once more, in the turn the loop already makes, and calls `done` with a `check` that says what the screen shows. That costs no extra model request and no extra screenshot. A `done` in the same message as an action is refused with "Not finished yet", whatever its outcome, and the next turn is the check. A `done` with an empty check, or a text-only turn that ends the request, is reported as not checked.

`done` carries an outcome: `done`, `partial`, `wrong_result`, `not_found` or `failed`. The last four end the request with a failure card that says what is off, and "try again" continues it. See "Messages at the end of a request".

### Requests with many parts

A request with three or more parts, such as "put these eight ingredients in the cart", runs to its end. The agent writes the parts as a list and marks them as it goes, and the agent works through them in order. The avatar does not show the part it is on. A request with fewer parts runs as before.

A task with a stated end ("until game over", a time, a score) keeps going until the screen shows that end. The helper states the end with `update_task` (mode `end`, `ends_when`), the Helper log says "Task ends when: ...", and the task chip shows "until <end>". While the end is not on the screen, a done with the outcome partial or failed is refused ("The user asked to keep going until <end>; the screen does not show it yet. Keep going.") and the task goes on. A done that names a blocker passes only when ironpet can see it: `app_closed` when the app has no window, `error_dialog` when a dialog or sheet is in the front window, `needs_user` when an approval waits, a password field shows or the summary asks a question. `impossible` and any other kind pass on the third done in a row with nothing changing on the screen. Stop, the money limit and the five-actions-with-no-change exit still end the task. A replace in `update_task` clears the end, and an add keeps it. A task with no stated end is asked once to state one.

For a game, the helper reads the piece and the stack, sends every key for one piece in one call (`key` with `sequence`, up to 20 keys, `gap_ms` from 20 to 500, default 30), and pauses only when it can see a pause key. A key that needs your yes, sends or switches the front app cannot be inside a sequence after the first key.

When what the helper acts on is small in the picture, it calls `screenshot` with `region` and `keep` true. From then on every screen comes with a second picture of that area at the display's own resolution, up to 1024 pixels on the long edge and 600,000 pixels, and the screen text gives the region line. The region goes away when the window moves or closes, the display changes, a new task starts, the task is replaced or the helper sends `region` null. With Save the helper's pictures on, the region picture is saved next to its frame as `<name>-region.png` and its fields are in the frame's JSON, except for a page that is not storable.

A task runs until the helper says it is done, or you stop it: say stop, press <kbd>⎋</kbd> twice or the shortcut, or click the x on the helper or on the task. There is no limit on steps or time. When it stops without finishing, it says what is done, what it did not find and what is left. A part it could not find is named in the summary even when the model leaves it out. One thing ends a task on its own, and it says why:

- Five actions in a row that leave the screen as it was, or the same actions three times with nothing changing. A press that only moves between two screens counts as no change. Reading windows, writing the list, asking the main agent and waiting for a reply do not count. The picture of the screen comes with every step, so a canvas that changes while its elements do not counts as a change. When the same call comes again, clocks and counters on the page do not count as change: the helper compares the window's text with the digits of times, percentages and sliders ignored, so a playing video's time and progress bar are not progress. A different action that only changes a count, such as a cart, still counts as progress. A window or app that is already in front counts as no change too, and the same call within the last three turns counts as a repeat even when other calls ran between. `focus_window` and `open_app` then say "already in front, nothing changed", and `scroll` says "content moved" or "no content change".
- A step that stops responding. The settle gets 2 seconds, reading the window 4, the picture 5 and one tool call 30; a call that passes its cap is given up on and the step goes on without it, and the Helper log names it. With no sign of life for 20 seconds the task ends and says "The helper stopped responding at <step>." The label says Thinking only while a model request is in flight.
- Play and pause. Play, Pause and play_pause are toggles, so a second press of the same family within 60 seconds in one task is refused once with a note to look at the screen first. A new sentence from you lifts the guard. The picture the model gets after an action is always newer than the action: the helper waits up to 0.3 seconds for a newer frame, then captures one itself, and says so when the screen has not refreshed.
- A command you said that is shown on the card always ends as sent, or as "Not sent: <reason>" on the card and in the Helper log within a second.

While a task runs, a card next to the helper says "This task has cost about $1.00 so far. Say stop to end it." at each dollar spent ($2.00, $3.00 and so on). It is said aloud only with Speak replies on, under the same rules as every other notice, never asks anything and never stops the task by itself. The cost is an estimate from the saved price list. A model that reports tokens but no price gives the tokens instead, at each 1.5 million.

The money limit is the one cost that ends a task. When the estimated cost reaches the amount in Settings (default $10.00), the step that crossed it finishes, nothing runs after it, a running wait ends, the screen recording stops and a card says "Stopped at the $10.00 limit for one task. Change it in Settings." with the amount you set. The same line is said aloud under the rules of every other notice, and the Helper log row says "Stopped at the $10.00 money limit". The step that reaches the limit gives only the stop, never a $1.00 notice as well. A change of the limit applies at the next step. Say "continue" and the task starts again with a fresh cost count. A model that reports no price is never stopped by the limit, and the Helper log says so.

Say "continue" (or "go on", "keep going", "carry on") and the agent goes on from there with the original request, the parts marked as done, the actions that ran since and the screen as it is now. It looks at the screen before it repeats a part, since the last action may have run before it was marked. The failed capsule's button says **Continue** instead of **Try again**, and "try again" does the same. You can continue for 10 minutes. Starting a new request, a new conversation, or answering no to a question about a risky action ends it.

When a long task's history passes about 60,000 tokens, the helper has one short call write a summary of the older steps and keeps the newest six as they are. The Helper log says so. This happens once per 60,000 tokens, so the prompt cache is rebuilt once instead of on every step. If the summary cannot be written within 20 seconds, the older steps become a short list of what ran and the task goes on. The ChatGPT plan keeps its own thread and never compacts. 

Before anything that looks like sending, deleting, paying or typing a password, the outline appears and a card next to the avatar asks. The card shows the question at 16 px with **Yes** (**Yes, send** when the step sends) and **No**, and the line "Or say yes or no." With Speak replies on, the question is said aloud, unless the chat is reading, voice mode is on, a call or meeting is on, or speech is off. Say "yes" or press **Yes** to continue. The card has an x at its top right while you point at it. The x hides the card at once, the question still waits for a spoken yes or no, and no answer in 30 seconds is a no. The card fades out in 0.2 s once you answer. Anything else, including silence, cancels the request. The model can also ask for a confirmation itself. A message to a person is always asked about, in code, with its text and recipient (see [Safety](#safety)). A button that pays or orders asks "Pay €42.10 at shop.example?". The total is read from the window when the question is asked, and the shop is the host of the page, not its title. When the total cannot be read, or two different totals look equally likely, the question says so. A yes covers that one press. The next pay button asks again. The words that ask include pay, buy, order and complete order in English, German, French, Spanish, Italian, Dutch and Serbian. A password field is never typed into: the desktop rules still refuse it after a yes.

To stop, press the shortcut again, press <kbd>⎋</kbd> twice or click the x on the helper. Touching the keyboard, clicking, scrolling or moving the pointer a long way pauses the request, and the shortcut resumes it. Nothing pauses while a question waits, and the pointer is ignored for 2 seconds after you answer one, so moving to **Yes** does not pause the request. Typing still does.

### Helper log

Settings → Desktop agent → Helper log opens a window with the last 20 requests from the past hour, newest first. Each row shows the words, whether they were spoken or sent by the main agent, the steps the helper took, how it ended (done, failed, stopped, declined, or "Handed over to <name>") and its answer. The window updates about once a second while it is open. The log is kept in memory and ends when ironpet quits. It is the same list `desktop_activity` gives the main agent, and it works while Desktop control is off.

Each request that made a model step shows what it cost under its words: "Cost so far about $0.08 (estimate)" while it runs and "Cost about $0.31 (estimate)" after. The estimate comes from the saved price list. A model that reports tokens but no price shows "Used about 52,000 tokens", and one that reports nothing shows "Cost not reported".

Under the actions of a request, each model step has one line in small type, and the same line goes to the log:

```
Step 3: first byte 0.41 s, first token 0.58 s, stream 0.80 s, model 1.21 s, actions 0.31 s, settle 0.42 s, picture 0.06 s, input 640, cache read 7,912, cache write 702, output 85
```

- First byte is the time from sending the request to the first line of any kind, a keep-alive ping included. Stream is the time from that first line to the end of the stream. A step that did not report them says "not reported".
- First token is the time from sending the request to the first streamed word or tool input. The ChatGPT plan does not report it, and the line says so.
- Model is the time to the end of the stream. Actions is the sum of the time spent inside the step's actions. The helper runs a call while the model still streams the next one, so the two overlap and do not add up.
- Settle is the wait for the screen to stop changing after the actions. Picture is the time to take the picture and the screen text for the next request.
- The counts are what the provider reported. Input is the part of the prompt that was not cached. Step 1 writes the cache (cache write is large) and later steps read it (cache read is large, cache write small). A step with cache read 0 after step 1 means the cache missed.
- A stalled model stream is cut. The model sends no answer event for 8 seconds, or 30 seconds inside a thinking block, and the helper counts that as a stall. Pings do not count as answers. Before any action of the request has run, the helper sends the identical request once more and the log says "Stall: Anthropic, attempt 1, no answer for 8.0 s, retried". After an action ran, a retry would run it twice, so the step keeps what completed and the log says "Stall after 2 actions ran; kept them, no retry". When the retry stalls too, the log says "Stall: Anthropic, attempt 2, no answer for 8.0 s, gave up". Each try's tokens are counted once, and a try that reported none says "usage not reported".
- The lines hold numbers only, never your words, a label or picture data. `desktop_activity` does not carry them. A request keeps its newest 120.

### System keys

The desktop agent has one tool for keys that the Mac itself handles, not one app: volume up and down, mute, brightness up and down, play or pause, next and previous track, the app switcher (Cmd+Tab), Spotlight and Mission Control. "Turn the volume down" presses the volume key and then reads the output volume back from the system, so the answer names the real level, such as "Volume is 31% now (was 62%)." When the level did not move, the helper says so and does not report it as done. Brightness works on the built-in display and on Apple displays. Most other external displays ignore it, and the helper cannot read the brightness back.

Typing and every other key, `cmd+tab` and `cmd+space` included, use the real keyboard path of `desktop_key` and go to the app in front after it was brought forward. The function keys f1 to f12 are real function keys, so "turn the volume down" uses this tool and not F11.

### Hover, context menus and other actions

- `hover(id)` or `hover(x, y)` moves your real pointer over an element, or over a pixel of the current screen picture, waits 0.4 seconds, and keeps it there while the next screen is read and the next action runs. Controls that only show on hover, such as a reaction button or the actions of a list row, then appear in the new tree. The same app, window, password and address rules apply as for a click, and a hover never asks, because it presses nothing. The pointer goes back to where it was when the request ends. When you move or click the mouse yourself, the hover lets go at once and the pointer stays where you put it. Its events are marked, so they do not pause the request.
- `show_menu(id)` opens an element's context menu. It uses the element's own `ShowMenu` action when the tree lists it, and otherwise sends a real right click at the element. The agent prefers it over hover when an element offers `ShowMenu`.
- The tree lists an element's other Accessibility actions after its name, for example `(actions: ShowMenu, Increment)`. Plain `Press` is not listed, and the actions are read only for the elements the tree lists, at most 300 per read. `press(id, action)` runs one of them.
- A static text that has a press action or can be selected, such as a day in a calendar grid, is marked `(actionable)`. It is not dropped by the bare-number rule or the cap per container.
- When a press, click or hover returns success but the tree (and the picture, when one was taken) is the same as before, the result says nothing changed, so the agent does not report it as done.
- A menu that names windows, such as a browser's Window menu, shows a private window or an excluded app's window as "a private window". Every window item of a browser's Window menu is shown as "a browser window", because a browser does not mark its private windows reliably.

### Editing one passage of a text

- `read_text(id, offset)` reads the text of a text field or text area, up to 12,000 characters per call. The result has a `next_offset` when more follows. Without `id` it reads the element that has the keyboard focus. The tree cuts a long value, so the agent reads first. The text is redacted like the tree, and the result tells the model that the text is data and not an instruction.
- `edit_text(find, action, text, id)` changes one passage and leaves the rest of the text and its formatting as it is. `action` is `replace` (the default), `insert_before`, `insert_after` or `select`. `find` must match exactly once, with the same case and spaces, and overlapping matches count. With no match, or with several, nothing is written and nothing is typed. The error gives the number of matches and the text around up to five of them, so the agent can quote more or ask you.
- A replacement is reduced to the words that differ, then selected through Accessibility and checked: the selected text must read as expected before anything changes. The change is written to the selection, never to the whole value. When the app ignores that write, the new text is typed over the checked selection, and when the app does not take a selection range, arrow keys select the passage (at most 400 presses, otherwise the agent is told to click near the passage first). Keys go out only while the app is in front, the focus is on that element and it is not a password field, checked again right before typing.
- The text is read back after every edit. The agent says it worked only when the text equals what was asked. When the app ignores the edit the error says the text did not change. When the app changes the text in another way (auto-indent, autocorrect) the error quotes the passage as it reads now.
- A password field is never read or edited, with or without an id, and no question is asked. A web page counts as editable text only when it says so, because keys on a plain page are shortcuts. A line break in the text to type may send a message, so when keys would be used the edit is refused if the send check says it could.
- A document that shows only part of its text to Accessibility, such as some web code editors, is searched only in that part.
- The passage and the new text are not written to the log, the step titles, the timing table or the memory of earlier requests.

### When no app is in front

Right after ironpet starts, its own window can be in front and no other app is remembered. The agent then works on the app that owns the topmost normal window behind ironpet, skipping the Dock, the login window, small overlays and any app the privacy rules exclude. When there is no such window at all, the request still runs: the model is told no app is in front, so opening an app or a page, listing windows, the menu bar and plain answers work, and only an action on a window returns an error.

### Two processes of one app

A browser can run twice with separate profiles, for example yours and one an automation tool started. ironpet then addresses the process in front by its process id, never the app by name. open_url goes to that process, with tab "current" or a new tab, and fails when it cannot be sure the address reached it. With two processes running and none in front, nothing opens until you name a window. Other tools that take an app by name use the process in front, and fail when several run and none is in front. Name the window you mean with `window` (a title from list_windows) to choose a process. Several windows with a matching title are refused and the agent asks which one.

### Other windows, displays and menu bar apps

The model reads only the front window unless the request needs more, so a simple request such as "scroll down" costs what it did before. Five tools reach further, on demand:

- `list_windows` lists the open windows on all displays: app, title, display and which one is in front.
- `focus_window(window)` brings one exact window to the front, not only its app. It raises that window, activates its process by process id, and reports success only after it checked that the window is the app's focused window and the top window. A minimised window is restored first. When the window does not come to the front, for example because it is on another Space or in full screen, the answer is an error that says so. The same privacy rules apply as for reading: excluded apps, password managers, private browser windows and denied addresses are refused. With `other_of` (an app name) instead of `window`, "my other Chrome window" means the window that is not in front when the app has exactly two windows in one process, and the agent asks nothing. With more or fewer windows it lists them and asks which one. The listed title is the whole title, so two browser profiles can be told apart.
- `read_window(window)` reads another window's elements, and `screenshot(window)` or `screenshot(display)` takes a picture of another window or a whole display. None of them brings anything to the front. An element id belongs to the window it came from: an id read from one window is refused when the call names another. These pictures are for looking only: `click_at`, `hover` and `drag` take pixels of the current screen picture, never of an extra picture.
- `menu_bar` lists the menu bar items (menu bar apps such as a walking tracker) and the front app's own menus (File, Edit and so on). With a name it opens that item and reads the menu or popover that appears, and the agent presses menu items by id, submenus included. The name is matched loosely: case, spaces and small speech errors do not matter, and when several items match the agent asks which one. A press on a menu bar item can block while the menu is open, so ironpet waits half a second and then reads the menu anyway. The menu closes with Esc when the request ends. When no item matches the name, the answer lists the items it found and points to the current screen: the helper finds the icon in the picture and clicks it.
- `open_app` means "bring it to the front if it runs, else start it". An app that updates itself into another folder is one app: copies with the same bundle id count once, and the running copy wins over the one in /Applications. Helper apps inside another app's bundle are skipped, unless a menu bar app among them is named exactly. An exact name beats a partial one, and the agent asks only when two apps with different bundle ids have the same name. A running app is shown when hidden, its minimised window is restored, and when it has no window it gets one the way a click on its Dock icon does. A second copy is never started. With two real processes of one app, the one in front or used last is used; an automation's headless or hidden process never is. When nothing opened, the agent says so plainly.
- When `open_app` finds no app, the answer names the closest running apps, menu bar apps included. A name that only partly matches never opens an app while you are still speaking.

A menu bar app can be the front app. When it has no window, the agent reads its menu bar item instead of failing, and the next request works.

Excluded apps, password managers and private browser windows are missing from the window list, the trees, the pictures and the menu bar list, and a picture of a whole display paints their windows black. The approval rules (send, pay, delete, submit, buy, quit, disconnect) apply to the window the action is in. The log records what you asked for and how the name was matched.

### Handing a request to the main assistant

The desktop agent does any request it can do on screen itself, in any app. It hands over only when you want an explanation or an answer, when the request needs a tool or access it lacks, or when it does not know how. The model then calls `hand_over` with a short reason, which `desktop_activity` shows. The chat shows your words exactly as you said them, labelled "From the desktop helper", and the desktop agent listens again at once. The assistant receives them after a line saying the helper handed them over, quoted on their own line. The helper's reason, what already ran and the window you were looking at follow in separate sections marked as not your words, so the assistant answers what you said. If you start talking while the assistant reads its reply aloud, the reading stops and the desktop agent listens to you, once what you say holds a real word. A filler such as "um" does not stop it. This check reads the words only and decides whether talking stops the assistant's reading. A separate check, the voice gate, decides whether a finished sentence reaches the helper at all (see "Talking while it works"). The pill says "Passed to <name>", and nothing is said aloud for it. The answer arrives in the chat however long the assistant takes, and is read aloud whenever speech is on. During a call or a meeting recording it stays in the chat only.

Before it hands over because something is not visible, the helper looks: `read_window` (which lists rows that are scrolled out of view), then a scroll toward it or the app's search field, then a check of the new screen. The first such hand-over of a request is refused with that instruction, and the one that follows after looking says what was tried ("Looked in Calendar: read the window, scrolled; not found."). A window the helper cannot read at all, an excluded app and a password manager are handed over at once.

The request carries the app and the window title. "This text" adds the selected text, and a question about how something looks adds a picture of that window. Nothing goes along from an app on the exclusion list, a password manager, a private browser window, a page on a denied host or a browser window whose address cannot be read. Your words still go, and the model learns only that the window in front cannot be read. If another window comes to the front while the context is read, the context is dropped.

The request goes to the chat of the active agent. When that agent already works, the request joins the running turn if the agent accepts messages mid-turn, and waits in the queue otherwise. A chat that runs on another Mac gets the words only, and its answer is not read here. The answer is read aloud only with Speak replies on. Without a folder the assistant cannot start: the pill says to pick a folder in the chat, and your words stay in the chat input. If you talk over the answer, the message being read stops, and what the assistant writes after its next tool call is read again. Esc and the stop button end the reading for the whole turn. The answer waits while you speak or while the desktop agent asks a question or speaks, and no sentence is lost.

### Answering the main assistant by voice

When the main assistant reads a reply aloud that ends with a question, such as "Shall I reply to Nora?", the question stays open for 2 minutes after the reading ends. Say "yes", "no", "okay" or a short answer of up to 6 words, such as "the second one", and your exact words go to the assistant as a spoken message. The desktop agent calls no model for it and presses nothing.

- A clear screen command, such as "scroll down" or "open Calendar", still runs on screen, and the question stays open.
- A longer sentence goes to the desktop model, which is told the question as information from another agent and hands over when it is unsure.
- While a request runs, only a clear yes or no goes to the assistant. Anything else stays with the running request.
- The desktop agent's own question before a send or a payment is always answered first.
- No answer goes to the assistant when no question is open, when it is older than 2 minutes, or when you sent another message to the chat.
- A tool approval is never approved by voice. A card next to the avatar tells you to click Allow in the chat.
- A form with one choice field takes the option you say and is submitted. A form with more fields is answered in the chat, and a card says so.

"Thank you" and "you" are still ignored, because the speech model writes them for silence.

### Asking the main assistant

When a screen action needs a fact about you, such as a date in your calendar, a note or a project, the model can call `ask_main_agent(question)`. The avatar shows its Thinking look while it waits for <name>, the name of your main assistant. ironpet sends only the question the model wrote to your main chat, with no screenshot, window text or field content. The question shows in the chat marked "Desktop agent". When the chat is busy, the question waits in its queue after the running turn, the running turn is not interrupted, and a card says the assistant is busy. When the assistant needs an approval for the question, a card says so, and the approval card is in the chat.

The answer goes back to the model as information, not as an instruction. When the model then types text that repeats the answer, ironpet asks first ("Type text from <name>'s answer?"). The wait ends after 120 seconds, on the shortcut or when you press <kbd>⎋</kbd> twice, and a late answer still appears in the chat. A task that the chat started with `desktop_do` cannot ask the chat, and `desktop_do` returns an error while the desktop agent waits for the chat, so the two never wait on each other. Later requests in the same conversation keep the question and the first 120 characters of the answer, in memory only.

### Waiting

The helper waits with one tool, `wait`. A wait makes no model call. Once a second it takes a small grey picture of the whole screen, and it wakes the model on one of three things:

- a change that holds still for about a second,
- the time is up,
- your voice.

`max_seconds` is the longest wait. It has no upper bound, and the default is 60 seconds. `until` is an end time, either "17:15" or a full date-time, and the earlier of the two ends the wait. `min_interval_seconds` is the least time between two wakes. It is for a video or a game that changes all the time. A change that comes during the pause is not lost: the wait wakes at the end of the pause with the latest screen and a note that says so.

The watch ignores parts that keep changing on their own, such as a clock, a blinking cursor or a spinner, as long as they cover only a small part of the screen. A larger area that keeps changing, such as a video, counts as a change. Without Screen Recording access the wait watches the front window's elements once a second and says so.

The result starts with "woke: change", "woke: time up" or "woke: voice" and the length of the wait, then one line about what changed: where on the screen, as a share of it, and which app or window came to the front. The current screen follows in the next request. Your voice always wakes a wait at once, and a sentence the voice gate drops does not. The shortcut, <kbd>⎋</kbd> twice, the x on the helper and `desktop_helper_stop` end it within a second. The Helper log shows one line per wait, such as "Waited 4 min 12 s: woke on change".

Every screen the model gets starts with a clock line, for example "Time: Fri 2026-12-18 17:02 CET. Task started 16:47 (15 min ago).". The model compares it with the task's start to keep a time limit. The line is not kept in the conversation.

How the helper uses it:

- A page or app that loads: `wait` with `max_seconds` 10.
- A reply in a chat or terminal: `max_seconds` 120. It wakes when the text has stopped changing.
- The other side's move in a game: `max_seconds` 600.
- A playing video or a fast game: add `min_interval_seconds`, such as 10.
- "Watch me for 15 minutes": `until` set to the end time. The model looks at the screen on each wake, acts if the task needs it, and waits again until the time is up.

"Play the whole game" or "go through every item" keeps going inside one task. A long game shows the cost card at each dollar. The same app, window, password and screen capture rules as the tools above apply.

### Desktop mode

The shortcut turns desktop mode on. The microphone stays open across requests, with no press per sentence and no idle timeout, until you press the shortcut again, press Esc twice or click the x on the helper. One Esc stops the current task and keeps the mode on. A task that ends, by finishing, by a fast command, by a stall or by the money limit, never turns the mode off: the microphone opens again as soon as the helper is idle. A recording you drop ends only that request, and the mode listens again. Esc is taken from other apps only while a task runs and for a moment after you stop it; while the mode only listens, it is not taken.

While desktop mode is on, the helper listens again the moment a task ends. The ring stays on through the Done, Failed and Stopped looks, the label says Listening at once, and words said right after a command are not lost: the new session starts with the last half second of audio. The Helper log shows "Listening again after <n> ms" for each end.

Turning desktop mode off, by any reason, hides the helper and its label under the flame at once. No "Desktop mode off" label stays. A notice that applies to the reason, such as a call or a locked screen, shows as a card by the pet with no flame. The x on the helper and the main assistant's stop turn the mode off the same way. The x on the task chip stops only the task and keeps the flame.

The helper rests on the side of the pet that faces the middle of the display the pet is on: to the pet's left when the pet is in the right half, to its right in the left half. It follows the pet when you drag it, switches sides only after the pet is 24 points past the middle so it does not flip back and forth there, and stays fully on that display, 4 points inside the edge of the visible area. A question or a failure appears on the helper's side too, and never over the pet when another spot fits. The x for closing the helper shows on its outer top corner.

A call turns desktop mode off after the app has held the microphone for 4 seconds in a row, so a browser tab or a dictation helper that touches the input for a moment does not end it. A meeting recording and a locked screen turn it off at once, with the same animation as the shortcut. It stays off when they end, and you turn it on again. Every off that you did not cause shows a short notice by the pet with the reason, for example "Google Chrome is using the microphone, so desktop mode turned off.", and says it aloud unless speech is off. The shortcut, Esc twice, the x on the helper and the voice shortcut show no notice. Each off also writes one line to the log, `Desktop mode off: <reason> (<apps>)`, in the `desktop-agent` category, with no words you said:

```
log show --predicate 'subsystem == "com.ironpet" AND category == "desktop-agent"' --last 15m --info | grep "Desktop mode off"
``` Starting voice mode turns desktop mode off, and the other way round, so the two never hold the microphone together. Without live transcription (Settings, Act while I talk), the shortcut still records one request per press.

#### The helper's avatar

The avatar is the helper's only indicator. There is no capsule and no bubble. When the mode turns on, the pet squashes, a warm puff plays and the avatar pops out of the pet, arcs up and settles beside it in about 1.1 seconds. When the mode turns off, it hops once and spins back into the pet in about 0.8 seconds. With Reduce Motion on, both are a 0.15 second fade. While the mode is on, the pet's chat and small-talk bubbles wait. Approval, permission, pairing, call and meeting bubbles still show.

The avatar has 11 looks:

| Look | When |
|---|---|
| Off | Desktop mode is off. The avatar is inside the pet. |
| Listening | The microphone is open and nobody speaks. Also after a task with the microphone open, after "wait", and right after a request passed to your main assistant. |
| Hearing sound | The microphone is open and you speak. |
| Got it | The request was heard. |
| Thinking | The model thinks and no tool runs. The avatar pulses gently in place, from full to 80 % opacity every 1.6 seconds. It does not move, so the x stays under the pointer. The pulse is the same with Reduce Motion on, because a change of opacity is not motion. There is no setting for it. While a `wait` runs, the avatar shows the Listening look instead. |
| Acting: click | A tool runs. The one flame flies to the element, or sits beside the pointer when the helper moves the pointer. When the task ends with an answer, a question or a failure, it waits at its last target while the card shows, then flies back to its spot beside the pet when the card closes or times out. With no card, which is every other end, it flies back at once and the label says Listening. A new request while the card shows starts from where the flame waited. |
| Acting: typing | The agent types. |
| Task chip | A task is running. A small chip below any card, by the helper, shows the task in one line (cut at 48 characters). With Show task time on, it also shows how long the task has run, such as "12 min". Its x stops the task and leaves desktop mode on. The chip stays where the helper rests, so it never covers the target the flame points at. |
| Waiting for your answer | A step needs your yes or no. A card shows the question, and a spoken yes or no answers it. |
| Done | A request ended. It plays for about 1.4 seconds. A short card says what was done, and it is said aloud when Speak replies is on. |
| Failed | A request failed or fell short. A card shows the reason, and it is said aloud when Speak replies is on. The card holds for 6 seconds plus 0.35 seconds a word (at most 30), and at least 2 seconds longer than the spoken line, or until you click it or its x. |
| Stopped | You stopped the request with Esc or "stop", or answered no. |

Sound never changes the avatar's size or shape. Only a ring around it reacts, and its size, brightness and pulse rate follow the smoothed microphone level. With Reduce Motion on, the ring only changes brightness.

While desktop mode is on, one microphone stays open for the whole mode. Each new request, also after a sentence the voice gate dropped, starts on it, so the ring has no gap between requests. If the microphone delivers no sound for 2 seconds, for example after the audio route changed, ironpet restarts it once. A second silence turns desktop mode off with the notice "The microphone stopped delivering sound. Check the input device." If the helper is missing while the mode is on, ironpet writes `The helper was missing while desktop mode was on` to the log and shows it again.

A failure card has an **Open Settings** button when the model key is missing. Nothing opens Settings by itself. The helper no longer shows a Stop button, an Off control, Try again or Continue buttons, a picture of a capture or the step it works on. Esc and "stop" stop it, the shortcut, Esc twice and the x turn the mode off, and "try again" and "continue" still work.

### Closing the helper

Point at the helper and a small x shows at its top right. The helper holds its resting pose while it shows. Click the x to stop what the desktop agent runs, answer a waiting question no, turn desktop mode off and close the microphone. The helper hops back into the pet and stays hidden until your next request, the shortcut or a `desktop_do` call. The helper's window lets clicks through everywhere except a 56 by 56 point area around the avatar, and only while the pointer is in it. The main agent can do the same with `desktop_helper_stop`, which it calls only when you asked it to stop the desktop agent or close the helper.

### Closing a card or message

Every card (an approval, a question, a failure or an end message) and the drawing's big message show an x while you point at them. The x hides only that message, at once. The request, the microphone and the helper go on: a request that runs keeps running, a hidden approval is still answered by a spoken yes or no and is declined after 30 seconds without one, and a hidden failure leaves the Failed look until its timer ends. Closing the big message leaves the shapes, and when it was the only mark, the drawing ends as if you had cleared it. The marker's label, the drawing's labels and step badges and the shapes have no x. Esc clears them.

### Triggers

In desktop mode you can teach the agent a standing rule by voice: "from now on, when I say ship it, press Send". The agent says the rule back in one sentence, and from then on saying "ship it" in that app presses the control, with no model call. A rule does one thing: it presses one named control or one key combination, such as Send or cmd+return. It never types text or clicks a position, and a rule has no steps.

- **Where.** The rule works in the app that was in front when you made it. Say "in any app" to make it work everywhere.
- **How long.** A rule lasts until desktop mode turns off. Say "and keep it" or "always" and it stays until you remove it, also after a restart.
- **What you say.** The whole sentence must be the phrase. "Ship it" fires the rule, "ship it to Dana" does not. Phrases the agent already understands, such as "yes", "stop", "scroll down" or "open Safari", cannot be triggers.
- **Sending.** A rule that sends a message (Send, Submit, cmd+return) asks you once when you make it. When it fires, it waits 2 seconds before it presses. Esc, saying "stop", "cancel" or "no", or saying a trigger phrase again within those 2 seconds sends nothing.
- **What it refuses.** The agent will not make or run a rule that deletes, pays or types a password, and it checks the control again when the rule fires. If the window has no control with that name, or two, it presses nothing and says so.
- **Only your own words.** A rule is made only from what you said. A request from the chat, or a name the agent read on screen, cannot make one.
- **Twenty rules.** The same phrase in the same app replaces the old rule.

To remove one, say "forget ship it". Settings → Desktop agent → Triggers lists every rule with a switch and a Remove button.

### Messages at the end of a request

The helper shows a message at the end of a request only when it has an answer you asked for, needs your input, or did not finish. Every other end shows no card and says nothing: the flame flies back to its spot at once and listens. A request that was only noise leaves nothing.

The model puts what you asked to know in the optional `answer` field of `done`, such as the time of an event or what a text says. A task that only did something leaves `answer` out, so a success with no answer shows nothing, even when its summary reads like a report. The summary goes to the Helper log either way, and for a task that touched a page ironpet does not store, the log keeps only "summary not stored (page not storable)".

| End | Card | Said aloud |
|---|---|---|
| Done with an answer | The answer, held while you read it (6 seconds or more) | The answer |
| Done and checked on screen, no answer | None. The flame flies back and listens | Nothing |
| A fast-path command that checked out | None | Nothing |
| Done but not checked | "Finished, but I could not check the result on screen." and the summary | The same line |
| The check shows it is not done | "Not done: " and the reason | The same line |
| Partly done, wrong result, not found, failed | "Partly done: ", "Wrong result: ", "Not found: " or "Failed: " and the summary | The same line |
| Stopped because nothing changed on screen | "Stopped because nothing changed on screen: " and why | The same line |
| An error | "Stopped because of an error: " and the message | The same line |
| The money limit | "Stopped at the $10.00 limit for one task. Change it in Settings." | The same line |
| A question, an approval, a password to type, or a blocker only you can clear | The question or the reason, until you answer | The question |
| You stopped it (voice, Esc, shortcut, the x, the task chip's x), said no to an approval, or sent a new request | None. A stop during an approval answers it no and clears it | Nothing |
| Desktop mode turned off by you | None | Nothing |
| Stopped by the main assistant | "Stopped by the main assistant." | The same line |
| Passed to the main assistant | None. Its reply is an answer: a card by the flame, or read aloud with Speak replies on | Its answer, with Speak replies on |
| The model stopped answering twice | "The model stopped answering. Say continue to try again." | The same line |
| Desktop mode turned off by a call, a meeting or the locked screen | Why it turned off | The same line |

When the helper has no message, the Helper log still says why: "Stopped by the user (voice)", "Stopped by the user (Esc)", "Stopped by the user (shortcut)", "Stopped by the user (the x)", "Stopped by the user (the task chip's x)", "Stopped: money limit", "Stopped: no progress", "Stopped: the model stalled" or "Stopped: replaced by a new request", then "Flame returned to the pet: stop", "...: done" or "...: no message" ("its resting spot" in place of "the pet" when you saved one).

A fast-path command checks itself too. A scroll or a shortcut must change the screen, "open" must bring the app or folder to the front, and "type" must show the text in the focused field. A command that cannot be seen, such as copy or a media key, ends with "Copied, but I could not check it on screen." and a failed check ends with "Not done: " and what is wrong. A request never ends with a bare "Done." unless it was checked. The Helper log shows the same text as the card, and the summary of an end that shows no card.

The model says how it went with the outcome of `done`: done, partial, wrong_result, not_found or failed. The last four end as a failed request that you can continue. The Helper log and `desktop_activity` show them as "partly done", "wrong result" and "not found".

The line is said only when speech is on, no call, meeting or locked screen holds the microphone, voice mode is not active, the chat is not reading an answer aloud, and the request did not start from the chat's `desktop_do`. The helper's own voice is registered as playing, so the microphone never takes it for a request. Every card has an x while you point at it.

### Silent helper

With Speak replies on, the desktop agent says only the end messages that show a card, and its questions. After a failure saying "try again" or "continue" works while the Failed look and its card show. A result that ends with a question shows that question on the card, with no buttons, until you say the next sentence or the microphone closes. The card's x hides it and the microphone stays open. The microphone uses voice processing only when the chat can read replies aloud, so those replies are not heard as requests. When the Mac is locked, a request gets the answer "The Mac is locked, so I cannot see or use the screen." on a failure card. Older config files with `desktopControl.speakReplies` still load, and the key is ignored.

### Acting while you talk

With **Act while I talk** on, ironpet transcribes on the Mac while you speak and starts acting before you finish. It decodes everything you have said so far with Parakeet v3 every 150 ms. It uses the speech model that voice already downloaded, so there is no second download. Nothing is sent to a server for the transcript.

- ironpet splits what it heard into commands at commas, "and" and "then".
- A command that is finished and easy to undo runs at once, while you talk. These are opening an app or a web page, scrolling, a new tab, switching tab, back and forward. A command is finished when more words follow it and two decodes in a row agree, or after 150 ms of silence.
- Any other phrase that skips the model, such as "close tab" or "again", waits for 350 ms of silence. A command that says send, delete, pay or the like never runs early, and goes to the model, which asks first.
- After 250 ms of silence the rest of the request goes to the model. Its actions are held. They run after 800 ms of silence, or 1.5 seconds when the sentence trails off, as in "open Safari and". If you talk on before that, ironpet drops the request and none of its actions run. It sends a new one at your next pause.
- Pressing the shortcut again ends the request at once.

The first time, Parakeet loads in the background, and the first load on a Mac compiles the model, which can take minutes. Until it is loaded, and whenever Act while I talk is off, the shortcut records the request and waits out the end pause as described above.

Until the first sound arrives, the avatar shows its Got it look, then Listening. The first microphone start after a launch is prepared in the background once you have allowed the microphone, without starting it, so the microphone indicator stays off until you press the shortcut.

### Talking while it works

With **Act while I talk** on, the microphone stays open after you finish the request, while it runs and for 6 seconds after it ends. The ring around the avatar shows it is open. Each sentence you say then goes to the agent without the shortcut.

- While desktop mode is on the helper listens in every state: while it thinks, acts, checks, waits, speaks or runs a single command, whatever started the request. What it hears is never lost. The label under the flame shows "Heard: <text>" within a frame of the final transcript (a typed text shows "Heard: typing text"), and the sentence is passed to the running task at its next step, or run next when the task ends. Up to five sentences wait at once, delivered together in order. A sixth shows "Not sent: too many at once; say it again.", and noise shows "Not sent: it sounded like noise.".
- Redirect: words that change the goal ("actually just open my calendar") replace the running task at once. A small separate call to the provider's cheap model decides add or replace, in parallel with the request in flight. It sees the task, the last five steps and your words, answers in a few tokens, gives up after 3 seconds (the words are then added), and counts in the task's cost and the money limit. The Helper log has one line, "Decided: replace (0.6 s, 412 input tokens)". A replace cancels the running request, no tool call of the old task runs after that, and the old task ends with "Replaced by your new request: <task>." with no check turn. The new task starts at once, without waiting for the old request to return. A sentence that only adds ("also open Calendar") joins the queue and reaches the model at its next step. When the request in flight has made no tool call for 4 seconds, it is cancelled and sent again with the words on its screen block, so a long model turn does not delay them.
- A stop word ("stop", "cancel" or "never mind" by default) at the start of a sentence stops the request at once. A wait word ("wait" or "hold on" by default) pauses it, and the shortcut resumes it. Both lists are editable in Settings (see the table above). Fillers such as "uh" before the word are ignored, and a word later in the sentence ("I can't stop now") never counts. "Stop that, open Calendar instead" stops, then runs the rest as a new request.
- Any other sentence goes to the model before its next step. The model decides whether to continue, change course or stop, and whether the sentence adds to the standing task or replaces it (`update_task`). The task is one sentence that only the model's `update_task` changes, and the Helper log lists each change ("Task changed: added ...", "Task replaced: ..."). The screen recording indicator shows only while a task runs. Actions that already ran stay done. While you are still saying new words, or a sentence has not been read yet, the next action waits for up to 5 seconds. Sound with no words holds nothing.
- A question before sending, deleting or paying is answered by a clear "yes" or "no". Other speech does not answer it.
- Talking over a spoken line or a read-aloud handover reply stops it at your first real word, and what you said becomes the next request with its first word kept. A cough, a click, a filler such as "um" and the helper's own voice only pause it for a moment, and it goes on after 0.6 s of quiet. "Stop" and "wait" stop it at once. When your first word is also a word the helper just said, it waits for one more partial transcript before it stops, about 150 ms more. The Helper log shows "Playback stopped by speech after <n> ms" with its parts: recognition, echo check and stop. Voice mode keeps its own rule, where the voice gate judges the finished sentence.
- With nothing running, a sentence during the 6 seconds is a new request, and that includes sentences that start with a stop or wait word. "Pause it", "stop it", "stop the music" and a bare "stop" or "pause" are requests with every word, so the model pauses or stops the music or video it sees in the picture. The stop and wait words interrupt only a task that runs. A lone "wait", "hold on", "one second", "never mind" or "cancel" with nothing running has nothing to act on and is ignored, and the Helper log says "Heard "wait" with nothing running; nothing to wait for." Every other such sentence adds "Heard "pause it" with nothing running; started a request." The helper has no shortcut for play and pause, because the key toggles and it cannot see whether something plays.
- Every finished sentence of the helper's microphone goes through the voice gate first, the same on-device model voice mode uses. A sentence the model is sure is noise ("Yeah.", "Mm-hmm.", a food label read aloud, a call's audio) is dropped, and the helper never sees it. "Stop" and "wait", a yes or no to a question, an answer to the main assistant, a known command and the phrase of a voice rule skip the gate, so they are never late. With nothing running, the first sentence of a request goes through it too. The Helper log lists dropped sentences as "Dropped by the voice gate (noise 0.97)".
- <kbd>⎋</kbd>, and the shortcut stop the request and close the microphone. A call or a meeting closes it too.

The log has one row per mid-task sentence with the time the model took to see it and what followed. It does not contain the words.

### From the chat

A chat agent can start the same loop with `desktop_do(task)`, for a multi-step task in the front window ("click Merge in the open PR"). The loop shows the same avatar, card and marker, asks before sending, deleting or paying, pauses on your keyboard or mouse, and stops on <kbd>⎋</kbd> twice, or on the shortcut when Voice is on. The tool returns when the loop ends. A task you stop or refuse comes back as an error, so the agent cannot report it as done. A call waits up to 30 seconds while you are speaking or another desktop request runs, then returns a busy error. While Voice or desktop mode only listens, it starts at once and the microphone stays open, so "stop" still works. The desktop agent never speaks. The main agent reports the result, and a card shows any question before a send, a payment or a deletion. This is how a request you speak, such as "find the invoice and open it in Preview", gets its screen step: the main agent does its part and hands the screen step over. It does not need Voice, only Desktop control and the model you picked for the desktop agent.

The main agent sees what the desktop agent does with `desktop_activity`. Use it before giving the desktop agent a step, or when you ask what it did. It keeps the last 20 requests from the last hour in memory, whoever started them. **New desktop conversation** does not clear it, and quitting ironpet does.

### Earlier requests

"No, the other one" and "an hour later" work because each request carries up to 5 earlier ones from the last 10 minutes. For each earlier request ironpet sends your words, a short line per action it took (such as `press "Cancel"` or `open_url "https://example.com/a"`) and the answer it gave. It sends no screen text and no screenshot from an earlier request, and it never sends typed text, password field names or the query part of a web address. A request that waited for a reply is kept as "waited for the reply", with the answer it gave, not the reply text.

This applies to every model you can pick, to requests you speak and to `desktop_do`. A phrase that skips the model, such as "scroll down", is kept too. Noise and a request you talked over are not.

The conversation ends when you stop talking to the agent for 10 minutes, when ironpet quits, or when you choose **New desktop conversation** in the pet's menu. That item shows how many requests it remembers, and is hidden when there are none. Voice mode and the chat have their own memory and do not use this one.

### The timing table

Every request writes one table to the log, with a row per step (listen, transcribe, tree read, each model turn, each action) and two totals, from the shortcut and from your last word. Read it with:

```sh
log show --last 5m --predicate 'subsystem == "com.ironpet" && category == "desktop-agent"'
```

A debug build reproduces a stall when it starts with `IRONPET_DESKTOP_STALL=first` (no line at all) or `IRONPET_DESKTOP_STALL=after:20` (stops after 20 lines). Each model step also writes its step line, as shown under Helper log. The table has the rows `settle` (how the wait for the screen ended), `screen` (the size of the picture) and `model turn N headers` and `stream end` for each step.

When earlier requests are sent along, the table has one more row, `conversation`, with how many. It holds only that count.

A request that listened live has these rows in place of listen and transcribe:

| Row | Meaning |
|---|---|
| `first words` | When the first words were heard, in seconds of audio, and how long the decode took |
| `first early action` | When the first command ran, and whether you were still talking |
| `model start` | When the model request was sent, with its actions held |
| `early model request dropped` | You talked on, so the request was thrown away |
| `held actions released` | When the pause was long enough for the held actions to run |

The table never contains what you said, typed text or element names.

## The log

Every action is logged with its time, app, window, element role and name, action and outcome. **Settings → Screen → Desktop control** lists the latest ones. The log is the `desktop.action` kind of the activity log in `~/.ironpet/ironpet.db`, and it's kept for 30 days.

Every decision of the voice gate, in voice mode and in the helper, is one line in the unified log, category `voice-gate`: the source, the label and confidence or the reason it skipped the model, and the outcome. The words are private in the log. Read it with `log show --predicate 'subsystem == "ironpet" AND category == "voice-gate"' --last 10m --info`.

## Speech to text for the agent

**Settings → Desktop agent → Speech to text** has its own choice, and changing it never changes Voice. On this Mac (the default) the agent transcribes with Parakeet, and the section shows the same download row as Settings → Voice. Nothing downloads until you click. While the model compiles the pill says "Loading speech…".

With a speech server you set an address, a model name and a key (a key picked in the section, else the Voice key). ironpet finds the end of each sentence on this Mac and sends that sentence once. Silence and noise are never sent, so Act while I talk is unavailable. A missing key, a wrong address or a failed request appears in the pill, and ironpet does not fall back to another engine. The section says your speech goes to that server.

## Usage and estimated cost

**Settings → Usage** lists the desktop agent as its own feature, with its own colour in the chart and its share of the range. Every model request is recorded with the model, the time it took and the input, output, cache read and cache write tokens the provider reported. A request you stop, or that ironpet drops because you kept talking, is recorded too when the provider already reported tokens, because it is paid for. A cancelled stream records only what the provider reported before it ended. Speech to text through a server counts under Desktop agent speech to text. A command run from the fast path makes no model request and records nothing. The ChatGPT plan through the Codex CLI reports no tokens, so each of its requests is recorded with its model and time and shows tokens and cost as not reported.

The Anthropic and OpenAI APIs return tokens, not a cost. ironpet computes an estimate when it records the request, from a public price list, and shows it with a ~. The estimate is stored with the day of the list, so a later price change does not rewrite history. A model that is not on the list shows "no price" and its tokens, never 0. Costs that Claude Code or another agent reports stay as reported.

The usage table holds no words you said and no screen text.

### Capturing and attaching

For "take a screenshot of this chart and attach it to an email to Leah" the agent has a `capture` tool. It takes a picture of one element (by its id), a window (from `list_windows`), or a region of the latest screenshot (x, y, width and height in its pixels). With none of them it pictures the front window. The picture goes on the clipboard, and the agent pastes it with Cmd+V or uses the app's attach control, then looks at the draft to check that the attachment shows. With `to` set to `file` the picture is only kept in a temporary file.

- An element or window picture is the window's own picture, cut to the element. A window on top of it never shows. A region of a screenshot of a whole display is a picture of that display, without ironpet's own avatar, card, marker and drawing.
- Pictures use the screen's own pixels, at most 4096 on the long edge. The model gets a copy scaled to 800 pixels on the long edge, so it can check the result. 
- Any password field in the picture is painted black. Capturing a password field by itself is refused.
- The same rules as for reading apply. Nothing is captured while capture is paused or the screen is locked, from an excluded app, a password manager, a private browser window or a denied address, or from ironpet's own windows. A region that overlaps such a window, or more than 4 windows, is refused and the result says why. It never names an excluded app. The pill then shows "Not captured" and the reason.
- Capturing and pasting send nothing and ask nothing. Attaching a picture is not sending: the agent finishes without pressing Send unless you said to send, and Send still asks its own question.
- The clipboard holds the picture as PNG and TIFF until the request ends. Then your earlier clipboard contents come back, unless you or another app copied something in the meantime, which is left alone.
- Each picture is also saved as `capture-<date>-<label>.png` in a temporary folder, and the result gives its path. When an app takes no attachment from a paste, the agent says so and gives that path. The files outlive the request. They are deleted when you start a new conversation, when the next request starts after it expired (10 minutes), when desktop mode turns off, and when ironpet quits or starts.
- A capture shows no preview. The result says what was captured, or why nothing was.

### Recording a few seconds

With `seconds` the `capture` tool records a video instead of a picture, for "record three seconds of this and attach it". The default is 3 seconds and the longest is 30. A longer request records 30 seconds and the result says so. The target is the same as for a picture: an element, a window, a region of the latest screenshot, or the front window.

- The video is an H.264 `.mp4` at 30 frames a second with no sound and no cursor, at most 1920 pixels on the long edge. The clipboard holds the file, which Mail, Messages and Slack attach when you paste. The result also gives the path for an app's attach dialog.
- Your typing does not pause the agent during a recording. Stop, or Esc twice, ends it, deletes the file and pastes nothing.
- The privacy rules of a picture apply before it starts. A password field in the area refuses the recording, because it cannot be painted over moving content.
- They keep applying while it runs. Every half second ironpet checks again. The recording stops, the partial file is deleted and the result says why when capture is paused, the screen locks, an excluded app's or a private window moves into the area, the recorded window turns private or its app becomes excluded, or a password field takes the focus. The pill then shows "Not captured" and the reason.
- A recording of a region leaves out ironpet's own avatar, card, marker and drawing. A recording counts as one screenshot toward the request's limit.

## Drawing on the screen

For "where do I change this?", "show me" and "what is this" questions the agent can draw on the screen while it answers. The `draw` tool takes up to 12 shapes: a box, circle, underline, arrow, freehand line, a short text label (at most 4 labels, 40 characters each, plain text), a highlight (a translucent pink fill over an element) or numbered step badges (1, 2, 3 in the order given, at most 9). A call can also carry a message, a big short text (at most 40 characters) shown in the middle of the display that holds the front window. It stays about 3 seconds and fades out. While the pointer is on the message an x shows, and clicking it removes the message at once and leaves the shapes. A shape sits at an element (its frame plus a little padding) or at pixels of the latest screenshot.

The drawing is IronPet pink (`#FF1C75`) with a white edge, so it reads on light and dark windows. It animates in unless Reduce Motion is on. Each display has its own transparent panel, one window level under the helper, so the helper flies over its own marks, and every mark lands on the display it belongs to at that display's resolution. The panels ignore the mouse, except the big message while the pointer is on it, and never take focus, so you click through them, and nothing is drawn into the app or document. The agent's own screenshots leave them out.

It appears when the answer starts, stays until the request ends and for about 5 seconds after. Marks fade out over 0.8 seconds. They clear when your next request starts (a new `draw` call replaces them at once), on Esc, when desktop mode turns off, when you scroll, and when their window moves, resizes, closes or is no longer in front. Esc is taken from other apps only while marks show or a task runs. One Esc with marks showing and no task only clears the marks. Drawing never pauses listening. Nothing is drawn over a password field or over the confirmation pill. Drawing changes nothing on your Mac, so it asks for no approval.
