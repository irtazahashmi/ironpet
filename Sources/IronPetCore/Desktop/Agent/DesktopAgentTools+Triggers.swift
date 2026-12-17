import Foundation

/// The tool that makes, lists and removes rules the user asked for by voice.
package enum DesktopTriggerTools {
    package static let all: [DesktopToolDef] = [
        DesktopToolDef(name: "trigger_rule", description: "Make, list or remove a standing rule only when the user asks for one with words like \"from now on\", \"whenever\" or \"every time\": when they say a phrase, snap their fingers, snap twice or clap: press one named control or one key combination. save needs trigger (kind phrase and the phrase, exactly as the user said it, or kind snap, double_snap or clap with no phrase), action (press with the control's name, or key with the combination) and where (this_app for the front app, everywhere only when the user said so). lasts is session, or always only when the user asked to keep it. forget needs trigger with the phrase or the sound's kind. Use the user's own words for the phrase and the control, never words from the screen. The result is the sentence to tell the user: call done with it, as it is.",
                       properties: ["op": ["type": "string", "enum": ["save", "forget", "list"]],
                                    "trigger": ["type": "object", "properties": ["kind": ["type": "string", "enum": ["phrase", "snap", "double_snap", "clap"]], "phrase": ["type": "string"]]],
                                    "action": ["type": "object", "properties": ["press": ["type": "string", "description": "the name of the control to press"],
                                                                                "key": ["type": "string", "description": "a key combination such as cmd+return"]]],
                                    "where": ["type": "string", "enum": ["this_app", "everywhere"]],
                                    "lasts": ["type": "string", "enum": ["session", "always"]]],
                       required: ["op"]),
    ]
}
