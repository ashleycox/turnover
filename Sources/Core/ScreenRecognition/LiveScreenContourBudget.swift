// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics

nonisolated package enum LiveScreenContourBudget {
    static let standardDimension = 1_024
    static let texturedDimension = 384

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
