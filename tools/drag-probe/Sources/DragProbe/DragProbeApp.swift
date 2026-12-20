import AppKit
import ApplicationServices
import IronPetCore

/// Sends one drag the twelve ways of `DesktopDragVariant.experiments` and stops at the first that moves something. It exists to run on
/// a Mac where ironpet is not installed. It never asks for a permission: the person allows `DragProbe.app` in System Settings, and
/// without all three it posts nothing.
enum DragProbeApp {
    /// What is missing before a run, as plain lines. Empty when the probe may run.
    static func missingPermissions(trusted: Bool = AXIsProcessTrusted(), postEvents: Bool = CGPreflightPostEventAccess(),
                                   screen: Bool = CGPreflightScreenCaptureAccess()) -> [String] {
        var missing: [String] = []
        if !trusted { missing.append("Accessibility") }
        if !postEvents { missing.append("Post events (Input Monitoring)") }
        if !screen { missing.append("Screen Recording") }
        return missing
    }

    /// The text written next to the pictures.
    static func summary(_ results: [DesktopDragVariantResult], arguments: ProbeArguments) -> String {
        var lines = ["DragProbe: drag from (\(Int(arguments.start.x)), \(Int(arguments.start.y))) to (\(Int(arguments.end.x)), \(Int(arguments.end.y)))"]
        lines += results.map(\.line)
        if let moved = results.first(where: { $0.outcome == .moved }) {
            lines.append("Variant \(moved.number) moved the event.")
        } else {
            lines.append("No variant moved the event.")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The bundle's Info.plist: no Dock icon, an identity of its own, and the usage text the permission panes show.
    static func infoPlist(version: String = "1") -> [String: Any] {
        ["CFBundleIdentifier": "dev.ironpet.dragprobe", "CFBundleName": "DragProbe", "CFBundleExecutable": "DragProbe", "CFBundlePackageType": "APPL",
         "CFBundleShortVersionString": version, "CFBundleVersion": version, "LSUIElement": true, "LSMinimumSystemVersion": "14.0",
         "NSScreenCaptureUsageDescription": "DragProbe looks at the screen to see whether a drag moved something."]
    }

    @discardableResult
    static func run(_ arguments: [String]) -> Int32 {
        let parsed: ProbeArguments
        switch ProbeArguments.parse(arguments) {
        case .failure(let problem):
            FileHandle.standardError.write(Data("\(problem)\n\(ProbeArguments.usage)\n".utf8))
            return 64
        case .success(let value): parsed = value
        }
        let files = DesktopDragProbeFiles(folder: parsed.folder, png: { picture in
            guard let source = CGImageSourceCreateWithData(picture.data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            return ProbeScreen.png(image)
        })
        func finish(_ text: String, code: Int32) -> Int32 {
            print(text, terminator: "")
            files.saveText(text, as: "summary")
            return code
        }
        let missing = missingPermissions()
        guard missing.isEmpty else {
            return finish("DragProbe cannot run. Allow DragProbe.app under System Settings > Privacy & Security for: \(missing.joined(separator: ", ")). Nothing was sent.\n", code: 2)
        }
        guard let display = ProbeScreen.display(at: parsed.start) else { return finish("There is no display under the start point. Nothing was sent.\n", code: 2) }
        let around = DesktopDragCheck.box(of: [parsed.start, parsed.end]).map { DesktopRect(x: $0.x - 120, y: $0.y - 120, width: $0.width + 240, height: $0.height + 240) }
            ?? DesktopRect(x: display.bounds.minX, y: display.bounds.minY, width: display.bounds.width, height: display.bounds.height)
        let pointers: [DesktopDragVariant.Source: ProbePointer] = [.privateState: ProbePointer(.privateState), .combinedSession: ProbePointer(.combinedSession)]
        let hooks = DesktopDragVariantHooks(
            pointer: { pointers[$0] },
            press: { ProbeAX.press(at: $0) },
            crop: { rect in ProbeScreen.image(of: rect, on: display).flatMap { ProbeScreen.crop(from: $0, rect: rect, at: Date()) } },
            savePicture: { name in
                guard let image = ProbeScreen.image(of: around, on: display), let data = ProbeScreen.png(image) else { return }
                files.saveData(data, as: name, ext: "png")
            },
            saveJSON: { files.saveJSON($1, as: $0) },
            log: { print($0) },
            cancelled: { false },
            wait: { Thread.sleep(forTimeInterval: $0) })
        let caseName = DesktopDragProbeFiles.caseName(app: parsed.appName, at: Date())
        let results = DesktopDragVariantRunner.run(DesktopDragVariantTarget(appName: parsed.appName, start: parsed.start, end: parsed.end, centre: parsed.centre),
                                                   caseName: caseName, hooks: hooks)
        return finish(summary(results, arguments: parsed), code: results.contains { $0.outcome == .moved } ? 0 : 1)
    }
}
