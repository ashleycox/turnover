// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

/// Reads already located bitmap text, normalising each scan line against its own
/// backing so a selected row and its unselected neighbours use the same OCR polarity.
nonisolated enum LiveScreenClassicText {
    private struct Raster {
        let image: CGImage
        let bounds: CGRect

        var size: CGSize { CGSize(width: image.width, height: image.height) }
    }

    static func readRows(in area: CGRect, selected: CGRect?, pixels: LiveScreenPixels) -> [LiveScreenDetection.TextLine] {
        func menuRaster(in bounds: CGRect) -> Raster? {
            // Keep the source sampling grid for menu captions. The raster discards
            // the blank columns before sending a row to Vision.
            let step = pixels.sampleSpacing
            let reduction = max(1, bounds.width / (1200 * step), bounds.height / (410 * step))
            return raster(in: bounds, pixels: pixels, reduction: reduction, columnLimit: 1200)
        }
        func readBody() -> [LiveScreenDetection.TextLine] {
            guard let whole = menuRaster(in: area) else { return [] }
            return recognize([whole], correction: true)
        }
        guard let selected, selected.height >= pixels.sampleSpacing * 7, area.contains(selected) else {
            return readBody()
        }
        // A measured highlight supplies the row pitch. Read complete strips separately so Vision
        // does not join captions across the highlight or mistake guest bitmap spacing for columns.
        let pitch = selected.height
        let offset = ((selected.minY - area.minY + pixels.sampleSpacing / 2) / pitch).rounded(.down)
        let start = max(area.minY, selected.minY - offset * pitch)
        let end = min(area.maxY, start + pitch * 24)
        let strips = stride(from: start, through: end - pitch + pixels.sampleSpacing / 2, by: pitch).compactMap { y in
            let row = CGRect(x: area.minX, y: y, width: area.width, height: pitch).intersection(area)
            return menuRaster(in: row)
        }
        let rows = recognize(strips, correction: true)
        return rows.count >= 2 ? rows : readBody()
    }

    static func read(in area: CGRect, pixels: LiveScreenPixels) -> [LiveScreenDetection.TextLine] {
        guard let strip = raster(in: area, pixels: pixels) else { return [] }
        return recognize([strip], correction: true)
    }

    static func readPreservingShades(in area: CGRect, pixels: LiveScreenPixels) -> [LiveScreenDetection.TextLine] {
        guard let strip = raster(in: area, pixels: pixels, preserveShades: true, trimHeight: true) else { return [] }
        return recognize([strip], correction: true)
    }

    static func readStrips(in areas: [CGRect], pixels: LiveScreenPixels) -> [LiveScreenDetection.TextLine] {
        let strips = areas.compactMap { raster(in: $0, pixels: pixels) }
        guard strips.count == areas.count else { return [] }
        return recognize(strips, correction: true)
    }

    struct ValueReading {
        let text: String
        let inkBounds: CGRect?
    }

    static func value(in area: CGRect, focused: Bool, pixels: LiveScreenPixels) -> String? {
        valueReading(in: area, focused: focused, pixels: pixels)?.text
    }

    static func valueReading(in area: CGRect, focused: Bool, pixels: LiveScreenPixels) -> ValueReading? {
        let margin = focused ? pixels.sampleSpacing : 0
        let inner = area.insetBy(dx: margin, dy: margin)
        func label(_ readings: [LiveScreenDetection.TextLine]) -> ValueReading? {
            let value = readings.sorted(by: { $0.rect.minX < $1.rect.minX }).map(\.text).joined(separator: " ")
            guard (1...120).contains(value.count), !value.contains("....") else { return nil }
            return .init(text: value, inkBounds: readings.count == 1 ? readings.first?.rect : nil)
        }
        func readValue(reduction: CGFloat) -> ValueReading? {
            guard let strip = raster(in: inner, pixels: pixels, preserveShades: !focused,
                                     trimHeight: true, reduction: reduction) else { return nil }
            return label(recognize([strip], correction: true))
        }
        if let value = readValue(reduction: 1) { return value }
        // At high backing density, a scaled guest can duplicate each low-resolution stroke
        // across two pixels. Reread once at the coarser grid if the native strip did not resolve.
        if focused, inner.height / pixels.sampleSpacing >= 22, let value = readValue(reduction: 2) { return value }
        return label(read(in: inner, pixels: pixels))
    }

    private static func raster(in area: CGRect, pixels: LiveScreenPixels,
                               preserveShades: Bool = false, trimHeight: Bool = false, reduction: CGFloat = 1,
                               columnLimit: Int = 560) -> Raster? {
        let step = pixels.sampleSpacing * reduction
        let columns = Int((area.width / step).rounded(.down))
        let rows = Int((area.height / step).rounded(.down))
        guard !Task.isCancelled, (6...columnLimit).contains(columns), (6...420).contains(rows) else { return nil }

        var raster = [UInt8](repeating: 255, count: rows * columns)
        for y in 0..<rows {
            let cy = area.minY + (CGFloat(y) + 0.5) * step
            func colour(at column: Int) -> LiveScreenPixels.Colour? {
                pixels.colour(at: CGPoint(x: area.minX + (CGFloat(column) + 0.5) * step, y: cy))
            }
            let samples = [0.05, 0.27, 0.54, 0.75, 0.94].compactMap { colour(at: Int(CGFloat(columns - 1) * $0)) }
            guard let backing = samples.first(where: { value in
                samples.lazy.filter { $0.distance(to: value) <= 0.09 }.prefix(3).count >= 3
            }) else { continue }
            for x in 0..<columns {
                guard let value = colour(at: x) else { continue }
                let contrast = value.distance(to: backing)
                if preserveShades {
                    raster[y * columns + x] = UInt8(255 * (1 - min(1, contrast)))
                } else if contrast >= 0.29 {
                    raster[y * columns + x] = 0
                }
            }
        }
        // Exclude empty horizontal margins before padding. The original extent remains
        // available for mapping the recognized words back to the capture.
        let ink = (0..<columns).filter { x in (0..<rows).contains { raster[$0 * columns + x] <= 180 } }
        guard let leading = ink.first, let trailing = ink.last, trailing - leading >= 3 else { return nil }
        let first = max(0, leading - 1), last = min(columns - 1, trailing + 1)
        let croppedWidth = last - first + 1
        let inkRows = (0..<rows).filter { y in (first...last).contains { raster[y * columns + $0] <= 180 } }
        let top = trimHeight ? (inkRows.first ?? 0) : 0
        let bottom = trimHeight ? (inkRows.last ?? rows - 1) : rows - 1
        let croppedHeight = bottom - top + 1
        guard croppedHeight >= 5 else { return nil }
        var strip: [UInt8] = []
        strip.reserveCapacity(croppedWidth * croppedHeight)
        for y in top...bottom { strip += raster[(y * columns + first)...(y * columns + last)] }
        let scale = 3
        let padding = preserveShades ? 16 : 8
        let width = croppedWidth * scale + 2 * padding
        let height = croppedHeight * scale + 2 * padding
        // Match the bilinear bitmap scaling used in the offline replay. CGContext's low
        // interpolation changed thin strokes into other letters on the same guest captures.
        func samples(_ count: Int) -> [(Int, Int, Int)] {
            (0..<(count * scale)).map { output in
                let coordinate = max(0, min((count - 1) * scale, output - (scale - 1) / 2))
                let base = coordinate / scale
                return (base, min(base + 1, count - 1), coordinate % scale)
            }
        }
        let xs = samples(croppedWidth), ys = samples(croppedHeight)
        var enlarged = [UInt8](repeating: 255, count: width * height)
        for (y, (above, below, vy)) in ys.enumerated() {
            let row = (y + padding) * width + padding
            for (x, (left, right, vx)) in xs.enumerated() {
                let upperLeft = Int(strip[above * croppedWidth + left])
                let upperRight = Int(strip[above * croppedWidth + right])
                let bottomLeft = Int(strip[below * croppedWidth + left])
                let bottomRight = Int(strip[below * croppedWidth + right])
                let top = upperLeft * (scale - vx) + upperRight * vx
                let bottom = bottomLeft * (scale - vx) + bottomRight * vx
                let value = top * (scale - vy) + bottom * vy
                enlarged[row + x] = UInt8((value + 4) / (scale * scale))
            }
        }
        guard let provider = CGDataProvider(data: Data(enlarged) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                  bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              !Task.isCancelled else { return nil }
        let outputStep = step / CGFloat(scale)
        let extent = CGRect(x: area.minX + CGFloat(first) * step - CGFloat(padding) * outputStep,
                            y: area.minY + CGFloat(top) * step - CGFloat(padding) * outputStep,
                            width: CGFloat(width) * outputStep, height: CGFloat(height) * outputStep)
        return Raster(image: image, bounds: extent)
    }

    private static func recognize(_ strips: [Raster], correction: Bool) -> [LiveScreenDetection.TextLine] {
        guard !Task.isCancelled, let first = strips.first else { return [] }
        var tiles = [CGRect(origin: .zero, size: first.size)]
        let image: CGImage
        if strips.count == 1 {
            image = first.image
        } else {
            for strip in strips.dropFirst() {
                tiles.append(CGRect(origin: CGPoint(x: 0, y: tiles.last!.maxY), size: strip.size))
            }
            let height = Int(tiles.last!.maxY)
            guard let width = strips.map(\.image.width).max(),
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return [] }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            for (tile, strip) in zip(tiles, strips) {
                context.draw(strip.image, in: CGRect(x: 0, y: CGFloat(height) - tile.maxY, width: tile.width, height: tile.height))
            }
            guard let combined = context.makeImage() else { return [] }
            image = combined
        }
        let request = VNRecognizeTextRequest()
        // Accurate Vision startup can serialize unrelated requests in this process on macOS 27.2.1.
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = correction
        request.automaticallyDetectsLanguage = true
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil, !Task.isCancelled else { return [] }
        let imageBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        return (request.results ?? []).compactMap { result in
            guard let candidate = result.topCandidates(1).first, candidate.confidence >= 0.30 else { return nil }
            let name = LiveScreenDetection.readable(candidate.string)
            guard name.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
            let observed = LiveScreenDetection.screenRect(result.boundingBox, imageBounds)
            guard let index = tiles.firstIndex(where: { $0.contains(CGPoint(x: observed.midX, y: observed.midY)) }) else { return nil }
            let tile = tiles[index], extent = strips[index].bounds
            let factor = extent.width / tile.width
            let local = observed.offsetBy(dx: -tile.minX, dy: -tile.minY)
            let bounds = local.applying(CGAffineTransform(scaleX: factor, y: factor)).offsetBy(dx: extent.minX, dy: extent.minY)
            return .init(name, bounds)
        }.sorted { $0.rect.midY < $1.rect.midY }
    }
}
