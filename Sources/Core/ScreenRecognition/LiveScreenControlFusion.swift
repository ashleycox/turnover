// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

nonisolated package enum LiveScreenControlFusion {
    package typealias Proposal = LiveScreenControlDetector.Proposal

    struct Guidance: Sendable {
        let proposals: [Proposal]
        let priority: [CGRect]
        let peripheralMarks: [CGRect]
        let alternate: [LiveScreenObservation]
    }

    @concurrent static func guide(using detector: LiveScreenControlDetector?, image: CGImage, frame: CGRect,
                                  plan: LiveScreenDetailPlan, allowAlternateScale: Bool = true) async -> Guidance? {
        guard !Task.isCancelled else { return nil }
        async let alternate = allowAlternateScale ? alternateScale(using: detector, image: image, frame: frame) : []
        guard let detector else {
            let controls = await alternate
            return controls.isEmpty ? nil : Guidance(proposals: [], priority: [], peripheralMarks: [], alternate: controls)
        }
        let layout = LiveScreenControlRows.peripheralLayout(in: image, frame: frame)
        let guided = plan.addingPeripheralRows(layout.regions)
        let prediction = await predict(using: detector, image: image, frame: frame, plan: guided, includePeripheralRows: false)
        return await Guidance(proposals: prediction.proposals, priority: guided.precision, peripheralMarks: layout.marks,
                              alternate: alternate)
    }

    @concurrent static func reread(_ guidance: Guidance?, image: CGImage, frame: CGRect, existing: [LiveScreenObservation],
                                   previousToggles: [LiveScreenDetection.ToggleReference]) async -> [LiveScreenObservation] {
        guard !Task.isCancelled, let guidance else { return [] }
        let recovered = recover(guidance.proposals, in: image, frame: frame, existing: existing,
                                previousToggles: previousToggles, priority: guidance.priority, peripheralMarks: guidance.peripheralMarks)
        guard !Task.isCancelled, !guidance.alternate.isEmpty else { return recovered }
        let known = existing + recovered
        let measured = guidance.alternate.filter { item in
            guard let hit = item.hitRect else { return false }
            return !known.contains { other in
                guard let otherHit = other.hitRect else { return false }
                return otherHit.contains(center(hit)) || hit.contains(center(otherHit))
            }
        }
        return LiveScreenDetail.merge(recovered, adding: measured)
    }

    @concurrent private static func alternateScale(using detector: LiveScreenControlDetector?, image: CGImage,
                                                   frame: CGRect) async -> [LiveScreenObservation] {
        guard frame.width > 0, frame.height > 0, !Task.isCancelled else { return [] }
        let backing = min(CGFloat(image.width) / frame.width, CGFloat(image.height) / frame.height)
        let scale: CGFloat, raster: CGImage
        if backing > 2.20, let sampled = downsample(image, frame: frame) {
            // Some small marks survive the downsample better than Vision's direct high-density request.
            scale = 1
            raster = sampled
        } else if backing < 1.42, frame.width >= 2_100, frame.height >= 1_100 {
            // A large logical surface can present a Retina raster with controls twice as wide in points.
            scale = 2
            raster = image
        } else { return [] }
        let measurement = LiveScreenMeasurement(scale: scale, origin: frame.origin)
        let detected = await LiveScreenDetection.detectProfiled(raster, frame: frame.applying(measurement.toAnalysis),
                                                                 includeDetail: true, detector: detector,
                                                                 allowAlternateScale: false)
        guard !Task.isCancelled else { return [] }
        return detected.observations.filter(groundedControl).map(measurement.screen)
    }

    private static func groundedControl(_ item: LiveScreenObservation) -> Bool {
        guard item.hitRect != nil, item.allowsVisualVerification, item.keyboardChoiceIndex == nil,
              !item.keyboardChoiceUsesSpace else { return false }
        switch item.role {
        case .button: return item.glyphBounds != nil || !item.label.isEmpty
        case .slider: return item.slider != nil && item.value != nil
        case .checkBox, .radioButton: return item.state.isChecked != nil
        case .popUpButton: return !item.label.isEmpty && item.value != nil
        case .editableText, .searchField:
            return !item.label.isEmpty && item.evidenceRect != nil &&
                (item.state.isFocused == true || item.value != nil || item.hasIndependentShapeEvidence)
        default: return false
        }
    }

    private static func downsample(_ image: CGImage, frame: CGRect) -> CGImage? {
        let scale = min(1.5, 3_072 / max(frame.width, frame.height))
        guard let color = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: max(1, Int((frame.width * scale).rounded())),
                                      height: max(1, Int((frame.height * scale).rounded())), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: color, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        return context.makeImage()
    }

    @concurrent static func predict(using detector: LiveScreenControlDetector, image: CGImage, frame: CGRect,
                                    plan original: LiveScreenDetailPlan,
                                    includePeripheralRows: Bool = true) async -> LiveScreenControlDetector.Inference {
        let plan = includePeripheralRows
            ? original.addingPeripheralRows(LiveScreenControlRows.peripheralRegions(in: image, frame: frame)) : original
        // Candidate images or text with no confirmed control give the native-scale scan a place to start.
        let context = await detector.infer(in: image, frame: frame, priorityAreas: plan.contextual,
                                           tileLimit: 8, minimumConfidence: 0.30)
        guard !Task.isCancelled, !plan.precision.isEmpty else { return context }
        let precise = await detector.infer(in: image, frame: frame,
            priorityAreas: plan.precision, tileLimit: plan.precision.count, minimumConfidence: 0.30, precision: true)
        return LiveScreenControlDetector.Inference(
            proposals: LiveScreenControlDetector.merged(context.proposals + precise.proposals),
            tiles: context.tiles + precise.tiles
        )
    }

    static func recover(_ proposals: [Proposal], in image: CGImage, frame: CGRect,
                        existing: [LiveScreenObservation], previousToggles: [LiveScreenDetection.ToggleReference],
                        priority: [CGRect] = [], peripheralMarks: [CGRect] = []) -> [LiveScreenObservation] {
        guard let transform = LiveScreenPixelTransform(
            pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height), points: frame
        ) else { return [] }
        func rank(_ proposal: Proposal) -> Float {
            proposal.confidence + (proposal.role == .button ? 0 : 0.13) +
                (priority.contains(where: { $0.contains(center(proposal.bounds)) }) ? 0.16 : 0)
        }
        let candidates = proposals.filter { proposal in
            proposal.role != .progressBar &&
                (proposal.role != .button || proposal.confidence >= 0.42) &&
                !existing.contains { blocks(proposal, existing: $0) }
        }.sorted { rank($0) > rank($1) }
        var result: [LiveScreenObservation] = []
        var covered: [CGRect] = []
        let started = ContinuousClock.now
        let limit = priority.isEmpty ? 2 : 4
        for proposal in candidates {
            guard !Task.isCancelled else { return [] }
            guard covered.count < limit, covered.count < 2 || started.duration(to: .now) < .milliseconds(110) else { break }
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
        let glyphs = LiveScreenGlyphCandidates.read(proposals, image: image, frame: frame,
                                                    existing: existing + result, observedMarks: peripheralMarks)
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
