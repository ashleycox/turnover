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

    private struct Seed {
        let box: CGRect
        let caption: Int
    }

    private typealias Axis = (prefix: String, token: String, y: CGFloat)

    static func detect(lines: [LiveScreenDetection.TextLine], excluding used: Set<Int>,
                       pixels: LiveScreenPixels, frame: CGRect) -> [Match] {
        let scan = Scan(pixels: pixels, frame: frame)
        var matches: [Match] = []
        for column in columns(in: lines, excluding: used, scan: scan) {
            guard !Task.isCancelled else { return [] }
            matches += read(column, lines: lines, excluding: used, scan: scan)
            if matches.count >= 24 { break }
        }
        return Array(matches.prefix(24))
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
        let scan = Scan(pixels: pixels, frame: frame)
        let known = existing.filter { $0.role == .editableText && $0.value != nil }
        let candidates = columns(in: text, excluding: [], scan: scan).filter { column in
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
        return readVerifiedColumn(first.box, in: lines, scan: Scan(pixels: native, frame: area))
    }

    private static func columns(in lines: [LiveScreenDetection.TextLine], excluding used: Set<Int>, scan: Scan) -> [[Seed]] {
        var columns: [[Seed]] = []
        for index in lines.indices.prefix(240) where !used.contains(index) {
            guard !Task.isCancelled else { return [] }
            let line = lines[index]
            let h = line.rect.height
            guard (5...24).contains(h), line.rect.width <= 205,
                  line.text.filter(\.isLetter).count >= 2, line.text.count <= 52,
                  let box = scan.cell(after: line.rect) else { continue }
            if let column = columns.firstIndex(where: { scan.sameColumn($0[0].box, box) }) {
                if !columns[column].contains(where: { $0.box.intersects(box) }) {
                    columns[column].append(.init(box: box, caption: index))
                }
            } else {
                columns.append([.init(box: box, caption: index)])
            }
        }
        return columns.filter { $0.count >= 2 }
    }

    private static func readVerifiedColumn(_ first: CGRect, in lines: [LiveScreenDetection.TextLine],
                                           scan: Scan) -> [LiveScreenObservation] {
        var axis: Axis?
        var result: [LiveScreenObservation] = []
        for value in lines where value.rect.midX > first.minX && value.rect.midX < first.maxX {
            let y = value.rect.midY
            guard var text = quantity(value.text),
                  let box = scan.cell(between: first.minX, and: first.maxX, around: y),
                  scan.sameColumn(first, box),
                  !result.contains(where: { box.contains(centre($0.bounds)) }) else { continue }
            let captions = lines.filter { line in
                line.rect.maxX < box.minX && abs(line.rect.midY - y) <= box.height * 0.36 &&
                    (2...150).contains(box.minX - line.rect.maxX) &&
                    (isAxis(line.text) || line.text.filter(\.isLetter).count >= 2)
            }
            guard let label = captions.max(by: { $0.rect.maxX < $1.rect.maxX }),
                  let name = fieldName(label.text, at: box, axis: &axis) else { continue }
            if !text.contains(where: { $0.isLetter || "°%‰".contains($0) }),
               let unit = lines.first(where: { candidate in
                   isUnit(candidate.text) && candidate.rect.minX > value.rect.maxX &&
                       box.contains(centre(candidate.rect)) && abs(candidate.rect.midY - y) <= box.height * 0.30
               }) {
                text += unit.text == "°" || unit.text == "%" ? unit.text : " " + unit.text
            }
            result.append(.init(role: .editableText, label: name, bounds: value.rect, value: .text(text),
                                evidenceRect: box.union(label.rect), allowsVisualVerification: false))
        }
        return result.count >= 2 ? result : []
    }

    private static func read(_ column: [Seed], lines: [LiveScreenDetection.TextLine], excluding used: Set<Int>,
                             scan: Scan) -> [Match] {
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

        var result: [Match] = []
        var lastAxis: Axis?
        for box in boxes {
            guard !Task.isCancelled else { return [] }
            let anchor = anchors.first { $0.box == box }
            let measured = anchor.map { lines[$0.caption] } ?? readCaption(beside: box, scan: scan)
            guard let measured, let quantity = readQuantity(in: box, pixels: scan.pixels),
                  let name = fieldName(measured.text, at: box, axis: &lastAxis) else { continue }
            let evidence = box.union(measured.rect)
            let consumed = Set(lines.indices.filter { index in
                !used.contains(index) && (box.contains(centre(lines[index].rect)) ||
                    measured.rect.insetBy(dx: -2, dy: -2).contains(centre(lines[index].rect)))
            })
            let observation = LiveScreenObservation(role: .editableText, label: name,
                                                     bounds: quantity.rect, value: .text(quantity.text),
                                                     evidenceRect: evidence, allowsVisualVerification: false)
            result.append(.init(observation: observation, box: box, consumedText: consumed))
        }
        return result.count >= 2 ? result : []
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

    private static func readCaption(beside box: CGRect, scan: Scan) -> LiveScreenDetection.TextLine? {
        let h = box.height
        let bounds = CGRect(x: box.minX - min(150, h * 8), y: box.minY + h * 0.13,
                            width: min(150, h * 8) - 3, height: h * 0.74).intersection(scan.frame)
        return LiveScreenClassicText.read(in: bounds, pixels: scan.pixels).last {
            $0.rect.maxX <= box.minX && box.minX - $0.rect.maxX <= max(20, h * 3)
                && ($0.text.filter(\.isLetter).count >= 2 || isAxis($0.text))
        }
    }

    private static func readQuantity(in box: CGRect, pixels: LiveScreenPixels)
        -> (text: String, rect: CGRect)? {
        let contents = box.insetBy(dx: max(2, box.height * 0.12), dy: max(2, box.height * 0.13))
        let lines = LiveScreenClassicText.read(in: contents, pixels: pixels)
            .sorted { $0.rect.minX < $1.rect.minX }
        guard let first = lines.first,
              var value = quantity(first.text), contents.insetBy(dx: -1, dy: -1).contains(centre(first.rect)) else { return nil }
        if lines.count == 2, let suffix = lines.last,
           abs(suffix.rect.midY - first.rect.midY) <= max(3, first.rect.height * 0.38), isUnit(suffix.text),
           !value.contains(where: { $0.isLetter || "°%‰".contains($0) }) {
            value += suffix.text == "°" || suffix.text == "%" ? suffix.text : " " + suffix.text
        } else if lines.count != 1 {
            return nil
        }
        return (value, first.rect)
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

    private struct Scan {
        let pixels: LiveScreenPixels
        let frame: CGRect
        var step: CGFloat { max(0.72, pixels.sampleSpacing) }

        func sameColumn(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) <= 3 && abs(a.maxX - b.maxX) <= 3 && abs(a.height - b.height) <= 5
        }

        func cell(after label: CGRect) -> CGRect? {
            let h = label.height
            let start = label.maxX + max(4, h * 0.35)
            let end = min(label.maxX + min(300, h * 20), frame.maxX - 3)
            let y = label.midY
            let marks = [y - h * 0.36, y, y + h * 0.36]
            let rails = edges(from: start, to: end, along: marks, vertical: true)
            for (index, left) in rails.prefix(8).enumerated() {
                for right in rails.dropFirst(index + 1) where (max(40, h * 3)...min(270, h * 20)).contains(right - left) {
                    if let cell = cell(between: left, and: right, around: y), cell.height >= h * 1.05 { return cell }
                }
            }
            return nil
        }

        func cell(between left: CGFloat, and right: CGFloat, around y: CGFloat) -> CGRect? {
            let width = right - left
            guard width >= 40, frame.minY + 8 < y, y < frame.maxY - 8 else { return nil }
            let sides = [y - 4, y, y + 4]
            guard hasEdge(at: left, along: sides, vertical: true), hasEdge(at: right, along: sides, vertical: true),
                  sides.filter({ pairedBacking(left: left, right: right, at: $0) }).count >= 2 else { return nil }
            let spans = [0.20, 0.33, 0.66, 0.80].map { left + width * $0 }
            guard let top = edges(from: max(frame.minY + 2, y - 21), to: y - 5, along: spans, vertical: false).last,
                  let bottom = edges(from: y + 5, to: min(y + 21, frame.maxY - 2), along: spans, vertical: false).first,
                  (12...36).contains(bottom - top), abs((bottom + top) / 2 - y) <= (bottom - top) * 0.29 else { return nil }
            let box = CGRect(x: left, y: top, width: width, height: bottom - top)
            let backing = [0.18, 0.35, 0.64, 0.83].compactMap { fraction in
                pixels.colour(at: CGPoint(x: left + width * fraction, y: top + box.height * 0.23))
            }
            guard backing.contains(where: { color in
                color.chroma <= 0.20 && backing.filter { $0.distance(to: color) <= 0.065 }.count >= 3
            }) else { return nil }
            return box
        }

        private func pairedBacking(left: CGFloat, right: CGFloat, at y: CGFloat) -> Bool {
            let margin = max(2, step * 1.9)
            func same(_ a: CGFloat, _ b: CGFloat) -> Bool {
                guard let first = pixels.colour(at: CGPoint(x: a, y: y)),
                      let second = pixels.colour(at: CGPoint(x: b, y: y)) else { return false }
                return first.distance(to: second) <= 0.065
            }
            return same(left - margin, right + margin) && same(left + margin, right - margin)
        }

        private func edges(from start: CGFloat, to end: CGFloat, along marks: [CGFloat], vertical: Bool) -> [CGFloat] {
            guard start <= end else { return [] }
            let origin = vertical ? frame.minX : frame.minY
            let first = origin + (ceil((start - origin) / step - 0.5) + 0.5) * step
            var result: [CGFloat] = []
            var run: [CGFloat] = []
            for coordinate in stride(from: first, through: end, by: step) {
                if hasEdge(at: coordinate, along: marks, vertical: vertical) {
                    run.append(coordinate)
                } else if !run.isEmpty {
                    if run.count <= 6 { result.append(run[run.count / 2]) }
                    run.removeAll(keepingCapacity: true)
                }
            }
            if !run.isEmpty, run.count <= 6 { result.append(run[run.count / 2]) }
            return result
        }

        private func hasEdge(at coordinate: CGFloat, along marks: [CGFloat], vertical: Bool) -> Bool {
            let distance = max(1, step * 1.3)
            var count = 0
            for mark in marks {
                func colour(_ offset: CGFloat) -> LiveScreenPixels.Colour? {
                    pixels.colour(at: vertical ? CGPoint(x: coordinate + offset, y: mark)
                                    : CGPoint(x: mark, y: coordinate + offset))
                }
                guard let a = colour(-distance), let b = colour(0), let c = colour(distance),
                      max(a.distance(to: b), a.distance(to: c), b.distance(to: c)) >= 0.057 else { continue }
                count += 1
            }
            return count >= 3
        }
    }
}
