// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

nonisolated enum LiveScreenChoiceGlyphs {
    struct Glyph {
        let rect: CGRect
        let round: Bool
        let isChecked: Bool?
    }

    static func matchesFormSquare(_ first: CGRect, _ second: CGRect, in pixels: LiveScreenPixels) -> Bool {
        let height = min(first.height, second.height)
        guard abs(first.height - second.height) <= height * 0.20,
              abs(first.midX - second.midX) <= height * 1.70,
              (height * 1.20...height * 16).contains(abs(first.midY - second.midY)) else { return false }
        let backing = [first, second].compactMap { rect in
            pixels.colour(at: CGPoint(x: rect.midX, y: rect.minY - height * 0.28))
        }
        return backing.count == 2 && backing[0].chroma <= 0.14 && backing[0].distance(to: backing[1]) <= 0.045
    }

    /// Vision can include a small radio outline as a leading letter in the label.
    static func atLeadingToken(of label: String, rect: CGRect, in pixels: LiveScreenPixels) -> (glyph: Glyph, label: String, rect: CGRect)? {
        let pieces = label.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard pieces.count == 2, ["O", "o", "0", "○", "◯", "●", "◉"].contains(pieces[0]),
              pieces[1].first?.isLetter == true else { return nil }
        let advance = rect.height * 1.55
        guard rect.width - advance >= rect.height else { return nil }
        let proposed = CGRect(x: rect.minX + advance, y: rect.minY, width: rect.width - advance, height: rect.height)
        guard let glyph = beside(proposed, in: pixels), glyph.round,
              abs(glyph.rect.minX - rect.minX) <= glyph.rect.width * 0.28 else { return nil }
        let captionLeft = glyph.rect.maxX + 1
        let caption = CGRect(x: captionLeft, y: rect.minY, width: rect.maxX - captionLeft, height: rect.height)
        return (glyph, String(pieces[1]), caption)
    }

    /// A quiet square can be transcribed as one or two short tokens. Drop only
    /// the words whose measured bounds coincide with the closed checkbox.
    static func atLeadingSquare(of line: LiveScreenDetection.TextLine, in pixels: LiveScreenPixels)
        -> (glyph: Glyph, label: String, rect: CGRect)? {
        let words = line.text.split(whereSeparator: \.isWhitespace)
        guard line.initialWords.count >= 2, line.initialWords.count <= words.count else { return nil }
        for index in 1..<line.initialWords.count {
            let first = line.initialWords.prefix(index).reduce(CGRect.null) { $0.union($1) }
            let next = line.initialWords[index]
            let height = line.rect.height
            let gap = next.minX - first.maxX
            guard words.prefix(index).joined().count <= 4, words[index].first?.isLetter == true,
                  (height * 0.63...height * 1.70).contains(first.width),
                  (height * 0.16...height * 0.75).contains(gap) else { continue }
            let caption = CGRect(x: next.minX, y: line.rect.minY, width: line.rect.maxX - next.minX, height: height)
            guard let glyph = beside(caption, in: pixels), !glyph.round,
                  abs(glyph.rect.minX - first.minX) <= height * 0.24,
                  abs(glyph.rect.maxX - first.maxX) <= height * 0.24,
                  abs(glyph.rect.midY - first.midY) <= height * 0.23 else { continue }
            return (glyph, String(line.text[words[index].startIndex...]), caption)
        }
        return nil
    }

    static func rereadSquare(_ glyph: Glyph, beside caption: CGRect, image: CGImage, frame: CGRect) -> Glyph? {
        guard !Task.isCancelled,
              let transform = LiveScreenPixelTransform(pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                       points: frame) else { return nil }
        let h = caption.height
        let search = CGRect(x: caption.minX - min(48, h * 4.5), y: caption.midY - h * 1.6,
                            width: min(48, h * 4.5) + h, height: h * 3.2)
        guard let area = transform.pixelCrop(forScreenRect: search), let image = image.cropping(to: area),
              let pixels = LiveScreenPixels(image: image, frame: transform.screenRect(forPixels: area)),
              let native = beside(caption, in: pixels), !native.round, native.isChecked != nil,
              abs(native.rect.midX - glyph.rect.midX) <= h * 0.14,
              abs(native.rect.midY - glyph.rect.midY) <= h * 0.14 else { return nil }
        return native
    }

    /// Recover one adjacent label only when its pixels show the complementary radio state.
    static func rereadSibling(of glyph: Glyph, in pixels: LiveScreenPixels, image: CGImage,
                              frame: CGRect, excluding known: [CGRect],
                              attempts: inout Int) -> (glyph: Glyph, label: String, rect: CGRect)? {
        guard let selected = glyph.isChecked, glyph.round,
              let transform = LiveScreenPixelTransform(pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                       points: frame) else { return nil }
        let h = glyph.rect.height
        let x = glyph.rect.maxX + max(h * 0.36, 3 * pixels.sampleSpacing)
        guard let neighbour = [1.55, 2.20, 2.85, 3.50].lazy.compactMap({ offset in
            [-1.0, 1.0].compactMap { direction -> Glyph? in
                let row = CGRect(x: x, y: glyph.rect.midY + direction * offset * h - h / 2, width: h * 10, height: h)
                guard let other = beside(row, in: pixels), other.round, other.isChecked == !selected,
                      abs(other.rect.midX - glyph.rect.midX) <= h * 0.20,
                      abs(other.rect.height - h) <= h * 0.20 else { return nil }
                return other
            }.first
        }).first, !known.contains(where: { $0.intersects(neighbour.rect) }) else { return nil }
        let left = neighbour.rect.maxX + h * 0.15
        let rect = CGRect(x: left, y: neighbour.rect.midY - h * 0.70,
                          width: min(h * 11, frame.maxX - left), height: h * 1.40)
        guard !Task.isCancelled, let cropRect = transform.pixelCrop(forScreenRect: rect),
              let crop = image.cropping(to: cropRect), crop.width >= 7, crop.height >= 6 else { return nil }
        let scale = max(1, min(3, 56 / CGFloat(crop.height)))
        let w = Int(CGFloat(crop.width) * scale), height = Int(CGFloat(crop.height) * scale)
        guard let canvas = CGContext(data: nil, width: w, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        canvas.interpolationQuality = .none
        canvas.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: height))
        guard let magnified = canvas.makeImage() else { return nil }
        attempts += 1
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.automaticallyDetectsLanguage = true
        guard (try? VNImageRequestHandler(cgImage: magnified).perform([request])) != nil,
              let results = request.results, results.count == 1, let result = results.first,
              result.boundingBox.minX * rect.width <= h, let label = result.topCandidates(1).first,
              label.confidence >= 0.4, label.string.first?.isLetter == true, label.string.count >= 2 else { return nil }
        let bounds = result.boundingBox
        return (neighbour, label.string, CGRect(x: rect.minX + bounds.minX * rect.width,
                                                y: rect.minY + (1 - bounds.maxY) * rect.height,
                                                width: bounds.width * rect.width, height: bounds.height * rect.height))
    }

    /// A small, closed inset immediately before a label can survive even when nearby icons or the
    /// selection highlight hide the full contour. The caller corroborates unmarked choices.
    static func beside(_ label: CGRect, in pixels: LiveScreenPixels) -> Glyph? {
        guard (5...28).contains(label.height), label.width >= label.height else { return nil }
        let step = max(pixels.sampleSpacing, label.height / 21)
        let maxGap = min(48, label.height * 4.5)
        let halfHeight = min(24, label.height * 1.22 + step)
        let origin = CGPoint(x: label.minX - maxGap, y: label.midY - halfHeight)
        let columns = Int(maxGap / step), rows = Int(2 * halfHeight / step)
        guard columns >= 9, rows >= 9 else { return nil }
        let colours = (0..<rows).flatMap { y in
            (0..<columns).map { x in
                pixels.colour(at: CGPoint(x: origin.x + CGFloat(x) * step, y: origin.y + CGFloat(y) * step))
            }
        }
        let grid = Grid(colours: colours, columns: columns, rows: rows)
        var visited = [Bool](repeating: false, count: colours.count)
        var choices: [Glyph] = []
        for index in colours.indices where !visited[index] {
            guard let colour = colours[index], colour.chroma < 0.10 else { continue }
            let dark = max(colour.r, colour.g, colour.b) <= 0.35
            guard dark || min(colour.r, colour.g, colour.b) >= 0.69 else { continue }
            let area = grid.component(at: index, colour: colour, visited: &visited)
            guard let shape = grid.shape(of: area, fill: colour), !dark || shape.round else { continue }
            let rect = CGRect(x: origin.x + (CGFloat(shape.left) - 1.5) * step,
                              y: origin.y + (CGFloat(shape.top) - 1.5) * step,
                              width: CGFloat(shape.width + 2) * step,
                              height: CGFloat(shape.height + 2) * step)
            let gap = label.minX - rect.maxX
            guard gap >= 0, gap <= label.height * (shape.round ? 2 : 3.4),
                  abs(label.midY - rect.midY) <= max(2 * step, label.height * 0.40),
                  (0.59...1.9).contains(rect.height / label.height) else { continue }

            let checked: Bool?
            if shape.round {
                checked = grid.dot(in: shape, fill: colour)
            } else if colour.r > 0.91 {
                checked = pixels.checked(in: rect, round: false)
            } else {
                // A gray interior also represents partial or unavailable selection in classic UIs.
                checked = nil
            }
            choices.append(Glyph(rect: rect, round: shape.round, isChecked: checked))
        }
        // Two closed surfaces on the same line could be a control and an adjacent icon.
        // Leave ambiguous geometry to the existing detector and its independent evidence.
        return choices.count == 1 ? choices.first : nil
    }

    private struct Shape {
        let left: Int
        let right: Int
        let top: Int
        let bottom: Int
        let round: Bool
        var width: Int { right - left + 1 }
        var height: Int { bottom - top + 1 }
    }

    private struct Grid {
        let colours: [LiveScreenPixels.Colour?]
        let columns: Int
        let rows: Int

        func component(at index: Int, colour: LiveScreenPixels.Colour, visited: inout [Bool]) -> [Int] {
            var area = [index]
            visited[index] = true
            var cursor = 0
            while cursor < area.count {
                let point = area[cursor]
                let x = point % columns, y = point / columns
                for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
                    let xx = x + dx, yy = y + dy
                    let next = yy * columns + xx
                    guard xx >= 0, xx < columns, yy >= 0, yy < rows, !visited[next],
                          let neighbour = colours[next], neighbour.distance(to: colour) <= 0.06 else { continue }
                    visited[next] = true
                    area.append(next)
                }
                cursor += 1
            }
            return area
        }

        func shape(of area: [Int], fill: LiveScreenPixels.Colour) -> Shape? {
            guard area.count >= 24 else { return nil }
            let xs = area.map { $0 % columns }, ys = area.map { $0 / columns }
            guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max(),
                  left >= 2, top >= 2, right <= columns - 3, bottom <= rows - 3 else { return nil }
            let width = right - left + 1, height = bottom - top + 1
            guard width >= 6, height >= 6, (0.76...1.32).contains(Double(width) / Double(height)),
                  Double(area.count) / Double(width * height) >= 0.36 else { return nil }
            let solid = Set(area)
            let inset = max(1, min(width, height) / 8)
            let corners = [(left + inset, top + inset), (right - inset, top + inset),
                           (left + inset, bottom - inset), (right - inset, bottom - inset)]
            let cornerCount = corners.filter { solid.contains($0.1 * columns + $0.0) }.count
            // The edges of a round inset are narrower on both axes, including on coarse rasters
            // whose four inset corners can be bright on both a square and a circle.
            let edges = [ys.filter { $0 == top }.count, ys.filter { $0 == bottom }.count,
                         xs.filter { $0 == left }.count, xs.filter { $0 == right }.count]
            let round = edges[0...1].allSatisfy { $0 * 4 <= width * 3 }
                && edges[2...3].allSatisfy { $0 * 4 <= height * 3 }
            guard round || (cornerCount >= 3 && area.count * 2 >= width * height) else { return nil }
            guard closedBorder(xs: xs, ys: ys, fill: fill, low: top, high: bottom, horizontal: true),
                  closedBorder(xs: ys, ys: xs, fill: fill, low: left, high: right, horizontal: false) else { return nil }
            return Shape(left: left, right: right, top: top, bottom: bottom, round: round)
        }

        private func closedBorder(xs: [Int], ys: [Int], fill: LiveScreenPixels.Colour,
                                  low: Int, high: Int, horizontal: Bool) -> Bool {
            func stroke(at x: Int, on y: Int, outward: Int) -> Bool {
                func contrast(at x: Int) -> Double? {
                    let index = horizontal ? y * columns + x : x * columns + y
                    guard let colour = colours[index], colour.chroma < 0.17 else { return nil }
                    return fill.g <= 0.35 ? colour.g - fill.g : fill.g - colour.g
                }
                guard let first = contrast(at: x) else { return false }
                if first >= 0.16 { return true }
                // The adjacent sample can land on a partially covered pixel along a rounded edge.
                return first >= 0.05 && contrast(at: x + outward).map { $0 >= 0.16 } == true
            }
            var startCount = 0, endCount = 0
            let offsets = [1, 2, 3].map { low + (high - low) * $0 / 4 }
            for y in offsets {
                let line = xs.indices.compactMap { ys[$0] == y ? xs[$0] : nil }
                guard let start = line.min(), let end = line.max() else { continue }
                if stroke(at: start - 1, on: y, outward: -1) { startCount += 1 }
                if stroke(at: end + 1, on: y, outward: 1) { endCount += 1 }
            }
            return startCount >= 2 && endCount >= 2
        }

        func dot(in shape: Shape, fill: LiveScreenPixels.Colour) -> Bool? {
            let x = (shape.left + shape.right) / 2, y = (shape.top + shape.bottom) / 2
            let sample = (-1...1).flatMap { dy in
                (-1...1).compactMap { dx in colours[(y + dy) * columns + x + dx] }
            }
            guard sample.count == 9 else { return nil }
            if sample.allSatisfy({ $0.distance(to: fill) <= 0.10 }) {
                return fill.r > 0.91 || fill.r <= 0.35 ? false : nil
            }
            // A centered mark can use the system accent. Require coherent color against the
            // enclosed surface instead of assuming a black dot.
            return sample.allSatisfy { $0.distance(to: fill) >= 0.40 && $0.distance(to: sample[4]) <= 0.15 } ? true : nil
        }
    }
}
