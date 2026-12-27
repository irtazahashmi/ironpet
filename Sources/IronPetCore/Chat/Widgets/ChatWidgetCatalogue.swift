import Foundation
import IronPetKit

/// The components a chat widget may use, one entry each, and the reference `chat_widget_guide` returns. The reference lists the
/// components from this catalogue, and `ChatWidgetCatalogueTests` checks the catalogue against the runtime's globals, so the text
/// cannot name a component the runtime lacks or miss one it has.
package enum ChatWidgetCatalogue {
    package struct Entry: Equatable {
        /// The global function's name.
        package var name: String
        /// How it is called, as the agent writes it.
        package var signature: String
        /// What it draws, in one line.
        package var line: String
        /// An expression that builds the component. The test wraps it in `view(ctx)` and renders it.
        package var example: String
    }

    /// The component globals a chat widget refuses. They reach outside the message.
    package static let refused = ["Terminal", "Web", "Sheet", "SecureField"]

    package static let entries: [Entry] = [
        Entry(name: "Column", signature: "Column(children, {grow?, maxWidth?, alignSelf?})", line: "stacks children top to bottom",
              example: "Column([Text('a'), Text('b')])"),
        Entry(name: "Row", signature: "Row(children, {scroll?, grow?})", line: "puts children side by side; scroll: true scrolls sideways",
              example: "Row([Stat({label: 'A', value: '1'}), Stat({label: 'B', value: '2'})], {scroll: true})"),
        Entry(name: "Card", signature: "Card({title, caption?, badge?, tone?, onClick?, children})", line: "a framed group",
              example: "Card({title: 'Plan', badge: 'New', children: [Text('Body')]})"),
        Entry(name: "Text", signature: "Text(text, {style?: 'title'|'heading'|'caption'|'code', tone?})", line: "one text",
              example: "Text('Hello', {style: 'caption'})"),
        Entry(name: "Heading", signature: "Heading(text)", line: "a heading", example: "Heading('Results')"),
        Entry(name: "Stat", signature: "Stat({label, value, caption?, tone?})", line: "one number with a label; value is a string",
              example: "Stat({label: 'Total', value: String(3), tone: 'good'})"),
        Entry(name: "List", signature: "List([{title, caption?, badge?, tone?, symbol?, onClick?, check?: {checked, onClick}}])", line: "rows, each with a title and optional badge or check",
              example: "List([{title: 'Build', badge: 'Failing', tone: 'bad'}, {title: 'Lint', check: {checked: true, onClick: () => {}}}])"),
        Entry(name: "Table", signature: "Table({columns, rows})", line: "a table; rows are arrays of strings",
              example: "Table({columns: ['Name', 'Price'], rows: [['A', '$1'], ['B', '$2']]})"),
        Entry(name: "Chart", signature: "Chart({kind: 'line'|'bar', points, labels?, title?, tone?})", line: "numbers over time or by category",
              example: "Chart({kind: 'line', points: [1, 3, 2], labels: ['Mon', 'Tue', 'Wed'], title: 'Visits'})"),
        Entry(name: "Button", signature: "Button({label, symbol?, tone?, onClick})", line: "a button",
              example: "Button({label: 'Ask', onClick: () => ironpet.prompt('More detail')})"),
        Entry(name: "TextField", signature: "TextField({placeholder?, value?, lines?, onChange?, onSubmit?})", line: "a text input; handlers get (value, cx)",
              example: "TextField({placeholder: 'Amount', value: '', onChange: (v) => ironpet.setData({amount: v})})"),
        Entry(name: "Search", signature: "Search({placeholder?, value?, onChange?, onSubmit?})", line: "a search input",
              example: "Search({placeholder: 'Filter', value: '', onChange: (v) => ironpet.setData({q: v})})"),
        Entry(name: "Markdown", signature: "Markdown(text)", line: "markdown text",
              example: "Markdown('**bold** and `code`')"),
        Entry(name: "Image", signature: "Image({symbol?, alt?, tone?})", line: "an SF Symbol; no image from a URL or a file",
              example: "Image({symbol: 'star.fill', alt: 'Star'})"),
        Entry(name: "Progress", signature: "Progress({value?: 0..1, label?, tone?})", line: "a bar",
              example: "Progress({value: 0.4, label: '40%'})"),
        Entry(name: "Toggle", signature: "Toggle({label, value, onChange})", line: "a switch; onChange gets a boolean",
              example: "Toggle({label: 'Show all', value: true, onChange: (on) => ironpet.setData({all: on})})"),
        Entry(name: "Picker", signature: "Picker({label?, value, options, style?: 'menu'|'segmented', onChange})", line: "one choice from strings",
              example: "Picker({value: 'a', options: ['a', 'b'], style: 'segmented', onChange: (v) => ironpet.setData({pick: v})})"),
        Entry(name: "DatePicker", signature: "DatePicker({label?, value: 'YYYY-MM-DD', onChange})", line: "a date",
              example: "DatePicker({label: 'Due', value: '2026-12-24', onChange: (d) => ironpet.setData({due: d})})"),
        Entry(name: "Stepper", signature: "Stepper({label?, value, min?, max?, step?, onChange})", line: "plus and minus; onChange gets a number",
              example: "Stepper({label: 'Count', value: 2, min: 0, max: 9, onChange: (n) => ironpet.setData({n})})"),
        Entry(name: "Slider", signature: "Slider({value, min?, max?, step?, onChange})", line: "a number in a range",
              example: "Slider({value: 5, min: 0, max: 10, onChange: (n) => ironpet.setData({n})})"),
        Entry(name: "Tabs", signature: "Tabs({title?, options, value?, children})", line: "one child per option; switching sends nothing to the script",
              example: "Tabs({options: ['One', 'Two'], children: [Text('1'), Text('2')]})"),
        Entry(name: "More", signature: "More({count?: 5, label?, children})", line: "the first children and a button for the rest",
              example: "More({count: 1, children: [Text('a'), Text('b')]})"),
        Entry(name: "Range", signature: "Range({min, max, low, high, label?, caption?, tone?})", line: "a track with the part from low to high filled",
              example: "Range({min: 0, max: 100, low: 20, high: 60, label: 'Range'})"),
        Entry(name: "Divider", signature: "Divider()", line: "a line", example: "Divider()"),
        Entry(name: "Spacer", signature: "Spacer()", line: "pushes the children after it to the end of a Row", example: "Row([Text('a'), Spacer(), Text('b')])"),
    ]

    /// The reference `chat_widget_guide` returns.
    package static var guide: String {
        let refusedComponents = refused.dropLast().joined(separator: ", ") + " and " + (refused.last ?? "")
        let components = entries.map { "\($0.signature): \($0.line)." }.joined(separator: "\n")
        return """
            Chat widgets: when and how

            When to use one. Use chat_widget_show when a view says more than text: several options compared on several attributes (a Table, with a Picker to sort), numbers over time (a Chart, with Tabs for another view), a list whose items have states (List with check or badge), a timeline, or a small calculator or converter (Stepper, TextField). Answer in text for a fact, a yes or no, an explanation, code, steps, or anything a short markdown list or table says as well. A widget goes next to a short text answer, never instead of one. Fetch data with your own tools first. The widget cannot fetch, run commands or open files.

            Script shape. JavaScript that default-exports an object with view(ctx), which returns one component. No imports, no classes, no timers. Every component below is a global.
              export default { view(ctx) { return Column([Stat({label: 'Total', value: String(ctx.data.total)})]); } }
            Put what the view shows in data (a JSON object, 32 KiB at most), so the script stays small (32 KiB at most). Values in Stat, Table and badges are strings: use String().

            State. ctx.data holds your data and the widget's state. A handler calls ironpet.setData({key: value}) to change it (null removes a key), and the view runs again with the new ctx.data. Handlers get cx last: a click handler gets (cx), an input handler (value, cx). The state is saved with the message.

            Actions. onClick is a function or {open: url}, {prompt: text}, {setData: {...}}. ironpet.prompt(text) sends the text as the person's next message in the chat. ironpet.open(url) opens an http(s) link.

            Refused. \(refusedComponents), images from a URL or a file, ironpet.run, fetch, reading ironpet data, openFile, openChat, confirm and timers. Using one fails the call with the reason. The tool also fails when the script has an error, with the line.

            Limits. text is required and must say the same as the widget. At most 5 widgets per turn, 400 components, 16 levels deep, 64 KiB of view, 16 KiB of state, 2 seconds per render or click. tone is good, warn, bad or info.

            Components.
            \(components)

            Example, a comparison with a sort toggle:
              data: {rows: [['A', 3, '$9'], ['B', 5, '$12']]}
              view(ctx) { const by = ctx.data.by ?? 'name'; const rows = [...ctx.data.rows].sort((a, b) => by === 'name' ? a[0].localeCompare(b[0]) : b[1] - a[1]);
                return Column([Picker({value: by, options: ['name', 'score'], style: 'segmented', onChange: (v) => ironpet.setData({by: v})}),
                  Table({columns: ['Name', 'Score', 'Price'], rows: rows.map(r => r.map(String))})]); }

            Example, a chart over time with Tabs:
              data: {days: ['Mon', 'Tue', 'Wed'], cpu: [20, 55, 40], mem: [60, 62, 70]}
              view(ctx) { return Tabs({options: ['CPU', 'Memory'], children: [
                Chart({kind: 'line', points: ctx.data.cpu, labels: ctx.data.days}), Chart({kind: 'bar', points: ctx.data.mem, labels: ctx.data.days})]}); }

            Example, a list with states:
              data: {tasks: [{title: 'Ship', done: false}, {title: 'Test', done: true}]}
              view(ctx) { return List(ctx.data.tasks.map((t, i) => ({title: t.title, badge: t.done ? 'Done' : 'Open', tone: t.done ? 'good' : 'warn',
                check: {checked: t.done, onClick: () => ironpet.setData({tasks: ctx.data.tasks.map((u, j) => j === i ? {...u, done: !u.done} : u)})}}))); }

            Example, a calculator:
              data: {price: 20, people: 3}
              view(ctx) { const each = ctx.data.price / ctx.data.people; return Column([Stepper({label: 'People', value: ctx.data.people, min: 1, max: 20, onChange: (n) => ironpet.setData({people: n})}),
                Stat({label: 'Each', value: each.toFixed(2)})]); }
            """
    }
}
