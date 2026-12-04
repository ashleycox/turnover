// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreML
import Foundation
import Vision

/// Runs the local Core ML detector off the reader actor. Its boxes guide a visual reread.
package actor LiveScreenControlDetector {
    nonisolated package struct Proposal: Sendable {
        package let role: Role
        package let bounds: CGRect
        package let confidence: Float

        package init(role: Role, bounds: CGRect, confidence: Float) {
            self.role = role
            self.bounds = bounds
            self.confidence = confidence
        }
    }

    nonisolated package struct Inference: Sendable {
        package var proposals: [Proposal] = []
        package var tiles: [CGRect] = []
    }

    static let bundled = LiveScreenControlDetector(modelURL: Bundle.main.url(forResource: "VisualControls", withExtension: "mlmodelc"))

    private let modelURL: URL?
    private let computeUnits: MLComputeUnits
    private var didLoadModel = false
    private var model: VNCoreMLModel?
    private var heatmapRoles: [Role] = []

    package init(modelURL: URL?, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) {
        self.modelURL = modelURL
        self.computeUnits = computeUnits
    }

    private func loadedModel() -> VNCoreMLModel? {
        if !didLoadModel {
            didLoadModel = true
            if let modelURL {
                let configuration = MLModelConfiguration()
                configuration.computeUnits = computeUnits
                if let coreModel = try? MLModel(contentsOf: modelURL, configuration: configuration) {
                    model = try? VNCoreMLModel(for: coreModel)
                    if let metadata = coreModel.modelDescription.metadata[.creatorDefinedKey] as? [String: String],
                       let labels = metadata["turnover.visualControls.labels"]?.data(using: .utf8),
                       let names = try? JSONDecoder().decode([String].self, from: labels) {
                        let roles = names.compactMap(Self.role)
                        if roles.count == names.count { heatmapRoles = roles }
                    }
                }
            }
        }
        return model
    }

    package func proposals(in image: CGImage, frame: CGRect, priorityAreas: [CGRect] = [],
                           tileLimit: Int = 4, minimumConfidence: Float = 0.35,
                           precision: Bool = false) -> [Proposal] {
        infer(in: image, frame: frame, priorityAreas: priorityAreas, tileLimit: tileLimit,
              minimumConfidence: minimumConfidence, precision: precision).proposals
    }

    package func infer(in image: CGImage, frame: CGRect, priorityAreas: [CGRect] = [],
                       tileLimit: Int, minimumConfidence: Float, precision: Bool = false) -> Inference {
        guard !Task.isCancelled, let model = loadedModel() else { return Inference() }
        let pixels = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let transform = LiveScreenPixelTransform(pixels: pixels, points: frame) else { return Inference() }
        let tiles = Self.tiles(in: pixels, transform: transform, priorityAreas: priorityAreas,
                               limit: max(0, tileLimit), precision: precision)
        var proposed: [Proposal] = []
        var visited: [CGRect] = []
        let request = VNCoreMLRequest(model: model)
        request.imageCropAndScaleOption = .scaleFill
        for tile in tiles {
            guard !Task.isCancelled else { return Inference() }
            guard let crop = image.cropping(to: tile), crop.width >= 32, crop.height >= 32,
                  let input = Self.modelInput(crop),
                  (try? VNImageRequestHandler(cgImage: input.image).perform([request])) != nil else { continue }
            visited.append(transform.screenRect(forPixels: tile))
            let observations = request.results ?? []
            let reported = observations.compactMap { item -> Proposal? in
                guard let object = item as? VNRecognizedObjectObservation, let label = object.labels.first,
                      label.confidence >= minimumConfidence, let role = Self.role(label.identifier) else { return nil }
                return Proposal(role: role, bounds: object.boundingBox, confidence: label.confidence)
            }
            let outputs = heatmapRoles.isEmpty ? reported : Self.decode(observations, roles: heatmapRoles, minimumConfidence: minimumConfidence)
            for output in outputs {
                let rect = output.bounds
                let edge = CGFloat(input.image.width)
                let box = CGRect(x: tile.minX + rect.minX * edge - input.padding.x,
                                 y: tile.minY + (1 - rect.maxY) * edge - input.padding.y,
                                 width: rect.width * edge, height: rect.height * edge)
                guard box.width.isFinite, box.height.isFinite, box.width >= 5, box.height >= 4,
                      tile.insetBy(dx: 3, dy: 3).contains(box) else { continue }
                proposed.append(Proposal(role: output.role, bounds: transform.screenRect(forPixels: box), confidence: output.confidence))
            }
        }
        return Inference(proposals: Self.merged(proposed), tiles: visited)
    }

    nonisolated static func merged(_ proposed: [Proposal]) -> [Proposal] {
        var kept: [Proposal] = []
        for item in proposed.sorted(by: { $0.confidence > $1.confidence }) {
            guard !kept.contains(where: { $0.role == item.role && LiveScreenControlFusion.overlaps($0.bounds, item.bounds) }) else { continue }
            kept.append(item)
            if kept.count == 160 { break }
        }
        return kept
    }

    private static func decode(_ output: [VNObservation], roles: [Role], minimumConfidence: Float) -> [Proposal] {
        let features = output.compactMap { $0 as? VNCoreMLFeatureValueObservation }
        guard let heatmap = features.first(where: { $0.featureName == "heatmap" })?.featureValue.multiArrayValue,
              let boxTensor = features.first(where: { $0.featureName == "boxes" })?.featureValue.multiArrayValue,
              heatmap.dataType == .float32, boxTensor.dataType == .float32 else { return [] }
        let shape = heatmap.shape.map(\.intValue)
        guard shape.count == 4, shape[0] == 1, shape[1] == roles.count,
              (1...128).contains(shape[2]), (1...128).contains(shape[3]),
              boxTensor.shape.map(\.intValue) == [1, 4, shape[2], shape[3]] else { return [] }
        let height = shape[2], width = shape[3]
        return heatmap.withUnsafeBufferPointer(ofType: Float.self) { scores in
            boxTensor.withUnsafeBufferPointer(ofType: Float.self) { geometry in
                let hs = heatmap.strides.map(\.intValue), bs = boxTensor.strides.map(\.intValue)
                var found: [Proposal] = []
                for y in 0..<height {
                    for x in 0..<width {
                        let position = y * hs[2] + x * hs[3]
                        var confidence = minimumConfidence
                        var best: Role?
                        for (channel, role) in roles.enumerated() {
                            let score = scores[position + channel * hs[1]]
                            if score > confidence {
                                confidence = score
                                best = role
                            }
                        }
                        guard let best else { continue }
                        let location = y * bs[2] + x * bs[3]
                        let dx = geometry[location]
                        let dy = geometry[location + bs[1]]
                        let w = geometry[location + 2 * bs[1]] / Float(width)
                        let h = geometry[location + 3 * bs[1]] / Float(height)
                        let cx = (Float(x) + dx) / Float(width), cy = (Float(y) + dy) / Float(height)
                        let box = CGRect(x: Double(cx - w / 2), y: Double(1 - cy - h / 2), width: Double(w), height: Double(h))
                        found.append(Proposal(role: best, bounds: box, confidence: confidence))
                    }
                }
                return found
            }
        }
    }

    private static func modelInput(_ image: CGImage) -> (image: CGImage, padding: CGPoint)? {
        let side = max(280, image.width, image.height)
        if image.width == side, image.height == side { return (image, .zero) }
        let left = (side - image.width) / 2
        let top = (side - image.height) / 2
        let bottom = side - top - image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let corner = image.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1)),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .none
        context.draw(corner, in: CGRect(x: 0, y: 0, width: side, height: side))
        context.draw(image, in: CGRect(x: left, y: bottom, width: image.width, height: image.height))
        return context.makeImage().map { ($0, CGPoint(x: left, y: top)) }
    }

    private static func role(_ label: String) -> Role? {
        switch label {
        case "textField": return .editableText
        case "button", "checkBox", "radioButton", "popUpButton", "slider", "progressBar": return Role(rawValue: label)
        default: return nil
        }
    }

    private static func tiles(in pixels: CGRect, transform: LiveScreenPixelTransform,
                              priorityAreas: [CGRect], limit: Int, precision: Bool) -> [CGRect] {
        guard limit > 0 else { return [] }
        let scale = min(pixels.width / transform.points.width, pixels.height / transform.points.height)
        let edge = precision ? min(352, max(184, (168 * scale).rounded()))
            : min(576, max(320, (300 * scale).rounded()))
        let width = min(edge, pixels.width)
        let height = min(edge, pixels.height)

        func alignedTile(x: CGFloat, y: CGFloat) -> CGRect {
            CGRect(x: min(max(x, 0), pixels.width - width).rounded(),
                   y: min(max(y, 0), pixels.height - height).rounded(), width: width, height: height)
        }
        func offsets(length: CGFloat, tile: CGFloat) -> [CGFloat] {
            let travel = length - tile
            let segments = Int(ceil(travel / (tile * 0.72)))
            guard segments > 0 else { return [0] }
            return (0...segments).map { travel * CGFloat($0) / CGFloat(segments) }
        }

        var ordered: [CGRect] = []
        for area in priorityAreas.prefix(8) {
            guard let region = transform.pixelCrop(forScreenRect: area.intersection(transform.points)) else { continue }
            let tile = alignedTile(x: region.midX - width / 2, y: region.midY - height / 2)
            if !ordered.contains(where: { $0.intersection(tile).width * $0.intersection(tile).height > width * height * 0.78 }) {
                ordered.append(tile)
                if ordered.count == limit { return ordered }
            }
        }
        if precision { return ordered }
        var remaining = offsets(length: pixels.height, tile: height).flatMap { y in
            offsets(length: pixels.width, tile: width).map { x in alignedTile(x: x, y: y) }
        }.filter { !ordered.contains($0) }
        // Spread a bounded pass across the surface after the known-priority crops.
        while ordered.count < limit, !remaining.isEmpty {
            func distance(_ index: Int) -> CGFloat {
                let tile = remaining[index]
                return ordered.map { hypot(tile.midX - $0.midX, tile.midY - $0.midY) }.min() ?? 0
            }
            guard let next = remaining.indices.max(by: { distance($0) < distance($1) }) else { break }
            ordered.append(remaining.remove(at: next))
        }
        return ordered
    }
}
