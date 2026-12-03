// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

nonisolated enum LiveScreenClassicFields {
    struct Match {
        let observation: LiveScreenObservation
        let consumedText: Set<Int>
    }

    static func detect(lines: [LiveScreenDetection.TextLine], contours: [LiveScreenDetection.Contour],
                       pixels: LiveScreenPixels, frame: CGRect, image: CGImage) -> [Match] {
        guard let transform = LiveScreenPixelTransform(pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                       points: frame) else { return [] }
        var matches: [Match] = []
        for contour in contours.prefix(300) {
            guard !Task.isCancelled else { return [] }
            let box = contour.rect
            let h = box.height
            guard (12...47).contains(h), box.width >= h * 6,
                  !matches.contains(where: { $0.observation.bounds.intersects(box) }), recessed(box, pixels: pixels) else { continue }
            let caption = CGRect(x: box.minX - h * 2.72, y: box.minY + h * 0.05, width: h * 2.60, height: h * 0.78)
                .intersection(frame)
            let captionLines = lines.indices.filter { caption.contains(centre(of: lines[$0].rect)) }
            guard let label = readText(in: caption, image: image, transform: transform).flatMap(fieldLabel)
                    ?? captionLines.lazy.compactMap({ fieldLabel(lines[$0].text) }).first else { continue }
            let content = box.insetBy(dx: h * 0.11, dy: h * 0.13)
            let contentLines = lines.indices.filter { content.contains(centre(of: lines[$0].rect)) }
            let visible = inspectText(in: content, fieldHeight: h, pixels: pixels)
            let rawValue = visible.area.flatMap { readText(in: $0, image: image, transform: transform, padding: 6) }
            let value = rawValue.flatMap { $0.contains(where: { $0.isLetter || $0.isNumber }) ? LiveScreenValue.text($0) : nil }
            let evidence = captionLines.reduce(box) { $0.union(lines[$1].rect) }
            matches.append(Match(observation: LiveScreenObservation(role: .editableText, label: label, bounds: box,
                                                                    hitRect: box, state: .init(isFocused: visible.caret ? true : nil),
                                                                    value: value, evidenceRect: evidence),
                                 consumedText: Set(captionLines + contentLines)))
            if matches.count >= 8 { break }
        }
        return matches
    }

    static func isCaptionBand(_ box: CGRect, contours: [LiveScreenDetection.Contour], pixels: LiveScreenPixels) -> Bool {
        guard box.width >= box.height * 12, contours.contains(where: { candidate in
            let panel = candidate.rect
            return panel.height >= box.height * 6 && panel.contains(centre(of: box))
                && abs(box.minY - panel.minY) <= box.height * 0.35
                && abs(box.minX - panel.minX) <= box.height * 0.4
                && abs(box.maxX - panel.maxX) <= box.height * 0.4
        }) else { return false }
        let backing = [0.58, 0.76, 0.89].compactMap { x in
            pixels.colour(at: CGPoint(x: box.minX + box.width * x, y: box.midY))
        }
        return backing.count == 3 && backing.allSatisfy { $0.chroma >= 0.35 && $0.distance(to: backing[0]) <= 0.08 }
    }

    private static func recessed(_ box: CGRect, pixels: LiveScreenPixels) -> Bool {
        let h = box.height
        let outside = h * 0.17
        let exterior = [CGPoint(x: box.midX, y: box.minY - outside), CGPoint(x: box.midX, y: box.maxY + outside),
                        CGPoint(x: box.minX - outside, y: box.midY), CGPoint(x: box.maxX + outside, y: box.midY)]
            .compactMap { pixels.colour(at: $0) }
        guard exterior.count == 4, let panel = exterior.first, panel.chroma <= 0.12,
              exterior.allSatisfy({ $0.distance(to: panel) <= 0.07 }) else { return false }
        let background = luminance(panel)
        func edges(dark: CGPoint, light: CGPoint, dx: CGFloat, dy: CGFloat) -> Bool {
            let offsets = [-1.0, -0.5, 0.0, 0.5, 1.0, 1.5]
            func rail(_ point: CGPoint) -> [Double] {
                offsets.compactMap { offset in
                    pixels.colour(at: CGPoint(x: point.x + offset * dx, y: point.y + offset * dy)).map(luminance)
                }
            }
            return rail(dark).contains { $0 < background - 0.25 } && rail(light).contains { $0 > background + 0.11 }
        }
        return [0.28, 0.56, 0.81].allSatisfy { fraction in
            let x = box.minX + box.width * fraction
            let y = box.minY + box.height * fraction
            let center = pixels.colour(at: CGPoint(x: x, y: box.minY + h * 0.82))
            return center.map { $0.chroma <= 0.09 && luminance($0) > background + 0.12 } == true
                && edges(dark: CGPoint(x: x, y: box.minY), light: CGPoint(x: x, y: box.maxY), dx: 0, dy: h / 21)
                && edges(dark: CGPoint(x: box.minX, y: y), light: CGPoint(x: box.maxX, y: y), dx: h / 21, dy: 0)
        }
    }

    private static func fieldLabel(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let suffix = text.last, ":.'".contains(suffix) else { return nil }
        let label = text.trimmingCharacters(in: .punctuationCharacters).trimmingCharacters(in: .whitespaces)
        guard (2...36).contains(label.count), label.first?.isLetter == true else { return nil }
        return label
    }

    private static func inspectText(in rect: CGRect, fieldHeight h: CGFloat,
                                    pixels: LiveScreenPixels) -> (area: CGRect?, caret: Bool) {
        let step = h / 35
        var ink: [(x: CGFloat, top: CGFloat, bottom: CGFloat)] = []
        for x in stride(from: rect.minX, to: min(rect.maxX, rect.minX + h * 12), by: step) {
            let dark = stride(from: rect.minY, to: rect.maxY, by: step).filter { y in
                pixels.colour(at: CGPoint(x: x, y: y)).map { luminance($0) < 0.60 } == true
            }
            if let top = dark.first, let bottom = dark.last { ink.append((x, top, bottom)) }
        }
        guard let last = ink.last, let first = ink.first else { return (nil, false) }
        var end = min(rect.maxX, last.x + h / 7)
        var caret = false
        // A lit insertion caret can overlap the last character in a guest capture. Its thin row at
        // the end of the ink extends above and below its neighbours (Windows 98, 3 Dec 2026).
        let terminal = ink.filter { $0.x >= last.x - h * 0.12 && $0.bottom - $0.top >= h * 0.50 }
        if let stroke = terminal.first, last.x - stroke.x <= h * 0.10 {
            let earlier = ink.filter { $0.x < stroke.x - h * 0.16 }
            if let top = earlier.map(\.top).min(), let bottom = earlier.map(\.bottom).max() {
                caret = stroke.top + step < top && stroke.bottom - step > bottom
            } else {
                caret = last.x - first.x <= h * 0.10 && stroke.x - rect.minX <= h * 0.16
            }
            // The crop rounds outward to captured pixels. End at the preceding sample so it
            // cannot put the caret's first column back beside the last character.
            if caret { end = stroke.x - step }
        }
        let width = end - rect.minX
        guard width >= h * 0.23 else { return (nil, caret) }
        return (CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height), caret)
    }

    private static func readText(in area: CGRect, image: CGImage, transform: LiveScreenPixelTransform,
                                 padding: Int = 0) -> String? {
        guard !Task.isCancelled, let pixels = transform.pixelCrop(forScreenRect: area),
              let crop = image.cropping(to: pixels), crop.width >= 7, crop.height >= 6 else { return nil }
        let scale = max(1, min(3, (136 / CGFloat(crop.height)).rounded() / 2))
        let width = Int(CGFloat(crop.width) * scale), height = Int(CGFloat(crop.height) * scale)
        guard width <= 1500, let context = CGContext(data: nil, width: width + padding * 2, height: height, bitsPerComponent: 8,
                                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                                     bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width + padding * 2, height: height))
        context.interpolationQuality = .none
        context.draw(crop, in: CGRect(x: padding, y: 0, width: width, height: height))
        guard let magnified = context.makeImage() else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        guard (try? VNImageRequestHandler(cgImage: magnified).perform([request])) != nil else { return nil }
        return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
    }

    private static func centre(of rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

    private static func luminance(_ colour: LiveScreenPixels.Colour) -> Double {
        (colour.r + colour.g + colour.b) / 3
    }
}
