// SPDX-License-Identifier: GPL-3.0-or-later
import ApplicationServices
import Foundation
import TurnOverAX

nonisolated package struct LiveScreenState: Sendable, Equatable {
    package var isChecked: Bool? = nil
    package var isSelected: Bool? = nil
    package var isEnabled: Bool? = nil
    package var isFocused: Bool? = nil
    package var isExpanded: Bool? = nil

    package init(isChecked: Bool? = nil, isSelected: Bool? = nil, isEnabled: Bool? = nil,
                 isFocused: Bool? = nil, isExpanded: Bool? = nil) {
        self.isChecked = isChecked
        self.isSelected = isSelected
        self.isEnabled = isEnabled
        self.isFocused = isFocused
        self.isExpanded = isExpanded
    }
}

nonisolated package enum LiveScreenValue: Sendable, Equatable {
    case text(String)
    case approximatePosition(Double)
}

nonisolated package struct LiveScreenSlider: Sendable, Equatable {
    package var start: CGPoint
    package var end: CGPoint
    package var thumb: CGPoint

    package init(start: CGPoint, end: CGPoint, thumb: CGPoint) {
        self.start = start
        self.end = end
        self.thumb = thumb
    }

    package func movement(increase: Bool) -> (from: CGPoint, to: CGPoint)? {
        let dx = end.x - start.x, dy = end.y - start.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared >= 36 else { return nil }
        let position = ((thumb.x - start.x) * dx + (thumb.y - start.y) * dy) / lengthSquared
        let next = min(1, max(0, position + (increase ? 0.05 : -0.05)))
        let target = CGPoint(x: start.x + next * dx, y: start.y + next * dy)
        guard hypot(target.x - thumb.x, target.y - thumb.y) >= 1 else { return nil }
        return (thumb, target)
    }
}

nonisolated package struct LiveScreenObservation: Sendable, Equatable {
    package var role: Role
    package var label: String
    /// Keeps a reread caption separate from the label used to revalidate an action or recognise the same row.
    var refinedCaption: String? = nil
    var captionNeedsReview = false
    package var displayLabel: String { refinedCaption ?? label }
    /// Global screen points, with the origin at the top left of the primary display.
    package var bounds: CGRect
    package var hitRect: CGRect? = nil
    package var state: LiveScreenState = .init()
    package var value: LiveScreenValue? = nil
    var refinedTextValue: String?
    var valueInkBounds: CGRect?
    package var displayValue: LiveScreenValue? { refinedTextValue.map(LiveScreenValue.text) ?? value }
    /// Keys link a container and its children in one publication. The tree assigns persistent identities.
    package var key: String? = nil
    package var parentKey: String? = nil
    package var slider: LiveScreenSlider? = nil
    package var multiSelect: Bool? = nil
    package var evidenceRect: CGRect? = nil
    /// The focused text-mode checkbox is operated with Space. Ordinary choices use Return.
    package var keyboardChoiceUsesSpace: Bool = false
    /// Position in a visibly highlighted keyboard-operated choice list. This is not a mouse target.
    package var keyboardChoiceIndex: Int? = nil
    /// A role proposed by the detector at a visually corroborated mark. Input needs its own evidence.
    package var visualCandidateRole: Role? = nil
    /// A recognisable symbol or separate enclosure can support a deliberate hover check.
    package var hasIndependentShapeEvidence: Bool = false
    /// Pixel-verified icon ink. The containing observation can describe a larger visual cell.
    package var glyphBounds: CGRect? = nil
    /// A measured cell accepts a posted click without first moving the pointer over its evidence.
    var clickWithoutHover: Bool = false
    /// Layout-only hints can be read and reconciled with native controls without inviting pointer input.
    package var allowsVisualVerification: Bool = true
    /// Screen points per point used to classify this control. Pointer geometry is always in screen points.
    package internal(set) var measurementScale: CGFloat = 1
    /// The text physically beside an independently measured numeric input, including a short axis suffix.
    var numericInputCaption: String?

    package init(role: Role, label: String, bounds: CGRect, hitRect: CGRect? = nil,
                 state: LiveScreenState = .init(), value: LiveScreenValue? = nil, key: String? = nil,
                 parentKey: String? = nil, slider: LiveScreenSlider? = nil, multiSelect: Bool? = nil,
                 evidenceRect: CGRect? = nil, keyboardChoiceUsesSpace: Bool = false, keyboardChoiceIndex: Int? = nil,
                 visualCandidateRole: Role? = nil, hasIndependentShapeEvidence: Bool = false,
                 glyphBounds: CGRect? = nil, allowsVisualVerification: Bool = true, clickWithoutHover: Bool = false) {
        self.role = role
        self.label = label
        self.bounds = bounds
        self.hitRect = hitRect
        self.state = state
        self.value = value
        self.key = key
        self.parentKey = parentKey
        self.slider = slider
        self.multiSelect = multiSelect
        self.evidenceRect = evidenceRect
        self.keyboardChoiceUsesSpace = keyboardChoiceUsesSpace
        self.keyboardChoiceIndex = keyboardChoiceIndex
        self.visualCandidateRole = visualCandidateRole
        self.hasIndependentShapeEvidence = hasIndependentShapeEvidence
        self.glyphBounds = glyphBounds
        self.allowsVisualVerification = allowsVisualVerification
        self.clickWithoutHover = clickWithoutHover
    }

    func projecting(_ transform: CGAffineTransform, measurementScale: CGFloat) -> Self {
        var result = self
        result.bounds = bounds.applying(transform)
        result.hitRect = hitRect?.applying(transform)
        result.glyphBounds = glyphBounds?.applying(transform)
        result.evidenceRect = evidenceRect?.applying(transform)
        result.valueInkBounds = valueInkBounds?.applying(transform)
        if let slider {
            result.slider = .init(start: slider.start.applying(transform), end: slider.end.applying(transform),
                                  thumb: slider.thumb.applying(transform))
        }
        result.measurementScale = measurementScale
        return result
    }
}

nonisolated package enum LiveScreenAction: Sendable, Equatable {
    case activate, adjust(increase: Bool), select(extend: Bool), extendSelectionWithControl, edit, dismissPopup, moveChoice(forward: Bool)

    var extendsSelection: Bool { self == .select(extend: true) || self == .extendSelectionWithControl }
}

nonisolated package struct LiveScreenNode: Sendable {
    package let id: UInt64
    package let parentID: UInt64?
    package let observation: LiveScreenObservation
    let native: LiveScreenNative.Element?
    let surface: CGWindowID

    package var role: Role { observation.role }
    package var label: String { observation.label }
    package var displayLabel: String { observation.displayLabel }
    package var state: LiveScreenState { observation.state }
    package var value: LiveScreenValue? { observation.value }
    package var bounds: CGRect { observation.bounds }
    package var multiSelect: Bool? { observation.multiSelect }
    var isKeyboardChoice: Bool { observation.keyboardChoiceIndex != nil && parentID != nil }
    var isVisualButtonMark: Bool {
        role == .image && observation.visualCandidateRole == .button && pointerClickRect != nil
    }

    /// VO-Shift-Space asks for a mouse click. A visible mark can locate it even while
    /// the reader still lacks the evidence to offer a default action.
    var pointerClickRect: CGRect? {
        guard state.isEnabled != false, role != .passwordEdit else { return nil }
        if let hit = observation.hitRect { return hit }
        if let proposed = observation.visualCandidateRole, [.button, .popUpButton].contains(proposed),
           let glyph = observation.glyphBounds,
           bounds.insetBy(dx: -2, dy: -2).contains(glyph),
           (4...64).contains(glyph.width), (4...64).contains(glyph.height) { return glyph }
        if LiveScreenDetail.isNumericReading(observation) { return bounds }
        return nil
    }

    package var canActivate: Bool {
        state.isEnabled != false && (native?.actionable == true || observation.hitRect != nil || isKeyboardChoice)
    }
}

nonisolated package enum LiveScreenTree {
    package struct Resize: Sendable {
        let surface: CGWindowID
        let from: CGRect
        let to: CGRect

        package init(surface: CGWindowID, from: CGRect, to: CGRect) {
            self.surface = surface
            self.from = from
            self.to = to
        }

        func project(_ point: CGPoint) -> CGPoint {
            CGPoint(x: to.minX + (point.x - from.minX) * (to.width / from.width),
                    y: to.minY + (point.y - from.minY) * (to.height / from.height))
        }
    }

    package struct Candidate: Sendable {
        var observation: LiveScreenObservation
        var native: LiveScreenNative.Element?
        var surface: CGWindowID

        package init(observation: LiveScreenObservation, surface: CGWindowID) {
            self.init(observation: observation, native: nil, surface: surface)
        }

        init(observation: LiveScreenObservation, native: LiveScreenNative.Element?, surface: CGWindowID) {
            self.observation = observation
            self.native = native
            self.surface = surface
        }
    }

    package static func update(_ old: [LiveScreenNode], with candidates: [Candidate],
                       displacement: CGPoint = .zero, resize: Resize? = nil, nextID: inout UInt64) -> [LiveScreenNode] {
        var ids = [UInt64?](repeating: nil, count: candidates.count)
        var offers: [UInt64: [(index: Int, score: CGFloat)]] = [:]
        var oldNames: [Name: Int] = [:]
        var newNames: [Name: Int] = [:]
        if let resize {
            for node in old where node.surface == resize.surface {
                if let name = Name(node.observation) { oldNames[name, default: 0] += 1 }
            }
            for candidate in candidates where candidate.surface == resize.surface {
                if let name = Name(candidate.observation) { newNames[name, default: 0] += 1 }
            }
        }
        for index in candidates.indices {
            let candidate = candidates[index]
            if let native = candidate.native, let match = old.first(where: { $0.native?.identity == native.identity }) {
                offers[match.id, default: []].append((index, 1_000))
                continue
            }
            let name = resize?.surface == candidate.surface ? Name(candidate.observation) : nil
            let uniqueName = name.map { oldNames[$0] == 1 && newNames[$0] == 1 } ?? false
            if let match = unique(old.compactMap {
                score($0, candidate, displacement: displacement, resize: uniqueName ? resize : nil)
            }, separation: 0.18) {
                offers[match.item, default: []].append((index, match.score))
            }
        }
        for (id, choices) in offers {
            if let match = unique(choices.map { ($0.index, $0.score) }, separation: 0.18) { ids[match.item] = id }
        }
        var containers: [String: UInt64] = [:]
        for index in candidates.indices {
            if ids[index] == nil { nextID += 1; ids[index] = nextID }
            if let key = candidates[index].observation.key { containers[key] = ids[index] }
        }
        return candidates.indices.map { index in
            let candidate = candidates[index]
            let parent = candidate.observation.parentKey.flatMap { containers[$0] }
            return LiveScreenNode(id: ids[index]!, parentID: parent == ids[index] ? nil : parent,
                                  observation: candidate.observation, native: candidate.native, surface: candidate.surface)
        }
    }

    /// A geometry match alone is useful for a renamed stationary control. Label and container help it survive a move.
    /// Losing an ambiguous identity is preferable to associating a new row with the old action target.
    private static func score(_ old: LiveScreenNode, _ new: Candidate,
                              displacement: CGPoint, resize: Resize?) -> (UInt64, CGFloat)? {
        let observation = new.observation
        let resolvedCandidate = hint(old.observation, matches: observation) || hint(observation, matches: old.observation)
        guard old.surface == new.surface, old.role == observation.role || resolvedCandidate,
              old.native == nil || new.native == nil else { return nil }
        let a = old.bounds.offsetBy(dx: displacement.x, dy: displacement.y)
        let b = observation.bounds
        let intersection = a.intersection(b)
        let overlap = intersection.isNull ? 0 : intersection.width * intersection.height / max(a.width * a.height, b.width * b.height, 1)
        let choice = [.listItem, .menuItem, .checkMenuItem, .radioMenuItem, .radioButton].contains(old.role)
        let distance = hypot(a.midX - b.midX, a.midY - b.midY)
        // Resolving a previously uncertain glyph can change its role. Carry its reading identity
        // through that change only when it is still tightly confined to the same screen region.
        if resolvedCandidate, old.role != observation.role {
            if let oldGlyph = old.observation.glyphBounds, let newGlyph = observation.glyphBounds,
               let confirmed = observation.role == .button ? observation.hitRect : old.observation.hitRect,
               confirmed == (observation.role == .button ? newGlyph : oldGlyph),
               LiveScreenGeometry.near(oldGlyph.offsetBy(dx: displacement.x, dy: displacement.y), newGlyph, within: 2) {
                return (old.id, 1.30)
            }
            return overlap >= 0.55 && distance <= min(a.width, a.height, b.width, b.height) * 0.40
                ? (old.id, overlap + 0.55) : nil
        }
        let range = choice ? max(110, a.height * 6) : max(48, a.height * 2.5)
        // Resize can move a uniquely named control farther than an ordinary one-frame motion. A projected
        // location helps with reflow and centered guest viewports. It never establishes an unnamed identity.
        var coherentResize = false
        if let resize, resize.from.width > 0, resize.from.height > 0,
           resize.to.width > 0, resize.to.height > 0 {
            let projected = resize.project(CGPoint(x: old.bounds.midX, y: old.bounds.midY))
            coherentResize = hypot((b.midX - projected.x) / resize.to.width,
                                   (b.midY - projected.y) / resize.to.height) <= 0.22
        }
        guard overlap >= 0.55 || distance <= range || coherentResize else { return nil }
        let grouped = old.observation.parentKey != nil && old.observation.parentKey == observation.parentKey
        let keyboardNameMatches = grouped && distance <= 5 && old.observation.keyboardChoiceIndex != nil &&
            old.observation.keyboardChoiceIndex == observation.keyboardChoiceIndex &&
            sameKeyboardName(old.label, observation.label)
        let labelMatches = sameName(old.observation, observation) || keyboardNameMatches
        // Replacing a row in the same slot must not transfer the removed choice's identity to the new one.
        if choice, !old.label.isEmpty, !observation.label.isEmpty, !labelMatches { return nil }
        guard overlap >= 0.55 || (labelMatches && (distance <= range || coherentResize)) else { return nil }
        return (old.id, overlap + (labelMatches ? 1.3 : 0) + (grouped ? 0.25 : 0) - min(0.35, distance / 240))
    }

    static func redrewGlyph(_ old: LiveScreenObservation, as current: LiveScreenObservation) -> Bool {
        guard old.visualCandidateRole == .button, current.role == .button ||
              (current.role == .image && current.visualCandidateRole == .button && current.allowsVisualVerification) else { return false }
        let a = old.bounds, b = current.bounds
        let overlap = a.intersection(b)
        let distance = hypot(a.midX - b.midX, a.midY - b.midY)
        return !overlap.isNull && overlap.width * overlap.height >= max(a.width * a.height, b.width * b.height) * 0.55
            && distance <= min(a.width, a.height, b.width, b.height) * 0.40
    }

    private static func hint(_ hint: LiveScreenObservation, matches observed: LiveScreenObservation) -> Bool {
        guard hint.role == .image, let proposed = hint.visualCandidateRole else { return false }
        return proposed == observed.role || (proposed == .button && [.menuButton, .popUpButton, .link, .tab].contains(observed.role))
    }

    private static func sameKeyboardName(_ first: String, _ second: String) -> Bool {
        func glyphs(_ text: String) -> [Character] {
            text.lowercased().filter { !$0.isWhitespace }.map { $0 == "i" ? "l" : $0 }
        }
        // A highlight can change Vision's reading of the same monospaced glyph. This is only
        // evidence for identity in the same keyboard row, never for checking a new action target.
        let key = glyphs(first)
        return !key.isEmpty && key == glyphs(second)
    }

    private static func sameName(_ first: LiveScreenObservation, _ second: LiveScreenObservation) -> Bool {
        first.role == second.role && !first.label.isEmpty &&
            first.label.compare(second.label, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }

    private struct Name: Hashable {
        let role: Role
        let foldedLabel: String

        init?(_ observation: LiveScreenObservation) {
            guard !observation.label.isEmpty else { return nil }
            role = observation.role
            foldedLabel = observation.label.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
    }

    private static func unique<Item>(_ matches: [(Item, CGFloat)], separation: CGFloat) -> (item: Item, score: CGFloat)? {
        let sorted = matches.sorted { $0.1 > $1.1 }
        guard let best = sorted.first, sorted.count == 1 || best.1 - sorted[1].1 >= separation else { return nil }
        return best
    }
}
