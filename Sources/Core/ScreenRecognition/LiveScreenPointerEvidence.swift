// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// A bare glyph stays readable. A user-requested press can use a fresh, local hover response.
nonisolated package enum LiveScreenPointerEvidence {
    package static func stayedAtPostedPoint(_ point: CGPoint, expected: CGPoint,
                                            movesBefore: UInt32, movesNow: UInt32, postedMoves: UInt32) -> Bool {
        movesNow &- movesBefore <= postedMoves && hypot(point.x - expected.x, point.y - expected.y) <= 2
    }

    static func hasPeer(_ target: LiveScreenObservation, among items: [LiveScreenObservation]) -> Bool {
        let a = target.bounds
        return items.contains { item in
            guard item.bounds != a,
                  item.role == .button || (item.visualCandidateRole == .button && item.allowsVisualVerification) else { return false }
            return LiveScreenGlyphCandidates.areAlignedPeers(a, item.bounds)
        }
    }

    package struct Sample: Sendable {
        let image: CGImage
        let bounds: CGRect

        package init(image: CGImage, bounds: CGRect) {
            self.image = image
            self.bounds = bounds
        }
    }

    package enum Response: Equatable, Sendable {
        case rectangle, highlight, ink
    }

    package enum Refusal: String, Equatable, Sendable {
        case captureGeometry = "the hover comparison could not sample the same target"
        case noResponse = "the target did not show a local hover response"
        case surroundingChange = "the surrounding pixels changed during the hover"
        case unsupportedResponse = "the hover did not preserve the original glyph"
        case didNotRepeat = "the hover response did not clear and return"
    }

    package enum Assessment: Equatable, Sendable {
        case verified(Response)
        case needsReversal(Response)
        case refused(Refusal)
    }

    static func comparisonBounds(around target: CGRect) -> CGRect {
        target.insetBy(dx: -min(20, max(7, target.width * 0.82)), dy: -min(20, max(7, target.height * 0.82)))
    }

    package static func comparisonCrop(in bounds: CGRect, around target: CGRect) -> CGRect? {
        // Window-edge toolbars can lose part of the outer background without losing the button's margin.
        guard bounds.contains(target.insetBy(dx: -5, dy: -5)) else { return nil }
        return comparisonBounds(around: target).insetBy(dx: -1, dy: -1).intersection(bounds)
    }

    private struct Comparison {
        let before: [LiveScreenPixels.Colour]
        let hovered: [LiveScreenPixels.Colour]
        let points: [CGPoint]
        let extent: CGRect
        let target: CGRect
        let size: Int

        init?(_ initial: Sample, _ current: Sample, target: CGRect) {
            let extent = LiveScreenPointerEvidence.comparisonBounds(around: target)
                .intersection(initial.bounds).intersection(current.bounds)
            let size = 33
            // The available background can be narrower beside a window edge.
            // Leave enough room to tell a local highlight from one that crosses the sample.
            guard (10...48).contains(target.width), (10...48).contains(target.height),
                  extent.contains(target.insetBy(dx: -5, dy: -5)),
                  let old = LiveScreenPixels(image: initial.image, frame: initial.bounds),
                  let new = LiveScreenPixels(image: current.image, frame: current.bounds) else { return nil }
            let dx = extent.width / CGFloat(size)
            let dy = extent.height / CGFloat(size)
            var points: [CGPoint] = []
            points.reserveCapacity(size * size)
            for row in 0..<size {
                let y = extent.minY + (CGFloat(row) + 0.5) * dy
                for column in 0..<size {
                    let x = extent.minX + (CGFloat(column) + 0.5) * dx
                    points.append(CGPoint(x: x, y: y))
                }
            }
            let before = points.compactMap { old.colour(at: $0) }
            let hovered = points.compactMap { new.colour(at: $0) }
            guard before.count == points.count, hovered.count == points.count else { return nil }
            self.before = before
            self.hovered = hovered
            self.points = points
            self.extent = extent
            self.target = target
            self.size = size
        }

        var changed: [Int] {
            before.indices.filter { before[$0].distance(to: hovered[$0]) >= 0.075 }
        }

        func reachesOutside(_ index: Int) -> Bool {
            let x = index % size, y = index / size
            return x < 2 || y < 2 || x >= size - 2 || y >= size - 2
        }

        func bounds(of indices: [Int]) -> CGRect {
            let width = extent.width / CGFloat(size), height = extent.height / CGFloat(size)
            return indices.reduce(CGRect.null) { bounds, index in
                let point = points[index]
                return bounds.union(CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height))
            }
        }

        func background() -> LiveScreenPixels.Colour? {
            let candidates = [0, size - 1, (size - 1) * size, before.count - 1].map { before[$0] }
            return candidates.first { base in candidates.filter { $0.distance(to: base) <= 0.09 }.count >= 3 }
        }

        func localInkBackground() -> LiveScreenPixels.Colour? {
            let outer = target.insetBy(dx: -5, dy: -5)
            let inner = target.insetBy(dx: -2, dy: -2)
            let ring = points.indices.filter { outer.contains(points[$0]) && !inner.contains(points[$0]) }
            guard ring.count >= 16 else { return nil }
            let stable = ring.filter { before[$0].distance(to: hovered[$0]) <= 0.045 }.map { before[$0] }
            // A toolbar can border another surface of a different colour. Read a stable local
            // majority beside the glyph instead of assuming all four distant corners agree.
            return stable.first { base in
                let votes = stable.filter { $0.distance(to: base) <= 0.065 }.count
                return votes * 3 >= ring.count * 2
            }
        }

        func ink(_ colors: [LiveScreenPixels.Colour], against background: LiveScreenPixels.Colour) -> Set<Int> {
            Set(points.indices.filter { target.contains(points[$0]) && colors[$0].distance(to: background) >= 0.20 })
        }

        func almostUnchanged() -> Bool {
            // A reversible response may differ slightly at antialiased edges. A changed glyph or
            // continuing animation still needs to be refused.
            let changes = changed
            return changes.count <= 6 && changes.filter { target.contains(points[$0]) }.count <= 2
        }
    }

    static func sample(_ frame: LiveScreenFrame, around target: CGRect) -> Sample? {
        guard let region = comparisonCrop(in: frame.imageBounds, around: target),
              let crop = frame.cropWithBounds(region) else { return nil }
        return Sample(image: crop.image, bounds: crop.bounds)
    }

    package static func assess(before: Sample, hovered: Sample, target: CGRect) -> Assessment {
        // A tooltip can appear beside a complete, independently verified hover cell.
        // The rectangular check requires quiet pixels around all four sides in its own margin.
        if corroborates(before: before.image, beforeBounds: before.bounds,
                        hovered: hovered.image, hoveredBounds: hovered.bounds, target: target) {
            return .verified(.rectangle)
        }
        guard let detailed = Comparison(before, hovered, target: target) else { return .refused(.captureGeometry) }
        let changed = detailed.changed
        if changed.contains(where: detailed.reachesOutside) { return .refused(.surroundingChange) }
        guard changed.count >= 8 else { return .refused(.noResponse) }
        let commonBackground = detailed.background()
        guard let base = commonBackground ?? detailed.localInkBackground() else { return .refused(.surroundingChange) }
        let formerInk = detailed.ink(detailed.before, against: base)
        guard formerInk.count >= 8 else { return .refused(.unsupportedResponse) }

        let envelope = detailed.bounds(of: changed)
        let laterInk = detailed.ink(detailed.hovered, against: base)
        let commonInk = formerInk.intersection(laterInk)
        if commonInk.count * 5 >= max(formerInk.count, laterInk.count) * 4,
           changed.filter({ commonInk.contains($0) }).count * 5 >= changed.count * 4,
           commonBackground != nil || changed.allSatisfy({ target.contains(detailed.points[$0]) }) {
            return .needsReversal(.ink)
        }
        // The nearby background establishes only ink. A wider highlight still needs
        // the original agreement across its surroundings.
        guard commonBackground != nil else { return .refused(.surroundingChange) }

        let fixedInk = formerInk.filter { detailed.before[$0].distance(to: detailed.hovered[$0]) < 0.065 }
        guard fixedInk.count * 4 >= formerInk.count * 3,
              envelope.contains(CGPoint(x: target.midX, y: target.midY)),
              envelope.width >= target.width * 0.65, envelope.height >= target.height * 0.65,
              abs(envelope.midX - target.midX) <= max(2, target.width * 0.28),
              abs(envelope.midY - target.midY) <= max(2, target.height * 0.28) else {
            return .refused(.unsupportedResponse)
        }
        let horizontal = envelope.midX, vertical = envelope.midY
        let quadrants = [
            changed.filter { detailed.points[$0].x <= horizontal && detailed.points[$0].y <= vertical }.count,
            changed.filter { detailed.points[$0].x > horizontal && detailed.points[$0].y <= vertical }.count,
            changed.filter { detailed.points[$0].x <= horizontal && detailed.points[$0].y > vertical }.count,
            changed.filter { detailed.points[$0].x > horizontal && detailed.points[$0].y > vertical }.count,
        ]
        let sampleArea = detailed.extent.width * detailed.extent.height / CGFloat(detailed.size * detailed.size)
        guard quadrants.allSatisfy({ $0 * 8 >= changed.count }),
              CGFloat(changed.count) * sampleArea >= envelope.width * envelope.height * 0.39 else {
            return .refused(.unsupportedResponse)
        }
        return .needsReversal(.highlight)
    }

    package static func repeats(before: Sample, hovered: Sample, departed: Sample, reentered: Sample,
                                target: CGRect, response: Response) -> Assessment {
        guard let away = Comparison(before, departed, target: target), away.almostUnchanged(),
              let back = Comparison(hovered, reentered, target: target), back.almostUnchanged(),
              assess(before: departed, hovered: reentered, target: target) == .needsReversal(response) else {
            return .refused(.didNotRepeat)
        }
        return .verified(response)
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
