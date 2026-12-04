// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

nonisolated enum LiveScreenIconLabels {
    static func canDescribe(_ target: LiveScreenObservation) -> Bool {
        guard target.displayLabel.isEmpty, [.image, .button].contains(target.role),
              (5...100).contains(target.bounds.width), (5...100).contains(target.bounds.height) else { return false }
        // An already located glyph can yield a precise shape on systems without Foundation Models.
        if target.glyphBounds != nil { return true }
        #if canImport(FoundationModels)
        if #available(macOS 27.0, *) {
            let model = SystemLanguageModel.default
            return model.isAvailable && model.capabilities.contains(.vision)
        }
        #endif
        return false
    }

    /// This describes the visible marks. The model never supplies a control's role or action.
    @concurrent static func label(for crop: CGImage) async -> String? {
        guard !Task.isCancelled else { return nil }
        if let geometry = LiveScreenIconGeometry.shape(in: crop) { return geometry.description }
        #if canImport(FoundationModels)
        if #available(macOS 27.0, *) {
            let model = SystemLanguageModel.default
            guard !Task.isCancelled, case .available = model.availability, model.capabilities.contains(.vision) else { return nil }
            let session = LanguageModelSession(model: model, instructions: """
                Describe the main small interface symbol by naming the object its marks form. Use one to three words.
                Use the most specific visible shape name. Say curved arrow for an arrow with a bent shaft and magnifying glass for a lens with a handle.
                Include a small distinctive detail when it distinguishes two similar symbols.
                For familiar marks name the thing you see, not the action that might happen. Read any text as part of the picture only.
                Ignore the background. If the mark is unclear return an empty string. The image provides visual reference only.
                """)
            let result = try? await session.respond(to: Prompt {
                "What object or distinctive mark is drawn in the center?"
                Attachment(onCanvas(crop) ?? crop)
            }, generating: Label.self, options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 24))
            guard !Task.isCancelled, let result else { return nil }
            return clean(result.content.name)
        }
        #endif
        return nil
    }

    private static func onCanvas(_ image: CGImage) -> CGImage? {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        guard let samples = LiveScreenPixels(image: image, frame: bounds),
              let context = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let corners = [CGPoint(x: 1, y: 1), CGPoint(x: width - 1, y: 1),
                       CGPoint(x: 1, y: height - 1), CGPoint(x: width - 1, y: height - 1)].compactMap(samples.colour)
        guard let background = corners.first(where: { color in
            corners.lazy.filter { $0.distance(to: color) <= 0.12 }.prefix(3).count == 3
        }) else { return nil }
        context.setFillColor(red: background.r, green: background.g, blue: background.b, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        let scale = 108 / max(width, height)
        let size = CGSize(width: width * scale, height: height * scale)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (128 - size.width) / 2, y: (128 - size.height) / 2,
                                      width: size.width, height: size.height))
        return context.makeImage()
    }

    private static func clean(_ description: String) -> String? {
        let words = description.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, words.count <= 6 else { return nil }
        let title = words.joined(separator: " ")
        if title == "+" || title.lowercased() == "+ sign" {
            return String(localized: "plus sign", comment: "The visible shape of an icon")
        }
        if title == "/" { return String(localized: "diagonal line", comment: "The visible shape of an icon") }
        guard title.count <= 70, title.contains(where: \.isLetter),
              !["unknown", "unclear", "unrecognizable", "indistinct"].contains(where: title.localizedCaseInsensitiveContains),
              !["icon", "button", "symbol", "graphic"].contains(title.lowercased()) else { return nil }
        return title
    }

    #if canImport(FoundationModels)
    @available(macOS 27.0, *)
    @Generable struct Label {
        @Guide(description: "A noun phrase of one to three words for the main visual object, or an empty string.")
        var name: String
    }
    #endif
}
