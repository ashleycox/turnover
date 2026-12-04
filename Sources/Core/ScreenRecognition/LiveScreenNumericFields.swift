// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Reads drawn numeric fields whose repeated cell edges and captions establish the form.
nonisolated enum LiveScreenNumericFields {
    struct Match {
        let observation: LiveScreenObservation
        let box: CGRect
        let consumedText: Set<Int>
    }

    private struct Quantity {
        let text: String
        let rect: CGRect
        let unit: LiveScreenDetection.TextLine?
        let amount: String
    }

    private struct Reading {
        let name: String
        let box: CGRect
        let caption: LiveScreenDetection.TextLine
        let quantity: Quantity
        var consumedText: Set<Int> = []
    }

    private struct VisibleInput {
        let reading: Quantity
        let focused: Bool
    }

    private typealias Axis = (prefix: String, token: String, y: CGFloat)

    static func detect(lines: [LiveScreenDetection.TextLine], excluding used: Set<Int>,
                       scan: LiveScreenFormCells, columns: [[LiveScreenFormCells.Seed]]) -> [Match] {
        var matches: [Match] = []
        for column in columns {
            guard !Task.isCancelled else { return [] }
            matches += read(column, lines: lines, excluding: used, scan: scan)
            if matches.count >= 24 { break }
        }
        return Array(matches.prefix(24))
    }

    static func isMeasuredInput(_ target: LiveScreenObservation) -> Bool {
        guard target.role == .editableText, target.numericInputCaption != nil, case .text(let value) = target.value,
              quantity(value) != nil, let hit = target.hitRect, let evidence = target.evidenceRect else { return false }
        let margin = 10 * target.measurementScale
        return evidence.contains(hit) && hit.minX - evidence.minX >= margin && evidence.maxX - hit.maxX >= margin
    }

    /// A hover redraw can change the border. Re-establish the same visible value and caption in both frames.
    static func matchesInput(_ target: LiveScreenObservation, in old: LiveScreenFrame, against fresh: LiveScreenFrame) -> Bool {
        guard old.window == fresh.window, isMeasuredInput(target), let hit = target.hitRect,
              let evidence = target.evidenceRect, let label = target.numericInputCaption,
              let previous = observedInput(hit: hit, evidence: evidence, label: label, in: old),
              let current = observedInput(hit: hit, evidence: evidence, label: label, in: fresh) else { return false }
        // An AX provider may omit the unit. The freshly measured visual reading is the evidence for this click.
        return current.reading.text == previous.reading.text
    }

    /// Recover a changed value or a painted focus ring after the original hit was established.
    static func refreshedInput(_ target: LiveScreenObservation, in frame: LiveScreenFrame) -> LiveScreenObservation? {
        guard isMeasuredInput(target), let hit = target.hitRect, let evidence = target.evidenceRect,
              let label = target.numericInputCaption,
              let input = observedInput(hit: hit, evidence: evidence, label: label, in: frame) else { return nil }
        var result = target
        result.bounds = input.reading.rect
        result.value = .text(input.reading.text)
        result.state.isFocused = input.focused ? true : nil
        return result
    }

    private static func observedInput(hit: CGRect, evidence: CGRect, label: String, in frame: LiveScreenFrame) -> VisibleInput? {
        let area = evidence.insetBy(dx: -6, dy: -7).intersection(frame.imageBounds)
        guard let crop = frame.cropWithBounds(area), crop.bounds.contains(evidence),
              let pixels = LiveScreenPixels(image: crop.image, frame: crop.bounds) else { return nil }
        let scan = LiveScreenFormCells(pixels: pixels, frame: crop.bounds)
        let margin = max(2, hit.height * 0.14 / 0.72)
        guard let box = scan.cell(between: hit.minX - margin, and: evidence.maxX, around: hit.midY),
              let reading = readQuantity(in: box, pixels: pixels) else { return nil }
        let focused = pixels.hasFieldFocusRing(in: box)
        guard focused || scan.hasOutline(box) else { return nil }
        let observed = recoverUnit(for: reading, in: box, pixels: pixels) ?? reading
        guard let fresh = inputTarget(in: box, for: observed, outlined: true),
              LiveScreenGeometry.near(fresh, hit, within: 3) else { return nil }
        let caption = CGRect(x: evidence.minX - 3, y: box.minY - 1,
                             width: box.minX - evidence.minX + 1, height: box.height + 2).intersection(crop.bounds)
        let labels = LiveScreenClassicText.read(in: caption, pixels: pixels)
        guard labels.count == 1, labels[0].text.compare(label, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame else { return nil }
        return VisibleInput(reading: observed, focused: focused)
    }

    /// Short numbers and single-letter labels can drop out of the fast pass. Reread
    /// one independently measured column in a helper so accurate OCR cannot stall capture.
    @concurrent static func reread(_ image: CGImage, frame: CGRect,
                                   existing: [LiveScreenObservation],
                                   onPreparation: @Sendable (Task<Bool, Never>) -> Void = { _ in }) async -> [LiveScreenObservation] {
        let text = existing.compactMap { item in
            item.role == .staticText ? LiveScreenDetection.TextLine(item.label, item.bounds) : nil
        }
        guard !Task.isCancelled, let pixels = LiveScreenPixels(image: image, frame: frame) else { return [] }
        let scan = LiveScreenFormCells(pixels: pixels, frame: frame)
        let known = existing.filter { $0.role == .editableText && $0.value != nil }
        let candidates = scan.columns(in: text, excluding: []).filter { column in
            column.filter { seed in !known.contains { seed.box.contains(centre($0.bounds)) } }.count >= 2
        }
        guard let column = candidates.max(by: { $0.count < $1.count }), let first = column.first else { return [] }
        let bounds = column.reduce(CGRect.null) { $0.union($1.box).union(text[$1.caption].rect) }
        let margin = first.box.height
        let region = CGRect(x: bounds.minX - 7, y: bounds.minY - 5, width: bounds.width + 14,
                            height: bounds.height + margin * 2.7).intersection(frame)
        guard region.width <= 270, region.height <= 300,
              let transform = LiveScreenPixelTransform(pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                       points: frame),
              let pixelsRect = transform.pixelCrop(forScreenRect: region),
              let crop = image.cropping(to: pixelsRect) else { return [] }
        let reading = await LiveScreenAccurateOCR.read(crop, onPreparation: onPreparation)
        guard !Task.isCancelled else { return [] }
        let area = transform.screenRect(forPixels: pixelsRect)
        // Thin dividers can disappear when the whole window is reduced for detection.
        guard let native = LiveScreenPixels(image: crop, frame: area) else { return [] }
        let lines = reading.compactMap { item -> LiveScreenDetection.TextLine? in
            guard item.confidence >= 0.65 else { return nil }
            let r = item.normalizedBounds
            let box = CGRect(x: area.minX + r.minX * area.width, y: area.minY + r.minY * area.height,
                             width: r.width * area.width, height: r.height * area.height)
            return .init(item.text, box)
        }.sorted { $0.rect.midY < $1.rect.midY }
        return readVerifiedColumn(first.box, in: lines, scan: LiveScreenFormCells(pixels: native, frame: area))
    }

    private static func readVerifiedColumn(_ first: CGRect, in lines: [LiveScreenDetection.TextLine],
                                           scan: LiveScreenFormCells) -> [LiveScreenObservation] {
        var axis: Axis?
        var result: [Reading] = []
        for value in lines where value.rect.midX > first.minX && value.rect.midX < first.maxX {
            let y = value.rect.midY
            guard var text = quantity(value.text),
                  let box = scan.cell(between: first.minX, and: first.maxX, around: y),
                  scan.sameColumn(first, box),
                  !result.contains(where: { box.contains(centre($0.quantity.rect)) }) else { continue }
            let captions = lines.filter { line in
                line.rect.maxX < box.minX && abs(line.rect.midY - y) <= box.height * 0.36 &&
                    (2...150).contains(box.minX - line.rect.maxX) &&
                    (isAxis(line.text) || line.text.filter(\.isLetter).count >= 2)
            }
            guard let label = captions.max(by: { $0.rect.maxX < $1.rect.maxX }),
                  let name = fieldName(label.text, at: box, axis: &axis) else { continue }
            let amount = text
            var suffix: LiveScreenDetection.TextLine?
            if !text.contains(where: { $0.isLetter || "°%‰".contains($0) }),
               let unit = lines.first(where: { candidate in
                   isUnit(candidate.text) && candidate.rect.minX > value.rect.maxX &&
                       box.contains(centre(candidate.rect)) && abs(candidate.rect.midY - y) <= box.height * 0.30
               }) {
                text += unit.text == "°" || unit.text == "%" ? unit.text : " " + unit.text
                suffix = unit
            }
            result.append(.init(name: name, box: box, caption: label,
                                quantity: .init(text: text, rect: value.rect, unit: suffix, amount: amount)))
        }
        return observations(result, scan: scan).map(\.observation)
    }

    private static func read(_ column: [LiveScreenFormCells.Seed], lines: [LiveScreenDetection.TextLine], excluding used: Set<Int>,
                             scan: LiveScreenFormCells) -> [Match] {
        let anchors = Array(column.sorted { $0.box.midY < $1.box.midY }.prefix(12))
        var boxes = anchors.map(\.box)
        for anchor in anchors {
            let box = anchor.box
            let strideHeight = max(4, box.height / 3)
            for y in stride(from: box.midY + strideHeight, through: box.midY + box.height * 2.8, by: strideHeight) {
                guard let neighbor = scan.cell(between: box.minX, and: box.maxX, around: y),
                      abs(neighbor.height - box.height) <= max(3, box.height * 0.24),
                      !boxes.contains(where: { $0.intersects(neighbor) }) else { continue }
                boxes.append(neighbor)
                if boxes.count >= 18 { break }
            }
            if boxes.count >= 18 { break }
        }
        boxes.sort { $0.midY < $1.midY }

        var result: [Reading] = []
        var lastAxis: Axis?
        for box in boxes {
            guard !Task.isCancelled else { return [] }
            let anchor = anchors.first { $0.box == box }
            let measured = anchor.map { lines[$0.caption] } ?? readCaption(beside: box, scan: scan)
            guard let measured, let quantity = readQuantity(in: box, pixels: scan.pixels),
                  let name = fieldName(measured.text, at: box, axis: &lastAxis) else { continue }
            let consumed = Set(lines.indices.filter { index in
                !used.contains(index) && (box.contains(centre(lines[index].rect)) ||
                    measured.rect.insetBy(dx: -2, dy: -2).contains(centre(lines[index].rect)))
            })
            result.append(.init(name: name, box: box, caption: measured, quantity: quantity, consumedText: consumed))
        }
        return observations(result, scan: scan)
    }

    private static func observations(_ rows: [Reading], scan: LiveScreenFormCells) -> [Match] {
        guard rows.count >= 2 else { return [] }
        func neighbors(of index: Int) -> [Int] {
            let box = rows[index].box
            return rows.indices.filter { other in
                other != index && scan.sameColumn(box, rows[other].box)
                    && abs(box.midY - rows[other].box.midY) <= box.height * 3
            }
        }
        let outlines = rows.map { scan.hasOutline($0.box) }
        let initialTargets = rows.enumerated().map { index, row in
            inputTarget(in: row.box, for: row.quantity, outlined: outlines[index])
        }
        let recovered = rows.enumerated().map { index, row -> Quantity? in
            let peers = neighbors(of: index)
            guard !peers.isEmpty, hasLeadingAmount(row.quantity, in: row.box), outlines[index] else { return nil }
            if initialTargets[index] != nil, peers.contains(where: {
                initialTargets[$0] != nil && rows[$0].quantity.unit?.text == row.quantity.unit?.text
            }) { return nil }
            return recoverUnit(for: row.quantity, in: row.box, pixels: scan.pixels)
        }
        let readings = rows.enumerated().map { recovered[$0.offset] ?? $0.element.quantity }
        let targets = rows.enumerated().map { index, row in
            inputTarget(in: row.box, for: readings[index], outlined: outlines[index])
        }
        return rows.enumerated().map { index, row in
            // A nearby matching input gives stronger evidence than the outline of a single value.
            let reading = readings[index]
            let corroborated = neighbors(of: index).contains { other in
                targets[other] != nil && ((recovered[index] == nil && recovered[other] == nil)
                    || reading.unit?.text == readings[other].unit?.text)
            }
            let hit = corroborated ? targets[index] : nil
            var observation = LiveScreenObservation(role: .editableText, label: row.name, bounds: reading.rect,
                                                     hitRect: hit, value: .text(reading.text),
                                                     evidenceRect: row.box.union(row.caption.rect), allowsVisualVerification: hit != nil)
            if hit != nil { observation.numericInputCaption = row.caption.text }
            return Match(observation: observation, box: row.box, consumedText: row.consumedText)
        }
    }

    private static func fieldName(_ label: String, at box: CGRect, axis: inout Axis?) -> String? {
        let words = label.split(whereSeparator: \.isWhitespace)
        if let token = words.last.map(String.init), isAxis(token) {
            if words.count >= 2 {
                axis = (words.dropLast().joined(separator: " "), token, box.midY)
            } else if let previous = axis, previous.token.lowercased() != token.lowercased(),
                      box.midY - previous.y < box.height * 1.6 {
                axis = (previous.prefix, token, box.midY)
                return previous.prefix + " " + token.uppercased()
            }
        } else {
            axis = nil
        }
        return label.filter(\.isLetter).count >= 2 ? label : nil
    }

    private static func readCaption(beside box: CGRect, scan: LiveScreenFormCells) -> LiveScreenDetection.TextLine? {
        let h = box.height
        let bounds = CGRect(x: box.minX - min(150, h * 8), y: box.minY + h * 0.13,
                            width: min(150, h * 8) - 3, height: h * 0.74).intersection(scan.frame)
        return LiveScreenClassicText.read(in: bounds, pixels: scan.pixels).last {
            $0.rect.maxX <= box.minX && box.minX - $0.rect.maxX <= max(20, h * 3)
                && ($0.text.filter(\.isLetter).count >= 2 || isAxis($0.text))
        }
    }

    private static func readQuantity(in box: CGRect, pixels: LiveScreenPixels) -> Quantity? {
        let contents = quantityArea(in: box)
        let lines = LiveScreenClassicText.read(in: contents, pixels: pixels)
            .sorted { $0.rect.minX < $1.rect.minX }
        guard let first = lines.first,
              let amount = quantity(first.text), contents.insetBy(dx: -1, dy: -1).contains(centre(first.rect)) else { return nil }
        if lines.count == 2, let suffix = lines.last,
           abs(suffix.rect.midY - first.rect.midY) <= max(3, first.rect.height * 0.38), isUnit(suffix.text),
           !amount.contains(where: { $0.isLetter || "°%‰".contains($0) }) {
            return attaching(suffix, to: amount, at: first.rect)
        }
        return lines.count == 1 ? .init(text: amount, rect: first.rect, unit: nil, amount: amount) : nil
    }

    private static func recoverUnit(for reading: Quantity, in box: CGRect, pixels: LiveScreenPixels) -> Quantity? {
        guard hasLeadingAmount(reading, in: box) else { return nil }
        let contents = quantityArea(in: box)
        let suffixLane = contents.intersection(CGRect(x: box.midX, y: box.minY, width: box.width / 2, height: box.height))
        // Faint suffix strokes can disappear in binary OCR. Read the separately positioned lane in shades.
        let lines = LiveScreenClassicText.readPreservingShades(in: suffixLane, pixels: pixels)
        guard lines.count == 1, let suffix = lines.first, isUnit(suffix.text),
              isSeparateUnit(suffix.rect, from: reading.rect, in: box) else { return nil }
        return attaching(suffix, to: reading.amount, at: reading.rect)
    }

    private static func attaching(_ unit: LiveScreenDetection.TextLine, to amount: String, at rect: CGRect) -> Quantity {
        let spacing = unit.text == "°" || unit.text == "%" ? "" : " "
        return .init(text: amount + spacing + unit.text, rect: rect, unit: unit, amount: amount)
    }

    private static func quantityArea(in box: CGRect) -> CGRect {
        box.insetBy(dx: max(2, box.height * 0.12), dy: max(2, box.height * 0.13))
    }

    private static func quantity(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = name.prefix { $0.isNumber || "+−-.,٫".contains($0) }
        guard digits.contains(where: \.isNumber), digits.count <= 18 else { return nil }
        let delimiters = digits.filter { ".,٫".contains($0) }
        let sign = digits.filter { "+−-".contains($0) }
        guard delimiters.count <= 1, sign.isEmpty || (sign.count == 1 && digits.first == sign.first) else { return nil }
        let suffix = name.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
        guard suffix.isEmpty || isUnit(suffix) else { return nil }
        return suffix.isEmpty || suffix == "°" || suffix == "%" ? String(digits) + suffix : String(digits) + " " + suffix
    }

    private static func isUnit(_ text: String) -> Bool {
        (1...5).contains(text.count) && text.allSatisfy { $0.isLetter || "°%‰²³".contains($0) }
    }

    private static func isAxis(_ value: String) -> Bool {
        value.count == 1 && "XYZWxyz".contains(value)
    }

    private static func centre(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

    private static func hasLeadingAmount(_ quantity: Quantity, in box: CGRect) -> Bool {
        !quantity.amount.contains(where: { $0.isLetter || "°%‰".contains($0) }) && box.contains(quantity.rect)
            && quantity.rect.minX - box.minX <= box.height * 0.55 && quantity.rect.maxX < box.midX
    }

    private static func isSeparateUnit(_ unit: CGRect, from amount: CGRect, in box: CGRect) -> Bool {
        box.contains(unit) && unit.midX >= box.minX + box.width * 0.68
            && unit.minX - amount.maxX >= box.height * 0.75
            && abs(unit.midY - amount.midY) <= box.height * 0.24
    }

    private static func inputTarget(in box: CGRect, for quantity: Quantity, outlined: Bool) -> CGRect? {
        let h = box.height
        guard let unit = quantity.unit?.rect, hasLeadingAmount(quantity, in: box),
              isSeparateUnit(unit, from: quantity.rect, in: box), outlined else { return nil }
        // The trailing unit can be a separate drawing. Keep input inside the leading text lane.
        let margin = max(2, h * 0.14)
        return CGRect(x: box.minX + margin, y: box.minY + margin,
                      width: unit.minX - box.minX - margin * 2, height: h - margin * 2)
    }
}
