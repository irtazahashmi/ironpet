import XCTest

/// #710 S4: the transcript tests of the computer's chat, run again on a phone session. Each subclass inherits every test of its base
/// class and changes only the surface. A step that needs the Mac skips itself on a phone session and says why in the base class.
///
/// Classes that stay on the computer's chat only, and why:
/// - `ChatParityUITests`: its fixture holds item kinds only a Mac produces (notice, screenshot, form), which the phone agent never writes.
/// - `ChatFormPagesUITests`: the questions are the Mac agent's elicitation forms, and the phone agent asks none.
/// - `ChatCacheUITests`: it checks the saved copy of a Mac's chat that shows before the Mac answers. A phone chat has no remote to wait for.
/// - `ChatFileLinksUITests`: it opens files through the Mac's `/v1/files` route, and the phone agent has no files.
/// - `ChatOutboxUITests` is gone: its flow is in `ChatSendStatesUITests`, and the phone agent is always reachable.
///
/// The variants of Find, Selection, SwipeReply, MenuKeyboard, Mermaid and TextSize are gone (#808). They drive the same view through
/// the same data path as the computer's chat.

final class PhoneChatPagingUITests: ChatPagingUITests {
    override var surface: ChatSurface { .phone }
}

final class PhoneChatStreamingUITests: ChatStreamingUITests {
    override var surface: ChatSurface { .phone }
}

final class PhoneChatSendStatesUITests: ChatSendStatesUITests {
    override var surface: ChatSurface { .phone }
}
