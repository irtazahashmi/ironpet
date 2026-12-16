import Foundation

/// What the Pet screen of a Mac draws: the pet's name, mood, badge, tricks, accent and background, and the bubbles beside it. It is
/// `RemotePet` and `RemoteBubble` as the live Pet screen reads them, plus the content hashes of the sheet and the background picture, which
/// the phone finds in its asset cache while the Mac is away.
public struct SyncedPetState: Equatable, Sendable {
    public var pet: RemotePet
    public var bubbles: [RemoteBubble]
    /// The hash of the sprite sheet in use (`pet.sprite` in the Mac's asset manifest). Nil when the Mac has no sheet to download.
    public var spriteHash: String?
    /// The hash of the custom background picture. Nil unless `pet.background` is `custom`.
    public var backgroundHash: String?

    public init(pet: RemotePet, bubbles: [RemoteBubble] = [], spriteHash: String? = nil, backgroundHash: String? = nil) {
        self.pet = pet
        self.bubbles = bubbles
        self.spriteHash = spriteHash
        self.backgroundHash = backgroundHash
    }
}

/// The Pet screen of a Mac as the phone draws it. A Mac logs one `pet_state` record under its own node id and replaces its fields when
/// the pet or a bubble changes. Nothing deletes the record, so the log holds one record per Mac, and keeps only the latest change of each
/// field (`pruneSuperseded`), however often the mood changes.
///
/// The fields are what the screen draws, each text cut to a length, and a state has at most `maxPetBubbles` bubbles. A bubble carries the
/// text and the buttons its card draws. It never carries the notification behind it, a decision only the Mac may take (those bubbles have
/// no buttons), chat text, terminal output or an expiry.
extension SyncLog {
    package static let petState = "pet_state"

    /// `bubbles` and `tricks` are JSON arrays as text, the rest plain values.
    package static let petStateFields = ["name", "mood", "badge", "tricks", "background", "accent", "accent_dark", "sprite_hash", "background_hash", "bubbles"]

    /// The most bubbles a Mac logs, in the order the screen shows them.
    package static let maxPetBubbles = 10
    private static let maxPetTricks = 30
    private static let maxPetBubbleLines = 8
    private static let maxPetBubbleActions = 4
    private static let petTextLimit = 500

    /// The record id of the Mac `node`.
    package static func petStateID(node: String) -> String { node }

    /// A state as the fields of its record: what the screen draws, cut to a length and to `maxPetBubbles` bubbles.
    package static func petStateFields(_ state: SyncedPetState) -> [(String, Database.Value)] {
        func cut(_ text: String, _ limit: Int = petTextLimit) -> String { String(text.prefix(limit)) }
        let bubbles = state.bubbles.prefix(maxPetBubbles).map { bubble in
            RemoteBubble(id: cut(bubble.id, 200), symbol: cut(bubble.symbol, 100), title: cut(bubble.title), subtitle: bubble.subtitle.map { cut($0) },
                         body: bubble.macOnly ? nil : bubble.body.map { cut($0) },
                         lines: bubble.macOnly ? [] : bubble.lines.prefix(maxPetBubbleLines).map { cut($0) },
                         actions: bubble.actions.prefix(maxPetBubbleActions).map { RemoteBubbleAction(id: cut($0.id, 200), title: cut($0.title, 100), style: cut($0.style, 20)) },
                         macOnly: bubble.macOnly)
        }
        let pet = state.pet
        return [
            ("name", cut(pet.name, 200)), ("mood", cut(pet.mood, 100)), ("badge", Int64(max(0, pet.badge))),
            ("tricks", encodePetJSON(pet.tricks.prefix(maxPetTricks).map { cut($0, 100) })), ("background", cut(pet.background, 100)),
            ("accent", pet.accent.map { cut($0, 20) }), ("accent_dark", pet.accentDark.map { cut($0, 20) }),
            ("sprite_hash", state.spriteHash.map { cut($0, 100) }), ("background_hash", state.backgroundHash.map { cut($0, 100) }),
            ("bubbles", encodePetJSON(Array(bubbles))),
        ]
    }

    /// The fields as text, for a writer to tell whether the state changed since it logged it.
    package static func petStateContent(_ state: SyncedPetState) -> String {
        petStateFields(state).map { "\($0.0)=\(json($0.1))" }.joined(separator: "\n")
    }

    /// Logs the state of this node. The log writes only the fields whose value differs, and the changes a new value replaced are removed,
    /// so the log keeps the latest value of each field and not every mood the pet had. Does nothing when the database has no change log.
    package static func logPetState(_ db: Database.Connection, _ state: SyncedPetState, node: String, now: Date = Date()) throws {
        try log(db, Snapshot(type: petState, id: petStateID(node: node), fields: petStateFields(state)), agent: nil, now: now)
        try pruneSuperseded(db, petState)
    }

    /// Removes the changes of `type` that a later change of the same field replaced. `sync_versions` holds the latest one of each field.
    /// For a record that is replaced as a whole and read from its latest fields only, since an older value is of no use to a device that
    /// has not synced: the newest one replaces it.
    package static func pruneSuperseded(_ db: Database.Connection, _ type: String) throws {
        try db.execute("""
            DELETE FROM sync_changes WHERE record_type = ? AND NOT EXISTS (
                SELECT 1 FROM sync_versions v WHERE v.record_type = sync_changes.record_type AND v.record_id = sync_changes.record_id
                AND v.field = sync_changes.field AND v.version = sync_changes.version)
            """, [type])
    }

    /// The state of the Mac `node` as that Mac logged it. Nil before the Mac logged one, and for a record with a field another node
    /// changed or one this version cannot read.
    package static func petState(_ db: Database.Connection, node: String) throws -> SyncedPetState? {
        let id = petStateID(node: node)
        guard let record = try syncedRecords(db, type: petState, node: node, prefix: id).first(where: { $0.key == id })?.value, !record.deleted,
              let name = record.text("name"), let mood = record.text("mood"), let badge = record.number("badge"),
              let tricksJSON = record.text("tricks"), let bubblesJSON = record.text("bubbles"),
              let tricks = try? JSONDecoder().decode([String].self, from: Data(tricksJSON.utf8)),
              let bubbles = try? JSONDecoder().decode([RemoteBubble].self, from: Data(bubblesJSON.utf8)) else { return nil }
        let spriteHash = record.text("sprite_hash"), backgroundHash = record.text("background_hash")
        let pet = RemotePet(name: name, mood: mood, badge: Int(badge), tricks: tricks, background: record.text("background") ?? ChatBackgrounds.defaultID,
                            sprite: spriteHash == nil ? nil : "pet.sprite", backgroundAsset: backgroundHash == nil ? nil : "chat.background",
                            accent: record.text("accent"), accentDark: record.text("accent_dark"))
        return SyncedPetState(pet: pet, bubbles: Array(bubbles.prefix(maxPetBubbles)), spriteHash: spriteHash, backgroundHash: backgroundHash)
    }

    private static func encodePetJSON<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }
}
