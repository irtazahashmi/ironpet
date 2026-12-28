import AppKit
import IronPetKit
import SwiftUI

/// One row of the transcript table: a message, a block of tool steps, or a card at the end.
struct TranscriptEntry {
    let id: AnyHashable
    /// What the row draws from. A row whose key did not change keeps its view. Nil means the row reads live state and is
    /// rebuilt on every update (the approval, form and sign-in cards, of which there are few).
    let key: TranscriptRowKey?
    /// Text length in bytes and the points around the text. Together they estimate a row's height until it has been measured.
    var characters = 0
    var fixedHeight: CGFloat = 44
    let content: () -> AnyView
}

/// What every row inherits from the chat window. A hosting view per row does not see the window's SwiftUI environment.
struct TranscriptEnvironment: Equatable {
    var textScale: CGFloat = 1
    var avatar: AvatarSprite?
}

/// Where `scroll(to:)` puts the row.
enum TranscriptAnchor { case top, center }

/// The part of the transcript the chat view drives: scrolling to a row and reading which row is on top.
@MainActor
final class TranscriptController {
    fileprivate weak var coordinator: TranscriptCoordinator?
    /// A scroll asked for before its row exists, such as a find match in a page that is still loading. It runs when the row arrives.
    fileprivate var pending: (id: AnyHashable, anchor: TranscriptAnchor, until: Date)?

    func scrollToEnd() { coordinator?.scrollToEnd() }

    /// Scrolls the row into place and keeps it there while the rows around it are measured. A row that is not in the
    /// table yet is scrolled to as soon as an update brings it, for up to two seconds.
    func scroll(to id: AnyHashable, anchor: TranscriptAnchor) {
        guard let coordinator else {
            pending = (id, anchor, Date().addingTimeInterval(2))
            return
        }
        if !coordinator.scroll(to: id, anchor: anchor) {
            pending = (id, anchor, Date().addingTimeInterval(2))
        } else {
            pending = nil
        }
    }

    var topRowID: AnyHashable? { coordinator?.topRowID }
    var visibleRowIDs: [AnyHashable] { coordinator?.visibleRowIDs ?? [] }
    /// How many row views exist right now. Tests assert it stays near the rows on screen.
    var liveRowViews: Int { coordinator?.liveRowViews ?? 0 }
}

/// The transcript as an `NSTableView`: only the rows near the viewport have a view, and the views are recycled as the reader scrolls.
struct TranscriptList: NSViewRepresentable {
    /// The rows from `sharedPrefix` on. The rows before it are the same as in the update with generation `base`, so the table does
    /// not compare them, which keeps an update from costing more in a longer chat.
    let tail: [TranscriptEntry]
    let sharedPrefix: Int
    let base: Int
    let generation: Int
    /// Every row, for when the table did not see update `base`.
    let fullEntries: () -> [TranscriptEntry]
    let environment: TranscriptEnvironment
    /// The room the header and composer take at the top and bottom. Rows scroll under them.
    let insets: EdgeInsets
    let controller: TranscriptController
    let activity: ScrollActivity
    let isPinned: () -> Bool
    let onMetrics: (ScrollMetrics, _ userDriven: Bool) -> Void

    func makeCoordinator() -> TranscriptCoordinator { TranscriptCoordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        controller.coordinator = coordinator
        return coordinator.scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        controller.coordinator = context.coordinator
        context.coordinator.update(self)
        if let pending = controller.pending {
            if Date() > pending.until || context.coordinator.scroll(to: pending.id, anchor: pending.anchor) { controller.pending = nil }
        }
    }
}

/// A row's view: a SwiftUI view in its own hosting view, sized by the table.
final class TranscriptCell: NSView {
    static let identifier = NSUserInterfaceItemIdentifier("TranscriptCell")
    nonisolated(unsafe) static var live = 0
    /// How many SwiftUI row views were made. A test reads it to see that a table pass did not make one for every row.
    nonisolated(unsafe) static var hostsMadeForTesting = 0 // main thread only, like `live`
    private var hosting: TranscriptHostingView?
    var rowID: AnyHashable?

    /// The SwiftUI view of the row. It is made on first use, so a cell the table asks for and drops in the same turn costs no SwiftUI.
    var host: TranscriptHostingView {
        if let hosting { return hosting }
        Self.hostsMadeForTesting += 1
        let view = TranscriptHostingView(rootView: AnyView(EmptyView()))
        view.sizingOptions = .intrinsicContentSize
        view.autoresizingMask = [.width, .height]
        view.frame = bounds
        addSubview(view)
        hosting = view
        return view
    }

    /// Empties the row without making a SwiftUI view for a cell that has none, so a reused cell never shows the last row's content.
    func clear() {
        rowID = nil
        hosting?.rootView = AnyView(EmptyView())
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        Self.live += 1
    }

    required init?(coder: NSCoder) { fatalError("TranscriptCell is created in code") }

    deinit { Self.live -= 1 }
}

/// Reports when its SwiftUI content changes its own height, such as a tool block the reader expands or an image that finishes loading.
final class TranscriptHostingView: NSHostingView<AnyView> {
    var onHeightInvalidated: (() -> Void)?

    required init(rootView: AnyView) {
        super.init(rootView: rootView)
        if #available(macOS 13.3, *) { safeAreaRegions = [] }
    }

    @MainActor @preconcurrency required dynamic init?(coder: NSCoder) { fatalError("created in code") }

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        onHeightInvalidated?()
    }
}

/// The content of one row: the column of the chat, at the width the table gives it.
private struct TranscriptRowRoot: View {
    let content: AnyView
    let width: CGFloat
    let environment: TranscriptEnvironment

    var body: some View {
        content
            .frame(maxWidth: ChatView.columnWidth)
            .padding(.horizontal, 14)
            .frame(width: width, alignment: .top)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.textScale, environment.textScale)
            .environment(\.petAvatar, environment.avatar)
    }
}

@MainActor
final class TranscriptCoordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let scroll = NSScrollView()
    private let table = NSTableView()
    private var entries: [TranscriptEntry] = []
    private var ids: [AnyHashable] = []
    private var index: [AnyHashable: Int] = [:]

    private struct Measured { var height: CGFloat; var width: CGFloat; var version: Int; var at = CACurrentMediaTime() }
    /// The last measured height of each row, at the width it was measured. Another width or a newer version makes it an estimate.
    private var measured: [AnyHashable: Measured] = [:]
    /// Counts the changes of a row's content, so a height measured for older content is not taken for the current one.
    private var versions: [AnyHashable: Int] = [:]
    /// The height the table was last told for each row.
    private var reported: [AnyHashable: CGFloat] = [:]
    private var environment = TranscriptEnvironment()
    private var insets = EdgeInsets()
    private let scratch = TranscriptHostingView(rootView: AnyView(EmptyView()))

    private var activity = ScrollActivity()
    private var isPinned: () -> Bool = { true }
    private var onMetrics: (ScrollMetrics, Bool) -> Void = { _, _ in }
    private var lastMetrics: ScrollMetrics?
    private var lastWidth: CGFloat = 0
    private var snapshot: Anchor?
    /// True while the coordinator lays out the table itself. Internal so a test can hold a layout open.
    var settling = false
    private var blankGuard = BlankViewportGuard()
    private var remeasure: Set<AnyHashable> = []
    private var remeasureScheduled = false
    /// How often a row's change was held back by the window since its height last came out unchanged. Caps the retries.
    private var deferrals: [AnyHashable: Int] = [:]
    private var target: (id: AnyHashable, anchor: TranscriptAnchor, until: Date)?
    private var resizeEnd: DispatchWorkItem?
    private var resizing = false
    /// Above zero while the coordinator itself moves the offset. Any other change of the offset is the reader scrolling.
    private var programmaticDepth = 0
    private var lastOffset: CGFloat = 0
    private var observers: [NSObjectProtocol] = []

    /// Rows are measured this many viewports ahead of the visible area, so a scroll finds their real heights.
    private static let lookahead: CGFloat = 1
    /// A change that lands within this many seconds of a measurement of the row is measured again once the window passes.
    /// At most `maxDeferrals` times in a row, so a row that never settles cannot keep the table re-measuring.
    private static let remeasureWindow: TimeInterval = 0.05
    private static let maxDeferrals = 3

    private struct Anchor { var id: AnyHashable; var offset: CGFloat }

    override init() {
        super.init()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("transcript"))
        column.resizingMask = .autoresizingMask
        column.minWidth = 0
        column.maxWidth = 100_000
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.rowSizeStyle = .custom
        table.selectionHighlightStyle = .none
        table.intercellSpacing = NSSize(width: 0, height: 10)
        table.backgroundColor = .clear
        table.gridStyleMask = []
        table.focusRingType = .none
        table.allowsColumnSelection = false
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.verticalScrollElasticity = .allowed
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        table.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.viewportChanged() }
        })
        // A resize changes the clip view's frame. Its bounds notification does not always come with it, and a width that
        // nobody noticed leaves the rows wrapped at the old width.
        observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: scroll.contentView, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.viewportChanged() }
        })
        observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: table, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.tableFrameChanged() }
        })
        scratch.sizingOptions = .intrinsicContentSize
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    var liveRowViews: Int { TranscriptCell.live }

    // MARK: Updates from SwiftUI

    func update(_ list: TranscriptList) {
        activity = list.activity
        isPinned = list.isPinned
        onMetrics = list.onMetrics
        let envChanged = list.environment != environment
        environment = list.environment
        let insetsChanged = setInsets(list.insets)
        let changed = applyEntries(list, forceRows: envChanged)
        if envChanged { measured.removeAll() }
        // SwiftUI calls this after every change of the chat view, such as a scroll. With nothing new there is nothing to lay out.
        guard changed || envChanged || insetsChanged else { return }
        settle(keepEnd: insetsChanged ? isPinned() : nil)
    }

    private func setInsets(_ new: EdgeInsets) -> Bool {
        guard new.top != insets.top || new.bottom != insets.bottom else { return false }
        insets = new
        // 14 points of air above the first row and below the last, as the stack's padding was.
        let value = NSEdgeInsets(top: new.top + 14, left: 0, bottom: new.bottom + 14, right: 0)
        scroll.contentInsets = value
        // The scroller is already inset by `contentInsets`. A negative scroller inset takes back the 14 points of air, so the
        // track starts under the header and ends above the composer instead of being inset twice.
        scroll.scrollerInsets = NSEdgeInsets(top: -14, left: 0, bottom: -14, right: 0)
        return true
    }

    /// Returns whether a row was added, removed or changed.
    @discardableResult
    private func applyEntries(_ list: TranscriptList, forceRows: Bool) -> Bool {
        let trusted = list.base == appliedGeneration && list.sharedPrefix <= entries.count && !forceRows
        let prefix = trusted ? list.sharedPrefix : 0
        let newTail = trusted ? list.tail : list.fullEntries()
        appliedGeneration = list.generation
        let anchor = captureAnchor()
        let oldTailIDs = Array(ids[prefix...])
        let newTailIDs = newTail.map(\.id)
        var changed: [Int] = []
        var structural = false
        if newTailIDs == oldTailIDs {
            for k in newTail.indices where forceRows || newTail[k].key == nil || newTail[k].key != entries[prefix + k].key { changed.append(prefix + k) }
            entries.replaceSubrange(prefix..., with: newTail)
        } else {
            structural = true
            let oldByID = Dictionary(uniqueKeysWithValues: zip(oldTailIDs, entries[prefix...]))
            let difference = newTailIDs.difference(from: oldTailIDs)
            entries.replaceSubrange(prefix..., with: newTail)
            ids.replaceSubrange(prefix..., with: newTailIDs)
            for id in oldTailIDs { index[id] = nil }
            for (k, id) in newTailIDs.enumerated() { index[id] = prefix + k }
            if difference.count > 300 {
                table.reloadData()
            } else {
                var removed = IndexSet(), inserted = IndexSet()
                for change in difference {
                    switch change {
                    case .remove(let offset, _, _): removed.insert(prefix + offset)
                    case .insert(let offset, _, _): inserted.insert(prefix + offset)
                    }
                }
                withoutAnimation {
                    table.beginUpdates()
                    table.removeRows(at: removed, withAnimation: [])
                    table.insertRows(at: inserted, withAnimation: [])
                    table.endUpdates()
                }
            }
            for k in newTail.indices where forceRows || newTail[k].key == nil || oldByID[newTail[k].id].map({ $0.key != newTail[k].key }) ?? false {
                changed.append(prefix + k)
            }
            let live = Set(newTailIDs)
            for id in oldTailIDs where !live.contains(id) {
                measured[id] = nil
                versions[id] = nil
                reported[id] = nil
            }
        }
        for row in changed { versions[ids[row], default: 0] += 1 }
        if let anchor, !isPinned() { pendingAnchor = anchor }
        for row in changed { refreshCell(row) }
        return !changed.isEmpty || structural
    }

    private var appliedGeneration = -1

    private var pendingAnchor: Anchor?

    // MARK: Table data

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard entries.indices.contains(row) else { return 20 }
        let height = height(of: row)
        reported[entries[row].id] = height
        return height
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard entries.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: TranscriptCell.identifier, owner: nil) as? TranscriptCell) ?? TranscriptCell(frame: .zero)
        // The table asks for a view of every row it passes while it resolves the heights of a long thread. Most of them are gone
        // again when the offset is put right, so they stay empty until `fillVisibleCells` shows the rows that are in the viewport.
        if resolvingHeights > 0 {
            cell.clear()
            return cell
        }
        configure(cell, row: row)
        return cell
    }

    private func configure(_ cell: TranscriptCell, row: Int) {
        cell.host.onHeightInvalidated = { [weak self, weak cell] in
            guard let self, let id = cell?.rowID else { return }
            MainActor.assumeIsolated { self.heightMayHaveChanged(id) }
        }
        show(entries[row], in: cell)
    }

    /// Above zero while the table resolves row heights for a change of height we told it. See `viewFor`.
    var resolvingHeights = 0

    /// Tells the table that rows changed their height.
    private func noteHeights(_ rows: IndexSet) {
        resolvingHeights += 1
        withoutAnimation {
            defer { resolvingHeights -= 1 }
            table.noteHeightOfRows(withIndexesChanged: rows)
        }
        fillVisibleCells()
    }

    func fillVisibleCells() {
        let range = table.rows(in: scroll.contentView.bounds)
        guard range.length > 0 else { return }
        for row in range.location..<(range.location + range.length) where entries.indices.contains(row) {
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TranscriptCell, cell.rowID != entries[row].id else { continue }
            configure(cell, row: row)
        }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = NSTableRowView()
        view.isEmphasized = false
        return view
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    private var contentHeight: CGFloat { table.frame.height }

    private var width: CGFloat { max(0, scroll.contentView.bounds.width) }

    private func height(of row: Int) -> CGFloat {
        let entry = entries[row]
        if let m = measured[entry.id], m.width == width, m.version == versions[entry.id, default: 0] { return m.height }
        if let m = measured[entry.id] { return m.height }
        return estimate(entry)
    }

    private func estimate(_ entry: TranscriptEntry) -> CGFloat {
        let text = max(120, min(width, ChatView.columnWidth + 28) - 28 - 24)
        let lines = ceil(CGFloat(entry.characters) * 7 * environment.textScale / text)
        return entry.fixedHeight + lines * 17 * environment.textScale
    }

    // MARK: Cells

    private func show(_ entry: TranscriptEntry, in cell: TranscriptCell) {
        cell.rowID = entry.id
        cell.host.rootView = AnyView(TranscriptRowRoot(content: entry.content(), width: width, environment: environment))
    }

    private func refreshCell(_ row: Int) {
        guard entries.indices.contains(row), let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TranscriptCell else { return }
        show(entries[row], in: cell)
    }

    private func heightMayHaveChanged(_ id: AnyHashable) {
        remeasure.insert(id)
        scheduleRemeasure(after: 0)
    }

    private func scheduleRemeasure(after delay: TimeInterval) {
        guard !remeasureScheduled else { return }
        remeasureScheduled = true
        let run: @Sendable () -> Void = { [weak self] in
            MainActor.assumeIsolated { self?.flushRemeasure() } // both branches below run this on DispatchQueue.main
        }
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: run)
        } else {
            DispatchQueue.main.async(execute: run)
        }
    }

    /// Measures the rows whose content changed their height. A row that cannot be measured yet stays queued and is tried
    /// again, so the last change of a row is never lost.
    private func flushRemeasure() {
        remeasureScheduled = false
        guard width > 0 else { remeasure = []; return }
        // Our own layout is running. It ends in the same turn of the run loop, so try again right after.
        if settling {
            scheduleRemeasure(after: 0.01)
            return
        }
        let ids = remeasure
        remeasure = []
        var changedRows = IndexSet()
        var retryAfter: TimeInterval = 0
        for id in ids {
            guard let row = index[id],
                  let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TranscriptCell, cell.rowID == id else { continue }
            // The invalidation that follows our own measuring or update of the row says nothing new. A change that lands in
            // this window is measured once the window has passed. Our own measuring then finds the same height and stops.
            if let last = measured[id] {
                let age = CACurrentMediaTime() - last.at
                if age < Self.remeasureWindow, deferrals[id, default: 0] < Self.maxDeferrals {
                    deferrals[id, default: 0] += 1
                    remeasure.insert(id)
                    retryAfter = max(retryAfter, Self.remeasureWindow - age + 0.005)
                    continue
                }
            }
            let height = max(1, ceil(cell.host.intrinsicContentSize.height))
            measured[id] = Measured(height: height, width: width, version: versions[id, default: 0])
            if abs(height - (reported[id] ?? -1)) > 0.5 { changedRows.insert(row) } else { deferrals[id] = nil }
        }
        if !remeasure.isEmpty { scheduleRemeasure(after: retryAfter) }
        guard !changedRows.isEmpty else { return }
        settling = true
        let anchor = snapshot
        noteHeights(changedRows)
        settleLayout()
        if isPinned() {
            setOffset(contentHeight + scroll.contentInsets.bottom - scroll.contentView.bounds.height)
        } else if let anchor {
            restore(anchor)
        }
        settling = false
        snapshot = captureAnchor()
        reportMetrics(userDriven: false)
    }

    // MARK: Measuring

    /// The height of the row as SwiftUI lays it out at the table's width.
    private func measure(_ row: Int) -> CGFloat {
        let entry = entries[row]
        let id = entry.id
        let rowWidth = width
        let cellHeight: CGFloat
        if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TranscriptCell, cell.rowID == id {
            cellHeight = cell.host.intrinsicContentSize.height
        } else {
            scratch.rootView = AnyView(TranscriptRowRoot(content: entry.content(), width: rowWidth, environment: environment))
            cellHeight = scratch.intrinsicContentSize.height
        }
        let height = max(1, ceil(cellHeight))
        measured[id] = Measured(height: height, width: rowWidth, version: versions[id, default: 0])
        return height
    }

    private func needsMeasuring(_ row: Int) -> Bool {
        let id = entries[row].id
        guard let m = measured[id] else { return true }
        return m.width != width || m.version != versions[id, default: 0]
    }

    /// Measures the unmeasured rows in and around the viewport and tells the table the heights that changed.
    /// Returns whether any height changed.
    @discardableResult
    private func measureAround() -> Bool {
        guard width > 0, !entries.isEmpty else { return false }
        var any = false
        for _ in 0..<3 {
            let visible = scroll.contentView.bounds
            let reach = visible.height * Self.lookahead
            let rect = NSRect(x: 0, y: visible.minY - reach, width: max(1, visible.width), height: visible.height + 2 * reach)
            let range = table.rows(in: rect)
            guard range.length > 0 else { break }
            var changedRows = IndexSet()
            for row in range.location..<(range.location + range.length) where entries.indices.contains(row) && needsMeasuring(row) {
                let id = entries[row].id
                let new = measure(row)
                if abs(new - (reported[id] ?? -1)) > 0.5 { changedRows.insert(row) }
            }
            guard !changedRows.isEmpty else { break }
            any = true
            noteHeights(changedRows)
        }
        return any
    }

    // MARK: Position

    private func captureAnchor() -> Anchor? {
        guard !entries.isEmpty, width > 0 else { return nil }
        let top = scroll.contentView.bounds.minY + scroll.contentInsets.top
        let row = table.row(at: NSPoint(x: 1, y: max(0, top)))
        guard row >= 0, entries.indices.contains(row) else { return nil }
        return Anchor(id: entries[row].id, offset: table.rect(ofRow: row).minY - top)
    }

    private func restore(_ anchor: Anchor) {
        guard let row = index[anchor.id] else { return }
        let top = table.rect(ofRow: row).minY - anchor.offset
        setOffset(top - scroll.contentInsets.top)
    }

    private func setOffset(_ y: CGFloat) {
        let clip = scroll.contentView
        let clamped = clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: y), size: clip.bounds.size)).origin
        guard abs(clamped.y - clip.bounds.minY) > 0.01 else { return }
        activity.noteProgrammaticScroll()
        programmaticDepth += 1
        clip.scroll(to: clamped)
        scroll.reflectScrolledClipView(clip)
        programmaticDepth -= 1
        lastOffset = clip.bounds.minY
        // The offset moved after the table resolved heights, so rows that came into the viewport may hold an empty cell.
        fillVisibleCells()
    }

    func scrollToEnd() {
        settleLayout()
        let clip = scroll.contentView
        setOffset(table.frame.height + scroll.contentInsets.bottom - clip.bounds.height)
        // Rows near the end may have estimated heights; measure them and land on the true end.
        if measureAround() {
            settleLayout()
            setOffset(table.frame.height + scroll.contentInsets.bottom - clip.bounds.height)
        }
    }

    /// Scrolls the row to the top of the viewport or its middle. Returns false when the row is not in the table.
    @discardableResult
    func scroll(to id: AnyHashable, anchor: TranscriptAnchor) -> Bool {
        guard index[id] != nil else { return false }
        target = (id, anchor, Date().addingTimeInterval(0.6))
        place(target!)
        return true
    }

    private func place(_ target: (id: AnyHashable, anchor: TranscriptAnchor, until: Date)) {
        guard let row = index[target.id] else { return }
        settleLayout()
        for _ in 0..<3 {
            let rect = table.rect(ofRow: row)
            let viewport = scroll.contentView.bounds.height - scroll.contentInsets.top - scroll.contentInsets.bottom
            let y: CGFloat
            switch target.anchor {
            case .top: y = rect.minY - scroll.contentInsets.top
            case .center: y = rect.midY - viewport / 2 - scroll.contentInsets.top
            }
            setOffset(y)
            guard measureAround() else { break }
            settleLayout()
        }
    }

    /// Brings the table's frame up to the row heights, so a scroll to the end lands on the real end. Cells lay out later, once.
    private func settleLayout() {
        withoutAnimation { table.tile() }
    }

    var topRowID: AnyHashable? {
        guard !entries.isEmpty else { return nil }
        let top = scroll.contentView.bounds.minY + scroll.contentInsets.top
        let row = table.row(at: NSPoint(x: 1, y: max(0, top)))
        return entries.indices.contains(row) ? entries[row].id : nil
    }

    var visibleRowIDs: [AnyHashable] {
        let range = table.rows(in: scroll.contentView.bounds)
        guard range.length > 0 else { return [] }
        return (range.location..<(range.location + range.length)).compactMap { entries.indices.contains($0) ? entries[$0].id : nil }
    }

    /// Measures what the viewport needs, then puts the reader back: at the end while following, on the target row after a
    /// jump, and otherwise on the row they were looking at.
    private func settle(keepEnd: Bool?) {
        guard !settling else { return }
        settling = true
        defer { settling = false }
        let wasPinned = keepEnd ?? isPinned()
        let anchor = pendingAnchor ?? snapshot
        pendingAnchor = nil
        if width > 0 && abs(width - lastWidth) > 0.5 { table.sizeLastColumnToFit() }
        measureAround()
        settleLayout()
        if wasPinned {
            setOffset(table.frame.height + scroll.contentInsets.bottom - scroll.contentView.bounds.height)
            if measureAround() {
                settleLayout()
                setOffset(table.frame.height + scroll.contentInsets.bottom - scroll.contentView.bounds.height)
            }
        } else if let target, Date() < target.until {
            place(target)
        } else if let anchor {
            restore(anchor)
            measureAround()
        }
        repairIfBlank()
        snapshot = captureAnchor()
        publishTopRow()
        reportMetrics(userDriven: false)
    }

    private func repairIfBlank() {
        guard !entries.isEmpty else { return }
        let visible = table.rows(in: scroll.contentView.bounds).length
        let height = table.frame.height
        let viewport = scroll.contentView.bounds.height
        let gap = height + scroll.contentInsets.bottom - scroll.contentView.bounds.maxY
        if blankGuard.shouldReanchor(visibleRows: visible, hasRows: true, contentHeight: height, viewportHeight: viewport, distanceFromBottom: gap) {
            ChatView.blankRepairsForTesting += 1
            NSLog("IronPet: chat transcript viewport was blank (content %.0f, viewport %.0f); re-anchoring", height, viewport)
            setOffset(height + scroll.contentInsets.bottom - viewport)
        }
    }

    // MARK: Scrolling and resizing

    private func viewportChanged() {
        guard !settling else { return }
        repairIfBlank()
        fillVisibleCells()
        let newWidth = width
        if abs(newWidth - lastWidth) > 0.5 {
            widthChanged(newWidth)
            return
        }
        let offset = scroll.contentView.bounds.minY
        let readerScrolled = programmaticDepth == 0 && abs(offset - lastOffset) > 0.5
        lastOffset = offset
        settling = true
        if readerScrolled { target = nil }
        // Rows near the end may still have estimated heights. Measuring them moves the end, so a reader who arrived there stays there.
        let atEnd = contentHeight + scroll.contentInsets.bottom - scroll.contentView.bounds.maxY <= CGFloat(TranscriptFollowState.bottomTolerance)
        if measureAround(), atEnd {
            settleLayout()
            setOffset(contentHeight + scroll.contentInsets.bottom - scroll.contentView.bounds.height)
        }
        settling = false
        snapshot = captureAnchor()
        lastOffset = scroll.contentView.bounds.minY
        publishTopRow()
        reportMetrics(userDriven: readerScrolled)
    }

    /// The table's height changed outside of our own layout, such as rows whose estimates were replaced by the real heights.
    /// A reader who follows the end stays on it, so the scroll bar knob and the offset agree with the real end.
    private func tableFrameChanged() {
        defer { reportMetrics(userDriven: false) }
        guard !settling, width > 0, isPinned() else { return }
        let gap = contentHeight + scroll.contentInsets.bottom - scroll.contentView.bounds.maxY
        guard gap > CGFloat(TranscriptFollowState.bottomTolerance) else { return }
        settling = true
        setOffset(contentHeight + scroll.contentInsets.bottom - scroll.contentView.bounds.height)
        settling = false
        snapshot = captureAnchor()
    }

    /// A width change re-wraps every row. The row that was on top stays on top and the end stays the end.
    private func widthChanged(_ newWidth: CGFloat) {
        let first = lastWidth == 0
        let anchor = snapshot
        let wasPinned = first || isPinned()
        lastWidth = newWidth
        guard newWidth > 0 else { return }
        resizing = true
        settling = true
        table.sizeLastColumnToFit()
        noteHeights(IndexSet(integersIn: 0..<entries.count))
        visibleCells().forEach { cell in
            if let id = cell.rowID, let row = index[id] { show(entries[row], in: cell) }
        }
        measureAround()
        settleLayout()
        if wasPinned {
            setOffset(table.frame.height + scroll.contentInsets.bottom - scroll.contentView.bounds.height)
            // The rows at the end still have estimated heights. The bounds change above does not measure them while `settling`
            // is set, so measure them here and land on the real end.
            if measureAround() {
                settleLayout()
                setOffset(table.frame.height + scroll.contentInsets.bottom - scroll.contentView.bounds.height)
            }
        } else if let anchor {
            restore(anchor)
            // Measuring rows above the anchor moves it, so put the anchor back after they have their real heights.
            if measureAround() {
                settleLayout()
                restore(anchor)
            }
        }
        settling = false
        snapshot = captureAnchor()
        publishTopRow()
        resizeEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in self?.resizing = false }
        resizeEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: end)
        reportMetrics(userDriven: false)
    }

    private func visibleCells() -> [TranscriptCell] {
        table.subviews.flatMap { $0.subviews }.compactMap { $0 as? TranscriptCell }
    }

    private func publishTopRow() {
        ChatView.topRowForTesting = topRowID?.base as? UUID
    }

    private func reportMetrics(userDriven: Bool) {
        guard width > 0 else { return }
        let visible = scroll.contentView.bounds
        let metrics = ScrollMetrics(distanceFromBottom: contentHeight + scroll.contentInsets.bottom - visible.maxY,
                                    contentHeight: contentHeight + scroll.contentInsets.top + scroll.contentInsets.bottom,
                                    viewportHeight: visible.height)
        guard metrics != lastMetrics || userDriven else { return }
        lastMetrics = metrics
        let user = userDriven && !resizing
        // SwiftUI may be mid-layout here; writing state now would invalidate that layout again.
        DispatchQueue.main.async { [weak self] in self?.onMetrics(metrics, user) }
    }

    private func withoutAnimation(_ body: () -> Void) {
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        NSAnimationContext.current.allowsImplicitAnimation = false
        body()
        NSAnimationContext.endGrouping()
    }
}
