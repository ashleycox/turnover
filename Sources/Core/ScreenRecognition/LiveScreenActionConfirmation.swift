// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CoreGraphics

nonisolated package enum LiveScreenActionConfirmation {
    package static func sameHighlightedChoice(_ prior: LiveScreenObservation, _ fresh: [LiveScreenObservation]) -> Bool {
        let active = fresh.filter { $0.keyboardChoiceIndex != nil && $0.state.isFocused == true }
        guard active.count == 1, let current = active.first, let index = prior.keyboardChoiceIndex,
              index == current.keyboardChoiceIndex, prior.role == current.role,
              hypot(prior.bounds.midX - current.bounds.midX, prior.bounds.midY - current.bounds.midY) <= 5 else { return false }
        let oldName = prior.label.lowercased().filter { $0.isLetter || $0.isNumber }
        return !oldName.isEmpty && oldName == current.label.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// A later frame can lose a label, value or mark when a control is redrawn. Only a state actually
    /// observed after input may confirm the action.
    package static func observed(_ action: LiveScreenAction, from before: LiveScreenNode, to after: LiveScreenNode?) -> Bool {
        switch action {
        case .activate:
            if [.button, .link, .tab].contains(before.role) { return true }   // the control need not change state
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
            switch (before.value, after.value) {
            case (.approximatePosition(let old), .approximatePosition(let new)):
                return (increase ? new - old : old - new) >= 0.015
            case (.text(let old), .text(let new)):
                return !new.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && new != old
            default:
                return false
            }
        case .select(extend: true), .edit, .dismissPopup, .moveChoice:
            return false   // the session also needs the selection group, keyboard focus or popup surface
        }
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
