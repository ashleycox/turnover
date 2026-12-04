// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

func liveScreenNavigationTests() {
    typealias Candidate = LiveScreenTree.Candidate

    test("live screen navigation: a measured toolbar cell keeps its glyph cursor") {
        let glyph = CGRect(x: 20, y: 20, width: 12, height: 14)
        let cell = glyph.insetBy(dx: -7, dy: -6)
        let hint = LiveScreenObservation(role: .image, label: "", bounds: glyph,
                                         visualCandidateRole: .button, glyphBounds: glyph)
        let confirmed = LiveScreenObservation(role: .button, label: "", bounds: cell, hitRect: glyph, glyphBounds: glyph)
        var nextID: UInt64 = 0
        let before = LiveScreenTree.update([], with: [.init(observation: hint, surface: 1)], nextID: &nextID)
        let after = LiveScreenTree.update(before, with: [.init(observation: confirmed, surface: 1)], nextID: &nextID)
        expect(after.first?.id, before.first?.id)
        check(after.first?.canActivate == true, "the measured cell supplies the default action")
    }

    func candidate(_ label: String, role: Role = .button, x: Int = 10, y: Int, key: String? = nil,
                   parent: String? = nil, state: LiveScreenState = .init(), value: LiveScreenValue? = nil,
                   surface: CGWindowID = 1) -> Candidate {
        let bounds = CGRect(x: x, y: y, width: 75, height: 15)
        return Candidate(observation: LiveScreenObservation(role: role, label: label, bounds: bounds, hitRect: bounds,
                                                           state: state, value: value, key: key, parentKey: parent), surface: surface)
    }

    test("live screen navigation: Tab continues from a heading between controls") {
        let heading = Candidate(observation: .init(role: .heading, label: "Output settings",
                                                   bounds: CGRect(x: 10, y: 34, width: 80, height: 15)), surface: 1)
        let form = [candidate("Browse", y: 10), heading,
                    candidate("Format", role: .popUpButton, y: 54), candidate("Apply", y: 80)]
        var id: UInt64 = 0
        let nodes = LiveScreenTree.update([], with: form, nextID: &id)
        let order = LiveScreenReadingOrder(nodes)
        let stops = order.items.filter(LiveScreenNavigation.isTabStop)
        expect(order.next(in: stops, from: nodes[1].id, forward: true)?.label, "Format")
        expect(order.next(in: stops, from: nodes[1].id, forward: false)?.label, "Browse")
        expect(order.next(in: stops, from: nodes[3].id, forward: true, wrap: true)?.label, "Browse")
    }

    test("live screen navigation: rapid Tab and Return follow the queued destination") {
        let heading = Candidate(observation: .init(role: .heading, label: "Export settings",
                                                   bounds: CGRect(x: 10, y: 34, width: 80, height: 15)), surface: 1)
        var id: UInt64 = 0
        let nodes = LiveScreenTree.update([], with: [candidate("Browse", y: 10), heading, candidate("Apply", y: 54)], nextID: &id)
        let order = LiveScreenReadingOrder(nodes)
        let stops = order.items.filter(LiveScreenNavigation.isTabStop)
        let headingID = nodes[1].id
        var input = LiveScreenNavigation.QueuedNavigation()
        let forward = input.enqueue(in: 1)
        let enterAfterTab = input.capture(headingID, in: 1)
        check(input.hasPendingMovement(in: 1), "Return is queued even though the current heading supplies no action")
        expect(input.target(for: enterAfterTab, at: headingID, in: 1), nil, "the heading cannot inherit the action")
        let apply = order.next(in: stops, from: headingID, forward: true)?.id
        expect(apply, nodes[2].id)
        input.finish(forward, at: apply)
        expect(input.target(for: enterAfterTab, at: apply, in: 1), apply)
        check(!input.hasPendingMovement(in: 1), "the next Return binds directly to the current control")
        let back = input.enqueue(in: 1)
        let enterAfterShiftTab = input.capture(apply, in: 1)
        let browse = order.next(in: stops, from: apply, forward: false)?.id
        expect(browse, nodes[0].id)
        input.finish(back, at: browse)
        expect(input.target(for: enterAfterShiftTab, at: browse, in: 1), browse)
        expect(input.target(for: enterAfterTab, at: browse, in: 1), nil, "a later navigation result cannot inherit earlier input")
    }

    test("live screen navigation: queued activation cannot inherit a redraw or another popup") {
        var input = LiveScreenNavigation.QueuedNavigation()
        let initial = input.capture(10, in: 3)
        expect(input.target(for: initial, at: 10, in: 3), 10)
        expect(input.target(for: initial, at: 11, in: 3), nil, "recognition chose a replacement reading position")
        let nextOption = input.enqueue(in: 3)
        let afterArrow = input.capture(10, in: 3)
        input.finish(nextOption, at: 11)
        expect(input.target(for: afterArrow, at: 11, in: 3), 11)
        expect(input.target(for: afterArrow, at: 12, in: 3), nil, "another option moved to the cursor after recognition")
        expect(input.target(for: afterArrow, at: 11, in: 4), nil, "the same item ID cannot bypass a changed popup scope")
        let cancelled = input.enqueue(in: 4)
        let afterCancelled = input.capture(11, in: 4)
        input.finish(cancelled, at: nil)
        expect(input.target(for: afterCancelled, at: 11, in: 4), nil)
    }

    test("live screen navigation: a pending input may enter only its own popup") {
        typealias Position = LiveScreenNavigation.ActionPosition
        let requested = Position(cursor: 7, revision: 1, popup: nil, dialog: 3)
        let opener = Position(cursor: 7, revision: 2, popup: 7, dialog: 3)
        check(requested.matches(requested, openingPopup: nil), "keep the original scope and cursor")
        check(opener.matches(requested, openingPopup: 7), "publishing the requested opener does not cancel its input")
        check(!opener.matches(requested, openingPopup: nil), "another control cannot borrow the opener's permission")
        check(!Position(cursor: 7, revision: 2, popup: nil, dialog: 4).matches(requested, openingPopup: 7),
              "a new dialog blocks dispatch even when the item ID survives")
        check(!Position(cursor: 8, revision: 1, popup: nil, dialog: 3).matches(requested, openingPopup: nil),
              "cursor movement invalidates the original request")
        check(!Position(cursor: 7, revision: 4, popup: 7, dialog: 3).matches(requested, openingPopup: 7),
              "closing and reopening a menu cannot revive old input")
    }

    test("live screen navigation: unnamed layout levels are transparent within real groups") {
        let area = CGRect(x: 0, y: 0, width: 100, height: 135)
        let layout = Candidate(observation: .init(role: .groupBox, label: "", bounds: area, key: "layout", parentKey: "tools"), surface: 1)
        let decoration = Candidate(observation: .init(role: .image, label: "", bounds: area, parentKey: "layout"), surface: 1)
        let mark = Candidate(observation: .init(role: .image, label: "", bounds: area, parentKey: "layout",
                                                visualCandidateRole: .button), surface: 1)
        let window = [candidate("Tools", role: .toolBar, y: 10, key: "tools"), layout, decoration,
                      candidate("Open", y: 30, parent: "layout"), mark,
                      candidate("Files", role: .pane, y: 75, key: "files"), candidate("Documents", role: .list, y: 100, parent: "files")]
        var id: UInt64 = 0
        let nodes = LiveScreenTree.update([], with: window, nextID: &id)
        let order = LiveScreenReadingOrder(nodes)
        expect(order.children(of: nil).map(\.label), ["Tools", "Files"])
        expect(order.children(of: nodes[0].id).map(\.id), [nodes[3].id, nodes[4].id])
        expect(order.parent(of: nodes[3].id)?.label, "Tools")
        expect(order.windowPart(from: nodes[3].id, forward: true)?.label, "Files")
        expect(order.windowPart(from: nodes[6].id, forward: false)?.label, "Tools")
    }

    test("live screen navigation: a confirmed dialog scopes tab stops and reading while open") {
        let open = candidate("Preferences", y: 10)
        var id: UInt64 = 0
        let before = LiveScreenTree.update([], with: [open], nextID: &id)
        let dialog = candidate("Export settings", role: .dialog, y: 25, key: LiveScreenPaneLayout.activeDialogKey)
        let expanded = LiveScreenTree.update(before, with: [open, dialog,
            candidate("File type", role: .popUpButton, y: 50, parent: LiveScreenPaneLayout.activeDialogKey),
            candidate("Save", y: 75, parent: LiveScreenPaneLayout.activeDialogKey)], nextID: &id)
        let root = LiveScreenPaneLayout.activeDialog(in: expanded)
        expect(root, expanded[1].id)
        let order = LiveScreenReadingOrder(expanded, scope: root)
        expect(order.items.map(\.label), ["File type", "Save"])
        let stops = order.items.filter(LiveScreenNavigation.isTabStop)
        expect(order.next(in: stops, from: expanded[3].id, forward: true, wrap: true)?.label, "File type")
        expect(order.item(before[0].id)?.id, nil)
        let closed = LiveScreenTree.update(expanded, with: [open], nextID: &id)
        expect(LiveScreenReadingOrder(closed).item(before[0].id)?.label, "Preferences")
    }

    test("live screen navigation: a read-only control retains its activation key without supplying input") {
        let bounds = CGRect(x: 10, y: 10, width: 75, height: 15)
        let observations: [LiveScreenObservation] = [
            .init(role: .menuButton, label: "File", bounds: bounds, allowsVisualVerification: false),
            .init(role: .image, label: "", bounds: bounds, visualCandidateRole: .popUpButton,
                  allowsVisualVerification: false),
            .init(role: .editableText, label: "Layer height", bounds: bounds, value: .text("0.2 mm"),
                  evidenceRect: bounds, allowsVisualVerification: false)
        ]
        let text = LiveScreenObservation(role: .staticText, label: "Title", bounds: bounds)
        var nextID: UInt64 = 0
        let nodes = LiveScreenTree.update([], with: (observations + [text]).map { .init(observation: $0, surface: 1) },
                                          nextID: &nextID)
        for node in nodes.dropLast() {
            check(LiveScreenNavigation.handlesActivationKey(for: node), "the app's unrelated focus must not receive the key")
            check(!node.canActivate, "reading evidence supplies no action")
        }
        if let regularText = nodes.last {
            check(!LiveScreenNavigation.handlesActivationKey(for: regularText), "ordinary recognised text has no activation handler")
        }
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

    test("live screen navigation: returning from a sheet finds the current control without reviving its old ID") {
        var nextID: UInt64 = 0
        let frame = CGRect(x: 0, y: 0, width: 500, height: 300)
        let before = LiveScreenTree.update([], with: [candidate("More options", x: 10, y: 65)], nextID: &nextID)[0]
        let otherWindow = candidate("More options", x: 50, y: 105, surface: 2)
        let near = candidate("More options", x: 50, y: 105)
        let far = candidate("More options", x: 200, y: 165)
        let moved = frame.offsetBy(dx: 40, dy: 40)
        let returned = LiveScreenTree.update([], with: [otherWindow, near, far], nextID: &nextID)
        expect(LiveScreenNavigation.returnedCursor(before, from: frame, to: moved, in: returned), returned[1].id)
        check(returned[1].id != before.id, "the saved cursor cannot revive an earlier action target")
        let ambiguous = LiveScreenTree.update([], with: [near, candidate("More options", x: 55, y: 105)], nextID: &nextID)
        expect(LiveScreenNavigation.returnedCursor(before, from: frame, to: moved, in: ambiguous), nil)
    }

    test("live screen navigation: application keys follow a newly drawn unique focus outline across backing scales") {
        let frame = CGRect(x: -60, y: 20, width: 240, height: 100)
        let fields = [CGRect(x: -32, y: 45, width: 56, height: 25),
                      CGRect(x: 57, y: 45, width: 56, height: 25)]
        func picture(scale: CGFloat, outlines: Set<Int>, movedLabel: Bool = false) -> CGImage? {
            guard let context = CGContext(data: nil, width: Int(frame.width * scale), height: Int(frame.height * scale),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -frame.minX, y: frame.maxY)
            context.scaleBy(x: 1, y: -1)
            context.setFillColor(gray: 0.96, alpha: 1)
            context.fill(frame)
            for (index, field) in fields.enumerated() {
                context.setFillColor(gray: movedLabel && index == 1 ? 0.54 : 0.90, alpha: 1)
                context.fill(field)
                if outlines.contains(index) {
                    context.setStrokeColor(red: 0.15, green: 0.39, blue: 0.88, alpha: 1)
                    context.setLineWidth(2)
                    context.stroke(field.insetBy(dx: -1, dy: -1))
                }
            }
            return context.makeImage()
        }
        for scale in [CGFloat(1), 1.5, 2] {
            func focused(from old: Set<Int>, to new: Set<Int>, movedLabel: Bool = false) -> Int? {
                guard let before = picture(scale: scale, outlines: old),
                      let after = picture(scale: scale, outlines: new, movedLabel: movedLabel) else { return nil }
                return LiveScreenFocusEvidence.newlyFocused(in: fields, before: before, beforeBounds: frame,
                                                             after: after, afterBounds: frame)
            }
            expect(focused(from: [0], to: [1]), 1)
            expect(focused(from: [0], to: []), nil)
            expect(focused(from: [0], to: [0]), nil)
            expect(focused(from: [], to: [0, 1]), nil)
            expect(focused(from: [], to: [1], movedLabel: true), nil)
            func outline(from old: Set<Int>, to new: Set<Int>, movedLabel: Bool = false) -> CGRect? {
                guard let before = picture(scale: scale, outlines: old),
                      let after = picture(scale: scale, outlines: new, movedLabel: movedLabel) else { return nil }
                return LiveScreenFocusEvidence.newOutline(before: before, after: after, frame: frame)
            }
            check(outline(from: [0], to: [1]).map { $0.insetBy(dx: -1, dy: -1).contains(fields[1]) } == true,
                  "find the arriving focus outline where there is no previously recognised control")
            expect(outline(from: [0], to: []), nil, "a departing outline cannot locate the new focus")
            expect(outline(from: [], to: [0, 1]), nil, "two arriving outlines are ambiguous")
            expect(outline(from: [], to: [1], movedLabel: true), nil, "a changing interior is not a focus outline")
        }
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

    test("live screen navigation: an arrow waits through missing frames for the same keyboard group") {
        let group = candidate("", role: .menu, y: 10, key: "choices")
        let toolbar = candidate("Toolbar", role: .toolBar, y: 1)
        func choice(_ title: String, y: Int, index: Int, surface: CGWindowID = 1) -> Candidate {
            Candidate(observation: .init(role: .menuItem, label: title, bounds: CGRect(x: 10, y: y, width: 130, height: 15),
                                         state: .init(isSelected: true, isFocused: true), parentKey: "choices",
                                         keyboardChoiceIndex: index), surface: surface)
        }
        var nextID: UInt64 = 0
        let initial = LiveScreenTree.update([], with: [toolbar, group, choice("Install", y: 30, index: 0)], nextID: &nextID)
        let anchor = LiveScreenNavigation.KeyboardChoiceAnchor(origin: initial[2], group: initial[1])
        let missing = LiveScreenTree.update(initial, with: [toolbar], nextID: &nextID)
        let held = LiveScreenNavigation.cursorAfterPublish(initial[2].id, oldPopup: nil, popup: nil, previous: initial,
                                                         nodes: missing, keeping: anchor)
        expect(held, initial[2].id)
        check(!missing.contains { $0.id == held }, "holding a cursor never creates a stale input target")
        let different = candidate("", role: .menu, y: 10, key: "choices", surface: 2)
        let foreign = LiveScreenTree.update(missing, with: [toolbar, different, choice("Other", y: 30, index: 1, surface: 2)],
                                            nextID: &nextID)
        expect(LiveScreenNavigation.focusedChoice(in: foreign, following: anchor)?.id, nil)
        let restored = LiveScreenTree.update(missing, with: [toolbar, group, choice("Advanced", y: 50, index: 1)], nextID: &nextID)
        check(restored[1].id != initial[1].id, "the group was recreated after a missed frame")
        expect(LiveScreenNavigation.cursorAfterPublish(held, oldPopup: nil, popup: nil, previous: missing,
                                                       nodes: restored, keeping: anchor), restored[2].id)
        expect(LiveScreenNavigation.cursorAfterPublish(held, oldPopup: nil, popup: nil, previous: initial, nodes: missing),
               missing[0].id, "normal navigation resumes when the pending arrow expires")
    }

    test("live screen navigation: Return follows a fresh submenu through untyped frames") {
        let group = candidate("", role: .menu, y: 10, key: "choices")
        let submenu = candidate("", role: .menu, x: 220, y: 100, key: "advanced")
        let toolbar = candidate("Toolbar", role: .toolBar, y: 1)
        func choice(_ title: String, x: Int, y: Int, parent: String, index: Int, surface: CGWindowID = 1) -> Candidate {
            Candidate(observation: .init(role: .menuItem, label: title, bounds: CGRect(x: x, y: y, width: 130, height: 15),
                                         state: .init(isSelected: true, isFocused: true), parentKey: parent,
                                         keyboardChoiceIndex: index), surface: surface)
        }
        var nextID: UInt64 = 0
        let initial = LiveScreenTree.update([], with: [toolbar, group, choice("Advanced", x: 10, y: 30, parent: "choices", index: 0)],
                                            nextID: &nextID)
        let origin = initial[2].id
        let anchor = LiveScreenNavigation.KeyboardChoiceAnchor(origin: initial[2], group: initial[1], isActivation: true)
        let missing = LiveScreenTree.update(initial, with: [toolbar], nextID: &nextID)
        expect(LiveScreenNavigation.cursorAfterPublish(origin, oldPopup: nil, popup: nil, previous: initial,
                                                       nodes: missing, keeping: anchor), origin)
        check(!missing.contains { $0.id == origin }, "waiting for a submenu does not keep an input target alive")
        expect(LiveScreenNavigation.focusedChoice(in: initial, following: anchor)?.id, nil)
        let reread = LiveScreenTree.update(missing, with: [toolbar, group, choice("Advanccd", x: 10, y: 30, parent: "choices", index: 0)],
                                           nextID: &nextID)
        expect(LiveScreenNavigation.focusedChoice(in: reread, following: anchor)?.id, nil,
               "recreating the old group and OCR row does not confirm Return")

        let expert = choice("Expert install", x: 220, y: 120, parent: "advanced", index: 0)
        let open = LiveScreenTree.update(missing, with: [toolbar, submenu, expert], nextID: &nextID)
        expect(LiveScreenNavigation.cursorAfterPublish(origin, oldPopup: nil, popup: nil, previous: missing, nodes: open,
                                                       keeping: anchor, followKeyboardHighlight: false), origin)
        expect(LiveScreenNavigation.cursorAfterPublish(origin, oldPopup: nil, popup: nil, previous: missing,
                                                       nodes: open, keeping: anchor), open[2].id)
        let ambiguous = LiveScreenTree.update(open, with: [toolbar, submenu, expert,
            choice("Graphical expert install", x: 220, y: 140, parent: "advanced", index: 1)], nextID: &nextID)
        expect(LiveScreenNavigation.focusedChoice(in: ambiguous, following: anchor)?.id, nil)

        let foreign = LiveScreenTree.update(missing, with: [toolbar, candidate("", role: .menu, x: 220, y: 100, key: "advanced", surface: 2),
            choice("Expert install", x: 220, y: 120, parent: "advanced", index: 0, surface: 2)], nextID: &nextID)
        expect(LiveScreenNavigation.focusedChoice(in: foreign, following: anchor)?.id, nil)
        expect(LiveScreenNavigation.cursorAfterPublish(origin, oldPopup: nil, popup: nil, previous: initial,
                                                       nodes: missing), missing[0].id)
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

    test("live screen navigation: inspection reads observed values and keeps action evidence separate") {
        let bounds = CGRect(x: 10, y: 100, width: 100, height: 22)
        let slider = LiveScreenSlider(start: CGPoint(x: 15, y: 111), end: CGPoint(x: 100, y: 111),
                                      thumb: CGPoint(x: 65, y: 111))
        let observed = LiveScreenObservation(role: .slider, label: "Balance", bounds: bounds, hitRect: bounds,
                                             value: .approximatePosition(0.6), slider: slider)
        let glyph = LiveScreenObservation(role: .image, label: "", bounds: bounds, visualCandidateRole: .button)
        let locked = candidate("Passcode", role: .passwordEdit, y: 70, value: .text("current secret"))
        let off = candidate("Open", y: 90, state: .init(isEnabled: false))
        var nextID: UInt64 = 0
        let nodes = LiveScreenTree.update([], with: [Candidate(observation: observed, surface: 1),
                                                   Candidate(observation: glyph, surface: 2), locked, off], nextID: &nextID)
        let active = LiveScreenNavigation.actionOptions(for: nodes[0])
        expect(active.map(\.action), [.adjust(increase: true), .adjust(increase: false)])
        let words = LiveScreenNavigation.inspectionWords(for: nodes[0], actions: active.map(\.title))
        expect(words.first, "Balance")
        check(words.contains { $0.contains(Phrases.percent(60)) }, "the estimated slider position is marked and read")
        var reread = observed
        reread.value = .text("61%")
        let fresh = LiveScreenNavigation.inspectionWords(for: nodes[0], observed: reread, actions: active.map(\.title))
        check(fresh.contains("61%"), "the current observed value replaces the displayed estimate for inspection")
        check(LiveScreenNavigation.actionOptions(for: nodes[0], inPopup: true).isEmpty,
              "an underlying control cannot be operated through an open popup")

        let provisional = LiveScreenNavigation.actionOptions(for: nodes[1])
        expect(provisional.map(\.action), [.activate])
        check(!nodes[1].canActivate && nodes[1].observation.hitRect == nil, "inspection keeps a provisional glyph unverified")
        check(LiveScreenNavigation.inspectionWords(for: nodes[1], actions: provisional.map(\.title)).contains("possible button"),
              "the provisional role is spoken explicitly")
        var mistakenPassword = observed
        mistakenPassword.label = "reread secret"
        let password = LiveScreenNavigation.inspectionWords(for: nodes[2], observed: mistakenPassword, actions: [])
        check(!password.contains { $0.contains("secret") }, "a fresh result never overrides the password reading boundary")
        check(LiveScreenNavigation.actionOptions(for: nodes[2]).isEmpty, "password fields have no recognised input action")
        check(LiveScreenNavigation.actionOptions(for: nodes[3]).isEmpty, "disabled controls have no available action")
    }

    test("live screen navigation: an unhighlighted checkbox keeps only its verified pointer route") {
        let group = candidate("Options", role: .groupBox, y: 10, key: "options")
        func toggle(_ title: String, index: Int, highlighted: Bool, pointer: Bool) -> Candidate {
            let bounds = CGRect(x: 10, y: 35 + 20 * index, width: 18, height: 18)
            return Candidate(observation: .init(role: .checkBox, label: title, bounds: bounds,
                                                hitRect: pointer ? bounds : nil, state: .init(isFocused: highlighted),
                                                parentKey: "options", keyboardChoiceUsesSpace: true,
                                                keyboardChoiceIndex: index), surface: 1)
        }
        var nextID: UInt64 = 0
        let nodes = LiveScreenTree.update([], with: [group, toggle("Keyboard", index: 0, highlighted: true, pointer: false),
                                                    toggle("Pointer", index: 1, highlighted: false, pointer: true),
                                                    toggle("Await highlight", index: 2, highlighted: false, pointer: false)],
                                          nextID: &nextID)
        expect(LiveScreenNavigation.actionOptions(for: nodes[1]).map(\.title), ["Toggle with Space"])
        expect(LiveScreenNavigation.actionOptions(for: nodes[2]).map(\.title), ["Toggle"])
        expect(LiveScreenNavigation.actionOptions(for: nodes[2]).map(\.action), [.activate])
        check(LiveScreenNavigation.actionOptions(for: nodes[3]).isEmpty, "a keyboard-only checkbox needs a visible highlight")
    }

    test("live screen navigation: the inspection command is available to custom keyboard bindings") {
        let name = "inspectRecognizedControl"
        check(GlobalCommands.shared.script(named: name) != nil, "inspection is a global named command")
        check(UserGestures.availableCommands().contains { $0.name == name }, "the Keys menu offers it for custom bindings")
        check(!GlobalCommands.shared.everyBinding.contains { _, commands in commands.contains { $0.name == name } },
              "inspection leaves all default keyboard styles undisturbed")
    }

    test("live screen navigation: a retained control reports only its newly observed state") {
        let unchecked = candidate("Sync", role: .checkBox, y: 10, state: .init(isChecked: false))
        let checked = candidate("Sync", role: .checkBox, y: 10, state: .init(isChecked: true))
        let unknown = candidate("Sync", role: .checkBox, y: 10)
        let other = candidate("Different control", role: .checkBox, y: 50, state: .init(isChecked: true))
        var nextID: UInt64 = 0
        let initial = LiveScreenTree.update([], with: [unchecked, other], nextID: &nextID)
        let changed = LiveScreenTree.update(initial, with: [checked, other], nextID: &nextID)
        expect(initial[0].id, changed[0].id)
        let delta = LiveScreenNavigation.changedDetails(from: initial[0], to: changed[0])
        expect(delta.value, nil)
        expect(delta.states, [State.checked.displayString])
        expect(LiveScreenNavigation.changedDetails(from: changed[0], to: changed[0]).states, [])
        expect(LiveScreenNavigation.changedDetails(from: changed[0], to: changed[1]).states, [])
        let missed = LiveScreenTree.update(changed, with: [unknown, other], nextID: &nextID)
        expect(LiveScreenNavigation.changedDetails(from: changed[0], to: missed[0]).states, [])
        check(!LiveScreenNavigation.inspectionWords(for: missed[0], actions: []).isEmpty,
              "an explicit check remains available after a frame misses the new state")
    }

    test("live screen navigation: a scrolled list keeps a surviving row without reusing an old slot") {
        let list = candidate("Files", role: .list, y: 10, key: "list")
        @MainActor func row(_ text: String, y: Int) -> Candidate { candidate(text, role: .listItem, y: y, parent: "list") }
        var nextID: UInt64 = 0
        let before = LiveScreenTree.update([], with: [list, row("Almond", y: 32), row("Banana", y: 52), row("Cherry", y: 72)],
                                           nextID: &nextID)
        let after = LiveScreenTree.update(before, with: [list, row("Banana", y: 32), row("Cherry", y: 52), row("Date", y: 72)],
                                          nextID: &nextID)
        expect(after[1].id, before[2].id)
        check(!after.contains { $0.id == before[1].id }, "a different visible row can't inherit an offscreen row's identity")
        expect(LiveScreenNavigation.anchor(before[2].id, from: before, in: after), after[1].id)
        expect(LiveScreenNavigation.anchor(before[1].id, from: before, in: after), after[1].id)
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
