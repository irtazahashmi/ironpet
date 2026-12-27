import IronPetCore
import SwiftUI

/// Keeps the transcript's entries for the groups of items between updates, so one change builds the entries of the groups it touches
/// and the ones after them, not those of the whole chat. A streamed token changes the last item and rebuilds the last group.
final class TranscriptEntryCache {
    /// Everything but the items that decides how a row draws. A change rebuilds every entry.
    struct Context: Equatable {
        var finds: [UUID: ChatFind.RowHighlight]
        var highlighted: UUID?
        var expanded: Set<UUID>
        var deviceOnline: Bool
        var voiceRetry: UUID?
        var speaking: UUID?
        var canSpeak: Bool
        /// The chat text size. A widget's height estimate depends on it.
        var scale: CGFloat = 1
    }

    struct Result {
        /// The entries from `sharedPrefix` on, for the groups. The caller adds the cards after them.
        var tail: ArraySlice<TranscriptEntry>
        var generation: Int
        /// The generation whose first `sharedPrefix` entries are the same as these.
        var base: Int
        var sharedPrefix: Int
    }

    private var items: [ChatItem] = []
    private var context: Context?
    private var entries: [TranscriptEntry] = []
    /// The index in `items` of the first item of each group.
    private var starts: [Int] = []
    private var generation = 0

    var all: [TranscriptEntry] { entries }

    func update(items new: [ChatItem], context: Context, build: (TranscriptGroup) -> TranscriptEntry) -> Result {
        let base = generation
        var from = 0
        if context == self.context, !entries.isEmpty {
            let common = min(items.count, new.count)
            var first = 0
            while first < common, items[first] == new[first] { first += 1 }
            if first == common, items.count == new.count {
                return Result(tail: entries[entries.count...], generation: generation, base: generation, sharedPrefix: entries.count)
            }
            // The group of the item before the first change may take the changed item in, as a run of tool steps does.
            let probe = max(first - 1, 0)
            from = starts.count - 1
            while from > 0, starts[from] > probe { from -= 1 }
        }
        let startItem = from < starts.count ? starts[from] : 0
        entries.removeSubrange(from...)
        starts.removeSubrange(from...)
        var position = startItem
        for group in TranscriptGroup.make(new[startItem...]) {
            let first = group.items[0].id
            while position < new.count, new[position].id != first { position += 1 }
            starts.append(position)
            entries.append(build(group))
            position += 1
        }
        items = new
        self.context = context
        generation += 1
        return Result(tail: entries[from...], generation: generation, base: base, sharedPrefix: from)
    }
}
