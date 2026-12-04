// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

/// Pairs a column of bitmap brackets with the text on their rows. OCR may read a
/// bracket as a letter. The strokes and the presence of a mark come from pixels.
nonisolated enum LiveScreenTextToggles {
    struct Choice {
        var label: String
        let brackets: CGRect
        let bounds: CGRect
        let checked: Bool
        let used: Set<Int>
    }

    private struct Seed {
        let x: CGFloat
        let height: CGFloat
    }

    private struct Upright {
        var first: Int
        var last: Int
        let top: Int
        let bottom: Int
    }

    static func choices(lines: [LiveScreenDetection.TextLine], labels: [LiveScreenDetection.TextLine],
                        pixels: LiveScreenPixels, frame: CGRect) -> [Choice] {
        let source = Array((labels.isEmpty ? lines : labels).prefix(200))
        // The same bitmap glyph can occupy fewer screen points on a denser capture.
        let pointPerSample = min(1, pixels.sampleSpacing)
        let seeds: [Seed] = source.compactMap { line in
            guard (6 * pointPerSample...50).contains(line.rect.height), bracketPrefix(in: line.text) != nil else { return nil }
            return Seed(x: line.rect.minX, height: line.rect.height)
        }
        guard seeds.count >= 3, let best = seeds.max(by: { a, b in
            seeds.filter { compatible(a, $0) }.count < seeds.filter { compatible(b, $0) }.count
        }) else { return [] }
        let sameColumn = seeds.filter { compatible(best, $0) }
        guard sameColumn.count >= 3 else { return [] }
        let column = sameColumn.map(\.x).sorted()[sameColumn.count / 2]
        let height = sameColumn.map(\.height).sorted()[sameColumn.count / 2]
        let possible = source.filter { line in
            line.rect.minX >= column - height * 0.5 && line.rect.minX <= column + height * 5
                && (height * 0.6...height * 1.65).contains(line.rect.height)
        }.sorted { $0.rect.midY < $1.rect.midY }

        var found: [Choice] = []
        for line in possible.prefix(80) {
            guard !Task.isCancelled else { return [] }
            let y = line.rect.midY
            guard !found.contains(where: { abs($0.brackets.midY - y) < height * 0.55 }),
                  let (brackets, checked) = mark(at: CGPoint(x: column, y: y), height: height, in: pixels),
                  let caption = caption(beside: brackets, lines: source, height: height) else { continue }
            let bounds = brackets.union(caption.rect)
            let used = Set(lines.indices.filter { index in
                let intersection = bounds.insetBy(dx: -1, dy: -1).intersection(lines[index].rect)
                return !intersection.isNull && intersection.width * intersection.height
                    >= lines[index].rect.width * lines[index].rect.height * 0.55
            })
            found.append(Choice(label: caption.text, brackets: brackets, bounds: bounds, checked: checked, used: used))
            if found.count >= 36 { break }
        }
        guard found.count >= 3 else { return [] }
        var sorted = found.sorted { $0.brackets.midY < $1.brackets.midY }
        // Terminal checkbox rows are on one regular grid. Allow intervening headings
        // and blank lines between rows to preserve groups on the same panel.
        let gaps = zip(sorted, sorted.dropFirst()).map { $1.brackets.midY - $0.brackets.midY }
        guard let pitch = gaps.min(), (height * 0.72...height * 3).contains(pitch),
              gaps.allSatisfy({ gap in
                  let cells = (gap / pitch).rounded()
                  return cells <= 5 && abs(gap - cells * pitch) <= height * 0.43
              }) else { return [] }
        if !labels.isEmpty {
            rereadCaptions(in: &sorted, pixels: pixels, frame: frame, height: height)
        }
        return sorted
    }

    /// Bitmap dialogs often paint accelerator letters in an opposite brightness.
    /// Re-read the established rows together with both ink colours made legible.
    private static func rereadCaptions(in choices: inout [Choice], pixels: LiveScreenPixels, frame: CGRect, height: CGFloat) {
        guard let first = choices.first, let last = choices.last,
              let bracketEdge = choices.map({ $0.brackets.maxX }).max(),
              let captionEdge = choices.map({ $0.bounds.maxX }).max(), !Task.isCancelled else { return }
        let left = bracketEdge + height * 0.30
        let right = min(frame.maxX, captionEdge + height * 1.45)
        let top = max(frame.minY, first.brackets.minY - height * 0.25)
        let bottom = min(frame.maxY, last.brackets.maxY + height * 0.30)
        guard right - left >= height, bottom > top else { return }
        let scale = min(2.8 / min(1, pixels.sampleSpacing), max(0.65, 23 / height))
        let width = Int((right - left) * scale), rows = Int((bottom - top) * scale)
        guard width >= 18, rows >= 22, width * rows <= 465_000 else { return }
        var bytes = [UInt8](repeating: 255, count: width * rows)
        for choice in choices {
            guard !Task.isCancelled else { return }
            let mark = choice.brackets
            guard let shade = pixels.colour(at: CGPoint(x: mark.minX - height * 0.20, y: mark.midY)) else { continue }
            let start = max(0, Int((mark.minY - height * 0.14 - top) * scale))
            let end = min(rows, Int(ceil((mark.maxY + height * 0.36 - top) * scale)))
            guard start < end else { continue }
            for y in start..<end {
                for x in 0..<width {
                    let point = CGPoint(x: left + (CGFloat(x) + 0.5) / scale, y: top + (CGFloat(y) + 0.5) / scale)
                    if let color = pixels.colour(at: point), color.distance(to: shade) >= 0.275 {
                        bytes[y * width + x] = 0
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: width, height: rows, bitsPerComponent: 8, bitsPerPixel: 8,
                                  bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) else { return }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.automaticallyDetectsLanguage = true
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil, !Task.isCancelled else { return }
        for line in request.results ?? [] {
            guard let candidate = line.topCandidates(1).first, candidate.confidence >= 0.35 else { continue }
            let label = joinedCaption(candidate, pixelsPerPoint: CGFloat(width) / scale, height: height)
            let center = top + (1 - line.boundingBox.midY) * CGFloat(rows) / scale
            guard label.count <= 100, label.filter(\.isLetter).count >= 2,
                  line.boundingBox.minX * CGFloat(width) / scale <= height * 2.15,
                  let index = choices.indices.first(where: { abs(choices[$0].brackets.midY - center) <= height * 0.55 }),
                  label.count * 3 >= choices[index].label.count * 2 else { continue }
            choices[index].label = label
        }
    }

    private static func joinedCaption(_ candidate: VNRecognizedText, pixelsPerPoint: CGFloat, height: CGFloat) -> String {
        let text = candidate.string
        let words = text.split(whereSeparator: \.isWhitespace)
        var joined = ""
        var right: CGFloat?
        for word in words {
            guard let region = try? candidate.boundingBox(for: word.startIndex..<word.endIndex) else {
                return LiveScreenDetection.readable(text)
            }
            let box = region.boundingBox
            // A phantom space between two bitmap glyphs has a smaller physical gap
            // than the empty cell the terminal paints between words.
            if let right, (box.minX - right) * pixelsPerPoint >= height * 0.54 { joined += " " }
            joined += word
            right = box.maxX
        }
        return LiveScreenDetection.readable(joined)
    }

    private static func compatible(_ reference: Seed, _ sample: Seed) -> Bool {
        abs(reference.x - sample.x) <= reference.height * 0.45
            && (reference.height * 0.62...reference.height * 1.6).contains(sample.height)
    }

    private static func bracketPrefix(in text: String) -> String.Index? {
        let opening: Set<Character> = ["[", "I", "l", "|", "1"]
        let closing: Set<Character> = ["]", "I", "l", "|", "1"]
        let middle: Set<Character> = ["x", "X", "*", "+", "✓", "✔", "-"]
        guard let first = text.first, opening.contains(first) else { return nil }
        var index = text.index(after: text.startIndex)
        while index < text.endIndex && text[index].isWhitespace { index = text.index(after: index) }
        if index < text.endIndex, middle.contains(text[index]) {
            index = text.index(after: index)
            while index < text.endIndex && text[index].isWhitespace { index = text.index(after: index) }
        }
        guard index < text.endIndex, closing.contains(text[index]) else { return nil }
        let end = text.index(after: index)
        guard end == text.endIndex || text[end].isWhitespace || text[index] == "]" else { return nil }
        return end
    }

    private static func caption(beside mark: CGRect, lines: [LiveScreenDetection.TextLine],
                                height: CGFloat) -> LiveScreenDetection.TextLine? {
        let candidates = lines.filter {
            abs($0.rect.midY - mark.midY) <= height * 0.46 && $0.rect.maxX > mark.maxX + height * 0.42
                && $0.rect.minX >= mark.minX - height * 0.38 && $0.rect.minX <= mark.minX + 29 * height
        }.sorted { $0.rect.minX < $1.rect.minX }
        var text: [String] = []
        var bounds = CGRect.null
        var right = mark.maxX
        for line in candidates {
            guard line.rect.minX - right <= (text.isEmpty ? 3.0 : 2.25) * height else { break }
            let rest: String
            if line.rect.minX < mark.maxX {
                guard let prefix = bracketPrefix(in: line.text) else { continue }
                rest = String(line.text[prefix...])
            } else { rest = line.text }
            let word = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty else { continue }
            text.append(word)
            bounds = bounds.union(line.rect)
            right = max(right, line.rect.maxX)
        }
        let caption = text.joined(separator: " ")
        guard caption.count <= 100, caption.filter(\.isLetter).count >= 2 else { return nil }
        return .init(caption, bounds)
    }

    private static func mark(at center: CGPoint, height: CGFloat, in pixels: LiveScreenPixels) -> (CGRect, Bool)? {
        let step = max(pixels.sampleSpacing, height / 25)
        let width = Int(height * 3.25 / step)
        let count = Int(height * 1.52 / step)
        guard width >= 12, count >= 10 else { return nil }
        let left = center.x - height * 0.40
        let top = center.y - height * 0.76
        let side = [-0.36, 0, 0.36].compactMap {
            pixels.colour(at: CGPoint(x: left, y: center.y + height * $0))
        }
        guard let background = side.first, side.count == 3,
              side.allSatisfy({ $0.distance(to: background) < 0.14 }) else { return nil }
        let ink = (0..<count).flatMap { y in
            (0..<width).map { x in
                pixels.colour(at: CGPoint(x: left + CGFloat(x) * step, y: top + CGFloat(y) * step))
                    .map { $0.distance(to: background) >= 0.40 } == true
            }
        }
        func filled(_ x: Int, _ y: Int) -> Bool { ink[y * width + x] }
        let minimum = Int(height * 0.56 / step)
        let maximum = Int(height * 1.18 / step)
        var uprights: [Upright] = []
        for x in 0..<width {
            var start = 0
            for y in 0...count where y == count || !filled(x, y) {
                defer { start = y + 1 }
                guard (minimum...maximum).contains(y - start), start > 0, y < count else { continue }
                if let last = uprights.indices.last, uprights[last].last == x - 1,
                   abs(uprights[last].top - start) <= 1, abs(uprights[last].bottom - (y - 1)) <= 1 {
                    uprights[last].last = x
                } else {
                    uprights.append(Upright(first: x, last: x, top: start, bottom: y - 1))
                }
            }
        }
        func brackets(_ first: Upright, _ last: Upright) -> Bool {
            guard abs(first.top - last.top) <= 2, abs(first.bottom - last.bottom) <= 2,
                  CGFloat(first.last - first.first + 1) * step <= height * 0.30,
                  CGFloat(last.last - last.first + 1) * step <= height * 0.30 else { return false }
            let le = first.last + 1, re = last.first - 1
            let mid = (first.top + first.bottom) / 2
            let gap = CGFloat(last.first - first.first) * step
            guard (height * 0.95...height * 2.45).contains(gap), le < re,
                  CGFloat(first.first) * step <= height * 0.72 else { return false }
            return filled(le, first.top) && filled(le, first.bottom)
                && filled(re, last.top) && filled(re, last.bottom)
                && !filled(le, mid) && !filled(re, mid)
        }
        var pairs: [(Upright, Upright)] = []
        for (index, first) in uprights.enumerated() {
            for last in uprights.dropFirst(index + 1) where brackets(first, last) {
                pairs.append((first, last))
            }
        }
        guard pairs.count == 1, let (a, b) = pairs.first else { return nil }
        let fromY = max(a.top, b.top), toY = min(a.bottom, b.bottom)
        let inset = max(2, Int(height * 0.20 / step))
        let fromX = a.last + inset, toX = b.first - inset
        guard fromX <= toX, fromY < toY else { return nil }
        let mid = (fromY + toY) / 2
        let widths = (fromY...toY).map { y in (fromX...toX).filter { x in filled(x, y) }.count }
        let marked = widths.reduce(0, +)
        let area = widths.count * (toX - fromX + 1)
        let checked: Bool
        if marked * 24 <= area { checked = false }
        else {
            // A dash or stray rule is ambiguous. A supported mark has ink in
            // several rows across the upper and lower halves of the empty box.
            let upper = widths.prefix(mid - fromY).filter { $0 > 0 }.count
            let lower = widths.suffix(toY - mid).filter { $0 > 0 }.count
            guard marked * 15 >= area, marked * 5 <= area * 3, upper >= 2, lower >= 2 else { return nil }
            checked = true
        }
        return (CGRect(x: left + CGFloat(a.first) * step - step / 2,
                       y: top + CGFloat(min(a.top, b.top)) * step - step / 2,
                       width: CGFloat(b.last - a.first + 1) * step,
                       height: CGFloat(max(a.bottom, b.bottom) - min(a.top, b.top) + 1) * step), checked)
    }
}
