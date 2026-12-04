// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics

/// Window-wide context starts discovery. A second, smaller model crop can preserve more of a tiny control.
nonisolated package struct LiveScreenDetailPlan: Sendable {
    package let contextual: [CGRect]
    package let precision: [CGRect]
    package let local: [CGRect]
    private let frame: CGRect
    private let originalAreas: [CGRect]
    private let originalRows: [CGRect]
    private let focus: CGRect?
    private let changes: [CGRect]

    package init(frame: CGRect, suggested: [CGRect], rows: [CGRect] = [], focus: CGRect? = nil, changes: [CGRect] = []) {
        self.frame = frame
        self.originalAreas = suggested
        self.originalRows = rows
        self.focus = focus
        self.changes = changes
        let viewArea = frame.width * frame.height
        func area(_ rect: CGRect) -> CGFloat { rect.width * rect.height }
        func unique(_ candidates: [CGRect], limit: Int) -> [CGRect] {
            var result: [CGRect] = []
            for rect in candidates {
                guard !result.contains(where: { other in
                    let overlap = rect.intersection(other)
                    return !overlap.isNull && area(overlap) >= 0.58 * min(area(rect), area(other))
                }) else { continue }
                result.append(rect)
                if result.count == limit { break }
            }
            return result
        }
        let active = ([focus].compactMap { $0 } + Array(changes.prefix(10))).compactMap { rect -> CGRect? in
            let region = rect.intersection(frame)
            guard !region.isEmpty, region.width <= 330, region.height <= 230, area(region) <= viewArea * 0.21 else { return nil }
            return region.insetBy(dx: -28, dy: -22).intersection(frame)
        }
        let layouts = suggested.map { $0.intersection(frame) }.filter { $0.width >= 32 && $0.height >= 28 }
        let aligned = rows.map { $0.intersection(frame) }.filter { $0.width >= 32 && $0.height >= 28 }
        // A row in roughly the same place already has a crop. Small shifts can cut off its last icons.
        let distinctRow = aligned.prefix(1).filter { row in
            !layouts.contains { abs(row.midX - $0.midX) <= 64 && abs(row.midY - $0.midY) <= 48 }
        }
        contextual = unique(active + Array(layouts.prefix(2)) + distinctRow, limit: 5)
        precision = unique(active + distinctRow + layouts, limit: 3)
        // Publish a cheap reread of promising contours first. User focus and changed regions are
        // revisited by the model, which can propose a much smaller location for the next reread.
        local = Array(layouts.prefix(2))
    }

    func addingPeripheralRows(_ rows: [CGRect]) -> Self {
        guard !rows.isEmpty else { return self }
        return Self(frame: frame, suggested: originalAreas, rows: rows + originalRows, focus: focus, changes: changes)
    }
}
