// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

nonisolated package enum LiveScreenInspection {
    package static func nearby(_ target: CGRect, in frame: CGRect, includingIconContext: Bool = false) -> CGRect? {
        guard !target.isEmpty, frame.intersects(target) else { return nil }
        let width = min(frame.width, 310), height = min(frame.height, includingIconContext ? 260 : 192)
        let x = min(max(target.midX - width / 2, frame.minX), frame.maxX - width)
        let y = min(max(target.midY - height / 2, frame.minY), frame.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    @concurrent static func read(_ target: LiveScreenObservation, previous: LiveScreenFrame,
                                 fresh: LiveScreenFrame) async -> LiveScreenObservation? {
        guard !Task.isCancelled, previous.window == fresh.window, target.role != .passwordEdit,
              target.bounds.width <= 480, target.bounds.height <= 150 else { return nil }
        let evidence = target.bounds.union(target.evidenceRect ?? target.bounds)
        let context = evidence.insetBy(dx: -64, dy: -42).intersection(fresh.imageBounds)
        guard let crop = fresh.cropWithBounds(context) else { return nil }
        let observations: [LiveScreenObservation]
        if target.hitRect != nil {
            observations = LiveScreenDetail.recover(crop.image, frame: crop.bounds, accurateText: false, previousToggles: [])
        } else {
            observations = LiveScreenDetection.scan(crop.image, frame: crop.bounds).observations
        }
        return Task.isCancelled ? nil : matching(target, in: observations)
    }

    package static func matching(_ target: LiveScreenObservation, in observations: [LiveScreenObservation]) -> LiveScreenObservation? {
        let reference = target.hitRect ?? target.bounds
        let candidates = observations.filter { candidate in
            guard candidate.role == target.role, candidate.role != .passwordEdit,
                  target.label.isEmpty || target.label.compare(candidate.label, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame else { return false }
            let current = candidate.hitRect ?? candidate.bounds
            return LiveScreenGeometry.near(reference, current, within: 7)
        }
        return candidates.count == 1 ? candidates.first : nil
    }
}
