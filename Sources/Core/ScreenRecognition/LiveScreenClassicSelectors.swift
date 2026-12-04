// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Measures the caption, value and arrow of a visually enclosed selector.
nonisolated package enum LiveScreenClassicSelectors {
    package struct Selector {
        package let bounds: CGRect
        package let captionBounds: CGRect
        package let valueBounds: CGRect
        package let hitRect: CGRect
        package let isFocused: Bool?
    }

    package struct Panel {
        package let bounds: CGRect
        package let contentBounds: CGRect
        package let selectedBounds: CGRect?
    }

    package static func geometry(in image: CGImage, frame: CGRect, arrows: [CGRect],
                                 opener: CGRect? = nil) -> (selectors: [Selector], panel: Panel?) {
        guard let pixels = LiveScreenPixels(image: image, frame: frame) else { return ([], nil) }
        return (closed(in: pixels, frame: frame, arrows: arrows),
                opener.flatMap { expanded(below: $0, in: pixels, frame: frame) })
    }

    static func closed(in pixels: LiveScreenPixels, frame: CGRect, arrows: [CGRect]) -> [Selector] {
        let scan = Scan(pixels: pixels, frame: frame)
        guard scan.step * 3 <= 24, scan.step * 1.9 <= 14 else { return [] }
        var results: [Selector] = []
        for candidate in arrows.prefix(500) {
            guard !Task.isCancelled else { return [] }
            guard frame.contains(candidate), (scan.step * 3...24).contains(candidate.width),
                  (scan.step * 1.9...14).contains(candidate.height),
                  (1.15...3.1).contains(candidate.width / candidate.height),
                  !results.contains(where: { $0.hitRect.contains(scan.center(candidate)) }),
                  let arrow = scan.downArrow(near: candidate), let rect = scan.enclosure(around: arrow) else { continue }
            if !results.contains(where: { $0.bounds.intersects(rect.bounds) }) { results.append(rect) }
            if results.count == 10 { break }
        }
        return results
    }

    static func leading(in lines: [LiveScreenDetection.TextLine], excluding used: Set<Int>,
                        columns: [[LiveScreenFormCells.Seed]], scan: LiveScreenFormCells) -> [LiveScreenObservation] {
        var output: [LiveScreenObservation] = []
        for column in columns {
            for seed in column {
                guard !Task.isCancelled else { return [] }
                let box = seed.box
                guard let arrow = leadingArrow(in: box, scan: scan) else { continue }
                let h = box.height
                let valueLane = CGRect(x: arrow.maxX + h * 0.16, y: box.minY + h * 0.12,
                                       width: box.maxX - arrow.maxX - h * 0.29, height: h * 0.76)
                let visible = lines.indices.filter { !used.contains($0) &&
                    valueLane.contains(center(lines[$0].rect)) && lines[$0].rect.minX >= arrow.maxX + h * 0.10
                }.map { lines[$0] }
                let readings = visible.isEmpty ? LiveScreenClassicText.read(in: valueLane, pixels: scan.pixels) : visible
                guard readings.count == 1, let value = readings.first, value.text.contains(where: \.isLetter),
                      abs(value.rect.midY - arrow.midY) <= h * 0.25,
                      value.rect.minX - arrow.maxX <= h * 0.9 else { continue }
                let label = lines[seed.caption]
                output.append(.init(role: .popUpButton, label: label.text, bounds: box,
                                    hitRect: arrow.insetBy(dx: 0, dy: -2), value: .text(value.text),
                                    evidenceRect: box.union(label.rect)))
                if output.count >= 10 { return output }
            }
        }
        return output
    }

    /// A pointer over the opener can recolour its outline. Recheck the arrow and its unchanged text separately.
    static func matchesLeading(_ target: LiveScreenObservation, in old: LiveScreenFrame, against fresh: LiveScreenFrame) -> Bool {
        let box = target.bounds
        guard target.role == .popUpButton, !target.label.isEmpty, target.value != nil,
              let hit = target.hitRect, let evidence = target.evidenceRect, box.contains(hit),
              hit.midX - box.minX < box.height, box.minX - evidence.minX > 8 else { return false }
        let caption = CGRect(x: evidence.minX, y: evidence.minY, width: box.minX - evidence.minX - 3,
                             height: evidence.height)
        let contents = box.insetBy(dx: box.height * 0.11, dy: box.height * 0.12)
        guard old.matches(fresh, in: caption), old.matches(fresh, in: contents),
              let crop = fresh.cropWithBounds(box.insetBy(dx: -5, dy: -7)),
              let pixels = LiveScreenPixels(image: crop.image, frame: crop.bounds) else { return false }
        let scan = LiveScreenFormCells(pixels: pixels, frame: crop.bounds)
        guard let cell = scan.cell(between: box.minX, and: box.maxX, around: box.midY),
              LiveScreenGeometry.near(box, cell, within: 3), let arrow = leadingArrow(in: cell, scan: scan) else { return false }
        return LiveScreenGeometry.near(hit, arrow.insetBy(dx: 0, dy: -2), within: 3)
    }

    private static func leadingArrow(in box: CGRect, scan: LiveScreenFormCells) -> CGRect? {
        let h = box.height
        guard box.width >= h * 2.6, scan.hasOutline(box) else { return nil }
        let lane = CGRect(x: box.minX + h * 0.10, y: box.minY + h * 0.22,
                          width: h * 0.75, height: h * 0.56)
        guard let arrow = LiveScreenChevron.down(in: lane, pixels: scan.pixels, wide: true),
              abs(box.midY - arrow.midY) <= h * 0.12, (0.22...0.61).contains(arrow.width / h) else { return nil }
        return arrow
    }

    static func trailingArrow(in box: CGRect, pixels: LiveScreenPixels) -> CGRect? {
        let h = box.height
        guard (14...46).contains(h), box.width >= h * 2.5 else { return nil }
        let lane = CGRect(x: box.maxX - h * 0.84, y: box.midY - h * 0.29, width: h * 0.68, height: h * 0.58)
        guard let arrow = LiveScreenChevron.down(in: lane, pixels: pixels, wide: true),
              abs(arrow.midY - box.midY) <= h * 0.18 else { return nil }
        return arrow
    }

    private static func center(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

    /// The caller supplies the previously verified opener. The current frame
    /// must independently show an attached panel with its own closed edges.
    static func expanded(below opener: CGRect, in pixels: LiveScreenPixels, frame: CGRect) -> Panel? {
        guard frame.contains(opener), !opener.isEmpty else { return nil }
        return Scan(pixels: pixels, frame: frame).panel(below: opener)
    }

    private struct Arrow {
        let bounds: CGRect
        let fill: LiveScreenPixels.Colour
    }

    private struct Rail {
        let y: CGFloat
        let span: ClosedRange<CGFloat>
    }

    private struct Scan {
        let pixels: LiveScreenPixels
        let frame: CGRect
        var step: CGFloat { pixels.sampleSpacing }

        func center(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

        func colour(_ x: CGFloat, _ y: CGFloat) -> LiveScreenPixels.Colour? {
            pixels.colour(at: CGPoint(x: x, y: y))
        }

        func luminance(_ color: LiveScreenPixels.Colour) -> Double { (color.r + color.g + color.b) / 3 }

        func samples(from lower: CGFloat, through upper: CGFloat, origin: CGFloat) -> StrideThrough<CGFloat> {
            let first = origin + (ceil((lower - origin) / step - 0.5) + 0.5) * step
            return stride(from: first, through: upper, by: step)
        }

        func grid(_ point: CGFloat, origin: CGFloat) -> CGFloat {
            origin + (floor((point - origin) / step) + 0.5) * step
        }

        func downArrow(near rect: CGRect) -> Arrow? {
            let x0 = rect.minX - step * 0.90, x1 = rect.maxX + step * 0.90
            let y0 = rect.minY - step * 0.90, y1 = rect.maxY + step * 0.90
            let x = Array(samples(from: x0, through: x1, origin: frame.minX))
            let y = Array(samples(from: y0, through: y1, origin: frame.minY))
            guard let firstX = x.first, let lastX = x.last, let firstY = y.first, let lastY = y.last else { return nil }
            let corners = [colour(firstX, firstY), colour(lastX, firstY), colour(firstX, lastY), colour(lastX, lastY)]
                .compactMap { $0 }
            guard let fill = corners.first(where: { shade in
                shade.chroma <= 0.15 && luminance(shade) > 0.44
                    && corners.lazy.filter { $0.distance(to: shade) <= 0.10 }.prefix(3).count == 3
            }) else { return nil }
            var rows: [(y: CGFloat, span: ClosedRange<CGFloat>)] = []
            for row in y {
                let run = x.filter { column in
                    colour(column, row).map { luminance(fill) - luminance($0) >= 0.22 } == true
                }
                guard let first = run.first, let last = run.last else { continue }
                guard last - first <= CGFloat(run.count) * step - step * 0.65 else { return nil }
                rows.append((row, first...last))
            }
            guard rows.count >= 3, let top = rows.first, let bottom = rows.last,
                  bottom.y - top.y <= step * (CGFloat(rows.count) - 0.65) else { return nil }
            let widths = rows.map { $0.span.upperBound - $0.span.lowerBound + step }
            guard let width = widths.max(), width >= rect.width * 0.72,
                  widths[0] >= width * 0.83, widths[widths.count - 1] <= width * 0.52,
                  zip(widths, widths.dropFirst()).allSatisfy({ $1 <= $0 + step * 0.12 }) else { return nil }
            let first = top.span.lowerBound, last = top.span.upperBound
            let midpoint = (first + last) / 2
            guard rows.allSatisfy({ abs(($0.span.lowerBound + $0.span.upperBound) / 2 - midpoint) <= max(step, width * 0.14) })
            else { return nil }
            return Arrow(bounds: CGRect(x: first - step / 2, y: top.y - step / 2,
                                        width: width, height: bottom.y - top.y + step), fill: fill)
        }

        func rails(in rows: [CGFloat], beside mark: CGRect) -> [Rail] {
            let width = mark.width
            let probes = [2.55, 3.65, 4.75].map { grid(mark.midX - width * $0, origin: frame.minX) }
            return rows.compactMap { y in
                guard let seed = probes.first, let shade = colour(seed, y), shade.chroma <= 0.17,
                      probes.allSatisfy({ x in
                          guard let rail = colour(x, y), rail.distance(to: shade) <= 0.045,
                                let before = colour(x, y - max(step, width * 0.23)),
                                let after = colour(x, y + max(step, width * 0.23)) else { return false }
                          return before.distance(to: rail) >= 0.036 && after.distance(to: rail) >= 0.036
                      }) else { return nil }
                func end(_ direction: CGFloat) -> CGFloat {
                    var x = seed
                    while abs(x - seed) <= min(720, frame.width * 0.95),
                          let next = colour(x + direction * step, y), next.distance(to: shade) <= 0.048 {
                        x += direction * step
                    }
                    return x
                }
                return Rail(y: y, span: (end(-1) - step / 2)...(end(1) + step / 2))
            }
        }

        func enclosure(around arrow: Arrow) -> Selector? {
            let mark = arrow.bounds
            let width = mark.width
            let top = rails(in: Array(samples(from: mark.midY - width * 2.55, through: mark.minY - width * 0.60,
                                               origin: frame.minY)), beside: mark)
            let bottom = rails(in: Array(samples(from: mark.maxY + width * 0.42, through: mark.midY + width * 2.40,
                                                  origin: frame.minY)).reversed(), beside: mark)
            for above in top {
                for below in bottom {
                    let left = max(above.span.lowerBound, below.span.lowerBound)
                    let right = min(above.span.upperBound, below.span.upperBound)
                    let box = CGRect(x: left, y: above.y - step / 2, width: right - left, height: below.y - above.y + step)
                    let height = box.height
                    guard abs(above.span.lowerBound - below.span.lowerBound) <= width * 0.30,
                          abs(above.span.upperBound - below.span.upperBound) <= width * 0.30,
                          (width * 2.35...width * 4.75).contains(height), box.width >= height * 2.7,
                          (height * 0.25...height * 0.72).contains(right - mark.midX),
                          abs(box.midY - mark.midY) <= height * 0.19,
                          frame.contains(box), sides(of: box),
                          let divider = divider(in: box, arrow: arrow) else { continue }
                    let inset = max(step * 2, height * 0.15)
                    let inside = CGRect(x: left + inset, y: box.minY + inset,
                                        width: divider - left - inset * 2, height: height - 2 * inset)
                    let focused = focus(in: inside, of: box)
                    // An unselected short value can start at the first pixel after the frame.
                    let leading = focused ? inset : max(step * 2, height * 0.09)
                    let value = CGRect(x: left + leading, y: inside.minY,
                                       width: inside.maxX - left - leading, height: inside.height)
                    let caption = CGRect(x: left - height * 6, y: box.minY + height * 0.12,
                                         width: height * 5.9, height: height * 0.76).intersection(frame)
                    let hit = CGRect(x: divider + step, y: box.minY + inset,
                                     width: right - divider - inset, height: height - 2 * inset)
                    guard !caption.isNull, !value.isEmpty, hit.contains(center(mark)) else { continue }
                    return Selector(bounds: box, captionBounds: caption, valueBounds: value,
                                    hitRect: hit, isFocused: focused ? true : nil)
                }
            }
            return nil
        }

        private func sides(of box: CGRect) -> Bool {
            [box.minX + step / 2, box.maxX - step / 2].enumerated().allSatisfy { i, x in
                let direction: CGFloat = i == 0 ? -1 : 1
                return [0.24, 0.49, 0.75].lazy.filter { fraction in
                    let y = box.minY + box.height * fraction
                    guard let rail = colour(x, y), let outside = colour(x + direction * step * 1.45, y) else { return false }
                    return rail.chroma <= 0.18 && outside.distance(to: rail) >= 0.038
                }.prefix(2).count == 2
            }
        }

        private func divider(in box: CGRect, arrow: Arrow) -> CGFloat? {
            let mark = arrow.bounds
            let lo = max(box.maxX - box.height * 1.35, mark.minX - mark.width * 1.25)
            let hi = mark.minX - step * 1.20
            return samples(from: lo, through: hi, origin: frame.minX).reversed().first { x in
                [0.31, 0.70].allSatisfy { fraction in
                    let y = box.minY + box.height * fraction
                    guard let border = colour(x, y), let inside = colour(x + step * 2, y) else { return false }
                    return inside.distance(to: arrow.fill) <= 0.10 && border.distance(to: arrow.fill) >= 0.045
                }
            }
        }

        private func focus(in value: CGRect, of box: CGRect) -> Bool {
            let points = [0.55, 0.69, 0.83].map { value.minX + value.width * $0 }
            guard let fill = colour(points[0], box.midY), luminance(fill) < 0.48,
                  points.allSatisfy({ colour($0, box.midY).map { $0.distance(to: fill) < 0.08 } == true }),
                  let rim = colour(points[0], box.minY + step * 1.5), luminance(rim) - luminance(fill) >= 0.35 else { return false }
            let first = value.maxX - min(value.width * 0.30, box.height)
            let samplesX = Array(samples(from: first, through: value.maxX, origin: frame.minX))
            let targetRows = samples(from: box.minY + step, through: value.minY + step, origin: frame.minY)
            for y in targetRows {
                let marks = samplesX.compactMap { colour($0, y).map { luminance($0) < 0.27 } }
                guard marks.count >= 6 else { continue }
                if zip(marks, marks.dropFirst()).filter({ $0 != $1 }).count >= marks.count / 2 { return true }
            }
            return false
        }

        func panel(below opener: CGRect) -> Panel? {
            let height = opener.height
            let across = [0.17, 0.37, 0.59, 0.79].map { opener.minX + opener.width * $0 }
            func horizontalEdge(at y: CGFloat, shade: LiveScreenPixels.Colour) -> Bool {
                across.allSatisfy { x in colour(x, y).map { $0.distance(to: shade) <= 0.13 } == true }
            }
            let near = samples(from: opener.maxY - height * 0.12, through: opener.maxY + height * 0.31,
                               origin: frame.minY)
            guard let top = near.first(where: { y in
                guard let border = colour(across[1], y), luminance(border) <= 0.37,
                      let above = colour(across[1], y - max(step * 1.2, height * 0.10)) else { return false }
                return above.distance(to: border) >= 0.28 && horizontalEdge(at: y, shade: border)
            }), let border = colour(across[1], top) else { return nil }

            let possibleLeft = samples(from: opener.minX - height * 0.19, through: opener.minX + height * 0.19,
                                       origin: frame.minX)
            let leftProbes = [top + height * 0.38, top + height * 0.95, top + height * 1.48]
            guard let left = possibleLeft.first(where: { x in
                leftProbes.allSatisfy { colour(x, $0).map { $0.distance(to: border) <= 0.11 } == true }
            }) else { return nil }

            let possibleSeparator = samples(from: opener.maxX - height * 1.40, through: opener.maxX - height * 0.44,
                                            origin: frame.minX)
            let sample = top + height * 1.22
            guard let separator = possibleSeparator.first(where: { x in
                guard let shade = colour(x, sample), shade.chroma <= 0.16, luminance(shade) > 0.30,
                      luminance(shade) < 0.80 else { return false }
                return [1.22, 1.8, 2.55].allSatisfy { fraction in
                    let y = top + height * fraction
                    guard let inner = colour(x - step, y), let outer = colour(x + step * 2, y),
                          let edge = colour(x, y) else { return false }
                    return edge.distance(to: shade) < 0.10 && inner.distance(to: edge) >= 0.14
                        && outer.distance(to: edge) >= 0.12
                }
            }), let separatorShade = colour(separator, sample) else { return nil }

            func inside(_ y: CGFloat) -> Bool {
                guard let first = colour(left, y), let last = colour(separator, y) else { return false }
                return first.distance(to: border) < 0.16 && last.distance(to: separatorShade) < 0.14
            }
            let edgeDepth = max(step * 3, height * 0.18)
            var firstContent = top + step
            while firstContent - top <= edgeDepth, horizontalEdge(at: firstContent, shade: border) {
                firstContent += step
            }
            guard inside(firstContent) else { return nil }
            var bottom = firstContent
            while bottom - top < min(490, height * 24), inside(bottom) { bottom += step }
            guard bottom - top >= height * 2.1 else { return nil }
            var contentBottom = bottom - step / 2
            var panelBottom = contentBottom
            if horizontalEdge(at: bottom, shade: border) {
                var lowerRail = bottom
                while lowerRail - bottom < edgeDepth,
                      horizontalEdge(at: lowerRail + step, shade: border) { lowerRail += step }
                panelBottom = lowerRail + step / 2
            } else {
                // ReactOS 0.4.16 left the lower edge of the list body unpainted
                // on 4 Dec 2026. Require a simultaneous broad body transition.
                func matchesOutside(at y: CGFloat) -> Bool {
                    across.lazy.filter { x in
                        guard let edge = colour(x, y), let outside = colour(x, bottom) else { return false }
                        return edge.distance(to: outside) <= 0.14
                    }.prefix(3).count == 3
                }
                var lowerEdge = bottom - step
                guard matchesOutside(at: lowerEdge) else { return nil }
                while bottom - lowerEdge <= edgeDepth, matchesOutside(at: lowerEdge - step) { lowerEdge -= step }
                let changed = across.lazy.filter { x in
                    guard let above = colour(x, lowerEdge - step), let below = colour(x, lowerEdge) else { return false }
                    return above.distance(to: below) >= 0.26
                }.prefix(3).count == 3
                guard changed else { return nil }
                contentBottom = lowerEdge - step / 2
            }

            var firstColumn = left + step
            while firstColumn - left <= edgeDepth,
                  colour(firstColumn, leftProbes[0]).map({ $0.distance(to: border) <= 0.11 }) == true {
                firstColumn += step
            }
            let contentLeft = firstColumn - step / 2
            let contentTop = firstContent - step / 2
            let body = CGRect(x: contentLeft, y: contentTop, width: separator - step / 2 - contentLeft,
                              height: contentBottom - contentTop)
            let bounds = CGRect(x: left - step / 2, y: top - step / 2,
                                width: opener.maxX - left + step / 2, height: panelBottom - top + step / 2)
            guard frame.contains(bounds), !body.isEmpty else { return nil }
            return Panel(bounds: bounds, contentBounds: body,
                         selectedBounds: panelSelection(in: body, scale: height))
        }

        private func panelSelection(in body: CGRect, scale: CGFloat) -> CGRect? {
            let probes = [0.56, 0.70, 0.83, 0.94].map { body.minX + body.width * $0 }
            guard let plain = colour(probes[2], body.maxY - scale * 0.74), luminance(plain) >= 0.69 else { return nil }
            let rows = Array(samples(from: body.minY, through: body.maxY, origin: frame.minY))
            var start = 0
            var bands: [CGRect] = []
            func highlighted(_ y: CGFloat) -> Bool {
                let values = probes.compactMap { colour($0, y) }
                return values.contains { shade in
                    shade.distance(to: plain) >= 0.30
                        && values.lazy.filter { $0.distance(to: shade) <= 0.075 }.prefix(3).count == 3
                }
            }
            for i in 0...rows.count where i == rows.count || !highlighted(rows[i]) {
                defer { start = i + 1 }
                let height = CGFloat(i - start) * step
                guard (scale * 0.40...scale * 0.97).contains(height) else { continue }
                bands.append(CGRect(x: body.minX, y: rows[start] - step / 2, width: body.width, height: height))
            }
            return bands.count == 1 ? bands.first : nil
        }
    }
}
