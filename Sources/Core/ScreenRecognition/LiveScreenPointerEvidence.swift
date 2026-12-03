// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// A bare glyph stays readable. A user-requested press can use a fresh, local hover response.
nonisolated package enum LiveScreenPointerEvidence {
    static func hasPeer(_ target: LiveScreenObservation, among items: [LiveScreenObservation]) -> Bool {
        let a = target.bounds
        return items.contains { item in
            guard item.bounds != a, item.role == .button || item.visualCandidateRole == .button else { return false }
            return LiveScreenGlyphCandidates.areAlignedPeers(a, item.bounds)
        }
    }

    static func corroborates(_ before: LiveScreenFrame, _ hovered: LiveScreenFrame, target: CGRect) -> Bool {
        let margin = target.insetBy(dx: -6, dy: -6)
        guard before.window == hovered.window, let first = before.cropWithBounds(margin),
              let second = hovered.cropWithBounds(margin) else { return false }
        return corroborates(before: first.image, beforeBounds: first.bounds,
                             hovered: second.image, hoveredBounds: second.bounds, target: target)
    }

    package static func corroborates(before: CGImage, beforeBounds: CGRect, hovered: CGImage,
                                     hoveredBounds: CGRect, target: CGRect) -> Bool {
        guard (10...48).contains(target.width), (10...48).contains(target.height),
              let old = LiveScreenPixels(image: before, frame: beforeBounds),
              let fresh = LiveScreenPixels(image: hovered, frame: hoveredBounds) else { return false }
        let margin = target.insetBy(dx: -5, dy: -5)
        let dimension = 25
        let dx = margin.width / CGFloat(dimension), dy = margin.height / CGFloat(dimension)
        let indices = 0..<dimension
        let points = indices.flatMap { y in
            indices.map { x in CGPoint(x: margin.minX + (CGFloat(x) + 0.5) * dx,
                                       y: margin.minY + (CGFloat(y) + 0.5) * dy) }
        }
        let oldColors = points.compactMap { old.colour(at: $0) }
        let newColors = points.compactMap { fresh.colour(at: $0) }
        guard oldColors.count == points.count, newColors.count == points.count else { return false }
        let change = zip(oldColors, newColors).map { $0.distance(to: $1) }
        let changed = change.indices.filter { change[$0] >= 0.075 }
        let columns = changed.map { $0 % dimension }, rows = changed.map { $0 / dimension }
        guard let left = columns.min(), let right = columns.max(), let top = rows.min(), let bottom = rows.max(),
              left >= 1, top >= 1, right < dimension - 1, bottom < dimension - 1 else { return false }
        let envelope = CGRect(x: margin.minX + CGFloat(left) * dx, y: margin.minY + CGFloat(top) * dy,
                              width: CGFloat(right - left + 1) * dx, height: CGFloat(bottom - top + 1) * dy)
        guard envelope.width >= target.width * 0.55, envelope.height >= target.height * 0.55,
              abs(envelope.midX - target.midX) <= max(2, target.width * 0.18),
              abs(envelope.midY - target.midY) <= max(2, target.height * 0.18) else { return false }

        func changedAt(_ x: Int, _ y: Int) -> Bool { change[y * dimension + x] >= 0.075 }
        let innerColumns = (left + 1)..<right
        let innerRows = (top + 1)..<bottom
        let sides = [
            innerColumns.filter { changedAt($0, top) || changedAt($0, top + 1) }.count * 4 >= innerColumns.count * 3,
            innerColumns.filter { changedAt($0, bottom) || changedAt($0, bottom - 1) }.count * 4 >= innerColumns.count * 3,
            innerRows.filter { changedAt(left, $0) || changedAt(left + 1, $0) }.count * 4 >= innerRows.count * 3,
            innerRows.filter { changedAt(right, $0) || changedAt(right - 1, $0) }.count * 4 >= innerRows.count * 3,
        ]
        guard sides.allSatisfy({ $0 }) else { return false }
        // A re-rendered canvas or a replacement tooltip can change a rectangle too. Require the same ink inside.
        guard let originalBackground = oldColors.first else { return false }
        let central = target.insetBy(dx: target.width * 0.15, dy: target.height * 0.15)
        let stableInk = points.indices.lazy.filter {
            central.contains(points[$0]) && change[$0] < 0.055 && oldColors[$0].distance(to: originalBackground) > 0.20
        }
        return stableInk.prefix(4).count == 4
    }
}
