// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

func liveScreenPaneLayoutTests() {
    let frame = CGRect(x: 0, y: 0, width: 740, height: 420)
    let left = CGRect(x: 28, y: 95, width: 75, height: 18)
    let right = CGRect(x: 410, y: 95, width: 75, height: 18)
    let leftTool = CGRect(x: 28, y: 65, width: 110, height: 24)
    let leftButton = CGRect(x: 32, y: 67, width: 21, height: 20)
    let sample: [LiveScreenObservation] = [
        .init(role: .menuBar, label: "Menu", bounds: CGRect(x: 5, y: 3, width: 680, height: 20), key: "menu"),
        .init(role: .toolBar, label: "Tools", bounds: leftTool, key: "tools"),
        .init(role: .button, label: "Previous", bounds: leftButton, hitRect: leftButton, parentKey: "tools"),
        .init(role: .staticText, label: "Left first", bounds: left),
        .init(role: .staticText, label: "Right first", bounds: right),
        .init(role: .button, label: "Left second", bounds: left.offsetBy(dx: 0, dy: 32), hitRect: left.offsetBy(dx: 0, dy: 32)),
        .init(role: .button, label: "Right second", bounds: right.offsetBy(dx: 0, dy: 32)),
        .init(role: .staticText, label: "Left third", bounds: left.offsetBy(dx: 0, dy: 64)),
        .init(role: .staticText, label: "Right third", bounds: right.offsetBy(dx: 0, dy: 64))
    ]
    func window(withDivider: Bool) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int(frame.width), height: Int(frame.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(gray: 0.21, alpha: 1)
        context.fill(frame)
        if withDivider {
            context.setFillColor(gray: 0.82, alpha: 1)
            context.fill(CGRect(x: 370, y: 0, width: 370, height: 390))
        }
        return context.makeImage()
    }

    test("live screen panes: a visible divider keeps each pane and its toolbar together") {
        guard let image = window(withDivider: true),
              let division = LiveScreenPaneLayout.division(in: image, frame: frame, observations: sample) else {
            return check(false, "sustained divider with observations on both sides")
        }
        var candidates = sample.map { LiveScreenTree.Candidate(observation: $0, surface: 1) }
        LiveScreenPaneLayout.group(&candidates, by: division, surface: 1)
        var nextID: UInt64 = 0
        let tree = LiveScreenTree.update([], with: LiveScreenPaneLayout.ordered(candidates), nextID: &nextID)
        let panes = tree.filter { $0.role == .pane }
        guard panes.count == 2, let toolbar = tree.first(where: { $0.role == .toolBar }) else {
            return check(false, "both occupied panes and the original toolbar are present")
        }
        expect(tree.first?.role, .menuBar)
        expect(toolbar.parentID, panes[0].id)
        expect(tree.first(where: { $0.label == "Previous" })?.parentID, toolbar.id)
        expect(tree.first(where: { $0.label == "Previous" })?.observation.hitRect, leftButton)
        let leaves = tree.filter { $0.label.hasPrefix("Left ") || $0.label.hasPrefix("Right ") }
        expect(leaves.map(\.label), ["Left first", "Left second", "Left third", "Right first", "Right second", "Right third"])
        expect(leaves.map(\.parentID), [panes[0].id, panes[0].id, panes[0].id, panes[1].id, panes[1].id, panes[1].id])
    }

    test("live screen panes: two sustained dividers keep three populated areas separate") {
        guard let context = CGContext(data: nil, width: Int(frame.width), height: Int(frame.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return check(false, "draw the window") }
        context.setFillColor(gray: 0.23, alpha: 1)
        context.fill(frame)
        context.setFillColor(gray: 0.76, alpha: 1)
        context.fill(CGRect(x: 190, y: 0, width: 390, height: 420))
        let controls = [28, 300, 620].flatMap { x in
            (0..<3).map { row in
                LiveScreenObservation(role: .button, label: "Tool \(x) \(row)",
                                       bounds: CGRect(x: x, y: 88 + row * 35, width: 56, height: 18))
            }
        }
        guard let image = context.makeImage(),
              let division = LiveScreenPaneLayout.division(in: image, frame: frame, observations: controls) else {
            return check(false, "three columns with separate backings")
        }
        var candidates = controls.map { LiveScreenTree.Candidate(observation: $0, surface: 1) }
        LiveScreenPaneLayout.group(&candidates, by: division, surface: 1)
        var nextID: UInt64 = 0
        let tree = LiveScreenTree.update([], with: LiveScreenPaneLayout.ordered(candidates), nextID: &nextID)
        let panes = tree.filter { $0.role == .pane }
        expect(panes.map(\.label), ["Left", "Middle", "Right"])
        for pane in panes { expect(tree.filter { $0.parentID == pane.id }.count, 3) }
        let narrow = controls.filter { $0.bounds.minX != 300 }
        let narrowDivision = LiveScreenPaneLayout.division(in: image, frame: frame, observations: narrow)
        var narrowCandidates = narrow.map { LiveScreenTree.Candidate(observation: $0, surface: 1) }
        LiveScreenPaneLayout.group(&narrowCandidates, by: narrowDivision, surface: 1)
        let narrowTree = LiveScreenTree.update([], with: LiveScreenPaneLayout.ordered(narrowCandidates), nextID: &nextID)
        expect(narrowTree.filter { $0.role == .pane }.count, 2, "an empty stripe does not add a navigation pane")
    }

    test("live screen panes: aligned columns of text need a visible divider") {
        guard let image = window(withDivider: false) else { return check(false, "window bitmap is available") }
        check(LiveScreenPaneLayout.division(in: image, frame: frame, observations: sample) == nil,
              "matching rows alone do not establish two panes")
    }
}
