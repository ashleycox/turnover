// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Uses the fast scan to find places worth rereading at the capture's native resolution.
nonisolated enum LiveScreenDetail {
    static func areas(frame: CGRect, image: CGImage, contours: [LiveScreenDetection.Contour],
                      observations: [LiveScreenObservation]) -> (regions: [CGRect], rows: [CGRect]) {
        let scale = min(CGFloat(image.width) / frame.width, CGFloat(image.height) / frame.height)
        let likelyControls = observations.compactMap(\.hitRect)
        let readText = observations.filter { $0.role == .staticText }.map(\.bounds)
        let compact = contours.lazy.filter { contour in
            let rect = contour.rect
            let shorter = min(rect.width, rect.height)
            let longer = max(rect.width, rect.height)
            return shorter >= 5 && longer <= 42 && longer <= shorter * 2.2 &&
                (shorter * scale <= 32 || contour.shape == .oval || contour.shape == .rectangle) &&
                !likelyControls.contains(where: { $0.intersects(rect) }) &&
                !readText.contains(where: { $0.intersects(rect) })
        }.map(\.rect)
        var seeds: [CGRect] = []
        for rect in compact where !seeds.contains(where: { $0.insetBy(dx: -4, dy: -4).contains(center(rect)) }) {
            seeds.append(rect)
            if seeds.count == 140 { break }
        }
        let loose = Array(seeds.prefix(72))
        let regions = loose.map { rect in
            // Keep the mark, its possible label and enough of the adjacent rows to identify grouped controls.
            CGRect(x: rect.midX - 58, y: rect.midY - 60, width: 240, height: 120).intersection(frame)
        }.filter { $0.width >= 40 && $0.height >= 35 }
        let ranked = regions.map { region in
            (region, loose.reduce(0) { $0 + (region.contains(center($1)) ? 1 : 0) })
        }.sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.0.minY != b.0.minY { return a.0.minY < b.0.minY }
            return a.0.minX < b.0.minX
        }
        var selected: [CGRect] = []
        for (region, _) in ranked where !selected.contains(where: { $0.intersects(region) }) {
            selected.append(region)
            if selected.count == 6 { break }
        }
        return (selected, LiveScreenControlRows.regions(for: seeds, in: frame))
    }

    static func recover(_ image: CGImage, frame: CGRect, accurateText: Bool,
                        previousToggles: [LiveScreenDetection.ToggleReference],
                        proposals: [LiveScreenControlDetector.Proposal] = []) -> [LiveScreenObservation] {
        let native = LiveScreenDetection.scan(image, frame: frame, previousToggles: previousToggles,
                                              accurateText: accurateText, proposals: proposals).observations
        let complete = native.filter { completeControl($0, in: frame) }
        guard !Task.isCancelled, !accurateText, let enlarged = magnify(image, in: frame) else { return complete }
        let larger = LiveScreenDetection.scan(enlarged, frame: frame, previousToggles: previousToggles, proposals: proposals).observations
        return merge(complete, adding: larger.filter { completeControl($0, in: frame) })
    }

    private static func completeControl(_ item: LiveScreenObservation, in frame: CGRect) -> Bool {
        // A cropped rail or panel edge can look like a track. Its actionable geometry needs room on all sides.
        guard let hit = item.hitRect else {
            return item.visualCandidateRole != nil && frame.insetBy(dx: 3, dy: 3).contains(item.bounds)
        }
        guard frame.insetBy(dx: 3, dy: 3).contains(hit) else { return false }
        if let slider = item.slider {
            let interior = frame.insetBy(dx: 6, dy: 6)
            return interior.contains(slider.start) && interior.contains(slider.end)
        }
        return true
    }

    private static func magnify(_ image: CGImage, in frame: CGRect) -> CGImage? {
        let sourceScale = min(CGFloat(image.width) / frame.width, CGFloat(image.height) / frame.height)
        let scale = min(2.1 / sourceScale, 768 / CGFloat(max(image.width, image.height)))
        guard scale >= 1.2, let color = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int((CGFloat(image.width) * scale).rounded()),
                                      height: Int((CGFloat(image.height) * scale).rounded()),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: color,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        return context.makeImage()
    }

    static func merge(_ base: [LiveScreenObservation], adding local: [LiveScreenObservation]) -> [LiveScreenObservation] {
        var result = base
        var addedRadio = false
        for var item in local {
            if item.visualCandidateRole != nil {
                mergeGlyph(item, into: &result)
                continue
            }
            if isNumericReading(item), let evidence = item.evidenceRect {
                let point = center(item.bounds)
                guard !result.contains(where: { existing in
                    existing.hitRect?.contains(point) == true ||
                        (isNumericReading(existing) && existing.bounds.contains(point))
                }) else { continue }
                result.removeAll { existing in
                    existing.role == .staticText && evidence.contains(center(existing.bounds)) &&
                        abs(existing.bounds.midY - point.y) <= max(existing.bounds.height, item.bounds.height)
                }
                result.append(item)
                continue
            }
            guard let hit = item.hitRect, !hit.isEmpty,
                  [.checkBox, .radioButton, .slider, .button, .popUpButton, .editableText, .searchField].contains(item.role),
                  !base.contains(where: { original in
                      original.hitRect == nil && (original.role == .progressBar || original.role == .slider || original.keyboardChoiceIndex != nil)
                          && original.bounds.contains(center(hit))
                  })
            else { continue }
            if let index = result.firstIndex(where: { $0.hitRect.map { sameControl($0, hit) } == true }) {
                guard result[index].role == item.role, namesMatch(result[index].label, item.label) else { continue }
                if result[index].state.isChecked == nil, let checked = item.state.isChecked {
                    result[index].state.isChecked = checked
                    if item.role == .radioButton { addedRadio = true }
                }
                continue
            }
            // Ignore group IDs generated inside a crop. The full window owns the grouped reading order.
            item.key = nil
            item.parentKey = nil
            let caption = item.evidenceRect ?? item.bounds
            result.removeAll {
                ($0.role == .staticText && caption.contains(center($0.bounds)) && namesMatch($0.label, item.label)) ||
                    ($0.role == .image && hit.contains(center($0.glyphBounds ?? $0.bounds))) ||
                    (item.role == .editableText && isNumericReading($0) &&
                        hit.contains(center($0.bounds)) && namesMatch($0.label, item.label))
            }
            result.append(item)
            if item.role == .radioButton { addedRadio = true }
        }
        if addedRadio { LiveScreenDetection.addRadioGroups(to: &result) }
        LiveScreenToolbarLayout.group(&result)
        return result
    }

    static func isNumericReading(_ item: LiveScreenObservation) -> Bool {
        item.role == .editableText && item.hitRect == nil && !item.allowsVisualVerification &&
            item.value != nil && item.evidenceRect != nil
    }

    private static func mergeGlyph(_ glyph: LiveScreenObservation, into result: inout [LiveScreenObservation]) {
        let bounds = glyph.bounds
        guard glyph.role == .image, glyph.hitRect == nil, !bounds.isEmpty, glyph.evidenceRect != nil,
              !result.contains(where: { item in
                  let region = item.hitRect ?? item.bounds
                  return (item.hitRect != nil || item.role == .progressBar || item.keyboardChoiceIndex != nil)
                      && region.contains(center(bounds))
              }) else { return }
        if let index = result.firstIndex(where: { $0.role == .image && sameControl($0.bounds, bounds) }) {
            let original = result[index]
            if original.visualCandidateRole != nil && original.allowsVisualVerification && !glyph.allowsVisualVerification {
                return
            }
            var updated = glyph
            if !original.label.isEmpty { updated.label = original.label }
            if glyph.allowsVisualVerification && LiveScreenGeometry.near(original.bounds, bounds, within: 4) {
                updated.hasIndependentShapeEvidence = glyph.hasIndependentShapeEvidence || original.hasIndependentShapeEvidence
            }
            result[index] = updated
        } else {
            result.append(glyph)
        }
    }

    private static func center(_ rect: CGRect) -> CGPoint {
        CGPoint(x: rect.midX, y: rect.midY)
    }

    private static func sameControl(_ a: CGRect, _ b: CGRect) -> Bool {
        a.contains(center(b)) && b.contains(center(a))
    }

    private static func namesMatch(_ a: String, _ b: String) -> Bool {
        !a.isEmpty && a.compare(b, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }
}
