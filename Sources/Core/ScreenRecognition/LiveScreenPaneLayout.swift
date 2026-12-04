// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// A sustained column divider can separate reading regions without changing their controls or hit targets.
nonisolated package enum LiveScreenPaneLayout {
    package static let activeDialogKey = "visual-active-dialog"

    package struct Division: Sendable {
        let left: CGRect
        let right: CGRect
        var middle: CGRect? = nil
    }

    private struct Seam {
        let x: CGFloat
        let top: CGFloat
        let bottom: CGFloat
        let score: CGFloat
    }

    package static func division(in image: CGImage, frame: CGRect, observations: [LiveScreenObservation]) -> Division? {
        let side = max(75, frame.width * 0.10)
        guard frame.width > side * 2, frame.height >= 170, !Task.isCancelled else { return nil }
        let anchors = observations.filter {
            canGroup($0) && ($0.role != .image || $0.visualCandidateRole != nil || !$0.label.isEmpty)
        }.map(\.bounds)
        guard anchors.count >= 6, let pixels = LiveScreenPixels(image: image, frame: frame) else { return nil }
        let spacing = frame.height / 48
        let rows = (0..<48).map { frame.minY + (CGFloat($0) + 0.5) * spacing }
        var seams: [Seam] = []

        for x in stride(from: frame.minX + side, through: frame.maxX - side, by: max(1, pixels.sampleSpacing)) {
            guard !Task.isCancelled else { return nil }
            var first = 0, last = 0, count = 0
            var contrast: CGFloat = 0

            func consider() {
                guard count >= 10, Double(count) >= Double(last - first + 1) * 0.76 else { return }
                let top = max(frame.minY, rows[first] - spacing / 4)
                let bottom = min(frame.maxY, rows[last] + spacing / 4)
                let height = bottom - top
                guard height >= max(115, frame.height * 0.46) else { return }
                let items = anchors.filter { $0.midY >= top && $0.midY <= bottom }
                guard items.filter({ $0.maxX <= x }).count >= 3, items.filter({ $0.minX >= x }).count >= 3,
                      items.filter({ $0.minX < x && x < $0.maxX }).count <= 1 else { return }
                let score = CGFloat(count) / CGFloat(rows.count) + contrast / CGFloat(count) * 0.3
                seams.append(Seam(x: x, top: top, bottom: bottom, score: score))
            }

            for (index, y) in rows.enumerated() {
                guard let edge = dividerContrast(in: pixels, at: CGPoint(x: x, y: y)) else { continue }
                if count == 0 || index - last > 3 {
                    consider()
                    first = index
                    count = 0
                    contrast = 0
                }
                last = index
                count += 1
                contrast += edge
            }
            consider()
        }
        guard let best = seams.max(by: { $0.score < $1.score }) else { return nil }
        func region(_ start: CGFloat, _ end: CGFloat, along seam: Seam) -> CGRect {
            CGRect(x: start, y: seam.top, width: end - start, height: seam.bottom - seam.top)
        }
        let separation = max(75, frame.width * 0.15)
        for seam in seams.sorted(by: { $0.score > $1.score }) {
            guard seam.score >= best.score * 0.68 else { break }
            guard abs(seam.x - best.x) >= separation else { continue }
            let left = best.x < seam.x ? best : seam
            let right = best.x < seam.x ? seam : best
            let top = max(left.top, right.top), bottom = min(left.bottom, right.bottom)
            let height = bottom - top
            guard height >= max(frame.height * 0.46, max(left.bottom - left.top, right.bottom - right.top) * 0.67) else { continue }
            let columns = [frame.minX...left.x, left.x...right.x, right.x...frame.maxX]
            // A second seam must separate a populated middle pane from populated side panes.
            guard columns.allSatisfy({ limits in
                anchors.lazy.filter { $0.midY >= top && $0.midY <= bottom && limits.contains($0.minX) && limits.contains($0.maxX) }
                    .prefix(3).count == 3
            }) else { continue }
            return Division(left: region(frame.minX, left.x, along: left), right: region(right.x, frame.maxX, along: right),
                            middle: CGRect(x: left.x, y: top, width: right.x - left.x, height: height))
        }
        return Division(left: region(frame.minX, best.x, along: best), right: region(best.x, frame.maxX, along: best))
    }

    private static func dividerContrast(in pixels: LiveScreenPixels, at point: CGPoint) -> CGFloat? {
        guard let left = pixels.colour(at: CGPoint(x: point.x - 7, y: point.y)),
              let right = pixels.colour(at: CGPoint(x: point.x + 7, y: point.y)),
              let outerLeft = pixels.colour(at: CGPoint(x: point.x - 11, y: point.y)),
              let outerRight = pixels.colour(at: CGPoint(x: point.x + 11, y: point.y)),
              left.distance(to: outerLeft) < 0.042, right.distance(to: outerRight) < 0.042 else { return nil }
        let contrast = left.distance(to: right)
        if contrast > 0.042 { return contrast }
        guard let centre = pixels.colour(at: point),
              centre.distance(to: left) > 0.033, centre.distance(to: right) > 0.033 else { return nil }
        return contrast
    }

    private static func canGroup(_ item: LiveScreenObservation) -> Bool {
        item.parentKey == nil && ![.window, .dialog, .sheet, .menuBar, .menu, .popupMenu, .statusBar, .tabControl].contains(item.role)
    }

    package static func group(_ candidates: inout [LiveScreenTree.Candidate], by division: Division?, surface: CGWindowID) {
        if groupActiveDialog(&candidates, surface: surface) { return }
        guard let division else { return }
        var panes = [(division.left, "visual-pane-left", String(localized: "Left", comment: "Name of a recognised pane on the left"))]
        if let middle = division.middle {
            panes.append((middle, "visual-pane-middle", String(localized: "Middle", comment: "Name of a recognised pane in the middle")))
        }
        panes.append((division.right, "visual-pane-right", String(localized: "Right", comment: "Name of a recognised pane on the right")))
        for (bounds, key, label) in panes {
            let region = bounds.insetBy(dx: 0, dy: -2)
            let members = candidates.indices.filter { index in
                let item = candidates[index].observation
                return candidates[index].surface == surface && canGroup(item) && region.contains(item.bounds)
            }
            guard members.count >= 3, !members.contains(where: { index in
                let item = candidates[index].observation
                return item.role == .pane && item.bounds.width >= bounds.width * 0.85 &&
                    item.bounds.height >= bounds.height * 0.85
            }) else { continue }
            for index in members { candidates[index].observation.parentKey = key }
            let pane = LiveScreenObservation(role: .pane, label: label, bounds: bounds, key: key,
                                             allowsVisualVerification: false)
            candidates.append(.init(observation: pane, surface: surface))
        }
    }

    package static func activeDialog(in nodes: [LiveScreenNode]) -> UInt64? {
        let dialogs = nodes.filter { isActiveDialog($0.observation) }
        return dialogs.count == 1 ? dialogs.first?.id : nil
    }

    static func activeDialogBounds(in observations: [LiveScreenObservation]) -> CGRect? {
        let dialogs = observations.filter(isActiveDialog)
        return dialogs.count == 1 ? dialogs.first?.bounds : nil
    }

    private static func isActiveDialog(_ observation: LiveScreenObservation) -> Bool {
        observation.role == .dialog && observation.key == activeDialogKey
    }

    private static func groupActiveDialog(_ candidates: inout [LiveScreenTree.Candidate], surface: CGWindowID) -> Bool {
        let roots = candidates.indices.filter { candidates[$0].surface == surface && isActiveDialog(candidates[$0].observation) }
        guard roots.count == 1, let dialog = roots.first else { return false }
        let bounds = candidates[dialog].observation.bounds
        let members = candidates.indices.filter {
            $0 != dialog && candidates[$0].surface == surface && candidates[$0].native == nil
                && bounds.contains(candidates[$0].observation.bounds)
        }
        let memberParents = Set(members.compactMap { candidates[$0].observation.key })
        for index in members where candidates[index].observation.parentKey.map(memberParents.contains) != true {
            candidates[index].observation.parentKey = activeDialogKey
        }
        return true
    }

    /// Read a group's contents before moving to the next sibling, including when several panes share a row.
    package static func ordered(_ candidates: [LiveScreenTree.Candidate]) -> [LiveScreenTree.Candidate] {
        let indices = candidates.indices.sorted { lhs, rhs in
            let a = candidates[lhs].observation, b = candidates[rhs].observation
            let ay = a.key == nil ? a.bounds.midY : a.bounds.minY
            let by = b.key == nil ? b.bounds.midY : b.bounds.minY
            let rowA = floor(ay / 16), rowB = floor(by / 16)
            if rowA != rowB { return rowA < rowB }
            if a.bounds.minX != b.bounds.minX { return a.bounds.minX < b.bounds.minX }
            if ay != by { return ay < by }
            return lhs < rhs
        }
        var containers: [String: Int] = [:]
        for index in candidates.indices {
            if let key = candidates[index].observation.key { containers[key] = index }
        }
        let children = Dictionary(grouping: indices) { index in
            candidates[index].observation.parentKey.flatMap { containers[$0] }
        }
        var visited: Set<Int> = []
        var result: [LiveScreenTree.Candidate] = []
        func append(_ index: Int) {
            guard visited.insert(index).inserted else { return }
            result.append(candidates[index])
            for child in children[index] ?? [] { append(child) }
        }
        for index in children[nil] ?? [] { append(index) }
        for index in indices { append(index) }
        return result
    }
}
