// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Changes the units used to measure the capture without resampling it or moving its on-screen targets.
nonisolated package struct LiveScreenMeasurement: Sendable {
    let toAnalysis: CGAffineTransform
    let toScreen: CGAffineTransform
    let scale: CGFloat

    package init(scale: CGFloat, origin: CGPoint) {
        self.scale = scale
        let rate = 1 / scale
        toAnalysis = scale == 1 ? .identity
            : CGAffineTransform(a: rate, b: 0, c: 0, d: rate, tx: -origin.x * rate, ty: -origin.y * rate)
        toScreen = toAnalysis.inverted()
    }

    func analysis(_ frame: LiveScreenFrame) -> LiveScreenFrame {
        // Keep the original window and timestamp for same-window checks. Only the image's measuring grid changes.
        .init(image: frame.image, imageBounds: frame.imageBounds.applying(toAnalysis), window: frame.window,
              dirty: frame.dirty.map { $0.applying(toAnalysis) }, receivedAt: frame.receivedAt,
              sequence: frame.sequence, streamSize: frame.streamSize)
    }

    package func analysis(_ item: LiveScreenObservation) -> LiveScreenObservation {
        item.projecting(toAnalysis, measurementScale: 1)
    }

    package func screen(_ item: LiveScreenObservation) -> LiveScreenObservation {
        item.projecting(toScreen, measurementScale: scale)
    }
}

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

    /// Preserve the backing pixels needed by small controls while bounding each
    /// live buffer to approximately the pixel area of a UHD video frame.
    package static func captureSize(for points: CGSize, scale: CGFloat) -> CGSize {
        guard valid(CGRect(origin: .zero, size: points)), scale.isFinite, scale > 0 else {
            return CGSize(width: 1, height: 1)
        }
        let ratio = min(scale, 4096 / max(points.width, points.height),
                        sqrt((3840.0 * 2160.0) / (points.width * points.height)))
        return CGSize(width: max(1, (points.width * ratio).rounded(.down)),
                      height: max(1, (points.height * ratio).rounded(.down)))
    }

    /// A broad clear strip next to a solid pane can indicate that ScreenCaptureKit
    /// fitted another window into the requested surface. Ignore clear corners.
    package static func hasTransparentPadding(in image: CGImage) -> Bool {
        guard [.first, .last, .premultipliedFirst, .premultipliedLast].contains(image.alphaInfo) else { return false }
        let side = 8
        var mask = [UInt8](repeating: 0, count: side * side * 4)
        let rendered = mask.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: side, height: side,
                                          bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                              | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard rendered else { return false }
        for horizontal in [true, false] {
            func stripe(_ index: Int) -> [UInt8] {
                (1..<(side - 1)).map { offset in
                    let pixel = horizontal ? index * side + offset : offset * side + index
                    return mask[pixel * 4 + 3]
                }
            }
            if [0, 1].allSatisfy({ stripe($0).allSatisfy { $0 < 12 } }),
               [4, 5].allSatisfy({ stripe($0).filter { $0 >= 230 }.count >= 5 }) { return true }
            if [6, 7].allSatisfy({ stripe($0).allSatisfy { $0 < 12 } }),
               [2, 3].allSatisfy({ stripe($0).filter { $0 >= 230 }.count >= 5 }) { return true }
        }
        return false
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
