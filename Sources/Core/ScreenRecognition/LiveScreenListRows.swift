// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Vision

nonisolated enum LiveScreenListRows {
    /// Fast OCR can omit a row when several adjacent selections use the same fill. The existing
    /// captions and two matching divider locations constrain a small reread of the missing row.
    static func recoverMissing(between lines: [LiveScreenDetection.TextLine], in bounds: CGRect,
                               image: CGImage, frame: CGRect, pixels: LiveScreenPixels,
                               attempts: inout Int) -> LiveScreenDetection.TextLine? {
        guard !Task.isCancelled, attempts < 2, lines.count == 2 else { return nil }
        let rows = lines.sorted { $0.rect.midY < $1.rect.midY }
        let upper = rows[0].rect
        let lower = rows[1].rect
        let pitch = (lower.midY - upper.midY) / 2
        let middle = upper.midY + pitch
        let leading = min(upper.minX, lower.minX)
        guard (12...42).contains(pitch), abs(upper.minX - lower.minX) <= 9,
              rows.allSatisfy({ fits($0, leading: leading, pitch: pitch, inside: bounds) }) else { return nil }

        let slack = max(4.5, pitch * 0.19)
        let dividers = [middle - pitch / 2, middle + pitch / 2]
        guard dividers.allSatisfy({ pixels.hasRowDivider(in: bounds, between: $0 - slack, and: $0 + slack) }) else { return nil }

        let left = max(bounds.minX + 3, leading - 8)
        let right = min(bounds.maxX - 3, left + 300)
        let area = CGRect(x: left, y: middle - pitch * 0.43, width: right - left, height: pitch * 0.86)
        guard bounds.contains(area), area.width >= 20,
              let transform = LiveScreenPixelTransform(pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                       points: frame),
              let crop = transform.pixelCrop(forScreenRect: area), crop.width <= 1_200, crop.height <= 144,
              let cropped = image.cropping(to: crop), !Task.isCancelled else { return nil }

        attempts += 1
        // Below this height, Vision can lose the low-density ink in a saturated selection.
        // Use the bitmap reader's contrast normalization and enlargement for the single reread.
        let labels = crop.height < 38
            ? LiveScreenClassicText.read(in: area, pixels: pixels)
            : read(cropped, in: transform.screenRect(forPixels: crop))
        guard labels.count == 1, let recovered = labels.first,
              abs(recovered.rect.midY - middle) <= pitch * 0.22,
              fits(recovered, leading: leading, pitch: pitch, inside: bounds) else { return nil }
        return recovered
    }

    private static func read(_ cropped: CGImage, in screen: CGRect) -> [LiveScreenDetection.TextLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.automaticallyDetectsLanguage = true
        guard (try? VNImageRequestHandler(cgImage: cropped).perform([request])) != nil, !Task.isCancelled,
              let results = request.results else { return [] }
        return results.flatMap { item -> [LiveScreenDetection.TextLine] in
            guard let candidate = item.topCandidates(1).first, candidate.confidence >= 0.35 else { return [] }
            let rect = LiveScreenDetection.screenRect(item.boundingBox, screen)
            return LiveScreenDetection.textLines(candidate, bounds: rect, frame: screen)
        }
    }

    private static func fits(_ row: LiveScreenDetection.TextLine, leading: CGFloat, pitch: CGFloat, inside bounds: CGRect) -> Bool {
        let rect = row.rect
        return bounds.contains(rect) && abs(rect.minX - leading) <= 9 && rect.maxX < bounds.maxX - 12
            && rect.height <= pitch * 0.70 && row.text.count <= 100 && row.text.contains(where: \.isLetter)
            && row.text.split(whereSeparator: \.isWhitespace).count <= 8
    }
}
