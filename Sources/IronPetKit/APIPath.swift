import Foundation

/// The routes of the remote API (SPEC.md > Remote API). The Mac's `RemoteServer` registers the same strings.
public enum APIPath {
    public static let pair = "/v1/pair"
    /// `POST`: a phone asks a Mac to pair without a code from the Mac (issue 704). The Mac shows Allow.
    public static let pairAsk = "/v1/pair/ask"
    /// `POST`: the phone reveals the nonce it committed to in its ask. The Mac shows Allow after this.
    public static func pairReveal(_ id: String) -> String { "/v1/pair/\(id)/reveal" }
    public static func pairStatus(_ id: String) -> String { "/v1/pair/\(id)" }
    public static let deviceMe = "/v1/devices/me"
    /// `POST`: an already-paired device (an iPhone) requests a separate device token for an Apple Watch.
    public static let devicesWatch = "/v1/devices/watch"
    /// The inbox. The routes keep the name they had when the inbox held suggestions for the task list, so a phone and a Mac on
    /// different versions still reach each other.
    public static let suggestions = "/v1/suggestions"
    /// `PUT`: registers the agent on this phone as an agent of the Mac.
    public static let deviceAgent = "/v1/devices/me/agent"
    /// Marks the item done.
    public static func acceptSuggestion(_ id: String) -> String { "/v1/suggestions/\(id)/accept" }
    /// `POST`: an item the user typed in the phone's Inbox form.
    public static let manualSuggestion = "/v1/suggestions/manual"
    /// `POST`: replaces an open item's title, description, due date and labels.
    public static func editSuggestion(_ id: String) -> String { "/v1/suggestions/\(id)/edit" }
    /// `POST`: puts an item marked done during this run of the Mac back in the list, under a new id.
    public static func reopenSuggestion(_ id: String) -> String { "/v1/suggestions/\(id)/reopen" }
    /// `GET`: the items marked done today, newest first. An older Mac answers 404.
    public static let resolvedSuggestions = "/v1/suggestions/resolved"
    /// Removes the item. The Mac calls it "reject".
    public static func rejectSuggestion(_ id: String) -> String { "/v1/suggestions/\(id)/reject" }
    public static let events = "/v1/events"
    /// The voice socket: audio from the phone, transcripts and spoken replies from the Mac.
    public static let voice = "/v1/voice"
    /// The terminal socket: one pseudo-terminal of a dashboard's `Terminal` card. Keystrokes go to the Mac, output comes back.
    public static let terminal = "/v1/terminal"
    /// `GET` as a WebSocket: the phone opens the tool channel, and the Mac lists and calls the phone's tools over it.
    public static let phoneTools = "/v1/phone-tools"
    public static let pet = "/v1/pet"
    public static func trick(_ name: String) -> String { "/v1/pet/tricks/\(name)" }
    public static let bubbles = "/v1/bubbles"
    public static func bubbleAction(_ bubble: String, _ action: String) -> String { "/v1/bubbles/\(bubble)/actions/\(action)" }
    public static let agents = "/v1/agents"
    public static func agent(_ id: String) -> String { "/v1/agents/\(id)" }
    public static func acknowledgeAgent(_ id: String) -> String { "/v1/agents/\(id)/acknowledge" }
    public static func askAboutAgent(_ id: String) -> String { "/v1/agents/\(id)/ask" }
    /// The agents as records (`agent.list`, `agent.get`). `/v1/agents` above is the coding-agent sessions.
    public static let agentRecords = "/v1/agent-records"
    public static func agentRecord(_ id: String) -> String { "/v1/agent-records/\(id)" }
    /// The record a public id in chat names (`ironpet://meeting_9f3c1e`).
    public static func record(_ id: String) -> String { "/v1/records/\(id)" }
    public static let alerts = "/v1/alerts"
    public static let dismissAllAlerts = "/v1/alerts/dismiss-all"
    public static func dismissAlert(_ id: String) -> String { "/v1/alerts/\(id)/dismiss" }
    public static func askAboutAlert(_ id: String) -> String { "/v1/alerts/\(id)/ask" }
    public static let today = "/v1/today"
    public static let assetManifest = "/v1/assets/manifest"
    public static func asset(_ sha256: String) -> String { "/v1/assets/\(sha256)" }

    public static let chat = "/v1/chat/current"
    public static func chatMessage(_ id: String) -> String { "/v1/chat/messages/\(id)" }
    /// The image of an attachment message, as raw bytes.
    public static func chatMessageFile(_ id: String) -> String { "/v1/chat/messages/\(id)/file" }
    /// A preview of a file a reply named, by absolute path in the `path` query item.
    public static let filePreview = "/v1/files/preview"
    /// The entries of a folder a reply named, by absolute path in the `path` query item. A Mac without this route answers 404.
    public static let fileList = "/v1/files/list"
    public static let chatThreads = "/v1/chat/threads"
    /// Find over the whole chat, counted from the Mac's store.
    public static let chatFind = "/v1/chat/find"
    /// The messages from an old one up to a given one, for a jump to a match the phone has not loaded.
    public static let chatAround = "/v1/chat/around"
    public static func chatThread(_ id: String) -> String { "/v1/chat/threads/\(id)" }
    /// POST a message into a session by id. The Mac opens the session first when it is not open (sync step 4).
    public static func chatThreadMessages(_ id: String) -> String { "/v1/chat/threads/\(id)/messages" }
    /// GET the image of a message in a session by id.
    public static func chatThreadItemFile(_ id: String, item: String) -> String { "/v1/chat/threads/\(id)/items/\(item)/file" }
    /// POST a click on the widget of a message. The Mac runs the widget's script and answers with the widget as it is now.
    public static func chatThreadItemWidgetClick(_ id: String, item: String) -> String { "/v1/chat/threads/\(id)/items/\(item)/widget/click" }
    public static let chatSend = "/v1/chat/current/messages"
    public static let chatStop = "/v1/chat/current/stop"
    /// Stops one row of the background work list. A background id can hold `:`, so the client escapes it.
    public static func chatBackgroundStop(_ id: String) -> String {
        let id = escapedSegment(id)
        return "/v1/chat/background/\(id)/stop"
    }
    private static func escapedSegment(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/:"))) ?? text
    }
    public static let chatBackgroundClear = "/v1/chat/background/clear"
    public static func chatOpen(_ id: String) -> String { "/v1/chat/open/\(id)" }
    public static let chatNew = "/v1/chat/new"
    public static let chatOptions = "/v1/chat/options"
    public static func chatApproval(_ id: String) -> String { "/v1/chat/approvals/\(id)" }
    public static func chatForm(_ id: String) -> String { "/v1/chat/forms/\(id)" }
    public static func chatFormSubmit(_ id: String) -> String { "/v1/chat/forms/\(id)/submit" }
    public static func chatFormSkip(_ id: String) -> String { "/v1/chat/forms/\(id)/skip" }
    public static let uploads = "/v1/uploads"

    /// The user-defined dashboards. `GET` lists them, `view` gives the finished view of one, `click` runs a handler, and `PATCH` changes
    /// the icon or colour.
    public static let dashboards = "/v1/dashboards"
    public static func dashboard(_ id: String) -> String { "/v1/dashboards/\(id)" }
    public static func dashboardView(_ id: String) -> String { "/v1/dashboards/\(id)/view" }
    public static func dashboardClick(_ id: String) -> String { "/v1/dashboards/\(id)/click" }
    public static func dashboardBack(_ id: String) -> String { "/v1/dashboards/\(id)/back" }
    public static func dashboardAnswer(_ id: String) -> String { "/v1/dashboards/\(id)/answer" }
    public static func dashboardClose(_ id: String) -> String { "/v1/dashboards/\(id)/close" }
    public static func dashboardApprove(_ id: String) -> String { "/v1/dashboards/\(id)/approve" }
    public static func dashboardDeny(_ id: String) -> String { "/v1/dashboards/\(id)/deny" }
    public static func dashboardPost(_ id: String) -> String { "/v1/dashboards/\(id)/post" }
    public static let automations = "/v1/automations"
    public static func automation(_ id: String) -> String { "/v1/automations/\(id)" }
    public static func automationHistory(_ id: String) -> String { "/v1/automations/\(id)/history" }
    public static func automationLog(_ id: String) -> String { "/v1/automations/\(id)/log" }
    public static func pauseAutomation(_ id: String) -> String { "/v1/automations/\(id)/pause" }
    public static func resumeAutomation(_ id: String) -> String { "/v1/automations/\(id)/resume" }
    public static func runAutomation(_ id: String) -> String { "/v1/automations/\(id)/run-now" }
    public static let requestAutomation = "/v1/automations/request"

    public static let memory = "/v1/memory"
    public static func memoryPage(_ ref: String) -> String { "/v1/memory/pages/\(ref)" }
    public static func memoryFact(_ ref: String) -> String { "/v1/memory/facts/\(ref)" }
    public static let memoryFacts = "/v1/memory/facts"
    public static func memoryFactEdit(_ ref: String) -> String { "/v1/memory/facts/\(ref)/edit" }
    public static func memoryFactPin(_ ref: String) -> String { "/v1/memory/facts/\(ref)/pin" }
    public static let meetings = "/v1/meetings"
    public static let meetingState = "/v1/meetings/state"
    public static let stopMeeting = "/v1/meetings/stop"
    public static func meeting(_ id: String) -> String { "/v1/meetings/\(id)" }
    public static func meetingSummary(_ id: String) -> String { "/v1/meetings/\(id)/summary" }
    public static func meetingTranscript(_ id: String) -> String { "/v1/meetings/\(id)/transcript" }
    public static func regenerateMeeting(_ id: String) -> String { "/v1/meetings/\(id)/regenerate" }
    public static func askAboutMeeting(_ id: String) -> String { "/v1/meetings/\(id)/ask" }
    public static let meetingUploads = "/v1/meeting-uploads"
    public static func meetingUpload(_ id: String) -> String { "/v1/meeting-uploads/\(id)" }
    public static func completeMeetingUpload(_ id: String) -> String { "/v1/meeting-uploads/\(id)/complete" }
    public static func meetingRecordingChunk(_ id: String, index: Int) -> String { "/v1/meeting-recordings/\(id)/chunks/\(index)" }
    public static func completeMeetingRecording(_ id: String) -> String { "/v1/meeting-recordings/\(id)/complete" }

    public static let screenStatus = "/v1/screen/status"
    public static let screenChanges = "/v1/screen/changes"
    public static func screenCapture(_ id: Int) -> String { "/v1/screen/captures/\(id)" }
    public static let screenSearch = "/v1/screen/search"
    public static let screenPause = "/v1/screen/pause"
    /// `GET`: the tools a Mac serves. `POST toolsCall`: runs one. `POST toolApproval(id)`: answers the approval a call raised.
    public static let tools = "/v1/tools"
    public static let toolsCall = "/v1/tools/call"
    public static func toolApproval(_ id: String) -> String { "/v1/tools/approvals/\(id)" }

    public static let settings = "/v1/settings"
    public static let settingsPets = "/v1/settings/pets"
    public static let settingsPet = "/v1/settings/pet"
    /// POST the raw bytes of a JPEG, PNG or HEIC image to make it the custom chat background.
    public static let settingsBackground = "/v1/settings/background"
    public static let usage = "/v1/usage"
    /// The change log exchange. POST a vector to `syncChanges` for a page of the changes this device lacks, and POST a `SyncPush` to
    /// `syncPush` with the changes the Mac lacks.
    public static let syncChanges = "/v1/sync/changes"
    public static let syncPush = "/v1/sync/push"
    /// PUT a `PeerTokenOffer`: a Mac that paired to this one gives it a token for itself (sync step 4, decision 4).
    public static let syncPeerToken = "/v1/sync/peer-token"
    /// A meeting's compressed audio, by the meeting's `meeting_` id (sync step 7c). GET `?offset=&length=` reads a slice and names the file's
    /// size in `X-IronPet-Audio-Total`; PUT `?offset=&total=` with the raw slice as the body sends one.
    public static func syncMeetingAudio(_ ref: String) -> String { "/v1/sync/meetings/\(ref)/audio" }
    /// GET what the device holds of a meeting's audio: `{"have", "complete"}`.
    public static func syncMeetingAudioState(_ ref: String) -> String { "/v1/sync/meetings/\(ref)/audio/state" }
}
