// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

/// A tooltip supplies a visible description of a control. Pointer input uses separate evidence.
nonisolated package enum LiveScreenTooltipEvidence {
    package typealias Sample = LiveScreenPointerEvidence.Sample

    package struct Reading: Sendable {
        package let text: String
        package let bounds: CGRect
        /// An application-supplied shortcut line. This describes the tooltip only.
        package let shortcut: String?
    }

    private static let step: CGFloat = 3

    static func canRead(_ item: LiveScreenObservation) -> Bool {
        let region = item.glyphBounds ?? item.bounds
        let minimum: CGFloat = item.visualCandidateRole == .popUpButton ? 5 : 8
        return [.image, .button].contains(item.role) &&
            (minimum...70).contains(region.width) && (minimum...70).contains(region.height)
    }

    package static func panel(before: Sample, hovered: Sample, target: CGRect) -> CGRect? {
        guard !Task.isCancelled, before.bounds == hovered.bounds,
              before.image.width == hovered.image.width, before.image.height == hovered.image.height,
              before.bounds.contains(target) else { return nil }
        let region = target.insetBy(dx: -400, dy: -92).intersection(before.bounds)
        guard let old = crop(before, to: region), let new = crop(hovered, to: region),
              let oldPixels = LiveScreenPixels(image: old.image, frame: old.bounds),
              let newPixels = LiveScreenPixels(image: new.image, frame: new.bounds) else { return nil }
        let columns = Int(region.width / step), rows = Int(region.height / step)
        guard columns > 0, rows > 0 else { return nil }
        let cell = target.insetBy(dx: -5, dy: -5)
        func point(_ index: Int) -> CGPoint {
            CGPoint(x: region.minX + (CGFloat(index % columns) + 0.5) * step,
                    y: region.minY + (CGFloat(index / columns) + 0.5) * step)
        }
        var changed = (0..<(columns * rows)).map { index in
            let position = point(index)
            guard !cell.contains(position), let before = oldPixels.colour(at: position),
                  let after = newPixels.colour(at: position) else { return false }
            return before.distance(to: after) >= 0.10
        }
        guard changed.lazy.filter({ $0 }).prefix(changed.count / 2).count < changed.count / 2 else { return nil }

        var candidates: [CGRect] = []
        var compactCandidates: [CGRect] = []
        for origin in changed.indices where changed[origin] {
            guard !Task.isCancelled else { return nil }
            var pending = [origin]
            changed[origin] = false
            var cursor = 0
            var extent = CGRect.null
            while cursor < pending.count {
                let index = pending[cursor]
                cursor += 1
                let center = point(index)
                extent = extent.union(CGRect(x: center.x - step / 2, y: center.y - step / 2, width: step, height: step))
                for other in [index - 1, index + 1, index - columns, index + columns] {
                    guard changed.indices.contains(other),
                          abs(index % columns - other % columns) <= 1, changed[other] else { continue }
                    changed[other] = false
                    pending.append(other)
                }
            }
            guard (18...460).contains(extent.width), (12...80).contains(extent.height),
                  extent.width >= extent.height * 1.2,
                  CGFloat(pending.count) * step * step >= extent.width * extent.height * 0.36,
                  nearTip(extent, target: target), flatBacking(extent, pixels: newPixels) else { continue }
            if extent.width >= 27 {
                candidates.append(extent)
            } else {
                compactCandidates.append(extent)
            }
        }
        if candidates.isEmpty, compactCandidates.count == 1 {
            // A short caption can occupy less than 27 points. Nearby small changes
            // should never interfere with detecting a regular tooltip.
            candidates = compactCandidates
        }
        let pieces = candidates.sorted { $0.minX < $1.minX }
        guard pieces.count <= 3, var panel = pieces.first else { return nil }
        for piece in pieces.dropFirst() {
            // Some of a tooltip can cover pixels that already have the same background.
            // Join the side-by-side pieces only when the area between them has that backing.
            let seam = CGRect(x: panel.maxX - step, y: max(panel.minY, piece.minY),
                              width: piece.minX - panel.maxX + step * 2,
                              height: min(panel.maxY, piece.maxY) - max(panel.minY, piece.minY))
            let joined = panel.union(piece)
            guard (0...42).contains(seam.width), seam.height >= min(panel.height, piece.height) * 0.75,
                  joined.width <= 460, flatBacking(seam, pixels: newPixels), flatBacking(joined, pixels: newPixels) else { return nil }
            panel = joined
        }
        return panel.insetBy(dx: -3, dy: -3).intersection(before.bounds)
    }

    package static func read(before: Sample, hovered: Sample, target: CGRect) -> Reading? {
        guard let bounds = panel(before: before, hovered: hovered, target: target),
              let new = crop(hovered, to: bounds), let old = crop(before, to: bounds) else { return nil }
        let text = lines(in: new)
        guard let label = text.first, shortcut(in: label) == nil,
              (2...120).contains(label.count), !lines(in: old).contains(label) else { return nil }
        let shortcuts = text.dropFirst().compactMap(shortcut(in:))
        return Reading(text: label, bounds: bounds, shortcut: shortcuts.count == 1 ? shortcuts[0] : nil)
    }

    private static func shortcut(in line: String) -> String? {
        let parts = line.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "shortcut" else { return nil }
        let value = parts[1].trimmingCharacters(in: .whitespaces)
        return value.isEmpty || value.count > 40 ? nil : value
    }

    /// Use the early pointer-on frames, before a later tooltip can cover the cell's margin.
    package static func verifiesButton(before: Sample, hovered: Sample, departed: Sample, reentered: Sample,
                                        target: CGRect, allowsInk: Bool) -> Bool {
        switch LiveScreenPointerEvidence.assess(before: before, hovered: hovered, target: target) {
        case .verified(.rectangle):
            return LiveScreenPointerEvidence.assess(before: departed, hovered: reentered, target: target) == .verified(.rectangle)
        case .needsReversal(let response):
            guard response != .ink || allowsInk else { return false }
            return LiveScreenPointerEvidence.repeats(before: before, hovered: hovered, departed: departed,
                                                     reentered: reentered, target: target, response: response) == .verified(response)
        default: return false
        }
    }

    private static func nearTip(_ tip: CGRect, target: CGRect) -> Bool {
        let dx = max(0, tip.minX - target.maxX, target.minX - tip.maxX)
        let dy = max(0, tip.minY - target.maxY, target.minY - tip.maxY)
        let shared = tip.intersection(target)
        return dx <= 52 && dy <= 58 && (shared.isNull || shared.width * shared.height <= target.width * target.height * 0.20)
    }

    private static func flatBacking(_ bounds: CGRect, pixels: LiveScreenPixels) -> Bool {
        let samples: [LiveScreenPixels.Colour] = [0.16, 0.35, 0.65, 0.84].flatMap { y in
            [0.04, 0.22, 0.5, 0.78, 0.96].compactMap { x in
                pixels.colour(at: CGPoint(x: bounds.minX + bounds.width * x, y: bounds.minY + bounds.height * y))
            }
        }
        return samples.count == 20 && samples.contains { base in
            samples.lazy.filter { $0.distance(to: base) <= 0.085 }.prefix(12).count == 12
        }
    }

    private static func crop(_ sample: Sample, to bounds: CGRect) -> Sample? {
        guard let mapping = LiveScreenPixelTransform(pixels: CGRect(x: 0, y: 0, width: sample.image.width, height: sample.image.height),
                                                     points: sample.bounds),
              let rect = mapping.pixelCrop(forScreenRect: bounds), let image = sample.image.cropping(to: rect) else { return nil }
        return Sample(image: image, bounds: mapping.screenRect(forPixels: rect))
    }

    private static func lines(in sample: Sample) -> [String] {
        guard !Task.isCancelled else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.automaticallyDetectsLanguage = true
        let image = preparedForOCR(sample)
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil, !Task.isCancelled else { return [] }
        return (request.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }.compactMap {
            guard let best = $0.topCandidates(1).first, best.confidence >= 0.4 else { return nil }
            let label = LiveScreenDetection.readable(best.string)
            return label.lazy.filter(\.isLetter).prefix(2).count == 2 ? label : nil
        }
    }

    private static func preparedForOCR(_ sample: Sample) -> CGImage {
        let image = sample.image
        let density = CGFloat(image.height) / sample.bounds.height
        // Captured guest displays can provide only one pixel per point. Increasing
        // the size of a small crop helps Vision find those captions.
        guard density < 1.8 else { return image }
        let scale = min(3, 2.5 / density, 1_200 / CGFloat(image.width))
        guard scale > 1 else { return image }
        let width = Int((CGFloat(image.width) * scale).rounded())
        let height = Int((CGFloat(image.height) * scale).rounded())
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }
}
