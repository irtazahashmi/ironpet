import IronPetKit
import SwiftUI
import UIKit

/// What the chat list built, for tests. `configured` counts every time a row's view was made or remade.
@MainActor
final class VirtualListStats {
    var configured = 0
}

/// How the owner of a `VirtualList` scrolls it and reads its follow state. The list owns the scroll view, so SwiftUI cannot use a proxy.
@MainActor
final class VirtualListHandle {
    fileprivate var scrollToBottom: (() -> Void)?
    fileprivate var scrollToRow: ((String) -> Void)?
    /// Whether the list follows new content, and whether it offers "Jump to latest". The list updates it as the reader scrolls.
    var follow = TranscriptFollowState()

    func scrollToEnd() { scrollToBottom?() }
    func scroll(toRow id: String) { scrollToRow?(id) }
}

/// A list of rows that builds a view only for the rows on screen and a small buffer, however many rows it holds.
///
/// It is a `UICollectionView` with self-sizing cells that host SwiftUI. A `LazyVStack` keeps every row it built, and its content
/// jumps when rows are added above the visible ones. The collection view reuses its cells, and this list keeps the first visible
/// row where it was when rows are added above it.
struct VirtualList<Row: Identifiable & Equatable, Content: View>: UIViewControllerRepresentable where Row.ID == String {
    let rows: [Row]
    /// Everything the row views read apart from the row. When it changes, the rows on screen are made again.
    let context: AnyHashable
    let handle: VirtualListHandle
    var stats: VirtualListStats?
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

    func makeUIViewController(context: Context) -> VirtualListController<Row, Content> {
        let controller = VirtualListController<Row, Content>(handle: handle)
        controller.collectionView.accessibilityIdentifier = accessibilityID
        return controller
    }

    func updateUIViewController(_ controller: VirtualListController<Row, Content>, context environment: Context) {
        controller.stats = stats
        controller.onWillShow = onWillShow
        controller.movingRows = movingRows
        controller.obscuredFromY = obscuredFromY
        controller.onFollowChange = onFollowChange
        controller.followsEnd = followsEnd
        controller.update(rows: rows, context: context, environment: environment.environment, content: content)
    }
}

/// A collection view that tells its owner after each layout, which a view controller does not hear when rows measure themselves.
/// It also keeps the first visible row where it was: rows above or below it measure themselves while the reader scrolls, and the
/// row the reader looks at must not move when they do.
private final class ListView: UICollectionView {
    var onLayout: (() -> Void)?
    /// False while the list follows its end or sets itself up, when the owner places the content itself.
    var keepsFirstVisibleRow: () -> Bool = { false }
    private var anchoring = false

    override func layoutSubviews() {
        guard !anchoring, keepsFirstVisibleRow(), let anchor = firstVisibleRow() else {
            super.layoutSubviews()
            onLayout?()
            return
        }
        super.layoutSubviews()
        anchoring = true
        // The row may be somewhere else after the rows around it were measured. The offset puts it back at its distance from the top.
        // Laying out again can measure more rows above the row, so the offset is set again until the row stays.
        for _ in 0..<5 {
            guard let frame = layoutAttributesForItem(at: anchor.path)?.frame else { break }
            let moved = (frame.minY - (contentOffset.y + adjustedContentInset.top)) - anchor.distance
            if abs(moved) <= 0.5 { break }
            contentOffset.y += moved
            super.layoutSubviews()
        }
        anchoring = false
        remeasureShortCells(above: anchor.path)
        onLayout?()
    }

    /// A row above the kept row that grew after it was measured (an image that loaded) can stay at its old height, and then its
    /// content is drawn over the row below it. The cell is asked to measure again.
    private func remeasureShortCells(above path: IndexPath) {
        let above = indexPathsForVisibleItems.filter { $0 < path }
        // A row that left the screen starts again with no asks, and so does a row that is as tall as its content.
        remeasureAsked = remeasureAsked.filter { above.contains($0.key) }
        var remeasured = false
        for other in above {
            guard let cell = cellForItem(at: other) else { continue }
            let target = CGSize(width: cell.bounds.width, height: UIView.layoutFittingCompressedSize.height)
            let fitted = ceil(cell.contentView.systemLayoutSizeFitting(target, withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height - 0.01)
            if abs(fitted - cell.frame.height) <= 0.5 {
                remeasureAsked[other] = nil
                continue
            }
            // A cell that does not take the new height after a few asks is left alone, or the list would lay out for ever.
            let asks = remeasureAsked[other, default: 0]
            guard asks < 3 else { continue }
            remeasureAsked[other] = asks + 1
            cell.invalidateIntrinsicContentSize()
            remeasured = true
        }
        if remeasured { setNeedsLayout() }
    }
    private var remeasureAsked: [IndexPath: Int] = [:]

    private func firstVisibleRow() -> (path: IndexPath, distance: CGFloat)? {
        let top = contentOffset.y + adjustedContentInset.top
        let attributes = collectionViewLayout.layoutAttributesForElements(in: CGRect(x: 0, y: top, width: bounds.width, height: bounds.height)) ?? []
        let cells = attributes.filter { $0.representedElementCategory == .cell && $0.frame.maxY > top }
        // The row that crosses the top edge is the one that measures itself when it scrolls in, and every row below it moves with its
        // change. The first row that starts on screen does not move when the row above it changes, so it is the anchor.
        let startsOnScreen = cells.filter { $0.frame.minY >= top - 0.5 }
        guard let first = (startsOnScreen.isEmpty ? cells : startsOnScreen).min(by: { $0.frame.minY < $1.frame.minY }) else { return nil }
        return (first.indexPath, first.frame.minY - top)
    }
}

/// A cell that takes the width of the list and the height of its SwiftUI row.
private final class RowCell: UICollectionViewCell {
    /// The row keeps the width of the list and takes the height its SwiftUI view needs at that width, in whole points. A row that
    /// measures a fraction more each time it is asked would keep the layout going for ever.
    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let target = CGSize(width: attributes.size.width, height: UIView.layoutFittingCompressedSize.height)
        let fitted = contentView.systemLayoutSizeFitting(target, withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        let result = attributes.copy() as! UICollectionViewLayoutAttributes
        result.size = CGSize(width: attributes.size.width, height: ceil(fitted.height - 0.01))
        return result
    }
}

@MainActor
final class VirtualListController<Row: Identifiable & Equatable, Content: View>: UIViewController, UICollectionViewDelegate where Row.ID == String {
    let collectionView: UICollectionView
    private let listView: ListView
    private let layout: UICollectionViewFlowLayout
    var stats: VirtualListStats?
    var onWillShow: (String) -> Void = { _ in }
    var movingRows: Set<String> = []
    var obscuredFromY: CGFloat? {
        didSet { if obscuredFromY != oldValue { applyInsets(); layoutRowsFade(); view.setNeedsLayout() } }
    }
    var onFollowChange: (TranscriptFollowState) -> Void = { _ in }
    var followsEnd = true
    var safeInsets = UIEdgeInsets.zero {
        didSet { if safeInsets != oldValue { applyInsets() } }
    }
    /// Fades the rows out where a bar floats over the list (see `obscuredFromY`), so their text never reads through the composer or the
    /// tab bar. It is a mask on the rows, not a blur, so the chat background stays visible behind the bar. Nil while no bar floats.
    let rowsFade: CAGradientLayer = {
        let layer = CAGradientLayer()
        layer.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor, UIColor.clear.cgColor]
        return layer
    }()
    /// Takes the touches over the area the rows fade out in, so a row scrolled under the bar cannot be tapped while it is invisible. The
    /// bar's controls sit above this view. It is hidden from accessibility, so a test or VoiceOver user never sees it.
    let fadeShield: UIView = {
        let view = UIView()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        view.isHidden = true
        return view
    }()
    /// The extra space above a chat shorter than the screen, which puts it at the bottom.
    private var shortContentInset: CGFloat = 0

    private let handle: VirtualListHandle
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private var rowsByID: [String: Row] = [:]
    private var order: [String] = []
    private var context: AnyHashable?
    /// The environment of the last update. A cell does not inherit it, so the owner's row closure sets what its rows read.
    private var environment = EnvironmentValues()
    private var content: ((Row) -> Content)?
    /// True while the list first lays out and moves to its end, when rows at the top build for a moment without being seen.
    private var settingUp = false
    private var waiting: (() -> Void)?
    private var published = TranscriptFollowState()
    private var lastContentHeight: CGFloat = 0
    private var lastViewportHeight: CGFloat = 0

    init(handle: VirtualListHandle) {
        self.handle = handle
        let layout = UICollectionViewFlowLayout()
        layout.minimumLineSpacing = 10
        layout.sectionInset = UIEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        layout.estimatedItemSize = CGSize(width: 358, height: 72)
        self.layout = layout
        listView = ListView(frame: .zero, collectionViewLayout: layout)
        collectionView = listView
        super.init(nibName: nil, bundle: nil)
        listView.onLayout = { [weak self] in self?.didLayout() }
        listView.keepsFirstVisibleRow = { [weak self] in
            guard let self else { return false }
            return !self.settingUp && !self.order.isEmpty && !(self.handle.follow.pinned && self.followsEnd)
        }
        handle.scrollToBottom = { [weak self] in self?.scrollToEnd() }
        handle.scrollToRow = { [weak self] id in self?.scroll(toRow: id) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        collectionView.backgroundColor = .clear
        collectionView.delegate = self
        collectionView.allowsSelection = false
        collectionView.keyboardDismissMode = .interactive
        collectionView.alwaysBounceVertical = true
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        view.addSubview(fadeShield)
        let registration = UICollectionView.CellRegistration<RowCell, String> { [weak self] cell, _, id in
            guard let self, let row = self.rowsByID[id], let content = self.content else { return }
            self.stats?.configured += 1
            let view = content(row)
            cell.backgroundConfiguration = .clear()
            cell.contentConfiguration = UIHostingConfiguration { view }.margins(.all, 0)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, id in
            collectionView.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
        }
    }

    // MARK: Updating

    func update(rows: [Row], context newContext: AnyHashable, environment newEnvironment: EnvironmentValues, content newContent: @escaping (Row) -> Content) {
        loadViewIfNeeded()
        // Rows measured before the list has its width are measured at the wrong one, so the first rows wait for it.
        if collectionView.bounds.width <= 0 {
            waiting = { [weak self] in self?.update(rows: rows, context: newContext, environment: newEnvironment, content: newContent) }
            return
        }
        waiting = nil
        let contextChanged = context != newContext || environment.dynamicTypeSize != newEnvironment.dynamicTypeSize || environment.colorScheme != newEnvironment.colorScheme
        context = newContext
        environment = newEnvironment
        content = newContent

        let newByID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        // Only the rows on screen are compared. The rest are built from the new rows when they scroll in.
        var stale = visibleIDs().filter { id in
            guard let old = rowsByID[id], let new = newByID[id] else { return false }
            return contextChanged || old != new
        }
        let newOrder = rows.map(\.id)
        let structural = newOrder != order
        let wasEmpty = order.isEmpty
        // An in-place change (a streamed reply ends, a read brings new text for the same ids) drops the layout's measured sizes too, so the
        // reader's place is kept for it as well. A list that follows the end keeps the end in view instead, as for a change of order.
        let anchor = (structural || (!stale.isEmpty && !(handle.follow.pinned && followsEnd))) && !wasEmpty ? firstVisibleAnchor() : nil
        rowsByID = newByID
        guard structural || !stale.isEmpty else { return }

        if wasEmpty { settingUp = true }
        var snapshot = structural ? NSDiffableDataSourceSnapshot<Int, String>() : dataSource.snapshot()
        if structural {
            snapshot.appendSections([0])
            snapshot.appendItems(newOrder)
            order = newOrder
        }
        // The layout keeps measured sizes by position. When rows go in above the reader, the rows on screen sit at other positions
        // and are measured again by making their views again.
        var remeasure = stale
        if let anchor, newOrder.firstIndex(of: anchor.id) != anchor.index {
            let present = Set(newOrder)
            remeasure = Array(Set(remeasure).union(visibleIDs().filter { present.contains($0) }))
        }
        snapshot.reconfigureItems(remeasure)
        dataSource.apply(snapshot, animatingDifferences: false)
        // The layout keeps measured sizes by position, so rows that moved up or down have the sizes of the rows that were there before.
        // The reader's rows are measured again.
        if let anchor, dataSource.indexPath(for: anchor.id)?.item != anchor.index { layout.invalidateLayout() }

        if wasEmpty && !newOrder.isEmpty {
            scrollToEnd()
            settingUp = false
            // The rows now on screen report that they show.
            for path in collectionView.indexPathsForVisibleItems { if let id = dataSource.itemIdentifier(for: path) { onWillShow(id) } }
        } else if let anchor {
            restore(anchor)
        }
        if structural, handle.follow.pinned, followsEnd, !wasEmpty { scrollToEnd() }
        // A row the caller asked for before it was in the list (an older page that was still loading) is scrolled to now.
        if let id = pendingRow, dataSource.indexPath(for: id) != nil {
            pendingRow = nil
            scroll(toRow: id)
        }
    }

    /// The row a scroll waits for, because the list does not hold it yet.
    private var pendingRow: String?

    private func visibleIDs() -> [String] {
        collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) }
    }

    /// Where a built row is in the window, for tests. Nil while the list has not built the row.
    func visibleFrame(ofRow id: String) -> CGRect? {
        guard let path = dataSource.indexPath(for: id), let cell = collectionView.cellForItem(at: path) else { return nil }
        return cell.convert(cell.bounds, to: nil)
    }

    // MARK: Keeping the reader's place

    private struct Anchor {
        let id: String
        let index: Int
        /// The distance from the top of the visible area to the top of the row.
        let offset: CGFloat
    }

    /// The first row of the visible area that is not the row of an older page, with its place on screen.
    private func firstVisibleAnchor() -> Anchor? {
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let candidates = collectionView.indexPathsForVisibleItems.sorted()
        var crossing: Anchor?
        for path in candidates {
            guard let id = dataSource.itemIdentifier(for: path), !movingRows.contains(id), let cell = collectionView.cellForItem(at: path) else { continue }
            guard cell.frame.maxY > top else { continue }
            let anchor = Anchor(id: id, index: path.item, offset: cell.frame.minY - top)
            // The same row `ListView` keeps in place: the first one that starts on screen, or the one crossing the top edge when none does.
            if cell.frame.minY >= top - 0.5 { return anchor }
            if crossing == nil { crossing = anchor }
        }
        return crossing
    }

    private func restore(_ anchor: Anchor) {
        guard let path = dataSource.indexPath(for: anchor.id) else { return }
        // The rows above the reader were estimated. The ones that come into the buffer measure themselves and move the anchor,
        // so the offset is set again until it stays.
        for _ in 0..<5 {
            collectionView.layoutIfNeeded()
            guard let attributes = collectionView.layoutAttributesForItem(at: path) else { return }
            let target = attributes.frame.minY - anchor.offset - collectionView.adjustedContentInset.top
            if abs(collectionView.contentOffset.y - target) <= 0.5 { return }
            collectionView.contentOffset.y = target
        }
    }

    // MARK: Scrolling

    private var bottomOffset: CGFloat {
        let inset = collectionView.adjustedContentInset
        return max(-inset.top, collectionView.contentSize.height - collectionView.bounds.height + inset.bottom)
    }

    private func scrollToEnd() {
        guard !order.isEmpty else { return }
        collectionView.layoutIfNeeded()
        collectionView.contentOffset.y = bottomOffset
        // Rows that were not measured yet change the height when they build, so the end is found again after they did.
        collectionView.layoutIfNeeded()
        collectionView.contentOffset.y = bottomOffset
    }

    private func scroll(toRow id: String) {
        guard let path = dataSource.indexPath(for: id) else {
            pendingRow = id
            return
        }
        pendingRow = nil
        handle.follow.leftTheEnd()
        collectionView.scrollToItem(at: path, at: .centeredVertically, animated: false)
        // The rows above were estimated until they built. Scrolling again after they did puts the row in the middle.
        collectionView.layoutIfNeeded()
        collectionView.scrollToItem(at: path, at: .centeredVertically, animated: false)
        publishFollow()
    }

    // MARK: Layout and follow state

    /// The list scrolls under the bars at the top and the composer at the bottom, and stops short of them at its ends.
    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        safeInsets = view.safeAreaInsets
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        didLayout()
    }

    /// Runs after every layout of the list, including the ones that follow a row measuring itself.
    private func didLayout() {
        // Rows measured at a width the list does not have yet wrap their text and stay too tall, so the width waits for the real one.
        guard collectionView.bounds.width > 0 else { return }
        let width = collectionView.bounds.width - layout.sectionInset.left - layout.sectionInset.right
        if layout.estimatedItemSize.width != width {
            layout.estimatedItemSize = CGSize(width: width, height: 72)
        }
        if let waiting {
            self.waiting = nil
            waiting()
        }
        alignShortContentToBottom()
        applyInsets()
        layoutRowsFade()
        let viewport = collectionView.bounds.height
        let content = collectionView.contentSize.height
        if handle.follow.pinned, followsEnd, !order.isEmpty, !collectionView.isDragging, !collectionView.isDecelerating {
            let target = bottomOffset
            if abs(collectionView.contentOffset.y - target) > 0.5 { collectionView.contentOffset.y = target }
        }
        if content != lastContentHeight || viewport != lastViewportHeight { measure(userDriven: false) }
        lastContentHeight = content
        lastViewportHeight = viewport
    }

    /// A chat shorter than the screen sits at the bottom, next to the composer, as the transcript always did.
    private func alignShortContentToBottom() {
        let free = collectionView.bounds.height - safeInsets.top - bottomInset - collectionView.contentSize.height
        let wanted = max(0, free)
        if abs(wanted - shortContentInset) > 0.5 {
            shortContentInset = wanted
            applyInsets()
        }
    }

    /// The safe area at the bottom, or the space under the bar that floats over the list when that is more. With the bar as a
    /// safe-area inset the two are the same, and with a bar that only floats the safe area leaves it out.
    private var bottomInset: CGFloat {
        var bottom = safeInsets.bottom
        if let obscuredFromY, view.window != nil {
            bottom = max(bottom, view.convert(view.bounds, to: nil).maxY - obscuredFromY)
        }
        return bottom
    }

    /// How long the rows' fade is, in points, above the top of the bar.
    private static var fadeLength: CGFloat { 12 }

    /// Fades the rows to nothing from the top of the floating bar to the bottom of the screen, over a few points above the bar.
    private func layoutRowsFade() {
        guard let obscuredFromY, view.window != nil else { collectionView.layer.mask = nil; fadeShield.isHidden = true; return }
        let top = min(max(view.convert(CGPoint(x: 0, y: obscuredFromY), from: nil).y, 0), view.bounds.height)
        guard top < view.bounds.height else { collectionView.layer.mask = nil; fadeShield.isHidden = true; return }
        fadeShield.isHidden = false
        fadeShield.frame = CGRect(x: 0, y: top, width: view.bounds.width, height: view.bounds.height - top)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // A mask lives in the scrolling layer's own coordinates, so it follows the scroll offset to stay still on screen.
        rowsFade.frame = collectionView.bounds
        let height = max(view.bounds.height, 1)
        let start = max(top - Self.fadeLength, 0)
        rowsFade.locations = [0, NSNumber(value: start / height), NSNumber(value: top / height), 1]
        collectionView.layer.mask = rowsFade
        CATransaction.commit()
    }

    private func applyInsets() {
        let bottom = bottomInset
        let inset = UIEdgeInsets(top: safeInsets.top + shortContentInset, left: 0, bottom: bottom, right: 0)
        guard collectionView.contentInset != inset else { return }
        collectionView.contentInset = inset
        collectionView.verticalScrollIndicatorInsets = UIEdgeInsets(top: safeInsets.top, left: 0, bottom: bottom, right: 0)
    }

    private func measure(userDriven: Bool) {
        let inset = collectionView.adjustedContentInset
        let distance = collectionView.contentSize.height + inset.bottom - (collectionView.contentOffset.y + collectionView.bounds.height)
        handle.follow.measure(contentHeight: collectionView.contentSize.height, viewportHeight: collectionView.bounds.height,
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

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if collectionView.layer.mask != nil { layoutRowsFade() }
        // Only the reader's own scrolling takes the list off the end. The list moves itself too, to the end, to a match and to the
        // reader's place after an older page, and none of that is the reader leaving.
        let userDriven = scrollView.isDragging || scrollView.isDecelerating
        if userDriven || handle.follow.pinned == false { measure(userDriven: userDriven) }
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard !settingUp else { return }
        if let id = dataSource.itemIdentifier(for: indexPath) { onWillShow(id) }
    }
}
