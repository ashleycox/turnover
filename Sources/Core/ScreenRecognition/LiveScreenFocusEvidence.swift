// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics

/// Follow a focus outline after the user's own navigation key. This evidence locates the
/// reading cursor. It does not assign a role, provide a hit rectangle or send input.
nonisolated package enum LiveScreenFocusEvidence {
    package static func newlyFocused(in targets: [CGRect], before: CGImage, beforeBounds: CGRect,
                                     after: CGImage, afterBounds: CGRect) -> Int? {
        guard !targets.isEmpty, !Task.isCancelled, let old = LiveScreenPixels(image: before, frame: beforeBounds),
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

    /// Locate a newly painted focus enclosure when the reading tree has no matching control.
    /// Use only after a real navigation key, and confirm the result in a subsequent frame.
    package static func newOutline(before: CGImage, after: CGImage, frame: CGRect) -> CGRect? {
        guard !Task.isCancelled, frame.width.isFinite, frame.height.isFinite,
              before.width == after.width, before.height == after.height,
              let old = LiveScreenPixels(image: before, frame: frame),
              let fresh = LiveScreenPixels(image: after, frame: frame) else { return nil }
        let step = max(1, old.sampleSpacing, fresh.sampleSpacing, max(frame.width, frame.height) / 1_024)
        let width = Int(frame.width / step), height = Int(frame.height / step)
        guard width > 0, height > 0 else { return nil }
        var changed = [Bool](repeating: false, count: width * height)
        var changes = 0
        for row in 0..<height {
            guard !Task.isCancelled else { return nil }
            let y = frame.minY + (CGFloat(row) + 0.5) * step
            for column in 0..<width {
                let point = CGPoint(x: frame.minX + (CGFloat(column) + 0.5) * step, y: y)
                guard let a = old.colour(at: point), let b = fresh.colour(at: point), a.distance(to: b) >= 0.085 else {
                    continue
                }
                changes += 1
                if changes > min(width * height / 9, 42_000) { return nil }
                changed[row * width + column] = true
            }
        }
        guard changes >= 22 else { return nil }

        var result: CGRect?
        for seed in changed.indices where changed[seed] {
            guard !Task.isCancelled else { return nil }
            let limits = component(from: seed, in: &changed, width: width, height: height)
            let candidate = CGRect(x: frame.minX + limits.minX * step, y: frame.minY + limits.minY * step,
                                   width: limits.width * step, height: limits.height * step)
            guard (15...420).contains(candidate.width), (10...110).contains(candidate.height),
                  frame.contains(candidate.insetBy(dx: -6, dy: -6)),
                  interiorStayed(candidate, old: old, fresh: fresh),
                  outlineAppeared(candidate, old: old, fresh: fresh, step: step) else { continue }
            guard result == nil else { return nil }
            result = candidate
        }
        return result
    }

    private static func component(from seed: Int, in changed: inout [Bool], width: Int, height: Int) -> CGRect {
        var minX = seed % width, maxX = minX, minY = seed / width, maxY = minY
        var pending = [seed]
        changed[seed] = false
        // Bridge a one-sample gap between dots without filling gaps between nearby controls.
        while let index = pending.popLast() {
            let x = index % width, y = index / width
            minX = min(x, minX)
            maxX = max(x, maxX)
            minY = min(y, minY)
            maxY = max(y, maxY)
            for row in max(0, y - 2)...min(height - 1, y + 2) {
                for column in max(0, x - 2)...min(width - 1, x + 2) {
                    let neighbour = row * width + column
                    if changed[neighbour] {
                        changed[neighbour] = false
                        pending.append(neighbour)
                    }
                }
            }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    private static func outlineAppeared(_ rect: CGRect, old: LiveScreenPixels, fresh: LiveScreenPixels, step: CGFloat) -> Bool {
        func edge(horizontal: Bool, far: Bool) -> Bool {
            let direction: CGFloat = far ? 1 : -1
            let line = horizontal ? (far ? rect.maxY : rect.minY) : (far ? rect.maxX : rect.minX)
            let start = horizontal ? rect.minX : rect.minY
            let length = horizontal ? rect.width : rect.height
            let spacing = max(step, length / 200)
            let along = stride(from: start + length * 0.12 + spacing / 2, to: start + length * 0.88, by: spacing)
            return [-1.5, -0.5, 0.5].contains { offset in
                var arrived = 0, departed = 0, count = 0
                for position in along {
                    count += 1
                    func point(_ flank: CGFloat) -> CGPoint {
                        let cross = line + direction * (offset * step + flank)
                        return horizontal ? CGPoint(x: position, y: cross) : CGPoint(x: cross, y: position)
                    }
                    guard let before = old.colour(at: point(0)), let after = fresh.colour(at: point(0)),
                          let oldFlank = old.colour(at: point(step * 2.5)), let newFlank = fresh.colour(at: point(step * 2.5)),
                          before.distance(to: after) >= 0.085, oldFlank.distance(to: newFlank) <= 0.085 else { continue }
                    let contrast = after.distance(to: newFlank) - before.distance(to: oldFlank)
                    if contrast >= 0.10 { arrived += 1 }
                    if contrast <= -0.10 { departed += 1 }
                }
                return arrived >= max(3, Int(Double(count) * 0.30)) && arrived > departed * 2
            }
        }
        return [edge(horizontal: true, far: false), edge(horizontal: true, far: true),
                edge(horizontal: false, far: false), edge(horizontal: false, far: true)].filter { $0 }.count >= 3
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
