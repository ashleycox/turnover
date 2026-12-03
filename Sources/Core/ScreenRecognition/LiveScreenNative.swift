// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import TurnOverAX

/// AX reads and writes on the worker. A blank native label can be filled from the same visible control.
nonisolated enum LiveScreenNative {
    struct Element: Sendable {
        let identity: ElementKey
        let window: ElementKey
        let actions: Set<String>
        let observation: LiveScreenObservation

        var actionable: Bool {
            supports(.activate) || supports(.edit) || supports(.adjust(increase: true)) ||
                supports(.adjust(increase: false)) || supports(.select(extend: false))
        }

        func supports(_ action: LiveScreenAction) -> Bool {
            switch action {
            case .activate:
                return !actions.isDisjoint(with: [kAXPressAction, kAXPickAction, kAXShowMenuAction])
            case .adjust(let increase):
                return actions.contains(increase ? kAXIncrementAction : kAXDecrementAction)
            case .select:
                return [.radioButton, .listItem, .tableRow, .tableCell].contains(observation.role)
            case .edit:
                return [.editableText, .searchField, .comboBox].contains(observation.role)
            case .dismissPopup, .moveChoice:
                return false
            }
        }
    }

    private static let leafRoles: Set<Role> = [
        .button, .link, .checkBox, .toggleButton, .switchControl, .radioButton, .menuButton,
        .menuItem, .checkMenuItem, .radioMenuItem, .popUpButton, .dropDownList, .comboBox,
        .slider, .editableText, .passwordEdit, .searchField, .listItem, .tableRow, .tab,
        .staticText, .heading
    ]
    private static let groupRoles: Set<Role> = [.groupBox, .scrollPane, .list, .popupMenu, .menu, .toolBar, .tabControl]

    static func window(_ app: AXUIElement) -> AXUIElement? {
        app.element(kAXFocusedWindowAttribute) ?? app.element(kAXMainWindowAttribute)
    }

    static func read(pid: pid_t, in frame: CGRect) -> [Element] {
        guard !IsSecureEventInputEnabled() else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let window = window(app), let bounds = TurnOverObject.frame(window),
              LiveScreenGeometry.near(bounds, frame, within: 18) else { return [] }

        let stopAt = ContinuousClock.now + .milliseconds(180)
        var seen: Set<ElementKey> = []
        var output: [Element] = []
        var pending: [(AXUIElement, String?)] = [(window, nil)]
        var index = 0
        let windowID = ElementKey(window)
        while index < pending.count, index < 180, ContinuousClock.now < stopAt, !Task.isCancelled {
            let (element, parent) = pending[index]
            index += 1
            guard seen.insert(ElementKey(element)).inserted, element.pid == pid else { continue }
            let role = Role.from(axRole: element.role, subrole: element.string(kAXSubroleAttribute))
            var parentKey = parent
            if (leafRoles.contains(role) || groupRoles.contains(role)), let rect = TurnOverObject.frame(element),
               rect.width > 1, rect.height > 1, frame.intersects(rect) {
                var attributes = [kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute, kAXFocusedAttribute,
                                  kAXSelectedAttribute, kAXExpandedAttribute, "AXAllowsMultipleSelection"]
                if role != .passwordEdit { attributes.append(kAXValueAttribute) }
                let info = element.attrs(attributes)
                let value = info[kAXValueAttribute]
                let label = [info[kAXTitleAttribute] as? String, info[kAXDescriptionAttribute] as? String]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
                let stateValue = (value as? NSNumber)?.intValue
                let checked = [.checkBox, .switchControl, .toggleButton].contains(role) && [0, 1].contains(stateValue)
                    ? stateValue == 1 : nil
                let selected = (info[kAXSelectedAttribute] as? NSNumber)?.boolValue
                    ?? (role == .radioButton && [0, 1].contains(stateValue) ? stateValue == 1 : nil)
                let state = LiveScreenState(isChecked: checked, isSelected: selected,
                                            isEnabled: (info[kAXEnabledAttribute] as? NSNumber)?.boolValue,
                                            isFocused: (info[kAXFocusedAttribute] as? NSNumber)?.boolValue,
                                            isExpanded: (info[kAXExpandedAttribute] as? NSNumber)?.boolValue)
                let valueText = (value as? String) ?? (value as? NSNumber)?.stringValue
                let textRole = role == .staticText || role == .heading
                let outputLabel = label.isEmpty && textRole ? (valueText ?? "") : label
                let key = groupRoles.contains(role) ? "ax-\(index)" : nil
                let observation = LiveScreenObservation(role: role, label: String(outputLabel.prefix(240)), bounds: rect,
                                                        state: state,
                                                        value: textRole || role == .passwordEdit || checked != nil || role == .radioButton
                                                            ? nil : valueText.map { .text(String($0.prefix(480))) },
                                                        key: key, parentKey: parent,
                                                        multiSelect: (info["AXAllowsMultipleSelection"] as? NSNumber)?.boolValue)
                let names = leafRoles.contains(role) && !textRole
                    ? (element.actionNamesResult().value as? [String] ?? []) : []
                output.append(Element(identity: ElementKey(element), window: windowID,
                                      actions: Set(names), observation: observation))
                parentKey = key ?? parent
            }
            guard pending.count < 240, !leafRoles.contains(role) || CFEqual(element, window) else { continue }
            let children = element.attributeValuesResult(kAXChildrenAttribute, index: 0, maxValues: min(48, 240 - pending.count)).value as? [AXUIElement] ?? []
            pending.append(contentsOf: children.map { ($0, parentKey) })
        }
        return output
    }

    static func perform(_ action: LiveScreenAction, element: Element) -> ContinuousClock.Instant? {
        let target = element.identity.element
        let app = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard !IsSecureEventInputEnabled(), let current = window(app), CFEqual(current, element.window.element),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid,
              let bounds = TurnOverObject.frame(target),
              LiveScreenGeometry.near(bounds, element.observation.bounds, within: 8),
              (target.attr(kAXEnabledAttribute) as? NSNumber)?.boolValue != false,
              !Task.isCancelled else { return nil }
        let dispatched = ContinuousClock.now
        switch action {
        case .activate:
            let name: String
            if element.actions.contains(kAXPressAction) { name = kAXPressAction }
            else if element.actions.contains(kAXPickAction) { name = kAXPickAction }
            else if element.actions.contains(kAXShowMenuAction) { name = kAXShowMenuAction }
            else { return nil }
            return target.actionResult(name).value == true ? dispatched : nil
        case .adjust(let increase):
            let name = increase ? kAXIncrementAction : kAXDecrementAction
            guard element.actions.contains(name) else { return nil }
            return target.actionResult(name).value == true ? dispatched : nil
        case .select(let extend):
            if !extend, element.actions.contains(kAXPressAction) {
                return target.actionResult(kAXPressAction).value == true ? dispatched : nil
            }
            let selected = extend && (target.attr(kAXSelectedAttribute) as? NSNumber)?.boolValue == true
            return target.set(kAXSelectedAttribute, selected ? kCFBooleanFalse : kCFBooleanTrue) == .success ? dispatched : nil
        case .edit:
            guard element.observation.role != .passwordEdit else { return nil }
            return target.set(kAXFocusedAttribute, kCFBooleanTrue) == .success ? dispatched : nil
        case .dismissPopup, .moveChoice:
            return nil
        }
    }

    static func merge(_ visual: [LiveScreenObservation], with native: [Element],
                      surface: CGWindowID) -> [LiveScreenTree.Candidate] {
        var remaining = visual
        var output: [LiveScreenTree.Candidate] = []
        for element in native {
            var observation = element.observation
            let matching = remaining.indices.filter { index in
                let candidate = remaining[index]
                let roleMatches = candidate.role == observation.role ||
                    (candidate.role == .button && [.button, .menuButton, .popUpButton].contains(observation.role))
                let overlap = candidate.bounds.intersection(observation.bounds)
                guard !overlap.isNull else { return false }
                let area = overlap.width * overlap.height
                let size = min(candidate.bounds.width * candidate.bounds.height, observation.bounds.width * observation.bounds.height)
                let labelMatches = !observation.label.isEmpty && candidate.label.caseInsensitiveCompare(observation.label) == .orderedSame
                return (roleMatches || (candidate.role == .staticText && labelMatches)) && area >= size * 0.72
            }
            if matching.count == 1 {
                let visual = remaining.remove(at: matching[0])
                if observation.label.isEmpty, observation.role != .passwordEdit { observation.label = visual.label }
                observation.state.isChecked = observation.state.isChecked ?? visual.state.isChecked
                observation.state.isSelected = observation.state.isSelected ?? visual.state.isSelected
                observation.state.isExpanded = observation.state.isExpanded ?? visual.state.isExpanded
                observation.value = observation.value ?? visual.value
                observation.hitRect = visual.hitRect
                observation.evidenceRect = visual.evidenceRect
                observation.slider = visual.slider
                observation.multiSelect = observation.multiSelect ?? visual.multiSelect
            }
            if observation.role == .passwordEdit {
                remaining.removeAll { $0.bounds.intersects(observation.bounds) }
            }
            output.append(.init(observation: observation, native: element, surface: surface))
        }
        output += remaining.map { .init(observation: $0, surface: surface) }
        return output
    }
}
