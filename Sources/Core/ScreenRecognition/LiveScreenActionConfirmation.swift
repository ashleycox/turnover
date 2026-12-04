// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CoreGraphics

nonisolated package enum LiveScreenActionConfirmation {
    package static func sameHighlightedChoice(_ prior: LiveScreenObservation, _ fresh: [LiveScreenObservation]) -> Bool {
        let active = fresh.filter { $0.keyboardChoiceIndex != nil && $0.state.isFocused == true }
        guard active.count == 1, let current = active.first, let index = prior.keyboardChoiceIndex,
              index == current.keyboardChoiceIndex, prior.role == current.role,
              hypot(prior.bounds.midX - current.bounds.midX, prior.bounds.midY - current.bounds.midY) <= 5 else { return false }
        if prior.keyboardChoiceUsesSpace || current.keyboardChoiceUsesSpace {
            guard prior.keyboardChoiceUsesSpace, current.keyboardChoiceUsesSpace, prior.role == .checkBox,
                  prior.state.isFocused == true, current.state.isEnabled != false,
                  let checked = prior.state.isChecked, current.state.isChecked == checked else { return false }
        }
        let oldName = prior.label.lowercased().filter { $0.isLetter || $0.isNumber }
        return !oldName.isEmpty && oldName == current.label.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    package static func sameNamedTarget(_ prior: LiveScreenObservation, in fresh: [LiveScreenObservation]) -> Bool {
        guard [.button, .checkBox, .radioButton, .popUpButton, .editableText, .searchField].contains(prior.role),
              !prior.label.isEmpty, let originalHit = prior.hitRect else { return false }
        let candidates = fresh.filter { item in
            guard let hit = item.hitRect, item.role == prior.role,
                  LiveScreenGeometry.near(hit, originalHit, within: 3), item.state.isEnabled != false,
                  item.state.isChecked == prior.state.isChecked, item.state.isSelected == prior.state.isSelected,
                  item.state.isExpanded == prior.state.isExpanded, item.value == prior.value else { return false }
            return item.label.compare(prior.label, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        return candidates.count == 1
    }

    package static func editingFocusObserved(from target: LiveScreenNode, to current: LiveScreenNode?,
                                              requiresNativeFocus: Bool, focusedEditor: UInt64?) -> Bool {
        guard let current, current.id == target.id, current.surface == target.surface,
              [.editableText, .searchField, .comboBox].contains(current.role),
              current.state.isFocused == true, current.state.isEnabled != false else { return false }
        return !requiresNativeFocus || focusedEditor == target.id
    }

    /// A later frame can lose a label, value or mark when a control is redrawn. Only a state actually
    /// observed after input may confirm the action.
    package static func observed(_ action: LiveScreenAction, from before: LiveScreenNode, to after: LiveScreenNode?) -> Bool {
        switch action {
        case .activate:
            guard ![.popUpButton, .menuButton, .comboBox, .dropDownList].contains(before.role),
                  let after, after.id == before.id else { return false }
            if let checked = after.state.isChecked, checked != before.state.isChecked { return true }
            if let selected = after.state.isSelected, selected != before.state.isSelected { return true }
            if let expanded = after.state.isExpanded, expanded != before.state.isExpanded { return true }
            return false
        case .select(extend: false):
            guard let after, after.id == before.id else { return false }
            return after.state.isSelected == true || (before.role == .radioButton && after.state.isChecked == true)
        case .adjust(let increase):
            guard let after, after.id == before.id else { return false }
            if let slider = before.observation.slider {
                guard let current = after.observation.slider else { return false }
                return moved(slider, to: current, increase: increase)
            }
            switch (before.value, after.value) {
            case (.approximatePosition(let old), .approximatePosition(let new)):
                return (increase ? new - old : old - new) >= 0.015
            case (.text(let old), .text(let new)):
                return !new.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && new != old
            default:
                return false
            }
        case .select(extend: true), .extendSelectionWithControl, .edit, .dismissPopup, .moveChoice:
            return false   // the session also needs the selection group, keyboard focus or popup surface
        }
    }

    /// Track changes to settings and structure after dispatch. Unknown OCR or a collection
    /// of changed icon proposals is insufficient to establish that the interface changed.
    package static func activationEffect(of anchor: LiveScreenNode, before: [LiveScreenNode], after: [LiveScreenNode]) -> Bool {
        if observed(.activate, from: anchor, to: after.first(where: { $0.id == anchor.id })) { return true }
        let old = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
        let interactive = after.filter {
            $0.native != nil || $0.observation.hitRect != nil || $0.isKeyboardChoice
        }
        if interactive.contains(where: { item in
            guard let prior = old[item.id], [.tab, .radioButton, .listItem, .tableRow, .menuItem].contains(item.role) else { return false }
            return item.state.isSelected == true && prior.state.isSelected == false
        }) { return true }
        return interactive.filter { item in
            old[item.id] == nil && item.canActivate && item.label.contains(where: \.isLetter)
        }.count >= 2
    }

    /// A visual value can appear, disappear or be read differently as the thumb redraws.
    /// Confirm from the same rail and the direction of the thumb itself.
    private static func moved(_ previous: LiveScreenSlider, to current: LiveScreenSlider, increase: Bool) -> Bool {
        let dx = previous.end.x - previous.start.x, dy = previous.end.y - previous.start.y
        let length = hypot(dx, dy)
        guard length >= 6, hypot(current.end.x - current.start.x, current.end.y - current.start.y) >= 6 else { return false }
        let tolerance = max(3, length * 0.02)
        guard hypot(current.start.x - previous.start.x, current.start.y - previous.start.y) <= tolerance,
              hypot(current.end.x - previous.end.x, current.end.y - previous.end.y) <= tolerance else { return false }
        func position(_ slider: LiveScreenSlider) -> CGFloat {
            let x = slider.end.x - slider.start.x, y = slider.end.y - slider.start.y
            return ((slider.thumb.x - slider.start.x) * x + (slider.thumb.y - slider.start.y) * y) / (x * x + y * y)
        }
        let movement = position(current) - position(previous)
        return (increase ? movement : -movement) >= 0.015
    }

    package static func extensionObserved(before: LiveScreenState, after: LiveScreenState) -> Bool {
        if before.isSelected == true { return after.isSelected == false }
        return after.isSelected == true
    }
}

nonisolated package enum LiveScreenSelectionSupport: Equatable {
    case known, possible, unavailable

    package static func forItem(_ item: LiveScreenNode, in nodes: [LiveScreenNode],
                                previouslyExtended: (UInt64) -> Bool = { _ in false }) -> Self {
        guard item.canActivate, !item.isKeyboardChoice,
              [.listItem, .tableRow, .tableCell, .cell].contains(item.role) else { return .unavailable }
        if let multiSelect = item.multiSelect { return multiSelect ? .known : .unavailable }
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        var parent = item.parentID
        var visited: Set<UInt64> = []
        var list = false
        while let id = parent, visited.insert(id).inserted, let item = byID[id] {
            if let multiSelect = item.multiSelect { return multiSelect ? .known : .unavailable }
            if previouslyExtended(id) { return .known }
            if item.role == .list { list = true }
            parent = item.parentID
        }
        // An explicit modifier click is useful on a genuine list with unknown selection capability.
        // The session checks whether the click retained the earlier selection before accepting it.
        return list ? .possible : .unavailable
    }
}
