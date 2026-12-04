// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

/// Reads a filled track only when its enclosure, texture or adjacent text establishes its purpose.
nonisolated package enum LiveScreenLinearControls {
    struct Match {
        let observation: LiveScreenObservation
        let consumedText: Set<Int>
    }

    private struct Track {
        let bounds: CGRect
        let position: Double
    }

    static func detect(lines: [LiveScreenDetection.TextLine], contours: [LiveScreenDetection.Contour],
                       pixels: LiveScreenPixels, frame: CGRect, image: CGImage) -> [Match] {
        guard let transform = LiveScreenPixelTransform(pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                       points: frame) else { return [] }
        let candidates = contours.map(\.rect).filter {
            (4...42).contains($0.height) && $0.width >= max(20, $0.height * 3.1)
                && frame.insetBy(dx: 3, dy: 2).contains($0)
        }.prefix(96)
        var matches: [Match] = []
        for bounds in candidates {
            guard !Task.isCancelled else { return [] }
            guard !matches.contains(where: { $0.observation.bounds.intersects(bounds) }) else { continue }
            if let track = enclosedTrack(bounds, pixels: pixels),
               let observation = progress(track, lines: lines, image: image, transform: transform, requirePercentage: true) {
                matches.append(observation)
            } else if let track = openTrack(bounds, pixels: pixels, frame: frame) {
                if track.dithered {
                    if let observation = progress(track.track, lines: lines, image: image, transform: transform, requirePercentage: false) {
                        matches.append(observation)
                    }
                } else if let seek = playback(track.track, lines: lines, contours: contours, image: image, transform: transform) {
                    matches.append(seek)
                }
            }
        }
        for seed in ditheredSeeds(near: lines, pixels: pixels, frame: frame) {
            guard !matches.contains(where: { $0.observation.bounds.intersects(seed) }),
                  let track = openTrack(seed, pixels: pixels, frame: frame), track.dithered,
                  let observation = progress(track.track, lines: lines, image: image, transform: transform,
                                             requirePercentage: false) else { continue }
            matches.append(observation)
        }
        matches.append(contentsOf: textProgress(lines, excluding: matches))
        return matches
    }

    /// Some sliders show the value directly over their moving thumb instead of beside the rail.
    static func valueAboveThumb(of slider: LiveScreenSlider, lines: [LiveScreenDetection.TextLine],
                                excluding used: Set<Int>) -> Int? {
        guard abs(slider.end.y - slider.start.y) < 2 else { return nil }
        let values = lines.indices.filter { index in
            let line = lines[index]
            let h = line.rect.height
            let gap = slider.thumb.y - line.rect.maxY
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !used.contains(index) && h >= 5 && line.rect.width <= h * 5
                && (h * 0.5...h * 2.3).contains(gap)
                && abs(line.rect.midX - slider.thumb.x) <= max(3, h * 0.48)
                && text.contains(where: \.isNumber)
                && text.allSatisfy { $0.isNumber || "+−-.,%٪٫".contains($0) }
        }
        return values.count == 1 ? values.first : nil
    }

    package static func sliderCaptionArea(for slider: LiveScreenSlider, bounds: CGRect,
                                          beside items: [LiveScreenObservation], frame: CGRect) -> CGRect? {
        let h = bounds.height
        guard abs(slider.start.y - slider.end.y) < 2, (10...42).contains(h),
              bounds.width >= max(80, h * 4) else { return nil }
        let formRoles: Set<Role> = [.editableText, .searchField, .popUpButton, .comboBox]
        let peers = items.filter { item in
            guard formRoles.contains(item.role), item.hitRect != nil, item.bounds.width >= item.bounds.height * 4,
                  item.label.contains(where: \.isLetter), let evidence = item.evidenceRect else { return false }
            let inset = bounds.minX - item.bounds.minX
            return (-h * 0.3...h * 1.3).contains(inset)
                && (h * 1.8...h * 6).contains(item.bounds.minX - evidence.minX)
                && (h * 1.3...h * 7).contains(abs(item.bounds.midY - bounds.midY))
        }
        guard let above = peers.filter({ $0.bounds.midY < bounds.midY }).max(by: { $0.bounds.midY < $1.bounds.midY }),
              let below = peers.filter({ $0.bounds.midY > bounds.midY }).min(by: { $0.bounds.midY < $1.bounds.midY }),
              let aboveX = above.evidenceRect?.minX, let belowX = below.evidenceRect?.minX,
              abs(aboveX - belowX) <= h * 0.25, abs(above.bounds.minX - below.bounds.minX) <= h * 0.3 else { return nil }
        // The GTK guest form on 4 Dec 2026 aligned its label origins with neighbouring labels,
        // leaving a gutter between the word and the matching column of inset fields.
        let left = min(aboveX, belowX) - h * 0.15
        let right = min(above.bounds.minX, below.bounds.minX, bounds.minX) - h * 0.52
        let area = CGRect(x: left, y: bounds.midY - h * 0.6, width: right - left, height: h * 1.2)
        guard area.width >= h * 1.6, frame.contains(area),
              !items.contains(where: { $0.hitRect?.intersects(area) == true }) else { return nil }
        return area
    }

    static func sliderCaption(for slider: LiveScreenSlider, bounds: CGRect, beside items: [LiveScreenObservation],
                              pixels: LiveScreenPixels, frame: CGRect) -> LiveScreenDetection.TextLine? {
        guard let area = sliderCaptionArea(for: slider, bounds: bounds, beside: items, frame: frame) else { return nil }
        let binary = LiveScreenClassicText.read(in: area, pixels: pixels)
        let shaded = LiveScreenClassicText.readPreservingShades(in: area, pixels: pixels)
        guard binary.count == 1, shaded.count == 1, let first = binary.first, let second = shaded.first,
              first.rect.intersects(second.rect), first.rect.minX - area.minX < bounds.height * 0.5,
              first.rect.height >= bounds.height * 0.3 else { return nil }
        let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let label = first.text.trimmingCharacters(in: trim)
        guard (2...48).contains(label.count), label.filter(\.isLetter).count >= 2,
              label.caseInsensitiveCompare(second.text.trimmingCharacters(in: trim)) == .orderedSame else { return nil }
        return .init(label, first.rect.union(second.rect))
    }

    private static func enclosedTrack(_ bounds: CGRect, pixels: LiveScreenPixels) -> Track? {
        guard bounds.width >= max(78, bounds.height * 7), bounds.height >= 7 else { return nil }
        // A thin, dark uniform frame around a solid fill distinguishes the installer bars from boxes
        // that only happen to contain percentage text (Windows 98 Setup guest capture, 3 Dec 2026).
        for fraction in [0.12, 0.32, 0.68, 0.88] {
            let x = bounds.minX + bounds.width * fraction
            guard let above = pixels.colour(at: CGPoint(x: x, y: bounds.minY - 1.5)),
                  let below = pixels.colour(at: CGPoint(x: x, y: bounds.maxY + 1.5)),
                  [-0.6, 0.0, 0.6].contains(where: {
                      pixels.colour(at: CGPoint(x: x, y: bounds.minY + $0))
                          .map { $0.chroma < 0.10 && $0.distance(to: above) >= 0.4 } == true
                  }),
                  [-1.1, -0.5, 0.1].contains(where: {
                      pixels.colour(at: CGPoint(x: x, y: bounds.maxY + $0))
                          .map { $0.chroma < 0.10 && $0.distance(to: below) >= 0.4 } == true
                  }) else { return nil }
        }
        let values = fillSamples(in: bounds, pixels: pixels)
        guard let fraction = fillFraction(values, dithered: false, allowFull: true) else { return nil }
        return Track(bounds: bounds, position: fraction)
    }

    private static func openTrack(_ seed: CGRect, pixels: LiveScreenPixels,
                                  frame: CGRect) -> (track: Track, dithered: Bool)? {
        guard seed.width >= max(24, seed.height * 3), seed.height >= 5 else { return nil }
        let step = max(1, seed.height / 7)
        let dithered = chromaticDensity(x: seed.midX, halfWidth: step, bounds: seed, pixels: pixels) < 0.91
        let backgroundY = seed.maxY + min(5, seed.height * 0.24)
        func onTrack(_ x: CGFloat) -> Bool {
            guard let background = pixels.colour(at: CGPoint(x: x, y: backgroundY)), background.chroma <= 0.09 else { return false }
            let offsets: [CGFloat] = dithered ? [-step / 3, 0, step / 3] : [0]
            let count = offsets.reduce(0) { count, offset in
                count + stride(from: 0.12, through: 0.89, by: 0.09).filter { fraction in
                    let point = CGPoint(x: x + offset, y: seed.minY + seed.height * fraction)
                    return pixels.colour(at: point).map {
                        $0.distance(to: background) >= 0.071 && (!dithered || $0.chroma >= 0.17)
                    } == true
                }.count
            }
            return count >= (dithered ? 4 : 5)
        }
        // The seed encloses the saturated part when Vision misses the unfilled gray track. In a
        // text-mode bar, the centered percentage can break a single run of the outline.
        guard onTrack(seed.midX), !onTrack(seed.minX - 2 * step) else { return nil }
        var right = seed.maxX
        for x in stride(from: seed.midX + step, to: frame.maxX - step, by: step) {
            if onTrack(x) {
                right = x
            } else if x - right > (dithered ? min(66, seed.height * 2) : step * 2) {
                break
            }
        }
        let extent = CGRect(x: seed.minX, y: seed.minY, width: right + step / 2 - seed.minX, height: seed.height)
        guard extent.width >= max(80, extent.height * 9), right >= seed.maxX,
              right + 3 * step < frame.maxX, !onTrack(right + 3 * step) else { return nil }
        let values = fillSamples(in: extent, pixels: pixels)
        guard let fraction = fillFraction(values, dithered: dithered, allowFull: false) else { return nil }
        if dithered {
            guard seed.width - extent.width * fraction <= max(seed.height, extent.width * 0.08),
                  stride(from: 0.12, to: 0.95, by: 0.07).filter({ onTrack(extent.minX + extent.width * $0) }).count >= 9
            else { return nil }
        }
        return (Track(bounds: extent, position: fraction), dithered)
    }

    private static func ditheredSeeds(near lines: [LiveScreenDetection.TextLine], pixels: LiveScreenPixels,
                                      frame: CGRect) -> [CGRect] {
        // Dense glyph contours can exhaust the frame budget before Vision reaches the bar. Under a
        // caption, look for a tightly aligned band with the alternating pixels of a text-mode fill.
        var seeds: [CGRect] = []
        let labels = lines.prefix(250).map(\.rect).filter { (9...30).contains($0.height) && $0.width > $0.height * 4 }
        for label in labels {
            guard !Task.isCancelled else { return [] }
            let h = label.height
            let x = label.minX + h * 0.8
            let step = max(0.6, h / 24)
            let ys = stride(from: label.maxY + h * 0.42, to: min(label.maxY + h * 4, frame.maxY - h), by: step)
            var top: CGFloat?
            for y in ys {
                let samples = (-4...4).compactMap { index in
                    pixels.colour(at: CGPoint(x: x + CGFloat(index) * h / 7, y: y))
                }
                let chromatic = samples.filter { $0.chroma >= 0.17 }.count
                if (4...8).contains(chromatic) {
                    if top == nil { top = y }
                    continue
                }
                guard let start = top else { continue }
                top = nil
                let depth = y - start
                guard (h * 0.69...h * 1.8).contains(depth) else { continue }
                var left = x
                for column in stride(from: x, through: label.minX - h * 0.7, by: -step) {
                    let box = CGRect(x: column, y: start, width: depth * 3.4, height: depth)
                    guard chromaticDensity(x: column, halfWidth: step, bounds: box, pixels: pixels) >= 0.20 else { break }
                    left = column
                }
                guard abs(label.minX - left) <= h * 0.6 else { continue }
                let seed = CGRect(x: left, y: start, width: depth * 3.4, height: depth)
                if !seeds.contains(where: { $0.intersects(seed) }) { seeds.append(seed) }
                if seeds.count == 8 { return seeds }
            }
        }
        return seeds
    }

    private static func chromaticDensity(x: CGFloat, halfWidth: CGFloat, bounds: CGRect, pixels: LiveScreenPixels) -> Double {
        var count = 0
        for dx in [-halfWidth, -halfWidth / 2, 0, halfWidth / 2, halfWidth] {
            for index in 1...11 {
                let point = CGPoint(x: x + dx, y: bounds.minY + bounds.height * CGFloat(index) / 12)
                if let colour = pixels.colour(at: point), colour.chroma >= 0.17 { count += 1 }
            }
        }
        return Double(count) / 55
    }

    private static func fillSamples(in bounds: CGRect, pixels: LiveScreenPixels) -> [Double] {
        (0..<64).map { index in
            let x = bounds.minX + bounds.width * (CGFloat(index) + 0.5) / 64
            return chromaticDensity(x: x, halfWidth: min(2, bounds.width / 160), bounds: bounds, pixels: pixels)
        }
    }

    private static func fillFraction(_ values: [Double], dithered: Bool, allowFull: Bool) -> Double? {
        let filled = dithered ? values[1...4].reduce(0, +) / 4 : (values[1] + values[2]) / 2
        let empty = values.suffix(4).reduce(0, +) / 4
        if allowFull && filled >= 0.80 && empty >= 0.80 && values.filter({ $0 >= 0.76 }).count >= 59 { return 1 }
        guard filled >= (dithered ? 0.57 : 0.84), empty >= (dithered ? 0.14 : 0), empty <= (dithered ? 0.46 : 0.14),
              filled - empty >= 0.32 else { return nil }
        let threshold = (filled + empty) / 2
        let steps = values.indices.filter { !(29...34).contains($0) }
        let cost: (Int) -> Int = { split in
            steps.filter { ($0 < split) != (values[$0] >= threshold) }.count
        }
        // More than one color boundary is common in decorative graphics and unsupported here.
        guard let split = (2..<63).min(by: { cost($0) < cost($1) }), cost(split) <= 3 else { return nil }
        return Double(split) / Double(values.count)
    }

    private static func progress(_ track: Track, lines: [LiveScreenDetection.TextLine], image: CGImage,
                                 transform: LiveScreenPixelTransform, requirePercentage: Bool) -> Match? {
        let bounds = track.bounds
        let width = min(bounds.width * 0.40, bounds.height * 3.0)
        let centre = CGRect(x: bounds.midX - width / 2, y: bounds.minY, width: width, height: bounds.height)
        let overlaid = Set(lines.indices.filter { bounds.contains(point(in: lines[$0].rect)) })
        let visible = overlaid.lazy.map { lines[$0].text }.compactMap(percentage)
            .first(where: { agrees($0, with: track.position) })
            ?? croppedText(in: centre, image: image, transform: transform).compactMap(percentage)
                .first(where: { agrees($0, with: track.position) })
        guard visible != nil || !requirePercentage else { return nil }
        let labels = lines.indices.filter {
            let rect = lines[$0].rect
            return (0...max(14, bounds.height * 0.65)).contains(bounds.minY - rect.maxY)
                && (bounds.minX - 2...bounds.midX).contains(rect.minX)
        }
        let label = labels.first(where: { abs(lines[$0].rect.minX - bounds.minX) < 4 }).map { lines[$0].text } ?? ""
        let value = visible.map { LiveScreenValue.text("\($0)%") } ?? .approximatePosition(track.position)
        return Match(observation: LiveScreenObservation(role: .progressBar, label: label, bounds: bounds, value: value),
                     consumedText: overlaid)
    }

    private static func playback(_ track: Track, lines: [LiveScreenDetection.TextLine], contours: [LiveScreenDetection.Contour],
                                 image: CGImage, transform: LiveScreenPixelTransform) -> Match? {
        let bounds = track.bounds
        let h = bounds.height
        let nearby = contours.map(\.rect).filter {
            (h * 0.48...h * 3.8).contains($0.width) && (h * 0.58...h * 3.8).contains($0.height)
                && (h * 0.35...h * 4).contains($0.midY - bounds.maxY)
                && (bounds.minX - h * 6...bounds.minX + bounds.width * 0.44).contains($0.midX)
        }
        guard nearby.contains(where: { base in
            var centers: [CGFloat] = []
            for glyph in nearby where abs(glyph.midY - base.midY) <= h * 0.55 {
                if centers.allSatisfy({ abs(glyph.midX - $0) > h }) { centers.append(glyph.midX) }
            }
            return centers.count >= 3
        }) else { return nil }
        let extent = h * 6
        let left = CGRect(x: bounds.minX - extent, y: bounds.minY - h * 0.45, width: extent - h * 0.65, height: h * 1.85)
        let right = CGRect(x: bounds.maxX + h * 0.65, y: left.minY, width: extent - h * 0.65, height: left.height)
        func time(near region: CGRect) -> (text: String, seconds: Int, index: Int?)? {
            for index in lines.indices where region.contains(point(in: lines[index].rect)) {
                if let timer = timestamp(lines[index].text) { return (timer.text, timer.seconds, index) }
            }
            return croppedText(in: region, image: image, transform: transform).compactMap(timestamp).first
                .map { ($0.text, $0.seconds, nil) }
        }
        guard let elapsed = time(near: left), let duration = time(near: right),
              duration.seconds > 0, elapsed.seconds <= duration.seconds,
              abs(Double(elapsed.seconds) - Double(duration.seconds) * track.position) <= 1.2 else { return nil }
        let text = String(localized: "\(elapsed.text) of \(duration.text)", comment: "Elapsed playback time and total duration")
        let label = String(localized: "Playback position", comment: "Label for a visually recognised media seek slider")
        // VLC 3.0.24 Wine lab, 3 Dec 2026: the filled track has no visible thumb. Its changing
        // position alone cannot confirm a seek while audio plays, so expose its value without a hit target.
        let observation = LiveScreenObservation(role: .slider, label: label, bounds: bounds, value: .text(text))
        return Match(observation: observation, consumedText: Set([elapsed.index, duration.index].compactMap { $0 }))
    }

    private static func textProgress(_ lines: [LiveScreenDetection.TextLine], excluding matches: [Match]) -> [Match] {
        lines.indices.compactMap { index in
            let line = lines[index]
            guard line.text.contains(where: { "%/".contains($0) }),
                  !matches.contains(where: { $0.observation.bounds.intersects(line.rect) }) else { return nil }
            let peers = lines.indices.filter {
                let rect = lines[$0].rect
                return rect.minX > line.rect.maxX && rect.minX - line.rect.maxX <= line.rect.height * 14
                    && abs(rect.midY - line.rect.midY) <= line.rect.height * 0.4
            }.sorted { lines[$0].rect.minX < lines[$1].rect.minX }
            let next = [index] + Array(peers.prefix(6))
            let phrase = next.map { lines[$0].text }.joined().lowercased()
                .replacingOccurrences(of: "/.", with: "%").replacingOccurrences(of: "/", with: "%")
                .filter { !$0.isWhitespace }
            guard let mark = phrase.firstIndex(of: "%"),
                  let value = percentage(String(phrase[...mark])),
                  let status = ["complete", "completed", "formatted", "ofdriveformatted"].first(where: {
                      phrase[phrase.index(after: mark)...].trimmingCharacters(in: .punctuationCharacters) == $0
                  }) else { return nil }
            let bounds = next.reduce(line.rect) { $0.union(lines[$1].rect) }
            // Preserve the actual status wording as visible text when OCR can separate it.
            let formatted = status.hasSuffix("formatted")
            let label = formatted ? String(localized: "Formatting", comment: "Progress of formatting a disk") : ""
            return Match(observation: LiveScreenObservation(role: .progressBar, label: label, bounds: bounds, value: .text("\(value)%")),
                         consumedText: Set(next))
        }
    }

    private static func percentage(_ raw: String) -> Int? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "/.", with: "%")
            .replacingOccurrences(of: "/", with: "%").trimmingCharacters(in: CharacterSet(charactersIn: "{[(}])"))
        guard normalized.last == "%" else { return nil }
        let digits = normalized.dropLast().map { $0 == "o" ? "0" : ($0 == "i" || $0 == "l" ? "1" : $0) }
        guard (1...3).contains(digits.count), let value = Int(String(digits)), (0...100).contains(value) else { return nil }
        return value
    }

    private static func agrees(_ percentage: Int, with fraction: Double) -> Bool {
        abs(Double(percentage) - fraction * 100) <= 4
    }

    private static func timestamp(_ raw: String) -> (text: String, seconds: Int)? {
        let text = raw.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "..", with: ":")
        let fields = text.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(fields.count), (1...2).contains(fields[0].count),
              fields.dropFirst().allSatisfy({ $0.count == 2 && Int($0).map { (0...59).contains($0) } == true }),
              fields.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let first = Int(fields[0]), first >= 0 else { return nil }
        return (text, fields.dropFirst().reduce(first) { $0 * 60 + (Int($1) ?? 0) })
    }

    private static func croppedText(in area: CGRect, image: CGImage, transform: LiveScreenPixelTransform) -> [String] {
        let clipped = area.intersection(transform.points)
        guard !Task.isCancelled, let box = transform.pixelCrop(forScreenRect: clipped), let crop = image.cropping(to: box),
              crop.width >= 8, crop.height >= 5, crop.width <= 450, crop.height <= 120 else { return [] }
        let scale = min(4, max(1, 640 / crop.width))
        let width = crop.width * scale, height = crop.height * scale
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return [] }
        context.interpolationQuality = .none
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let magnified = context.makeImage() else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        guard (try? VNImageRequestHandler(cgImage: magnified).perform([request])) != nil else { return [] }
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    private static func point(in rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }
}
