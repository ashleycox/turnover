// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreImage
import CoreML
import Foundation
import Vision

/// This evaluation reads only recorded, public fixtures and never offers a click target.
func evaluateFusion(modelURL: URL, fixtureFolder: URL, liveResults: [LiveResult], showDetails: Bool) async throws {
    let configuration = MLModelConfiguration()
    configuration.computeUnits = .all
    let detector = try ScreenParser(modelURL, configuration: configuration)
    let imageContext = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
    let fixtures = try loadFixtures(fixtureFolder)
    guard !fixtures.isEmpty, fixtures.count == liveResults.count else { throw ProfileError.badImage }
    var comparisons: [FusionMethod: [MatchResult]] = [:]
    var evidence: [EvidenceReport] = []
    var adjustedEvidence: [EvidenceReport] = []
    for fixture in fixtures {
        guard let live = liveResults.first(where: { $0.fixture == fixture.name }) else { throw ProfileError.badImage }
        let image = try image(at: fixtureFolder.appendingPathComponent(fixture.name + ".png"))
        let bounds = CGRect(origin: .zero, size: fixture.points)
        let full = try await detector.detect([Tile(image: image, source: bounds, interior: bounds)]).findings
        let vision = live.findings()
        let actionable = live.findings(withHitRegion: true)
        let readOnly = live.findings(withHitRegion: false)
        let typed = vision.filter { interactiveRoles.contains($0.role) }
        let icons = vision.filter { $0.role == "image" }
        let agree = actionable.filter { item in full.contains { $0.role == item.role && corroborates($0.rect, item.rect) } }
        let suggestions = corroboratedButtons(full, icons: icons, typed: typed, minimumConfidence: 0.5)
        let lessCertainSuggestions = corroboratedButtons(full, icons: icons, typed: typed, minimumConfidence: 0.25)
        var contourSuggestions: [Finding] = []
        var adjustedSuggestions: [Finding] = []
        for candidate in full where candidate.role == "button" && !typed.contains(where: { $0.rect.contains(center(candidate.rect)) }) {
            guard let crop = localGlyphCrop(candidate.rect, image: image, frame: bounds) else { continue }
            if hasLocalGlyph(candidate.rect, crop: crop, image: crop.image) {
                contourSuggestions.append(candidate)
            } else if hasAdjustedLocalGlyph(candidate.rect, crop: crop, using: imageContext) {
                adjustedSuggestions.append(candidate)
            }
        }
        let report = EvidenceReport(fixture: fixture, actionable: actionable, hints: readOnly + contourSuggestions)
        evidence.append(report)
        let allContourSuggestions = contourSuggestions + adjustedSuggestions
        let adjustedReport = EvidenceReport(fixture: fixture, actionable: actionable, hints: readOnly + allContourSuggestions)
        adjustedEvidence.append(adjustedReport)

        // Real crops use the independent Visual detector's untyped glyph geometry. Ground-truth crops are an
        // explicitly labelled upper bound that answers whether scale alone can rescue a missed toolbar icon.
        let glyphCrops = icons.compactMap { nativeCrop(image, frame: bounds, center: center($0.rect), side: 160) }
        let glyphProposals = try await detector.detect(glyphCrops).findings
        let glyphSuggestions = corroboratedButtons(glyphProposals, icons: icons, typed: typed, minimumConfidence: 0.5)
        let buttons = fixture.controls.filter { $0.role == "button" }
        let oracle96 = try await oracle(buttons, side: 96, image: image, frame: bounds, detector: detector)
        let oracle160 = try await oracle(buttons, side: 160, image: image, frame: bounds, detector: detector)
        let oracle256 = try await oracle(buttons, side: 256, image: image, frame: bounds, detector: detector)

        print("\(fixture.name): \(glyphCrops.count) Vision glyph crops, \(suggestions.count) whole-frame, \(contourSuggestions.count) local contour and \(glyphSuggestions.count) glyph crop suggestions")
        for finding in contourSuggestions {
            print("  model and local contour at x \(Int(finding.rect.midX)), y \(Int(finding.rect.midY))")
        }
        for finding in adjustedSuggestions {
            print("  model and contrast-adjusted local contour at x \(Int(finding.rect.midX)), y \(Int(finding.rect.midY))")
        }
        let candidates: [FusionMethod: [Finding]] = [
            .vision: vision, .model: full, .agreement: agree,
            .wholeSuggestion: typed + suggestions, .lessCertain: typed + lessCertainSuggestions,
            .localContour: typed + contourSuggestions, .cropSuggestion: typed + glyphSuggestions,
            .adjustedContour: typed + allContourSuggestions,
            .oracle96: oracle96, .oracle160: oracle160, .oracle256: oracle256,
        ]
        for method in FusionMethod.allCases {
            let targets = method.isOracle ? buttons : fixture.controls
            let scoring = fixture.withTargets(targets)
            let found = candidates[method] ?? []
            comparisons[method, default: []].append(scoreMatches(found, fixture: scoring))
            print("  \(method.rawValue): \(score(found, fixture: scoring))")
        }
        if showDetails {
            adjustedReport.printTargets(vision: vision, model: full)
        }
    }
    printCoverage("Vision and local contour coverage", evidence: evidence)
    printCoverage("Vision and contrast-adjusted local contour coverage", evidence: adjustedEvidence)
    let sparse = fixtures.contains { $0.sparse == true }
    for method in FusionMethod.allCases {
        let evaluated = comparisons[method] ?? []
        let matched = evaluated.flatMap(\.matched), missed = evaluated.flatMap(\.missed), other = evaluated.flatMap(\.other)
        let roles = Set((matched + missed).map(\.role) + other.map(\.role)).sorted()
        let extra = method.isOracle ? "other roles in target crops" : sparse ? "unverified" : "false"
        print("\(method.rawValue) total: \(matched.count)/\(matched.count + missed.count) matched, \(other.count) \(extra)")
        for role in roles {
            let correct = matched.count { $0.role == role }
            let total = correct + missed.count { $0.role == role }
            print("  \(role): \(correct)/\(total) matched, \(other.count { $0.role == role }) \(extra)")
        }
    }
}

private enum FusionMethod: String, CaseIterable {
    case vision = "Vision"
    case model = "ScreenParser"
    case agreement = "Existing actionable Vision controls corroborated by ScreenParser"
    case wholeSuggestion = "Vision plus read-only whole-frame icon suggestions at 0.50"
    case lessCertain = "Vision plus read-only whole-frame icon suggestions at 0.25"
    case localContour = "Vision plus read-only model buttons with local contour evidence"
    case adjustedContour = "Vision plus read-only model buttons with contrast-adjusted local contour evidence"
    case cropSuggestion = "Vision plus read-only glyph crop suggestions"
    case oracle96 = "Annotated button crop 96 px"
    case oracle160 = "Annotated button crop 160 px"
    case oracle256 = "Annotated button crop 256 px"

    var isOracle: Bool { self == .oracle96 || self == .oracle160 || self == .oracle256 }
}

private func center(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

private func corroborates(_ a: CGRect, _ b: CGRect) -> Bool {
    overlap(a, b) >= 0.35 && a.contains(center(b)) && b.contains(center(a))
}

private func corroboratedButtons(_ found: [Finding], icons: [Finding], typed: [Finding], minimumConfidence: Float) -> [Finding] {
    // Both sources can see a glyph. That supports a read-only hint and does not prove interactivity.
    icons.compactMap { icon in
        guard !typed.contains(where: { $0.rect.contains(center(icon.rect)) }) else { return nil }
        let proposals = found.filter { $0.score >= minimumConfidence && corroborates($0.rect, icon.rect) }
        guard let best = proposals.max(by: { $0.score < $1.score }), best.role == "button",
              proposals.allSatisfy({ $0.role == "button" }),
              icons.count(where: { corroborates(best.rect, $0.rect) }) == 1 else { return nil }
        return Finding(role: "button", rect: icon.rect, score: best.score)
    }
}

private func printCoverage(_ description: String, evidence: [EvidenceReport]) {
    let actionable = evidence.reduce(0) { $0 + $1.actionable.matched.count }
    let hints = evidence.reduce(0) { $0 + $1.readOnly.matched.count }
    let misses = evidence.reduce(0) { $0 + $1.readOnly.missed.count }
    print("\(description): \(actionable) with hit regions, \(hints) read-only, \(misses) missed")
}

private func localGlyphCrop(_ rect: CGRect, image: CGImage, frame: CGRect) -> Tile? {
    let size = min(rect.width, rect.height)
    guard size >= 10, max(rect.width, rect.height) <= size * 1.8,
          max(rect.width, rect.height) <= 90 else { return nil }
    return nativeCrop(image, frame: frame, center: center(rect), side: 240)
}

private func hasAdjustedLocalGlyph(_ rect: CGRect, crop: Tile, using context: CIContext) -> Bool {
    if hasLocalGlyph(rect, crop: crop, image: crop.image, contrast: 1) { return true }
    // Check for low-contrast shadow detail only around the model proposal.
    let adjusted = CIImage(cgImage: crop.image)
        .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        .applyingFilter("CIGammaAdjust", parameters: ["inputPower": 0.35])
    guard let image = context.createCGImage(adjusted, from: adjusted.extent) else { return false }
    return hasLocalGlyph(rect, crop: crop, image: image, contrast: 1)
}

private func hasLocalGlyph(_ rect: CGRect, crop: Tile, image: CGImage, contrast: Float? = nil) -> Bool {
    let size = min(rect.width, rect.height)
    let handler = VNImageRequestHandler(cgImage: image)
    for polarity in [true, false] {
        let request = VNDetectContoursRequest()
        request.detectsDarkOnLight = polarity
        if let contrast { request.contrastAdjustment = contrast }
        guard (try? handler.perform([request])) != nil, let observation = request.results?.first else { continue }
        // The broad crop keeps the glyph away from the image border. A local native-pixel contour only corroborates
        // that a compact mark exists. The mark may still be decorative.
        func containsMark(_ contour: VNContour) -> Bool {
            let box = contour.normalizedPath.boundingBoxOfPath
            let shape = CGRect(x: crop.source.minX + box.minX * crop.source.width,
                               y: crop.source.minY + (1 - box.maxY) * crop.source.height,
                               width: box.width * crop.source.width, height: box.height * crop.source.height)
            let shrunk = rect.insetBy(dx: rect.width * 0.15, dy: rect.height * 0.15)
            return (shrunk.contains(center(shape)) && contour.pointCount >= 6 && min(shape.width, shape.height) >= size * 0.35
                    && rect.insetBy(dx: -2, dy: -2).contains(shape)) || contour.childContours.contains(where: containsMark)
        }
        if observation.topLevelContours.contains(where: containsMark) { return true }
    }
    return false
}

private func nativeCrop(_ image: CGImage, frame: CGRect, center: CGPoint, side: Int) -> Tile? {
    let sx = CGFloat(image.width) / frame.width, sy = CGFloat(image.height) / frame.height
    let w = min(side, image.width), h = min(side, image.height)
    let x = Int((center.x * sx - CGFloat(w) / 2).rounded()).clamped(to: 0...(image.width - w))
    let y = Int((center.y * sy - CGFloat(h) / 2).rounded()).clamped(to: 0...(image.height - h))
    guard let crop = image.cropping(to: CGRect(x: x, y: y, width: w, height: h)) else { return nil }
    let source = CGRect(x: CGFloat(x) / sx, y: CGFloat(y) / sy, width: CGFloat(w) / sx, height: CGFloat(h) / sy)
    return Tile(image: crop, source: source, interior: source)
}

private func oracle(_ targets: [Control], side: Int, image: CGImage, frame: CGRect, detector: ScreenParser) async throws -> [Finding] {
    var proposals: [Finding] = []
    for target in targets {
        guard let crop = nativeCrop(image, frame: frame, center: center(target.rect), side: side) else { continue }
        let found = try await detector.detect([crop]).findings
        // Only score the crop's annotated target. A neighbouring button outside it is unexamined.
        let local = found.filter { target.rect.contains(center($0.rect)) && $0.rect.width <= target.width * 1.5
            && $0.rect.height <= target.height * 1.5 }
        if let best = local.max(by: { $0.score < $1.score }) { proposals.append(best) }
    }
    return proposals
}

private extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int { Swift.max(range.lowerBound, Swift.min(self, range.upperBound)) }
}
