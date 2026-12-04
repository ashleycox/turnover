// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Reads direction and repetition from simple symbols when the whole glyph fits the same shape
/// at two contrast thresholds. Complex marks continue to the visual model.
nonisolated package enum LiveScreenIconGeometry {
    package enum Shape: CaseIterable, Equatable, Sendable {
        case plus, verticalBars, horizontalBars, downChevron, upChevron, rightChevron, leftChevron
        case rightTriangle, leftTriangle, upTriangle, downTriangle

        var description: String {
            switch self {
            case .plus: String(localized: "plus sign", comment: "The visible shape of an icon")
            case .verticalBars: String(localized: "two vertical bars", comment: "The visible shape of an icon")
            case .horizontalBars: String(localized: "two horizontal bars", comment: "The visible shape of an icon")
            case .downChevron: String(localized: "downward chevron", comment: "The visible shape of an icon")
            case .upChevron: String(localized: "upward chevron", comment: "The visible shape of an icon")
            case .rightChevron: String(localized: "right-pointing chevron", comment: "The visible shape of an icon")
            case .leftChevron: String(localized: "left-pointing chevron", comment: "The visible shape of an icon")
            case .rightTriangle: String(localized: "right-pointing triangle", comment: "The visible shape of an icon")
            case .leftTriangle: String(localized: "left-pointing triangle", comment: "The visible shape of an icon")
            case .upTriangle: String(localized: "upward triangle", comment: "The visible shape of an icon")
            case .downTriangle: String(localized: "downward triangle", comment: "The visible shape of an icon")
            }
        }

        func contains(aspect: Double) -> Bool {
            switch self {
            case .plus: (0.68...1.4).contains(aspect)
            case .verticalBars: (0.51...1.4).contains(aspect)
            case .horizontalBars: (0.51...1.4).contains(1 / aspect)
            case .downChevron, .upChevron: (1.05...3.1).contains(aspect)
            case .rightChevron, .leftChevron: (1.05...3.1).contains(1 / aspect)
            case .rightTriangle, .leftTriangle: (0.46...1.5).contains(aspect)
            case .upTriangle, .downTriangle: (0.46...1.5).contains(1 / aspect)
            }
        }

        var overlap: Double {
            switch self {
            case .plus: 0.82
            case .rightTriangle, .leftTriangle, .upTriangle, .downTriangle: 0.75
            default: 0.64
            }
        }
    }

    private struct Mask {
        let cells: [Bool]
        let width: Int
        let height: Int

        func normalized(minimumExtent: Int = 1) -> (cells: [Bool], width: Int, height: Int)? {
            let active = cells.indices.filter { cells[$0] }
            guard let top = active.first.map({ $0 / width }), let bottom = active.last.map({ $0 / width }),
                  let left = active.map({ $0 % width }).min(), let right = active.map({ $0 % width }).max() else { return nil }
            let contentWidth = right - left + 1, contentHeight = bottom - top + 1
            guard min(contentWidth, contentHeight) >= minimumExtent else { return nil }
            let cells = (0..<(side * side)).map { index in
                let x = left + (2 * (index % side) + 1) * contentWidth / (2 * side)
                let y = top + (2 * (index / side) + 1) * contentHeight / (2 * side)
                return self.cells[y * width + x]
            }
            return (cells, contentWidth, contentHeight)
        }
    }

    private static let side = 24
    private static let templates = Shape.allCases.map { shape in
        (shape, [0.10, 0.14, 0.18, 0.22, 0.25].compactMap { thickness in
            let cells = (0..<(side * side)).map { i in
                raster(shape, x: (Double(i % side) + 0.5) / Double(side),
                       y: (Double(i / side) + 0.5) / Double(side), thickness: thickness)
            }
            return Mask(cells: cells, width: side, height: side).normalized()?.cells
        })
    }

    package static func shape(in image: CGImage) -> Shape? {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard min(image.width, image.height) >= 6, let pixels = LiveScreenPixels(image: image, frame: bounds) else { return nil }
        let width = min(64, image.width), height = min(64, image.height)
        let colours = (0..<(width * height)).compactMap { index in
            pixels.colour(at: CGPoint(x: (Double(index % width) + 0.5) * bounds.width / Double(width),
                                      y: (Double(index / width) + 0.5) * bounds.height / Double(height)))
        }
        guard colours.count == width * height else { return nil }
        let rim = colours.indices.compactMap { i in
            i / width == 0 || i / width == height - 1 || i % width == 0 || i % width == width - 1 ? colours[i] : nil
        }
        let palette = rim.sorted { ($0.r + $0.g + $0.b) < ($1.r + $1.g + $1.b) }
        let background = palette[palette.count / 2]
        guard rim.filter({ $0.distance(to: background) < 0.078 }).count * 100 >= rim.count * 83 else { return nil }
        let levels = colours.map { $0.distance(to: background) }
        let strength = levels.sorted()[Int(Double(levels.count - 1) * 0.94)]
        guard strength >= 0.10 else { return nil }
        let matches = [0.30, 0.52].compactMap { fraction in
            let threshold = max(0.071, strength * fraction)
            let mask = Mask(cells: levels.map { $0 > threshold }, width: width, height: height)
            guard let shape = mask.normalized(minimumExtent: 3),
                  (0.10...0.88).contains(Double(shape.width * shape.height) / Double(width * height)) else { return nil as Shape? }
            let aspect = Double(shape.width) / Double(shape.height)
            return bestMatch(shape.cells, aspect: aspect)
        }
        return matches.count == 2 && matches[0] == matches[1] ? matches[0] : nil
    }

    private static func bestMatch(_ cells: [Bool], aspect: Double) -> Shape? {
        var highest: (Shape, Double)?
        var competitor = 0.0
        for (shape, examples) in templates where shape.contains(aspect: aspect) {
            let score = examples.map { example in
                var intersection = 0, union = 0
                for i in example.indices {
                    if example[i] && cells[i] { intersection += 1 }
                    if example[i] || cells[i] { union += 1 }
                }
                return Double(intersection) / Double(union)
            }.max() ?? 0
            if score > highest?.1 ?? 0 {
                competitor = highest?.1 ?? 0
                highest = (shape, score)
            } else { competitor = max(competitor, score) }
        }
        guard let (shape, score) = highest, score >= shape.overlap, score - competitor >= 0.08 else { return nil }
        return shape
    }

    private static func raster(_ shape: Shape, x: Double, y: Double, thickness: Double) -> Bool {
        func chevron(_ x: Double, _ y: Double) -> Bool {
            let horizontal = min(x, 1 - x)
            let t = min(1, max(0, (0.5 * horizontal + 0.9 * y) / 1.06))
            return hypot(horizontal - 0.5 * t, y - 0.9 * t) <= thickness
        }
        switch shape {
        case .plus: return abs(x - 0.5) <= thickness / 2 || abs(y - 0.5) <= thickness / 2
        case .verticalBars: return min(x, 1 - x) < thickness + 0.18
        case .horizontalBars: return min(y, 1 - y) < thickness + 0.18
        case .downChevron: return chevron(x, y)
        case .upChevron: return chevron(x, 1 - y)
        case .rightChevron: return chevron(y, x)
        case .leftChevron: return chevron(y, 1 - x)
        case .rightTriangle: return abs(y - 0.5) <= (1 - x) / 2
        case .leftTriangle: return abs(y - 0.5) <= x / 2
        case .downTriangle: return abs(x - 0.5) <= (1 - y) / 2
        case .upTriangle: return abs(x - 0.5) <= y / 2
        }
    }
}
