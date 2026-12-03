// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreML
import Foundation
import Vision

/// This evaluation reads only recorded, public fixtures and never offers a click target.
func evaluateFusion(modelURL: URL, fixtureFolder: URL, liveResults: [LiveResult]) async throws {
    let configuration = MLModelConfiguration()
    configuration.computeUnits = .all
    let detector = try ScreenParser(modelURL, configuration: configuration)
    let fixtures = try loadFixtures(fixtureFolder)
    guard !fixtures.isEmpty, fixtures.count == liveResults.count else { throw ProfileError.badImage }
    var comparisons: [FusionMethod: [MatchResult]] = [:]
    for fixture in fixtures {
        guard let live = liveResults.first(where: { $0.fixture == fixture.name }) else { throw ProfileError.badImage }
        let image = try image(at: fixtureFolder.appendingPathComponent(fixture.name + ".png"))
        let bounds = CGRect(origin: .zero, size: fixture.points)
        let full = try await detector.detect([Tile(image: image, source: bounds, interior: bounds)]).findings
        let vision = live.observations.map { Finding(role: modelRole($0.role), rect: $0.rect, score: 1) }
        let actionable = zip(live.observations, vision).compactMap { $0.0.hasHitRect == true ? $0.1 : nil }
        let typed = vision.filter { interactiveRoles.contains($0.role) }
        let icons = vision.filter { $0.role == "image" }
        let agree = actionable.filter { item in full.contains { $0.role == item.role && corroborates($0.rect, item.rect) } }
        let suggestions = corroboratedButtons(full, icons: icons, typed: typed, minimumConfidence: 0.5)
        let lessCertainSuggestions = corroboratedButtons(full, icons: icons, typed: typed, minimumConfidence: 0.25)
        let contourSuggestions = full.filter { candidate in
            candidate.role == "button" && !typed.contains(where: { $0.rect.contains(center(candidate.rect)) })
                && hasLocalGlyph(candidate.rect, image: image, frame: bounds)
        }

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
        let candidates: [FusionMethod: [Finding]] = [
            .vision: vision, .model: full, .agreement: agree,
            .wholeSuggestion: typed + suggestions, .lessCertain: typed + lessCertainSuggestions,
            .localContour: typed + contourSuggestions, .cropSuggestion: typed + glyphSuggestions,
            .oracle96: oracle96, .oracle160: oracle160, .oracle256: oracle256,
        ]
        for method in FusionMethod.allCases {
            let targets = method.isOracle ? buttons : fixture.controls
            let scoring = Fixture(name: fixture.name, width: fixture.width, height: fixture.height,
                                  controls: targets, sparse: fixture.sparse)
            let found = candidates[method] ?? []
            comparisons[method, default: []].append(scoreMatches(found, fixture: scoring))
            print("  \(method.rawValue): \(score(found, fixture: scoring))")
        }
    }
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

private func hasLocalGlyph(_ rect: CGRect, image: CGImage, frame: CGRect) -> Bool {
    let size = min(rect.width, rect.height)
    guard size >= 10, max(rect.width, rect.height) <= size * 1.8,
          max(rect.width, rect.height) <= 90,
          let crop = nativeCrop(image, frame: frame, center: center(rect), side: 240) else { return false }
    let handler = VNImageRequestHandler(cgImage: crop.image)
    for polarity in [true, false] {
        let request = VNDetectContoursRequest()
        request.detectsDarkOnLight = polarity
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
