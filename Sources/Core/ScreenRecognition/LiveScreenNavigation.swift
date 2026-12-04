// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CoreGraphics

/// The reader's cursor in a live screen. It never stands in for the application's keyboard focus.
package final class LiveScreenNavigation {
    package static var shared: LiveScreenNavigation { LiveScreenSession.shared.navigation }

    package private(set) var currentID: UInt64? {
        didSet {
            if oldValue != currentID {
                cancelInspection()
                session.cancelTooltipProbe()
                session.cancelIconHint()
                RecognizedTextReview.reset()
            }
        }
    }
    private var popupID: UInt64?
    private var dialogID: UInt64?
    private var dialogReturn: (id: UInt64?, atRoot: Bool)?
    private var menuReturn: UInt64?
    private var atRoot = false
    private var readingOrder = LiveScreenReadingOrder([])
    private var editingID: UInt64?
    private var adjustingID: UInt64?
    private var sessionGeneration = 0
    private var inputScope = 0
    private var queuedNavigation = QueuedNavigation()
    private var inspection: Task<Void, Never>?
    package private(set) var usesApplicationKeyboard = false
    private unowned let session: LiveScreenSession

    init(session: LiveScreenSession) { self.session = session }
    private var nodes: [LiveScreenNode] { session.nodes }
    private var current: LiveScreenNode? { nodes.first { $0.id == currentID } }

    package var isReading: Bool { !nodes.isEmpty && editingID == nil && session.isCurrentWindow }
    package var isEditing: Bool { editingID != nil && session.isCurrentWindow }
    var takesApplicationArrows: Bool { usesApplicationKeyboard && session.isCurrentWindow }

    package struct KeyboardChoiceAnchor: Sendable {
        let origin: LiveScreenNode
        let group: LiveScreenNode
        let isActivation: Bool

        package init(origin: LiveScreenNode, group: LiveScreenNode, isActivation: Bool = false) {
            self.origin = origin
            self.group = group
            self.isActivation = isActivation
        }
    }

    /// A plain activation key can follow a Tab or menu movement already in the script queue.
    /// Only that command's destination can supersede the item visible when the key arrived.
    nonisolated package struct QueuedNavigation {
        package struct Activation {
            fileprivate let original: UInt64?
            fileprivate let movement: Int?
            fileprivate let scope: Int
        }

        private var issued = 0
        private var movementScope: Int?
        private var completed: (movement: Int, destination: UInt64?)?

        package init() {}

        package mutating func enqueue(in scope: Int) -> Int {
            issued += 1
            movementScope = scope
            return issued
        }

        package func hasPendingMovement(in scope: Int) -> Bool {
            issued != 0 && issued != completed?.movement && scope == movementScope
        }

        package mutating func finish(_ movement: Int, at destination: UInt64?) {
            completed = (movement, destination)
        }

        mutating func discardUnrunMovement() { movementScope = nil }

        package func capture(_ original: UInt64?, in scope: Int) -> Activation {
            Activation(original: original, movement: hasPendingMovement(in: scope) ? issued : nil, scope: scope)
        }

        package func target(for activation: Activation, at current: UInt64?, in scope: Int) -> UInt64? {
            guard activation.scope == scope else { return nil }
            let expected: UInt64?
            if let movement = activation.movement {
                guard completed?.movement == movement else { return nil }
                expected = completed?.destination
            } else {
                expected = activation.original
            }
            return expected == current ? expected : nil
        }
    }

    nonisolated package struct ActionPosition: Equatable {
        private let cursor: UInt64?
        private let revision: Int
        private let popup: UInt64?
        private let dialog: UInt64?

        package init(cursor: UInt64?, revision: Int, popup: UInt64?, dialog: UInt64?) {
            self.cursor = cursor
            self.revision = revision
            self.popup = popup
            self.dialog = dialog
        }

        package func matches(_ previous: Self, openingPopup: UInt64?) -> Bool {
            if self == previous { return true }
            // The first frame may publish the pending opener before input reaches the application.
            return popup != nil && popup == openingPopup && previous.popup == nil
                && revision == previous.revision + 1 && cursor == previous.cursor && dialog == previous.dialog
        }
    }

    var actionPosition: ActionPosition {
        .init(cursor: currentID, revision: inputScope, popup: popupID, dialog: dialogID)
    }

    package func didPublish(previous: [LiveScreenNode], keeping choice: KeyboardChoiceAnchor? = nil,
                            restoring restoredID: UInt64? = nil, followKeyboardHighlight: Bool = true) {
        let former = previous.first { $0.id == currentID }
        let oldPopup = popupID
        let oldDialog = dialogID
        popupID = session.popupOpenerID
        dialogID = LiveScreenPaneLayout.activeDialog(in: nodes)
        if oldPopup != popupID || oldDialog != dialogID { inputScope += 1 }
        readingOrder = LiveScreenReadingOrder(nodes, scope: popupID ?? dialogID)
        var anchor = restoredID ?? currentID
        if oldDialog != dialogID {
            menuReturn = nil
            if dialogID != nil {
                if oldDialog == nil { dialogReturn = (anchor, atRoot) }
                anchor = nil
                atRoot = false
            } else if let saved = dialogReturn {
                anchor = saved.id
                atRoot = saved.atRoot
                dialogReturn = nil
            }
        }
        if popupID != nil || restoredID != nil { atRoot = false }
        // An open pop-up still needs its real opener and parent keys when matching each new option.
        let scoped = popupID == nil ? readingOrder.items : Self.descendants(in: nodes, of: dialogID)
        currentID = atRoot ? nil : Self.cursorAfterPublish(anchor, oldPopup: oldPopup, popup: popupID, previous: previous,
                                                          nodes: scoped, keeping: choice,
                                                          followKeyboardHighlight: followKeyboardHighlight)
        if let adjustingID, currentID != adjustingID { self.adjustingID = nil }
        guard editingID == nil, session.isCurrentWindow else { return }
        if oldDialog != dialogID, let dialog = nodes.first(where: { $0.id == dialogID }) {
            speak(Self.words(for: dialog) + (current.map(wordsForDisplay) ?? []))
            Braille.refreshSoon()
            return
        }
        if let item = current {
            if let former, Self.samePresentation(former, item) {
                if inspection == nil {
                    let change = Self.changedDetails(from: former, to: item)
                    if change.value != nil || !change.states.isEmpty {
                        speak(Self.arranged([("value", change.value.map { [$0] } ?? []), ("state", change.states)]))
                    }
                }
            } else {
                report(item)
            }
        }
        Braille.refreshSoon()
    }

    package func didBeginEditing(id: UInt64) {
        guard currentID == id, session.isCurrentWindow else { session.finishEditing(); return }
        editingID = id
        adjustingID = nil
        cancelInspection()
        RecognizedTextReview.reset()
        ArrowQuickNav.updateApplicability()
        Speech.speakMessage(String(localized: "editing", comment: "Recognised text field is ready to type into"))
        Braille.refreshSoon()
    }

    package func didEndEditing() {
        guard editingID != nil else { return }
        editingID = nil
        ArrowQuickNav.updateApplicability()
        if session.isCurrentWindow, let current { report(current) } else { Braille.refreshSoon() }
    }

    package func didEndSession() {
        sessionGeneration += 1
        inputScope = 0
        queuedNavigation = .init()
        cancelInspection()
        currentID = nil
        popupID = nil
        dialogID = nil
        dialogReturn = nil
        menuReturn = nil
        atRoot = false
        readingOrder = LiveScreenReadingOrder([])
        editingID = nil
        adjustingID = nil
        usesApplicationKeyboard = false
        ArrowQuickNav.updateApplicability()
        Speech.cancel(source: "live screen recognition")
        Braille.refreshSoon()
    }

    package static func cursorAfterPublish(_ id: UInt64?, oldPopup: UInt64?, popup: UInt64?,
                                           previous: [LiveScreenNode], nodes: [LiveScreenNode],
                                           keeping choice: KeyboardChoiceAnchor? = nil,
                                           followKeyboardHighlight: Bool = true) -> UInt64? {
        if let popup {
            let options = descendants(in: nodes, of: popup).filter(isPopupItem)
            let initial = options.first { $0.state.isSelected == true } ?? options.first
            return oldPopup != popup || id == popup ? initial?.id ?? popup : anchor(id, from: previous, in: options) ?? popup
        }
        if let oldPopup, nodes.contains(where: { $0.id == oldPopup }),
           descendants(in: previous, of: oldPopup).contains(where: { $0.id == id }) { return oldPopup }
        if let choice, id == choice.origin.id {
            // An incomplete or pre-input frame can have no live choice yet.
            // Keep only the reading anchor until a new highlight is observed or the action expires.
            if followKeyboardHighlight, let focused = focusedChoice(in: nodes, following: choice) { return focused.id }
            return id
        }
        if let former = previous.first(where: { $0.id == id }), former.isKeyboardChoice, former.state.isFocused == true,
           let group = former.parentID {
            if let focused = focusedChoice(in: nodes, group: group) { return focused.id }
            if !nodes.contains(where: { $0.id == group }),
               let focused = focusedChoice(in: nodes.filter({ $0.surface == former.surface })) { return focused.id }
        }
        if id == nil, let focused = focusedChoice(in: nodes) { return focused.id }
        return anchor(id, from: previous, in: nodes)
    }

    package static func focusedChoice(in nodes: [LiveScreenNode], group: UInt64? = nil) -> LiveScreenNode? {
        let matches = nodes.filter {
            (group == nil || $0.parentID == group) && $0.isKeyboardChoice && $0.state.isFocused == true && $0.state.isEnabled != false
        }
        return matches.count == 1 ? matches.first : nil
    }

    package static func focusedChoice(in nodes: [LiveScreenNode], following anchor: KeyboardChoiceAnchor) -> LiveScreenNode? {
        let original = anchor.group
        if anchor.isActivation {
            let surface = nodes.filter { $0.surface == original.surface }
            guard let focused = focusedChoice(in: surface), focused.id != anchor.origin.id,
                  let group = surface.first(where: { $0.id == focused.parentID }) else { return nil }
            if sameChoiceGroup(group, as: original),
               focused.observation.keyboardChoiceIndex == anchor.origin.observation.keyboardChoiceIndex { return nil }
            return focused
        }
        let groups = nodes.filter { sameChoiceGroup($0, as: original) }
        guard groups.count == 1, let group = groups.first else { return nil }
        return focusedChoice(in: nodes, group: group.id)
    }

    private static func sameChoiceGroup(_ node: LiveScreenNode, as original: LiveScreenNode) -> Bool {
        guard node.role == original.role, node.surface == original.surface else { return false }
        if node.id == original.id { return true }
        let overlap = node.bounds.intersection(original.bounds)
        let area = max(node.bounds.width * node.bounds.height, original.bounds.width * original.bounds.height)
        return !overlap.isNull && area > 0 && overlap.width * overlap.height >= area * 0.70
    }

    /// Preserve the anchor even when its name, position in the reading order, or value changes.
    /// If it disappears, try the old sibling after it, then the one before it, then its parent.
    package static func anchor(_ id: UInt64?, from previous: [LiveScreenNode], in nodes: [LiveScreenNode]) -> UInt64? {
        guard let id else { return nodes.first(where: { $0.state.isFocused == true })?.id ?? nodes.first?.id }
        let remaining = Set(nodes.map(\.id))
        if remaining.contains(id) { return id }
        if let i = previous.firstIndex(where: { $0.id == id }) {
            let parent = previous[i].parentID
            let survives: (LiveScreenNode) -> Bool = { $0.parentID == parent && remaining.contains($0.id) }
            if let next = previous[(i + 1)...].first(where: survives) { return next.id }
            if let last = previous[..<i].last(where: survives) { return last.id }
            if let parent, remaining.contains(parent) { return parent }
        }
        return nodes.first?.id
    }

    /// Returning to a window can create fresh node IDs. This recovers the reading cursor only.
    package static func returnedCursor(_ item: LiveScreenNode, from oldBounds: CGRect, to newBounds: CGRect,
                                       in nodes: [LiveScreenNode]) -> UInt64? {
        guard oldBounds.width > 0, oldBounds.height > 0, newBounds.width > 0, newBounds.height > 0 else { return nil }
        let matches = nodes.filter {
            $0.surface == item.surface && $0.role == item.role && $0.label == item.label
        }
        let translated = CGPoint(x: newBounds.minX + item.bounds.midX - oldBounds.minX,
                                 y: newBounds.minY + item.bounds.midY - oldBounds.minY)
        let scaled = CGPoint(x: newBounds.minX + (item.bounds.midX - oldBounds.minX) * newBounds.width / oldBounds.width,
                             y: newBounds.minY + (item.bounds.midY - oldBounds.minY) * newBounds.height / oldBounds.height)
        let nearby = matches.filter {
            min(hypot($0.bounds.midX - translated.x, $0.bounds.midY - translated.y),
                hypot($0.bounds.midX - scaled.x, $0.bounds.midY - scaled.y)) <= 12
        }
        if nearby.count == 1 { return nearby.first?.id }
        return !item.label.isEmpty && matches.count == 1 ? matches.first?.id : nil
    }

    /// A pop-up is an active branch of the same tree. Navigation within it uses only its visible children.
    package static func descendants(in nodes: [LiveScreenNode], of root: UInt64?) -> [LiveScreenNode] {
        LiveScreenReadingOrder.descendants(in: nodes, of: root)
    }

    private func focus(_ item: LiveScreenNode) {
        if adjustingID != item.id { adjustingID = nil }
        atRoot = false
        if popupID == nil, readingOrder.ancestor(of: item.id, matching: { $0.role == .menuBar }) == nil { menuReturn = nil }
        currentID = item.id
        report(item)
        if !usesApplicationKeyboard { session.scheduleTooltip(for: item.id) }
    }

    func didResolveTooltip(id: UInt64) {
        guard isReading, let current, current.id == id, inspection == nil,
              session.knownTooltipName(for: current) != nil else { return }
        report(current)
        Braille.refreshSoon()
    }

    func didResolveIconHint(id: UInt64) {
        guard isReading, let current, current.id == id, inspection == nil,
              let description = iconDescription(for: current) else { return }
        speak([description])
        Braille.refreshSoon()
    }

    package func useApplicationKeyboard(_ enabled: Bool) {
        guard isReading else { return }
        setApplicationKeyboard(enabled)
        speak([enabled
            ? String(localized: "Application keyboard navigation", comment: "The app handles its own navigation keys")
            : String(localized: "Screen recognition navigation", comment: "Navigation keys move the live reading cursor")])
        if enabled { session.refreshApplicationFocus() }
    }

    func setApplicationKeyboard(_ enabled: Bool) {
        if usesApplicationKeyboard != enabled { inputScope += 1 }
        usesApplicationKeyboard = enabled
        adjustingID = nil
        if enabled { session.cancelTooltipProbe() }
        if !enabled { session.cancelApplicationFocus() }
        ArrowQuickNav.updateApplicability()
    }

    func followApplicationFocus(_ id: UInt64, repeatReport: Bool) -> Bool {
        guard isReading, let item = readingOrder.item(id) else { return false }
        if repeatReport || id != currentID { focus(item) }
        return true
    }

    func containsActionTarget(_ id: UInt64) -> Bool {
        if let popupID { return id == popupID || readingOrder.item(id) != nil }
        if dialogID != nil { return readingOrder.item(id) != nil }
        return true
    }

    private var activeItems: [LiveScreenNode] { readingOrder.items }

    struct ChooserEntry {
        let role: Role
        let item: MenuItem
    }

    var chooserRoles: Set<Role> {
        Set(activeItems.map { $0.observation.visualCandidateRole ?? $0.role })
    }

    func chooserEntries() -> [ChooserEntry]? {
        guard isReading else { return nil }
        let generation = sessionGeneration, popup = popupID
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        return activeItems.compactMap { node in
            let item = withReadName(node)
            let name = iconDescription(for: item) ?? Speech.withoutIconGlyphs(item.displayLabel)
            let kind = item.role == .staticText && !name.isEmpty ? "" : Self.roleDescription(for: item)
            guard !name.isEmpty || !kind.isEmpty else { return nil }
            let context = item.parentID.flatMap { byID[$0] }.map { Speech.withoutIconGlyphs($0.displayLabel) } ?? ""
            let details = Self.details(of: item)
            let title = Speech.joined([name, kind, details.value ?? ""] + details.states + [context == name ? "" : context])
            let id = item.id
            var entry = MenuItem(verbatim: title, .action { [weak self] in
                guard let self, self.isReading, self.sessionGeneration == generation, self.popupID == popup,
                      let target = self.activeItems.first(where: { $0.id == id }) else { Tones.edge(); return }
                self.focus(target)
            })
            entry.isPrivate = true
            return ChooserEntry(role: item.observation.visualCandidateRole ?? item.role, item: entry)
        }
    }

    private func siblings() -> [LiveScreenNode] {
        if popupID != nil { return activeItems.filter(Self.isPopupItem) }
        return readingOrder.siblings(of: currentID)
    }

    @discardableResult
    package func step(forward: Bool, grouped: Bool = false) -> Bool {
        guard isReading else { return false }
        let items = grouped || popupID != nil ? siblings() : activeItems
        move(in: items, forward: forward)
        return true
    }

    private func move(in items: [LiveScreenNode], forward: Bool, wrap: Bool = false) {
        let item = readingOrder.next(in: items, from: currentID, forward: forward, wrap: wrap)
        if let item { focus(item) } else { Tones.edge() }
    }

    package func quickArrow(_ key: String, search: (roles: Set<String>, name: String)? = nil) -> Bool {
        if key == "upArrow" || key == "downArrow" {
            let forward = key == "downArrow"
            if session.isCurrentWindow, session.isWaitingForKeyboardChoice { return true }
            if let current, current.isKeyboardChoice, isReading {
                return stepChoice(forward: forward, from: current.id)
            }
            // A popup or slider owns its directional keys even when the Quick Nav rotor has a kind selected.
            if popupID == nil, adjustingID == nil, let search,
               find(roles: search.roles, forward: forward, kind: search.name) { return true }
        }
        switch key {
        case "leftArrow": return adjust(increase: false) || step(forward: false)
        case "rightArrow": return adjust(increase: true) || step(forward: true)
        default: return vertical(down: key == "downArrow")
        }
    }

    package func vertical(down: Bool) -> Bool {
        guard isReading else { return false }
        if adjust(increase: !down) { return true }
        if popupID != nil { return step(forward: down) }
        guard let current else { return step(forward: down) }
        if let id = Self.verticalNeighbour(of: current, in: siblings(), down: down, sameParent: false),
           let item = readingOrder.item(id) {
            focus(item)
        } else { Tones.edge() }
        return true
    }

    package static func verticalNeighbour(of current: LiveScreenNode, in nodes: [LiveScreenNode], down: Bool,
                                          sameParent: Bool = true) -> UInt64? {
        let origin = current.bounds
        let direction: CGFloat = down ? 1 : -1
        var nearest: (id: UInt64, row: CGFloat, column: CGFloat)?
        for item in nodes where item.id != current.id && (!sameParent || item.parentID == current.parentID) {
            let distance = (item.bounds.midY - origin.midY) * direction
            guard distance > max(4, min(origin.height, item.bounds.height) / 3) else { continue }
            let column = abs(item.bounds.midX - origin.midX)
            let row = distance + column * 0.5
            if let nearest, row > nearest.row || (row == nearest.row && column >= nearest.column) { continue }
            nearest = (item.id, row, column)
        }
        return nearest?.id
    }

    package func edge(last: Bool, wholeWindow: Bool) -> Bool {
        guard isReading else { return false }
        let items: [LiveScreenNode]
        if wholeWindow, popupID == nil {
            items = config.general.macKeys && config.general.navigateByGroups ? readingOrder.children(of: nil) : activeItems
        } else {
            items = siblings()
        }
        if let item = last ? items.last : items.first { focus(item) } else { Tones.edge() }
        return true
    }

    func windowPart(forward: Bool) -> Bool {
        guard isReading else { return false }
        if popupID == nil, let part = readingOrder.windowPart(from: currentID, forward: forward) { focus(part) }
        else { Tones.edge() }
        return true
    }

    func topLevel() -> Bool {
        guard isReading else { return false }
        if let popupID { session.perform(.dismissPopup, on: popupID) }
        else if let first = readingOrder.children(of: nil).first { focus(first) }
        else { Tones.edge() }
        return true
    }

    func menuBar() -> Bool {
        guard isReading else { return false }
        if let popupID {
            session.perform(.dismissPopup, on: popupID)
            return true
        }
        guard let bar = activeItems.first(where: { $0.role == .menuBar }),
              let first = readingOrder.children(of: bar.id).first else {
            if dialogID != nil { Tones.edge(); return true }
            return false   // macOS's own menu bar may sit outside the captured window.
        }
        if readingOrder.ancestor(of: currentID, matching: { $0.id == bar.id }) != nil {
            if let returned = readingOrder.item(menuReturn) { focus(returned) }
            else { focusRoot() }
            menuReturn = nil
        } else {
            menuReturn = currentID
            focus(first)
        }
        return true
    }

    func reviewTextItem() -> (id: UInt64, text: String?)? {
        guard isReading else { return nil }
        guard let current else { return (0, nil) }
        let item = withReadName(current)
        switch item.role {
        case .editableText, .searchField:
            if case .text(let text) = item.observation.displayValue, !text.isEmpty { return (item.id, text) }
        case .staticText, .label, .heading, .textFrame, .document, .terminal:
            if case .text(let text) = item.value, !text.isEmpty { return (item.id, text) }
            let label = Speech.withoutIconGlyphs(item.displayLabel)
            if !label.isEmpty { return (item.id, label) }
        default: break
        }
        return (item.id, nil)
    }

    func findText(_ query: String, forward: Bool) -> Bool {
        guard isReading else { return false }
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        let matches = activeItems.filter { node in
            let item = withReadName(node)
            let value = Self.details(of: item).value ?? ""
            return [Speech.withoutIconGlyphs(item.displayLabel), value, iconDescription(for: item) ?? ""].contains {
                $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
        if let item = readingOrder.next(in: matches, from: currentID, forward: forward, wrap: true) { focus(item) }
        else { Speech.speakMessage(String(localized: "text not found", comment: "A search had no matches")) }
        return true
    }

    package func find(roles: Set<String>, forward: Bool, kind: String) -> Bool {
        var wanted = Set(roles.map { Role.from(axRole: $0, subrole: nil) }).subtracting([.unknown])
        if roles.contains("AXCheckBox") { wanted.formUnion([.switchControl, .toggleButton]) }
        if roles.contains("AXPopUpButton") { wanted.insert(.dropDownList) }
        if roles.contains("AXImage") { wanted.insert(.image) }
        if !roles.isDisjoint(with: ["AXTextField", "AXSearchField"]) { wanted.insert(.searchField) }
        return find(recognizedRoles: wanted, forward: forward, kind: kind)
    }

    func find(recognizedRoles wanted: Set<Role>, forward: Bool, kind: String) -> Bool {
        guard isReading, !wanted.isEmpty else { return false }
        let candidates = activeItems.filter {
            wanted.contains($0.role) || ($0.role == .image && $0.observation.visualCandidateRole.map(wanted.contains) == true)
        }
        if let item = readingOrder.next(in: candidates, from: currentID, forward: forward) { focus(item) }
        else { Speech.speakMessage(String(localized: "no more \(kind)", comment: "No more recognised items of this role in the window")) }
        return true
    }

    package func interact() -> Bool {
        guard isReading else { return false }
        guard let current else {
            if let first = readingOrder.children(of: nil).first { focus(first) } else { Tones.edge() }
            return true
        }
        switch current.role {
        case .slider where current.canActivate && current.state.isEnabled != false:
            adjustingID = current.id
            Speech.speakMessage(String(localized: "adjusting slider", comment: "Arrows now change the recognised slider"))
        case .editableText, .searchField, .comboBox, .popUpButton, .menuButton, .dropDownList:
            return activate()
        default:
            if let first = readingOrder.children(of: current.id).first { focus(first) }
            else { Tones.edge() }
        }
        return true
    }

    package func stopInteracting() -> Bool {
        guard session.isCurrentWindow else { return false }
        if editingID != nil || session.isWaitingForEditing { session.finishEditing(); return true }
        if adjustingID != nil {
            adjustingID = nil
            if let current { report(current) }
            return true
        }
        if let popupID { session.perform(.dismissPopup, on: popupID); return true }
        guard isReading else { return false }
        if let current, let parent = readingOrder.parent(of: current.id) { focus(parent) }
        else if !atRoot { focusRoot() }
        else { Tones.edge() }
        return true
    }

    private func focusRoot() {
        atRoot = true
        currentID = nil
        if let dialog = nodes.first(where: { $0.id == dialogID }) { report(dialog) }
        else { speak([String(localized: "top level", comment: "Spoken message")]) }
        Braille.refreshSoon()
    }

    package func reportCurrent() -> Bool {
        guard isReading else { return false }
        guard let current else {
            if let dialog = nodes.first(where: { $0.id == dialogID }) { report(dialog) }
            else { speak([String(localized: "top level", comment: "Spoken message")]) }
            return true
        }
        report(current)
        if !usesApplicationKeyboard { session.scheduleTooltip(for: current.id) }
        return true
    }

    package func inspectCurrent(expectedID: UInt64? = nil) -> Bool {
        guard isReading else { return false }
        guard let current, expectedID == nil || current.id == expectedID else { return true }
        cancelInspection()
        let id = current.id
        let generation = sessionGeneration
        let readProtected = current.role == .passwordEdit
        let session = self.session
        inspection = Task { [weak self, weak session] in
            let observation = readProtected ? nil : await session?.inspect(id: id)
            guard !Task.isCancelled, let self else { return }
            self.inspection = nil
            guard self.sessionGeneration == generation, self.isReading, let item = self.current, item.id == id else { return }
            var actions = self.actions(for: item).map(\.title)
            if item.pointerClickRect != nil { actions.append(Self.pointerClickTitle) }
            let displayed = self.withReadName(item)
            self.speak(Self.inspectionWords(for: displayed, observed: displayed.observation == item.observation ? observation : nil,
                                            actions: actions))
            Braille.refreshSoon()
        }
        return true
    }

    private func cancelInspection() {
        inspection?.cancel()
        inspection = nil
    }

    private func describeCurrentIcon(expectedID id: UInt64) {
        guard isReading, currentID == id else { return }
        cancelInspection()
        let generation = sessionGeneration
        let session = self.session
        inspection = Task { [weak self, weak session] in
            let description = await session?.describeIcon(id: id)
            guard !Task.isCancelled, let self else { return }
            self.inspection = nil
            guard self.sessionGeneration == generation, self.isReading, self.currentID == id else { return }
            let message = if let description {
                String(localized: "Possible icon description, \(description)", comment: "An on-device model's description of a visible icon")
            } else {
                String(localized: "No icon description available", comment: "The model could not describe the current icon")
            }
            self.speak([message])
        }
    }

    func readHelp() -> Bool {
        guard isReading else { return false }
        if let current {
            if let help = current.native?.help ?? session.knownTooltipName(for: current) {
                speak([help])
                return true
            }
            if popupID == nil, LiveScreenTooltipEvidence.canRead(current.observation) {
                readTooltip(expectedID: current.id)
                return true
            }
        }
        Speech.speakMessage(String(localized: "no help tag", comment: "An item with no help tag"))
        return true
    }

    private func readTooltip(expectedID id: UInt64) {
        guard isReading, currentID == id else { return }
        session.cancelTooltipProbe()
        cancelInspection()
        let generation = sessionGeneration
        let session = self.session
        inspection = Task { [weak self, weak session] in
            let tooltip = await session?.tooltip(for: id)
            guard !Task.isCancelled, let self else { return }
            self.inspection = nil
            guard self.sessionGeneration == generation, self.isReading, self.currentID == id else { return }
            self.speak([tooltip ?? String(localized: "No tooltip could be read", comment: "Spoken after checking the current icon for a tooltip")])
            if tooltip != nil { Braille.refreshSoon() }
        }
    }

    package func toFocus() -> Bool {
        guard isReading else { return false }
        let focused = activeItems.filter { $0.state.isFocused == true }
        if let choice = Self.focusedChoice(in: activeItems) { focus(choice) }
        else if focused.count == 1, let item = focused.first { focus(item) }
        else {
            session.refreshApplicationFocus(reason: .query)
        }
        return true
    }

    package func activate(expectedID: UInt64? = nil) -> Bool {
        if session.isCurrentWindow, session.isWaitingForKeyboardChoice { return true }
        guard isReading else { return false }
        guard let current else { Tones.edge(); return true }
        if let expectedID, expectedID != current.id { return true }   // the braille line is still showing the previous item
        if session.refreshRedrawnIcon(current.id) {
            speak([String(localized: "Scanning near current item", comment: "Started a local screen recognition scan")])
            return true
        }
        guard Self.isTabStop(current) || current.isVisualButtonMark else {
            if Self.isReadOnlyControl(current) {
                speak([String(localized: "no actions", comment: "No actions for this item")])
            } else { Tones.edge() }
            return true
        }
        if popupID != nil, !Self.isPopupItem(current) { Tones.edge(); return true }
        if current.isKeyboardChoice {
            session.perform(.activate, on: current.id)
            return true
        }
        switch current.role {
        case .slider: return interact()
        case .editableText, .searchField: session.perform(.edit, on: current.id)
        case .radioButton, .listItem, .tableRow, .tableCell: session.perform(.select(extend: false), on: current.id)
        default: session.perform(.activate, on: current.id)
        }
        return true
    }

    package func moveFocusHere() -> Bool {
        guard isReading, let current else { return false }
        guard [.editableText, .searchField, .comboBox].contains(current.role), Self.isTabStop(current) else { Tones.edge(); return true }
        session.perform(.edit, on: current.id)
        return true
    }

    package func select(extend: Bool) -> Bool {
        guard isReading, let current else { return false }
        if extend {
            guard Self.isTabStop(current), extensionSupport(for: current) != .unavailable else { return false }
            session.perform(.select(extend: true), on: current.id)
        } else if Self.isTabStop(current), !current.isKeyboardChoice,
                  [.listItem, .tableRow, .tableCell, .radioButton].contains(current.role) {
            session.perform(.select(extend: false), on: current.id)
        } else {
            return activate()
        }
        return true
    }

    package func readWindow() -> Bool {
        guard isReading else { return false }
        let text = activeItems.map { wordsForDisplay($0).joined(separator: ", ") }.joined(separator: ". ")
        Speech.asSource("live screen recognition") { Speech.speakPrivate(text) }
        return true
    }

    package func click(double: Bool) -> Bool {
        guard isReading else { return false }
        if double { Tones.edge(); return true }
        if let current, current.pointerClickRect != nil {
            session.click(on: current.id)
            return true
        }
        return activate()
    }

    package func toggleDisclosure() -> Bool {
        guard isReading else { return false }
        guard current?.role == .disclosureTriangle else { Tones.edge(); return true }
        return activate()
    }

    package func actionsMenu() -> Bool {
        guard isReading else { return false }
        session.cancelTooltipProbe()
        guard let current else {
            Speech.speakMessage(String(localized: "no actions", comment: "No actions for this item"))
            return true
        }
        let id = current.id
        let inspect = MenuItem(verbatim: String(localized: "Inspect current control",
                                                comment: "Reads the recognised control's details and its available actions"), .action { [weak self] in
            _ = self?.inspectCurrent(expectedID: id)
        })
        let scan = MenuItem(verbatim: String(localized: "Find nearby controls",
                                             comment: "Looks more closely around the reading cursor"), .action { [weak self] in
            guard let self, self.session.scanNearby(id: id) else { return }
            self.speak([String(localized: "Scanning near current item", comment: "Started a local screen recognition scan")])
        })
        let items = actions(for: current).map { title, action in
            MenuItem(verbatim: title, .action { [weak self] in
                guard let self, self.isReading, self.currentID == id else { return }
                self.session.perform(action, on: id)
            })
        }
        let keyboard = MenuItem(verbatim: usesApplicationKeyboard
            ? String(localized: "Use screen recognition navigation", comment: "Uses the reading cursor for navigation keys")
            : String(localized: "Use application keyboard navigation", comment: "Follows the app's own keyboard focus"),
            .action { [weak self] in
                guard let self, self.currentID == id else { return }
                self.useApplicationKeyboard(!self.usesApplicationKeyboard)
            })
        var tools = [inspect, keyboard]
        if current.pointerClickRect != nil { tools.append(pointerClickItem(id)) }
        if popupID == nil, current.role != .passwordEdit, !current.isKeyboardChoice { tools.append(scan) }
        if popupID == nil, LiveScreenTooltipEvidence.canRead(current.observation) {
            tools.append(MenuItem(verbatim: String(localized: "Read tooltip", comment: "Reveal and read the app's visible tooltip"),
                                  .action { [weak self] in self?.readTooltip(expectedID: id) }))
        }
        if LiveScreenIconLabels.canDescribe(current.observation) {
            tools.append(MenuItem(verbatim: String(localized: "Describe icon", comment: "Asks for an on-device icon description"),
                                  .action { [weak self] in self?.describeCurrentIcon(expectedID: id) }))
        }
        TurnOverMenu.shared.openList("Actions", items: tools + items)
        return true
    }

    private func actions(for item: LiveScreenNode) -> [(title: String, action: LiveScreenAction)] {
        Self.actionOptions(for: item, inPopup: popupID != nil, selection: extensionSupport(for: item))
    }

    private func pointerClickItem(_ id: UInt64) -> MenuItem {
        MenuItem(verbatim: Self.pointerClickTitle, .action { [weak self] in
            guard let self, self.isReading, self.currentID == id else { return }
            self.session.click(on: id)
        })
    }

    private static var pointerClickTitle: String {
        String(localized: "Click the visible item", comment: "Posts a mouse click at the current recognised item's visible target")
    }

    package static func actionOptions(for item: LiveScreenNode, inPopup: Bool = false,
                                      selection: LiveScreenSelectionSupport = .unavailable) -> [(title: String, action: LiveScreenAction)] {
        guard isTabStop(item), !inPopup || isPopupItem(item) else { return [] }
        if item.isKeyboardChoice {
            if item.state.isFocused != true, item.observation.keyboardChoiceUsesSpace,
               item.observation.hitRect != nil {
                return [(String(localized: "Toggle", comment: "Changes a checkbox with a verified pointer target"), .activate)]
            }
            guard item.state.isFocused == true else { return [] }
            if item.observation.keyboardChoiceUsesSpace {
                return [(String(localized: "Toggle with Space", comment: "Changes a highlighted text-mode checkbox"), .activate)]
            }
            return [(String(localized: "Activate with Return", comment: "Activates a highlighted text-mode choice"), .activate)]
        }
        switch item.role {
        case .image where item.observation.visualCandidateRole == .button:
            return [(String(localized: "Try activating", comment: "Requests a press only if the possible button can be verified"), .activate)]
        case .slider:
            var actions: [(String, LiveScreenAction)] = []
            if item.native?.supports(.adjust(increase: true)) == true || item.observation.slider?.movement(increase: true) != nil {
                actions.append((String(localized: "Increase", comment: "Increases a slider's value"), .adjust(increase: true)))
            }
            if item.native?.supports(.adjust(increase: false)) == true || item.observation.slider?.movement(increase: false) != nil {
                actions.append((String(localized: "Decrease", comment: "Decreases a slider's value"), .adjust(increase: false)))
            }
            return actions
        case .editableText, .searchField:
            return [(String(localized: "Edit", comment: "Focuses a text field for editing"), .edit)]
        case .radioButton, .listItem, .tableRow, .tableCell:
            var choices = [(String(localized: "Select", comment: "Selects an item"), LiveScreenAction.select(extend: false))]
            switch selection {
            case .known:
                choices.append((String(localized: "Change selection", comment: "Toggles an item in a multi-selection"), .select(extend: true)))
            case .possible:
                choices.append((String(localized: "Try changing selection", comment: "Tries a modifier click in a possibly multi-select list"), .select(extend: true)))
            case .unavailable: break
            }
            if selection != .unavailable, item.observation.hitRect != nil, item.native?.supports(.select(extend: true)) != true {
                choices.append((String(localized: "Change selection using Control",
                                       comment: "Toggles an item with Control in a list that expects that modifier"),
                                .extendSelectionWithControl))
            }
            return choices
        default:
            return [(String(localized: "Activate", comment: "Performs a control's usual action"), .activate)]
        }
    }

    private func extensionSupport(for item: LiveScreenNode) -> LiveScreenSelectionSupport {
        LiveScreenSelectionSupport.forItem(item, in: nodes) { session.selectionWasExtended(in: $0) }
    }

    private func adjust(increase: Bool) -> Bool {
        guard isReading, let adjustingID, currentID == adjustingID else { return false }
        session.perform(.adjust(increase: increase), on: adjustingID)
        return true
    }

    private func stepChoice(forward: Bool, from id: UInt64) -> Bool {
        guard isReading, currentID == id, let current, current.isKeyboardChoice, let group = current.parentID else { return false }
        guard let focused = Self.focusedChoice(in: activeItems, group: group) else { Tones.edge(); return true }
        currentID = focused.id
        session.perform(.moveChoice(forward: forward), on: focused.id)
        return true
    }

    private enum PlainCommand {
        case activation, extendSelection(UInt64), adjust(Bool, target: UInt64), radioStep(Bool, from: UInt64)
        case choiceStep(Bool, from: UInt64), nextTabStop(Bool), popupStep(Bool), popupEdge(Bool), leaveEditAndTab, applicationKey, stop, held

        var movesReadingCursor: Bool {
            switch self {
            case .nextTabStop, .popupStep, .popupEdge: return true
            default: return false
            }
        }
    }

    /// Use the same queue as object commands. InputManager's queued speech cancellation runs before a
    /// command reads an item, and a later key cannot overtake an earlier command from the ordered lane.
    package func queuePlainKey(_ gesture: KeyboardGesture) -> Bool {
        if queuedNavigation.hasPendingMovement(in: inputScope), !ScriptHandler.isScriptWaiting {
            queuedNavigation.discardUnrunMovement()
        }
        guard let command = plainCommand(for: gesture), UserGestures.lookup(gesture) == nil else { return false }
        if case .held = command { return true }
        let generation = sessionGeneration
        let scope = inputScope
        let activation = queuedNavigation.capture(currentID, in: scope)
        let movement = command.movesReadingCursor ? queuedNavigation.enqueue(in: scope) : nil
        let script = Script(name: "reviewLiveScreen", description: "", category: "Object navigation", owner: nil) { [weak self] gesture in
            guard let self, self.sessionGeneration == generation else { return }
            if let movement {
                let canMove = self.isReading && self.inputScope == scope
                if canMove { self.run(command, gesture: gesture, activation: activation) }
                self.queuedNavigation.finish(movement, at: canMove && self.inputScope == scope ? self.currentID : nil)
            } else if self.session.isCurrentWindow {
                self.run(command, gesture: gesture, activation: activation)
            }
        }
        ScriptHandler.queueScript(script, gesture: gesture)
        return true
    }

    private func plainCommand(for gesture: KeyboardGesture) -> PlainCommand? {
        let key = gesture.keyName
        if session.isWaitingForEditing, key == "v", gesture.modifiers == .command, session.isCurrentWindow { return .held }
        guard gesture.modifiers.subtracting(.shift).isEmpty else { return nil }
        if editingID != nil || session.isWaitingForEditing {
            guard session.isCurrentWindow else { return nil }
            if key == "escape", gesture.modifiers.isEmpty { return .stop }
            if key == "tab", editingID != nil { return .leaveEditAndTab }
            if session.isWaitingForEditing, gesture.isTypingKeyForCaretFocus || ["tab", "enter", "numpadEnter"].contains(key) { return .held }
            return nil
        }
        if usesApplicationKeyboard {
            guard ["tab", "space", "enter", "numpadEnter", "leftArrow", "downArrow", "rightArrow", "upArrow",
                   "home", "end", "escape"].contains(key), session.isCurrentWindow else { return nil }
            if gesture.isRepeat, ["space", "enter", "numpadEnter"].contains(key) { return .held }
            return .applicationKey
        }
        if session.isCurrentWindow, session.isWaitingForKeyboardChoice, gesture.modifiers.isEmpty,
           ["upArrow", "downArrow", "space", "enter", "numpadEnter"].contains(key) { return .held }
        if key == "tab", !isReading, session.isCurrentWindow { return .applicationKey }
        guard ["tab", "space", "enter", "numpadEnter", "leftArrow", "downArrow", "rightArrow", "upArrow", "home", "end", "escape"].contains(key),
              isReading else { return nil }
        // Let a text-mode checklist use its own Tab and Return if its footer is unavailable to the reader.
        if current?.observation.keyboardChoiceUsesSpace == true,
           key == "tab" || key == "enter" || key == "numpadEnter",
           dialogID == nil || activeItems.lazy.filter({ $0.role == .button && Self.isTabStop($0) }).prefix(2).count < 2 {
            return nil
        }
        if key == "tab" {
            return tabStops.isEmpty && popupID == nil && dialogID == nil ? .applicationKey : .nextTabStop(gesture.modifiers.isEmpty)
        }
        if key == "space", gesture.modifiers == .shift, let current, Self.isTabStop(current), extensionSupport(for: current) != .unavailable {
            return gesture.isRepeat ? .held : .extendSelection(current.id)
        }
        guard gesture.modifiers.isEmpty else { return nil }
        switch key {
        case "space", "enter", "numpadEnter":
            // The reading cursor can be on text while the application's keyboard focus is on a button.
            guard queuedNavigation.hasPendingMovement(in: inputScope) || current.map(Self.handlesActivationKey) == true else {
                return .held
            }
            return gesture.isRepeat ? .held : .activation
        case "leftArrow", "downArrow", "rightArrow", "upArrow":
            if let adjustingID { return .adjust(key == "rightArrow" || key == "upArrow", target: adjustingID) }
            if popupID != nil && (key == "upArrow" || key == "downArrow") { return .popupStep(key == "downArrow") }
            if let current, current.isKeyboardChoice, key == "upArrow" || key == "downArrow" {
                return gesture.isRepeat ? .held : .choiceStep(key == "downArrow", from: current.id)
            }
            if let currentID, radioGroup.count > 1 { return .radioStep(key == "rightArrow" || key == "downArrow", from: currentID) }
            return nil
        case "home", "end": return popupID != nil ? .popupEdge(key == "end") : nil
        case "escape" where popupID != nil || adjustingID != nil: return .stop
        default: return nil
        }
    }

    private func run(_ command: PlainCommand, gesture: KeyboardGesture, activation: QueuedNavigation.Activation) {
        switch command {
        // A frame can remove a control while its key is waiting in the queue. The cursor's recovery
        // target is for reading and cannot inherit an action the user asked to perform on the old item.
        case .activation:
            if let target = queuedNavigation.target(for: activation, at: currentID, in: inputScope) {
                _ = activate(expectedID: target)
            }
        case .extendSelection(let target):
            if currentID == target { _ = select(extend: true) }
        case .nextTabStop(let forward):
            if isReading { move(in: tabStops, forward: forward, wrap: true) }
        case .popupStep(let forward):
            if popupID != nil { _ = step(forward: forward) }
        case .popupEdge(let last):
            if popupID != nil { _ = edge(last: last, wholeWindow: false) }
        case .choiceStep(let forward, let origin):
            _ = stepChoice(forward: forward, from: origin)
        case .radioStep(let forward, let origin):
            guard currentID == origin else { return }
            let group = radioGroup
            guard group.count > 1 else { return }
            move(in: group, forward: forward, wrap: true)
            if let current { session.perform(.select(extend: false), on: current.id) }
        case .adjust(let increase, let target):
            if currentID == target { _ = adjust(increase: increase) }
        case .leaveEditAndTab:
            session.finishEditing()
            gesture.send()
        case .applicationKey:
            if !usesApplicationKeyboard {
                guard gesture.keyName == "tab" else { return }
                let stops = tabStops
                if isReading, !stops.isEmpty {
                    move(in: stops, forward: gesture.modifiers.isEmpty, wrap: true)
                    return
                }
                guard popupID == nil, dialogID == nil else { return }
                session.sendApplicationKey(gesture, transient: true)
                return
            }
            session.sendApplicationKey(gesture)
        case .stop: _ = stopInteracting()
        case .held: break
        }
    }

    private var tabStops: [LiveScreenNode] {
        activeItems.filter { (Self.isTabStop($0) || session.canProbeButton($0)) && (popupID == nil || Self.isPopupItem($0)) }
    }

    private var radioGroup: [LiveScreenNode] {
        guard let current, current.role == .radioButton, let group = current.parentID else { return [] }
        return activeItems.filter { $0.role == .radioButton && $0.parentID == group && Self.isTabStop($0) }
    }

    package static func isTabStop(_ item: LiveScreenNode) -> Bool {
        (item.canActivate || (item.role == .image && item.observation.visualCandidateRole == .button &&
                                item.observation.allowsVisualVerification)) &&
            item.state.isEnabled != false && item.role != .passwordEdit
    }

    package static func handlesActivationKey(for item: LiveScreenNode) -> Bool {
        isTabStop(item) || item.isVisualButtonMark || item.state.isEnabled == false || isReadOnlyControl(item)
    }

    private static func isReadOnlyControl(_ item: LiveScreenNode) -> Bool {
        // An activation key while reading one of these would otherwise reach the app's unrelated current focus.
        item.native == nil && !item.canActivate && (LiveScreenDetail.isNumericReading(item.observation) ||
            item.role == .menuButton || item.observation.visualCandidateRole == .popUpButton)
    }

    private static func isPopupItem(_ item: LiveScreenNode) -> Bool {
        [.menuItem, .checkMenuItem, .radioMenuItem, .listItem].contains(item.role)
    }

    package func brailleItem() -> (id: UInt64, words: [String], role: Role)? {
        guard isReading else { return nil }
        guard let current else {
            if let dialog = nodes.first(where: { $0.id == dialogID }) { return (0, Self.words(for: dialog), .dialog) }
            return (0, [String(localized: "top level", comment: "Spoken message")], .window)
        }
        let displayed = withReadName(current)
        return (current.id, displayWords(for: displayed), displayed.role)
    }

    private func speak(_ words: [String]) {
        guard !words.isEmpty else { return }
        Speech.asSource("live screen recognition") { Speech.speakPrivate(words.joined(separator: ", ")) }
    }

    private func report(_ item: LiveScreenNode) {
        speak(wordsForDisplay(item))
        Braille.recognizedItemChanged()
        session.scheduleIconHint(for: item)
    }

    private func wordsForDisplay(_ item: LiveScreenNode) -> [String] {
        displayWords(for: withReadName(item))
    }

    private func displayWords(for item: LiveScreenNode) -> [String] {
        let words = Self.words(for: item)
        if let description = iconDescription(for: item) { return words + [description] }
        return words
    }

    private func iconDescription(for item: LiveScreenNode) -> String? {
        guard item.displayLabel.isEmpty, let description = session.knownIconHint(for: item) else { return nil }
        return String(localized: "Icon description, \(description)", comment: "A generated description of the control's visible shape")
    }

    private func withReadName(_ item: LiveScreenNode) -> LiveScreenNode {
        guard let tooltip = session.tooltipPresentation(for: item) else { return item }
        return Self.presentingTooltip(tooltip.name, button: tooltip.button, on: item)
    }

    package static func presentingTooltip(_ name: String, button: Bool, on item: LiveScreenNode) -> LiveScreenNode {
        var observation = item.observation
        observation.label = name
        observation.refinedCaption = nil
        if button { observation.role = .button }
        if observation.role == .image || button { observation.visualCandidateRole = nil }
        return .init(id: item.id, parentID: item.parentID, observation: observation, native: item.native, surface: item.surface)
    }

    private static func roleDescription(for node: LiveScreenNode) -> String {
        if node.native == nil, LiveScreenDetail.isNumericReading(node.observation) {
            return String(localized: "read-only text field", comment: "A field whose displayed value was recognised without an editing action")
        }
        if node.role == .image, node.observation.visualCandidateRole == .button {
            return String(localized: "possible button", comment: "A visual icon that may respond to activation")
        }
        if node.role == .image, node.observation.visualCandidateRole == .popUpButton {
            return String(localized: "possible pop-up button", comment: "A separate visual dropdown arrow with no confirmed action")
        }
        return node.role.displayString
    }

    private static func arranged(_ pieces: [(String, [String])]) -> [String] {
        Speech.arranged(pieces, by: config.presentation.verbosity(for: AppRequest.frontApp?.bundleIdentifier))
    }

    private static func words(for node: LiveScreenNode) -> [String] {
        let label = Speech.withoutIconGlyphs(node.displayLabel)
        var pieces: [(String, [String])] = []
        if !label.isEmpty { pieces.append(("name", [label])) }
        if node.role != .staticText, node.role != .unknown {
            pieces.append(("role", [roleDescription(for: node)]))
        }
        let details = details(of: node)
        if let value = details.value { pieces.append(("value", [value])) }
        pieces.append(("state", details.states))
        let words = arranged(pieces)
        return words.isEmpty ? [String(localized: "item", comment: "Recognised item with no readable name or role")] : words
    }

    package static func samePresentation(_ first: LiveScreenNode, _ second: LiveScreenNode) -> Bool {
        first.id == second.id && first.surface == second.surface && first.role == second.role &&
            first.displayLabel == second.displayLabel && first.observation.visualCandidateRole == second.observation.visualCandidateRole
    }

    package static func changedDetails(from previous: LiveScreenNode, to current: LiveScreenNode)
        -> (value: String?, states: [String]) {
        guard samePresentation(previous, current) else { return (nil, []) }
        let old = details(of: previous)
        let new = details(of: current)
        var changedStates = new.states.filter { !old.states.contains($0) && $0 != unknownState }
        if previous.state.isEnabled == false, current.state.isEnabled == true {
            changedStates.append(String(localized: "available", comment: "A previously disabled control can now be operated"))
        }
        return (new.value != old.value ? new.value : nil, changedStates)
    }

    package static func inspectionWords(for item: LiveScreenNode, observed: LiveScreenObservation? = nil,
                                       actions: [String]) -> [String] {
        var observation = observed ?? item.observation
        if observation.label.isEmpty { observation.label = item.label }
        if item.role == .passwordEdit {
            observation = item.observation
        }
        let current = LiveScreenNode(id: item.id, parentID: item.parentID, observation: observation,
                                     native: item.native, surface: item.surface)
        let label = Speech.withoutIconGlyphs(current.displayLabel)
        var words: [String] = []
        if !label.isEmpty { words.append(label) }
        else if current.role != .staticText, current.role != .unknown {
            words.append(String(localized: "unlabelled", comment: "The recognised control has no readable name"))
        }
        words.append(roleDescription(for: current))
        let details = details(of: current)
        if let value = details.value { words.append(value) }
        else if current.role == .slider {
            words.append(String(localized: "value unknown", comment: "The slider has no readable value or position"))
        }
        words.append(contentsOf: details.states)
        if !actions.isEmpty {
            words.append(String(localized: "Available actions are \(ListFormatter.localizedString(byJoining: actions))",
                                comment: "Introduces actions the recognised control currently offers"))
            if item.role == .image, item.observation.visualCandidateRole == .button {
                words.append(String(localized: "Activation will be checked before input.",
                                    comment: "A visual button still needs live confirmation"))
            }
        } else if item.isKeyboardChoice, item.state.isEnabled != false, item.state.isFocused != true {
            words.append(String(localized: "Use Up or Down to highlight the choice before activating it.",
                                comment: "The recognised menu item can only activate when the application highlights it"))
        } else {
            words.append(String(localized: "no actions", comment: "No actions for this item"))
        }
        return words
    }

    private static var unknownState: String {
        String(localized: "state unknown", comment: "A recognised control's state could not be read from the screen")
    }

    /// Values and states explicitly observed. Native speech defaults for absent flags would invent visual states.
    package static func details(of item: LiveScreenNode) -> (value: String?, states: [String]) {
        let role = item.role, state = item.state
        let value: String?
        switch item.observation.displayValue {
        case .text(let text) where role != .passwordEdit && text != item.displayLabel: value = text
        case .approximatePosition(let fraction) where fraction.isFinite:
            let percent = Phrases.percent(Int((max(0, min(1, fraction)) * 100).rounded()))
            value = String(localized: "about \(percent)", comment: "An estimated value read from the position of a recognised slider")
        default: value = nil
        }
        var states: [String] = []
        if let checked = state.isChecked {
            switch role {
            case .switchControl: states.append(checked ? State.on.displayString : State.off.displayString)
            case .toggleButton: states.append(checked ? State.pressed.displayString : State.pressed.negativeDisplayString)
            case .radioButton: states.append(checked ? State.selected.displayString : State.selected.negativeDisplayString)
            default: states.append(checked ? State.checked.displayString : State.checked.negativeDisplayString)
            }
        } else if [.checkBox, .switchControl, .toggleButton].contains(role) || (role == .radioButton && state.isSelected == nil) {
            states.append(unknownState)
        }
        if let selected = state.isSelected, role != .radioButton || state.isChecked == nil {
            states.append(selected ? State.selected.displayString : State.selected.negativeDisplayString)
        }
        if let expanded = state.isExpanded { states.append(expanded ? State.expanded.displayString : State.collapsed.displayString) }
        if state.isEnabled == false { states.append(State.unavailable.displayString) }
        return (value, states)
    }
}
