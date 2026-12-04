// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

/// A compact strip of captions on a common backing can describe a menu bar when
/// a separate icon toolbar corroborates the window chrome immediately below it.
nonisolated package enum LiveScreenMenuBand {
    /// Returns a menu bar and its OCR-backed children. An individual caption is the strongest
    /// measured hit because the gap around it borders another menu's independent target.
    package static func read(in observations: [LiveScreenObservation], lines: [LiveScreenDetection.TextLine],
                             image: CGImage, frame: CGRect) -> [LiveScreenObservation] {
        guard frame.width >= 240, frame.height >= 100, !Task.isCancelled else { return [] }
        let header = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: min(120, frame.height))
        let captions = lines.filter { line in
            header.contains(line.rect) && line.rect.midY < frame.minY + 75 && isCaption(line)
        }.sorted { $0.rect.minX < $1.rect.minX }
        guard captions.count >= 4 else { return [] }

        // A pre-existing concrete control separates captions from things such as workspace tabs.
        let controls = observations.filter { $0.bounds.intersects(header) &&
            [.button, .menuButton, .tab, .popUpButton, .checkBox, .radioButton, .editableText].contains($0.role)
        }
        let menus = captions.filter { line in !controls.contains { $0.bounds.contains(center(line.rect)) } }
        let iconMarks = observations.compactMap { item -> CGRect? in
            let mark = item.glyphBounds ?? item.bounds
            guard header.intersects(mark), item.allowsVisualVerification, item.visualCandidateRole == .button,
                  (5...49).contains(mark.width), (5...49).contains(mark.height) else { return nil }
            return mark
        }
        let groupedBars = observations.filter { $0.role == .toolBar && $0.bounds.width >= $0.bounds.height * 2.5 }
        let runs = LiveScreenToolbarLayout.runs(for: iconMarks).filter(\.horizontal).map { run in
            run.members.reduce(CGRect.null) { $0.union(iconMarks[$1]) }
        }
        let toolbars = groupedBars.map(\.bounds) + runs
        guard let transform = LiveScreenPixelTransform(pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                       points: frame) else { return [] }

        for first in menus.prefix(36) where first.rect.minX - frame.minX <= min(100, frame.width * 0.16) {
            let height = first.rect.height
            let row = menus.filter { line in
                abs(line.rect.midY - first.rect.midY) <= max(2, height * 0.30) &&
                    (0.64...1.55).contains(line.rect.height / height)
            }
            guard row.first?.rect == first.rect else { continue }
            var items = [first]
            for line in row.dropFirst() {
                let last = items[items.count - 1].rect
                let gap = line.rect.minX - last.maxX
                if gap < height * 0.50 { continue }
                if gap > height * 22 || items.count == 12 || controls.contains(where: { control in
                    let point = center(control.bounds)
                    return point.x > last.midX && point.x < line.rect.midX && abs(point.y - last.midY) <= height * 0.8
                }) { break }
                items.append(line)
            }
            guard items.count >= 4,
                  let last = items.last,
                  (height * 10...height * 72).contains(last.rect.maxX - first.rect.minX) else { continue }
            let strip = items.reduce(CGRect.null) { $0.union($1.rect) }
            let toolbar = toolbars.contains { bar in
                let overlap = min(bar.maxX, strip.maxX) - max(bar.minX, strip.minX)
                return overlap >= height * 4 && bar.minY >= strip.maxY - 1 &&
                    (height * 1.3...height * 4.5).contains(bar.midY - strip.midY)
            }
            let docks = !toolbar && twoDocks(below: strip, height: height, controls: controls)
            guard toolbar || docks else { continue }

            let margin = height * (docks ? 1.82 : 1.45)
            let area = strip.insetBy(dx: -height, dy: -margin).intersection(header)
            guard let raster = transform.pixelCrop(forScreenRect: area), let crop = image.cropping(to: raster),
                  let pixels = LiveScreenPixels(image: crop, frame: transform.screenRect(forPixels: raster)),
                  let backing = backing(for: strip, pixels: pixels, height: height, tallerHeader: docks) else { continue }
            items = items.filter { containsInk($0.rect, pixels: pixels, backing: backing) }
            guard items.count >= 4 else { continue }

            // Look closer only in the widest gap where the full-window pass may have missed a caption.
            let gaps = zip(items, items.dropFirst()).compactMap { left, right -> CGRect? in
                let width = right.rect.minX - left.rect.maxX - height * 1.1
                guard width > height * 4.9 else { return nil }
                return CGRect(x: left.rect.maxX + height * 0.55, y: strip.minY - height * 0.38,
                              width: width, height: strip.height + height * 0.75)
            }
            var rereadLines: [LiveScreenDetection.TextLine] = []
            if let gap = gaps.max(by: { $0.width < $1.width }) {
                rereadLines = reread(gap, image: image, transform: transform)
            }
            for line in rereadLines {
                guard isCaption(line), abs(line.rect.midY - strip.midY) <= height * 0.36,
                      (0.64...1.55).contains(line.rect.height / height),
                      !items.contains(where: { $0.rect.insetBy(dx: -height * 0.56, dy: -1).intersects(line.rect) }),
                      containsInk(line.rect, pixels: pixels, backing: backing) else { continue }
                items.append(line)
            }
            let key = "visual-menu-band"
            let parent = LiveScreenObservation(role: .menuBar, label: "", bounds: strip, key: key,
                                               allowsVisualVerification: false)
            let children = items.sorted { $0.rect.minX < $1.rect.minX }.map { line in
                LiveScreenObservation(role: .menuButton, label: line.text, bounds: line.rect, hitRect: line.rect,
                                      parentKey: key, evidenceRect: line.rect, allowsVisualVerification: false,
                                      clickWithoutHover: true)
            }
            return [parent] + children
        }
        return []
    }

    private static func twoDocks(below strip: CGRect, height: CGFloat, controls: [LiveScreenObservation]) -> Bool {
        let tabs = controls.filter {
            $0.role == .tab && $0.state.isSelected != nil && $0.bounds.minY >= strip.maxY - 1 &&
                (height * 1.3...height * 4.5).contains($0.bounds.midY - strip.midY)
        }
        return tabs.contains { selected in
            guard selected.state.isSelected == true,
                  (strip.minX...strip.maxX).contains(selected.bounds.midX)
            else { return false }
            let peers = tabs.filter { abs($0.bounds.midY - selected.bounds.midY) <= height * 0.42 }
            return peers.contains { $0.state.isSelected == false && (strip.minX...strip.maxX).contains($0.bounds.midX) }
                && peers.contains { $0.state.isSelected == true && $0.bounds.minX >= strip.maxX + height * 6 }
        }
    }

    private static func isCaption(_ line: LiveScreenDetection.TextLine) -> Bool {
        (5...23).contains(line.rect.height) && line.rect.width <= line.rect.height * 9 &&
            (2...24).contains(line.text.count) && line.text.contains(where: \.isLetter) &&
            line.text.split(whereSeparator: \.isWhitespace).count <= 2 &&
            line.text.allSatisfy { $0.isLetter || $0.isNumber || $0.isWhitespace || "&…".contains($0) }
    }

    private static func center(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

    private static func backing(for strip: CGRect, pixels: LiveScreenPixels, height: CGFloat,
                                tallerHeader: Bool) -> LiveScreenPixels.Colour? {
        let xs = (0..<24).map { strip.minX + strip.width * (CGFloat($0) + 0.5) / 24 }
        func samples(_ y: CGFloat) -> [LiveScreenPixels.Colour] {
            xs.compactMap { pixels.colour(at: CGPoint(x: $0, y: y)) }
        }
        let inner = samples(strip.minY - height * 0.21) + samples(strip.maxY + height * 0.21)
        guard inner.count == 48 else { return nil }
        let colour = inner.sorted { ($0.r + $0.g + $0.b) < ($1.r + $1.g + $1.b) }[inner.count / 2]
        guard colour.chroma <= 0.10,
              inner.filter({ $0.distance(to: colour) <= 0.038 }).count >= 43 else { return nil }

        // Consecutive caption-sized margins may occur in documents. A horizontal
        // edge across the blank backing distinguishes a reserved strip of chrome.
        let step = max(pixels.sampleSpacing, height * 0.08)
        let limit = height * (tallerHeader ? 1.72 : 1.35)
        for offset in stride(from: height * 0.35, through: limit, by: step) {
            let rows = offset <= height * 1.35 ? [strip.minY - offset, strip.maxY + offset] : [strip.minY - offset]
            for y in rows {
                // Some compositor captures omit the decoration above the app's top edge.
                if tallerHeader, y < strip.minY,
                   xs.lazy.filter({ x in pixels.alpha(at: CGPoint(x: x, y: y)).map { $0 <= 16 } == true })
                     .prefix(22).count == 22 { return colour }
                let line = samples(y)
                guard let edge = line.first, line.count == xs.count, edge.distance(to: colour) >= 0.052,
                      line.filter({ $0.distance(to: edge) <= 0.04 }).count >= 20 else { continue }
                return colour
            }
        }
        return nil
    }

    private static func containsInk(_ rect: CGRect, pixels: LiveScreenPixels, backing: LiveScreenPixels.Colour) -> Bool {
        let step = max(pixels.sampleSpacing, rect.height / 11)
        var markedColumns = 0
        for x in stride(from: rect.minX + step / 2, to: rect.maxX, by: step) {
            if stride(from: rect.minY + step / 2, to: rect.maxY, by: step).contains(where: { y in
                pixels.colour(at: CGPoint(x: x, y: y)).map { $0.distance(to: backing) > 0.16 } == true
            }) { markedColumns += 1 }
            if markedColumns >= 3 { return true }
        }
        return false
    }

    private static func reread(_ area: CGRect, image: CGImage, transform: LiveScreenPixelTransform) -> [LiveScreenDetection.TextLine] {
        guard !Task.isCancelled, let bounds = transform.pixelCrop(forScreenRect: area),
              bounds.width <= 1_600, bounds.height <= 150, let crop = image.cropping(to: bounds) else { return [] }
        // Give fast OCR a consistent text size even when the capture has only one pixel per point.
        let scale = min(4, 64 / CGFloat(crop.height), 1_600 / CGFloat(crop.width))
        let prepared = scale > 1 ? upsample(crop, by: scale) ?? crop : crop
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.automaticallyDetectsLanguage = true
        guard (try? VNImageRequestHandler(cgImage: prepared).perform([request])) != nil, !Task.isCancelled else { return [] }
        let frame = transform.screenRect(forPixels: bounds)
        return (request.results ?? []).prefix(24).flatMap { result in
            guard let candidate = result.topCandidates(1).first, candidate.confidence >= 0.35 else {
                return [LiveScreenDetection.TextLine]()
            }
            return LiveScreenDetection.textLines(candidate, bounds: LiveScreenDetection.screenRect(result.boundingBox, frame), frame: frame)
        }
    }

    private static func upsample(_ image: CGImage, by scale: CGFloat) -> CGImage? {
        let width = Int(CGFloat(image.width) * scale), height = Int(CGFloat(image.height) * scale)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
