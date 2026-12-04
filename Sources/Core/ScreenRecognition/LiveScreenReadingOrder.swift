// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// The presentable order of one captured window or one open surface. Evidence, native identities
/// and action targets stay on the original nodes. Removing a layout stop only changes navigation.
nonisolated package struct LiveScreenReadingOrder: Sendable {
    package let items: [LiveScreenNode]
    private let ranks: [UInt64: Int]
    private let nodes: [UInt64: LiveScreenNode]
    private var parents: [UInt64: UInt64] = [:]
    private var children: [UInt64?: [LiveScreenNode]] = [:]

    package init(_ window: [LiveScreenNode], scope: UInt64? = nil) {
        let active = Self.descendants(in: window, of: scope)
        ranks = Dictionary(uniqueKeysWithValues: active.enumerated().map { ($0.element.id, $0.offset) })
        let original = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0) })
        items = active.filter(Self.isItem)
        nodes = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        for item in items {
            var parent = item.parentID
            var visited: Set<UInt64> = [item.id]
            while let candidate = parent {
                guard visited.insert(candidate).inserted, let originalParent = original[candidate] else {
                    parent = nil
                    break
                }
                if nodes[candidate] != nil { break }
                parent = originalParent.parentID
            }
            if let parent { parents[item.id] = parent }
            children[parent, default: []].append(item)
        }
    }

    package func item(_ id: UInt64?) -> LiveScreenNode? { id.flatMap { nodes[$0] } }
    package func parent(of id: UInt64) -> LiveScreenNode? { item(parents[id]) }
    package func children(of id: UInt64?) -> [LiveScreenNode] { children[id] ?? [] }
    package func siblings(of id: UInt64?) -> [LiveScreenNode] { children(of: id.flatMap { parents[$0] }) }

    /// Search or Tab can start from a heading or group that is absent from the eligible destinations.
    /// Its place in the full order still determines the nearest subsequent stop.
    package func next(in eligible: [LiveScreenNode], from id: UInt64?, forward: Bool, wrap: Bool = false) -> LiveScreenNode? {
        let fallback = forward ? eligible.first : eligible.last
        guard let id, let from = ranks[id] else { return fallback }
        let next = forward ? eligible.first { ranks[$0.id, default: from] > from }
                           : eligible.last { ranks[$0.id, default: from] < from }
        return next ?? (wrap ? fallback : nil)
    }

    package func ancestor(of id: UInt64?, matching matches: (LiveScreenNode) -> Bool) -> LiveScreenNode? {
        var node = item(id)
        var visited: Set<UInt64> = []
        while let candidate = node, visited.insert(candidate.id).inserted {
            if matches(candidate) { return candidate }
            node = parent(of: candidate.id)
        }
        return nil
    }

    package func windowPart(from id: UInt64?, forward: Bool) -> LiveScreenNode? {
        let parts = children(of: nil).filter { Self.parts.contains($0.role) }
        let activePart = ancestor(of: id) { part in parts.contains { $0.id == part.id } }
        return next(in: parts, from: activePart?.id ?? id, forward: forward)
    }

    private static let parts: Set<Role> = [.pane, .splitPane, .groupBox, .scrollPane, .section, .landmark, .menuBar,
        .toolBar, .tabControl, .statusBar, .list, .table, .outline, .document, .webArea, .dialog, .sheet]

    private static func isItem(_ item: LiveScreenNode) -> Bool {
        switch item.role {
        case .window, .application, .separator, .matte, .placeholder, .toolTip:
            return false
        case .groupBox, .scrollPane, .layoutItem, .layoutArea, .tableRow, .tableColumn, .tableCell, .cell,
             .staticText, .label, .unknown, .image, .graphic:
            return item.canActivate || item.observation.visualCandidateRole != nil || item.value != nil ||
                item.state.isFocused == true || !item.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            return true
        }
    }

    package static func descendants(in nodes: [LiveScreenNode], of root: UInt64?) -> [LiveScreenNode] {
        guard let root else { return nodes }
        var visited: Set<UInt64> = [root]
        let children = Dictionary(grouping: nodes, by: \.parentID)
        var pending = [root]
        while let parent = pending.popLast() {
            for child in children[parent] ?? [] where visited.insert(child.id).inserted { pending.append(child.id) }
        }
        visited.remove(root)
        return nodes.filter { visited.contains($0.id) }
    }
}
