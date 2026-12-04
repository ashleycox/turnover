// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Measures repeated captioned rows independently of the kind of control each row contains.
nonisolated struct LiveScreenFormCells {
    let pixels: LiveScreenPixels
    let frame: CGRect
    var step: CGFloat { max(0.72, pixels.sampleSpacing) }

    func colour(_ x: CGFloat, _ y: CGFloat) -> LiveScreenPixels.Colour? {
        pixels.colour(at: CGPoint(x: x, y: y))
    }

    struct Seed {
        let box: CGRect
        let caption: Int
    }

    func columns(in lines: [LiveScreenDetection.TextLine], excluding used: Set<Int>, wide: Bool = false) -> [[Seed]] {
        var columns: [[Seed]] = []
        for index in lines.indices.prefix(240) where !used.contains(index) {
            guard !Task.isCancelled else { return [] }
            let line = lines[index]
            let h = line.rect.height
            guard (5...24).contains(h), line.rect.width <= 205,
                  line.text.filter(\.isLetter).count >= 2, line.text.count <= 52 else { continue }
            if wide {
                // Caption alignment is a cheap prerequisite for searching farther across a window.
                guard lines.indices.prefix(240).contains(where: { other in
                    let peer = lines[other].rect
                    return (h * 1.6...h * 36).contains(abs(peer.midY - line.rect.midY))
                        && abs(peer.minX - line.rect.minX) <= h * 0.60
                        && (h * 0.65...h * 1.55).contains(peer.height)
                }) else { continue }
            }
            guard let box = cell(after: line.rect, wide: wide) else { continue }
            if let column = columns.firstIndex(where: { sameColumn($0[0].box, box) }) {
                if !columns[column].contains(where: { $0.box.intersects(box) }) {
                    columns[column].append(.init(box: box, caption: index))
                }
            } else {
                columns.append([.init(box: box, caption: index)])
            }
        }
        return columns.filter { $0.count >= 2 }
    }

    func sameColumn(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 3 && abs(a.maxX - b.maxX) <= 3 && abs(a.height - b.height) <= 5
    }

    func hasOutline(_ box: CGRect) -> Bool {
        let distance = max(2.5, step * 3)
        let offsets = [-step, 0, step]
        func edge(at coordinate: CGFloat, along marks: [CGFloat], vertical: Bool) -> Bool {
            marks.filter { mark in
                func colour(_ offset: CGFloat) -> LiveScreenPixels.Colour? {
                    pixels.colour(at: vertical ? CGPoint(x: coordinate + offset, y: mark)
                                                 : CGPoint(x: mark, y: coordinate + offset))
                }
                guard let a = colour(-distance), let b = colour(distance), a.chroma <= 0.16,
                      a.distance(to: b) <= 0.05 else { return false }
                return offsets.compactMap(colour).contains { $0.distance(to: a) >= 0.08 }
            }.count >= 3
        }
        let xs = [0.22, 0.38, 0.55, 0.72].map { box.minX + box.width * $0 }
        let ys = [0.22, 0.36, 0.64, 0.78].map { box.minY + box.height * $0 }
        return edge(at: box.minX, along: ys, vertical: true) && edge(at: box.maxX, along: ys, vertical: true) &&
            edge(at: box.minY, along: xs, vertical: false) && edge(at: box.maxY, along: xs, vertical: false)
    }

    func cell(after label: CGRect, wide: Bool = false, accepting: (CGRect) -> Bool = { _ in true }) -> CGRect? {
        let h = label.height
        let start = label.maxX + max(4, h * 0.35)
        let ordinaryWidth = min(270, h * 20)
        let reach = wide ? min(680, h * 65) : min(300, h * 20)
        let end = min(label.maxX + reach, frame.maxX - 3)
        let y = label.midY
        let marks = [y - h * 0.36, y, y + h * 0.36]
        let rails = edges(from: start, to: end, along: marks, vertical: true)
        for (index, left) in rails.prefix(8).enumerated() {
            for right in rails.dropFirst(index + 1) {
                let width = right - left
                let measuredWidth = wide ? width > ordinaryWidth && width <= reach
                    : (max(40, h * 3)...ordinaryWidth).contains(width)
                guard measuredWidth else { continue }
                if let cell = cell(between: left, and: right, around: y), cell.height >= h * 1.05, accepting(cell) { return cell }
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
        // Strokes in the value can satisfy the middle samples. A side must also reach the ends.
        let ends = [0.17, 0.24, 0.76, 0.83].map { top + box.height * $0 }
        guard hasEdge(at: left, along: ends, vertical: true), hasEdge(at: right, along: ends, vertical: true) else { return nil }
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
