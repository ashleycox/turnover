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
        // A coarse contour pass over a busy viewport can reduce the whole window to 384 pixels.
        // Keep the top and side strips at useful detail without tracing the viewport itself again.
        let strips = [
            CGRect(x: frame.minX, y: frame.minY + 105, width: 100, height: frame.height - 105),
            CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: 116),
            CGRect(x: frame.maxX - 100, y: frame.minY + 105, width: 100, height: frame.height - 105),
        ]
        var result = PeripheralLayout()
        for strip in strips {
            guard !Task.isCancelled, let pixels = transform.pixelCrop(forScreenRect: strip),
                  let crop = image.cropping(to: pixels) else { continue }
            let handler = VNImageRequestHandler(cgImage: crop)
            var marks: [CGRect] = []
            let bounds = transform.screenRect(forPixels: pixels)
            for darkOnLight in [true, false] {
                let request = VNDetectContoursRequest()
                request.maximumImageDimension = 768
                request.detectsDarkOnLight = darkOnLight
                request.contrastAdjustment = 1.6
                guard (try? handler.perform([request])) != nil, let contours = request.results?.first else { continue }
                for index in 0..<min(contours.contourCount, 350) {
                    guard let contour = try? contours.contour(at: index) else { continue }
                    let mark = LiveScreenDetection.screenRect(contour.normalizedPath.boundingBoxOfPath, bounds)
                    let small = min(mark.width, mark.height), large = max(mark.width, mark.height)
                    guard small >= 7, large <= 36, large <= 1.9 * small,
                          !marks.contains(where: { $0.insetBy(dx: -3, dy: -3).contains(CGPoint(x: mark.midX, y: mark.midY)) })
                    else { continue }
                    marks.append(mark)
                    if marks.count == 92 { break }
                }
            }
            guard let area = regions(for: marks, in: frame).first else { continue }
            result.regions.append(area)
            result.marks.append(contentsOf: marks.lazy.filter { area.contains($0) }.prefix(32))
        }
        return result
    }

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
