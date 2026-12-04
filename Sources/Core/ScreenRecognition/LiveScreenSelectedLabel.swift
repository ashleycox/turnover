// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

/// Rereads a short prefix only when the already-verified highlight has more ink
/// in the same caption. The text does not determine selection or hit geometry.
nonisolated enum LiveScreenSelectedLabel {
    static func reread(_ prefix: String, bounds: CGRect, band: CGRect, background: LiveScreenPixels.Colour,
                       pixels: LiveScreenPixels, frame: CGRect) -> String? {
        let step = pixels.sampleSpacing
        let cell = bounds.width / CGFloat(max(1, prefix.count)) / step
        guard !Task.isCancelled, (2...3).contains(prefix.count), prefix.allSatisfy(\.isLetter),
              (5...22).contains(bounds.height / step), (3...16).contains(cell) else { return nil }

        let left = Int(((bounds.minX - frame.minX) / step).rounded())
        let middle = Int((bounds.midY - frame.minY) / step)
        let columns = min(256, Int((band.maxX - frame.minX) / step) - left)
        guard columns > Int(cell * 4) else { return nil }
        func colour(_ x: Int, _ y: Int) -> LiveScreenPixels.Colour? {
            pixels.colour(at: CGPoint(x: frame.minX + (CGFloat(x) + 0.5) * step,
                                      y: frame.minY + (CGFloat(y) + 0.5) * step))
        }
        // Measure the interior in source pixels so a sliver of the next row
        // or the border of the highlight cannot become an OCR stroke.
        let probes = [0.36, 0.61, 0.84].map { Int((band.minX + band.width * $0 - frame.minX) / step) }
        func highlighted(_ y: Int) -> Bool {
            probes.lazy.filter { colour($0, y).map { $0.distance(to: background) < 0.09 } == true }.prefix(2).count == 2
        }
        guard highlighted(middle) else { return nil }
        var top = middle, bottom = middle + 1
        while middle - top < 27, highlighted(top - 1) { top -= 1 }
        while bottom - middle < 27, highlighted(bottom) { bottom += 1 }
        let rows = bottom - top
        guard (7...28).contains(rows) else { return nil }

        var raster = [UInt8](repeating: 255, count: columns * rows)
        var counts = [Int](repeating: 0, count: columns)
        for y in 0..<rows {
            for x in 0..<columns {
                guard colour(left + x, top + y).map({ $0.distance(to: background) >= 0.215 }) == true else { continue }
                raster[y * columns + x] = 0
                counts[x] += 1
            }
        }
        let occupied = counts.indices.filter { counts[$0] >= 2 }
        let separator = max(14, Int((cell * 2.6).rounded(.up)))
        guard let first = occupied.first, first <= Int(cell * 0.75),
              let last = occupied.last else { return nil }
        let end = zip(occupied, occupied.dropFirst()).first { $1 - $0 >= separator }?.0 ?? last
        guard CGFloat(end + 1) >= bounds.width / step + cell * 1.45,
              end < columns - max(2, Int(cell)) else { return nil }

        let width = end + 18, height = rows + 12
        var padded = [UInt8](repeating: 255, count: width * height)
        for y in 0..<rows {
            let start = (y + 6) * width + 8
            padded.replaceSubrange(start..<(start + end + 2),
                                   with: raster[(y * columns)..<(y * columns + end + 2)])
        }
        guard let provider = CGDataProvider(data: Data(padded) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                  bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              !Task.isCancelled else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.automaticallyDetectsLanguage = true
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil, !Task.isCancelled,
              let results = request.results, results.count == 1, let result = results.first,
              let candidate = result.topCandidates(1).first, candidate.confidence >= 0.35 else { return nil }
        let text = LiveScreenDetection.readable(candidate.string)
        guard (prefix.count + 2...60).contains(text.count),
              text.lowercased().hasPrefix(prefix.lowercased()),
              result.boundingBox.minX * CGFloat(width) <= 8 + cell * 0.75 else { return nil }
        return text
    }
}
