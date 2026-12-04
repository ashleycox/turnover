// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// A bitmap checklist needs separate dialog chrome before its brackets become pointer targets.
nonisolated enum LiveScreenTextToggleDialog {
    struct Enclosure {
        let bounds: CGRect
        let rowHeight: CGFloat
        let fill: LiveScreenPixels.Colour
        let buttons: [CGRect]
    }

    private struct Scan {
        let pixels: LiveScreenPixels
        let height: CGFloat

        var step: CGFloat { max(pixels.sampleSpacing, height / 12) }

        func colour(_ x: CGFloat, _ y: CGFloat) -> LiveScreenPixels.Colour? {
            pixels.colour(at: CGPoint(x: x, y: y))
        }

        func matches(_ colour: LiveScreenPixels.Colour?, _ background: LiveScreenPixels.Colour) -> Bool {
            colour.map { $0.distance(to: background) <= 0.13 } == true
        }

        func edge(from start: CGFloat, direction: CGFloat, limit: CGFloat,
                  background: LiveScreenPixels.Colour, sample: (CGFloat) -> LiveScreenPixels.Colour?) -> CGFloat? {
            for distance in stride(from: step, through: limit, by: step) {
                let position = start + direction * distance
                guard let colour = sample(position) else { return nil }
                guard colour.distance(to: background) >= 0.21,
                      let farther = sample(position + direction * max(step, height * 0.22)),
                      farther.distance(to: background) >= 0.21 else { continue }
                return position
            }
            return nil
        }

        func alignedEdge(_ edges: [CGFloat], minimum: Int) -> CGFloat? {
            guard !edges.isEmpty else { return nil }
            let middle = edges.sorted()[edges.count / 2]
            return edges.filter { abs($0 - middle) <= height * 0.27 }.count >= minimum ? middle : nil
        }
    }

    static func enclosure(of choices: [LiveScreenTextToggles.Choice], bounds: CGRect,
                          pixels: LiveScreenPixels) -> Enclosure? {
        guard let first = choices.first, let last = choices.last, choices.count >= 3 else { return nil }
        let heights = choices.map(\.brackets.height).sorted()
        let height = heights[heights.count / 2]
        let scan = Scan(pixels: pixels, height: height)
        let leftProbe = bounds.minX - height * 0.48, rightProbe = bounds.maxX + height * 0.48
        let rows = choices.compactMap { choice -> (CGFloat, LiveScreenPixels.Colour)? in
            let y = choice.brackets.midY
            guard let shade = scan.colour(leftProbe, y), scan.matches(scan.colour(rightProbe, y), shade) else { return nil }
            return (y, shade)
        }
        let minimum = max(3, (choices.count * 2 + 2) / 3)
        guard rows.count >= minimum else { return nil }
        let background = rows[rows.count / 2].1
        let sides = rows.compactMap { y, shade -> (CGFloat, CGFloat)? in
            guard scan.matches(shade, background),
                  let left = scan.edge(from: leftProbe, direction: -1, limit: height * 11, background: background,
                                       sample: { scan.colour($0, y) }),
                  let right = scan.edge(from: rightProbe, direction: 1, limit: height * 11, background: background,
                                        sample: { scan.colour($0, y) }) else { return nil }
            return (left, right)
        }
        guard let left = scan.alignedEdge(sides.map { $0.0 }, minimum: minimum),
              let right = scan.alignedEdge(sides.map { $0.1 }, minimum: minimum),
              right - left <= height * 68 else { return nil }

        // Trace quiet side gutters so headings, option text and footer buttons do not look like panel edges.
        let gutters = [left + height * 0.65, left + height * 1.10, right - height * 1.10, right - height * 0.65]
        func horizontalEdge(start: CGFloat, direction: CGFloat) -> CGFloat? {
            let edges = gutters.compactMap { x -> CGFloat? in
                guard scan.matches(scan.colour(x, start), background) else { return nil }
                return scan.edge(from: start, direction: direction, limit: height * 11, background: background,
                                 sample: { scan.colour(x, $0) })
            }
            return scan.alignedEdge(edges, minimum: 3)
        }
        guard let top = horizontalEdge(start: first.brackets.midY, direction: -1),
              let bottom = horizontalEdge(start: last.brackets.midY, direction: 1),
              bounds.minY - top >= height * 0.78, bottom - bounds.maxY >= height * 1.7 else { return nil }
        let footer = CGRect(x: left + height, y: bounds.maxY + height * 0.62, width: right - left - 2 * height,
                            height: bottom - bounds.maxY - height * 1.20)
        let buttons = footerControls(in: footer, background: background, scan: scan)
        guard !buttons.isEmpty else { return nil }
        return Enclosure(bounds: CGRect(x: left, y: top, width: right - left, height: bottom - top),
                         rowHeight: height, fill: background, buttons: buttons)
    }

    /// A checklist can have a title and footer inside a pane. Require a distinct header and a
    /// shadow across a visible backdrop before treating the enclosure as an overlay.
    static func titleBand(of enclosure: Enclosure, pixels: LiveScreenPixels, frame: CGRect) -> CGRect? {
        let body = enclosure.bounds
        let height = enclosure.rowHeight
        let scan = Scan(pixels: pixels, height: height)
        guard frame.insetBy(dx: height * 0.4, dy: height * 0.25).contains(body),
              castsShadow(body, frame: frame, scan: scan) else { return nil }
        let row = body.minY - height * 0.45
        let margins = [0.06, 0.18, 0.82, 0.94].map { body.minX + body.width * $0 }
        guard let x = margins.first, let title = scan.colour(x, row), title.distance(to: enclosure.fill) >= 0.16,
              margins.allSatisfy({ scan.matches(scan.colour($0, row), title) }),
              let left = scan.colour(body.minX - height * 0.35, row),
              let right = scan.colour(body.maxX + height * 0.35, row),
              min(left.distance(to: title), right.distance(to: title)) >= 0.19 else { return nil }
        let changes = margins.compactMap { x in
            scan.edge(from: row, direction: -1, limit: height * 2.6, background: title, sample: { scan.colour(x, $0) })
        }
        guard let top = scan.alignedEdge(changes, minimum: 3),
              (height * 0.72 ... height * 2.75).contains(body.minY - top) else { return nil }
        return CGRect(x: body.minX, y: top + scan.step, width: body.width, height: body.minY - top - scan.step)
    }

    private static func castsShadow(_ body: CGRect, frame: CGRect, scan: Scan) -> Bool {
        let height = scan.height
        let nearLeft = body.minX - height * 0.45, nearRight = body.maxX + height * 0.45
        let farLeft = max(frame.minX + scan.step, body.minX - height * 2.65)
        let farRight = min(frame.maxX - scan.step, body.maxX + height * 2.65)
        let rows = [0.14, 0.27, 0.40, 0.53, 0.66, 0.79].map { body.minY + body.height * $0 }
        func intensity(_ x: CGFloat, _ y: CGFloat) -> Double? {
            scan.colour(x, y).map { max($0.r, $0.g, $0.b) }
        }
        func darkensBackdrop(near: CGFloat, far: CGFloat) -> Bool {
            abs(far - near) >= height * 0.9 && rows.filter { y in
                guard let shade = intensity(near, y), let backdrop = intensity(far, y) else { return false }
                return backdrop - shade >= 0.18
            }.count >= 4
        }
        guard darkensBackdrop(near: nearRight, far: farRight) || darkensBackdrop(near: nearLeft, far: farLeft) else {
            return false
        }
        let row = body.maxY + height * 0.53
        guard let left = intensity(farLeft, row), let right = intensity(farRight, row) else { return false }
        let backdrop = min(left, right)
        let columns = [0.16, 0.29, 0.42, 0.55, 0.68, 0.81].map { body.minX + body.width * $0 }
        return columns.filter { x in
            intensity(x, row).map { backdrop - $0 >= 0.18 } == true
        }.count >= 4
    }

    private static func footerControls(in footer: CGRect, background: LiveScreenPixels.Colour, scan: Scan) -> [CGRect] {
        let height = scan.height
        var buttons: [CGRect] = []
        for y in stride(from: footer.minY, through: footer.maxY, by: max(scan.step, height * 0.19)) {
            guard !Task.isCancelled else { return [] }
            var x = footer.minX
            while x < footer.maxX {
                let left = x
                guard let fill = scan.colour(x, y), fill.distance(to: background) >= 0.28 else {
                    x += scan.step
                    continue
                }
                repeat { x += scan.step } while x <= footer.maxX && scan.matches(scan.colour(x, y), fill)
                guard (height * 2.8 ... height * 12).contains(x - left),
                      let button = footerButton(left: left, right: x, y: y, fill: fill, background: background,
                                                footer: footer, scan: scan),
                      !buttons.contains(where: { $0.intersects(button) }) else { continue }
                buttons.append(button)
            }
        }
        func peer(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.midY - b.midY) <= height * 0.30 && abs(a.height - b.height) <= height * 0.31
                && max(a.minX - b.maxX, b.minX - a.maxX) >= height * 0.42
        }
        guard let first = buttons.first(where: { a in buttons.contains { peer(a, $0) } }) else { return [] }
        return buttons.filter { $0 == first || peer(first, $0) }.sorted { $0.minX < $1.minX }
    }

    private static func footerButton(left: CGFloat, right: CGFloat, y: CGFloat, fill: LiveScreenPixels.Colour,
                                     background: LiveScreenPixels.Colour, footer: CGRect, scan: Scan) -> CGRect? {
        let height = scan.height
        let columns = [left + height * 0.54, right - height * 0.54]
        let top = columns.compactMap { x in
            scan.edge(from: y, direction: -1, limit: height * 2.2, background: fill, sample: { scan.colour(x, $0) })
        }
        let bottom = columns.compactMap { x in
            scan.edge(from: y, direction: 1, limit: height * 2.2, background: fill, sample: { scan.colour(x, $0) })
        }
        guard let minY = scan.alignedEdge(top, minimum: 2), let maxY = scan.alignedEdge(bottom, minimum: 2),
              (height * 0.79 ... height * 1.85).contains(maxY - minY),
              minY >= footer.minY - scan.step, maxY <= footer.maxY + scan.step,
              scan.matches(scan.colour(left - height * 0.30, y), background) else { return nil }
        let rect = CGRect(x: left, y: minY, width: right - left, height: maxY - minY)
        let inside = rect.insetBy(dx: height * 0.72, dy: rect.height * 0.18)
        let xs = Array(stride(from: inside.minX, to: inside.maxX, by: scan.step))
        let ys = stride(from: inside.minY, to: inside.maxY, by: scan.step)
        let glyphRows = ys.filter { y in
            let ink = xs.filter { x in
                scan.colour(x, y).map { $0.distance(to: fill) >= 0.36 } == true
            }
            return ink.count >= 2 && ink.count <= xs.count / 2
        }
        return glyphRows.count >= 3 ? rect : nil
    }
}
