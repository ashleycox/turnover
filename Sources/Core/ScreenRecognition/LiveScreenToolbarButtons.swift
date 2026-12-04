// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics

/// A run of independent icon shapes on a measured control strip supplies small, disjoint targets.
nonisolated package enum LiveScreenToolbarButtons {
    private struct Axis {
        let horizontal: Bool

        func along(_ box: CGRect) -> CGFloat { horizontal ? box.midX : box.midY }
        func across(_ box: CGRect) -> CGFloat { horizontal ? box.midY : box.midX }
        func point(_ along: CGFloat, _ across: CGFloat) -> CGPoint {
            horizontal ? CGPoint(x: along, y: across) : CGPoint(x: across, y: along)
        }
    }

    private struct Mark {
        let item: LiveScreenObservation
        let ink: CGRect
        var corroborated: Bool
        var size: CGFloat { max(ink.width, ink.height) }

        init?(_ item: LiveScreenObservation) {
            guard item.role == .image, item.visualCandidateRole == .button,
                  let ink = item.glyphBounds, (7...70).contains(min(ink.width, ink.height)),
                  max(ink.width, ink.height) <= min(ink.width, ink.height) * 2.2 else { return nil }
            self.item = item
            self.ink = ink
            corroborated = item.allowsVisualVerification
        }
    }

    private struct Strip {
        let boundary: CGFloat
        let pitch: CGFloat
    }

    package static func buttons(in observations: [LiveScreenObservation], image: CGImage,
                                frame: CGRect) -> [LiveScreenObservation] {
        guard let pixels = LiveScreenPixels(image: image, frame: frame) else { return [] }
        return buttons(in: observations, pixels: pixels, frame: frame)
    }

    static func buttons(in observations: [LiveScreenObservation], pixels: LiveScreenPixels,
                        frame: CGRect) -> [LiveScreenObservation] {
        var marks: [Mark] = []
        for mark in observations.lazy.compactMap(Mark.init) {
            if let duplicate = marks.firstIndex(where: { LiveScreenControlFusion.overlaps($0.ink, mark.ink) }) {
                marks[duplicate].corroborated = marks[duplicate].corroborated || mark.corroborated
                continue
            }
            marks.append(mark)
            if marks.count == 100 { break }
        }
        guard marks.count >= 4 else { return [] }
        var covered: Set<Int> = []
        var result: [LiveScreenObservation] = []
        for horizontal in [true, false] {
            let axis = Axis(horizontal: horizontal)
            let lanes = lanes(marks, along: axis)
            let paired = pairedStrips(lanes, marks: marks, along: axis, pixels: pixels, frame: frame)
            for lane in lanes {
                guard !Task.isCancelled else { return [] }
                guard !covered.isSuperset(of: lane),
                      let strip = strip(of: lane.map { marks[$0] }, along: axis, pixels: pixels) ?? paired[lane]
                else { continue }
                let cells = LiveScreenToolbarLayout.Run(members: lane, horizontal: horizontal, spacing: strip.pitch)
                for index in lane where covered.insert(index).inserted {
                    let mark = marks[index]
                    let center = axis.point(axis.along(mark.ink), axis.across(mark.ink))
                    guard !observations.contains(where: { $0.hitRect?.contains(center) == true }) else { continue }
                    let boundary = axis.point(axis.along(mark.ink), strip.boundary)
                    let edgeSample = CGRect(x: boundary.x - 2, y: boundary.y - 2, width: 4, height: 4)
                    let evidence = mark.ink.union(edgeSample).intersection(frame)
                    guard frame.contains(mark.ink.insetBy(dx: -2, dy: -2)), !evidence.isEmpty else { continue }
                    let cell = cells.cell(around: mark.ink, in: frame).union(mark.item.bounds)
                    result.append(.init(role: .button, label: mark.item.label, bounds: cell,
                                        hitRect: mark.ink, state: mark.item.state, evidenceRect: evidence,
                                        glyphBounds: mark.ink, clickWithoutHover: true))
                }
            }
        }
        return result
    }

    private static func lanes(_ marks: [Mark], along axis: Axis) -> [[Int]] {
        let sorted = marks.indices.sorted { axis.along(marks[$0].ink) < axis.along(marks[$1].ink) }
        var runs: Set<[Int]> = []
        for index in sorted {
            let anchor = marks[index]
            let size = anchor.size
            let center = axis.across(anchor.ink)
            var line: [Int] = []
            for other in sorted {
                let member = marks[other]
                guard abs(axis.across(member.ink) - center) <= max(3, size * 0.24),
                      (size * 0.53...size * 1.85).contains(member.size) else { continue }
                if let last = line.last {
                    let distance = axis.along(member.ink) - axis.along(marks[last].ink)
                    if distance < size * 0.54 { continue }
                    if distance > max(34, size * 2.75) {
                        if line.contains(index) { break }
                        line.removeAll(keepingCapacity: true)
                    }
                }
                line.append(other)
            }
            guard line.count >= 4, line.contains(index),
                  line.lazy.filter({ marks[$0].corroborated }).prefix(2).count == 2 else { continue }
            runs.insert(line)
        }
        return runs.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0.lexicographicallyPrecedes($1)
        }
    }

    private struct Lane {
        let center: CGFloat
        let size: CGFloat
        let pitch: CGFloat
        let positions: [CGFloat]

        init(_ indices: [Int], marks: [Mark], axis: Axis) {
            let row = indices.map { marks[$0] }
            positions = row.map { axis.along($0.ink) }
            center = row.map { axis.across($0.ink) }.sorted()[row.count / 2]
            size = row.map(\.size).sorted()[row.count / 2]
            let gaps = zip(positions, positions.dropFirst()).map { $1 - $0 }.sorted()
            pitch = gaps[gaps.count / 2]
        }
    }

    /// Parallel icon lanes next to the window edge can sit on one wide, flat strip.
    /// Verify their common backing up to a contrasting outer border across aligned cells.
    private static func pairedStrips(_ lanes: [[Int]], marks: [Mark], along axis: Axis,
                                     pixels: LiveScreenPixels, frame: CGRect) -> [[Int]: Strip] {
        let lower = axis.horizontal ? frame.minY : frame.minX
        let upper = axis.horizontal ? frame.maxY : frame.maxX
        let geometry = lanes.map { Lane($0, marks: marks, axis: axis) }
        var strips: [[Int]: Strip] = [:]
        for first in geometry.indices {
            let a = geometry[first]
            guard (12...48).contains(a.pitch), !Task.isCancelled else { continue }
            let direction: CGFloat
            if a.center - lower <= a.size * 1.18 { direction = 1 }
            else if upper - a.center <= a.size * 1.18 { direction = -1 }
            else { continue }
            for second in geometry.indices {
                let b = geometry[second]
                let distance = (b.center - a.center) * direction
                guard (a.pitch * 0.72...a.pitch * 1.42).contains(distance),
                      abs(a.pitch - b.pitch) <= a.pitch * 0.18 else { continue }
                let aligned = a.positions.compactMap { left in
                    b.positions.first { abs($0 - left) <= a.pitch * 0.19 }.map { (left + $0) / 2 }
                }
                guard aligned.count >= 4 else { continue }
                let gaps = zip(aligned, aligned.dropFirst()).compactMap { first, next in
                    (a.pitch * 0.63...a.pitch * 1.47).contains(next - first) ? (first + next) / 2 : nil
                }
                guard gaps.count >= 3, let boundary = stripEdge(beyond: b, opposite: a, direction: direction,
                                                               gaps: gaps, axis: axis, pixels: pixels) else { continue }
                strips[lanes[first]] = Strip(boundary: boundary, pitch: a.pitch)
                strips[lanes[second]] = Strip(boundary: boundary, pitch: b.pitch)
            }
        }
        return strips
    }

    private static func stripEdge(beyond b: Lane, opposite a: Lane, direction: CGFloat, gaps: [CGFloat],
                                  axis: Axis, pixels: LiveScreenPixels) -> CGFloat? {
        let centre = (a.center + b.center) / 2
        let size = (a.size + b.size) / 2
        let required = max(3, Int(ceil(Double(gaps.count) * 0.76)))
        let step = max(0.8, pixels.sampleSpacing)
        for offset in stride(from: size * 0.65, through: size * 3, by: step) {
            let edge = b.center + offset * direction
            let backing = gaps.compactMap { gap -> LiveScreenPixels.Colour? in
                guard let middle = pixels.colour(at: axis.point(gap, centre)),
                      let inside = pixels.colour(at: axis.point(gap, edge - 2 * direction)),
                      let outside = pixels.colour(at: axis.point(gap, edge + 2 * direction)),
                      middle.distance(to: inside) <= 0.075, inside.distance(to: outside) >= 0.11 else { return nil }
                return inside
            }
            guard backing.count >= required else { continue }
            if backing.contains(where: { sample in
                backing.lazy.filter { $0.distance(to: sample) <= 0.063 }.prefix(required).count >= required
            }) { return edge }
        }
        return nil
    }

    private static func strip(of marks: [Mark], along axis: Axis, pixels: LiveScreenPixels) -> Strip? {
        let size = marks.map(\.size).sorted()[marks.count / 2]
        let centers = marks.map { axis.along($0.ink) }
        let distances = zip(centers, centers.dropFirst()).map { $1 - $0 }.sorted()
        let pitch = distances[distances.count / 2]
        guard (12...min(96, max(58, size * 2.1))).contains(pitch), pitch >= size * 0.84 else { return nil }
        let gaps = zip(centers, centers.dropFirst()).compactMap { a, b in
            (pitch * 0.65...pitch * 1.48).contains(b - a) ? (a + b) / 2 : nil
        }
        guard gaps.count >= 3 else { return nil }
        let cross = marks.map { axis.across($0.ink) }.sorted()[marks.count / 2]
        let step = max(1, pixels.sampleSpacing)
        let margin = max(2, size * 0.085)
        let required = max(3, (gaps.count * 4 + 4) / 5)
        for sign: CGFloat in [-1, 1] {
            for distance in stride(from: size * 0.49, through: min(84, size * 1.38), by: step) {
                let border = cross + distance * sign
                let pairs = gaps.compactMap { position -> (inside: LiveScreenPixels.Colour, outside: LiveScreenPixels.Colour)? in
                    guard let a = pixels.colour(at: axis.point(position, border - margin * sign)),
                          let b = pixels.colour(at: axis.point(position, border + margin * sign)),
                          a.distance(to: b) >= 0.075 else { return nil }
                    return (a, b)
                }
                guard pairs.count >= required else { continue }
                for pair in pairs where pairs.lazy.filter({
                    $0.inside.distance(to: pair.inside) <= 0.11 && $0.outside.distance(to: pair.outside) <= 0.17
                }).prefix(required).count >= required {
                    return Strip(boundary: border, pitch: pitch)
                }
            }
        }
        return nil
    }
}
