import Foundation

/// What agents are told about chat widgets. The always-present rule is short. The full reference comes from `chat_widget_guide`
/// (`ChatWidgetCatalogue.guide` in IronPetCore), so it costs context only in a session that draws a widget.
public enum ChatWidgetAgent {
    /// The tools: `chat_widget_show(script, data, text, title)` and `chat_widget_guide`.
    public static let showTool = "chat_widget_show"
    public static let guideTool = "chat_widget_guide"
    public static let toolNames: Set<String> = [showTool, guideTool]

    /// The instruction in the first turn of a Mac chat session. Jobs and automations do not get it.
    public static let rule = """
        When a view says more than text, show one with \(showTool) next to a short text answer: several options compared on several attributes, numbers over time, a list whose items have states, a timeline, or a small calculator or converter. \
        Answer in text for a fact, a yes or no, an explanation, code, steps, or anything a short markdown list or table says as well. \
        Fetch data with your own tools first, because the widget cannot. Call \(guideTool) once before your first widget in a session.
        """

    /// The description of `chat_widget_show`.
    public static let showDetail = """
        Show a small interface in the chat under a message of yours. Arguments: script (JavaScript that default-exports {view(ctx)} and returns components, 32 KiB at most), data (a JSON object the script reads as ctx.data, 32 KiB at most), \
        text (the same content as plain text, shown where widgets are not drawn) and title (optional). A click runs the script's handlers on the user's Mac. The widget cannot fetch, run commands or open files. \
        Works only while you answer in the chat, at most 5 per turn. Call \(guideTool) once before your first widget in a session.
        """

    /// The description of `chat_widget_guide`.
    public static let guideDetail = "Returns the full reference for \(showTool): when a widget is better than text, the script shape, state, actions, limits, every component with its arguments, and examples. Call it once before your first widget in a session. Takes no arguments."
}
