// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

/// A detector proposal limits where to look. The outline, centre and caption still need visual evidence.
nonisolated enum LiveScreenRadioRings {
    struct Recovery {
        let observations: [LiveScreenObservation]
        let usedText: Set<Int>
    }

    private struct Ring {
        let bounds: CGRect
        let selected: Bool
        let score: Int
    }

    private static let directions: [(CGFloat, CGFloat)] = [
        (1, 0), (0.866, 0.5), (0.5, 0.866), (0, 1), (-0.5, 0.866), (-0.866, 0.5),
        (-1, 0), (-0.866, -0.5), (-0.5, -0.866), (0, -1), (0.5, -0.866), (0.866, -0.5)
    ]

    static func recover(proposals: [LiveScreenControlDetector.Proposal], lines: [LiveScreenDetection.TextLine],
                        pixels: LiveScreenPixels, image: CGImage, frame: CGRect) -> Recovery? {
        var rings: [Ring] = []
        let radioProposals = proposals.lazy.filter { $0.role == .radioButton && $0.confidence >= 0.30 }
        for proposal in radioProposals.prefix(8) {
            guard !Task.isCancelled else { return nil }
            guard let ring = readRing(near: proposal.bounds, in: pixels),
                  !rings.contains(where: { $0.bounds.intersects(ring.bounds) }) else { continue }
            rings.append(ring)
        }
        if rings.count == 1, let known = rings.first,
           let neighbor = sibling(of: known, near: lines, pixels: pixels) {
            rings.append(neighbor)
        }
        let pairs = rings.filter(\.selected).compactMap { active -> (Ring, Ring)? in
            let neighbors = rings.filter { !$0.selected && aligned($0.bounds, active.bounds) }
            let otherSelected = rings.contains { $0.selected && $0.bounds != active.bounds && aligned($0.bounds, active.bounds) }
            guard neighbors.count == 1, !otherSelected, let neighbor = neighbors.first else { return nil }
            return active.bounds.midX < neighbor.bounds.midX ? (active, neighbor) : (neighbor, active)
        }
        guard pairs.count == 1, let (first, second) = pairs.first,
              let left = caption(after: first.bounds, before: second.bounds.minX, image: image, frame: frame),
              let right = caption(after: second.bounds, before: frame.maxX, image: image, frame: frame),
              left.text.caseInsensitiveCompare(right.text) != .orderedSame else { return nil }
        let observations = [(first, left), (second, right)].map { ring, label in
            let bounds = ring.bounds.union(label.rect)
            return LiveScreenObservation(role: .radioButton, label: label.text, bounds: bounds, hitRect: ring.bounds,
                                         state: .init(isChecked: ring.selected), evidenceRect: bounds)
        }
        let used = lines.indices.filter { index in
            let rect = lines[index].rect
            return observations.contains { item in
                let overlap = item.bounds.intersection(rect)
                return !overlap.isNull && overlap.width * overlap.height >= 0.45 * rect.width * rect.height
            }
        }
        return Recovery(observations: observations, usedText: Set(used))
    }

    private static func sibling(of known: Ring, near lines: [LiveScreenDetection.TextLine], pixels: LiveScreenPixels) -> Ring? {
        let diameter = known.bounds.width
        let nearby = lines.lazy.filter { line in
            abs(line.rect.midY - known.bounds.midY) <= diameter * 0.55
                && abs(line.rect.minX - known.bounds.midX) <= diameter * 9
                && line.text.filter(\.isLetter).count >= 2
        }
        var found: [Ring] = []
        for line in nearby.prefix(6) {
            guard !Task.isCancelled else { return nil }
            let words = line.text.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            let leadingMark = words.count == 2 && ["O", "o", "0", "u", "U", "◯", "○", "●"].contains(words[0])
            let left = line.rect.minX - (leadingMark ? 0 : diameter * 1.22)
            let seed = CGRect(x: left, y: known.bounds.midY - diameter / 2, width: diameter, height: diameter)
            guard let ring = readRing(near: seed, in: pixels), ring.selected != known.selected,
                  aligned(known.bounds, ring.bounds),
                  line.rect.minX <= ring.bounds.maxX + diameter * 0.75,
                  line.rect.maxX > ring.bounds.maxX else { continue }
            if !found.contains(where: { $0.bounds.intersects(ring.bounds) }) { found.append(ring) }
        }
        return found.count == 1 ? found.first : nil
    }

    private static func aligned(_ left: CGRect, _ right: CGRect) -> Bool {
        let diameter = min(left.width, right.width)
        return abs(left.midY - right.midY) <= diameter * 0.27
            && abs(left.width - right.width) <= diameter * 0.30
            && (diameter * 1.6...diameter * 9).contains(abs(left.midX - right.midX))
    }

    private static func readRing(near proposal: CGRect, in pixels: LiveScreenPixels) -> Ring? {
        guard (9...30).contains(proposal.width), (9...30).contains(proposal.height),
              (0.70...1.4).contains(proposal.width / proposal.height) else { return nil }
        let step = max(pixels.sampleSpacing * 0.5, min(proposal.width, proposal.height) / 16)
        let offset = Int(min(proposal.width, proposal.height) * 0.49 / step)
        let radius = (proposal.width + proposal.height) / 4
        var best: Ring?
        var bestScore = -Double.infinity
        for x in -offset...offset {
            for y in -offset...offset {
                let center = CGPoint(x: proposal.midX + CGFloat(x) * step, y: proposal.midY + CGFloat(y) * step)
                for factor in [0.85, 0.95, 1.05, 1.15, 1.25] {
                    guard let fit = readRing(center: center, radius: radius * factor, in: pixels),
                          LiveScreenControlFusion.overlaps(proposal, fit.bounds) else { continue }
                    let score = Double(fit.score) - 0.25 * hypot(Double(x), Double(y)) - 2 * abs(factor - 1)
                    if score > bestScore {
                        bestScore = score
                        best = fit
                    }
                }
            }
        }
        return best
    }

    private static func readRing(center: CGPoint, radius: CGFloat, in pixels: LiveScreenPixels) -> Ring? {
        guard let core = pixels.colour(at: center), core.chroma <= 0.12, min(core.r, core.g, core.b) >= 0.77 else { return nil }
        var accents = 0, emptyEdges = 0, outer = 0, inner = 0
        for (dx, dy) in directions {
            func sample(_ fraction: CGFloat) -> LiveScreenPixels.Colour? {
                pixels.colour(at: CGPoint(x: center.x + dx * radius * fraction, y: center.y + dy * radius * fraction))
            }
            guard let field = sample(1.28), let middle = sample(0.61), let inside = sample(0.23) else { return nil }
            if field.chroma <= 0.13 && field.distance(to: core) <= 0.17 { outer += 1 }
            if inside.distance(to: core) <= 0.11 { inner += 1 }
            let edge = [0.84, 0.94, 1.04].compactMap(sample)
            if middle.chroma >= 0.28 && middle.distance(to: core) >= 0.35
                && edge.contains(where: { $0.distance(to: middle) <= 0.18 }) { accents += 1 }
            if middle.distance(to: core) <= 0.10,
               edge.contains(where: { $0.chroma <= 0.19 && $0.distance(to: field) >= 0.105
                   && $0.distance(to: core) >= 0.13 }) { emptyEdges += 1 }
        }
        guard outer >= 11, inner >= 11, accents >= 10 || emptyEdges >= 10 else { return nil }
        let bounds = CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
        return Ring(bounds: bounds, selected: accents >= 10, score: outer + inner + max(accents, emptyEdges) * 2)
    }

    private static func caption(after ring: CGRect, before limit: CGFloat, image: CGImage,
                                frame: CGRect) -> LiveScreenDetection.TextLine? {
        let x = ring.maxX + max(1, ring.width * 0.12)
        let right = min(limit - 2, x + ring.width * 5)
        guard !Task.isCancelled, right - x >= 8, let transform = LiveScreenPixelTransform(
            pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height), points: frame
        ) else { return nil }
        let area = CGRect(x: x, y: ring.midY - ring.height * 0.84, width: right - x, height: ring.height * 1.68)
        guard let rect = transform.pixelCrop(forScreenRect: area), let crop = image.cropping(to: rect) else { return nil }
        let scale = max(1, min(3, 76 / CGFloat(crop.height)))
        let width = Int(CGFloat(crop.width) * scale), height = Int(CGFloat(crop.height) * scale)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        // At the captured scale a short label's antialiased strokes can be lost to fast OCR.
        // Interpolated enlargement keeps them readable without switching Vision recognition modes.
        context.interpolationQuality = .high
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let enlarged = context.makeImage() else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.automaticallyDetectsLanguage = true
        guard (try? VNImageRequestHandler(cgImage: enlarged).perform([request])) != nil,
              let found = request.results, found.count == 1, let line = found.first,
              let best = line.topCandidates(1).first, best.confidence >= 0.35 else { return nil }
        let label = LiveScreenDetection.readable(best.string)
        let bounds = LiveScreenDetection.screenRect(line.boundingBox, transform.screenRect(forPixels: rect))
        guard label.filter(\.isLetter).count >= 2, label.count <= 32,
              bounds.minX - ring.maxX <= ring.width * 0.80 else { return nil }
        return .init(label, bounds)
    }

    static func groupHorizontal(in observations: inout [LiveScreenObservation]) {
        let items = observations.indices.filter {
            let item = observations[$0]
            return item.role == .radioButton && item.parentKey == nil && item.hitRect != nil
                && item.state.isChecked != nil && !item.label.isEmpty
        }.sorted { observations[$0].bounds.minX < observations[$1].bounds.minX }
        var groups: [[Int]] = []
        for index in items {
            let item = observations[index]
            guard let hit = item.hitRect else { continue }
            if let group = groups.firstIndex(where: { group in
                guard let last = group.last, let previous = observations[last].hitRect,
                      aligned(previous, hit), item.label != observations[last].label else { return false }
                let gap = hit.minX - observations[last].bounds.maxX
                guard gap >= -hit.width * 0.18 && gap <= hit.width * 2.5 else { return false }
                let corridor = CGRect(x: previous.maxX, y: hit.minY, width: hit.minX - previous.maxX, height: hit.height)
                return !observations.contains { $0.role != .radioButton && $0.hitRect?.intersects(corridor) == true }
            }) {
                groups[group].append(index)
            } else {
                groups.append([index])
            }
        }
        for group in groups where group.count >= 2 {
            guard group.filter({ observations[$0].state.isChecked == true }).count == 1 else { continue }
            let bounds = group.reduce(CGRect.null) { $0.union(observations[$1].bounds) }
            let key = "radio-\(Int(bounds.minX.rounded())),\(Int(bounds.minY.rounded()))"
            for index in group { observations[index].parentKey = key }
            observations.append(.init(role: .groupBox, label: "", bounds: bounds, key: key))
        }
    }
}
