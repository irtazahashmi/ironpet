import Foundation

extension DesktopService {
    /// The last drag that had no effect, for the button "Try drag variants..." in the Helper log. Nil when there is none this session.
    package func lastNoEffectDragTarget() async -> DesktopDragVariantTarget? {
        await onQueue { self.lastNoEffectDrag?.target }
    }

    /// Sends the last no-effect drag twelve ways (`DesktopDragVariant.experiments`) and stops at the first that moves something. The
    /// pictures go to `files`, one line per try goes to `log`. It moves the real pointer, so the caller asked first.
    package func tryDragVariants(files: DesktopDragProbeFiles, cancelled: DesktopCancelFlag, log: @escaping (String) -> Void) async
        -> Result<[DesktopDragVariantResult], Failure> {
        guard deps.enabled() else { return .failure(Failure(message: "Desktop control is off. Turn it on in ironpet Settings under Screen.")) }
        return await onQueue { self.runDragVariants(files: files, cancelled: cancelled, log: log) }
    }

    private func runDragVariants(files: DesktopDragProbeFiles, cancelled: DesktopCancelFlag, log: @escaping (String) -> Void)
        -> Result<[DesktopDragVariantResult], Failure> {
        if let failure = ready() { return .failure(failure) }
        guard let last = lastNoEffectDrag else { return .failure(Failure(message: "There is no drag that had no effect to try again.")) }
        let target = last.target, app = last.app
        let ax = deps.ax
        guard ax.pointerDriver != nil else { return .failure(Failure(message: "ironpet cannot move the pointer for a drag on this Mac.")) }
        guard ax.screenRecordingGranted, let feed = deps.screenFeed, feed.granted else {
            return .failure(Failure(message: "Screen Recording access is off, so ironpet cannot see whether a try moved anything."))
        }
        guard let display = ax.displays().first(where: { $0.frame.contains(target.start) }) ?? ax.displays().first else {
            return .failure(Failure(message: "there is no display to look at."))
        }
        let number = (ax.displays().firstIndex { $0.id == display.id } ?? 0) + 1
        if let failure = hideOwnWindows(at: [target.start, target.end], action: "drag") { return .failure(failure) }
        ax.activate(app)
        for _ in 0..<10 where !ax.isFrontmost(app) { deps.settle(0.1) }
        guard ax.isFrontmost(app) else { return .failure(Failure(message: "\(app.name) did not come to the front.")) }

        // The pictures show the drag's box and 120 points around it, with the same blanking as the helper's own pictures.
        let around = Self.clip(DesktopDragCheck.box(of: [target.start, target.end]).map {
            DesktopRect(x: $0.x - 120, y: $0.y - 120, width: $0.width + 240, height: $0.height + 240)
        } ?? display.frame, to: display.frame)
        let notedUnsaved = UnsavedNote()
        let hooks = DesktopDragVariantHooks(
            pointer: { ax.pointerDriver(source: $0) },
            press: { point in
                guard let element = ax.element(at: point, in: app) else { return false }
                return ax.perform("AXPress", on: element)
            },
            crop: { rect in feed.takeCrop(display: display.id, rect: Self.clip(rect, to: display.frame)) },
            savePicture: { [weak self] name in
                guard let self else { return }
                // A page the capture rule would refuse is never saved, as for the helper's own frames.
                if self.unstorableWindows.contains(where: { $0.hasPrefix("\(app.name)\u{1}") }) {
                    if !notedUnsaved.logged { notedUnsaved.logged = true; log(DesktopPageRedaction.frameNotSaved) }
                    return
                }
                guard case .success(let picture) = self.screenRegionNow(around, display: number, longEdge: DesktopWorkingRegion.longEdge) else { return }
                files.save(picture, as: name)
            },
            saveJSON: { name, data in files.saveJSON(data, as: name) },
            log: log,
            cancelled: { cancelled.isSet },
            mayStart: { ax.isFrontmost(app) },
            now: deps.now,
            wait: { [deps] seconds in deps.settle(seconds) })
        let caseName = DesktopDragProbeFiles.caseName(app: app.name, at: deps.now())
        log("Trying drag variants in \(app.name) from (\(Int(target.start.x.rounded())), \(Int(target.start.y.rounded()))) to (\(Int(target.end.x.rounded())), \(Int(target.end.y.rounded()))). Pictures: \(files.folder.path)/\(caseName)-<n>-before.png and -after.png.")
        let results = DesktopDragVariantRunner.run(target, caseName: caseName, hooks: hooks)
        if results.last?.outcome == .moved { lastNoEffectDrag = nil }
        return .success(results)
    }
}

/// Says once per run that the frames were not saved.
private final class UnsavedNote { var logged = false }
