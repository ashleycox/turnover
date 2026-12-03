// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

func liveScreenNavigationTests() {
    typealias Candidate = LiveScreenTree.Candidate

    func candidate(_ label: String, role: Role = .button, x: Int = 10, y: Int, key: String? = nil,
                   parent: String? = nil, state: LiveScreenState = .init(), value: LiveScreenValue? = nil) -> Candidate {
        let bounds = CGRect(x: x, y: y, width: 75, height: 15)
        return Candidate(observation: LiveScreenObservation(role: role, label: label, bounds: bounds, hitRect: bounds,
                                                           state: state, value: value, key: key, parentKey: parent), surface: 1)
    }

    test("live screen navigation: renamed controls keep the cursor; a removed control yields to its next sibling") {
        let list = candidate("Display", role: .list, y: 10, key: "list")
        let former = candidate("Small", y: 40, parent: "list")
        let renamed = candidate("Smaller", y: 40, parent: "list")
        let sibling = candidate("Large", y: 70, parent: "list")
        let outside = candidate("Save", y: 52)
        var nextID: UInt64 = 0
        let before = LiveScreenTree.update([], with: [list, former, outside, sibling], nextID: &nextID)
        let after = LiveScreenTree.update(before, with: [list, renamed, outside, sibling], nextID: &nextID)
        expect(LiveScreenNavigation.anchor(before[1].id, from: before, in: after), after[1].id)
        let without = LiveScreenTree.update(after, with: [list, outside, sibling], nextID: &nextID)
        expect(LiveScreenNavigation.anchor(after[1].id, from: after, in: without), without[2].id)
    }

    test("live screen navigation: a popup opens to its selected option, tracks insertions and returns to its opener") {
        let opener = candidate("Size", role: .popUpButton, y: 10, key: "opener")
        let popup = candidate("Options", role: .popupMenu, y: 45, key: "menu", parent: "opener")
        let small = candidate("Small", role: .menuItem, y: 50, parent: "menu")
        let large = candidate("Large", role: .menuItem, y: 80, parent: "menu", state: .init(isSelected: true))
        let inserted = candidate("Medium", role: .menuItem, y: 66, parent: "menu")
        let unrelated = candidate("Save", y: 100)
        var nextID: UInt64 = 0
        let closed = LiveScreenTree.update([], with: [opener, unrelated], nextID: &nextID)
        let openerID = closed[0].id
        let open = LiveScreenTree.update(closed, with: [opener, popup, small, large, unrelated], nextID: &nextID)
        expect(LiveScreenNavigation.cursorAfterPublish(openerID, oldPopup: nil, popup: openerID, previous: closed, nodes: open), open[3].id)
        let changed = LiveScreenTree.update(open, with: [opener, popup, small, inserted, large, unrelated], nextID: &nextID)
        expect(LiveScreenNavigation.descendants(in: changed, of: openerID).map(\.label), ["Options", "Small", "Medium", "Large"])
        expect(LiveScreenNavigation.cursorAfterPublish(open[3].id, oldPopup: openerID, popup: openerID, previous: open, nodes: changed), changed[4].id)
        expect(LiveScreenNavigation.cursorAfterPublish(changed[4].id, oldPopup: openerID, popup: nil, previous: changed, nodes: closed), openerID)
        let custom = candidate("Custom", role: .menuItem, y: 80, parent: "menu")
        let replaced = LiveScreenTree.update(changed, with: [opener, popup, small, inserted, custom, unrelated], nextID: &nextID)
        check(replaced[4].id != changed[4].id, "a replacement option at the same position gets its own identity")
        expect(LiveScreenNavigation.cursorAfterPublish(changed[4].id, oldPopup: openerID, popup: openerID, previous: changed, nodes: replaced), replaced[3].id)
    }

    test("live screen navigation: the cursor follows a unique keyboard highlight from its previous row") {
        let group = candidate("", role: .menu, y: 10, key: "choices")
        func option(_ label: String, index: Int, highlighted: Bool) -> Candidate {
            let frame = CGRect(x: 10, y: 30 + index * 20, width: 130, height: 14)
            return Candidate(observation: .init(role: .menuItem, label: label, bounds: frame,
                                                state: .init(isSelected: highlighted, isFocused: highlighted),
                                                parentKey: "choices", keyboardChoiceIndex: index), surface: 1)
        }
        let disk = "Install", media = "Graphical install"
        let a = option(disk, index: 0, highlighted: true)
        let b = option(media, index: 1, highlighted: false)
        let c = option("More options", index: 2, highlighted: false)
        var nextID: UInt64 = 0
        let previous = LiveScreenTree.update([], with: [group, a, b, c], nextID: &nextID)
        let after = LiveScreenTree.update(previous, with: [group, option("Insta I I", index: 0, highlighted: false),
                                                         option(media, index: 1, highlighted: true), c], nextID: &nextID)
        expect(after[1].id, previous[1].id, "a changed OCR spelling keeps its identity in the same keyboard row")
        check(after[2].canActivate && after[2].observation.hitRect == nil, "a keyboard choice has no mouse region")
        expect(LiveScreenNavigation.cursorAfterPublish(previous[1].id, oldPopup: nil, popup: nil, previous: previous, nodes: after), after[2].id)
        expect(LiveScreenNavigation.cursorAfterPublish(previous[3].id, oldPopup: nil, popup: nil, previous: previous, nodes: after), after[3].id)
        let uncertain = LiveScreenTree.update(previous, with: [group, a, option(media, index: 1, highlighted: true), c], nextID: &nextID)
        check(LiveScreenNavigation.focusedChoice(in: uncertain, group: uncertain[0].id) == nil,
              "two highlights do not establish a keyboard input target")
        let highlighted = previous[1].observation
        var resampled = highlighted
        resampled.label = "Insta  ll"
        check(LiveScreenActionConfirmation.sameHighlightedChoice(highlighted, [resampled]), "OCR whitespace does not change the choice")
        check(!LiveScreenActionConfirmation.sameHighlightedChoice(highlighted, [after[2].observation]),
              "a move to a different highlight cannot authorise Return on the old item")
    }

    test("live screen navigation: vertical commands stay in the current group and prefer the nearer column") {
        let left = candidate("Top left", y: 10, parent: "grid")
        let right = candidate("Top right", x: 150, y: 10, parent: "grid")
        let bottomLeft = candidate("Bottom left", y: 56, parent: "grid")
        let bottomRight = candidate("Bottom right", x: 150, y: 50, parent: "grid")
        let otherGroup = candidate("Other group", y: 38, parent: "toolbar")
        let grid = candidate("Grid", role: .groupBox, y: 1, key: "grid")
        let toolbar = candidate("Toolbar", role: .toolBar, y: 1, key: "toolbar")
        var nextID: UInt64 = 0
        let nodes = LiveScreenTree.update([], with: [left, right, bottomLeft, bottomRight, otherGroup, grid, toolbar], nextID: &nextID)
        expect(LiveScreenNavigation.verticalNeighbour(of: nodes[0], in: nodes, down: true), nodes[2].id)
        expect(LiveScreenNavigation.verticalNeighbour(of: nodes[3], in: nodes, down: false), nodes[1].id)
    }

    test("live screen navigation: unknown states stay unknown and values in password fields stay private") {
        let unknown = candidate("Remember", role: .checkBox, y: 10)
        let unchecked = candidate("Sync", role: .checkBox, y: 40, state: .init(isChecked: false))
        let secret = candidate("Passcode", role: .passwordEdit, y: 70, value: .text("secret"))
        let approximate = candidate("Volume", role: .slider, y: 100, value: .approximatePosition(0.6))
        var nextID: UInt64 = 0
        let nodes = LiveScreenTree.update([], with: [unknown, unchecked, secret, approximate], nextID: &nextID)
        check(!LiveScreenNavigation.details(of: nodes[0]).states.contains(State.checked.negativeDisplayString), "absence of evidence does not announce an unchecked box")
        expect(LiveScreenNavigation.details(of: nodes[1]).states, [State.checked.negativeDisplayString])
        expect(LiveScreenNavigation.details(of: nodes[2]).value, nil)
        check(LiveScreenNavigation.details(of: nodes[3]).value?.contains(Phrases.percent(60)) == true, "slider estimates use the ordinary percent wording")
    }

    test("live screen navigation: repeating private speech stays private") {
        let previous = Speech.sink
        let mode = Speech.mode
        let voiceOver = Speech.voiceOverEnabledForOutput
        defer {
            Speech.sink = previous
            Speech.mode = mode
            Speech.voiceOverEnabledForOutput = voiceOver
        }
        Speech.mode = .talk
        Speech.voiceOverEnabledForOutput = { false }
        var repeated: [Bool] = []
        Speech.sink = { _ in repeated.append(Speech.isPrivateNow) }
        Speech.speakPrivate("Recognised words")
        Speech.repeatLastSpoken()
        Speech.speakText("Public words")
        Speech.repeatLastSpoken()
        expect(repeated, [true, true, false, false])
    }
}
