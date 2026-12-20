import Foundation

/// The working region (part AY): a part of the screen the model keeps at full resolution while it works.
extension ServiceDesktopScreen {
    /// `screenshot(region:, keep: true)`: the region becomes the working region, tied to the front window it lies in. Its picture comes
    /// with every screen from the next one on.
    func keepRegion(_ rect: DesktopRect, map: DesktopPictureMap) async -> DesktopToolResult {
        let scale = await service.displayScale(map.displayNumber)
        let probeFrame = await frontWindowProbe()?.frame
        let window = probeFrame.flatMap { Self.contains($0, rect) ? $0 : nil }
        let region = DesktopWorkingRegion(rect: rect, display: map.display, displayNumber: map.displayNumber, sourceScale: scale, window: window,
                                          mainWidth: map.width, mainHeight: map.height)
        workingRegion = region
        regionAnnounced = false
        let size = region.pixelSize
        return DesktopToolResult(text: "The working region is set: \(Int(rect.width))×\(Int(rect.height)) points, a picture of \(size.width)×\(size.height) pixels after the main picture on every screen from now on. "
                                 + "Clear it with screenshot and region null.", how: "region kept")
    }

    private static func contains(_ outer: DesktopRect, _ inner: DesktopRect) -> Bool {
        inner.x >= outer.x - 1 && inner.y >= outer.y - 1 && inner.x + inner.width <= outer.x + outer.width + 1 && inner.y + inner.height <= outer.y + outer.height + 1
    }

    /// Adds the working region to the screen block just built: its line in the text, its picture after the main picture, its facts for
    /// the frame JSON. A region whose window moved, resized or closed, or whose display changed, goes instead.
    func addWorkingRegion(to block: inout DesktopScreenBlock, map: DesktopPictureMap) async {
        guard var region = workingRegion else { return }
        let probeFrame = await frontWindowProbe()?.frame
        guard region.stillValid(window: probeFrame, display: map.display, displayNumber: map.displayNumber) else {
            workingRegion = nil
            block.log.append("Working region cleared: its window or display changed")
            return
        }
        region.mainWidth = map.width
        region.mainHeight = map.height
        switch await service.screenRegion(region.rect, display: region.displayNumber, longEdge: region.captureLongEdge) {
        case .failure(let failure):
            block.log.append("Working region not taken: \(failure.message)")
        case .success(let picture):
            block.text += "\n" + region.line
            block.region = picture
            block.regionFacts = region.facts
            if !regionAnnounced {
                regionAnnounced = true
                block.log.append(region.logLine)
            }
        }
    }
}
