import Foundation
import IronPetKit

/// Draws a chat widget and runs its clicks. The script runs in the dashboards engine with the `chatWidget` profile: no capability, no
/// terminal, web view, sheet or password field, and no image from a URL or a file. The saved tree is checked again here, so a client
/// never gets a node it must not draw.
package enum ChatWidgetRuntime {
    package static let maxScriptBytes = 32 * 1024
    package static let maxDataBytes = 32 * 1024
    package static let maxStateBytes = 16 * 1024
    package static let maxTreeBytes = 64 * 1024
    package static let maxNodes = 400
    package static let maxDepth = 16
    /// The time one render or one click may take.
    package static let deadline: TimeInterval = 2
    package static let maxWidgetsPerTurn = 5

    /// How many times a script was started by `render` or `click`. Tests read it to check that showing a saved widget runs nothing. Only tests read it, and a lost increment from two concurrent runs cannot change what they assert.
    nonisolated(unsafe) package static var runCount = 0

    /// The capabilities a chat widget has: it may ask for a prompt, which sends the person's text as their own message.
    private static let allowed: Set<String> = ["prompt"]

    package struct Failure: Error, LocalizedError, Equatable {
        package var message: String
        package init(_ message: String) { self.message = message }
        package var errorDescription: String? { message }
    }

    /// What a click did: the new state and view, and what the client or the chat must still do.
    package struct Clicked: Equatable {
        package var state: [String: ChatWidgetValue]
        package var tree: DashboardNode
        package var effects: [DashboardRuntime.Effect]
    }

    // MARK: Limits

    /// Checks the sizes of what an agent sent. Returns the problem, or nil.
    package static func problem(script: String, data: [String: ChatWidgetValue]) -> String? {
        if script.utf8.count > maxScriptBytes { return "the script is longer than \(maxScriptBytes / 1024) KiB" }
        if ChatWidgetValue.size(data) > maxDataBytes { return "data is larger than \(maxDataBytes / 1024) KiB" }
        return nil
    }

    // MARK: Running

    /// Draws the view for `data` with `state` over it.
    package static func render(script: String, data: [String: ChatWidgetValue], state: [String: ChatWidgetValue]) async throws -> DashboardNode {
        if let problem = problem(script: script, data: data) { throw Failure(problem) }
        runCount += 1
        let merged = ChatWidgetValue.dictionary(ChatWidget.merge(data: data, state: state))
        do {
            let rendered = try await DashboardRuntime.render(script: script, data: merged, allowed: allowed, host: DashboardRuntime.Host(),
                                                             deadline: deadline, profile: .chatWidget)
            return try sanitized(rendered.root)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure(message(error))
        }
    }

    /// Runs the handler `handler` the saved view named, with `value` for an input, and draws the view again with the new state.
    package static func click(script: String, data: [String: ChatWidgetValue], state: [String: ChatWidgetValue],
                              handler: String, value: String?) async throws -> Clicked {
        runCount += 1
        let merged = ChatWidgetValue.dictionary(ChatWidget.merge(data: data, state: state))
        let clicked: DashboardRuntime.Clicked
        do {
            clicked = try await DashboardRuntime.click(script: script, data: merged, allowed: allowed, host: DashboardRuntime.Host(), handler: handler,
                                                       value: value, deadline: deadline, profile: .chatWidget)
        } catch {
            throw Failure(message(error))
        }
        var next = state
        for (key, raw) in clicked.patch {
            guard let converted = ChatWidgetValue.from(raw) else { throw Failure("the handler set \(key) to something that is not JSON") }
            next[key] = converted
        }
        if ChatWidgetValue.size(next) > maxStateBytes { throw Failure("the widget's state would be larger than \(maxStateBytes / 1024) KiB") }
        let tree = try await render(script: script, data: data, state: next)
        return Clicked(state: next, tree: tree, effects: clicked.effects.filter { $0.kind == "prompt" || $0.kind == "open" })
    }

    /// Whether the script loads as a chat widget. Nothing else runs. Returns the problem, or nil.
    package static func check(_ script: String) -> String? {
        DashboardRuntime.check(script, profile: .chatWidget).map(DashboardRuntime.lineMessage)
    }

    private static func message(_ error: Error) -> String {
        (error as? DashboardRuntime.Failure)?.message ?? (error as? Failure)?.message ?? error.localizedDescription
    }

    // MARK: The saved tree

    /// Node types a chat widget never keeps: they reach outside the message.
    package static let refusedTypes: Set<String> = ["terminal", "web", "sheet", "securefield"]

    /// The tree without the nodes a chat widget may not have, and with no image address or file. Throws when it is too large.
    package static func sanitized(_ root: DashboardNode) throws -> DashboardNode {
        var count = 0
        guard let clean = try clean(root, depth: 1, count: &count) else {
            throw Failure("a chat widget cannot draw a \(root.type)")
        }
        guard let size = try? JSONEncoder().encode(clean).count, size <= maxTreeBytes else {
            throw Failure("the view is larger than \(maxTreeBytes / 1024) KiB")
        }
        return clean
    }

    private static func clean(_ node: DashboardNode, depth: Int, count: inout Int) throws -> DashboardNode? {
        if refusedTypes.contains(node.type) { return nil }
        guard depth <= maxDepth else { throw Failure("the view is nested deeper than \(maxDepth) levels") }
        count += 1
        guard count <= maxNodes else { throw Failure("the view has more than \(maxNodes) components") }
        var kept = node
        kept.url = nil
        kept.path = nil
        kept.html = nil
        kept.command = nil
        kept.approved = nil
        var children: [DashboardNode]?
        if let list = node.children {
            var found: [DashboardNode] = []
            for child in list { if let cleaned = try clean(child, depth: depth + 1, count: &count) { found.append(cleaned) } }
            children = found
        }
        kept.children = children
        if let list = node.footer {
            var found: [DashboardNode] = []
            for child in list { if let cleaned = try clean(child, depth: depth + 1, count: &count) { found.append(cleaned) } }
            kept.footer = found
        }
        if let tip = node.tooltip {
            kept.tooltip = try clean(tip.node, depth: depth + 1, count: &count).map(DashboardNodeBox.init)
        }
        if let tips = node.tooltips {
            var found: [DashboardNode?] = []
            for tip in tips {
                if let tip { found.append(try clean(tip, depth: depth + 1, count: &count)) } else { found.append(nil) }
            }
            kept.tooltips = found
        }
        return kept
    }
}
