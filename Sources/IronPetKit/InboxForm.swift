import Foundation

/// The state of the phone's form that adds an inbox item or edits an open one, and the rules both the Mac's routes and the phone's own
/// store apply to it. The Mac's `InboxEditForm` has the same shape; this one lives in IronPetKit because the iPhone cannot reach core.
public struct InboxForm: Equatable, Sendable {
    public static let maxTitle = 200
    public static let maxNotes = 4096

    /// A blank form for a new item.
    public init() {}

    /// A form filled from an open item.
    public init(title: String, notes: String = "", due: String? = nil, labels: [String] = []) {
        self.title = title
        self.notes = notes
        self.due = due
        self.labels = InboxLabels.clean(labels)
    }

    public var title = ""
    /// The description.
    public var notes = ""
    /// `yyyy-MM-dd`, or the text an item arrived with ("Friday" from a meeting) until the user picks a date. Nil is no due date.
    public var due: String?
    public var labels: [String] = []
    /// What the user has typed in the label field and not yet added.
    public var typedLabel = ""

    /// A title is required. The Mac and the phone's store check the same rule.
    public var canSave: Bool { !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    // MARK: Due date

    /// The due date as a date, or nil when there is none or the text is not a `yyyy-MM-dd` date.
    public var dueDate: Date? {
        get { due.flatMap { Self.parse($0) } }
        set { due = newValue.map { Self.format($0) } }
    }

    /// Text from a meeting that is not a date. It stays on the item until the user picks a date or clears it.
    public var dueText: String? {
        guard let due, !due.isEmpty, dueDate == nil else { return nil }
        return due
    }

    private static func formatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    static func parse(_ text: String) -> Date? { formatter().date(from: text) }
    static func format(_ date: Date) -> String { formatter().string(from: date) }

    // MARK: Labels

    /// Adds the typed label, or the one given, unless the item has it in any case. Clears the field.
    public mutating func addLabel(_ label: String? = nil) {
        let text = label ?? typedLabel
        typedLabel = ""
        labels = InboxLabels.clean(labels + [text])
    }

    public mutating func removeLabel(_ label: String) {
        labels.removeAll { InboxLabels.contains([$0], label) }
    }

    /// The labels already in use that start with what the user typed, for the suggestions under the field.
    public func suggestions(used: [String]) -> [String] {
        InboxLabels.suggestions(typed: typedLabel, used: used, chosen: labels)
    }

    // MARK: Checked values

    /// What the form saves: the title on one line, the description, a date that is `yyyy-MM-dd`, and the cleaned labels. A label still
    /// in the field counts, so a person who types one and taps Save does not lose it. `keepingDue` is the due text the item already has,
    /// which stays when it is not a date.
    public func validated(keepingDue existing: String? = nil) throws -> Values {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        guard !clean.isEmpty else { throw InboxFormError("The title is empty.") }
        guard clean.count <= Self.maxTitle else { throw InboxFormError("The title is longer than \(Self.maxTitle) characters.") }
        guard notes.utf8.count <= Self.maxNotes else { throw InboxFormError("The description is longer than \(Self.maxNotes) bytes.") }
        let raw = due?.trimmingCharacters(in: .whitespaces) ?? ""
        let date: String?
        if raw.isEmpty {
            date = nil
        } else if raw == existing || Self.parse(raw).map({ Self.format($0) == raw }) == true {
            date = raw
        } else {
            throw InboxFormError("The due date must be a date such as 2026-11-20.")
        }
        var pending = self
        if !typedLabel.trimmingCharacters(in: .whitespaces).isEmpty { pending.addLabel() }
        return Values(title: clean, notes: notes, due: date, labels: InboxLabels.clean(pending.labels))
    }

    public struct Values: Equatable, Sendable {
        public var title: String
        public var notes: String
        public var due: String?
        public var labels: [String]
    }
}

/// Why a form cannot be saved, in a sentence for the person.
public struct InboxFormError: Error, LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

extension RemoteSuggestion {
    /// The form for editing this item.
    public var form: InboxForm { InboxForm(title: title, notes: notes, due: due, labels: labels) }

    /// Every label on `items`, once each, sorted.
    public static func labelsInUse(_ items: [RemoteSuggestion]) -> [String] { InboxLabels.inUse(items.map(\.labels)) }

    /// The items that carry `label` in any case. With no label, all of them.
    public static func filter(_ items: [RemoteSuggestion], label: String?) -> [RemoteSuggestion] {
        guard let label, !label.isEmpty else { return items }
        return items.filter { InboxLabels.contains($0.labels, label) }
    }
}

extension InboxEntry {
    /// The form for editing this item.
    public var form: InboxForm { InboxForm(title: title, notes: notes, due: due, labels: labels) }

    /// Every label on `items`, once each, sorted.
    public static func labelsInUse(_ items: [InboxEntry]) -> [String] { InboxLabels.inUse(items.map(\.labels)) }

    /// The items that carry `label` in any case. With no label, all of them.
    public static func filter(_ items: [InboxEntry], label: String?) -> [InboxEntry] {
        guard let label, !label.isEmpty else { return items }
        return items.filter { InboxLabels.contains($0.labels, label) }
    }
}

/// Where the phone's Inbox form saves: the paired Mac, or the phone's own database. The Inbox screen writes against this, so it
/// works over either one. Both validate the form and answer the item as the list shows it.
public protocol InboxEditBackend: Sendable {
    func addItem(_ form: InboxForm) async throws -> RemoteSuggestion
    func editItem(id: String, _ form: InboxForm) async throws -> RemoteSuggestion
}

extension IronPetClient: InboxEditBackend {
    public func addItem(_ form: InboxForm) async throws -> RemoteSuggestion {
        let v = try form.validated()
        return try await addSuggestion(title: v.title, notes: v.notes, due: v.due, labels: v.labels)
    }

    public func editItem(id: String, _ form: InboxForm) async throws -> RemoteSuggestion {
        // The Mac checks the date against the item it has, so text such as "Friday" that the form did not change goes through.
        let v = try form.validated(keepingDue: form.due)
        return try await editSuggestion(id: id, title: v.title, notes: v.notes, due: v.due, labels: v.labels)
    }
}

extension CachedInboxRemote: InboxEditBackend {
    public func addItem(_ form: InboxForm) async throws -> RemoteSuggestion {
        let entry = try await addByHand(form)
        return RemoteSuggestion(entry)
    }

    public func editItem(id: String, _ form: InboxForm) async throws -> RemoteSuggestion {
        RemoteSuggestion(try await edit(id: id, form))
    }
}

extension RemoteSuggestion {
    /// An item of the phone's own inbox. One the user filed on the phone shows under "You". One that came through sync has the sources,
    /// link, created time and origin its device logged.
    public init(_ entry: InboxEntry) {
        // An item the user filed on the phone and then reopened is logged as the user's own agent, and stays a user item.
        let own = entry.automation == "agent:user"
        let origin = entry.meeting != nil ? "meeting" : entry.automation != nil && !own ? "automation" : "user"
        let detail = entry.meeting ?? (own ? nil : entry.automation).map { id in entry.automationName.map { "\($0) (\(id))" } ?? id }
        self.init(id: entry.id, title: entry.title, created: entry.created ?? Date(timeIntervalSince1970: 1_700_000_000), origin: origin,
                  originDetail: detail, due: entry.due, notes: entry.notes, url: entry.url, waitingOn: entry.waitingOn,
                  sourceRef: entry.sourceRef.map { RemoteJSON(reference: $0) },
                  sources: entry.sources.isEmpty ? [RemoteSource(kind: "user", ref: "inbox")] : entry.sources, labels: entry.labels)
    }
}
