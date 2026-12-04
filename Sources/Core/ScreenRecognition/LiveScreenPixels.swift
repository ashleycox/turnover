// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

nonisolated struct LiveScreenPixels {
    struct Colour {
        let r: Double
        let g: Double
        let b: Double
        var chroma: Double { max(r, g, b) - min(r, g, b) }

        func distance(to other: Colour) -> Double {
            max(abs(r - other.r), abs(g - other.g), abs(b - other.b))
        }
    }

    private let bytes: [UInt8]
    private let width: Int
    private let height: Int
    private let frame: CGRect

    var sampleSpacing: CGFloat {
        max(frame.width / CGFloat(width), frame.height / CGFloat(height))
    }

    init?(image: CGImage, frame: CGRect) {
        guard frame.width > 0, frame.height > 0, image.width > 0, image.height > 0 else { return nil }
        let scale = min(1, 1800 / CGFloat(max(image.width, image.height)))
        let width = max(1, Int(CGFloat(image.width) * scale))
        let height = max(1, Int(CGFloat(image.height) * scale))
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = buffer.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.frame = frame
        self.width = width
        self.height = height
        bytes = buffer
    }

    private func offset(at point: CGPoint) -> Int? {
        guard frame.contains(point) else { return nil }
        let x = min(width - 1, Int((point.x - frame.minX) / frame.width * CGFloat(width)))
        let y = min(height - 1, Int((point.y - frame.minY) / frame.height * CGFloat(height)))
        return (y * width + x) * 4
    }

    func alpha(at point: CGPoint) -> UInt8? {
        offset(at: point).map { bytes[$0 + 3] }
    }

    func colour(at point: CGPoint) -> Colour? {
        guard let i = offset(at: point), bytes[i + 3] >= 230 else { return nil }
        return Colour(r: Double(bytes[i]) / 255, g: Double(bytes[i + 1]) / 255, b: Double(bytes[i + 2]) / 255)
    }

    private func colour(in rect: CGRect, x: CGFloat, y: CGFloat) -> Colour? {
        colour(at: CGPoint(x: rect.minX + rect.width * x, y: rect.minY + rect.height * y))
    }

    private func transition(from point: CGPoint, dx: CGFloat, dy: CGFloat, limit: Int) -> CGPoint? {
        guard let original = colour(at: point) else { return nil }
        for offset in 1...limit {
            let next = CGPoint(x: point.x + CGFloat(offset) * dx, y: point.y + CGFloat(offset) * dy)
            guard let sample = colour(at: next) else { return nil }
            if original.distance(to: sample) >= 0.055 { return next }
        }
        return nil
    }

    /// Scan near the label at its displayed scale. Vision can miss the outer silhouette while finding
    /// only the centre of a radio button or the checkmark. The sampling never assumes Retina backing.
    func toggleBeside(_ text: CGRect) -> (rect: CGRect, round: Bool, isChecked: Bool)? {
        guard (5...28).contains(text.height), text.width >= text.height else { return nil }
        let unit = text.height / 11
        let pixel = sampleSpacing
        let step = max(unit, pixel)
        guard var shape = toggleSilhouette(near: text, unit: unit, step: step) else { return nil }
        let finer = max(unit * 0.65, pixel)
        if shape.fill > 0.81, shape.fill < 0.83, finer < step {
            // Downsampling makes a quiet, round edge appear square if its corners fall between samples.
            // Read only this ambiguous patch again at finer spacing, up to its captured resolution.
            guard let detailed = toggleSilhouette(near: text, unit: unit, step: finer) else { return nil }
            shape = detailed
        }
        let round = (0.68...0.81).contains(shape.fill)
        guard round || shape.fill >= 0.83, let isChecked = checked(in: shape.rect, round: round) else { return nil }
        return (shape.rect, round, isChecked)
    }

    private func toggleSilhouette(near text: CGRect, unit: CGFloat, step: CGFloat) -> (rect: CGRect, fill: CGFloat)? {
        let right = text.minX - 2 * unit
        let region = CGRect(x: right - 43 * unit, y: text.midY - 15.5 * unit,
                            width: 43 * unit, height: 31 * unit).intersection(frame)
        guard region.width >= 11 * unit, region.height >= 15 * unit else { return nil }
        let backgroundSamples = [
            CGPoint(x: region.maxX - step, y: region.minY + step),
            CGPoint(x: region.maxX - step, y: region.maxY - step),
            CGPoint(x: region.minX + step, y: region.midY),
            CGPoint(x: region.maxX - step, y: region.midY)
        ].compactMap { colour(at: $0) }
        guard let background = backgroundSamples.first, backgroundSamples.count == 4,
              backgroundSamples.allSatisfy({ $0.distance(to: background) <= 0.035 }) else { return nil }
        let xs = Array(stride(from: region.minX + step / 2, to: region.maxX, by: step))
        let ys = Array(stride(from: region.minY + step / 2, to: region.maxY, by: step))
        func contrast(_ x: CGFloat, _ y: CGFloat) -> Bool {
            colour(at: CGPoint(x: x, y: y)).map { $0.distance(to: background) >= 0.06 } == true
        }
        guard xs.lazy.filter({ contrast($0, region.midY) }).prefix(2).count == 2 else { return nil }
        let marksByColumn = xs.map { x in ys.filter { contrast(x, $0) } }
        let occupied = marksByColumn.indices.filter { marksByColumn[$0].count >= 2 }
        guard let first = occupied.first, let last = occupied.last,
              first > 0, last < xs.count - 1, occupied.count == last - first + 1,
              (8 * unit...26 * unit).contains(CGFloat(occupied.count) * step),
              let top = occupied.compactMap({ marksByColumn[$0].first }).min(),
              let bottom = occupied.compactMap({ marksByColumn[$0].last }).max(),
              top > ys[0], bottom < ys[ys.count - 1],
              (8 * unit...26 * unit).contains(bottom - top + step),
              abs(CGFloat(last - first) * step - (bottom - top)) <= 3 * unit else { return nil }
        let rect = CGRect(x: xs[first] - step / 2, y: top - step / 2, width: CGFloat(occupied.count) * step,
                          height: bottom - top + step)
        guard (1.5 * unit...23 * unit).contains(text.minX - rect.maxX),
              abs(rect.midY - text.midY) <= 4.5 * unit else { return nil }
        let midpoints = [(0.50, 0.08), (0.08, 0.50), (0.92, 0.50), (0.50, 0.92)]
        guard midpoints.allSatisfy({ x, y in
            contrast(rect.minX + rect.width * x, rect.minY + rect.height * y)
        }) else { return nil }
        // Closing each column removes the hollow centre from the measure. A circle covers about 79% of
        // its bounding square. Rounded boxes occupy more and the small band between them is ambiguous.
        let area = occupied.reduce(CGFloat.zero) { sum, column in
            guard let low = marksByColumn[column].first, let high = marksByColumn[column].last else { return sum }
            return sum + (high - low + step) * step
        }
        return (rect, area / (rect.width * rect.height))
    }

    /// Recover quiet button/field chrome by tracing its boundary around an OCR line. All four edges must
    /// be corroborated outside the glyph area. This also finds filled controls on a low-contrast dark window.
    func enclosure(around text: CGRect) -> CGRect? {
        guard (5...30).contains(text.height), text.width >= 6, text.width < 310 else { return nil }
        let left = CGPoint(x: text.minX - 2, y: text.midY), right = CGPoint(x: text.maxX + 2, y: text.midY)
        guard let x1 = transition(from: left, dx: -1, dy: 0, limit: 215)?.x,
              let x2 = transition(from: right, dx: 1, dy: 0, limit: 215)?.x,
              x2 - x1 <= 420 else { return nil }
        let interior = CGPoint(x: (x1 + left.x) / 2, y: text.midY)
        guard x2 - x1 >= 18, left.x - x1 >= 2,
              let y1 = transition(from: interior, dx: 0, dy: -1, limit: 30)?.y,
              let y2 = transition(from: interior, dx: 0, dy: 1, limit: 30)?.y,
              (16...44).contains(y2 - y1), y1 <= text.minY, y2 >= text.maxY else { return nil }
        let yOffset = (y2 - y1) * 0.20
        let xChecks = [-yOffset, yOffset].allSatisfy { offset in
            let l = transition(from: CGPoint(x: left.x, y: text.midY + offset), dx: -1, dy: 0, limit: 215)
            let r = transition(from: CGPoint(x: right.x, y: text.midY + offset), dx: 1, dy: 0, limit: 215)
            return l.map { abs($0.x - x1) <= 5 } == true && r.map { abs($0.x - x2) <= 5 } == true
        }
        guard xChecks else { return nil }
        let opposite = CGPoint(x: (x2 + right.x) / 2, y: text.midY)
        let top = transition(from: opposite, dx: 0, dy: -1, limit: 30)
        let bottom = transition(from: opposite, dx: 0, dy: 1, limit: 30)
        guard top.map({ abs($0.y - y1) <= 5 }) == true, bottom.map({ abs($0.y - y2) <= 5 }) == true else { return nil }
        return CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
    }

    func hasInsetGap(around glyph: CGRect, in rect: CGRect) -> Bool {
        let points = [CGPoint(x: (glyph.minX + rect.minX) / 2, y: glyph.midY),
                      CGPoint(x: (glyph.maxX + rect.maxX) / 2, y: glyph.midY),
                      CGPoint(x: glyph.midX, y: (glyph.minY + rect.minY) / 2),
                      CGPoint(x: glyph.midX, y: (glyph.maxY + rect.maxY) / 2)]
        let background = points.compactMap { colour(at: $0) }
        guard let first = background.first, background.filter({ $0.distance(to: first) < 0.12 }).count >= 3 else { return false }
        let samples = [-0.2, 0.0, 0.2].flatMap { x in
            [-0.2, 0.0, 0.2].compactMap { y in colour(in: glyph, x: 0.5 + x, y: 0.5 + y) }
        }
        return samples.contains { $0.distance(to: first) >= 0.22 }
    }

    /// An accent-coloured outline on all four edges can verify a visible text focus indicator. A plain
    /// outline leaves the focus unknown, as do custom fields that only display a blinking caret.
    func hasFieldFocusRing(in rect: CGRect) -> Bool {
        let positions: [CGFloat] = [0.2, 0.35, 0.5, 0.65, 0.8]
        let offsets: [CGFloat] = [-2, -1, 0, 1, 2, 3]
        func accent(around point: CGPoint, horizontal: Bool) -> Colour? {
            offsets.compactMap { offset in
                colour(at: CGPoint(x: point.x + (horizontal ? 0 : offset),
                                   y: point.y + (horizontal ? offset : 0)))
            }.max(by: { $0.chroma < $1.chroma }).flatMap { $0.chroma >= 0.34 ? $0 : nil }
        }
        let edges = [
            positions.compactMap { accent(around: CGPoint(x: rect.minX + rect.width * $0, y: rect.minY), horizontal: true) },
            positions.compactMap { accent(around: CGPoint(x: rect.minX + rect.width * $0, y: rect.maxY), horizontal: true) },
            positions.compactMap { accent(around: CGPoint(x: rect.minX, y: rect.minY + rect.height * $0), horizontal: false) },
            positions.compactMap { accent(around: CGPoint(x: rect.maxX, y: rect.minY + rect.height * $0), horizontal: false) }
        ]
        guard let sample = edges[0].first, edges.allSatisfy({ edge in
            edge.filter { $0.distance(to: sample) <= 0.26 }.count >= 4
        }) else { return false }
        return positions.compactMap { colour(in: rect, x: $0, y: 0.5) }
            .filter { $0.distance(to: sample) >= 0.3 }.count >= 4
    }

    /// Some popup arrows are under three points across and disappear from the contour pass.
    func popupMark(in rect: CGRect, after text: CGFloat) -> Bool {
        guard rect.height >= 16, rect.height <= 44 else { return false }
        let left = max(text + 3, rect.midX), right = rect.maxX - 4
        guard right - left >= 4 else { return false }
        let xs = Array(stride(from: left, through: right, by: 1))
        let offsets = (0..<13).map { CGFloat($0 - 6) }
        let rows = offsets.map { dy in
            xs.filter { x in
                guard let mark = colour(at: CGPoint(x: x, y: rect.midY + dy)),
                      let background = colour(at: CGPoint(x: x, y: rect.midY - 8)) else { return false }
                return mark.distance(to: background) >= 0.3
            }
        }.filter { !$0.isEmpty }
        guard rows.count >= 3, rows.count <= 10, let first = rows.first, let last = rows.last,
              let min = rows.compactMap(\.first).min(), let max = rows.compactMap(\.last).max(),
              (2...13).contains(max - min) else { return false }
        let earlier = rows.prefix(2).map(\.count).max() ?? 0
        let later = rows.suffix(2).map(\.count).max() ?? 0
        let midX = (min + max) / 2
        return (earlier >= later + 2 && last.contains { abs($0 - midX) <= 1.5 })
            || (later >= earlier + 2 && first.contains { abs($0 - midX) <= 1.5 })
    }

    /// Vision can join the track and handle into one contour. Look for a thin, continuous rail with a
    /// locally wider handle and find the real rail edges from the pixels, including the less contrasted side.
    func mergedSlider(in rect: CGRect) -> LiveScreenSlider? {
        guard (10...30).contains(rect.height), rect.width >= max(36, rect.height * 2.6), rect.width <= 360,
              let background = colour(at: CGPoint(x: rect.minX + 1, y: rect.minY - 2)),
              let opposite = colour(at: CGPoint(x: rect.maxX - 1, y: rect.maxY + 2)),
              background.distance(to: opposite) < 0.1 else { return nil }
        func marked(_ x: CGFloat, _ y: CGFloat, threshold: Double) -> Bool {
            colour(at: CGPoint(x: x, y: y)).map { $0.distance(to: background) >= threshold } == true
        }
        let knobPixels = stride(from: rect.minX, through: rect.maxX, by: 1).filter { x in
            marked(x, rect.minY + rect.height * 0.26, threshold: 0.18)
                && marked(x, rect.maxY - rect.height * 0.26, threshold: 0.18)
        }
        guard let first = knobPixels.first, let last = knobPixels.last,
              (4...32).contains(last - first), CGFloat(knobPixels.count) + 1 >= last - first else { return nil }
        guard let rail = track(from: rect.minX, to: rect.maxX, y: rect.midY, background: background) else { return nil }
        return LiveScreenSlider(start: rail.start, end: rail.end, thumb: CGPoint(x: (first + last) / 2, y: rect.midY))
    }

    /// A pale track can vanish from Vision while its knob remains. Both sides must extend well beyond that knob.
    func slider(aroundThumb rect: CGRect) -> LiveScreenSlider? {
        guard (8...30).contains(rect.width), (8...30).contains(rect.height),
              let background = colour(at: CGPoint(x: rect.midX, y: rect.minY - 2)),
              let below = colour(at: CGPoint(x: rect.midX, y: rect.maxY + 2)),
              let middle = colour(at: CGPoint(x: rect.midX, y: rect.midY)),
              below.distance(to: background) < 0.1, middle.distance(to: background) >= 0.18,
              let rail = track(from: rect.minX, to: rect.maxX, y: rect.midY, background: background),
              rail.start.x < rect.minX - 13, rail.end.x > rect.maxX + 13 else { return nil }
        return LiveScreenSlider(start: rail.start, end: rail.end, thumb: CGPoint(x: rect.midX, y: rect.midY))
    }

    func track(from start: CGFloat, to end: CGFloat, y: CGFloat, background: Colour,
               maximumWidth: CGFloat = 420) -> (start: CGPoint, end: CGPoint)? {
        func marked(_ x: CGFloat) -> Bool {
            colour(at: CGPoint(x: x, y: y)).map { $0.distance(to: background) >= 0.055 } == true
        }
        func edge(from x: CGFloat, direction: CGFloat) -> CGFloat {
            var last = x
            for step in 1...230 {
                let next = x + CGFloat(step) * direction
                if marked(next) { last = next }
                if abs(next - last) > 2 { break }
            }
            return last
        }
        let left = edge(from: start, direction: -1), right = edge(from: end, direction: 1)
        guard right - left >= 42, right - left <= maximumWidth else { return nil }
        let rail = Array(stride(from: left + 2, through: right - 2, by: 4))
        guard rail.filter(marked).count >= rail.count * 4 / 5 else { return nil }
        return (CGPoint(x: left, y: y), CGPoint(x: right, y: y))
    }

    /// Without a caption or visible value, a rail needs a continuous control surface.
    /// ReactOS 0.4.16’s live installer (4 Dec 2026) has textured wallpaper lines crossing its dialog.
    func hasSliderBacking(in bounds: CGRect) -> Bool {
        let horizontal = bounds.width >= bounds.height
        let distance = max(2, min(bounds.width, bounds.height) * 0.18)
        let positions: [CGFloat] = [0.04, 0.15, 0.30, 0.42, 0.58, 0.70, 0.85, 0.96]
        func samples(onFarSide far: Bool) -> [Colour]? {
            let cross = if horizontal { far ? bounds.maxY + distance : bounds.minY - distance }
                else { far ? bounds.maxX + distance : bounds.minX - distance }
            let samples = positions.compactMap { fraction in
                let point = horizontal ? CGPoint(x: bounds.minX + bounds.width * fraction, y: cross)
                    : CGPoint(x: cross, y: bounds.minY + bounds.height * fraction)
                return colour(at: point)
            }
            return samples.count == positions.count ? samples : nil
        }
        guard let near = samples(onFarSide: false), let far = samples(onFarSide: true), let backing = near.first else { return false }
        return [near, far].allSatisfy { side in
            side.last.map { $0.distance(to: backing) <= 0.13 } == true &&
                side.lazy.filter { $0.distance(to: backing) <= 0.13 }.prefix(6).count == 6
        }
    }

    /// A checkbox needs a visible tick or a blank interior. A radio button needs a contrasting dot or a blank interior.
    /// A filled but otherwise ambiguous shape is left as unknown.
    func checked(in rect: CGRect, round: Bool) -> Bool? {
        let corners = [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)].compactMap {
            colour(in: rect, x: $0.0, y: $0.1)
        }
        guard corners.count == 4 else { return nil }
        // One corner occasionally crosses the glyph or ring. Use the most common interior colour.
        guard let background = corners.max(by: { first, second in
            corners.filter { $0.distance(to: first) < 0.14 }.count < corners.filter { $0.distance(to: second) < 0.14 }.count
        }), corners.filter({ $0.distance(to: background) < 0.14 }).count >= 3 else { return nil }
        let samples = (0...8).flatMap { y in
            (0...8).map { x -> Colour? in
                let x = 0.18 + 0.08 * CGFloat(x), y = 0.18 + 0.08 * CGFloat(y)
                if round, hypot(x - 0.5, y - 0.5) > 0.36 { return nil }
                return colour(in: rect, x: x, y: y)
            }
        }
        let mark = samples.map { $0.map { $0.distance(to: background) >= 0.33 } ?? false }
        let count = mark.filter { $0 }.count
        if count <= 2 { return background.chroma < 0.2 ? false : nil }
        if round {
            let middle = [30, 31, 32, 39, 40, 41, 48, 49, 50]
            guard middle.filter({ mark[$0] }).count >= 5, count <= 38 else { return nil }
            return true
        }
        // The tick has a short line down and right, then a longer line up and right.
        let left = [19, 20, 28, 29, 37, 38, 46, 47]
        let bottom = [48, 49, 50, 57, 58, 59, 66, 67, 68]
        let right = [14, 15, 16, 23, 24, 25, 32, 33, 34]
        if (5...35).contains(count), [left, bottom, right].allSatisfy({ $0.contains { mark[$0] } }) { return true }
        return nil
    }

    /// Repeated thin rules are evidence of row chrome, even if the list has no visible selection.
    func hasRowDivider(in rect: CGRect, between top: CGFloat, and bottom: CGFloat) -> Bool {
        guard bottom - top >= 5 else { return false }
        let positions: [CGFloat] = [0.08, 0.25, 0.42, 0.58, 0.75, 0.92]
        return stride(from: top + 2, through: bottom - 2, by: 1).contains { y in
            let at = (y - rect.minY) / rect.height
            let edge = 2 / rect.height
            let marks = positions.compactMap { x -> Colour? in
                guard let rule = colour(in: rect, x: x, y: at),
                      let above = colour(in: rect, x: x, y: at - edge),
                      let below = colour(in: rect, x: x, y: at + edge),
                      rule.distance(to: above) >= 0.095, rule.distance(to: below) >= 0.095,
                      above.distance(to: below) < 0.075 else { return nil }
                return rule
            }
            return marks.count >= 5 && marks.dropFirst().allSatisfy { $0.distance(to: marks[0]) < 0.10 }
        }
    }

    /// A filled accent band extending well past the text is usable selection evidence. A thin stroke may be
    /// an outline, and a grey stripe may just alternate rows.
    func highlight(in rect: CGRect, at y: CGFloat, rowHeight: CGFloat) -> Bool {
        let offset = max(8, rowHeight * 0.65)
        let y = (y - rect.minY) / rect.height
        let step = offset / rect.height
        let inner = min(4, rowHeight * 0.22) / rect.height
        let positions: [CGFloat] = [0.07, 0.77, 0.9]
        let marked = positions.compactMap { x -> Colour? in
            guard let middle = colour(in: rect, x: x, y: y), middle.chroma >= 0.18,
                  let above = colour(in: rect, x: x, y: y - inner), let below = colour(in: rect, x: x, y: y + inner),
                  middle.distance(to: above) < 0.12, middle.distance(to: below) < 0.12 else { return nil }
            let adjacent = [y - step, y + step].filter { (0...1).contains($0) }.compactMap { colour(in: rect, x: x, y: $0) }
            return adjacent.contains(where: { middle.distance(to: $0) > 0.2 }) ? middle : nil
        }
        return marked.count >= 2 && marked.dropFirst().allSatisfy { $0.distance(to: marked[0]) < 0.16 }
    }
}
