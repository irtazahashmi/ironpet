import Foundation
import IronPetKit

/// What a click on a widget did.
package struct ChatWidgetClickResult: Equatable {
    package init(widget: ChatWidget, effects: [DashboardRuntime.Effect] = [], problem: String? = nil) {
        self.widget = widget
        self.effects = effects
        self.problem = problem
    }

    /// The widget as it is now. After a refused click it is the one the client already had, or the current one when it was stale.
    package var widget: ChatWidget
    /// What the client does itself: `open` with a link. A prompt is already sent.
    package var effects: [DashboardRuntime.Effect]
    /// Why the click did nothing, or what went wrong after it ran, in words the person can read.
    package var problem: String?
}

extension ChatWidget {
    /// What a client draws: the view and its revision, without the script and the data.
    package var wire: RemoteChatWidget { RemoteChatWidget(tree: tree, title: title, revision: revision) }
}

extension ChatWidgetClickResult {
    package var wire: RemoteChatWidgetClick {
        RemoteChatWidgetClick(widget: widget.wire, effects: effects.map { RemoteDashboardEffect(kind: $0.kind, value: $0.value) }, problem: problem)
    }
}

/// `chat.widgetClick`: a click on the widget of a message, from a client that runs no script.
package struct ChatWidgetClickCall: Codable, Equatable {
    package init(thread: String, item: String, handler: String, value: String? = nil, revision: Int, origin: ChatOrigin? = nil, agentId: String? = nil) {
        self.thread = thread
        self.item = item
        self.handler = handler
        self.value = value
        self.revision = revision
        self.origin = origin
        self.agentId = agentId
    }

    package var thread: String
    package var item: String
    package var handler: String
    package var value: String?
    package var revision: Int
    /// Who clicked: a prompt the widget sends is that sender's message. Nil is the Mac's own input.
    package var origin: ChatOrigin?
    /// The agent whose chat holds the thread. Nil is agent 1.
    package var agentId: String?
}

extension ChatAPI {
    /// The text a stale click is answered with.
    package static let staleWidgetProblem = "the widget changed; try again"

    // MARK: Showing a widget

    /// Runs the agent's script, and adds an assistant message with the widget to the chat of the calling agent. `agent` is the agent
    /// the call comes from; nil is agent 1. Refuses when that chat is not answering now, so a widget never lands in a chat the agent is
    /// not writing to. Nothing is added when the script fails.
    package func showWidget(agent: String?, script: String, data: [String: Any], text: String, title: String?) async -> Result<UUID, ChatWidgetRuntime.Failure> {
        let target: ChatAPI
        do { target = try chatFor?(agent) ?? self } catch { return .failure(.init((error as? APIError)?.message ?? error.localizedDescription)) }
        let session = target.chatSession
        guard session.isRunning else { return .failure(.init("chat_widget_show works only while you answer in the chat")) }
        guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(.init("script is required")) }
        let version = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !version.isEmpty else {
            return .failure(.init("text is required: it is what a client that does not draw widgets shows"))
        }
        guard let values = ChatWidgetValue.object(data) else { return .failure(.init("data must be a JSON object")) }
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let tree = try await ChatWidgetRuntime.render(script: script, data: values, state: [:])
            let widget = ChatWidget(script: script, data: values, tree: tree, title: name?.isEmpty == false ? String(name!.prefix(120)) : nil)
            return session.showWidget(text: version, widget: widget)
        } catch {
            return .failure(.init((error as? ChatWidgetRuntime.Failure)?.message ?? error.localizedDescription))
        }
    }

    // MARK: Clicking

    /// Runs the handler `handler` of the widget on the message `item`, for a client that drew the widget's tree. `thread` is the saved
    /// thread the message is in, or nil for the open chat. `revision` is the one the client saw: a click on an older view runs nothing.
    /// A prompt the handler asks for goes into the widget's thread as the person's message from `origin` (nil is the Mac's own input),
    /// the way a typed message does, so it queues behind a running turn.
    package func widgetClick(thread: String?, item id: UUID, handler: String, value: String?, revision: Int, origin: ChatOrigin?) async throws -> ChatWidgetClickResult {
        let session = chatSession
        let inOpenChat = thread == nil || thread == session.threadID
        var stored: ChatThread?
        var found: ChatItem?
        if inOpenChat, let held = session.items.first(where: { $0.id == id }) {
            guard session.isLocalThread else { throw APIError.unsupported("this chat runs on another device, which alone can run its widgets") }
            found = held
        } else if let thread {
            session.threadSaver.flush(id: thread)
            guard let header = ThreadStore.header(thread) else { throw APIError.notFound("no thread with id \"\(thread)\"") }
            guard ThreadStore.isLocal(header) else { throw APIError.unsupported("this chat runs on another device, which alone can run its widgets") }
            stored = ThreadStore.hydrate(header)
            found = stored?.items.first { $0.id == id }
        }
        guard let item = found, let current = item.widget else { throw APIError.notFound("no widget on message \"\(id.uuidString)\"") }
        guard revision == current.revision else { return ChatWidgetClickResult(widget: current, problem: Self.staleWidgetProblem) }

        let clicked: ChatWidgetRuntime.Clicked
        do {
            clicked = try await ChatWidgetRuntime.click(script: current.script, data: current.data, state: current.state, handler: handler, value: value)
        } catch {
            return ChatWidgetClickResult(widget: current, problem: (error as? ChatWidgetRuntime.Failure)?.message ?? error.localizedDescription)
        }
        // The widget may have changed while the script ran. The click then applies to nothing.
        let now = inOpenChat ? session.items.first(where: { $0.id == id })?.widget : nil
        if let now, now.revision != current.revision { return ChatWidgetClickResult(widget: now, problem: Self.staleWidgetProblem) }

        var next = current
        if clicked.state != current.state || clicked.tree != current.tree {
            next.state = clicked.state
            next.tree = clicked.tree
            next.revision = current.revision + 1
            if inOpenChat, session.updateWidget(id, to: next) {
                // Held by the open chat, which saved it.
            } else if var thread = stored, let index = thread.items.firstIndex(where: { $0.id == id }) {
                thread.items[index].widget = next
                ThreadStore.save(thread)
            }
        }

        var problem: String?
        var effects: [DashboardRuntime.Effect] = []
        for effect in clicked.effects {
            switch effect.kind {
            case "open": effects.append(effect)
            case "prompt":
                guard let text = effect.value else { continue }
                if let failure = await sendPrompt(text, thread: thread, origin: origin) { problem = failure }
            default: break
            }
        }
        return ChatWidgetClickResult(widget: next, effects: effects, problem: problem)
    }

    /// `widgetClick` for a call that names the message by text.
    package func widgetClick(_ call: ChatWidgetClickCall) async throws -> RemoteChatWidgetClick {
        guard let id = UUID(uuidString: call.item) else { throw APIError.invalid("\"\(call.item)\" is not a message id") }
        guard !call.handler.isEmpty else { throw APIError.invalid("handler is required") }
        return try await widgetClick(thread: call.thread, item: id, handler: call.handler, value: call.value, revision: call.revision, origin: call.origin).wire
    }

    /// Sends a widget's prompt as the person's message. Returns why it was not sent, or nil.
    private func sendPrompt(_ text: String, thread: String?, origin: ChatOrigin?) async -> String? {
        let session = chatSession
        do {
            if let thread, thread != session.threadID {
                // Another thread is the widget's. It opens first, unless the chat is busy with something else.
                guard !session.isRunning else { return "the agent is working in another chat; open this chat and ask again" }
                try await openThread(thread)
            }
            _ = try await send(SendChatRequest(text: text, origin: origin))
            return nil
        } catch {
            return (error as? APIError)?.message ?? error.localizedDescription
        }
    }
}
