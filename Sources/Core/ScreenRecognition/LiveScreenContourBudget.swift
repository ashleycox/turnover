// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics

nonisolated package enum LiveScreenContourBudget {
    enum Scope {
        case window
        case local
    }

    static let standardDimension = 1_024
    private static let windowDimension = 768
    static let texturedDimension = 384

    static func maximumDimension(for image: CGImage, scope: Scope) -> Int {
        let maximum = maximumDimension(for: image)
        return scope == .window ? min(windowDimension, maximum) : maximum
    }

    package static func windowImage(_ image: CGImage, maximumDimension: Int, text: [CGRect]) -> CGImage? {
        let scale = min(1, CGFloat(maximumDimension) / CGFloat(max(image.width, image.height)))
        guard scale < 1 || !text.isEmpty else { return nil }
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let samples = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        for box in text.prefix(256) {
            guard !Task.isCancelled else { return nil }
            suppressText(box, width: width, height: height, samples: samples, bytesPerRow: context.bytesPerRow)
        }
        return context.makeImage()
    }

    private static func suppressText(_ box: CGRect, width: Int, height: Int, samples: UnsafeMutablePointer<UInt8>,
                                     bytesPerRow: Int) {
        let bounds = box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !bounds.isNull, bounds.width * CGFloat(width) >= 32 else { return }
        let left = max(1, Int((bounds.minX * CGFloat(width)).rounded(.down)))
        let right = min(width - 2, Int((bounds.maxX * CGFloat(width)).rounded(.up)))
        let top = max(1, Int(((1 - bounds.maxY) * CGFloat(height)).rounded(.down)))
        let bottom = min(height - 2, Int(((1 - bounds.minY) * CGFloat(height)).rounded(.up)))
        guard left < right, top < bottom else { return }

        // Trace control borders and graphics around the words. Erase a text span only where
        // the adjacent pixels agree on a flat background.
        var darkest: UInt8 = 255
        var lightest: UInt8 = 0
        func uniform(_ first: UInt8, _ second: UInt8) -> Bool {
            darkest = min(darkest, first, second)
            lightest = max(lightest, first, second)
            return lightest - darkest <= 24
        }
        for column in (left - 1)...(right + 1) {
            guard uniform(samples[(top - 1) * bytesPerRow + column], samples[(bottom + 1) * bytesPerRow + column])
            else { return }
        }
        for row in top...bottom {
            guard uniform(samples[row * bytesPerRow + left - 1], samples[row * bytesPerRow + right + 1]) else { return }
        }
        let fill = UInt8((Int(darkest) + Int(lightest)) / 2)
        for row in top...bottom {
            samples.advanced(by: row * bytesPerRow + left).update(repeating: fill, count: right - left + 1)
        }
    }

    package static func maximumDimension(for image: CGImage) -> Int {
        let longestSide = max(image.width, image.height)
        guard longestSide > texturedDimension else { return standardDimension }
        let scale = min(1, 1_536 / CGFloat(longestSide))
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        var gray = [UInt8](repeating: 0, count: width * height)
        let drawn = gray.withUnsafeMutableBytes { samples -> Bool in
            guard let context = CGContext(data: samples.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn, !Task.isCancelled else { return standardDimension }
        // Vision 27.2 took over 30 seconds to trace both polarities of a dithered progress bar
        // on 3 Dec 2026. Give continuous repeating texture a coarser contour pass. Other readers
        // still receive the original frame at its actual scale.
        let dense = hasTexture(gray, width: width, height: height, column: 1, row: width)
            || hasTexture(gray, width: height, height: width, column: width, row: 1)
        return dense ? texturedDimension : standardDimension
    }

    private static func hasTexture(_ samples: [UInt8], width: Int, height: Int, column: Int, row: Int) -> Bool {
        let tileWidth = 64, tileHeight = 16, step = 48, requiredTiles = 5
        guard width >= tileWidth + (requiredTiles - 1) * step, height >= tileHeight else { return false }
        for y in stride(from: 0, through: height - tileHeight, by: 8) {
            if Task.isCancelled { return false }
            var run = 0
            for x in stride(from: 0, through: width - tileWidth, by: step) {
                let origin = x * column + y * row
                if isRepeatingTile(samples, at: origin, column: column, row: row, width: tileWidth, height: tileHeight) {
                    run += 1
                    if run == requiredTiles { return true }
                } else {
                    run = 0
                }
            }
        }
        return false
    }

    private static func isRepeatingTile(_ samples: [UInt8], at origin: Int, column: Int, row: Int,
                                        width: Int, height: Int) -> Bool {
        func contrast(_ shift: Int, vertical: Bool) -> Double {
            let rows = height - (vertical ? shift : 0)
            let columns = width - (vertical ? 0 : shift)
            let offset = shift * (vertical ? row : column)
            var differences = 0
            for y in stride(from: 0, to: rows, by: 3) {
                for x in stride(from: 0, to: columns, by: 3) {
                    let index = origin + y * row + x * column
                    if abs(Int(samples[index]) - Int(samples[index + offset])) >= 32 { differences += 1 }
                }
            }
            return Double(differences) / Double(((rows + 2) / 3) * ((columns + 2) / 3))
        }

        var peak = 0.0
        var peakShift = 1
        let minimumDensity = 0.26
        for shift in 1...4 {
            let horizontal = contrast(shift, vertical: false)
            guard horizontal >= minimumDensity else { continue }
            let density = min(horizontal, contrast(shift, vertical: true))
            if density > peak { (peak, peakShift) = (density, shift) }
        }
        guard peak >= minimumDensity else { return false }
        // A small displacement changes both axes. Returning to the same phase lowers the
        // difference. Dense icons and text seldom have that property over adjacent tiles.
        return (peakShift + 1...12).contains { shift in
            contrast(shift, vertical: false) <= peak * 0.68 && contrast(shift, vertical: true) <= peak * 0.68
        }
    }
}
