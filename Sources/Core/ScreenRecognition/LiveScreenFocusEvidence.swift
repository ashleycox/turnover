// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics

/// Follow a focus outline after the user's own navigation key. This evidence locates the
/// reading cursor. It does not assign a role, provide a hit rectangle or send input.
nonisolated package enum LiveScreenFocusEvidence {
    package static func newlyFocused(in targets: [CGRect], before: CGImage, beforeBounds: CGRect,
                                     after: CGImage, afterBounds: CGRect) -> Int? {
        guard !Task.isCancelled, let old = LiveScreenPixels(image: before, frame: beforeBounds),
              let fresh = LiveScreenPixels(image: after, frame: afterBounds) else { return nil }
        let common = beforeBounds.intersection(afterBounds)
        var result: Int?
        for (index, target) in targets.enumerated() {
            guard !Task.isCancelled else { return nil }
            guard (12...420).contains(target.width), (10...110).contains(target.height),
                  common.contains(target.insetBy(dx: -8, dy: -8)),
                  interiorStayed(target, old: old, fresh: fresh), hasNewOutline(target, old: old, fresh: fresh) else { continue }
            guard result == nil else { return nil }
            result = index
        }
        return result
    }

    private static func interiorStayed(_ target: CGRect, old: LiveScreenPixels, fresh: LiveScreenPixels) -> Bool {
        var stable = 0
        for y in [0.25, 0.5, 0.75] {
            for x in [0.25, 0.5, 0.75] {
                let point = CGPoint(x: target.minX + target.width * x, y: target.minY + target.height * y)
                if let a = old.colour(at: point), let b = fresh.colour(at: point), a.distance(to: b) < 0.08 { stable += 1 }
            }
        }
        return stable >= 7
    }

    private static func hasNewOutline(_ target: CGRect, old: LiveScreenPixels, fresh: LiveScreenPixels) -> Bool {
        func edge(horizontal: Bool, far: Bool) -> Bool {
            let sign: CGFloat = far ? 1 : -1
            let outer = horizontal
                ? (far ? target.maxY : target.minY)
                : (far ? target.maxX : target.minX)
            let start = horizontal ? target.minX : target.minY
            let length = horizontal ? target.width : target.height
            return [-3.0, -1, 0, 1, 3, 5].contains { shift in
                var stops = 0
                for step in 1...9 {
                    let parallel = start + length * CGFloat(step) / 10
                    func point(_ offset: CGFloat) -> CGPoint {
                        let cross = outer + sign * (shift + offset)
                        return horizontal ? CGPoint(x: parallel, y: cross) : CGPoint(x: cross, y: parallel)
                    }
                    guard let oldInk = old.colour(at: point(0)), let newInk = fresh.colour(at: point(0)),
                          let oldSide = old.colour(at: point(2.5)), let newSide = fresh.colour(at: point(2.5)),
                          oldInk.distance(to: newInk) >= 0.14, oldSide.distance(to: newSide) <= 0.08,
                          newInk.distance(to: newSide) >= oldInk.distance(to: oldSide) + 0.12 else { continue }
                    stops += 1
                }
                return stops >= 5
            }
        }
        let horizontal = [edge(horizontal: true, far: false), edge(horizontal: true, far: true)]
        let vertical = [edge(horizontal: false, far: false), edge(horizontal: false, far: true)]
        return (horizontal + vertical).filter { $0 }.count >= 3
    }
}
