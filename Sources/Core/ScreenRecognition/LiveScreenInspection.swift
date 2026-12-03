// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

nonisolated package enum LiveScreenInspection {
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
        if let found = matching(target, in: observations), !Task.isCancelled { return found }
        guard #available(macOS 27.0, *), !Task.isCancelled, target.label.isEmpty,
              [.image, .button].contains(target.role), previous.matches(fresh, in: evidence),
              let icon = fresh.crop(target.bounds), let label = await LiveScreenIconLabels.label(for: icon) else { return nil }
        var described = target
        described.label = label
        return described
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
