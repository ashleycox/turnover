// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Improves the text of backed controls without changing their navigation or action evidence.
nonisolated package enum LiveScreenVisualCaptions {
    package struct Target: Sendable {
        package enum Component: Sendable, Equatable { case caption, value }
        package let id: UInt64
        package let observation: LiveScreenObservation
        let component: Component

        package init(id: UInt64, observation: LiveScreenObservation, component: Component = .caption) {
            self.id = id
            self.observation = observation
            self.component = component
        }

        var text: String? {
            if component == .caption { return observation.label }
            if case .text(let value) = observation.value { return value }
            return nil
        }

        var area: CGRect? {
            if component == .caption { return LiveScreenVisualCaptions.caption(of: observation) }
            guard [.editableText, .popUpButton].contains(observation.role), observation.state.isEnabled != false,
                  observation.refinedTextValue == nil else { return nil }
            return observation.valueInkBounds
        }
    }

    package struct Correction: Sendable {
        package let target: Target
        let area: CGRect
        let label: String

        /// The session also checks its generation, surface and the current pixels in area before publishing.
        package func observed(as current: LiveScreenObservation) -> LiveScreenObservation? {
            let original = target.observation
            guard current.role == original.role, current.label == original.label,
                  current.bounds == original.bounds, current.hitRect == original.hitRect,
                  current.evidenceRect == original.evidenceRect,
                  current.role != .listItem || current.parentKey == original.parentKey else { return nil }
            var changed = current
            if target.component == .caption { changed.refinedCaption = label }
            else {
                guard current.value == original.value, current.valueInkBounds == original.valueInkBounds else { return nil }
                changed.refinedTextValue = label
            }
            return changed
        }
    }

    package struct Tile: Sendable {
        let target: Target
        let original: CGRect
        package let expected: CGRect
    }

    package struct Sheet {
        package let image: CGImage
        package let tiles: [Tile]
    }

    @concurrent package static func reread(_ image: CGImage, frame: CGRect, targets: [Target], protected: [CGRect],
                                   onPreparation: @Sendable (Task<Bool, Never>) -> Void = { _ in }) async -> [Correction] {
        var output: [Correction] = []
        // Value refinements receive a separate batch so they cannot displace names elsewhere in the window.
        for component: Target.Component in [.caption, .value] {
            guard !Task.isCancelled else { return [] }
            let candidates = targets.filter { $0.component == component }
            guard let sheet = makeSheet(image, frame: frame, targets: candidates, protected: protected) else { continue }
            let reply = await LiveScreenAccurateOCR.read(sheet.image, onPreparation: onPreparation)
            guard !Task.isCancelled else { return [] }
            output += corrections(in: sheet, reply: reply)
        }
        return output
    }

    package static func makeSheet(_ image: CGImage, frame: CGRect, targets: [Target], protected: [CGRect]) -> Sheet? {
        guard let transform = LiveScreenPixelTransform(pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                       points: frame) else { return nil }
        let padding = 10
        var width = 0, height = 0
        var tiles: [Tile] = []
        var patches: [CGImage] = []
        for target in targets where tiles.count < 8 {
            guard !Task.isCancelled else { return nil }
            guard let area = target.area, frame.contains(area),
                  let box = transform.pixelCrop(forScreenRect: area) else { continue }
            let capture = transform.screenRect(forPixels: box)
            guard !protected.contains(where: { $0.intersects(capture) }),
                  let crop = image.cropping(to: box), (8...1004).contains(crop.width),
                  (6...80).contains(crop.height) else { continue }
            let scale = target.component == .value && crop.width <= 502 && crop.height < 24 ? 2 : 1
            let patchHeight = crop.height * scale
            guard height + patchHeight + 2 * padding <= 512 else { continue }
            let expected = CGRect(x: padding, y: height + padding, width: crop.width * scale, height: patchHeight)
            patches.append(crop)
            tiles.append(Tile(target: target, original: capture, expected: expected))
            width = max(width, crop.width * scale + 2 * padding)
            height += patchHeight + 2 * padding
        }
        guard !tiles.isEmpty,
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        canvas.setFillColor(gray: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (tile, crop) in zip(tiles, patches) {
            let box = tile.expected
            canvas.interpolationQuality = box.width > CGFloat(crop.width) ? .high : .none
            canvas.draw(crop, in: CGRect(x: box.minX, y: CGFloat(height) - box.maxY, width: box.width, height: box.height))
        }
        return canvas.makeImage().map { Sheet(image: $0, tiles: tiles) }
    }

    static func unchanged(_ area: CGRect, from first: LiveScreenFrame, to second: LiveScreenFrame) -> Bool {
        guard first.window == second.window, first.imageBounds == second.imageBounds,
              first.pixelSize == second.pixelSize else { return false }
        if first.receivedAt == second.receivedAt { return true }
        guard let previous = first.crop(area), let current = second.crop(area),
              let a = pixels(previous), let b = pixels(current) else { return false }
        return CFEqual(a, b)
    }

    // Compact captions can differ by one stroke. Compare the real cropped samples instead
    // of the coarse appearance match used for a pointer target.
    private static func pixels(_ image: CGImage) -> CFData? {
        guard (8...1004).contains(image.width), (6...80).contains(image.height),
              let canvas = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        canvas.interpolationQuality = .none
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return canvas.makeImage()?.dataProvider?.data
    }

    package static func targets(id: UInt64, for item: LiveScreenObservation) -> [Target] {
        [Target(id: id, observation: item), Target(id: id, observation: item, component: .value)]
            .filter { $0.area != nil }
    }

    private static func caption(of item: LiveScreenObservation) -> CGRect? {
        guard item.label.count >= 2, item.state.isEnabled != false, item.refinedCaption == nil,
              item.captionNeedsReview || uncertain(item.label) else { return nil }
        switch item.role {
        case .listItem:
            guard item.parentKey != nil, item.state.isSelected != nil, item.keyboardChoiceIndex == nil else { return nil }
            return item.hitRect?.insetBy(dx: -3, dy: -2)
        case .list:
            return item.evidenceRect
        case .checkBox, .radioButton:
            guard let hit = item.hitRect, hit.width >= 7, hit.maxX < item.bounds.maxX - 6 else { return nil }
            let evidence = item.evidenceRect ?? item.bounds
            let left = hit.maxX + 1
            return CGRect(x: left, y: evidence.minY - 2, width: evidence.maxX - left + 2, height: evidence.height + 4)
        case .editableText, .popUpButton:
            guard item.state.isFocused != true || item.hasIndependentShapeEvidence,
                  item.hitRect != nil, let evidence = item.evidenceRect,
                  item.bounds.minX - evidence.minX >= 10 else { return nil }
            return CGRect(x: evidence.minX - 2, y: item.bounds.minY,
                          width: item.bounds.minX - evidence.minX, height: item.bounds.height)
        default: return nil
        }
    }

    private static func uncertain(_ label: String) -> Bool {
        if label.contains("�") { return true }
        return label.split(whereSeparator: \.isWhitespace).contains { word in
            let letters = Array(word)
            guard letters.count >= 4, letters.first?.isLetter == true else { return false }
            return letters.indices.dropFirst().dropLast().contains { index in
                let mark = letters[index]
                if mark.isNumber {
                    return letters[..<index].contains(where: \.isLowercase) &&
                        letters[(index + 1)...].contains(where: \.isLowercase)
                }
                return letters[index - 1].isLowercase && letters[index + 1].isLowercase &&
                    (mark == "@" || (mark.isUppercase && mark.unicodeScalars.contains { $0.value > 127 }))
            }
        }
    }

    package static func corrections(in sheet: Sheet, reply: [LiveScreenAccurateOCR.Line]) -> [Correction] {
        let width = CGFloat(sheet.image.width)
        let height = CGFloat(sheet.image.height)
        return sheet.tiles.compactMap { tile in
            let readings = reply.filter { line in
                let box = line.normalizedBounds
                let rect = CGRect(x: box.minX * width, y: box.minY * height,
                                  width: box.width * width, height: box.height * height)
                let threshold: Float = tile.target.component == .value ? 0.86 : 0.65
                return line.confidence >= threshold && matches(rect, in: tile.expected)
            }
            guard readings.count == 1, let result = readings.first, let previous = tile.target.text,
                  result.text.contains(where: { $0.isLetter || $0.isNumber }),
                  (max(2, previous.count / 2)...previous.count * 2 + 4).contains(result.text.count),
                  result.text != previous else { return nil }
            return Correction(target: tile.target, area: tile.original, label: result.text)
        }
    }

    static func matches(_ rect: CGRect, in expected: CGRect) -> Bool {
        // Vision can report the line's descent outside the ink even though the tile is padded.
        let margin = min(4, max(2, expected.height * 0.25))
        guard !rect.isEmpty, expected.contains(CGPoint(x: rect.midX, y: rect.midY)),
              expected.insetBy(dx: -margin, dy: -margin).contains(rect),
              rect.width >= expected.width * 0.34 else { return false }
        return rect.height >= expected.height * 0.20
    }
}
