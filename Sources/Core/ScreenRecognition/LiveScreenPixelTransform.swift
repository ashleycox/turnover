// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Both spaces start at their top left. The pixel rectangle can be a portion of a padded buffer.
nonisolated package struct LiveScreenPixelTransform: Sendable {
    let pixels: CGRect
    let points: CGRect

    init?(pixels: CGRect, points: CGRect) {
        guard Self.valid(pixels), Self.valid(points) else { return nil }
        self.pixels = pixels
        self.points = points
    }

    package init?(contentRect: CGRect, scaleFactor: CGFloat, contentScale: CGFloat?, bufferSize: CGSize,
                  screenBounds: CGRect) {
        guard Self.valid(contentRect), Self.valid(screenBounds), scaleFactor.isFinite, scaleFactor > 0 else { return nil }
        let buffer = CGRect(origin: .zero, size: bufferSize)
        guard Self.valid(buffer) else { return nil }
        let pixels = contentRect.applying(CGAffineTransform(scaleX: scaleFactor, y: scaleFactor))
        // A fractional pixel may straddle the surface edge. Larger clipping would move the controls.
        guard Self.valid(pixels), buffer.insetBy(dx: -1, dy: -1).contains(pixels) else { return nil }
        if let contentScale {
            guard contentScale.isFinite, contentScale > 0 else { return nil }
            let pixelsPerPoint = scaleFactor * contentScale
            guard abs(screenBounds.width * pixelsPerPoint - pixels.width) <= 2,
                  abs(screenBounds.height * pixelsPerPoint - pixels.height) <= 2 else { return nil }
        } else {
            let fittedHeight = pixels.width * screenBounds.height / screenBounds.width
            let fittedWidth = pixels.height * screenBounds.width / screenBounds.height
            guard min(abs(fittedHeight - pixels.height), abs(fittedWidth - pixels.width)) <= 2 else { return nil }
        }
        self.init(pixels: pixels, points: screenBounds)
    }

    /// Omit partly covered boundary pixels. Keep the unrounded rectangle for the inverse transform.
    package func completePixels(in bufferSize: CGSize) -> CGRect {
        wholePixels.intersection(CGRect(origin: .zero, size: bufferSize))
    }

    private var wholePixels: CGRect {
        let x = pixels.minX.rounded(.up), y = pixels.minY.rounded(.up)
        let width = pixels.maxX.rounded(.down) - x, height = pixels.maxY.rounded(.down) - y
        guard width > 0, height > 0 else { return .null }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    package func screenRect(forPixels rect: CGRect) -> CGRect {
        Self.map(rect, from: pixels, to: points)
    }

    package func pixelCrop(forScreenRect rect: CGRect) -> CGRect? {
        guard Self.valid(rect), points.contains(rect) else { return nil }
        let crop = Self.map(rect, from: points, to: pixels).integral.intersection(wholePixels)
        return crop.isEmpty ? nil : crop
    }

    package static func rectangle(from value: Any?) -> CGRect? {
        if let dictionary = value as? NSDictionary { return CGRect(dictionaryRepresentation: dictionary) }
        return value as? CGRect
    }

    private static func map(_ rect: CGRect, from source: CGRect, to destination: CGRect) -> CGRect {
        let sx = destination.width / source.width, sy = destination.height / source.height
        return CGRect(x: destination.minX + (rect.minX - source.minX) * sx,
                      y: destination.minY + (rect.minY - source.minY) * sy,
                      width: rect.width * sx, height: rect.height * sy)
    }

    private static func valid(_ rect: CGRect) -> Bool {
        rect.size.width > 0 && rect.size.height > 0 && [rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy(\.isFinite)
    }
}
