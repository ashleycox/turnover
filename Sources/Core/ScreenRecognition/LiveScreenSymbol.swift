// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Recognises a distinctive symbol within a region proposed by Vision or the detector.
/// The symbol can name a reading item even when its function and hit area are unknown.
nonisolated enum LiveScreenSymbol {
    struct Match {
        let bounds: CGRect
        let ink: CGRect
    }

    static func magnifier(in proposal: CGRect, pixels: LiveScreenPixels, frame: CGRect) -> Match? {
        guard (8...38).contains(proposal.width), (8...38).contains(proposal.height),
              max(proposal.width, proposal.height) <= 1.7 * min(proposal.width, proposal.height) else { return nil }
        let area = proposal.insetBy(dx: -3, dy: -3)
        guard frame.contains(area) else { return nil }
        let side = 30
        let dx = area.width / CGFloat(side), dy = area.height / CGFloat(side)
        let border = [(0, 0), (side - 1, 0), (0, side - 1), (side - 1, side - 1)]
        func point(_ x: Int, _ y: Int) -> CGPoint {
            CGPoint(x: area.minX + (CGFloat(x) + 0.5) * dx, y: area.minY + (CGFloat(y) + 0.5) * dy)
        }
        guard let background = pixels.colour(at: point(0, 0)), border.allSatisfy({ x, y in
            pixels.colour(at: point(x, y)).map { $0.distance(to: background) <= 0.065 } == true
        }) else { return nil }
        let contrast = (0..<(side * side)).map { index in
            pixels.colour(at: point(index % side, index / side))?.distance(to: background) ?? 0
        }
        guard let peak = contrast.max(), peak >= 0.13 else { return nil }
        let threshold = min(0.20, max(0.08, peak * 0.33))
        let marks = contrast.indices.filter { contrast[$0] >= threshold }
        guard let left = marks.map({ $0 % side }).min(), let right = marks.map({ $0 % side }).max(),
              let top = marks.first.map({ $0 / side }), let bottom = marks.last.map({ $0 / side }),
              left > 0, right < side - 1, top > 0, bottom < side - 1, right - left >= 7, bottom - top >= 7 else { return nil }
        let width = CGFloat(right - left), height = CGFloat(bottom - top)
        guard (0.75...1.22).contains(width * dx / (height * dy)) else { return nil }

        // Fit the hollow lens and its lower-right diagonal stem independently. Bright and dark ink
        // use the same geometry. Text and a plain circle have no stem joined to the lens.
        let normalized = marks.map { index in
            CGPoint(x: CGFloat(index % side - left) / width, y: CGFloat(index / side - top) / height)
        }
        let lens = CGPoint(x: 0.405, y: 0.395)
        let radial = normalized.map { hypot($0.x - lens.x, $0.y - lens.y) }
        guard radial.filter({ $0 <= 0.23 }).count <= max(1, marks.count / 30) else { return nil }
        let ring = zip(normalized, radial).filter { (0.27...0.49).contains($0.1) }
        let sectors = Set(ring.map { point, _ in
            Int((atan2(point.y - lens.y, point.x - lens.x) + .pi) * 4 / .pi) % 8
        })
        guard sectors.count == 8 else { return nil }
        let stem = normalized.filter { $0.x >= 0.71 && $0.y >= 0.69 && abs($0.x - $0.y) <= 0.20 }
        guard stem.count >= 4,
              stem.contains(where: { min($0.x, $0.y) >= 0.86 }),
              stem.contains(where: { max($0.x, $0.y) <= 0.85 }) else { return nil }
        let outside = zip(normalized, radial).filter { point, radius in
            radius > 0.50 && (point.x < 0.69 || point.y < 0.67 || abs(point.x - point.y) > 0.21)
        }
        guard outside.count <= max(2, marks.count / 18) else { return nil }
        let ink = CGRect(x: area.minX + CGFloat(left) * dx, y: area.minY + CGFloat(top) * dy,
                         width: (width + 1) * dx, height: (height + 1) * dy)
        return Match(bounds: ink.insetBy(dx: -4, dy: -4).intersection(frame), ink: ink)
    }
}
