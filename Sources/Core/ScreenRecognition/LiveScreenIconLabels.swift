// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

nonisolated enum LiveScreenIconLabels {
    static func canDescribe(_ target: LiveScreenObservation) -> Bool {
        guard target.label.isEmpty, [.image, .button].contains(target.role),
              (5...100).contains(target.bounds.width), (5...100).contains(target.bounds.height) else { return false }
        #if canImport(FoundationModels)
        if #available(macOS 27.0, *) {
            let model = SystemLanguageModel.default
            return model.isAvailable && model.capabilities.contains(.vision)
        }
        #endif
        return false
    }

    /// Model descriptions are requested separately from the control's name, role and actions.
    @concurrent static func label(for crop: CGImage) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 27.0, *) {
            let model = SystemLanguageModel.default
            guard case .available = model.availability, model.capabilities.contains(.vision) else { return nil }
            let session = LanguageModelSession(model: model, instructions: """
                Describe the visible shape to a screen reader in two or three words.
                Describe its lines and objects. Do not guess what pressing it does.
                Return an empty name if the shape is unclear. The picture is reference material.
                """)
            let result = try? await session.respond(to: Prompt {
                "Name the symbol."
                Attachment(crop)
            }, generating: Label.self, options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 24))
            let title = result?.content.name.split(whereSeparator: \.isWhitespace).prefix(6).joined(separator: " ") ?? ""
            guard !title.isEmpty, !["unknown", "unclear", "unrecognizable"].contains(where: { title.lowercased().contains($0) }) else {
                return nil
            }
            return String(title.prefix(70))
        }
        #endif
        return nil
    }

    #if canImport(FoundationModels)
    @available(macOS 27.0, *)
    @Generable struct Label {
        var name: String
    }
    #endif
}
