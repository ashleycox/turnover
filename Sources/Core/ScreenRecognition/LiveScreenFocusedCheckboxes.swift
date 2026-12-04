// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

/// The stippled rectangle surrounding a focused classic caption can obscure the words in a full-frame scan.
nonisolated enum LiveScreenFocusedCheckboxes {
    private struct Ring {
        let x: Int
        let top: Int
        let right: Int
        let bottom: Int
        let dash: Int

        var interior: CGRect {
            CGRect(x: x + dash, y: top + dash, width: right + 1 - x - 2 * dash, height: bottom - top - dash)
        }
    }

    static func recover(existing: [LiveScreenObservation], pixels: LiveScreenPixels, image: CGImage,
                        frame: CGRect) -> [LiveScreenObservation] {
        guard !Task.isCancelled,
              let transform = LiveScreenPixelTransform(pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                       points: frame) else { return [] }
        let peers = existing.prefix(128).compactMap { item -> CGRect? in
            guard item.role == .checkBox, item.state.isChecked != nil, !item.label.isEmpty,
                  let hit = item.hitRect, (8...27).contains(hit.height), (0.85...1.15).contains(hit.width / hit.height),
                  frame.contains(hit) else { return nil }
            return hit
        }.sorted { $0.midY < $1.midY }
        guard peers.count >= 2 else { return [] }
        let occupied = existing.compactMap(\.hitRect)
        var inspected: [CGRect] = []
        var found: [(hit: CGRect, captionPixels: CGRect, checked: Bool)] = []
        for (index, peer) in peers.enumerated() {
            guard inspected.count < 4, !Task.isCancelled else { break }
            let h = peer.height
            guard let adjacent = peers.dropFirst(index + 1).first(where: { other in
                (h * 1.2...h * 3).contains(other.midY - peer.midY) &&
                    abs(other.midX - peer.midX) <= h * 0.16 && abs(other.height - h) <= h * 0.18
            }) else { continue }
            let x = (peer.maxX + adjacent.maxX) / 2
            let reach = min(92, 7 * h)
            let top = peer.minY - reach
            let area = CGRect(x: x - 4 * h, y: top, width: min(320, 25 * h) + 4 * h,
                              height: adjacent.maxY + reach - top).intersection(frame)
            guard !inspected.contains(where: { $0.contains(area.insetBy(dx: h, dy: h * 1.5)) }),
                  let crop = transform.pixelCrop(forScreenRect: area),
                  let patch = image.cropping(to: crop) else { continue }
            let extent = transform.screenRect(forPixels: crop)
            guard let pixelTransform = LiveScreenPixelTransform(pixels: CGRect(x: 0, y: 0, width: patch.width, height: patch.height),
                                                               points: extent) else { continue }
            guard let sampling = LiveScreenPixels(image: patch, frame: pixelTransform.pixels) else { continue }
            let boxHeight = Int((h * crop.height / extent.height).rounded())
            let scaleX = crop.width / extent.width
            let endOfBox = Int(((x - extent.minX) * scaleX).rounded())
            inspected.append(area)
            for ring in rings(in: sampling, width: patch.width, height: patch.height, after: endOfBox, boxHeight: boxHeight) {
                let caption = pixelTransform.screenRect(forPixels: ring.interior)
                guard let square = LiveScreenChoiceGlyphs.beside(caption, in: pixels),
                      !square.round, let checked = square.isChecked,
                      abs(square.rect.midX - peer.midX) <= h * 0.17,
                      abs(square.rect.midY - caption.midY) <= h * 0.23,
                      abs(square.rect.height - h) <= h * 0.22,
                      !occupied.contains(where: { $0.intersects(square.rect) }),
                      !found.contains(where: { $0.hit.intersects(square.rect) }) else { continue }
                let captionPixels = ring.interior.offsetBy(dx: crop.minX, dy: crop.minY)
                found.append((square.rect, captionPixels, checked))
            }
        }
        // A window can have one keyboard focus. Ambiguous candidates need no OCR or extra controls.
        guard found.count == 1, let match = found.first,
              let caption = readCaption(in: match.captionPixels, image: image, transform: transform) else { return [] }
        let bounds = match.hit.union(caption.rect)
        return [.init(role: .checkBox, label: caption.text, bounds: bounds, hitRect: match.hit,
                      state: .init(isChecked: match.checked, isFocused: true), evidenceRect: bounds)]
    }

    private static func rings(in pixels: LiveScreenPixels, width: Int, height: Int,
                              after square: Int, boxHeight: Int) -> [Ring] {
        guard (7...68).contains(boxHeight), square >= 3 else { return [] }
        let firstX = square + 2, lastX = min(width - 32, square + Int(Double(boxHeight) * 0.8))
        guard firstX <= lastX else { return [] }
        let maximumDash = max(1, min(4, Int((Double(boxHeight) * 0.17).rounded())))
        let minimumRun = Double(boxHeight) * 0.70
        let maximumRun = Double(boxHeight) * 1.55
        var found: [Ring] = []
        func colour(_ x: Int, _ y: Int) -> LiveScreenPixels.Colour? {
            pixels.colour(at: CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5))
        }
        for top in 1..<max(1, height - Int(minimumRun) - 1) {
            if Task.isCancelled || found.count >= 4 { break }
            for x in firstX...lastX {
                guard !found.contains(where: { abs($0.top - top) <= maximumDash }),
                      let backing = colour(x - 2, top), let foreground = colour(x, top),
                      let before = colour(x - 1, top), before.distance(to: backing) <= 0.11,
                      foreground.distance(to: backing) >= 0.38, foreground.chroma <= 0.20 else { continue }
                func mark(_ x: Int, _ y: Int) -> Bool {
                    colour(x, y).map { $0.distance(to: foreground) <= 0.18 } == true
                }
                func gap(_ x: Int, _ y: Int) -> Bool {
                    colour(x, y).map { $0.distance(to: backing) <= 0.19 } == true
                }
                for dash in 1...maximumDash {
                    let period = 2 * dash
                    let capacity = min(300, (width - x - 2) / period)
                    guard capacity >= 14 else { continue }
                    func pulse(_ column: Int, _ y: Int) -> Bool {
                        let start = x + column * period
                        let minimum = Int((Double(dash) * 0.67).rounded())
                        var marks = 0, spaces = 0
                        for offset in 0..<dash {
                            if mark(start + offset, y) { marks += 1 }
                            if gap(start + dash + offset, y) { spaces += 1 }
                        }
                        return marks >= minimum && spaces >= minimum
                    }
                    guard (0..<8).filter({ pulse($0, top) }).count >= 7 else { continue }
                    var end = 0, valid = 0
                    for index in 0..<capacity {
                        if pulse(index, top) {
                            end = index + 1
                            valid += 1
                        } else if index - end >= 2 { break }
                    }
                    guard end >= 14, end * period >= boxHeight * 3, valid * 100 >= end * 82 else { continue }
                    let right = x + end * period - 1
                    let firstBottom = top + Int(minimumRun)
                    let lastBottom = min(height - 1, top + Int(maximumRun))
                    guard firstBottom <= lastBottom else { continue }
                    for bottom in firstBottom...lastBottom {
                        guard (0..<end).filter({ pulse($0, bottom) }).count * 100 >= end * 82 else { continue }
                        func dottedSide(_ column: Int) -> Bool {
                            var previous = mark(column, top), changes = 0, count = 0
                            for y in top...bottom {
                                let current = mark(column, y)
                                if current != previous { changes += 1 }
                                if current { count += 1 }
                                previous = current
                            }
                            let rows = bottom - top + 1
                            return changes >= 6 && count * 100 >= rows * 27 && count * 100 <= rows * 76
                        }
                        guard (x - 1...x + 1).contains(where: dottedSide),
                              (right - 2...right + 1).contains(where: dottedSide) else { continue }
                        found.append(Ring(x: x, top: top, right: right, bottom: bottom, dash: dash))
                        break
                    }
                    if found.last?.top == top { break }
                }
            }
        }
        return found
    }

    private static func readCaption(in cropRect: CGRect, image: CGImage, transform: LiveScreenPixelTransform)
        -> LiveScreenDetection.TextLine? {
        guard !Task.isCancelled, (9...600).contains(cropRect.width), (7...80).contains(cropRect.height),
              let crop = image.cropping(to: cropRect) else { return nil }
        let margin = 10
        let scale = crop.height < 16 ? 2 : 1
        let width = crop.width * scale + 2 * margin, height = crop.height * scale + 2 * margin
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .none
        context.draw(crop, in: CGRect(x: margin, y: margin, width: crop.width * scale, height: crop.height * scale))
        guard let padded = context.makeImage(), !Task.isCancelled else { return nil }
        let request = VNRecognizeTextRequest()
        // Accurate Vision OCR tried to compile an ANE model synchronously for this
        // crop on macOS 27.2. The scan worker must remain available for fresh frames.
        request.recognitionLevel = .fast
        request.automaticallyDetectsLanguage = true
        guard (try? VNImageRequestHandler(cgImage: padded).perform([request])) != nil, !Task.isCancelled,
              let results = request.results, results.count == 1, let result = results.first,
              let candidate = result.topCandidates(1).first, candidate.confidence >= 0.40 else { return nil }
        let text = LiveScreenDetection.readable(candidate.string)
        let area = transform.screenRect(forPixels: cropRect)
        let padding = CGFloat(margin) / CGFloat(scale)
        let extent = transform.screenRect(forPixels: cropRect.insetBy(dx: -padding, dy: -padding))
        let bounds = LiveScreenDetection.screenRect(result.boundingBox, extent).intersection(area)
        guard text.filter(\.isLetter).count >= 3, !bounds.isEmpty,
              bounds.minX - area.minX <= area.height, bounds.width >= area.width * 0.55 else { return nil }
        return .init(text, bounds)
    }
}
