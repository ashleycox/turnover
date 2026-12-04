// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Thin toolbar strokes can disappear when the entire capture is scaled down. Resample only a
/// band with independently observed peers, and use its marks for navigation without pointer input.
nonisolated enum LiveScreenToolbarInk {
    private struct Lane {
        let horizontal: Bool
        let center: CGFloat
        let size: CGFloat
        let anchors: [CGFloat]
        let sparse: Bool

        func along(_ box: CGRect) -> CGFloat { horizontal ? box.midX : box.midY }
        func across(_ box: CGRect) -> CGFloat { horizontal ? box.midY : box.midX }

        func box(start: CGFloat, end: CGFloat, low: CGFloat, high: CGFloat) -> CGRect {
            horizontal ? CGRect(x: start, y: low, width: end - start, height: high - low)
                       : CGRect(x: low, y: start, width: high - low, height: end - start)
        }

        func point(along: CGFloat, across: CGFloat) -> CGPoint {
            horizontal ? CGPoint(x: along, y: across) : CGPoint(x: across, y: along)
        }
    }

    static func read(in image: CGImage, frame: CGRect, known: [LiveScreenObservation], contours: [CGRect],
                     accepts: (CGRect) -> Bool) -> [LiveScreenObservation] {
        let surface = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let transform = LiveScreenPixelTransform(pixels: surface, points: frame) else { return [] }
        let anchorBoxes = known.lazy.filter { $0.visualCandidateRole == .button && $0.allowsVisualVerification }
            .compactMap(\.glyphBounds).filter { (9...35).contains(max($0.width, $0.height)) }.prefix(80)
        let knownInk = known.compactMap(\.glyphBounds)
        var result: [LiveScreenObservation] = []
        for lane in lanes(around: Array(anchorBoxes), contours: contours, frame: frame).prefix(5) {
            guard !Task.isCancelled else { return [] }
            guard let first = lane.anchors.first, let last = lane.anchors.last else { continue }
            let radius = max(8, lane.size * (lane.sparse ? 0.88 : 0.67))
            let reach = min(245, lane.size * (lane.sparse ? 14 : 8.5))
            let area = lane.box(start: first - reach, end: last + reach,
                                low: lane.center - radius, high: lane.center + radius).intersection(frame)
            guard let crop = transform.pixelCrop(forScreenRect: area), let patch = image.cropping(to: crop),
                  let pixels = LiveScreenPixels(image: patch, frame: transform.screenRect(forPixels: crop)) else { continue }
            let marks = connected(scan(lane, in: area, pixels: pixels), on: lane)
            for box in marks {
                let center = CGPoint(x: box.midX, y: box.midY)
                guard accepts(box), !knownInk.contains(where: { $0.insetBy(dx: -2, dy: -2).contains(center) }),
                      !result.contains(where: { $0.bounds.contains(center) }) else { continue }
                result.append(.init(role: .image, label: "", bounds: box, evidenceRect: box,
                                    visualCandidateRole: .button, glyphBounds: box, allowsVisualVerification: false))
                if result.count == 40 { return result }
            }
            if lane.horizontal && !lane.sparse {
                for box in splitChevrons(beside: marks + Array(anchorBoxes), in: area, on: lane, pixels: pixels)
                where accepts(box) && !result.contains(where: { $0.bounds.intersects(box) }) {
                    result.append(.init(role: .popUpButton, label: "", bounds: box, hitRect: box, evidenceRect: box,
                                        glyphBounds: box, allowsVisualVerification: false, clickWithoutHover: true))
                    if result.count == 40 { return result }
                }
            }
        }
        return result
    }

    private static func lanes(around anchors: [CGRect], contours: [CGRect], frame: CGRect) -> [Lane] {
        var lanes: [Lane] = []
        for horizontal in [true, false] {
            for anchor in anchors {
                let size = max(anchor.width, anchor.height)
                let center = horizontal ? anchor.midY : anchor.midX
                let line = Lane(horizontal: horizontal, center: center, size: size, anchors: [], sparse: false)
                let slack = max(3, size * 0.28)
                func aligned(_ box: CGRect) -> Bool {
                    abs(line.across(box) - center) <= slack &&
                        (size * 0.62...size * 1.50).contains(max(box.width, box.height))
                }
                let origin = line.along(anchor)
                let peers = anchors.filter { aligned($0) && abs(line.along($0) - origin) <= size * 26 }
                var positions = distinct(peers.map(line.along), minimumGap: size * 0.46)
                let sparse = positions.count < 3
                if sparse {
                    // A contour is weaker than a verified mark. Accept that pair only near the
                    // edge of the window and require a recurring narrow rail before publishing.
                    let edge = horizontal ? min(center - frame.minY, frame.maxY - center)
                                          : min(center - frame.minX, frame.maxX - center)
                    guard edge <= 65 else { continue }
                    let matches = contours.filter {
                        aligned($0) && (size * 1.2...size * 2.8).contains(abs(line.along($0) - origin))
                    }
                    guard let contour = matches.min(by: { abs(line.along($0) - origin) < abs(line.along($1) - origin) }) else { continue }
                    positions = distinct(positions + [line.along(contour)], minimumGap: size * 0.46)
                    guard positions.count >= 2 else { continue }
                }
                let centers = peers.map(line.across).sorted()
                let sizes = peers.map { max($0.width, $0.height) }.sorted()
                let lane = Lane(horizontal: horizontal, center: centers[centers.count / 2],
                                size: sizes[sizes.count / 2], anchors: positions, sparse: sparse)
                if let duplicate = lanes.firstIndex(where: {
                    $0.horizontal == horizontal && abs($0.center - lane.center) <= slack &&
                        $0.anchors.contains { previous in lane.anchors.contains { abs($0 - previous) <= size / 2 } }
                }) {
                    if lane.anchors.count > lanes[duplicate].anchors.count { lanes[duplicate] = lane }
                } else {
                    lanes.append(lane)
                }
            }
        }
        // Compare the sparse edge rail after broad rows, before small interior alignments.
        func priority(_ lane: Lane) -> Int { lane.sparse ? 4 : lane.anchors.count }
        return lanes.sorted { priority($0) > priority($1) }
    }

    private static func distinct(_ values: [CGFloat], minimumGap: CGFloat) -> [CGFloat] {
        var result: [CGFloat] = []
        for value in values.sorted() where result.last.map({ value - $0 >= minimumGap }) ?? true {
            result.append(value)
        }
        return result
    }

    private struct Column {
        let position: CGFloat
        let foreground: [CGFloat]
    }

    private static func scan(_ lane: Lane, in area: CGRect, pixels: LiveScreenPixels) -> [CGRect] {
        let step = max(0.5, pixels.sampleSpacing)
        let start = lane.horizontal ? area.minX : area.minY
        let end = lane.horizontal ? area.maxX : area.maxY
        let low = lane.horizontal ? area.minY : area.minX
        let high = lane.horizontal ? area.maxY : area.maxX
        let cross = Array(stride(from: low + step / 2, to: high, by: step))
        guard cross.count >= 9 else { return [] }
        let votes = max(3, Int(Double(cross.count) * 0.11))
        let bridge = max(step, min(6, lane.size * (lane.sparse ? 0.27 : 0.20)))
        var columns: [Column] = []
        var result: [CGRect] = []
        func finish() {
            defer { columns.removeAll(keepingCapacity: true) }
            guard let first = columns.first, let last = columns.last else { return }
            let width = last.position - first.position + step
            let maximumExtent = lane.size * (lane.sparse ? 1.70 : 1.52)
            guard (lane.size * 0.31...maximumExtent).contains(width) else { return }
            let stroke = columns.flatMap(\.foreground).sorted()
            guard stroke.count >= votes * 4 else { return }
            let low = stroke[stroke.count / 60] - step / 2
            let high = stroke[stroke.count - 1 - stroke.count / 60] + step / 2
            let height = high - low
            guard (lane.size * 0.31...maximumExtent).contains(height),
                  max(width, height) <= 3 * min(width, height),
                  abs((low + high) / 2 - lane.center) <= lane.size * 0.24 else { return }
            result.append(lane.box(start: first.position - step / 2, end: last.position + step / 2,
                                   low: low, high: high))
        }
        for position in stride(from: start + step / 2, to: end, by: step) {
            if Task.isCancelled { return [] }
            let colours = cross.compactMap { offset in pixels.colour(at: lane.point(along: position, across: offset)) }
            guard colours.count == cross.count else { continue }
            // Estimate the local backing independently for each column. Selected cells and
            // alternating panels can change it abruptly along the same toolbar.
            let order = colours.sorted { $0.r + $0.g + $0.b < $1.r + $1.g + $1.b }
            let background = order[order.count / 2]
            let foreground = cross.indices.filter { colours[$0].distance(to: background) >= 0.10 }.map { cross[$0] }
            guard foreground.count >= votes else { continue }
            if let previous = columns.last, position - previous.position > bridge + step { finish() }
            columns.append(Column(position: position, foreground: foreground))
        }
        finish()
        return result
    }

    private static func splitChevrons(beside icons: [CGRect], in area: CGRect, on lane: Lane,
                                      pixels: LiveScreenPixels) -> [CGRect] {
        let size = lane.size
        var output: [CGRect] = []
        for icon in icons where abs(icon.midY - lane.center) <= size * 0.26 &&
            (size * 0.65...size * 1.50).contains(max(icon.width, icon.height)) {
            let left = max(icon.maxX + 2, icon.midX + size * 0.78)
            let right = icon.midX + size * 1.51
            guard right - left >= 5 else { continue }
            let patch = CGRect(x: left, y: lane.center - size * 0.46, width: right - left, height: size * 0.92)
            guard area.contains(patch), let mark = downChevron(in: patch, pixels: pixels),
                  !icons.contains(where: { $0.intersects(mark) }),
                  !output.contains(where: { $0.intersects(mark) }) else { continue }
            output.append(mark)
        }
        // A single arrow can be panel decoration or an icon detail. Repeated separately
        // drawn chevrons next to aligned icons give evidence of distinct pop-up segments.
        return output.count >= 3 ? output : []
    }

    private static func downChevron(in area: CGRect, pixels: LiveScreenPixels) -> CGRect? {
        let step = max(0.5, pixels.sampleSpacing)
        let xs = Array(stride(from: area.minX + step / 2, to: area.maxX, by: step))
        let ys = Array(stride(from: area.minY + step / 2, to: area.maxY, by: step))
        guard xs.count >= 5, ys.count >= 7 else { return nil }
        let rimPoints = xs.flatMap { [CGPoint(x: $0, y: ys[0]), CGPoint(x: $0, y: ys[ys.count - 1])] }
            + ys.flatMap { [CGPoint(x: xs[0], y: $0), CGPoint(x: xs[xs.count - 1], y: $0)] }
        let rim = rimPoints.compactMap(pixels.colour)
        guard rim.count == rimPoints.count else { return nil }
        let ordered = rim.sorted { $0.r + $0.g + $0.b < $1.r + $1.g + $1.b }
        let base = ordered[ordered.count / 2]
        guard rim.filter({ $0.distance(to: base) < 0.085 }).count * 5 >= rim.count * 4 else { return nil }
        let rows = ys.map { y in xs.indices.filter {
            pixels.colour(at: CGPoint(x: xs[$0], y: y)).map { $0.distance(to: base) >= 0.17 } == true
        } }
        guard let top = rows.firstIndex(where: { !$0.isEmpty }), let bottom = rows.lastIndex(where: { !$0.isEmpty }),
              let first = rows.compactMap(\.first).min(), let last = rows.compactMap(\.last).max()
        else { return nil }
        let width = CGFloat(last - first + 1) * step, height = CGFloat(bottom - top + 1) * step
        guard (3.5...9).contains(width), (2.5...6.5).contains(height), (1.25...2.2).contains(width / height) else { return nil }
        let center = CGFloat(first + last) / 2
        let tip = Int(center.rounded())
        let active = rows[top...bottom]
        let endLength = max(1, active.count / 3)
        guard active.prefix(endLength).allSatisfy({ !$0.contains(tip) }), rows[bottom].contains(tip) else { return nil }
        let spans = active.compactMap { row -> Int? in
            guard let first = row.first, let last = row.last,
                  abs(CGFloat(first + last) / 2 - center) * step <= 1 else { return nil }
            return last - first + 1
        }
        guard spans.count == active.count, zip(spans, spans.dropFirst()).allSatisfy({ $1 <= $0 + 1 }),
              spans.prefix(endLength).reduce(0, +) * 5 >= spans.suffix(endLength).reduce(0, +) * 8 else { return nil }
        return CGRect(x: xs[first] - step / 2, y: ys[top] - step / 2, width: width, height: height)
    }

    private static func connected(_ marks: [CGRect], on lane: Lane) -> [CGRect] {
        let pitch = lane.sparse ? (lane.anchors[1] - lane.anchors[0]) * 1.32 : lane.size * 3.05
        let positions = (marks.map(lane.along) + lane.anchors).sorted()
        var runs: [[CGFloat]] = []
        for position in positions {
            if let last = runs.last?.last, position - last <= pitch {
                runs[runs.count - 1].append(position)
            } else {
                runs.append([position])
            }
        }
        return runs.flatMap { run -> [CGRect] in
            guard let first = run.first, let last = run.last else { return [] }
            let bounds = first...last
            let count = lane.anchors.filter(bounds.contains).count
            let local = marks.filter { bounds.contains(lane.along($0)) }
            if lane.sparse { return count >= 2 && local.count >= 4 ? local : [] }
            return count >= 2 || (count == 1 && local.count >= 3) ? local : []
        }
    }
}
