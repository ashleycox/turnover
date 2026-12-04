// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

/// A short menu-bar opener can reveal a much wider menu with icons and shortcuts in their own columns.
/// Require the same enclosure, an isolated caption lane and the visible option rhythm before routing input.
nonisolated enum LiveScreenColumnMenu {
    struct Reading {
        let bounds: CGRect
        let selected: CGRect?
        let options: [LiveScreenDetection.TextLine]
        let muted: Set<Int>
    }

    static func read(below anchor: CGRect, in pixels: LiveScreenPixels, image: CGImage, frame: CGRect) -> Reading? {
        let scan = Scan(pixels: pixels, frame: frame, anchor: anchor)
        guard let bounds = scan.enclosure(), let layout = scan.layout(in: bounds), !Task.isCancelled else { return nil }
        let lines = captions(in: layout.captions, image: image, frame: frame)
        let distances = zip(lines, lines.dropFirst()).map { $1.rect.midY - $0.rect.midY }
        let steps = distances.filter { (anchor.height * 0.58...anchor.height * 1.42).contains($0) }.sorted()
        guard let pitch = layout.selected?.height ?? steps.dropFirst(steps.count / 2).first else { return nil }
        let requiredCoverage = layout.selected == nil ? 0.86 : 0.75
        let minimumRows = layout.selected == nil ? 4 : 3
        guard lines.count >= minimumRows, let first = lines.first, let last = lines.last,
              first.rect.midY - bounds.minY < pitch * 1.52, bounds.maxY - last.rect.midY < pitch * 1.52,
              CGFloat(lines.count) >= (bounds.height / pitch).rounded(.down) * requiredCoverage,
              lines.allSatisfy({ $0.text.contains(where: \.isLetter) && abs($0.rect.minX - first.rect.minX) <= pitch * 0.38 }),
              layout.selected.map({ band in lines.filter { band.contains(centre($0.rect)) }.count == 1 }) ?? true,
              distances.allSatisfy({ distance in
                  let rows = (distance / pitch).rounded()
                  return (1...2).contains(rows) && abs(distance - rows * pitch) <= pitch * 0.26
              }) else { return nil }
        let strengths = lines.enumerated().compactMap { index, line -> (Int, Double)? in
            guard layout.selected?.contains(centre(line.rect)) != true, let strength = scan.ink(in: line.rect, background: layout.plain)
            else { return nil }
            return (index, strength)
        }
        // A separate low-contrast cluster can be visibly unavailable. Do not infer that from the
        // shortcut, an icon, or the reverse-polarity text of the current selection.
        let strong = strengths.filter { $0.1 >= 0.67 }
        let muted = strong.count >= 2 ? Set(strengths.filter { $0.1 <= 0.49 }.map(\.0)) : []
        return Reading(bounds: bounds, selected: layout.selected, options: lines, muted: muted)
    }

    private static func captions(in bounds: CGRect, image: CGImage, frame: CGRect) -> [LiveScreenDetection.TextLine] {
        let buffer = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let transform = LiveScreenPixelTransform(pixels: buffer, points: frame),
              let rect = transform.pixelCrop(forScreenRect: bounds),
              let crop = image.cropping(to: rect) else { return [] }
        let region = transform.screenRect(forPixels: rect)
        // On the 4 Dec 2026 guest captures, interpolation preserved the small antialiased strokes
        // that fast Vision misread at native resolution. Bound the temporary raster independently.
        let scale = min(3, 3 * bounds.height / CGFloat(crop.height), 1_800 / CGFloat(max(crop.width, crop.height)))
        let preparedImage: CGImage
        if scale > 1.15,
           let context = CGContext(data: nil, width: Int((CGFloat(crop.width) * scale).rounded()),
                                   height: Int((CGFloat(crop.height) * scale).rounded()),
                                   bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            context.interpolationQuality = .high
            context.draw(crop, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
            preparedImage = context.makeImage() ?? crop
        } else {
            preparedImage = crop
        }
        let request = VNRecognizeTextRequest()
        // Accurate Vision can block other requests in the app. Keep live menu reads on the fast path.
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = true
        guard (try? VNImageRequestHandler(cgImage: preparedImage).perform([request])) != nil, !Task.isCancelled else { return [] }
        return (request.results ?? []).compactMap { result -> LiveScreenDetection.TextLine? in
            guard let candidate = result.topCandidates(1).first, candidate.confidence >= 0.5 else { return nil }
            let label = LiveScreenDetection.readable(candidate.string)
            let rect = LiveScreenDetection.screenRect(result.boundingBox, region)
            return label.isEmpty ? nil : .init(label, rect)
        }.sorted { $0.rect.midY < $1.rect.midY }
    }

    private static func centre(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

    private struct Scan {
        let pixels: LiveScreenPixels
        let frame: CGRect
        let anchor: CGRect
        var step: CGFloat { pixels.sampleSpacing }
        var unit: CGFloat { anchor.height }
        var reach: CGFloat { max(step * 2, unit * 0.09) }

        func values(_ first: CGFloat, _ last: CGFloat, origin: CGFloat) -> StrideThrough<CGFloat> {
            let start = origin + (ceil((first - origin) / step - 0.5) + 0.5) * step
            return stride(from: start, through: last, by: step)
        }

        func colour(_ x: CGFloat, _ y: CGFloat) -> LiveScreenPixels.Colour? { pixels.colour(at: CGPoint(x: x, y: y)) }

        func side(_ x: CGFloat, y: CGFloat) -> Bool {
            guard let line = colour(x, y), let inner = colour(x + reach, y), let outer = colour(x - reach, y) else { return false }
            return min(line.distance(to: inner), line.distance(to: outer)) >= 0.075
        }

        func enclosure() -> CGRect? {
            guard (12...52).contains(unit), (0.7...4.1).contains(anchor.width / unit),
                  frame.contains(LiveScreenColumnMenu.centre(anchor)) else { return nil }
            let reference = anchor.maxY + unit * 0.62
            let sides = [0.38, 0.62, 0.89].map { anchor.maxY + unit * $0 }
            for left in values(anchor.minX - unit * 0.45, anchor.minX + unit * 0.43, origin: frame.minX) {
                guard sides.allSatisfy({ side(left, y: $0) }) else { continue }
                var top = reference, bottom = reference
                while top > anchor.maxY - unit * 0.5, side(left, y: top - step) { top -= step }
                while bottom < frame.maxY, bottom - top < min(520, unit * 23), side(left, y: bottom + step) { bottom += step }
                guard abs(top - anchor.maxY) <= unit * 0.50, bottom - top >= unit * 2.8 else { continue }
                let height = bottom - top
                let yProbes = [0.04, 0.16, 0.30, 0.47, 0.63, 0.79, 0.92, 0.97].map { top + height * $0 }
                for right in values(left + unit * 3.5, min(frame.maxX - reach, left + unit * 27), origin: frame.minX) {
                    guard yProbes.allSatisfy({ side(right, y: $0) }) else { continue }
                    let width = right - left
                    let columns = [0.16, 0.37, 0.58, 0.79, 0.91].map { left + width * $0 }
                    func horizontal(_ y: CGFloat) -> Bool {
                        guard let rail = colour(columns[1], y) else { return false }
                        return columns.lazy.filter { x in
                            guard let same = colour(x, y), let above = colour(x, y - reach), let below = colour(x, y + reach)
                            else { return false }
                            return rail.distance(to: same) <= 0.08 && min(same.distance(to: above), same.distance(to: below)) >= 0.085
                        }.prefix(4).count == 4
                    }
                    guard let roof = values(top - unit * 0.28, top + unit * 0.22, origin: frame.minY).first(where: horizontal),
                          let floor = values(bottom - unit * 0.22, bottom + unit * 0.28, origin: frame.minY).first(where: horizontal)
                    else { continue }
                    let box = CGRect(x: left - step / 2, y: roof - step / 2, width: width + step, height: floor - roof + step)
                    if frame.contains(box), !box.contains(LiveScreenColumnMenu.centre(anchor)) { return box }
                }
            }
            return nil
        }

        func layout(in box: CGRect) -> (captions: CGRect, selected: CGRect?, plain: LiveScreenPixels.Colour)? {
            let body = box.insetBy(dx: step, dy: step)
            let xs = Array(values(body.minX, body.maxX - step / 2, origin: frame.minX))
            let ys = Array(values(body.minY, body.maxY - step / 2, origin: frame.minY))
            let columns = [0.32, 0.46, 0.60, 0.72, 0.82].map { body.minX + body.width * $0 }
            func shade(_ y: CGFloat) -> LiveScreenPixels.Colour? {
                let colours = columns.compactMap { colour($0, y) }
                return colours.first { fill in colours.lazy.filter { $0.distance(to: fill) < 0.075 }.prefix(3).count == 3 }
            }
            let backdrops = [0.04, 0.12, 0.38, 0.62, 0.83, 0.96].compactMap { shade(body.minY + body.height * $0) }
            guard let plain = backdrops.first(where: { fill in
                backdrops.lazy.filter { $0.distance(to: fill) <= 0.055 }.prefix(4).count == 4
            }) else { return nil }
            let shades = ys.map(shade)
            let bands = runs(in: shades.map { $0.map { $0.distance(to: plain) >= 0.20 } == true })
                .filter { (unit * 0.53...unit * 1.39).contains(CGFloat($0.count) * step) }
            guard bands.count <= 1 else { return nil }
            let highlight = bands.first
            let selected = highlight.map { band in
                CGRect(x: body.minX, y: ys[band.lowerBound] - step / 2,
                       width: body.width, height: CGFloat(band.count) * step)
            }
            let pitch = selected?.height ?? unit
            var counts = [Int](repeating: 0, count: xs.count)
            for (row, y) in ys.enumerated() {
                guard let background = shades[row], highlight?.contains(row) == true || background.distance(to: plain) < 0.058 else { continue }
                for (column, x) in xs.enumerated() where colour(x, y).map({ $0.distance(to: background) >= 0.16 }) == true {
                    counts[column] += 1
                }
            }
            let gutters = runs(in: counts.map { $0 < 2 }).filter { $0.lowerBound > 0 && $0.upperBound < xs.count }
            func span(_ columns: Range<Int>) -> ClosedRange<CGFloat> {
                (xs[columns.lowerBound] - step / 2)...(xs[columns.upperBound - 1] + step / 2)
            }
            let gaps = gutters.map(span)
            guard let gutter = gaps.last(where: {
                $0.lowerBound - body.minX > pitch * 0.24 && $0.upperBound - body.minX <= pitch * 1.82 &&
                    $0.upperBound - $0.lowerBound >= max(2 * step, pitch * 0.11)
            }), let trailing = gaps.filter({
                $0.lowerBound - gutter.upperBound >= pitch * 1.78 && body.maxX - $0.upperBound >= pitch * 0.28 &&
                    $0.upperBound - $0.lowerBound >= pitch * 0.44
            }).max(by: { $0.upperBound - $0.lowerBound < $1.upperBound - $1.lowerBound }) else { return nil }
            let leading = gutter.lowerBound + (gutter.upperBound - gutter.lowerBound) * 0.58
            let trailingEdge = trailing.lowerBound + (trailing.upperBound - trailing.lowerBound) * 0.26
            let captions = CGRect(x: leading, y: body.minY, width: trailingEdge - leading, height: body.height)
            return (captions, selected, plain)
        }

        func ink(in rect: CGRect, background: LiveScreenPixels.Colour) -> Double? {
            var ink: [Double] = []
            for y in values(rect.minY, rect.maxY, origin: frame.minY) {
                for x in values(rect.minX, rect.maxX, origin: frame.minX) {
                    if let delta = colour(x, y)?.distance(to: background), delta >= 0.12 { ink.append(delta) }
                }
            }
            guard ink.count >= 12 else { return nil }
            return ink.sorted()[ink.count * 8 / 10]
        }

        private func runs(in mask: [Bool]) -> [Range<Int>] {
            var result: [Range<Int>] = []
            var start: Int? = nil
            for index in 0...mask.count {
                if index < mask.count, mask[index] {
                    if start == nil { start = index }
                } else if let first = start {
                    result.append(first..<index)
                    start = nil
                }
            }
            return result
        }
    }
}
