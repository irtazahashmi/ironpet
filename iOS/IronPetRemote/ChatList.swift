import IronPetKit
import SwiftUI
import UIKit

/// How the owner of a `ChatList` scrolls it and reads its follow state. The list owns the scroll view, so SwiftUI cannot use a proxy.
@MainActor
final class ChatListHandle {
    fileprivate var scrollToBottom: (() -> Void)?
    fileprivate var scrollToRow: ((String) -> Void)?
    fileprivate weak var scrollView: UIScrollView?
    /// Whether the list follows new content, and whether it offers "Jump to latest". The list updates it as the reader scrolls.
    var follow = TranscriptFollowState()

    func scrollToEnd() { scrollToBottom?() }
    func scroll(toRow id: String) { scrollToRow?(id) }
    /// The scroll view the list draws with, for tests.
    var scrollViewForTests: UIScrollView? { scrollView }

    /// The offset that shows the end of the content.
    static func bottomOffset(of scrollView: UIScrollView) -> CGFloat {
        let inset = scrollView.adjustedContentInset
        return max(-inset.top, scrollView.contentSize.height - scrollView.bounds.height + inset.bottom)
    }
}

/// A list of rows that builds a view only for the rows on screen and a small buffer, however many rows it holds.
///
/// It is a `UITableView` that owns the height of every row, the way the Mac's `TranscriptList` does. A row is measured at the width of
/// the table before it is drawn, with the same SwiftUI view that draws it, so a row is never shorter than its content. The cells do not
/// size themselves and there are no estimates for the rows on screen. The rows around the screen are measured ahead of scrolling, and the
/// list keeps the first visible row where it was when a row above it changes height or older rows go in above.
struct ChatList<Row: Identifiable & Equatable, Content: View>: UIViewControllerRepresentable where Row.ID == String {
    let rows: [Row]
    /// Everything the row views read apart from the row. When it changes, the rows are measured and made again.
    let context: AnyHashable
    let handle: ChatListHandle
    var accessibilityID: String
    /// False while the transcript must stay where the reader put it, for example during a search.
    var followsEnd = true
    /// The top of a bar that floats over the bottom of the list, in window coordinates. The list stops short of it at its end.
    var obscuredFromY: CGFloat?
    /// Rows the list never keeps in place when rows go in above, such as the spinner row of an older page.
    var movingRows: Set<String> = []
    /// Called when a row is about to show. The row of an older page uses it to load the page.
    var onWillShow: (String) -> Void = { _ in }
    /// Called when `pinned` or `newBelow` changed because the reader scrolled.
    var onFollowChange: (TranscriptFollowState) -> Void = { _ in }
    @ViewBuilder let content: (Row) -> Content

    func makeUIViewController(context: Context) -> ChatListController<Row, Content> {
        let controller = ChatListController<Row, Content>(handle: handle)
        controller.tableView.accessibilityIdentifier = accessibilityID
        return controller
    }

    func updateUIViewController(_ controller: ChatListController<Row, Content>, context environment: Context) {
        controller.onWillShow = onWillShow
        controller.movingRows = movingRows
        controller.obscuredFromY = obscuredFromY
        controller.onFollowChange = onFollowChange
        controller.followsEnd = followsEnd
        controller.update(rows: rows, context: context, environment: environment.environment, content: content)
    }
}

/// A table cell that shows one row in a hosting controller. The controller takes no safe area: a row under the status bar or the composer
/// is laid out like one in the middle of the list, and its height does not change while the reader scrolls it past a bar.
private final class ChatRowCell: UITableViewCell {
    let host = UIHostingController(rootView: AnyView(EmptyView()))

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.frame = contentView.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(host.view)
        insetsLayoutMarginsFromSafeArea = false
        contentView.insetsLayoutMarginsFromSafeArea = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// A table that lets its owner measure rows before it lays them out, and tells it after each layout.
private final class ChatTableView: UITableView {
    var willLayout: (() -> Void)?
    var didLayout: (() -> Void)?
    /// Called after a VoiceOver page scroll moved the offset, so the owner can treat it as the reader's own scroll.
    var didPageScroll: (() -> Void)?

    /// A table lists every row in its accessibility tree, built or not: a chat of 300 messages gave XCUI 2296 elements, and one query
    /// took 13 s. The collection view this list replaces listed only the cells it had built (154 elements, 0.08 s), and so does this
    /// table now. A reader moves on past the last cell by scrolling, which the scroll view does for VoiceOver, and the next cells join
    /// the list as they scroll in.
    private var exposedCells: [UITableViewCell] { (indexPathsForVisibleRows ?? []).sorted().compactMap { cellForRow(at: $0) } }
    override func accessibilityElementCount() -> Int { exposedCells.count }
    override func accessibilityElement(at index: Int) -> Any? {
        let cells = exposedCells
        return cells.indices.contains(index) ? cells[index] : nil
    }
    override func index(ofAccessibilityElement element: Any) -> Int {
        guard let cell = element as? UITableViewCell else { return NSNotFound }
        return exposedCells.firstIndex(of: cell) ?? NSNotFound
    }

    /// VoiceOver scrolls a page when the reader moves past the last cell it lists. `down` shows the rows below and `up` the rows above.
    /// It answers false at an end, where there is nothing more to show.
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        let page = bounds.height - adjustedContentInset.top - adjustedContentInset.bottom
        let top = -adjustedContentInset.top
        let bottom = max(contentSize.height - bounds.height + adjustedContentInset.bottom, top)
        let target: CGFloat
        switch direction {
        case .down: target = min(contentOffset.y + page * 0.9, bottom)
        case .up: target = max(contentOffset.y - page * 0.9, top)
        default: return false
        }
        guard abs(target - contentOffset.y) > 0.5 else { return false }
        setContentOffset(CGPoint(x: contentOffset.x, y: target), animated: false)
        didPageScroll?()
        UIAccessibility.post(notification: .pageScrolled, argument: nil)
        return true
    }

    override func layoutSubviews() {
        willLayout?()
        super.layoutSubviews()
        didLayout?()
    }
}

final class ChatListController<Row: Identifiable & Equatable, Content: View>: UIViewController, UITableViewDataSource, UITableViewDelegate, UIGestureRecognizerDelegate where Row.ID == String {
    /// The space under every row. The row's height includes it.
    static var gap: CGFloat { 10 }
    private static var edge: CGFloat { 8 }
    private static var sideMargin: CGFloat { 16 }

    private let table = ChatTableView(frame: .zero, style: .plain)
    var tableView: UITableView { table }
    private let handle: ChatListHandle
    var onWillShow: (String) -> Void = { _ in }
    var movingRows: Set<String> = []
    var obscuredFromY: CGFloat? {
        didSet {
            guard obscuredFromY != oldValue else { return }
            applyInsets()
            applyEdgeEffect()
            view.setNeedsLayout()
        }
    }
    var onFollowChange: (TranscriptFollowState) -> Void = { _ in }
    var followsEnd = true
    var safeInsets = UIEdgeInsets.zero {
        didSet { if safeInsets != oldValue { applyInsets() } }
    }

    /// The extra space above a chat shorter than the screen, which puts it at the bottom.
    private var shortContentInset: CGFloat = 0

    private var rowsByID: [String: Row] = [:]
    private var order: [String] = []
    private var index: [String: Int] = [:]
    /// The measured height of each row, with the gap under it. A row that was not measured yet has the estimate.
    private var heights: [String: CGFloat] = [:]
    private var context: AnyHashable?
    private var environment = EnvironmentValues()
    private var content: ((Row) -> Content)?
    /// Measures a row: the same view the cell shows, sized at the width of the cell's content.
    private let sizing = UIHostingController(rootView: AnyView(EmptyView()))
    private var measuredWidth: CGFloat = 0
    private var measuring = false
    private var aheadScheduled = false
    private var settingUp = false
    private var pendingFits: Set<Double> = []
    private var published = TranscriptFollowState()
    private var lastContentHeight: CGFloat = 0
    private var lastViewportHeight: CGFloat = 0
    private var pendingRow: String?
    private var waiting: (() -> Void)?

    init(handle: ChatListHandle) {
        self.handle = handle
        super.init(nibName: nil, bundle: nil)
        handle.scrollToBottom = { [weak self] in self?.scrollToEnd() }
        handle.scrollToRow = { [weak self] id in self?.scroll(toRow: id) }
        handle.scrollView = table
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.allowsSelection = false
        let tap = UITapGestureRecognizer(target: self, action: #selector(tableTapped))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        table.addGestureRecognizer(tap)
        table.estimatedRowHeight = 0
        table.estimatedSectionHeaderHeight = 0
        table.estimatedSectionFooterHeight = 0
        table.sectionHeaderHeight = 0
        table.sectionFooterHeight = 0
        table.keyboardDismissMode = .interactive
        table.alwaysBounceVertical = true
        table.contentInsetAdjustmentBehavior = .never
        table.showsHorizontalScrollIndicator = false
        // The host that measures sits in the window, hidden, so it has the screen's scale. Text measured without a window rounds its line
        // heights to whole points and comes out shorter than the same text drawn on a screen. Rows take no safe area, wherever they are.
        sizing.safeAreaRegions = []
        sizing.view.backgroundColor = .clear
        sizing.view.isHidden = true
        addChild(sizing)
        view.addSubview(sizing.view)
        sizing.didMove(toParent: self)
        table.translatesAutoresizingMaskIntoConstraints = false
        table.dataSource = self
        table.delegate = self
        table.register(ChatRowCell.self, forCellReuseIdentifier: "row")
        table.willLayout = { [weak self] in self?.willLayout() }
        table.didLayout = { [weak self] in self?.didLayout() }
        table.didPageScroll = { [weak self] in self?.measure(userDriven: true) }
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.topAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        applyEdgeEffect()
    }

    /// Softens the bottom edge only while a bar floats over the list, so lists without one keep the system default.
    private func applyEdgeEffect() {
        #if compiler(>=6.2)
        if #available(iOS 26, *) { table.bottomEdgeEffect.style = obscuredFromY == nil ? .automatic : .soft }
        #endif
    }

    // MARK: Updating

    func update(rows: [Row], context newContext: AnyHashable, environment newEnvironment: EnvironmentValues, content newContent: @escaping (Row) -> Content) {
        loadViewIfNeeded()
        // Rows measured before the list has its width are measured at the wrong one, so the first rows wait for it.
        if table.bounds.width <= 0 {
            waiting = { [weak self] in self?.update(rows: rows, context: newContext, environment: newEnvironment, content: newContent) }
            return
        }
        waiting = nil
        let contextChanged = context != newContext || environment.dynamicTypeSize != newEnvironment.dynamicTypeSize || environment.colorScheme != newEnvironment.colorScheme
        context = newContext
        environment = newEnvironment
        content = newContent

        let newByID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let newOrder = rows.map(\.id)
        let structural = newOrder != order
        let wasEmpty = order.isEmpty
        let changed = newOrder.filter { id in
            guard let old = rowsByID[id], let new = newByID[id] else { return false }
            return old != new
        }
        let following = handle.follow.pinned && followsEnd
        let anchor = (!wasEmpty && !following) ? captureAnchor(changed: Set(changed)) : nil
        let visibleBefore = Set(visibleIDs())
        if contextChanged { heights.removeAll() }
        for id in changed { heights[id] = nil }
        rowsByID = newByID
        guard structural || !changed.isEmpty || contextChanged else { return }

        if wasEmpty { settingUp = true }
        order = newOrder
        index = Dictionary(newOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        heights = heights.filter { newByID[$0.key] != nil }
        // A row on screen that changed is measured now, so it is never drawn at an estimate.
        let width = contentWidth
        for id in changed where visibleBefore.contains(id) && heights[id] == nil { heights[id] = measure(id, width: width) }
        if contextChanged { for id in visibleBefore where newByID[id] != nil && heights[id] == nil { heights[id] = measure(id, width: width) } }
        if structural || contextChanged {
            table.reloadData()
        } else {
            let paths = changed.compactMap { id in index[id].map { IndexPath(row: $0, section: 0) } }.filter { table.indexPathsForVisibleRows?.contains($0) == true }
            // A built cell shows the new row in its own host, so a streamed reply makes no new cell, host and observers per update.
            var rebuilt: [IndexPath] = []
            for path in paths {
                if let cell = table.cellForRow(at: path) as? ChatRowCell, let row = rowsByID[order[path.row]] { cell.host.rootView = cellContent(row) } else { rebuilt.append(path) }
            }
            UIView.performWithoutAnimation {
                if !rebuilt.isEmpty { table.reloadRows(at: rebuilt, with: .none) }
                table.beginUpdates()
                table.endUpdates()
            }
        }
        if let anchor {
            restore(anchor)
            // A visible row that is new in this update has no height yet. It is measured now and the place restored again, so the
            // rows around the anchor are not estimates when `measureNear` keeps the first visible row.
            let unmeasured = visibleIDs().filter { heights[$0] == nil }
            if !unmeasured.isEmpty {
                for id in unmeasured { heights[id] = measure(id, width: width) }
                UIView.performWithoutAnimation { table.beginUpdates(); table.endUpdates() }
                restore(anchor)
            }
        }
        measureNear()
        if wasEmpty && !order.isEmpty {
            scrollToEnd()
            settingUp = false
            scheduleFit(after: [0.3, 1.2])
            // The rows now on screen report that they show.
            for path in table.indexPathsForVisibleRows ?? [] where order.indices.contains(path.row) { onWillShow(order[path.row]) }
        }
        if structural, following, !wasEmpty { scrollToEnd() }
        if let id = pendingRow, index[id] != nil {
            pendingRow = nil
            scroll(toRow: id)
        }
    }

    private func visibleIDs() -> [String] {
        (table.indexPathsForVisibleRows ?? []).compactMap { order.indices.contains($0.row) ? order[$0.row] : nil }
    }

    // MARK: Table

    func numberOfSections(in tableView: UITableView) -> Int { 1 }
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { order.count }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        guard order.indices.contains(indexPath.row) else { return 0 }
        return heights[order[indexPath.row]] ?? estimate
    }

    /// What a row that was not measured yet is taken to be: the average of the rows that were.
    private var estimate: CGFloat {
        heights.isEmpty ? 90 : heights.values.reduce(0, +) / CGFloat(heights.count)
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath) as? ChatRowCell else { return UITableViewCell() }
        cell.backgroundColor = .clear
        cell.selectionStyle = .none
        releaseOrphanedHosts()
        if cell.host.parent == nil {
            addChild(cell.host)
            cell.host.didMove(toParent: self)
        }
        if order.indices.contains(indexPath.row), let row = rowsByID[order[indexPath.row]] {
            // fixedSize keeps the height the content wants whatever the cell proposes, so the live cell can be asked for it (`fitVisibleRows`).
            cell.host.rootView = cellContent(row)
        }
        return cell
    }

    /// A host stays a child of the list for as long as the list keeps it there, and the list is the only thing that does. When the table
    /// drops a cell (`reloadRows` and `reloadData` make new ones), the cell's view tree goes and its host stays in `children` with its
    /// views, its observers and the last row it showed. A streamed reply made one per update (issue 1192: 1769 hosts after 2000 updates,
    /// each with four notification observers, until the registrar failed). A host whose view has left its cell is let go here.
    private func releaseOrphanedHosts() {
        for child in children where child !== sizing && child.viewIfLoaded?.superview == nil {
            child.willMove(toParent: nil)
            child.removeFromParent()
        }
    }

    /// A row can change its own height, for example when a notice expands on a tap. SwiftUI does that a moment after the tap, so the cells
    /// on screen are asked for the height their content wants then, and the list takes it when it differs from the one it has.
    @objc private func tableTapped(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended else { return }
        scheduleFit(after: [0.15, 0.5])
    }

    /// Timed re-fit. A row can change its height after the list measured it: a notice expands on a tap, an image or a diagram loads, a
    /// placeholder turns into the picture. The row does not tell the list, so the list asks the cells on screen for the height their
    /// content wants a moment after the events that cause it (a tap, a new cell, the end of a scroll, the end of the first layout).
    /// This is a known weakness: the correction arrives late, and a row event that reports the size itself (`onGeometryChange`) is the
    /// better design. It was tried and moved the list in ways the UI tests caught (a jump after a page of older rows went in, a tap
    /// that missed after a late correction), so it is left as a follow-up. Calls that land while a check is waiting join it, so a
    /// screenful of new cells costs one pass.
    private func scheduleFit(after delays: [Double]) {
        for delay in delays where !pendingFits.contains(delay) {
            pendingFits.insert(delay)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.pendingFits.remove(delay)
                self?.fitVisibleRows()
            }
        }
    }

    /// The cells on screen are asked for the height their content wants.
    private func fitVisibleRows() {
        guard !settingUp, !measuring, table.bounds.width > 0 else { return }
        var corrections: [String: CGFloat] = [:]
        for path in table.indexPathsForVisibleRows ?? [] where order.indices.contains(path.row) {
            guard let cell = table.cellForRow(at: path) as? ChatRowCell else { continue }
            let id = order[path.row]
            let size = CGSize(width: cell.bounds.width, height: UIView.layoutFittingCompressedSize.height)
            let wanted = ceil(cell.host.view.systemLayoutSizeFitting(size, withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height)
            if wanted > Self.gap, let known = heights[id], abs(wanted - known) > 0.5 { corrections[id] = wanted }
        }
        apply(corrections)
    }

    /// Takes new heights for rows and keeps the first visible row where it is.
    private func apply(_ corrections: [String: CGFloat]) {
        let changed = corrections.filter { id, wanted in rowsByID[id] != nil && heights[id].map { abs(wanted - $0) > 0.5 } ?? false }
        guard !changed.isEmpty else { return }
        let anchor = captureAnchor()
        for (id, wanted) in changed { heights[id] = wanted }
        UIView.performWithoutAnimation {
            table.beginUpdates()
            table.endUpdates()
        }
        if let anchor { restore(anchor) }
    }

    private func cellContent(_ row: Row) -> AnyView {
        AnyView(rowView(row).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
    }

    /// The row's view with its side margins and the gap under it. The cell shows it and the sizing host measures it.
    private func rowView(_ row: Row) -> some View {
        content?(row).padding(.horizontal, Self.sideMargin).padding(.bottom, Self.gap)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        guard !settingUp, order.indices.contains(indexPath.row) else { return }
        let id = order[indexPath.row]
        // The row of an older page shows for a moment at the top while the list reloads and moves to its end. The reader has not
        // reached the top then, unless the whole chat fits on the screen.
        if movingRows.contains(id), handle.follow.pinned, table.contentSize.height > table.bounds.height * 1.5 { return }
        onWillShow(id)
        scheduleFit(after: [0.3])
    }

    // MARK: Measuring

    /// The width the row's view has: the table's, less the margins.
    private var contentWidth: CGFloat { max(table.bounds.width - 2 * Self.sideMargin, 1) }

    /// The height of a row at `width`, with the gap under it, in whole points. A hosting controller that is set up like the one in a cell
    /// measures it, so the answer is the height a cell on screen wants.
    private func measure(_ id: String, width: CGFloat) -> CGFloat {
        guard let row = rowsByID[id], content != nil else { return estimate }
        let cellWidth = width + 2 * Self.sideMargin
        sizing.rootView = AnyView(rowView(row).frame(width: cellWidth, alignment: .topLeading).fixedSize(horizontal: false, vertical: true))
        let size = sizing.sizeThatFits(in: CGSize(width: cellWidth, height: .greatestFiniteMagnitude))
        return ceil(size.height)
    }

    /// The rows to measure. A row measured while a finger drags the list moves the rows on screen, because the drag sets the offset
    /// again on every touch move and drops the correction. A row takes about 1 ms to measure, so a chat of up to `measureAllUpTo` rows is
    /// measured as it loads and nothing is measured under the finger. A longer one is measured from 20 screens above to 20 below.
    private static var measureAllUpTo: Int { 600 }

    private func interestRows() -> Range<Int> {
        guard !order.isEmpty else { return 0..<0 }
        if order.count <= Self.measureAllUpTo { return 0..<order.count }
        let rect = CGRect(x: 0, y: table.contentOffset.y - table.bounds.height * 20, width: table.bounds.width, height: table.bounds.height * 41)
        let paths = table.indexPathsForRows(in: rect) ?? []
        guard let first = paths.map(\.row).min(), let last = paths.map(\.row).max() else { return max(order.count - 12, 0)..<order.count }
        return first..<(last + 1)
    }

    /// Measures the rows around the screen that were not measured yet. A row that was measured has its height at the width of the table, so
    /// no row on screen is ever shorter than its content. The first visible row stays where it is while rows above it change height.
    private func measureNear() {
        guard !measuring, table.bounds.width > 0, !order.isEmpty else { return }
        measuring = true
        defer { measuring = false }
        let width = contentWidth
        if abs(width - measuredWidth) > 0.5 {
            // A turned device or a split view gives the rows another width, and every height is measured again.
            let anchor = measuredWidth == 0 ? nil : captureAnchor()
            heights.removeAll()
            measuredWidth = width
            if let anchor { table.reloadData(); restore(anchor) }
        }
        for _ in 0..<4 {
            let range = interestRows()
            var changed = false
            for row in range where heights[order[row]] == nil {
                heights[order[row]] = measure(order[row], width: width)
                changed = true
            }
            guard changed else { break }
            let anchor = settingUp ? nil : captureAnchor()
            UIView.performWithoutAnimation {
                table.beginUpdates()
                table.endUpdates()
            }
            if let anchor { restore(anchor) }
        }
        scheduleMeasuringAhead()
    }

    /// Rows per run-loop turn that `measureAhead` measures, about 30 ms.
    private static var aheadBatch: Int { 30 }

    /// A chat above `measureAllUpTo` rows is measured only near the screen, so a reader who scrolls up reaches rows nobody measured. Their
    /// heights come in while the finger drags, the offset correction that keeps the rows in place is dropped on the next touch move, and the
    /// content jumps. So while the list is idle the rest of the rows are measured too, a batch per run-loop turn, nearest the reader first.
    /// The corrections land while nothing moves the list, and a reader who drags finds the rows measured.
    private func scheduleMeasuringAhead() {
        guard order.count > Self.measureAllUpTo, !aheadScheduled, unmeasuredRowsRemain else { return }
        aheadScheduled = true
        DispatchQueue.main.async { [weak self] in self?.measureAhead() }
    }

    private var unmeasuredRowsRemain: Bool { heights.count < order.count }

    private var touchMovesList: Bool { table.isTracking || table.isDragging || table.isDecelerating }

    private func measureAhead() {
        aheadScheduled = false
        // A touch, a drag or a coast stops it. A touch that ends without a drag calls no delegate method, so it looks again shortly.
        if touchMovesList, unmeasuredRowsRemain, !aheadScheduled {
            aheadScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.measureAhead() }
            return
        }
        guard !measuring, !settingUp, table.window != nil, table.bounds.width > 0, abs(contentWidth - measuredWidth) <= 0.5 else { return }
        let topRow = table.indexPathsForVisibleRows?.map(\.row).min() ?? max(order.count - 1, 0)
        var batch: [String] = []
        var distance = 0
        while batch.count < Self.aheadBatch, distance < order.count {
            // Nearest first, above the reader before below on a tie, since the reader scrolls up.
            for row in [topRow - distance, topRow + distance] where order.indices.contains(row) && heights[order[row]] == nil && batch.count < Self.aheadBatch {
                batch.append(order[row])
            }
            distance += 1
        }
        guard !batch.isEmpty else { return }
        measuring = true
        defer { measuring = false }
        let width = contentWidth
        for id in batch { heights[id] = measure(id, width: width) }
        let anchor = captureAnchor()
        UIView.performWithoutAnimation {
            table.beginUpdates()
            table.endUpdates()
        }
        if let anchor { restore(anchor) }
        scheduleMeasuringAhead()
    }

    // MARK: Keeping the reader's place

    private struct Anchor {
        let id: String
        /// How far the row's top is below the top of the visible area.
        let offset: CGFloat
    }

    /// The visible rows that are not the row of an older page, each with its place on screen, in the order `restore` tries them. The
    /// first row that starts on screen comes first, then the row crossing the top edge, then the rest from the top. Nil when none shows.
    private func captureAnchor(changed: Set<String> = []) -> [Anchor]? {
        let top = table.contentOffset.y + table.adjustedContentInset.top
        var candidates: [Anchor] = []
        var starting: Int?
        var crossing: Int?
        for path in (table.indexPathsForVisibleRows ?? []).sorted() where order.indices.contains(path.row) {
            let id = order[path.row]
            guard !movingRows.contains(id) else { continue }
            let rect = table.rectForRow(at: path)
            guard rect.maxY > top else { continue }
            candidates.append(Anchor(id: id, offset: rect.minY - top))
            // The first row that starts on screen does not move when the row above it changes. The one crossing the top edge does.
            if starting == nil, rect.minY >= top - 0.5 { starting = candidates.count - 1 }
            if crossing == nil, rect.minY < top - 0.5 { crossing = candidates.count - 1 }
        }
        // A row that crosses the top edge and changes in this update (streamed text) grows at its end, so its top is the place to keep.
        if let crossing, changed.contains(candidates[crossing].id) {
            if crossing > 0 { candidates.insert(candidates.remove(at: crossing), at: 0) }
        } else if let starting, starting > 0 { candidates.insert(candidates.remove(at: starting), at: 0) }
        return candidates.isEmpty ? nil : candidates
    }

    /// Puts the first candidate that is still in the list back at its place. A row that left the list in this update, such as a run of
    /// tool steps that got a new id, hands the place to the next visible row.
    private func restore(_ anchors: [Anchor]) {
        guard let anchor = anchors.first(where: { index[$0.id] != nil }), let row = index[anchor.id] else { return }
        let target = table.rectForRow(at: IndexPath(row: row, section: 0)).minY - anchor.offset - table.adjustedContentInset.top
        if abs(table.contentOffset.y - target) > 0.5 { table.contentOffset.y = target }
    }

    // MARK: Scrolling

    private var bottomOffset: CGFloat {
        let inset = table.adjustedContentInset
        return max(-inset.top, table.contentSize.height - table.bounds.height + inset.bottom)
    }

    private func scrollToEnd() {
        guard !order.isEmpty else { return }
        // The rows at the end are measured as the list gets there, and that changes the height, so the end is found again until it stays.
        for _ in 0..<4 {
            table.layoutIfNeeded()
            let target = bottomOffset
            if abs(table.contentOffset.y - target) <= 0.5 { break }
            table.contentOffset.y = target
        }
    }

    private func scroll(toRow id: String) {
        guard let row = index[id] else {
            pendingRow = id
            return
        }
        pendingRow = nil
        handle.follow.leftTheEnd()
        let path = IndexPath(row: row, section: 0)
        for _ in 0..<6 {
            table.layoutIfNeeded()
            let inset = table.adjustedContentInset
            let rect = table.rectForRow(at: path)
            let visible = table.bounds.height - inset.top - inset.bottom
            let target = min(max(rect.midY - Self.gap / 2 - visible / 2 - inset.top, -inset.top), bottomOffset)
            if abs(table.contentOffset.y - target) <= 0.5 { break }
            table.contentOffset.y = target
        }
        publishFollow()
    }

    // MARK: Layout and follow state

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        safeInsets = view.safeAreaInsets
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        didLayout()
    }

    private func willLayout() { measureNear() }

    /// Runs after every layout of the list.
    private func didLayout() {
        guard table.bounds.width > 0 else { return }
        if let waiting {
            self.waiting = nil
            waiting()
        }
        alignShortContentToBottom()
        applyInsets()
        let viewport = table.bounds.height
        let content = table.contentSize.height
        if handle.follow.pinned, followsEnd, !order.isEmpty, !table.isDragging, !table.isDecelerating {
            let target = bottomOffset
            if abs(table.contentOffset.y - target) > 0.5 { table.contentOffset.y = target }
        }
        if content != lastContentHeight || viewport != lastViewportHeight { measure(userDriven: false) }
        lastContentHeight = content
        lastViewportHeight = viewport
    }

    /// A chat shorter than the screen sits at the bottom, next to the composer.
    private func alignShortContentToBottom() {
        let free = table.bounds.height - safeInsets.top - Self.edge - bottomInset - table.contentSize.height
        let wanted = max(0, free)
        if abs(wanted - shortContentInset) > 0.5 {
            shortContentInset = wanted
            applyInsets()
        }
    }

    /// The safe area at the bottom, or the space under the bar that floats over the list when that is more.
    private var bottomInset: CGFloat {
        var bottom = safeInsets.bottom
        if let obscuredFromY, view.window != nil {
            bottom = max(bottom, view.convert(view.bounds, to: nil).maxY - obscuredFromY)
        }
        return bottom
    }

    private func applyInsets() {
        let bottom = bottomInset
        let inset = UIEdgeInsets(top: safeInsets.top + shortContentInset + Self.edge, left: 0, bottom: bottom, right: 0)
        guard table.contentInset != inset else { return }
        table.contentInset = inset
        table.verticalScrollIndicatorInsets = UIEdgeInsets(top: safeInsets.top, left: 0, bottom: bottom, right: 0)
    }

    private func measure(userDriven: Bool) {
        let inset = table.adjustedContentInset
        let distance = table.contentSize.height + inset.bottom - (table.contentOffset.y + table.bounds.height)
        handle.follow.measure(contentHeight: table.contentSize.height, viewportHeight: table.bounds.height,
                              distanceFromBottom: max(0, distance), userDriven: userDriven)
        publishFollow()
    }

    private func publishFollow() {
        guard published != handle.follow else { return }
        published = handle.follow
        let state = handle.follow
        // The scroll callbacks can arrive while SwiftUI updates the view, and state may not change then.
        DispatchQueue.main.async { [weak self] in self?.onFollowChange(state) }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scheduleFit(after: [0.3])
        scheduleMeasuringAhead()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate: Bool) {
        if !willDecelerate {
            scheduleFit(after: [0.3])
            scheduleMeasuringAhead()
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Only the reader's own scrolling takes the list off the end. The list moves itself too, to the end, to a match and to the
        // reader's place after an older page, and none of that is the reader leaving.
        let userDriven = scrollView.isDragging || scrollView.isDecelerating
        if userDriven || handle.follow.pinned == false { measure(userDriven: userDriven) }
    }

    /// Where a built row is in the window, for tests: its content, without the gap under it. Nil while the list has not built the row.
    func visibleFrame(ofRow id: String) -> CGRect? {
        guard let row = index[id], let cell = table.cellForRow(at: IndexPath(row: row, section: 0)) else { return nil }
        var frame = cell.convert(cell.bounds, to: nil)
        frame.size.height -= Self.gap
        return frame
    }

    /// How many hosting controllers the list holds apart from the one that measures, for tests.
    var hostCountForTests: Int { children.filter { $0 !== sizing }.count }

    /// The hidden view that measures rows, for tests.
    var sizingViewForTests: UIView { sizing.view }

    /// How many rows have a measured height, for tests.
    var measuredRowCount: Int { heights.count }

    /// Every built row's frame, for tests.
    func builtFrames() -> [String: CGRect] {
        var result: [String: CGRect] = [:]
        for path in table.indexPathsForVisibleRows ?? [] where order.indices.contains(path.row) {
            if let frame = visibleFrame(ofRow: order[path.row]) { result[order[path.row]] = frame }
        }
        return result
    }
}
