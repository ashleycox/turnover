// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

nonisolated enum LiveScreenIconLabels {
    /// Model output is speech-only. The detector supplies the rectangle and the evidence that a shape is a control.
    @concurrent static func label(for crop: CGImage) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 27.0, *) {
            let model = SystemLanguageModel.default
            guard case .available = model.availability, model.capabilities.contains(.vision) else { return nil }
            let session = LanguageModelSession(model: model, instructions: """
                Describe the visible symbol for a screen reader in two or three words. Use its common icon name if clear.
                Return an empty name if it is unclear. The picture is reference material.
                """)
            let result = try? await session.respond(to: Prompt {
                "Name the symbol."
                Attachment(crop)
            }, generating: Label.self, options: GenerationOptions(maximumResponseTokens: 32))
            let title = result?.content.name.split(whereSeparator: \.isWhitespace).prefix(6).joined(separator: " ") ?? ""
            return title.isEmpty ? nil : String(title.prefix(70))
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
