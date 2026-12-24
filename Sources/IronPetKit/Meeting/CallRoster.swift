import Foundation

/// One element of a call app's window, reduced to what a roster needs. Roles have no `AX` prefix.
/// Only roles that can carry a participant tile or a control are given a description, so no other text reaches the parser.
package struct CallNode: Equatable {
    package init(role: String, identifier: String? = nil, description: String? = nil, x: Double = 0, y: Double = 0,
                 width: Double = 0, height: Double = 0, children: [CallNode] = [], title: String? = nil, value: String? = nil,
                 domClasses: [String] = []) {
        self.title = title
        self.value = value
        self.domClasses = domClasses
        self.role = role
        self.identifier = identifier
        self.description = description
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.children = children
    }

    package var role: String
    package var identifier: String?
    package var description: String?
    /// The element's rectangle in screen points (`AXPosition`, `AXSize`).
    package var x: Double
    package var y: Double
    package var width: Double
    package var height: Double
    package var children: [CallNode]
    /// `AXTitle`, kept only for the controls and tiles a parser asks for.
    package var title: String?
    /// `AXValue`, kept only for a tile's name label, and only when the tile's title does not give the name.
    package var value: String?
    /// The web page's CSS classes for the element (`AXDOMClassList`), kept only for the groups inside a tile.
    package var domClasses: [String]

    package var frame: CallFrame { CallFrame(x: x, y: y, width: width, height: height) }
}

/// A rectangle in screen points. Each tile keeps its own, so a later check of the tile's pixels needs no second read of the window.
package struct CallFrame: Equatable {
    package init(x: Double = 0, y: Double = 0, width: Double = 0, height: Double = 0) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    package var x: Double
    package var y: Double
    package var width: Double
    package var height: Double
    package var area: Double { width * height }
}

/// One participant tile of a call window. The name is exactly what the app shows: no case or diacritic folding.
package struct CallTile: Equatable {
    package init(name: String, micOn: Bool, frame: CallFrame) {
        self.name = name
        self.micOn = micOn
        self.frame = frame
    }

    package var name: String
    package var micOn: Bool
    package var frame: CallFrame
    package var area: Double { frame.area }
}

/// What one read of a call window shows: the participant tiles and who the local user is.
/// The roster keeps names, microphone state and tile sizes, and nothing else from the window.
package struct CallRoster: Equatable {
    package init(tiles: [CallTile], localName: String?, windowFrame: CallFrame? = nil, markedSpeakers: [String]? = nil) {
        self.tiles = tiles
        self.localName = localName
        self.windowFrame = windowFrame
        self.markedSpeakers = markedSpeakers
    }

    /// The names of the tiles the app marks as speaking, for an app that marks the speaker in its window (Teams, Google Meet). Nil for an app
    /// that does not, where the speaker is worked out from tile size, microphone state and a frame check.
    package var markedSpeakers: [String]?

    package var tiles: [CallTile]
    /// The name the app shows for the user of this Mac. Nil when the window does not say.
    package var localName: String?
    /// The meeting window's rectangle in screen points, which the tiles' rectangles are measured in.
    package var windowFrame: CallFrame?

    /// A tile at least this many times larger than every other tile is the app's speaker view, not a gallery.
    static let largeTileFactor = 4.0

    /// The one remote participant the window clearly shows as speaking, or nil. Nil whenever the window is ambiguous.
    ///
    /// Speaker view: the large tile is the participant the app promoted, so its name counts when it is not the local user and
    /// its microphone is on. Gallery view has no speaker marker, so a name counts only when exactly one remote participant has a
    /// microphone on.
    package var activeSpeaker: String? { activeSpeaker(framed: nil) }

    /// Speaker view when the largest tile is at least `largeTileFactor` times the next one.
    package var isSpeakerView: Bool {
        let ranked = tiles.sorted { $0.area > $1.area }
        return ranked.count >= 2 && ranked[0].area >= Self.largeTileFactor * max(ranked[1].area, 1)
    }

    /// As `activeSpeaker`, with the name of the gallery tile that has Zoom's green speaker frame, if the frame was found.
    /// A framed tile wins over the single-unmuted rule. Without one, or with one that names the local user or no known tile, the
    /// single-unmuted rule applies.
    package func activeSpeaker(framed: String?) -> String? {
        if let marked = markedSpeakers {
            // One marked person who is not the user. Two different people marked, or none, name no one.
            guard let local = localName, !tiles.isEmpty, Set(marked).count == 1, let name = marked.first, name != local else { return nil }
            return name
        }
        guard let local = localName, !tiles.isEmpty else { return nil }
        var others = tiles
        var large: CallTile?
        if isSpeakerView {
            let promoted = tiles.max { $0.area < $1.area }!
            // The large tile repeats one of the small tiles. Without that small tile the read is not understood.
            others = tiles.filter { $0.frame != promoted.frame }
            guard others.contains(where: { $0.name == promoted.name }) else { return nil }
            large = promoted
        }
        // The local user has exactly one small tile. Two tiles with that name make a remote person impossible to tell apart.
        guard others.filter({ $0.name == local }).count == 1 else { return nil }
        if let large {
            return large.name != local && large.micOn ? large.name : nil
        }
        if let framed, framed != local, others.contains(where: { $0.name == framed }) { return framed }
        let speaking = others.filter { $0.name != local && $0.micOn }
        return speaking.count == 1 ? speaking[0].name : nil
    }
}

/// Reads the roster of one call app. One reader per app, so each app's window structure stays in its own file.
package protocol CallRosterReading {
    /// The app's bundle id, to start the reader only for the app the user records.
    var bundleID: String { get }
    /// A read of the app's call window, or nil when the app is not running, the window cannot be read or it is not understood.
    func read() -> CallRoster?
}
