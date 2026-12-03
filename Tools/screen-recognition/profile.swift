// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreML
import CoreVideo
import Foundation
import ImageIO

enum ProfileError: Error {
    case usage, badImage, badModel, missingPixels
}

struct Control: Codable {
    let role: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let hasHitRect: Bool?

    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

struct Fixture: Codable {
    let name: String
    let width: Double
    let height: Double
    let controls: [Control]
    let sparse: Bool?

    var points: CGSize { CGSize(width: width, height: height) }

    func withTargets(_ targets: [Control]) -> Fixture {
        Fixture(name: name, width: width, height: height, controls: targets, sparse: sparse)
    }
}

struct LiveResult: Decodable {
    let fixture: String
    let observations: [Control]
    let milliseconds: Double

    func findings(withHitRegion: Bool? = nil) -> [Finding] {
        observations.compactMap { observation in
            if let withHitRegion, (observation.hasHitRect == true) != withHitRegion { return nil }
            return Finding(role: modelRole(observation.role), rect: observation.rect, score: 1)
        }
    }
}

struct Finding {
    let role: String
    let rect: CGRect
    let score: Float
}

private struct Input {
    let provider: MLDictionaryFeatureProvider
    let source: CGRect
    let fitted: CGRect
}

struct Tile {
    let image: CGImage
    let source: CGRect
    let interior: CGRect
}

let interactiveRoles: Set<String> = [
    "button", "checkbox", "radiobox", "select", "slider", "text input", "switch", "link", "tab", "menu item",
]

func modelRole(_ role: String) -> String {
    switch role.lowercased().replacingOccurrences(of: "_", with: " ") {
    case "utility button": "button"
    case "check box": "checkbox"
    case "radio box", "radio button", "radiobutton": "radiobox"
    case "dropdown", "drop down", "select box", "popupbutton", "popup button": "select"
    case "text field", "textbox", "textinput", "editabletext", "search field", "searchfield": "text input"
    case "menuitem": "menu item"
    case "toggles": "switch"
    default: role.lowercased().replacingOccurrences(of: "_", with: " ")
    }
}

func image(at path: URL) throws -> CGImage {
    guard let source = CGImageSourceCreateWithURL(path as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw ProfileError.badImage }
    return image
}

private func tiles(_ image: CGImage, source: CGRect, side: Int?) -> [Tile] {
    guard let side else { return [Tile(image: image, source: source, interior: source)] }
    func starts(_ length: Int) -> [Int] {
        let end = max(0, length - side)
        return Array(stride(from: 0, to: end, by: side * 4 / 5)) + [end]
    }
    let xs = starts(image.width), ys = starts(image.height)
    let scaleX = source.width / CGFloat(image.width), scaleY = source.height / CGFloat(image.height)
    func intervals(_ starts: [Int], index: Int, length: Int) -> (Double, Double) {
        let start = index == 0 ? 0 : Double(starts[index - 1] + side + starts[index]) / 2
        let end = index == starts.count - 1 ? Double(length) : Double(starts[index] + side + starts[index + 1]) / 2
        return (start, end)
    }
    return ys.enumerated().flatMap { row, y in
        xs.enumerated().compactMap { column, x in
            let w = min(side, image.width - x), h = min(side, image.height - y)
            guard let crop = image.cropping(to: CGRect(x: x, y: y, width: w, height: h)) else { return nil }
            let (left, right) = intervals(xs, index: column, length: image.width)
            let (top, bottom) = intervals(ys, index: row, length: image.height)
            return Tile(image: crop,
                        source: CGRect(x: Double(x) * scaleX, y: Double(y) * scaleY,
                                       width: Double(w) * scaleX, height: Double(h) * scaleY),
                        interior: CGRect(x: left * scaleX, y: top * scaleY,
                                         width: (right - left) * scaleX, height: (bottom - top) * scaleY))
        }
    }
}

private func input(_ tile: Tile, width: Int, height: Int) throws -> Input {
    let image = tile.image
    let scale = min(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
    let fittedWidth = round(CGFloat(image.width) * scale)
    let fittedHeight = round(CGFloat(image.height) * scale)
    let fitted = CGRect(x: floor((CGFloat(width) - fittedWidth) / 2),
                        y: floor((CGFloat(height) - fittedHeight) / 2),
                        width: fittedWidth, height: fittedHeight)
    var buffer: CVPixelBuffer?
    let result = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                     [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
    guard result == kCVReturnSuccess, let buffer else { throw ProfileError.missingPixels }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info) else {
        throw ProfileError.missingPixels
    }
    context.setFillColor(gray: 114 / 255, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.interpolationQuality = .medium
    context.draw(image, in: CGRect(x: fitted.minX, y: CGFloat(height) - fitted.maxY,
                                  width: fitted.width, height: fitted.height))
    let provider = try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: buffer)])
    return Input(provider: provider, source: tile.source, fitted: fitted)
}

func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let intersection = a.intersection(b)
    let shared = intersection.width * intersection.height
    return shared / (a.width * a.height + b.width * b.height - shared)
}

private func findings<Value: BinaryFloatingPoint & MLShapedArrayScalar>(
    _ tensor: MLMultiArray, as type: Value.Type, labels: [String], input: Input, threshold: Float
) throws -> [Finding] {
    let shape = tensor.shape.map(\.intValue)
    let stride = tensor.strides.map(\.intValue)
    guard shape.count == 3, shape[0] == 1, shape[1] == labels.count + 4 else {
        throw ProfileError.badModel
    }
    return tensor.withUnsafeBufferPointer(ofType: type) { values in
        func value(_ channel: Int, _ anchor: Int) -> Float { Float(values[channel * stride[1] + anchor * stride[2]]) }
        var matches: [Finding] = []
        let scaleX = input.source.width / input.fitted.width
        let scaleY = input.source.height / input.fitted.height
        for anchor in 0..<shape[2] {
            var best = threshold
            var bestRole: String?
            for (index, label) in labels.enumerated() {
                let score = value(index + 4, anchor)
                if score >= best {
                    best = score
                    bestRole = label
                }
            }
            guard let bestRole else { continue }
            let w = CGFloat(value(2, anchor)), h = CGFloat(value(3, anchor))
            let x = CGFloat(value(0, anchor)) - w / 2, y = CGFloat(value(1, anchor)) - h / 2
            let rect = CGRect(x: input.source.minX + (x - input.fitted.minX) * scaleX,
                              y: input.source.minY + (y - input.fitted.minY) * scaleY,
                              width: w * scaleX, height: h * scaleY).intersection(input.source)
            if !rect.isNull, rect.width >= 1, rect.height >= 1 {
                matches.append(Finding(role: bestRole, rect: rect, score: best))
            }
        }
        return matches
    }
}

func deduplicate(_ matches: [Finding]) -> [Finding] {
    var unique: [Finding] = []
    for item in matches.sorted(by: { $0.score > $1.score }) where unique.count < 500 {
        if !unique.contains(where: { $0.role == item.role && overlap($0.rect, item.rect) >= 0.45 }) {
            unique.append(item)
        }
    }
    return unique
}

@available(macOS 14.4, *)
private func placement(_ url: URL, _ configuration: MLModelConfiguration) async throws -> String {
    let plan = try await MLComputePlan.load(contentsOf: url, configuration: configuration)
    guard case .program(let program) = plan.modelStructure, let main = program.functions["main"] else { return "N/A" }
    var count: [String: Int] = [:]
    for operation in main.block.operations where operation.operatorName != "const" {
        guard let usage = plan.deviceUsage(for: operation) else {
            count["unreported", default: 0] += 1
            continue
        }
        switch usage.preferred {
        case .cpu: count["CPU", default: 0] += 1
        case .gpu: count["GPU", default: 0] += 1
        case .neuralEngine: count["ANE", default: 0] += 1
        @unknown default: count["unknown", default: 0] += 1
        }
    }
    return count.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
}

struct MatchResult {
    let matched: [Control]
    let missed: [Control]
    let other: [Finding]
}

func scoreMatches(_ found: [Finding], fixture: Fixture) -> MatchResult {
    var remaining = fixture.controls
    var matched: [Control] = []
    var other: [Finding] = []
    let typed = found.filter { interactiveRoles.contains($0.role) }
    for candidate in typed.sorted(by: { $0.score > $1.score }) {
        let center = CGPoint(x: candidate.rect.midX, y: candidate.rect.midY)
        if let index = remaining.firstIndex(where: {
            $0.role == candidate.role && $0.rect.contains(center) && candidate.rect.width <= $0.width * 1.5
                && candidate.rect.height <= $0.height * 1.5
        }) {
            matched.append(remaining.remove(at: index))
        } else {
            other.append(candidate)
        }
    }
    return MatchResult(matched: matched, missed: remaining, other: other)
}

func score(_ found: [Finding], fixture: Fixture) -> String {
    let result = scoreMatches(found, fixture: fixture)
    let matched = result.matched.count
    if fixture.sparse == true {
        return "\(matched)/\(fixture.controls.count) annotated targets matched, \(result.other.count) other typed proposals"
    }
    let wrong = result.other.map { "\($0.role)@\(Int($0.rect.midX)),\(Int($0.rect.midY))" }
    return "\(matched)/\(fixture.controls.count) matched, \(wrong.count) false, missed [\(result.missed.map(\.role).joined(separator: ", "))], false [\(wrong.joined(separator: "; "))]"
}

struct EvidenceReport {
    let actionable: MatchResult
    let readOnly: MatchResult

    init(fixture: Fixture, actionable: [Finding], hints: [Finding]) {
        self.actionable = scoreMatches(actionable, fixture: fixture)
        readOnly = scoreMatches(hints, fixture: fixture.withTargets(self.actionable.missed))
    }

    func printTargets(vision: [Finding], model: [Finding] = []) {
        for target in readOnly.matched {
            print("  read-only match: \(describe(target.role, target.rect))")
        }
        for target in readOnly.missed {
            print("  missed: \(describe(target.role, target.rect))")
            printNearby(vision, from: "Vision", to: target.rect)
            printNearby(model, from: "ScreenParser", to: target.rect)
        }
    }

    private func printNearby(_ found: [Finding], from source: String, to target: CGRect) {
        let margin = max(8, min(target.width, target.height) / 2)
        let neighbourhood = target.insetBy(dx: -margin, dy: -margin)
        let nearby = found.filter { neighbourhood.intersects($0.rect) }
            .sorted { overlap($0.rect, target) > overlap($1.rect, target) }
            .prefix(3)
        guard !nearby.isEmpty else { return }
        print("    \(source): \(nearby.map { describe($0.role, $0.rect) }.joined(separator: ", "))")
    }

    private func describe(_ role: String, _ rect: CGRect) -> String {
        "\(role) at \(Int(rect.minX.rounded())),\(Int(rect.minY.rounded())) \(Int(rect.width.rounded()))×\(Int(rect.height.rounded()))"
    }
}

private func milliseconds(_ start: CFAbsoluteTime) -> Double { (CFAbsoluteTimeGetCurrent() - start) * 1_000 }

private func timing(_ measured: [Double]) -> String {
    let sorted = measured.sorted()
    func percentile(_ fraction: Double) -> Double { sorted[max(0, Int(ceil(Double(sorted.count) * fraction)) - 1)] }
    return String(format: "p50 %.2f ms, p95 %.2f ms", percentile(0.5), percentile(0.95))
}

struct ScreenParser {
    private let model: MLModel
    private let size: MLImageConstraint
    private let labels: [String]

    init(_ url: URL, configuration: MLModelConfiguration) throws {
        model = try MLModel(contentsOf: url, configuration: configuration)
        guard let size = model.modelDescription.inputDescriptionsByName["image"]?.imageConstraint,
              let metadata = model.modelDescription.metadata[.creatorDefinedKey] as? [String: String],
              let labelData = metadata["turnover.screenparser.labels"]?.data(using: .utf8) else { throw ProfileError.badModel }
        self.size = size
        labels = try JSONDecoder().decode([String].self, from: labelData).map(modelRole)
    }

    func detect(_ pieces: [Tile]) async throws -> (findings: [Finding], predictionMilliseconds: Double) {
        var prediction = 0.0
        var matches: [Finding] = []
        for tile in pieces {
            let prepared = try input(tile, width: size.pixelsWide, height: size.pixelsHigh)
            let predictionStart = CFAbsoluteTimeGetCurrent()
            let output = try await model.prediction(from: prepared.provider)
            prediction += milliseconds(predictionStart)
            guard let raw = output.featureValue(for: "detections")?.multiArrayValue else { throw ProfileError.badModel }
            let found: [Finding]
            switch raw.dataType {
            case .float16: found = try findings(raw, as: Float16.self, labels: labels, input: prepared, threshold: 0.25)
            case .float32: found = try findings(raw, as: Float.self, labels: labels, input: prepared, threshold: 0.25)
            default: throw ProfileError.badModel
            }
            matches.append(contentsOf: found.filter { tile.interior.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) })
        }
        return (deduplicate(matches), prediction)
    }
}

func loadFixtures(_ folder: URL) throws -> [Fixture] {
    try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: folder.appendingPathComponent("fixtures.json")))
}

func loadLiveResults(_ path: String) throws -> [LiveResult] {
    try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map {
        try JSONDecoder().decode(LiveResult.self, from: Data($0.utf8))
    }
}

@main
private struct Profile {
    static func main() async throws {
        var args = CommandLine.arguments
        var side: Int?
        let showDetails = args.contains("--details")
        args.removeAll { $0 == "--details" }
        if let option = args.firstIndex(of: "--tile") {
            guard args.indices.contains(option + 1), let pixels = Int(args[option + 1]), (320...1600).contains(pixels) else {
                throw ProfileError.usage
            }
            side = pixels
            args.removeSubrange(option...option + 1)
        }
        if args.count == 3, args[1] == "--control-plan", #available(macOS 14.4, *) {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuAndNeuralEngine
            print(try await placement(URL(fileURLWithPath: args[2]), configuration))
            return
        }
        if args.count == 4, args[1] == "--compare-live" {
            let folder = URL(fileURLWithPath: args[2], isDirectory: true)
            let fixtures = try loadFixtures(folder)
            let results = try loadLiveResults(args[3])
            for result in results {
                guard let fixture = fixtures.first(where: { $0.name == result.fixture }) else { throw ProfileError.badImage }
                let vision = result.findings()
                let report = EvidenceReport(fixture: fixture, actionable: result.findings(withHitRegion: true),
                                            hints: result.findings(withHitRegion: false))
                print("Live Vision \(fixture.name): \(score(vision, fixture: fixture)), \(Int(result.milliseconds)) ms")
                print("  \(report.actionable.matched.count) with hit regions, \(report.readOnly.matched.count) read-only")
                if showDetails {
                    report.printTargets(vision: vision)
                }
            }
            return
        }
        if args.count == 5, args[1] == "--evaluate-fusion" {
            let modelURL = URL(fileURLWithPath: args[2])
            let folder = URL(fileURLWithPath: args[3], isDirectory: true)
            try await evaluateFusion(modelURL: modelURL, fixtureFolder: folder, liveResults: loadLiveResults(args[4]),
                                     showDetails: showDetails)
            return
        }
        guard !showDetails, args.count == 4 || args.count == 5, let repeats = Int(args[3]), repeats > 0 else {
            print("usage: profile ScreenParser.mlmodelc fixture-directory iterations [all|cpu|cpu+ane|cpu+gpu|vision] [--tile pixels]")
            print("       profile --control-plan VisualControls.mlmodelc")
            print("       profile --compare-live fixture-directory live-results.jsonl [--details]")
            print("       profile --evaluate-fusion ScreenParser.mlmodelc fixture-directory live-results.jsonl [--details]")
            throw ProfileError.usage
        }
        let modelURL = URL(fileURLWithPath: args[1])
        let folder = URL(fileURLWithPath: args[2], isDirectory: true)
        let fixtures = try loadFixtures(folder)
        guard !fixtures.isEmpty else { throw ProfileError.badImage }
        let images = try fixtures.map { try image(at: folder.appendingPathComponent($0.name + ".png")) }
        let modes: [(String, MLComputeUnits)] = [("cpu", .cpuOnly), ("cpu+ane", .cpuAndNeuralEngine), ("cpu+gpu", .cpuAndGPU), ("all", .all)]
        if args.count == 5, args[4] != "vision", !modes.contains(where: { $0.0 == args[4] }) {
            throw ProfileError.usage
        }
        for (name, units) in modes where args.count == 4 || name == args[4] {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = units
            let loadStart = CFAbsoluteTimeGetCurrent()
            let detector = try ScreenParser(modelURL, configuration: configuration)
            let load = milliseconds(loadStart)
            var predictionTimes: [Double] = [], completeTimes: [Double] = []
            for i in -4..<repeats {
                let time = CFAbsoluteTimeGetCurrent()
                let index = (i + 4) % images.count
                let frame = CGRect(origin: .zero, size: fixtures[index].points)
                let pieces = tiles(images[index], source: frame, side: side)
                let (found, prediction) = try await detector.detect(pieces)
                if i >= 0 {
                    predictionTimes.append(prediction)
                    completeTimes.append(milliseconds(time))
                } else if name == "all" {
                    print("ScreenParser \(fixtures[index].name) (\(pieces.count) tiles): \(score(found, fixture: fixtures[index]))")
                }
            }
            print("\(name): load \(String(format: "%.2f", load)) ms, prediction \(timing(predictionTimes)), prepare + predict + decode \(timing(completeTimes))")
            if #available(macOS 14.4, *) {
                print("\(name) planned placement: \(try await placement(modelURL, configuration))")
            }
        }
        if args.count == 5, args[4] == "vision" {
            if #available(macOS 26.0, *) {
                for (fixture, image) in zip(fixtures, images) {
                    let start = CFAbsoluteTimeGetCurrent()
                    let result = await ScreenInterface.detect(image, frame: CGRect(origin: .zero, size: fixture.points))
                    let found = result.elements.map { Finding(role: modelRole($0.kind.rawValue), rect: $0.rect, score: 1) }
                    print("Vision/contours \(fixture.name): \(score(found, fixture: fixture)), \(Int(milliseconds(start))) ms")
                }
            }
        }
    }
}
