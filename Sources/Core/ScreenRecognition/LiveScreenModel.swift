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
    /// Global screen points, with the origin at the top left of the primary display.
    package var bounds: CGRect
    package var hitRect: CGRect? = nil
    package var state: LiveScreenState = .init()
    package var value: LiveScreenValue? = nil
    /// Keys link a container and its children in one publication. The tree assigns persistent identities.
    package var key: String? = nil
    package var parentKey: String? = nil
    package var slider: LiveScreenSlider? = nil
    package var multiSelect: Bool? = nil
    package var evidenceRect: CGRect? = nil

    package init(role: Role, label: String, bounds: CGRect, hitRect: CGRect? = nil,
                 state: LiveScreenState = .init(), value: LiveScreenValue? = nil, key: String? = nil,
                 parentKey: String? = nil, slider: LiveScreenSlider? = nil, multiSelect: Bool? = nil,
                 evidenceRect: CGRect? = nil) {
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
    }
}

nonisolated package enum LiveScreenAction: Sendable, Equatable {
    case activate, adjust(increase: Bool), select(extend: Bool), edit, dismissPopup
}

nonisolated package struct LiveScreenNode: Sendable {
    package let id: UInt64
    package let parentID: UInt64?
    package let observation: LiveScreenObservation
    let native: LiveScreenNative.Element?
    let surface: CGWindowID

    package var role: Role { observation.role }
    package var label: String { observation.label }
    package var state: LiveScreenState { observation.state }
    package var value: LiveScreenValue? { observation.value }
    package var bounds: CGRect { observation.bounds }
    package var multiSelect: Bool? { observation.multiSelect }
    package var canActivate: Bool {
        state.isEnabled != false && (native?.actionable == true || observation.hitRect != nil)
    }
}

nonisolated package enum LiveScreenTree {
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
                       displacement: CGPoint = .zero, nextID: inout UInt64) -> [LiveScreenNode] {
        var ids = [UInt64?](repeating: nil, count: candidates.count)
        var offers: [UInt64: [(index: Int, score: CGFloat)]] = [:]
        for index in candidates.indices {
            let candidate = candidates[index]
            if let native = candidate.native, let match = old.first(where: { $0.native?.identity == native.identity }) {
                offers[match.id, default: []].append((index, 1_000))
                continue
            }
            if let match = unique(old.compactMap { score($0, candidate, displacement: displacement) }, separation: 0.18) {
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
                              displacement: CGPoint) -> (UInt64, CGFloat)? {
        let observation = new.observation
        guard old.surface == new.surface, old.role == observation.role,
              old.native == nil || new.native == nil else { return nil }
        let a = old.bounds.offsetBy(dx: displacement.x, dy: displacement.y)
        let b = observation.bounds
        let intersection = a.intersection(b)
        let overlap = intersection.isNull ? 0 : intersection.width * intersection.height / max(a.width * a.height, b.width * b.height, 1)
        let labelMatches = !old.label.isEmpty && old.label.compare(observation.label, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        let grouped = old.observation.parentKey != nil && old.observation.parentKey == observation.parentKey
        let choice = [.listItem, .menuItem, .checkMenuItem, .radioMenuItem, .radioButton].contains(old.role)
        // Replacing a row in the same slot must not transfer the removed choice's identity to the new one.
        if choice, !old.label.isEmpty, !observation.label.isEmpty, !labelMatches { return nil }
        let distance = hypot(a.midX - b.midX, a.midY - b.midY)
        let range = choice ? max(110, a.height * 6) : max(48, a.height * 2.5)
        guard overlap >= 0.55 || (labelMatches && distance <= range) else { return nil }
        return (old.id, overlap + (labelMatches ? 1.3 : 0) + (grouped ? 0.25 : 0) - min(0.35, distance / 240))
    }

    private static func unique<Item>(_ matches: [(Item, CGFloat)], separation: CGFloat) -> (item: Item, score: CGFloat)? {
        let sorted = matches.sorted { $0.1 > $1.1 }
        guard let best = sorted.first, sorted.count == 1 || best.1 - sorted[1].1 >= separation else { return nil }
        return best
    }
}
