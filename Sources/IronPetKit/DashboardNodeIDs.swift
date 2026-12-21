import Foundation

/// The identity a `ForEach` gives each child of a dashboard node.
public enum DashboardNodeIDs {
    /// One id per node. When every node has a `key` and the keys are unique among the siblings, the ids are the keys, so a row keeps
    /// its state (a text field's text and focus) when siblings are inserted before it. Otherwise the ids are the positions. A mix
    /// of keyed and unkeyed siblings, or a repeated key, falls back to positions for all of them, because a position id and a key
    /// id could collide.
    public static func ids(_ nodes: [DashboardNode]) -> [String] {
        let keys = nodes.compactMap(\.key)
        guard keys.count == nodes.count, Set(keys).count == keys.count else {
            return nodes.indices.map { "#\($0)" }
        }
        return keys.map { "k\($0)" }
    }

    /// The nodes with their ids, for a `ForEach`. `keep` filters first, so the ids come from the nodes that draw.
    public static func identified(_ nodes: [DashboardNode], where keep: (DashboardNode) -> Bool = { _ in true }) -> [Identified] {
        let kept = nodes.filter(keep)
        return zip(ids(kept), kept).enumerated().map { Identified(id: $1.0, index: $0, node: $1.1) }
    }

    public struct Identified: Identifiable {
        public let id: String
        public let index: Int
        public let node: DashboardNode
    }
}
