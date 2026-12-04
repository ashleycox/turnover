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
        let help: String?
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
            case .dismissPopup, .moveChoice, .extendSelectionWithControl:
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

    static func focusedLeaf(pid: pid_t, in frame: CGRect) -> Element? {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              !IsSecureEventInputEnabled(), !Task.isCancelled else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        guard let window = window(app), let windowBounds = TurnOverObject.frame(window),
              LiveScreenGeometry.near(windowBounds, frame, within: 18),
              let focused = app.element(kAXFocusedUIElementAttribute), focused.pid == pid,
              let owner = focused.element(kAXWindowAttribute) ?? focused.element(kAXTopLevelUIElementAttribute),
              CFEqual(owner, window), let bounds = TurnOverObject.frame(focused), frame.intersects(bounds),
              bounds.width > 1, bounds.height > 1 else { return nil }
        let subrole = focused.string(kAXSubroleAttribute)
        let role = Role.from(axRole: focused.role, subrole: subrole)
        guard leafRoles.contains(role), role != .staticText, role != .heading, role != .passwordEdit else { return nil }
        return describe(focused, window: ElementKey(window), role: role, subrole: subrole, rect: bounds)
    }

    static func isFocusedEditor(_ focused: Element, for target: LiveScreenNode) -> Bool {
        let editor = focused.observation
        guard [.editableText, .searchField, .comboBox].contains(editor.role), editor.state.isEnabled != false else { return false }
        if let native = target.native { return focused.identity == native.identity && focused.window == native.window }
        // A visual control can be the wrapper around a native editor missing from the tree walk.
        guard let hit = target.observation.hitRect else { return false }
        return editor.bounds.contains(CGPoint(x: hit.midX, y: hit.midY)) &&
            editor.bounds.height <= hit.height * 1.8 && editor.bounds.intersection(hit).width >= hit.width * 0.75
    }

    static func markFocused(_ focused: Element, among elements: [Element]) -> [Element] {
        let ordered = elements.contains { $0.identity == focused.identity }
            ? elements : elements + [focused]
        return ordered.map { old in
            let selected = old.identity == focused.identity
            // Preserve the container link from the tree walk. The exact focused query has fresher state.
            var observation = selected ? focused.observation : old.observation
            observation.state.isFocused = selected
            observation.parentKey = old.observation.parentKey
            return Element(identity: old.identity, window: old.window, actions: selected ? focused.actions : old.actions,
                           help: selected ? focused.help : old.help, observation: observation)
        }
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
            let subrole = element.string(kAXSubroleAttribute)
            let role = Role.from(axRole: element.role, subrole: subrole)
            var parentKey = parent
            if (leafRoles.contains(role) || groupRoles.contains(role)), let rect = TurnOverObject.frame(element),
               rect.width > 1, rect.height > 1, frame.intersects(rect) {
                let key = groupRoles.contains(role) ? "ax-\(index)" : nil
                output.append(describe(element, window: windowID, role: role, subrole: subrole, rect: rect,
                                       key: key, parent: parent))
                parentKey = key ?? parent
            }
            guard pending.count < 240, !leafRoles.contains(role) || CFEqual(element, window) else { continue }
            let children = element.attributeValuesResult(kAXChildrenAttribute, index: 0, maxValues: min(48, 240 - pending.count)).value as? [AXUIElement] ?? []
            pending.append(contentsOf: children.map { ($0, parentKey) })
        }
        return output
    }

    private static let helpRoles: Set<Role> = [.button, .radioButton, .checkBox, .popUpButton, .menuButton, .toggleButton]
    private static let windowButtonSubroles = Set(["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"])

    private static func describe(_ element: AXUIElement, window: ElementKey, role: Role, subrole: String?,
                                 rect: CGRect, key: String? = nil, parent: String? = nil) -> Element {
        var attributes = [kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute, kAXFocusedAttribute,
                          kAXSelectedAttribute, kAXExpandedAttribute, "AXAllowsMultipleSelection"]
        if role != .passwordEdit { attributes.append(kAXValueAttribute) }
        if helpRoles.contains(role), !windowButtonSubroles.contains(subrole ?? "") { attributes.append(kAXHelpAttribute) }
        let info = element.attrs(attributes)
        let value = info[kAXValueAttribute]
        let label = [info[kAXTitleAttribute], info[kAXDescriptionAttribute]].compactMap(cleanLabel).first
        let help = cleanLabel(info[kAXHelpAttribute])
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
        let outputLabel = label ?? (textRole ? valueText : help.flatMap { $0.count <= 60 ? $0 : nil }) ?? ""
        let observation = LiveScreenObservation(role: role, label: String(outputLabel.prefix(240)), bounds: rect,
                                                state: state,
                                                value: textRole || role == .passwordEdit || checked != nil || role == .radioButton
                                                    ? nil : valueText.map { .text(String($0.prefix(480))) },
                                                key: key, parentKey: parent,
                                                multiSelect: (info["AXAllowsMultipleSelection"] as? NSNumber)?.boolValue)
        let names = leafRoles.contains(role) && !textRole
            ? (element.actionNamesResult().value as? [String] ?? []) : []
        return Element(identity: ElementKey(element), window: window, actions: Set(names), help: help.map { String($0.prefix(480)) },
                       observation: observation)
    }

    private static func cleanLabel(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    enum Hit: Sendable {
        case unavailable
        case blocked
        case control(Element)
    }

    /// Some providers expose controls at a point even when their children are missing from a bounded walk.
    static func hit(_ candidate: LiveScreenObservation, pid: pid_t, frame: CGRect) -> Hit {
        guard candidate.visualCandidateRole != nil,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, !IsSecureEventInputEnabled(),
              !Task.isCancelled else { return .blocked }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        guard let window = window(app), let windowBounds = TurnOverObject.frame(window),
              LiveScreenGeometry.near(windowBounds, frame, within: 18) else { return .unavailable }
        let point = CGPoint(x: candidate.bounds.midX, y: candidate.bounds.midY)
        var result: AXUIElement?
        guard frame.contains(point),
              AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &result) == .success,
              let result else { return .unavailable }
        guard result.pid == pid else { return .blocked }
        let subrole = result.string(kAXSubroleAttribute)
        let role = Role.from(axRole: result.role, subrole: subrole)
        guard leafRoles.contains(role), role != .staticText, role != .heading else { return .unavailable }
        guard let owner = result.element(kAXWindowAttribute) ?? result.element(kAXTopLevelUIElementAttribute),
              CFEqual(owner, window),
              let bounds = TurnOverObject.frame(result), matchingHint(candidate.bounds, bounds) else { return .blocked }
        return .control(describe(result, window: ElementKey(window), role: role, subrole: subrole, rect: bounds))
    }

    private static func matchingHint(_ hint: CGRect, _ control: CGRect) -> Bool {
        guard hint.contains(CGPoint(x: control.midX, y: control.midY)),
              control.contains(CGPoint(x: hint.midX, y: hint.midY)) else { return false }
        let area = hint.intersection(control)
        return area.width * area.height >= 0.36 * max(hint.width * hint.height, control.width * control.height)
    }

    static func supplement(_ native: [Element], candidates: [LiveScreenObservation], pid: pid_t,
                           frame: CGRect) -> [Element] {
        var results = native
        let deadline = ContinuousClock.now + .milliseconds(140)
        for candidate in candidates.lazy.filter({ $0.visualCandidateRole != nil }).prefix(5) {
            guard !Task.isCancelled, .now < deadline else { break }
            guard !results.contains(where: { matchingHint(candidate.bounds, $0.observation.bounds) }) else { continue }
            if case .control(let element) = hit(candidate, pid: pid, frame: frame),
               !results.contains(where: { $0.identity == element.identity }) {
                results.append(element)
            }
        }
        return results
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
        case .dismissPopup, .moveChoice, .extendSelectionWithControl:
            return nil
        }
    }

    static func merge(_ visual: [LiveScreenObservation], with native: [Element],
                      surface: CGWindowID) -> [LiveScreenTree.Candidate] {
        var remaining = visual
        let bitmapDialog = LiveScreenPaneLayout.activeDialogBounds(in: visual)
        var output: [LiveScreenTree.Candidate] = []
        var matchedToolbars: [String: String] = [:]
        for element in native {
            var observation = element.observation
            let matching = remaining.indices.filter { index in
                let candidate = remaining[index]
                // Native controls underneath a rendered overlay can still report overlapping frames.
                // Preserve those records for the background without giving them the overlay's actions.
                if bitmapDialog?.contains(candidate.bounds) == true { return false }
                let roleMatches = candidate.role == observation.role || rolesAgree(candidate.role, observation.role)
                    || (candidate.visualCandidateRole.map { rolesAgree($0, observation.role) } == true
                        && element.actionable && matchingHint(candidate.bounds, observation.bounds))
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
                if let ink = visual.glyphBounds, observation.bounds.contains(ink) {
                    observation.glyphBounds = ink
                }
                if observation.role == .toolBar, let visualKey = visual.key, let nativeKey = observation.key {
                    matchedToolbars[visualKey] = nativeKey
                } else if observation.parentKey == nil && visual.visualCandidateRole == .button {
                    observation.parentKey = visual.parentKey
                }
                observation.state.isChecked = observation.state.isChecked ?? visual.state.isChecked
                observation.state.isSelected = observation.state.isSelected ?? visual.state.isSelected
                observation.state.isExpanded = observation.state.isExpanded ?? visual.state.isExpanded
                observation.value = observation.value ?? visual.value
                observation.hitRect = visual.hitRect
                observation.evidenceRect = visual.evidenceRect
                observation.slider = visual.slider
                observation.measurementScale = visual.measurementScale
                observation.clickWithoutHover = visual.clickWithoutHover
                observation.numericInputCaption = visual.numericInputCaption
                observation.multiSelect = observation.multiSelect ?? visual.multiSelect
            }
            if observation.role == .passwordEdit {
                remaining.removeAll { $0.bounds.intersects(observation.bounds) }
            }
            output.append(.init(observation: observation, native: element, surface: surface))
        }
        output += remaining.map { .init(observation: $0, surface: surface) }
        for index in output.indices {
            if let parent = output[index].observation.parentKey, let nativeParent = matchedToolbars[parent] {
                output[index].observation.parentKey = nativeParent
            }
        }
        return output
    }

    private static func rolesAgree(_ visualRole: Role, _ nativeRole: Role) -> Bool {
        visualRole == .button && [.button, .menuButton, .popUpButton].contains(nativeRole)
    }
}
