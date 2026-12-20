import Foundation

/// The difference of two grey prints of the whole display, counted only over one part of it. A canvas game moves inside its window while its
/// tree stays the same, and a list that did not scroll leaves its window as it was: the whole-display difference cannot tell them apart
/// (a clock, the pointer, ironpet's own flame also change it), the window's difference can (CHANGE57).
extension DesktopPixelPrint {
    /// How far a cell's grey level must move to count, so compression noise does not.
    package static let cellStep = 6
    /// The square, in points, masked around the pointer.
    package static let pointerBox = 64.0

    /// Whether the prints differ over `region` (global points) of the display `display`, leaving out `masked` rects and a `pointerBox`
    /// square around `pointer`. Nil when the prints do not have the same size, or no cell lies inside the region after the masks.
    package static func changed(_ first: DesktopPixelPrint, _ last: DesktopPixelPrint, inside region: DesktopRect, display: DesktopRect,
                                pointer: DesktopPoint?, masked: [DesktopRect]) -> Bool? {
        guard first.width == last.width, first.height == last.height, first.width > 0, first.height > 0,
              first.cells.count == first.width * first.height, last.cells.count == first.cells.count,
              display.width > 0, display.height > 0 else { return nil }
        // A window that covers most of the region (ironpet's overlay) is not a mask: it would hide every cell.
        var boxes = masked.filter { $0.width * $0.height < region.width * region.height * 0.5 }
        if let pointer {
            boxes.append(DesktopRect(x: pointer.x - pointerBox / 2, y: pointer.y - pointerBox / 2, width: pointerBox, height: pointerBox))
        }
        var counted = 0
        for row in 0..<first.height {
            for column in 0..<first.width {
                let point = DesktopPoint(x: display.x + (Double(column) + 0.5) / Double(first.width) * display.width,
                                         y: display.y + (Double(row) + 0.5) / Double(first.height) * display.height)
                guard region.contains(point), !boxes.contains(where: { $0.contains(point) }) else { continue }
                counted += 1
                let index = row * first.width + column
                if abs(Int(first.cells[index]) - Int(last.cells[index])) > cellStep { return true }
            }
        }
        return counted == 0 ? nil : false
    }
}
