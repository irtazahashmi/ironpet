import Foundation

/// One slice of a meeting's compressed audio, and the size of the whole file it is cut from.
public struct MeetingAudioSlice: Equatable, Sendable {
    public var data: Data
    public var total: Int64

    public init(data: Data, total: Int64) {
        self.data = data
        self.total = total
    }
}

/// What a device holds of a meeting's audio: the bytes of the file, or of the part that arrived so far.
public struct MeetingAudioProgress: Codable, Equatable, Sendable {
    public var have: Int64
    public var complete: Bool

    public init(have: Int64, complete: Bool) {
        self.have = have
        self.complete = complete
    }
}

/// Why a slice was refused. `gap` carries what the receiver holds, so the sender goes on from there.
public enum MeetingAudioFailure: Error, Equatable, LocalizedError {
    case gap(have: Int64)
    case tooLarge
    case invalid(String)

    public var errorDescription: String? {
        switch self {
        case .gap(let have): return "The audio arrived out of order; \(have) bytes are stored."
        case .tooLarge: return "The audio is larger than a meeting can have."
        case .invalid(let message): return message
        }
    }
}

/// The device a node exchanges meeting audio with: the Mac, seen from the phone, or another Mac. The audio is a file per meeting, named
/// by the meeting's `meeting_` id and moved in slices, so a transfer cut off on the way goes on from the bytes that arrived.
public protocol MeetingAudioPeer: Sendable {
    /// Up to `length` bytes of the meeting's audio from `offset`. Nil when the peer has no audio for the meeting.
    func meetingAudio(ref: String, offset: Int64, length: Int) async throws -> MeetingAudioSlice?
    /// What the peer holds of the meeting's audio. Nil when the peer does not know the meeting yet.
    func meetingAudioProgress(ref: String) async throws -> MeetingAudioProgress?
    /// Sends the slice at `offset` of a file of `total` bytes. The peer answers what it holds, and moves the file into place when the
    /// last slice arrived.
    func sendMeetingAudio(ref: String, offset: Int64, total: Int64, data: Data) async throws -> MeetingAudioProgress
}

/// A meeting, as the audio exchange names it.
public struct MeetingAudioItem: Equatable, Sendable {
    public var ref: String
    public var startedAt: Date

    public init(ref: String, startedAt: Date) {
        self.ref = ref
        self.startedAt = startedAt
    }
}

/// Where a node keeps the audio it has and receives the audio it lacks: the meeting folders on the Mac, a folder of files on the phone.
public protocol MeetingAudioStorage: Sendable {
    /// Meetings another device recorded, whose audio is not stored here. Read on every pass, so it follows the records that synced.
    func wanted() -> [MeetingAudioItem]
    /// Where received audio is stored once complete. The file in its `.part` sibling is the audio that is still arriving.
    func destination(ref: String) -> URL
    /// Meetings this node recorded, which another device may lack.
    func offered() -> [MeetingAudioItem]
    /// The compressed audio of a meeting this node recorded, made from the recording the first time. Nil when it has none.
    func file(ref: String) async throws -> URL?
    func hasPushed(ref: String, peer: String) -> Bool
    func markPushed(ref: String, peer: String)
}

/// Writes slices of a meeting's audio into place. Used by the Mac for what a device sends it and by `MeetingAudioSync` for what it fetches.
public enum MeetingAudioReceiver {
    /// The most audio one meeting may have, which keeps a wrong `total` from filling the disk. One hour at the default rate is 14 MB.
    public static let maxBytes: Int64 = 1 << 30

    public static func part(of destination: URL) -> URL { destination.appendingPathExtension("part") }

    /// Beside the part file: the size of the whole file the part was started for.
    private static func totalFile(of destination: URL) -> URL { destination.appendingPathExtension("part").appendingPathExtension("total") }

    /// The size the part file was started for. Nil when there is no part or it was started before sizes were noted.
    public static func partTotal(of destination: URL) -> Int64? {
        (try? String(contentsOf: totalFile(of: destination), encoding: .utf8)).flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// Deletes the part file and the size noted beside it.
    public static func removePart(of destination: URL) {
        try? FileManager.default.removeItem(at: part(of: destination))
        try? FileManager.default.removeItem(at: totalFile(of: destination))
    }

    /// What is stored at `destination`.
    public static func progress(_ destination: URL) -> MeetingAudioProgress {
        if let size = size(destination) { return MeetingAudioProgress(have: size, complete: true) }
        return MeetingAudioProgress(have: size(part(of: destination)) ?? 0, complete: false)
    }

    /// Appends `data`, which starts at `offset` of a file of `total` bytes, to the part file, and moves the part to `destination` when
    /// the file is whole. A slice that starts before the stored end is a repeat after a lost answer, and only its new bytes count. A
    /// slice that starts past the stored end throws `gap`. Audio that is already complete is left as it is.
    @discardableResult
    public static func receive(_ data: Data, at offset: Int64, total: Int64, into destination: URL) throws -> MeetingAudioProgress {
        if size(destination) != nil { return progress(destination) }
        guard total > 0, total <= maxBytes, offset >= 0, offset + Int64(data.count) <= total else { throw MeetingAudioFailure.tooLarge }
        let part = part(of: destination)
        // The file on the sender changed since the part began (the Mac replaced its recording), so the bytes held belong to the old file.
        if let started = partTotal(of: destination), started != total { removePart(of: destination) }
        let stored = size(part) ?? 0
        guard offset <= stored else { throw MeetingAudioFailure.gap(have: stored) }
        let fresh = data.dropFirst(Int(stored - offset))
        if stored + Int64(fresh.count) > total { throw MeetingAudioFailure.invalid("the audio is longer than its size") }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if stored == 0, !fresh.isEmpty {
            try Data(fresh).write(to: part)
            try? String(total).write(to: totalFile(of: destination), atomically: true, encoding: .utf8)
        } else if !fresh.isEmpty {
            let handle = try FileHandle(forWritingTo: part)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: fresh)
        }
        let now = stored + Int64(fresh.count)
        guard now == total else { return MeetingAudioProgress(have: now, complete: false) }
        // Two transfers may finish together; the first file stays and the second part is dropped, so the audio is stored once.
        if size(destination) != nil {
            removePart(of: destination)
        } else {
            try FileManager.default.moveItem(at: part, to: destination)
            try? FileManager.default.removeItem(at: totalFile(of: destination))
        }
        return progress(destination)
    }

    public static func size(_ url: URL) -> Int64? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value
    }
}

/// The meeting audio pass of one node: fetch the audio of meetings other devices recorded and send the audio of meetings this node
/// recorded. It runs after the records synced (`SyncLoop`), never inside them, so a transcript and a summary arrive at once and the audio
/// follows. Nothing is kept between passes but the part files, so a pass cut off on the way goes on from the stored bytes.
public final class MeetingAudioSync: @unchecked Sendable {
    /// What one pass did.
    public struct Report: Equatable, Sendable {
        public var fetched = 0
        public var sent = 0
        /// Meetings the peer has no audio for yet.
        public var absent = 0
        public var bytesReceived: Int64 = 0
        public var bytesSent: Int64 = 0
    }

    /// The size of a slice. Under the remote API's 1 MiB body limit with room for the request around it.
    public static let sliceBytes = 512 << 10

    /// Called after the audio of a meeting arrived, from the pass's task, so a screen that shows the meeting reads it again. Set once,
    /// before the first pass.
    public var onFetched: (@Sendable () -> Void)?

    /// Read at the start of each pass and used in place of `maxAge`, so a Keep recordings change that synced applies to the next pass.
    /// Set once, before the first pass.
    public var limit: (@Sendable () -> TimeInterval?)?

    private let storage: any MeetingAudioStorage
    private let maxAge: TimeInterval?
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var busy: Set<String> = []

    /// `maxAge` skips the audio of meetings older than that many seconds, for a limit on how long recordings are kept. Nil fetches all.
    public init(storage: any MeetingAudioStorage, maxAge: TimeInterval? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.storage = storage
        self.maxAge = maxAge
        self.now = now
    }

    /// One pass with `peer`, newest meetings first. `peerNode` is the peer's node id, which the record of what was sent is kept under;
    /// without it nothing is sent. Throws on the first transport failure; what arrived stays in its part file.
    public func run(peer: any MeetingAudioPeer, peerNode: String?) async throws -> Report {
        var report = Report()
        let age = limit.map { $0() } ?? maxAge
        let oldest = age.map { now().addingTimeInterval(-$0) }
        func recent(_ items: [MeetingAudioItem]) -> [MeetingAudioItem] {
            items.filter { oldest == nil || $0.startedAt >= oldest! }.sorted { $0.startedAt > $1.startedAt }
        }
        for item in recent(storage.wanted()) {
            try Task.checkCancellation()
            guard claim(item.ref) else { continue }
            defer { release(item.ref) }
            if let bytes = try await fetch(item.ref, from: peer) { report.fetched += 1; report.bytesReceived += bytes; onFetched?() } else { report.absent += 1 }
        }
        guard let peerNode else { return report }
        for item in recent(storage.offered()) where !storage.hasPushed(ref: item.ref, peer: peerNode) {
            try Task.checkCancellation()
            guard let file = try await storage.file(ref: item.ref), let total = MeetingAudioReceiver.size(file), total > 0 else { continue }
            guard var progress = try await peer.meetingAudioProgress(ref: item.ref) else { continue }
            let before = progress.have
            while !progress.complete {
                try Task.checkCancellation()
                progress = try await send(item.ref, file: file, total: total, have: progress.have, to: peer)
            }
            storage.markPushed(ref: item.ref, peer: peerNode)
            if progress.have > before { report.sent += 1; report.bytesSent += total - before }
        }
        return report
    }

    /// Fetches one meeting's audio. Returns the bytes that came, or nil when the peer has none.
    private func fetch(_ ref: String, from peer: any MeetingAudioPeer) async throws -> Int64? {
        let destination = storage.destination(ref: ref)
        var received: Int64 = 0
        while true {
            let have = MeetingAudioReceiver.progress(destination)
            if have.complete { return received }
            guard let slice = try await peer.meetingAudio(ref: ref, offset: have.have, length: Self.sliceBytes) else { return nil }
            guard slice.total > 0 else { return nil }
            // The file changed on the peer since the part began, so the part is of no use.
            if slice.total < have.have || MeetingAudioReceiver.partTotal(of: destination).map({ $0 != slice.total }) == true {
                MeetingAudioReceiver.removePart(of: destination)
                continue
            }
            guard !slice.data.isEmpty else { throw MeetingAudioFailure.invalid("the peer sent no audio") }
            try MeetingAudioReceiver.receive(slice.data, at: have.have, total: slice.total, into: destination)
            received += Int64(slice.data.count)
        }
    }

    /// Sends the slice at `have`. A peer that holds another length than the sender thought answers `gap`, and the sender goes on from it.
    private func send(_ ref: String, file: URL, total: Int64, have: Int64, to peer: any MeetingAudioPeer) async throws -> MeetingAudioProgress {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(have))
        let data = try handle.read(upToCount: Self.sliceBytes) ?? Data()
        guard !data.isEmpty else { throw MeetingAudioFailure.invalid("the audio file is shorter than its size") }
        return try await peer.sendMeetingAudio(ref: ref, offset: have, total: total, data: data)
    }

    /// One transfer per meeting at a time, so two loops (two peers) never write the same part file.
    private func claim(_ ref: String) -> Bool { lock.withLock { busy.insert(ref).inserted } }
    private func release(_ ref: String) { lock.withLock { _ = busy.remove(ref) } }
}

/// The record of what was sent to which peer, one small file per meeting: a line for each peer node that holds the audio.
public struct MeetingAudioMarkers: Sendable {
    public let file: URL

    public init(file: URL) { self.file = file }

    public func has(_ peer: String) -> Bool {
        ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").contains { $0 == peer }
    }

    public func add(_ peer: String) {
        guard !has(peer) else { return }
        let text = ((try? String(contentsOf: file, encoding: .utf8)) ?? "") + peer + "\n"
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: file, atomically: true, encoding: .utf8)
    }
}
