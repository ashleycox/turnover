// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Vision

/// Repeated, similarly sized marks can be a toolbar even when their cells have no visible borders.
/// A run is a reason to look more closely. It supplies neither labels nor hit targets.
nonisolated package enum LiveScreenControlRows {
    struct PeripheralLayout {
        var regions: [CGRect] = []
        var marks: [CGRect] = []
    }

    static func peripheralRegions(in image: CGImage, frame: CGRect) -> [CGRect] {
        peripheralLayout(in: image, frame: frame).regions
    }

    static func peripheralLayout(in image: CGImage, frame: CGRect) -> PeripheralLayout {
        guard frame.width >= 640, frame.height >= 420,
              let transform = LiveScreenPixelTransform(
                pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height), points: frame
              ) else { return .init() }
        let layoutScale = min(2, max(1, min(frame.width / 1_440, frame.height / 900)))
        let backingScale = min(CGFloat(image.width) / frame.width, CGFloat(image.height) / frame.height)
        let sideWidth = 100 * layoutScale
        let strips = [
            CGRect(x: frame.minX, y: frame.minY + 105, width: sideWidth, height: frame.height - 105),
            CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: 116 * layoutScale),
            CGRect(x: frame.maxX - sideWidth, y: frame.minY + 105, width: sideWidth, height: frame.height - 105),
        ]
        var layout = PeripheralLayout()
        for strip in strips {
            guard !Task.isCancelled, let crop = transform.pixelCrop(forScreenRect: strip),
                  let source = image.cropping(to: crop) else { continue }
            let bounds = transform.screenRect(forPixels: crop)
            let maximum = 36 * layoutScale
            let native = marks(in: source, bounds: bounds, maximum: maximum)
            publish(native, in: frame, to: &layout)
            // On 4 Dec 2026 a point-resolution replay found toolbar shapes missed in
            // the Retina pass. Use both scales for these narrow strips only.
            if backingScale > 1.38, let resized = atPointResolution(source, bounds: bounds) {
                let normalized = marks(in: resized, bounds: bounds, maximum: maximum)
                publish(normalized, in: frame, to: &layout)
            }
        }
        return layout
    }

    private static func publish(_ marks: [CGRect], in frame: CGRect, to layout: inout PeripheralLayout) {
        guard let area = regions(for: marks, in: frame).first else { return }
        let existing = layout.marks
        layout.marks += marks.lazy.filter { mark in
            area.contains(mark) && !existing.contains { LiveScreenControlFusion.overlaps($0, mark) }
        }.prefix(32)
        if !layout.regions.contains(where: { $0.contains(center(area)) }) { layout.regions.append(area) }
    }

    private static func atPointResolution(_ image: CGImage, bounds: CGRect) -> CGImage? {
        guard !Task.isCancelled, let color = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: max(1, Int(bounds.width.rounded())),
                                      height: max(1, Int(bounds.height.rounded())), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: color, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        return context.makeImage()
    }

    private static func marks(in image: CGImage, bounds: CGRect, maximum: CGFloat) -> [CGRect] {
        let handler = VNImageRequestHandler(cgImage: image)
        var marks: [CGRect] = []
        for darkOnLight in [true, false] {
            guard !Task.isCancelled else { return [] }
            let request = VNDetectContoursRequest()
            request.maximumImageDimension = 768
            request.detectsDarkOnLight = darkOnLight
            request.contrastAdjustment = 1.6
            guard (try? handler.perform([request])) != nil, let contours = request.results?.first else { continue }
            for index in 0..<min(contours.contourCount, 350) {
                guard let contour = try? contours.contour(at: index) else { continue }
                let mark = LiveScreenDetection.screenRect(contour.normalizedPath.boundingBoxOfPath, bounds)
                let small = min(mark.width, mark.height), large = max(mark.width, mark.height)
                guard small >= 7, large <= maximum, large <= 1.9 * small,
                      !marks.contains(where: { $0.insetBy(dx: -3, dy: -3).contains(center(mark)) }) else { continue }
                marks.append(mark)
                if marks.count >= 92 { return marks }
            }
        }
        return marks
    }

    private static func center(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

    package static func regions(for marks: [CGRect], in frame: CGRect) -> [CGRect] {
        let sorted = marks.sorted { $0.minY == $1.minY ? $0.minX < $1.minX : $0.minY < $1.minY }
        var candidates: [(region: CGRect, count: Int)] = []
        for horizontal in [true, false] {
            let along: (CGRect) -> CGFloat = { horizontal ? $0.midX : $0.midY }
            let across: (CGRect) -> CGFloat = { horizontal ? $0.midY : $0.midX }
            for anchor in sorted {
                let size = max(anchor.width, anchor.height)
                let tolerance = max(5, min(size * 0.42, 10))
                let neighbours = sorted.filter { other in
                    let otherSize = max(other.width, other.height)
                    return abs(across(anchor) - across(other)) <= tolerance &&
                        (size * 0.48...size * 2.05).contains(otherSize) &&
                        abs(along(anchor) - along(other)) <= 112
                }.sorted { along($0) < along($1) }
                var run: [CGRect] = []
                for next in neighbours {
                    if let last = run.last {
                        let distance = along(next) - along(last)
                        if distance < max(4, size * 0.58) { continue }
                        if distance > max(44, min(80, size * 3.6)) {
                            if along(last) >= along(anchor) { break }
                            run.removeAll(keepingCapacity: true)
                        }
                    }
                    run.append(next)
                }
                guard run.count >= 3, let first = run.first, let last = run.last,
                      along(first) <= along(anchor), along(last) >= along(anchor),
                      along(last) - along(first) >= 1.8 * size else { continue }
                let bounds = run.reduce(CGRect.null) { $0.union($1) }
                let region = bounds.insetBy(dx: horizontal ? -16 : -32, dy: horizontal ? -32 : -16).intersection(frame)
                guard region.width >= 32, region.height >= 28 else { continue }
                candidates.append((region, run.count))
            }
        }
        let ranked = candidates.sorted { a, b in
            if a.count != b.count { return a.count > b.count }
            if a.region.minY != b.region.minY { return a.region.minY < b.region.minY }
            return a.region.minX < b.region.minX
        }
        var selected: [CGRect] = []
        for (region, _) in ranked {
            let area = region.width * region.height
            guard !selected.contains(where: { other in
                let overlap = other.intersection(region)
                return !overlap.isNull && overlap.width * overlap.height > 0.50 * min(area, other.width * other.height)
            }) else { continue }
            selected.append(region)
            if selected.count == 3 { break }
        }
        return selected
    }
}
