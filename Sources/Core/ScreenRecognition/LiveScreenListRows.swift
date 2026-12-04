// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

nonisolated package enum LiveScreenListRows {
    package static func recover(_ group: LiveScreenObservation, rows: [LiveScreenObservation],
                                in observations: [LiveScreenObservation], image: CGImage, frame: CGRect) -> [LiveScreenObservation] {
        let centre = CGPoint(x: group.bounds.midX, y: group.bounds.midY)
        if let fresh = observations.first(where: { $0.role == .list && $0.bounds.contains(centre) }), let key = fresh.key {
            let items = observations.filter { $0.role == .listItem && $0.parentKey == key }
            guard let list = reconcileBacked(group, rows: rows, with: [fresh] + items) else {
                return observations
            }
            // The current capture determines selection. Keep the reading identity
            // when a highlight changes OCR's spelling of the same backed row.
            return observations.filter { $0 != fresh && !items.contains($0) } + list
        }
        guard let list = recoverKnown(group, rows: rows, image: image, frame: frame)
        else { return observations }
        let verifiedRows = list.filter { $0.role == .listItem }
        let rest = observations.filter { observation in
            guard [.staticText, .editableText, .searchField].contains(observation.role) else { return true }
            let point = CGPoint(x: observation.bounds.midX, y: observation.bounds.midY)
            return !verifiedRows.contains { $0.bounds.contains(point) }
        }
        return rest + list
    }

    /// A prior list supplies search coordinates. Its outline, row dividers, labels, selection,
    /// and hit regions must be read from the current frame before the list can be published again.
    package static func recoverKnown(_ group: LiveScreenObservation, rows: [LiveScreenObservation],
                                     image: CGImage, frame: CGRect) -> [LiveScreenObservation]? {
        let previous = group.bounds
        guard !Task.isCancelled, group.role == .list, let key = group.key, (3...12).contains(rows.count),
              frame.contains(previous.insetBy(dx: -6, dy: -6)),
              rows.allSatisfy({ $0.role == .listItem && $0.parentKey == key && (1...80).contains($0.label.count) }),
              let pixels = LiveScreenPixels(image: image, frame: frame) else { return nil }
        let prior = rows.sorted { $0.bounds.midY < $1.bounds.midY }
        if let backed = recoverBacked(group, rows: prior, pixels: pixels, frame: frame) { return backed }
        guard (44...480).contains(previous.width), (57...420).contains(previous.height) else { return nil }
        let centers = prior.map { ($0.hitRect ?? $0.bounds).midY }
        let intervals = zip(centers, centers.dropFirst())
        let distances = intervals.map { $1 - $0 }
        guard let pitch = distances.min(), (12...42).contains(pitch),
              distances.allSatisfy({ $0 - pitch <= max(4, pitch * 0.20) }),
              Set(prior.map(\.label)).count == prior.count,
              let left = rail(near: previous.minX, across: previous.minY...previous.maxY, vertical: true, pixels: pixels),
              let right = rail(near: previous.maxX, across: previous.minY...previous.maxY, vertical: true, pixels: pixels),
              let top = rail(near: previous.minY, across: left...right, vertical: false, pixels: pixels),
              let bottom = rail(near: previous.maxY, across: left...right, vertical: false, pixels: pixels) else { return nil }
        let pane = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        let range = (left + 4)...(right - 4)
        let dividers = intervals.compactMap {
            rail(near: ($0 + $1) / 2, across: range, vertical: false, pixels: pixels)
        }
        guard dividers.count == rows.count - 1 else { return nil }
        let edges = [top] + dividers + [bottom]
        let ranges = zip(edges, edges.dropFirst()).map { CGRect(x: left, y: $0, width: pane.width, height: $1 - $0) }
        let margin = min(9, max(4, pane.width * 0.04))
        let halfHeight = pitch * 0.37
        let strips = ranges.indices.map { index -> CGRect in
            let range = ranges[index]
            // At 1×, a new OCR box can move the next crop by a fraction of a point and
            // change the sampled ink. Keep the verified strip inside the freshly measured row.
            if let proof = prior[index].evidenceRect, (20...300).contains(proof.width),
               (8...42).contains(proof.height), range.insetBy(dx: 2, dy: 1).contains(proof) {
                return proof
            }
            return CGRect(x: left + margin, y: centers[index] - halfHeight, width: min(300, pane.width - margin * 2),
                          height: halfHeight * 2).intersection(range.insetBy(dx: 0, dy: 2))
        }
        guard strips.allSatisfy({ !$0.isNull && $0.height >= 8 }) else { return nil }
        var labels = LiveScreenClassicText.readStrips(in: strips, pixels: pixels)
        if labels.count == rows.count - 1 {
            // Vision can omit the first short label in a batch at one pixel per point.
            let missing = strips.filter { strip in
                !labels.contains { strip.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }
            }
            if missing.count == 1, let area = missing.first {
                labels += LiveScreenClassicText.read(in: area, pixels: pixels)
                labels.sort { $0.rect.midY < $1.rect.midY }
            }
        }
        guard labels.count == rows.count, let leading = labels.first?.rect.minX else { return nil }

        var selected = 0
        var recovered: [LiveScreenObservation] = []
        for (index, label) in labels.enumerated() {
            let names = prior.indices.filter { matches(label.text, prior[$0].label) }
            let hit = label.rect.intersection(ranges[index].insetBy(dx: 1, dy: 1))
            guard names == [index], strips[index].contains(CGPoint(x: label.rect.midX, y: label.rect.midY)),
                  fits(label, leading: leading, pitch: pitch, inside: pane), hit.width >= 4, hit.height >= 3 else { return nil }
            let highlighted = pixels.highlight(in: pane, at: label.rect.midY, rowHeight: label.rect.height + 10)
            if highlighted { selected += 1 }
            recovered.append(.init(role: .listItem, label: prior[index].label, bounds: ranges[index], hitRect: hit,
                                   state: .init(isSelected: highlighted ? true : nil), parentKey: key,
                                   evidenceRect: strips[index]))
        }
        return [.init(role: .list, label: "", bounds: pane, key: key, multiSelect: selected >= 2 ? true : nil)] + recovered
    }

    private static func recoverBacked(_ group: LiveScreenObservation, rows: [LiveScreenObservation],
                                      pixels: LiveScreenPixels, frame: CGRect) -> [LiveScreenObservation]? {
        guard rows.allSatisfy({ $0.state.isSelected != nil && $0.hitRect != nil }),
              Set(rows.map(\.label)).count == rows.count else { return nil }
        let seeds: [LiveScreenDetection.TextLine] = rows.compactMap { row in
            row.hitRect.map { .init(row.label, $0) }
        }
        // The old text only puts the search alongside an ink row. The new panel's
        // backing, caption strips and selection states are all observed again.
        guard let match = LiveScreenBackedChoices.read(lines: seeds, excluding: [], pixels: pixels, frame: frame)
        else { return nil }
        return reconcileBacked(group, rows: rows, with: match.observations)
    }

    static func reconcileBacked(_ group: LiveScreenObservation, rows: [LiveScreenObservation],
                                with current: [LiveScreenObservation]) -> [LiveScreenObservation]? {
        guard rows.allSatisfy({ $0.state.isSelected != nil && $0.hitRect != nil }),
              Set(rows.map(\.label)).count == rows.count,
              current.count == rows.count + 1,
              let currentGroup = current.first, currentGroup.role == .list,
              LiveScreenGeometry.near(group.bounds, currentGroup.bounds, within: 2.5) else { return nil }
        var list = group
        list.bounds = currentGroup.bounds
        list.multiSelect = currentGroup.multiSelect
        if !captionMatches(currentGroup.label, group.label) {
            list.label = currentGroup.label
            list.evidenceRect = currentGroup.evidenceRect
            list.refinedCaption = nil
        }
        var result = [list]
        let before = rows.sorted { $0.bounds.midY < $1.bounds.midY }
        let after = current.dropFirst().sorted { $0.bounds.midY < $1.bounds.midY }
        for (prior, current) in zip(before, after) {
            guard current.role == .listItem, current.state.isSelected != nil, let hit = current.hitRect,
                  let previous = prior.hitRect, LiveScreenGeometry.near(prior.bounds, current.bounds, within: 2.5),
                  current.bounds.contains(hit),
                  captionMatches(current.label, prior.label) || captionMatches(current.label, prior.displayLabel),
                  hit.insetBy(dx: -2, dy: -2).contains(CGPoint(x: previous.midX, y: previous.midY)) else { return nil }
            var row = prior
            row.bounds = current.bounds
            row.hitRect = hit
            row.state = current.state
            result.append(row)
        }
        return result
    }

    private static func captionMatches(_ fresh: String, _ previous: String) -> Bool {
        func canonical(_ label: String) -> String {
            label.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).filter { !$0.isWhitespace }
        }
        return matches(canonical(fresh), canonical(previous))
    }

    /// Fast OCR can omit a row when several adjacent selections use the same fill. The existing
    /// captions and two matching divider locations constrain a small reread of the missing row.
    static func recoverMissing(between lines: [LiveScreenDetection.TextLine], in bounds: CGRect,
                               image: CGImage, frame: CGRect, pixels: LiveScreenPixels,
                               attempts: inout Int) -> LiveScreenDetection.TextLine? {
        guard !Task.isCancelled, attempts < 2, lines.count == 2 else { return nil }
        let rows = lines.sorted { $0.rect.midY < $1.rect.midY }
        let upper = rows[0].rect
        let lower = rows[1].rect
        let pitch = (lower.midY - upper.midY) / 2
        let middle = upper.midY + pitch
        let leading = min(upper.minX, lower.minX)
        guard (12...42).contains(pitch), abs(upper.minX - lower.minX) <= 9,
              rows.allSatisfy({ fits($0, leading: leading, pitch: pitch, inside: bounds) }) else { return nil }

        let slack = max(4.5, pitch * 0.19)
        let dividers = [middle - pitch / 2, middle + pitch / 2]
        guard dividers.allSatisfy({ pixels.hasRowDivider(in: bounds, between: $0 - slack, and: $0 + slack) }) else { return nil }

        let left = max(bounds.minX + 3, leading - 8)
        let right = min(bounds.maxX - 3, left + 300)
        let area = CGRect(x: left, y: middle - pitch * 0.43, width: right - left, height: pitch * 0.86)
        guard bounds.contains(area), area.width >= 20,
              let transform = LiveScreenPixelTransform(pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                       points: frame),
              let crop = transform.pixelCrop(forScreenRect: area), crop.width <= 1_200, crop.height <= 144,
              let cropped = image.cropping(to: crop), !Task.isCancelled else { return nil }

        attempts += 1
        // Below this height, Vision can lose the low-density ink in a saturated selection.
        // Use the bitmap reader's contrast normalization and enlargement for the single reread.
        let labels = crop.height < 38
            ? LiveScreenClassicText.read(in: area, pixels: pixels)
            : read(cropped, in: transform.screenRect(forPixels: crop))
        guard labels.count == 1, let recovered = labels.first,
              abs(recovered.rect.midY - middle) <= pitch * 0.22,
              fits(recovered, leading: leading, pitch: pitch, inside: bounds) else { return nil }
        return recovered
    }

    private static func read(_ cropped: CGImage, in screen: CGRect) -> [LiveScreenDetection.TextLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.automaticallyDetectsLanguage = true
        guard (try? VNImageRequestHandler(cgImage: cropped).perform([request])) != nil, !Task.isCancelled,
              let results = request.results else { return [] }
        return results.flatMap { item -> [LiveScreenDetection.TextLine] in
            guard let candidate = item.topCandidates(1).first, candidate.confidence >= 0.35 else { return [] }
            let rect = LiveScreenDetection.screenRect(item.boundingBox, screen)
            return LiveScreenDetection.textLines(candidate, bounds: rect, frame: screen)
        }
    }

    private static func fits(_ row: LiveScreenDetection.TextLine, leading: CGFloat, pitch: CGFloat, inside bounds: CGRect) -> Bool {
        let rect = row.rect
        return bounds.contains(rect) && abs(rect.minX - leading) <= 9 && rect.maxX < bounds.maxX - 12
            && rect.height <= pitch * 0.70 && row.text.count <= 100 && row.text.contains(where: \.isLetter)
            && row.text.split(whereSeparator: \.isWhitespace).count <= 8
    }

    private static func rail(near expected: CGFloat, across extent: ClosedRange<CGFloat>, vertical: Bool,
                             pixels: LiveScreenPixels) -> CGFloat? {
        for shift in [0.0, -0.5, 0.5, -1, 1, -1.5, 1.5, -2, 2, -2.5, 2.5, -3, 3] {
            let position = expected + shift
            let samples = (1...9).compactMap { index -> LiveScreenPixels.Colour? in
                let along = extent.lowerBound + (extent.upperBound - extent.lowerBound) * CGFloat(index) / 10
                func sample(_ offset: CGFloat) -> LiveScreenPixels.Colour? {
                    pixels.colour(at: vertical ? CGPoint(x: position + offset, y: along) : CGPoint(x: along, y: position + offset))
                }
                guard let ink = sample(0), let before = sample(-2.5), let after = sample(2.5),
                      ink.distance(to: before) >= 0.12, ink.distance(to: after) >= 0.12,
                      before.distance(to: after) <= 0.115 else { return nil }
                return ink
            }
            if samples.contains(where: { ink in samples.filter { $0.distance(to: ink) <= 0.10 }.count >= 7 }) { return position }
        }
        return nil
    }

    private static func matches(_ fresh: String, _ previous: String) -> Bool {
        if fresh == previous { return true }
        let old = Array(previous), new = Array(fresh)
        guard old.count >= 5, abs(old.count - new.count) <= 1 else { return false }
        let prefix = zip(old, new).prefix { $0 == $1 }.count
        let oldSkip = old.count >= new.count ? 1 : 0
        let newSkip = new.count >= old.count ? 1 : 0
        return old.dropFirst(prefix + oldSkip).elementsEqual(new.dropFirst(prefix + newSkip))
    }
}
