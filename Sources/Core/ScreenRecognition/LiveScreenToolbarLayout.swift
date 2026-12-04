// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Repeated shapes describe a visual toolbar and its reading order. They never create hit regions.
nonisolated package enum LiveScreenToolbarLayout {
    private static let keyPrefix = "visual-toolbar-"

    struct Run {
        let members: [Int]
        let horizontal: Bool
        let spacing: CGFloat

        func cell(around ink: CGRect, in frame: CGRect) -> CGRect {
            let along = min(spacing * 0.88, max(ink.width, ink.height) + 12)
            let across = max(ink.width, ink.height) + 8
            let width = max(ink.width, horizontal ? along : across)
            let height = max(ink.height, horizontal ? across : along)
            return CGRect(x: ink.midX - width / 2, y: ink.midY - height / 2,
                          width: width, height: height).intersection(frame)
        }
    }

    static func runs(for marks: [CGRect]) -> [Run] {
        guard marks.count >= 3 else { return [] }
        var candidates: [Run] = []
        for horizontal in [true, false] {
            func along(_ rect: CGRect) -> CGFloat { horizontal ? rect.midX : rect.midY }
            func across(_ rect: CGRect) -> CGFloat { horizontal ? rect.midY : rect.midX }
            for index in marks.indices {
                let anchor = marks[index]
                let size = max(anchor.width, anchor.height)
                guard (5...74).contains(size) else { continue }
                let layoutScale = max(1, size / 35)
                let tolerance = max(3, min(7 * layoutScale, size * 0.32))
                let near = marks.indices.filter {
                    let other = marks[$0]
                    let extent = max(other.width, other.height)
                    return abs(across(anchor) - across(other)) <= tolerance
                        && abs(along(anchor) - along(other)) <= 220 * layoutScale
                        && (size * 0.58...size * 1.72).contains(extent)
                }.sorted { along(marks[$0]) < along(marks[$1]) }
                var line: [Int] = []
                for candidate in near {
                    if let last = line.last {
                        let gap = along(marks[candidate]) - along(marks[last])
                        if gap < max(4, size * 0.59) { continue }
                        if gap > min(64 * layoutScale, max(24, size * 3.1)) {
                            if line.contains(index) { break }
                            line.removeAll(keepingCapacity: true)
                        }
                    }
                    line.append(candidate)
                }
                guard line.count >= 3, line.contains(index) else { continue }
                let gaps = zip(line, line.dropFirst()).map { along(marks[$1]) - along(marks[$0]) }
                let spacing = gaps.sorted()[gaps.count / 2]
                // A crowded panel can happen to share a baseline. Require a repeated cell distance.
                guard gaps.allSatisfy({ abs($0 - spacing) <= max(3, spacing * 0.32) }),
                      line.allSatisfy({ abs(across(marks[$0]) - across(anchor)) <= min(tolerance, spacing * 0.22) })
                else { continue }
                candidates.append(Run(members: line, horizontal: horizontal, spacing: spacing))
            }
        }
        candidates.sort {
            if $0.members.count != $1.members.count { return $0.members.count > $1.members.count }
            if $0.members[0] != $1.members[0] { return $0.members[0] < $1.members[0] }
            return $0.horizontal && !$1.horizontal
        }
        var used: Set<Int> = []
        return candidates.compactMap { run in
            guard used.isDisjoint(with: run.members) else { return nil }
            used.formUnion(run.members)
            return run
        }
    }

    /// Only examine an interior gap when a third visible neighbour establishes a cell pitch.
    static func unoccupiedCells(between anchors: [CGRect]) -> [CGRect] {
        guard anchors.count >= 3 else { return [] }
        var cells: [CGRect] = []
        for horizontal in [true, false] {
            func along(_ rect: CGRect) -> CGFloat { horizontal ? rect.midX : rect.midY }
            func across(_ rect: CGRect) -> CGFloat { horizontal ? rect.midY : rect.midX }
            for first in anchors {
                let size = max(first.width, first.height)
                let lane = anchors.filter {
                    abs(across($0) - across(first)) <= max(3, size * 0.28)
                    && (size * 0.55...size * 1.8).contains(max($0.width, $0.height))
                }.sorted { along($0) < along($1) }
                guard let index = lane.firstIndex(of: first), index + 1 < lane.count else { continue }
                let second = lane[index + 1]
                let pitch = (along(second) - along(first)) / 2
                guard (13...40).contains(pitch), pitch >= size * 0.86 else { continue }
                let before = index > 0 ? along(first) - along(lane[index - 1]) : 0
                let after = index + 2 < lane.count ? along(lane[index + 2]) - along(second) : 0
                guard abs(before - pitch) <= pitch * 0.26 || abs(after - pitch) <= pitch * 0.26 else { continue }
                let x = (first.midX + second.midX) / 2, y = (first.midY + second.midY) / 2
                let side = min(pitch * 0.80, max(size, second.width, second.height) + 8)
                cells.append(CGRect(x: x - side / 2, y: y - side / 2, width: side, height: side))
            }
        }
        return cells
    }

    package static func group(_ observations: inout [LiveScreenObservation]) {
        guard observations.contains(where: { isIconButton($0) || $0.key?.hasPrefix(keyPrefix) == true })
        else { return }
        observations.removeAll { $0.role == .toolBar && $0.key?.hasPrefix(keyPrefix) == true }
        for index in observations.indices where observations[index].parentKey?.hasPrefix(keyPrefix) == true {
            observations[index].parentKey = nil
        }
        let items = observations.indices.filter { index in
            let item = observations[index]
            guard item.parentKey == nil,
                  item.visualCandidateRole == .button || [.button, .menuButton, .popUpButton].contains(item.role)
            else { return false }
            let cell = item.hitRect ?? item.bounds
            let maximum: CGFloat = item.role == .button && item.glyphBounds != nil ? 81 : 49
            return (9...maximum).contains(cell.width) && (9...maximum).contains(cell.height)
        }
        let marks = items.map { observations[$0].glyphBounds ?? observations[$0].hitRect ?? observations[$0].bounds }
        for run in runs(for: marks) {
            let members = run.members.map { items[$0] }
            // Native/typed controls and directly corroborated hints can anchor a toolbar.
            // An isolated collection of inferred images cannot establish a new group.
            guard members.filter({ observations[$0].allowsVisualVerification }).count >= 2,
                  members.contains(where: { isIconButton(observations[$0]) }) else { continue }
            let bounds = members.reduce(CGRect.null) { $0.union(observations[$1].bounds) }
            guard !observations.contains(where: {
                $0.role == .toolBar && $0.bounds.insetBy(dx: -3, dy: -3).contains(bounds)
            }) else { continue }
            let axis = run.horizontal ? "h" : "v"
            let key = "\(keyPrefix)\(axis)-\(Int((bounds.minX / 4).rounded()))-\(Int((bounds.minY / 4).rounded()))"
            for index in members { observations[index].parentKey = key }
            observations.append(.init(role: .toolBar, label: "", bounds: bounds, key: key, allowsVisualVerification: false))
        }
        // The small arrow of a split button is a separate control. It does not occupy
        // a regular toolbar cell, but should stay in the same navigation group as its neighbour.
        let rows = observations.indices.filter { observations[$0].key?.hasPrefix(keyPrefix + "h-") == true }
        for index in observations.indices {
            let item = observations[index]
            guard item.parentKey == nil, item.role == .popUpButton, let glyph = item.glyphBounds,
                  max(glyph.width, glyph.height) <= 20 else { continue }
            let matches = rows.filter { row in
                let toolbar = observations[row]
                guard toolbar.bounds.insetBy(dx: -20, dy: -3).contains(CGPoint(x: glyph.midX, y: glyph.midY)) else { return false }
                return observations.contains { peer in
                    peer.parentKey == toolbar.key && peer.role != .popUpButton &&
                        abs(peer.bounds.midY - glyph.midY) <= 8 && abs(peer.bounds.midX - glyph.midX) <= 30
                }
            }
            guard matches.count == 1, let row = matches.first else { continue }
            observations[index].parentKey = observations[row].key
            observations[row].bounds = observations[row].bounds.union(item.bounds)
        }
    }

    private static func isIconButton(_ item: LiveScreenObservation) -> Bool {
        item.visualCandidateRole == .button || (item.role == .button && item.glyphBounds != nil)
    }
}
