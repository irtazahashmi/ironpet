import Foundation

extension ServiceDesktopScreen {
    /// `capture`: maps the model's id, window or region to a target of the service and turns what comes back into a result.
    package func cancelRecording() { service.cancelRecording() }

    func captureTool(_ call: DesktopToolCall) async -> DesktopToolResult {
        let args = call.args
        func fail(_ message: String) -> DesktopToolResult { DesktopToolResult(text: "error: \(message)", isError: true) }
        let destination: DesktopCaptureRequest.Destination
        switch (args["to"] as? String)?.lowercased() {
        case nil, "clipboard": destination = .clipboard
        case "file": destination = .file
        default: return fail("to is \"clipboard\" or \"file\".")
        }
        let target: DesktopCaptureRequest.Target
        if args["id"] != nil {
            guard let id = call.elementID, let item = items[id] else { return fail("no element with id \(args["id"] ?? "nil"). Use an id from the latest tree.") }
            target = .element(ref: item.ref)
        } else if args["window"] != nil {
            guard let window = listed(args["window"]) else { return fail("no window \(args["window"] ?? ""). Call list_windows first.") }
            target = .window(window)
        } else if ["x", "y", "width", "height"].contains(where: { args[$0] != nil }) {
            let numbers = ["x", "y", "width", "height"].map { DesktopToolCall.number(args[$0]) }
            guard let x = numbers[0], let y = numbers[1], let width = numbers[2], let height = numbers[3] else {
                return fail("give x, y, width and height together, in pixels of the latest screenshot.")
            }
            guard let shot else { return fail("take a screenshot first, then give x, y, width and height of it.") }
            target = .region(pixels: DesktopRect(x: x, y: y, width: width, height: height), map: shot, app: shotApp, window: shotWindow)
        } else {
            guard let front = service.frontApp() else { return fail(DesktopTargetApp.nothingToControl) }
            target = .front(app: front.bundleId.isEmpty ? front.name : front.bundleId)
        }
        let label = (args["label"] as? String) ?? ""
        let length = DesktopCaptureRequest.seconds(from: args)
        switch await service.capture(DesktopCaptureRequest(target: target, destination: destination, label: label, seconds: length?.seconds)) {
        case .failure(let failure):
            let preview = failure.refused ? DesktopCapturePreview(thumbnail: nil, line: DesktopCaptureText.refusal(failure.message)) : nil
            return DesktopToolResult(text: "error: \(failure.message)", isError: true, how: "not captured", captured: preview)
        case .success(let captured):
            if let seconds = captured.seconds {
                var text = "Recorded \(seconds) s of \(captured.label) from \(captured.source) as a video, \(captured.image.pixelWidth)x\(captured.image.pixelHeight) pixels, with no sound. "
                if length?.tooLong == true { text += "Recordings are at most \(DesktopCaptureRequest.maxSeconds) s, so it records \(seconds) s, not the length asked for. " }
                text += captured.onClipboard ? "The file is on the clipboard: paste it with cmd+v. " : "It is not on the clipboard. "
                text += "It is also saved at \(captured.path), for an attach control that asks for a file. The attached picture is the first frame. Nothing was sent."
                return DesktopToolResult(text: text, image: captured.image.preview, how: "recorded",
                                         captured: DesktopCapturePreview(thumbnail: captured.image.preview, line: DesktopCaptureText.recordedLine(seconds: seconds, label: captured.label)))
            }
            var text = "Captured the \(captured.label) from \(captured.source), \(captured.image.pixelWidth)x\(captured.image.pixelHeight) pixels. "
            text += captured.onClipboard ? "It is on the clipboard: paste it with cmd+v. " : "It is not on the clipboard. "
            text += "It is also saved at \(captured.path), for an attach control that asks for a file. The attached picture is a small copy to check it. Nothing was sent."
            return DesktopToolResult(text: text, image: captured.image.preview, how: "captured",
                                     captured: DesktopCapturePreview(thumbnail: captured.image.preview, line: DesktopCaptureText.line(label: captured.label)))
        }
    }
}
