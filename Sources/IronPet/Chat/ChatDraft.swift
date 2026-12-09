import Foundation

/// The text in the chat input, apart from `ChatViewModel` because `ChatView` observes the whole model and a change there lays out
/// every message of the transcript again. Only the composer observes the draft.
@MainActor
final class ChatDraft: ObservableObject {
    @Published var text = "" {
        didSet { onChange(oldValue) }
    }
    /// Called with the old text after every change, typed or set in code. `ChatViewModel` saves the draft and splits off long text.
    var onChange: (String) -> Void = { _ in }
}
