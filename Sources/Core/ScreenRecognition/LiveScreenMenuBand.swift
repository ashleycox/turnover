// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

/// Recognises menu captions on a reserved strip of window chrome.
nonisolated package enum LiveScreenMenuBand {
    /// Returns a menu bar and its OCR-backed children. An individual caption is the strongest
    /// measured hit because the gap around it borders another menu's independent target.
    package static func read(in observations: [LiveScreenObservation], lines: [LiveScreenDetection.TextLine],
                             image: CGImage, frame: CGRect) -> [LiveScreenObservation] {
        guard frame.width >= 240, frame.height >= 100, !Task.isCancelled else { return [] }
        let existing = corroboratedCaptions(in: observations, lines: lines, image: image, frame: frame)
        if !existing.isEmpty { return existing }
        return captionsBelowTitle(in: observations, lines: lines, image: image, frame: frame)
    }

    private static func corroboratedCaptions(in observations: [LiveScreenObservation], lines: [LiveScreenDetection.TextLine],
                                             image: CGImage, frame: CGRect) -> [LiveScreenObservation] {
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
            return menu(items, strip: strip)
        }
        return []
    }

    private static func captionsBelowTitle(in observations: [LiveScreenObservation], lines: [LiveScreenDetection.TextLine],
                                           image: CGImage, frame: CGRect) -> [LiveScreenObservation] {
        // In the headless Debian capture on 4 Dec 2026, the compositor title bar and the
        // continuous rule above the document independently bounded the rendered menu row.
        guard let title = lines.first(where: { line in
            let h = line.rect.height
            return (8...25).contains(h) && (h * 0.55...h * 2.1).contains(line.rect.midY - frame.minY)
                && line.rect.width >= h * 4 && line.rect.width <= frame.width * 0.6
                && (0.26...0.74).contains((line.rect.midX - frame.minX) / frame.width)
                && line.text.contains(where: \.isLetter)
        })?.rect else { return [] }
        let h = title.height
        let chromeMarks = observations.compactMap { item -> CGRect? in
            guard item.visualCandidateRole == .button, let mark = item.glyphBounds,
                  mark.minX > title.maxX + h, frame.maxX - mark.maxX <= h * 9,
                  abs(mark.midY - title.midY) <= h * 0.47, (h * 0.4...h * 1.45).contains(mark.width),
                  (h * 0.35...h * 1.45).contains(mark.height) else { return nil }
            return mark
        }.sorted { $0.midX < $1.midX }
        guard zip(chromeMarks, chromeMarks.dropFirst()).contains(where: { first, second in
            !first.intersects(second) && (h * 0.75...h * 3.2).contains(second.midX - first.midX)
        }) else { return [] }
        let header = CGRect(x: frame.minX, y: frame.minY, width: frame.width,
                            height: min(frame.height, title.maxY - frame.minY + h * 5))
        guard let transform = LiveScreenPixelTransform(pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                       points: frame),
              let crop = transform.pixelCrop(forScreenRect: header), let headerImage = image.cropping(to: crop),
              let pixels = LiveScreenPixels(image: headerImage, frame: transform.screenRect(forPixels: crop)),
              let (band, backing) = stripBelow(title, in: header, pixels: pixels) else { return [] }
        let boundary = band.insetBy(dx: h * 0.44, dy: h * 0.14)
        let safeRoles: Set<Role> = [.tab, .checkBox, .radioButton, .editableText, .searchField, .slider, .popUpButton, .comboBox]
        guard !observations.contains(where: { item in
            boundary.contains(center(item.bounds)) &&
                (safeRoles.contains(item.role) || item.role == .button && item.hasIndependentShapeEvidence)
        }) else { return [] }
        let visible = lines.filter { boundary.contains($0.rect) && isCaption($0) }
        let captured = visible.count >= 5 ? visible : reread(boundary, image: image, transform: transform)
        let items = captured.filter { line in
            isCaption(line) && boundary.contains(line.rect) && containsInk(line.rect, pixels: pixels, backing: backing)
        }.sorted { $0.rect.minX < $1.rect.minX }
        guard (5...12).contains(items.count), let first = items.first, let last = items.last,
              first.rect.minX - frame.minX <= h * 3, last.rect.maxX - first.rect.minX >= h * 12 else { return [] }
        let ink = first.rect.height
        let gapsArePlain = zip(items, items.dropFirst()).allSatisfy { left, right in
            let gap = right.rect.minX - left.rect.maxX
            guard (ink * 0.78...ink * 3.0).contains(gap), abs(right.rect.midY - first.rect.midY) <= ink * 0.23
            else { return false }
            let step = pixels.sampleSpacing
            return stride(from: left.rect.maxX + gap * 0.24, through: right.rect.minX - gap * 0.24, by: step).allSatisfy { x in
                stride(from: boundary.minY, through: boundary.maxY - step, by: step).allSatisfy { y in
                    pixels.colour(at: CGPoint(x: x, y: y)).map { $0.distance(to: backing) <= 0.045 } == true
                }
            }
        }
        guard gapsArePlain else { return [] }
        return menu(items, strip: items.reduce(CGRect.null) { $0.union($1.rect) }, anchorBand: band)
    }

    private static func stripBelow(_ title: CGRect, in header: CGRect, pixels: LiveScreenPixels)
        -> (CGRect, LiveScreenPixels.Colour)? {
        let h = title.height
        let sample = pixels.sampleSpacing
        let xs = (0..<24).map { header.minX + header.width * (0.08 + 0.84 * (CGFloat($0) + 0.5) / 24) }
        func quietRow(_ y: CGFloat) -> LiveScreenPixels.Colour? {
            let colours = xs.compactMap { pixels.colour(at: CGPoint(x: $0, y: y)) }
            guard colours.count == xs.count else { return nil }
            let value = colours.sorted { $0.r + $0.g + $0.b < $1.r + $1.g + $1.b }[colours.count / 2]
            return colours.filter { $0.distance(to: value) <= 0.036 }.count >= 20 ? value : nil
        }
        for top in stride(from: title.maxY + h * 0.14, through: title.maxY + h * 1.15, by: sample) {
            guard let before = quietRow(top - sample * 0.6), let fill = quietRow(top + sample * 0.65),
                  fill.chroma <= 0.15, fill.distance(to: before) >= 0.072,
                  quietRow(top + h * 0.30).map({ $0.distance(to: fill) <= 0.035 }) == true else { continue }
            for bottom in stride(from: top + h * 1.40, through: min(header.maxY, top + h * 2.65), by: sample) {
                guard let edge = quietRow(bottom + sample * 0.5), edge.distance(to: fill) >= 0.066,
                      quietRow(bottom - sample * 1.5).map({ $0.distance(to: fill) <= 0.035 }) == true else { continue }
                return (CGRect(x: header.minX, y: top, width: header.width, height: bottom - top), fill)
            }
        }
        return nil
    }

    private static func menu(_ items: [LiveScreenDetection.TextLine], strip: CGRect,
                             anchorBand: CGRect? = nil) -> [LiveScreenObservation] {
        let key = "visual-menu-band"
        let parent = LiveScreenObservation(role: .menuBar, label: "", bounds: strip, key: key,
                                           allowsVisualVerification: false)
        let children = items.sorted { $0.rect.minX < $1.rect.minX }.map { line in
            // A menu can attach to the bottom of the measured band, below the caption's visible ink.
            let bounds = anchorBand.map { CGRect(x: line.rect.minX, y: $0.minY, width: line.rect.width, height: $0.height) }
                ?? line.rect
            return LiveScreenObservation(role: .menuButton, label: line.text, bounds: bounds, hitRect: line.rect,
                                  parentKey: key, evidenceRect: line.rect, allowsVisualVerification: false,
                                  clickWithoutHover: true)
        }
        return [parent] + children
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
