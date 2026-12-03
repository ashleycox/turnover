// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

nonisolated package enum LiveScreenControlFusion {
    package typealias Proposal = LiveScreenControlDetector.Proposal

    @concurrent static func reread(using detector: LiveScreenControlDetector, image: CGImage, frame: CGRect, areas: [CGRect],
                       existing: [LiveScreenObservation],
                       previousToggles: [LiveScreenDetection.ToggleReference]) async -> [LiveScreenObservation] {
        // Candidate images or text with no confirmed control give the native-scale scan a place to start.
        let proposals = await detector.proposals(in: image, frame: frame, priorityAreas: areas, tileLimit: 8, minimumConfidence: 0.30)
        return recover(proposals, in: image, frame: frame, existing: existing, previousToggles: previousToggles)
    }

    static func recover(_ proposals: [Proposal], in image: CGImage, frame: CGRect,
                        existing: [LiveScreenObservation], previousToggles: [LiveScreenDetection.ToggleReference]) -> [LiveScreenObservation] {
        guard let transform = LiveScreenPixelTransform(
            pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height), points: frame
        ) else { return [] }
        let candidates = proposals.filter { proposal in
            proposal.role != .progressBar &&
                (proposal.role != .button || proposal.confidence >= 0.42) &&
                !existing.contains { blocks(proposal, existing: $0) }
        }.sorted {
            let a = $0.confidence + ($0.role == .button ? 0 : 0.13)
            let b = $1.confidence + ($1.role == .button ? 0 : 0.13)
            return a > b
        }
        var result: [LiveScreenObservation] = []
        var covered: [CGRect] = []
        for proposal in candidates {
            guard !Task.isCancelled else { return [] }
            guard covered.count < 2 else { break }
            var bounds = proposal.bounds.insetBy(dx: -max(42, proposal.bounds.width * 0.28), dy: -36)
            if proposal.role == .checkBox || proposal.role == .radioButton { bounds.size.width += 76 }
            if proposal.role == .radioButton {
                let left = min(145, max(96, proposal.bounds.width * 7))
                bounds.origin.x -= left
                bounds.size.width += left
            }
            bounds = bounds.intersection(frame)
            guard !covered.contains(where: { $0.contains(proposal.bounds) }), let rect = transform.pixelCrop(forScreenRect: bounds),
                  let crop = image.cropping(to: rect) else { continue }
            let region = transform.screenRect(forPixels: rect)
            covered.append(region)
            let local = LiveScreenDetail.recover(crop, frame: region, accurateText: false, previousToggles: previousToggles,
                                                 proposals: candidates.filter { region.contains($0.bounds) })
            let supported = corroborated(local, by: candidates)
            result = LiveScreenDetail.merge(result, adding: supported)
        }
        let glyphs = LiveScreenGlyphCandidates.read(proposals, image: image, frame: frame, existing: existing + result)
        return LiveScreenDetail.merge(result, adding: glyphs)
    }

    package static func corroborated(_ observed: [LiveScreenObservation], by proposals: [Proposal]) -> [LiveScreenObservation] {
        func agrees(_ item: LiveScreenObservation) -> Bool {
            guard let hit = item.hitRect else { return false }
            return proposals.contains { $0.role == item.role && overlaps($0.bounds, hit) }
        }
        return observed.filter { item in
            if agrees(item) { return true }
            // A proposal can locate a verified radio pair even when the other ring was missed.
            guard item.role == .radioButton, item.hitRect != nil, item.state.isChecked != nil,
                  let parent = item.parentKey else { return false }
            return observed.contains { $0.role == .radioButton && $0.parentKey == parent && agrees($0) }
        }
    }

    private static func blocks(_ proposal: Proposal, existing item: LiveScreenObservation) -> Bool {
        if item.role == .progressBar || item.keyboardChoiceIndex != nil {
            return item.bounds.contains(center(proposal.bounds))
        }
        guard let hit = item.hitRect else { return false }
        return overlaps(proposal.bounds, hit) && (proposal.role != item.role || item.state.isChecked != nil ||
            (item.role != .checkBox && item.role != .radioButton))
    }

    static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        guard a.contains(center(b)), b.contains(center(a)) else { return false }
        let shared = a.intersection(b)
        return shared.width * shared.height >= 0.34 * max(a.width * a.height, b.width * b.height)
    }

    private static func center(_ rect: CGRect) -> CGPoint {
        CGPoint(x: rect.midX, y: rect.midY)
    }
}
