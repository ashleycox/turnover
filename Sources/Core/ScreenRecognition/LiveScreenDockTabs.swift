// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

/// A selected tab can share its backing with the panel below while the neighbouring tabs
/// meet the same panel edge. The relationship identifies a reading item and its selection.
nonisolated package enum LiveScreenDockTabs {
    package struct Strip {
        package let selectedBounds: CGRect
        package let adjacentBounds: [CGRect]
    }

    package static func read(in image: CGImage, frame: CGRect, lines: [LiveScreenDetection.TextLine]) -> [LiveScreenObservation] {
        guard lines.count >= 2 else { return [] }
        var items: [LiveScreenObservation] = []
        var rereads = 0
        for strip in geometry(in: image, frame: frame) {
            guard !Task.isCancelled else { return [] }
            var captions = lines
            var names = labels(in: strip, from: captions)
            if names == nil, rereads < 3 {
                let area = strip.adjacentBounds.reduce(strip.selectedBounds) { $0.union($1) }
                rereads += 1
                captions = reread(in: area, image: image, frame: frame)
                names = labels(in: strip, from: captions)
            }
            guard let (selected, others) = names else { continue }
            items.append(.init(role: .tab, label: selected.text, bounds: strip.selectedBounds,
                               state: .init(isSelected: true), evidenceRect: selected.rect,
                               allowsVisualVerification: false))
            items += others.map { line in
                .init(role: .tab, label: line.text, bounds: line.rect, state: .init(isSelected: false),
                      evidenceRect: line.rect, allowsVisualVerification: false)
            }
        }
        return items
    }

    package static func geometry(in image: CGImage, frame: CGRect) -> [Strip] {
        guard !Task.isCancelled, frame.width >= 280, frame.height >= 140,
              let raster = Raster(image: image, frame: frame) else { return [] }
        var strips: [Strip] = []
        for y in 20..<(raster.height - 8) {
            if Task.isCancelled { return [] }
            guard raster.hasSeam(at: y) else { continue }
            for span in raster.backings(below: y) {
                for tab in raster.tabs(in: span, at: y) {
                    guard !strips.contains(where: { $0.selectedBounds.intersects(tab.selectedBounds) }) else { continue }
                    strips.append(tab)
                    if strips.count == 6 { return strips }
                }
            }
        }
        return strips
    }

    private static func labels(in strip: Strip, from lines: [LiveScreenDetection.TextLine])
        -> (LiveScreenDetection.TextLine, [LiveScreenDetection.TextLine])? {
        func captions(in area: CGRect) -> [LiveScreenDetection.TextLine] {
            lines.prefix(600).filter { line in
                let minimum = max(4, area.height * 0.20)
                return line.rect.height >= minimum && line.rect.height <= area.height * 0.75 &&
                    line.rect.width < area.width && area.contains(CGPoint(x: line.rect.midX, y: line.rect.midY)) &&
                    line.rect.minX >= area.minX && line.rect.maxX <= area.maxX &&
                    line.text.filter(\.isLetter).count >= 2
            }
        }
        let selected = captions(in: strip.selectedBounds)
        guard selected.count == 1, let label = selected.first else { return nil }
        let others = strip.adjacentBounds.flatMap(captions).filter { line in
            abs(line.rect.midY - label.rect.midY) <= max(3, label.rect.height * 0.35) &&
                (0.65...1.45).contains(line.rect.height / label.rect.height)
        }
        guard !others.isEmpty, others.count <= 5 else { return nil }
        return (label, others)
    }

    private static func reread(in area: CGRect, image: CGImage, frame: CGRect) -> [LiveScreenDetection.TextLine] {
        guard !Task.isCancelled,
              let transform = LiveScreenPixelTransform(pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                       points: frame),
              let cropBounds = transform.pixelCrop(forScreenRect: area),
              cropBounds.width <= 1_250, cropBounds.height <= 160,
              let crop = image.cropping(to: cropBounds) else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.automaticallyDetectsLanguage = true
        guard (try? VNImageRequestHandler(cgImage: crop).perform([request])) != nil, !Task.isCancelled else { return [] }
        let bounds = transform.screenRect(forPixels: cropBounds)
        return (request.results ?? []).prefix(16).flatMap { result in
            guard let candidate = result.topCandidates(1).first, candidate.confidence >= 0.25 else {
                return [LiveScreenDetection.TextLine]()
            }
            return LiveScreenDetection.textLines(candidate, bounds: LiveScreenDetection.screenRect(result.boundingBox, bounds),
                                                 frame: bounds)
        }
    }

    private struct Raster {
        let samples: [UInt8]
        let width: Int
        let height: Int
        let transform: LiveScreenPixelTransform

        init?(image: CGImage, frame: CGRect) {
            let scale = min(1, frame.width / CGFloat(image.width), 1_728 / CGFloat(image.width),
                            1_280 / CGFloat(image.height))
            width = Int(CGFloat(image.width) * scale)
            height = Int(CGFloat(image.height) * scale)
            guard width >= 280, height >= 140,
                  let transform = LiveScreenPixelTransform(pixels: CGRect(x: 0, y: 0, width: width, height: height),
                                                           points: frame) else { return nil }
            self.transform = transform
            let columns = width, rows = height
            var buffer = [UInt8](repeating: 0, count: columns * rows)
            let drawn = buffer.withUnsafeMutableBytes { bytes -> Bool in
                guard let context = CGContext(data: bytes.baseAddress, width: columns, height: rows, bitsPerComponent: 8,
                                              bytesPerRow: columns, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                context.interpolationQuality = .none
                context.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: rows))
                return true
            }
            guard drawn else { return nil }
            samples = buffer
        }

        private func shade(_ x: Int, _ y: Int) -> UInt8 { samples[y * width + x] }

        private func close(_ lhs: UInt8, _ rhs: UInt8) -> Bool { abs(Int(lhs) - Int(rhs)) <= 3 }

        func hasSeam(at y: Int) -> Bool {
            stride(from: 3, to: width, by: 12).contains { x in
                let before = shade(x, y - 1), after = shade(x, y + 1)
                return abs(Int(before) - Int(after)) >= 12 &&
                    close(before, shade(x, y - 4)) && close(after, shade(x, y + 5))
            }
        }

        func backings(below y: Int) -> [Range<Int>] {
            var spans: [Range<Int>] = []
            var start = 0
            for x in 1..<width where !close(shade(x, y + 2), shade(x - 1, y + 2)) {
                if x - start >= 92 { spans.append(start..<x) }
                start = x
            }
            if width - start >= 92 { spans.append(start..<width) }
            return spans
        }

        func tabs(in span: Range<Int>, at y: Int) -> [Strip] {
            let backing = shade(span.lowerBound + span.count / 2, y + 2)
            guard agrees(span, y: y + 1, with: backing, percent: 95),
                  agrees(span, y: y + 5, with: backing, percent: 86) else { return [] }
            var active: [Range<Int>] = []
            var start: Int?
            for x in span {
                if close(shade(x, y - 1), backing), close(shade(x, y - 4), backing) {
                    if start == nil { start = x }
                } else if let first = start {
                    active.append(first..<x)
                    start = nil
                }
            }
            if let start { active.append(start..<span.upperBound) }
            return active.compactMap { cell in
                let size = cell.count
                guard size >= 28, size <= min(span.count * 7 / 10, 210),
                      let top = top(of: cell, below: y, backing: backing) else { return nil }
                let left = max(span.lowerBound, cell.lowerBound - 2 * size)..<cell.lowerBound
                let right = cell.upperBound..<min(span.upperBound, cell.upperBound + 2 * size)
                let peers = [left, right].filter { adjacent in
                    guard adjacent.count >= 30 else { return false }
                    let other = shade(adjacent.lowerBound + adjacent.count / 2, y - 1)
                    return abs(Int(other) - Int(backing)) >= 12 &&
                        agrees(adjacent, y: y - 1, with: other, percent: 90) &&
                        agrees(adjacent, y: y - 4, with: other, percent: 90) &&
                        agrees(adjacent, y: y - 2, with: other, percent: 90) &&
                        agrees(adjacent, y: top + 4, with: other, percent: 80) &&
                        agrees(adjacent, y: y, with: backing, percent: 90)
                }
                guard !peers.isEmpty else { return nil }
                func bounds(_ x: Range<Int>) -> CGRect {
                    transform.screenRect(forPixels: CGRect(x: x.lowerBound, y: top, width: x.count, height: y - top))
                }
                return Strip(selectedBounds: bounds(cell), adjacentBounds: peers.map(bounds))
            }
        }

        private func agrees(_ span: Range<Int>, y: Int, with colour: UInt8, percent: Int) -> Bool {
            let points = stride(from: span.lowerBound, to: span.upperBound, by: 3)
            let same = points.reduce(into: 0) { count, x in
                if close(shade(x, y), colour) { count += 1 }
            }
            return same * 100 >= ((span.count + 2) / 3) * percent
        }

        private func top(of cell: Range<Int>, below y: Int, backing: UInt8) -> Int? {
            // The two margins stay clear of text. A common run stops at the top of the tab.
            let edges = [cell.lowerBound + 4, cell.lowerBound + 7, cell.upperBound - 7, cell.upperBound - 4]
            var top = y
            for row in stride(from: y - 2, through: max(1, y - 52), by: -1) {
                guard edges.allSatisfy({ close(shade($0, row), backing) }) else { break }
                top = row
            }
            return (17...48).contains(y - top) ? top : nil
        }
    }
}
