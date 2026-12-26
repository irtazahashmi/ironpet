#if canImport(SwiftUI) && !os(watchOS)
import SwiftUI

public extension DashboardColors {
    /// The system colour a manifest's colour name stands for. An unknown name is blue.
    static func color(_ name: String) -> Color {
        switch name {
        case "indigo": return .indigo
        case "purple": return .purple
        case "pink": return .pink
        case "red": return .red
        case "orange": return .orange
        case "yellow": return .yellow
        case "green": return .green
        case "teal": return .teal
        case "gray": return .gray
        default: return .blue
        }
    }

    /// The colour of a node's `tone`. Nil is the primary text colour.
    static func tone(_ tone: String?) -> Color {
        switch tone {
        case "good": return .green
        case "warn": return .orange
        case "bad": return .red
        case "info": return .blue
        default: return .primary
        }
    }
}

private struct DashboardMarkdownKey: EnvironmentKey {
    static let defaultValue: ((String) -> AnyView)? = nil
}

private struct DashboardLocalImageKey: EnvironmentKey {
    static let defaultValue: ((String) -> Image?)? = nil
}

public extension EnvironmentValues {
    /// How an `image` node with a `path` finds its picture. Only the Mac sets it, because the path is a file in the dashboard's folder on the Mac. Unset, the alt text shows.
    var dashboardLocalImage: ((String) -> Image?)? {
        get { self[DashboardLocalImageKey.self] }
        set { self[DashboardLocalImageKey.self] = newValue }
    }

    /// How a `markdown` node draws its text. The Mac sets its chat renderer and the iPhone sets the one its chat uses. Unset draws plain text.
    var dashboardMarkdown: ((String) -> AnyView)? {
        get { self[DashboardMarkdownKey.self] }
        set { self[DashboardMarkdownKey.self] = newValue }
    }
}

private struct DashboardLazyListsKey: EnvironmentKey {
    static let defaultValue = false
}

public extension EnvironmentValues {
    /// True inside a page's `ScrollView`: a `list` then builds only the rows in view. Elsewhere (a picture renderer, a measuring
    /// host) a lazy stack has no viewport and sizes wrong, so a list stays eager.
    var dashboardLazyLists: Bool {
        get { self[DashboardLazyListsKey.self] }
        set { self[DashboardLazyListsKey.self] = newValue }
    }
}

private struct DashboardTerminalKey: EnvironmentKey {
    static let defaultValue: ((DashboardNode) -> AnyView)? = nil
}

public extension EnvironmentValues {
    /// How an approved `terminal` node draws its pseudo-terminal. Only the Mac sets it, because only the Mac runs the process. Unset
    /// draws a placeholder that points to the Mac.
    var dashboardTerminal: ((DashboardNode) -> AnyView)? {
        get { self[DashboardTerminalKey.self] }
        set { self[DashboardTerminalKey.self] = newValue }
    }
}

/// Draws a dashboard's view tree with native SwiftUI components. The Mac window and the iPhone app both use it, so a dashboard
/// looks the same in both. `onAction` gets the id of the handler a click should run.
public struct DashboardNodeView: View, Equatable {
    public let node: DashboardNode
    public let scale: CGFloat
    /// True for the top-level view of a page inside a `ScrollView`: a `column` then builds its children when they scroll into view.
    /// A nested column stays eager, because a lazy stack inside a non-lazy parent gains nothing.
    public let lazyColumn: Bool
    /// True when the parent is a side-by-side `row`. A `maxWidth` there only caps the width, like a CSS flex item.
    let inRow: Bool
    public let onAction: (String) -> Void
    @Environment(\.dashboardLazyLists) private var lazyLists

    public init(node: DashboardNode, scale: CGFloat = 1, lazyColumn: Bool = false, onAction: @escaping (String) -> Void) {
        self.init(node: node, scale: scale, lazyColumn: lazyColumn, inRow: false, onAction: onAction)
    }

    init(node: DashboardNode, scale: CGFloat, lazyColumn: Bool = false, inRow: Bool, onAction: @escaping (String) -> Void) {
        self.inRow = inRow
        self.node = node
        self.scale = scale
        self.lazyColumn = lazyColumn
        self.onAction = onAction
    }

    /// Two views are equal when they draw the same node at the same scale. `onAction` is left out: it only forwards an id to the
    /// host, so a new closure with the same node draws the same thing. SwiftUI skips the body of an unchanged subtree. A new stored
    /// property that changes what is drawn must be compared here too.
    public static func == (lhs: DashboardNodeView, rhs: DashboardNodeView) -> Bool {
        lhs.scale == rhs.scale && lhs.lazyColumn == rhs.lazyColumn && lhs.inRow == rhs.inRow && lhs.node == rhs.node
    }

    public var body: some View {
        limited
            .dashboardTooltip(DashboardTooltip.hostTypes.contains(node.type) ? node.tooltip?.node : nil, scale: scale, onAction: onAction)
            .background(DashboardSheets(nodes: sheetParent ? kids : [], scale: scale, onAction: onAction))
    }

    /// A `column` or `row` with a valid `maxWidth` is capped. Nodes without one get no extra modifier.
    @ViewBuilder private var limited: some View {
        if let limit = node.layoutMaxWidth, node.type == "column" || node.type == "row" {
            let cap = CGFloat(limit)
            if inRow {
                content.frame(maxWidth: cap)
            } else if node.centersSelf {
                content.frame(maxWidth: .infinity, alignment: .leading).frame(maxWidth: cap).frame(maxWidth: .infinity, alignment: .center)
            } else {
                content.frame(maxWidth: .infinity, alignment: .leading).frame(maxWidth: cap, alignment: .leading)
            }
        } else {
            content
        }
    }

    private var sheetParent: Bool { node.type == "column" || node.type == "row" || node.type == "card" }

    @ViewBuilder private var content: some View {
        switch node.type {
        case "column":
            DashboardFlex(node: node, direction: .column, scale: scale, lazy: lazyColumn, onAction: onAction)
        case "row":
            if node.style == "scroll" {
                // A scrolling row keeps the natural width of its children and scrolls sideways. It never stacks.
                ScrollView(.horizontal, showsIndicators: false) {
                    DashboardFlex(node: node, direction: .row, scale: scale, onAction: onAction)
                }
            } else {
                // Side by side when they fit, stacked when they do not (a phone).
                ViewThatFits(in: .horizontal) {
                    DashboardFlex(node: node, direction: .row, scale: scale, onAction: onAction)
                    VStack(alignment: .leading, spacing: 10) { children }
                }
            }
        case "tabs":
            DashboardTabsView(node: node, scale: scale, onAction: onAction)
        case "more":
            DashboardMoreView(node: node, scale: scale, onAction: onAction)
        case "range":
            DashboardRangeView(node: node, scale: scale)
        case "card":
            card
        case "text":
            text
        case "stat":
            stat
        case "list":
            list
        case "table":
            table
        case "chart":
            chart
        case "button":
            button
        case "markdown":
            markdown
        case "web":
            web
        case "terminal":
            DashboardTerminalNode(node: node, scale: scale)
        case "divider":
            Divider()
        case "textfield", "search":
            DashboardInputField(node: node, scale: scale)
        case "securefield":
            DashboardSecureField(node: node, scale: scale)
        case "toggle", "picker", "datepicker", "stepper", "slider":
            DashboardControl(node: node, scale: scale)
        case "image":
            DashboardImage(node: node, scale: scale)
        case "progress":
            DashboardProgress(node: node, scale: scale)
        case "sheet":
            DashboardSheet(node: node, scale: scale, onAction: onAction)
        default:
            EmptyView()
        }
    }

    private var kids: [DashboardNode] { node.children ?? [] }

    /// The children that draw in the page. A `sheet` child draws nothing there, so it takes no spacing; see `DashboardSheets`.
    private var children: some View {
        ForEach(DashboardNodeIDs.identified(kids) { $0.type != "sheet" }) { entry in
            DashboardNodeView(node: entry.node, scale: scale, onAction: onAction).equatable()
        }
    }

    private func tap<V: View>(_ action: String?, _ content: V) -> some View {
        Group {
            if let action {
                #if os(iOS)
                // A tap gesture, not a `Button`: a `Button` also runs when the finger lifts after a sideways swipe or a scroll that
                // started on it, because the gestures of the swipe row and the tooltip around it leave it uncancelled (#1131).
                content.contentShape(Rectangle())
                    .onTapGesture { onAction(action) }
                    // One button element that contains the texts, as the `Button` had. The trait on the container alone keeps the
                    // texts inside it as texts.
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { onAction(action) }
                #else
                Button { onAction(action) } label: { content.contentShape(Rectangle()) }.buttonStyle(.plain)
                #endif
            } else {
                content
            }
        }
    }

    private var card: some View {
        tap(node.action, VStack(alignment: .leading, spacing: 8) {
            if node.text != nil || node.badge != nil {
                HStack(spacing: 6) {
                    if let title = node.text { Text(title).font(.system(size: 13 * scale, weight: .semibold)) }
                    Spacer(minLength: 6)
                    if let badge = node.badge { DashboardBadge(text: badge, tone: node.tone, scale: scale) }
                }
            }
            if let caption = node.caption { Text(caption).font(.system(size: 11 * scale)).foregroundStyle(.secondary) }
            children
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(SharedTheme.card))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08))))
    }

    @ViewBuilder private var text: some View {
        let value = node.text ?? ""
        switch node.style {
        case "title": Text(value).font(.system(size: 22 * scale, weight: .bold)).foregroundStyle(DashboardColors.tone(node.tone))
        case "heading": Text(value).font(.system(size: 13 * scale, weight: .semibold)).foregroundStyle(DashboardColors.tone(node.tone))
        case "caption": Text(value).font(.system(size: 11 * scale)).foregroundStyle(node.tone == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(DashboardColors.tone(node.tone)))
        case "code": Text(value).font(.system(size: 12 * scale, design: .monospaced)).foregroundStyle(DashboardColors.tone(node.tone)).textSelection(.enabled)
        default: Text(value).font(.system(size: 13 * scale)).foregroundStyle(DashboardColors.tone(node.tone))
        }
    }

    @ViewBuilder private var markdown: some View {
        let value = node.text ?? ""
        if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            DashboardMarkdownText(text: value, scale: scale)
        }
    }

    @ViewBuilder private var web: some View {
        #if canImport(WebKit) && (canImport(AppKit) || canImport(UIKit))
        if !(node.html ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            DashboardWebNode(node: node, scale: scale)
        }
        #else
        EmptyView()
        #endif
    }

    private var stat: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let label = node.label { Text(label).font(.system(size: 11 * scale, weight: .medium)).foregroundStyle(.secondary) }
            Text(node.value ?? "").font(.system(size: 26 * scale, weight: .bold)).foregroundStyle(DashboardColors.tone(node.tone))
            if let caption = node.caption { Text(caption).font(.system(size: 11 * scale)).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(SharedTheme.card))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
        .accessibilityElement(children: .combine)
    }

    /// The actions of an item: a swipe on the iPhone, the right-click menu on the Mac. An item with none is drawn as it was.
    @ViewBuilder
    private func itemRow<V: View>(_ item: DashboardNode, _ row: V) -> some View {
        let actions = (item.actions ?? []).filter { $0.action != nil }
        if actions.isEmpty {
            row
        } else {
            #if os(iOS)
            DashboardSwipeRow(actions: actions, scale: scale, onAction: onAction) { row }
            #else
            row.contextMenu {
                ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                    Button(role: action.tone == "bad" ? .destructive : nil) {
                        if let id = action.action { onAction(id) }
                    } label: {
                        if let symbol = action.symbol { Label(action.label, systemImage: symbol) } else { Text(action.label) }
                    }
                }
            }
            #endif
        }
    }

    /// One list row. A row with a `check` puts the circle before the tappable body, so the circle is its own tap target.
    @ViewBuilder private func itemContent(_ item: DashboardNode) -> some View {
        if let check = item.check {
            HStack(alignment: .top, spacing: 8) {
                DashboardItemCheckButton(item: item, check: check, scale: scale, onAction: onAction)
                tap(item.action, itemBody(item).padding(.vertical, 8).padding(.trailing, 10))
                    .dashboardTooltip(item.tooltip?.node, scale: scale, onAction: onAction)
            }
        } else {
            tap(item.action, itemBody(item).padding(.vertical, 8).padding(.horizontal, 10))
                .dashboardTooltip(item.tooltip?.node, scale: scale, onAction: onAction)
        }
    }

    private func itemBody(_ item: DashboardNode) -> some View {
        HStack(alignment: .top, spacing: 8) {
            if let symbol = item.symbol { Image(systemName: symbol).font(.system(size: 13 * scale)).foregroundStyle(DashboardColors.tone(item.tone)).frame(width: 18 * scale) }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.text ?? "").font(.system(size: 13 * scale, weight: .medium))
                if let caption = item.caption { Text(caption).font(.system(size: 11 * scale)).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 6)
            if let badge = item.badge { DashboardBadge(text: badge, tone: item.tone, scale: scale) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var listRows: some View {
        ForEach(DashboardNodeIDs.identified(kids)) { entry in
            if entry.index > 0 { Divider() }
            itemRow(entry.node, itemContent(entry.node))
        }
    }

    private var list: some View {
        Group {
            if lazyLists {
                LazyVStack(spacing: 0) { listRows }
            } else {
                VStack(spacing: 0) { listRows }
            }
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(SharedTheme.card))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
    }

    private var table: some View {
        DashboardTableNode(node: node, scale: scale, onAction: onAction)
    }

    private var chart: some View {
        DashboardChartNode(node: node, scale: scale, onAction: onAction)
    }

    @ViewBuilder private var button: some View {
        if let action = node.action { DashboardActionButton(node: node, action: action, scale: scale, onAction: onAction) }
    }
}

/// A `button` node. It is its own view so that it reads the tooltip gate of the element around it: a long press that opens the
/// tooltip must not also press the button when the finger lifts.
private struct DashboardActionButton: View {
    let node: DashboardNode
    let action: String
    let scale: CGFloat
    let onAction: (String) -> Void
    @State private var clock = DashboardPressClock()
    @Environment(\.dashboardTooltipOpen) private var tooltipOpen

    var body: some View {
        let _ = clock.open = tooltipOpen
        Button {
            if !clock.consumeLongPress() { onAction(action) }
        } label: {
            HStack(spacing: 5) {
                if let symbol = node.symbol { Image(systemName: symbol) }
                Text(node.label ?? "")
            }
            .font(.system(size: 12 * scale))
            .lineLimit(1)
        }
        .modifier(DashboardButtonStyle(tone: node.tone, clock: clock))
    }
}

/// The press of a `button` node on the iPhone. A hold of 0.4 s is a long press: it opens the tooltip of the element around the button
/// (through `dashboardTooltipOpen`, because the long press recogniser of the tooltip gets no touches that a `Button` has taken) and
/// the button does not run when the finger lifts. The Mac presses the button however long the click lasts.
@MainActor
final class DashboardPressClock {
    var open: (() -> Void)?
    private var task: Task<Void, Never>?
    private(set) var longPressed = false

    func began() {
        #if os(iOS)
        longPressed = false
        guard let open else { return }
        task?.cancel()
        task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self else { return }
            self.longPressed = true
            open()
        }
        #endif
    }

    func ended() { task?.cancel() }

    /// True once, for the lift that ends a long press.
    func consumeLongPress() -> Bool {
        defer { longPressed = false }
        return longPressed
    }
}

/// A button's look. Every button uses the same padding, corner radius and tinted fill, so a plain and a toned button in one row are
/// the same height. Without a tone the label is the primary colour. The look is the same on the Mac and the iPhone, because macOS
/// ignores `.tint` on `.bordered`.
private struct DashboardButtonStyle: ViewModifier {
    let tone: String?
    var clock: DashboardPressClock?

    @ViewBuilder func body(content: Content) -> some View {
        content.buttonStyle(DashboardToneButtonStyle(color: tone == nil ? Color.primary : DashboardColors.tone(tone), clock: clock))
    }
}

struct DashboardToneButtonStyle: ButtonStyle {
    let color: Color
    var clock: DashboardPressClock?
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(color)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).fill(color.opacity(configuration.isPressed ? 0.3 : 0.15)))
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(RoundedRectangle(cornerRadius: 7))
            .onChange(of: configuration.isPressed) { _, pressed in if pressed { clock?.began() } else { clock?.ended() } }
    }
}

/// A `sheet` node: its children in a sheet over the dashboard. The node exists only while the script says the sheet is open. Closing
/// it with the x in its top right corner, Escape or a swipe sends the node's `action` (the script's `onClose`), and the script decides what the next view is.
public struct DashboardSheet: View {
    let node: DashboardNode
    let scale: CGFloat
    let onAction: (String) -> Void
    @State private var shown = true

    public init(node: DashboardNode, scale: CGFloat = 1, onAction: @escaping (String) -> Void) {
        self.node = node
        self.scale = scale
        self.onAction = onAction
    }

    public var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .sheet(isPresented: Binding(get: { shown }, set: { open in
                guard shown != open else { return }
                shown = open
                if !open, let action = node.action { onAction(action) }
            })) { content }
    }

    /// What the sheet shows. Previews draw it directly, because an offscreen render cannot present a sheet.
    public var content: some View {
        VStack(spacing: 0) {
            HStack {
                Text(node.text ?? "").font(.system(size: 15 * scale, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    shown = false
                    if let action = node.action { onAction(action) }
                } label: {
                    Image(systemName: "xmark").font(.system(size: 13 * scale, weight: .semibold)).foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("dashboard-sheet-close")
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(DashboardNodeIDs.identified(node.children ?? [])) { entry in
                        DashboardNodeView(node: entry.node, scale: scale, onAction: onAction).equatable()
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let footer = node.footer, !footer.isEmpty {
                Divider()
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    ForEach(DashboardNodeIDs.identified(footer)) { entry in
                        DashboardNodeView(node: entry.node, scale: scale, onAction: onAction).equatable()
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 300)
        #endif
        .accessibilityIdentifier("dashboard-sheet")
    }
}

/// An `image` node: a picture from an approved address or from the dashboard's folder, or the alt text when there is none or it does not load.
struct DashboardImage: View {
    let node: DashboardNode
    let scale: CGFloat
    @Environment(\.dashboardLocalImage) private var local

    var body: some View {
        Group {
            if let symbol = node.symbol {
                Image(systemName: symbol)
                    .font(.system(size: 22 * scale))
                    .foregroundStyle(DashboardColors.tone(node.tone))
            } else {
                content.frame(maxWidth: .infinity, maxHeight: 280, alignment: .leading)
            }
        }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(node.text ?? "Image")
            .accessibilityAddTraits(.isImage)
    }

    @ViewBuilder private var content: some View {
        if let text = node.url, let url = URL(string: text) {
            DashboardRemoteImage(url: url) { image in
                if let image { picture(image) } else { alt }
            }
        } else if let path = node.path, let image = local?(path) {
            picture(image)
        } else {
            alt
        }
    }

    private func picture(_ image: Image) -> some View {
        image.resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder private var alt: some View {
        if let text = node.text, !text.isEmpty {
            Text(text).font(.system(size: 12 * scale)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Loads an image address, and refuses a redirect to another host, as `ironpet.fetch` does, so an approved host cannot send the client to one that is not.
struct DashboardRemoteImage<Content: View>: View {
    let url: URL
    @ViewBuilder let content: (Image?) -> Content
    @State private var phase: Phase = .loading
    private enum Phase { case loading, done(Image?) }

    var body: some View {
        Group {
            switch phase {
            case .loading: ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 60)
            case .done(let image): content(image)
            }
        }
        .task(id: url) {
            let image = await Self.load(url)
            phase = .done(image)
        }
    }

    private final class SameHost: NSObject, URLSessionTaskDelegate {
        let host: String?
        init(host: String?) { self.host = host?.lowercased() }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url?.host?.lowercased() == host ? request : nil)
        }
    }

    private static func load(_ url: URL) async -> Image? {
        guard url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == "http" else { return nil }
        let session = URLSession(configuration: .default, delegate: SameHost(host: url.host), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(from: url), (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false else { return nil }
        #if canImport(UIKit)
        return UIImage(data: data).map { Image(uiImage: $0) }
        #elseif canImport(AppKit)
        return NSImage(data: data).map { Image(nsImage: $0) }
        #else
        return nil
        #endif
    }
}

/// A `progress` node: a bar filled to `fraction`, or an indeterminate bar when there is none.
struct DashboardProgress: View {
    let node: DashboardNode
    let scale: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let label = node.text { Text(label).font(.system(size: 11 * scale)).foregroundStyle(.secondary) }
            if let fraction = node.fraction {
                ProgressView(value: min(1, max(0, fraction))).accessibilityValue("\(Int((min(1, max(0, fraction)) * 100).rounded())) percent")
            } else {
                ProgressView().progressViewStyle(.linear)
            }
        }
        .tint(node.tone == nil ? nil : DashboardColors.tone(node.tone))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The text of a `markdown` node, drawn by the renderer the app put in the environment.
struct DashboardMarkdownText: View {
    let text: String
    let scale: CGFloat
    @Environment(\.dashboardMarkdown) private var render

    var body: some View {
        if let render {
            render(text).frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(text).font(.system(size: 13 * scale)).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The one flex container behind `row` and `column`. The direction picks the main axis. Layout props follow CSS flexbox names and
/// semantics, so a later prop (`shrink`, `basis`, `wrap`, `justify`, `align`, `gap`) is added here once and works for both.
/// Children keep their natural size (`flex: none`). `grow` gives a child an equal share of the leftover main-axis space (`flex: 1`),
/// and a `spacer` child is a filler that takes the leftover space (`flex: auto`). A `stat` in a row grows unless `grow` is false.
struct DashboardFlex: View {
    enum Direction { case row, column }

    let node: DashboardNode
    let direction: Direction
    let scale: CGFloat
    var lazy = false
    let onAction: (String) -> Void

    @ViewBuilder var body: some View {
        switch direction {
        case .row: HStack(alignment: .top, spacing: 10) { items }
        case .column:
            if lazy {
                LazyVStack(alignment: .leading, spacing: 12) { items }
            } else {
                VStack(alignment: .leading, spacing: 12) { items }
            }
        }
    }

    private var items: some View {
        // A `sheet` is out of flow, like a CSS `position: fixed` box: no item, so no gap. `DashboardSheets` attaches it.
        ForEach(DashboardNodeIDs.identified(node.children ?? []) { $0.type != "sheet" }) { entry in
            let child = entry.node
            if child.type == "spacer" {
                Spacer(minLength: 0)
            } else if grows(child) {
                // A growing row child with a `maxWidth` grows only up to it, so the slot is capped too.
                let cap = direction == .row && (child.type == "column" || child.type == "row") ? child.layoutMaxWidth.map { CGFloat($0) } : nil
                view(child).frame(maxWidth: direction == .row ? (cap ?? .infinity) : nil, maxHeight: direction == .column ? .infinity : nil, alignment: .topLeading)
            } else if direction == .row, child.type == "stat" || child.type == "button" || child.type == "toggle" {
                view(child).fixedSize(horizontal: true, vertical: false)
            } else if direction == .row, child.type == "textfield" || child.type == "search" || child.type == "securefield" {
                // An input has a natural width of its own, like a CSS input. In a column it fills the width.
                view(child).frame(width: 200 * scale)
            } else {
                view(child)
            }
        }
    }

    private func grows(_ child: DashboardNode) -> Bool {
        // A scrolling row has no leftover width to share, so its children keep their natural width.
        if node.style == "scroll" { return false }
        return child.grow ?? (direction == .row && child.type == "stat")
    }

    private func view(_ child: DashboardNode) -> EquatableView<DashboardNodeView> {
        DashboardNodeView(node: child, scale: scale, inRow: direction == .row, onAction: onAction).equatable()
    }
}

/// The `sheet` children of a `column`, `row` or `card`, attached behind it so they add no layout item and no spacing.
struct DashboardSheets: View {
    let nodes: [DashboardNode]
    let scale: CGFloat
    let onAction: (String) -> Void

    var body: some View {
        ForEach(DashboardNodeIDs.identified(nodes) { $0.type == "sheet" }) { entry in
            DashboardSheet(node: entry.node, scale: scale, onAction: onAction)
        }
    }
}

/// The optimistic state of a check circle. A tap fills it, because `onAction` gives no signal when the handler ends. It clears when the
/// item node changes or `timeout` seconds pass, and a tap while it is filled sends nothing. The caller passes the time, so a test needs no clock.
struct DashboardCheckState: Equatable {
    static let timeout: TimeInterval = 5

    private(set) var tappedAt: Date?

    func filled(checked: Bool, now: Date) -> Bool {
        checked || (tappedAt.map { now.timeIntervalSince($0) < Self.timeout } ?? false)
    }

    /// The handler id to send for a tap, or nil when the circle is filled or has no handler.
    mutating func tap(checked: Bool, action: String?, now: Date) -> String? {
        guard !filled(checked: checked, now: now), let action else { return nil }
        tappedAt = now
        return action
    }

    /// The item node changed: the next view shows the real state.
    mutating func reset() { tappedAt = nil }
}

/// The check circle of a list item. Rows are keyed by index, so the state clears when the item node changes.
struct DashboardItemCheckButton: View {
    let item: DashboardNode
    let check: DashboardItemCheck
    let scale: CGFloat
    let onAction: (String) -> Void

    @State private var state = DashboardCheckState()

    private var filled: Bool { state.filled(checked: check.checked, now: Date()) }

    var body: some View {
        Button {
            if let action = state.tap(checked: check.checked, action: check.action, now: Date()) { onAction(action) }
        } label: {
            Image(systemName: filled ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 16 * scale))
                .foregroundStyle(filled ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                .padding(.leading, 10).padding(.vertical, 8)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(check.action == nil)
        #if os(macOS)
        .help("Mark done")
        #endif
        .accessibilityLabel("Done")
        .accessibilityIdentifier("dashboard-item-check")
        .accessibilityAddTraits(filled ? .isSelected : [])
        .onChange(of: item) { state.reset() }
        .task(id: state.tappedAt) {
            guard state.tappedAt != nil else { return }
            try? await Task.sleep(nanoseconds: UInt64(DashboardCheckState.timeout * 1_000_000_000))
            if !Task.isCancelled { state.reset() }
        }
    }
}

/// A short tag on a card or a list row.
public struct DashboardBadge: View {
    let text: String
    let tone: String?
    let scale: CGFloat

    public init(text: String, tone: String?, scale: CGFloat = 1) {
        self.text = text
        self.tone = tone
        self.scale = scale
    }

    public var body: some View {
        Text(text)
            .font(.system(size: 10 * scale, weight: .semibold))
            .foregroundStyle(DashboardColors.tone(tone))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(DashboardColors.tone(tone).opacity(0.15)))
    }
}

/// The values of a chart drawn as a line or as bars, scaled to the frame. Zero is the bottom unless a value is negative.
struct DashboardChartShape: Shape {
    let points: [Double]
    let bars: Bool
    /// Draws only this point: its bar, or a dot on the line.
    var only: Int?

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !points.isEmpty else { return path }
        let low = min(0, points.min() ?? 0), high = max(points.max() ?? 1, low + 1)
        func y(_ value: Double) -> CGFloat { rect.maxY - CGFloat((value - low) / (high - low)) * rect.height }
        if let only {
            guard points.indices.contains(only) else { return path }
            if bars {
                let slot = rect.width / CGFloat(points.count)
                path.addRoundedRect(in: CGRect(x: rect.minX + slot * CGFloat(only) + slot * 0.15, y: min(y(points[only]), y(0)), width: slot * 0.7, height: abs(y(points[only]) - y(0))), cornerSize: CGSize(width: 2, height: 2))
            } else {
                let x = points.count > 1 ? rect.minX + rect.width / CGFloat(points.count - 1) * CGFloat(only) : rect.midX
                path.addEllipse(in: CGRect(x: x - 4.5, y: y(points[only]) - 4.5, width: 9, height: 9))
            }
            return path
        }
        if bars {
            let slot = rect.width / CGFloat(points.count)
            for (index, value) in points.enumerated() {
                let bar = CGRect(x: rect.minX + slot * CGFloat(index) + slot * 0.15, y: min(y(value), y(0)), width: slot * 0.7, height: abs(y(value) - y(0)))
                path.addRoundedRect(in: bar, cornerSize: CGSize(width: 2, height: 2))
            }
        } else {
            let step = points.count > 1 ? rect.width / CGFloat(points.count - 1) : 0
            for (index, value) in points.enumerated() {
                let point = CGPoint(x: points.count > 1 ? rect.minX + step * CGFloat(index) : rect.midX, y: y(value))
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            path = path.strokedPath(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
        return path
    }
}

/// The symbols the icon picker lists, with the words that find them. The first group is what the picker suggests.
public enum DashboardSymbols {
    public static let all: [(symbol: String, words: String)] = [
        ("rectangle.split.3x1", "board kanban columns work"), ("square.grid.2x2", "grid apps dashboard"), ("chart.bar", "chart bars graph stats"),
        ("chart.line.uptrend.xyaxis", "chart line trend graph"), ("chart.pie", "chart pie share"), ("list.bullet", "list items todo"),
        ("tablecells", "table grid spreadsheet"), ("gauge.with.dots.needle.67percent", "gauge meter speed"),
        ("briefcase", "work job office"), ("hammer", "build tools fix"), ("terminal", "command shell code"), ("server.rack", "server host ops"),
        ("cloud", "cloud weather deploy"), ("arrow.triangle.branch", "git branch merge"), ("arrow.triangle.pull", "pull request git review"),
        ("bolt", "power fast energy"), ("shippingbox", "release package ship"), ("tag", "label version release"), ("flag", "milestone goal"),
        ("star", "favourite important"), ("flame", "hot trending fire"), ("leaf", "green health nature"), ("globe", "web world network"),
        ("calendar", "date schedule plan"), ("cart", "shop buy money"), ("creditcard", "money pay cost budget"), ("house", "home"),
        ("heart", "health love"), ("doc.text", "document notes write"), ("folder", "files project"), ("book", "read docs wiki"),
        ("cup.and.saucer", "coffee break"), ("tray", "inbox mail"), ("bell", "alerts notify"), ("person.2", "people team agents"),
        ("clock", "time hours timer"), ("checklist", "tasks done checks"), ("magnifyingglass", "search find"), ("lock", "security secret"),
        ("ant", "bug error"), ("wrench.and.screwdriver", "settings tools fix"), ("map", "location travel"), ("airplane", "travel flight"),
    ]

    /// The first group, shown above the rest.
    public static let suggested = Array(all.prefix(8))

    public static func matching(_ query: String) -> [(symbol: String, words: String)] {
        let terms = query.lowercased().split(separator: " ").map(String.init)
        guard !terms.isEmpty else { return all }
        return all.filter { entry in terms.allSatisfy { entry.symbol.lowercased().contains($0) || entry.words.contains($0) } }
    }
}

/// A `terminal` node. A command the user did not approve draws a card that says so and starts nothing. An approved one is drawn by
/// the builder the host sets (the Mac and the iPhone both set one), and a client without one shows a placeholder.
struct DashboardTerminalNode: View {
    let node: DashboardNode
    let scale: CGFloat
    @Environment(\.dashboardTerminal) private var terminal

    var body: some View {
        if node.approved != true {
            card("This dashboard needs approval to open a terminal", detail: (node.command ?? []).joined(separator: " "))
        } else if let terminal {
            terminal(node)
        } else {
            card("Open this dashboard on the Mac to use the terminal", detail: nil)
        }
    }

    private func card(_ title: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: "terminal").font(.system(size: 13 * scale, weight: .semibold))
            if let detail, !detail.isEmpty { Text(detail).font(.system(size: 12 * scale, design: .monospaced)).foregroundStyle(.secondary) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.12)))
        .accessibilityElement(children: .combine)
    }
}
#endif
