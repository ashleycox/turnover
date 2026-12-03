// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

func liveScreenModelTests() {
    func candidate(_ role: Role, _ label: String, y: CGFloat, surface: CGWindowID = 1,
                   key: String? = nil, parent: String? = nil) -> LiveScreenTree.Candidate {
        .init(observation: LiveScreenObservation(role: role, label: label,
                                                bounds: CGRect(x: 50, y: y, width: 90, height: 20),
                                                key: key, parentKey: parent),
              surface: surface)
    }

    test("live screen: a choice retains its identity after two options are inserted above it") {
        var next: UInt64 = 0
        let before = LiveScreenTree.update([], with: [
            candidate(.popupMenu, "", y: 0, key: "menu"),
            candidate(.menuItem, "PDF", y: 24, parent: "menu"),
            candidate(.menuItem, "PNG", y: 48, parent: "menu")
        ], nextID: &next)
        let after = LiveScreenTree.update(before, with: [
            candidate(.popupMenu, "", y: 0, key: "menu"),
            candidate(.menuItem, "JPEG", y: 24, parent: "menu"),
            candidate(.menuItem, "GIF", y: 48, parent: "menu"),
            candidate(.menuItem, "PDF", y: 72, parent: "menu"),
            candidate(.menuItem, "PNG", y: 96, parent: "menu")
        ], nextID: &next)
        expect(after[3].id, before[1].id)
        expect(after[4].id, before[2].id)
        check(after[1].id != before[1].id && after[2].id != before[2].id, "new options get new identities")
        expect(after[4].parentID, after[0].id)
    }

    test("live screen: choice replacement and a new surface cannot inherit the former item identity") {
        var next: UInt64 = 0
        let before = LiveScreenTree.update([], with: [
            candidate(.menuItem, "PDF", y: 20),
            candidate(.button, "Save", y: 80)
        ], nextID: &next)
        let after = LiveScreenTree.update(before, with: [
            candidate(.menuItem, "PNG", y: 20),
            candidate(.button, "Save", y: 80, surface: 2)
        ], nextID: &next)
        check(before.allSatisfy { old in !after.contains { $0.id == old.id } }, "identities were retired")
    }

    test("live screen: covered targets are refused even for windows of the same process") {
        let frame = CGRect(x: 30, y: 40, width: 300, height: 300)
        let window = LiveScreenWindow(id: 1, pid: 20, bounds: frame, layer: 0)
        let newer = LiveScreenWindow(id: 2, pid: 20, bounds: frame, layer: 0)
        let point = CGPoint(x: 150, y: 150)
        expect(LiveScreenWindow.primary(in: [newer, window], pid: 20)?.id, 2)
        check(!LiveScreenWindow.receives(point, window: 1, in: [newer, window]), "identical geometry does not make the other window safe")
        check(LiveScreenWindow.receives(point, window: 2, in: [newer, window]), "the point belongs to the window in front")
    }

    test("live screen: a slider moves from its observed thumb and stops at either end") {
        let start = CGPoint(x: 25, y: 10), end = CGPoint(x: 125, y: 10)
        let slider = LiveScreenSlider(start: start, end: end, thumb: CGPoint(x: 75, y: 10))
        expect(slider.movement(increase: true)?.to, CGPoint(x: 80, y: 10))
        expect(slider.movement(increase: false)?.to, CGPoint(x: 70, y: 10))
        let atEnd = LiveScreenSlider(start: start, end: end, thumb: end)
        check(atEnd.movement(increase: true) == nil, "no drag past the endpoint")
    }
}
