// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import TurnOverCore

func liveScreenModelTests() {
    test("live screen capture: native toolbar detail fits within the UHD buffer budget") {
        expect(LiveScreenPixelTransform.captureSize(for: CGSize(width: 1728, height: 1000), scale: 2),
               CGSize(width: 3456, height: 2000))
        expect(LiveScreenPixelTransform.captureSize(for: CGSize(width: 1288, height: 716), scale: 2),
               CGSize(width: 2576, height: 1432))
        expect(LiveScreenPixelTransform.captureSize(for: CGSize(width: 180, height: 126), scale: 2),
               CGSize(width: 360, height: 252))
        expect(LiveScreenPixelTransform.captureSize(for: CGSize(width: 3000, height: 3000), scale: 2),
               CGSize(width: 2880, height: 2880))
        expect(LiveScreenPixelTransform.captureSize(for: CGSize(width: 3500, height: 700), scale: 2).width, 4096)
    }

    test("live screen capture: broad transparent padding is distinct from rounded corners and black artwork") {
        let bounds = CGRect(x: 0, y: 0, width: 128, height: 128)
        func image(_ paint: (CGContext) -> Void) -> CGImage? {
            guard let context = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            paint(context)
            return context.makeImage()
        }
        let padded = image { context in
            context.setFillColor(gray: 0.8, alpha: 1)
            context.fill(CGRect(x: 0, y: 46, width: 128, height: 82))
        }
        let rounded = image { context in
            context.setFillColor(gray: 0.8, alpha: 1)
            context.addPath(CGPath(roundedRect: bounds, cornerWidth: 12, cornerHeight: 12, transform: nil))
            context.fillPath()
        }
        let black = image { context in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(bounds)
        }
        expect(padded.map(LiveScreenPixelTransform.hasTransparentPadding), true)
        expect(rounded.map(LiveScreenPixelTransform.hasTransparentPadding), false)
        expect(black.map(LiveScreenPixelTransform.hasTransparentPadding), false)
    }

    test("live screen tree: a uniquely named control keeps its ID through a viewport resize") {
        let oldFrame = CGRect(x: -500, y: 25, width: 640, height: 400)
        let newFrame = CGRect(x: -730, y: 110, width: 920, height: 630)
        var next: UInt64 = 0
        func checkBox(_ label: String, x: CGFloat, y: CGFloat) -> LiveScreenTree.Candidate {
            let hit = CGRect(x: x, y: y, width: 18, height: 18)
            return .init(observation: .init(role: .checkBox, label: label, bounds: hit.insetBy(dx: -4, dy: 0),
                                            hitRect: hit), surface: 7)
        }
        let older = LiveScreenTree.update([], with: [checkBox("Preview", x: -455, y: 150)], nextID: &next)
        let target = checkBox("Preview", x: -595, y: 330)
        let resize = LiveScreenTree.Resize(surface: 7, from: oldFrame, to: newFrame)
        let updated = LiveScreenTree.update(older, with: [target],
                                            displacement: CGPoint(x: -230, y: 85), resize: resize, nextID: &next)
        expect(updated.first?.id, older.first?.id)
        expect(updated.first?.observation.hitRect, CGRect(x: -595, y: 330, width: 18, height: 18))
        let duplicated = LiveScreenTree.update(older, with: [target, checkBox("Preview", x: -388, y: 351)],
                                               displacement: CGPoint(x: -230, y: 85), resize: resize, nextID: &next)
        check(!duplicated.contains { $0.id == older.first?.id }, "a same-named replacement cannot inherit this identity")
    }
    func candidate(_ role: Role, _ label: String, y: CGFloat, surface: CGWindowID = 1,
                   key: String? = nil, parent: String? = nil) -> LiveScreenTree.Candidate {
        .init(observation: LiveScreenObservation(role: role, label: label,
                                                bounds: CGRect(x: 50, y: y, width: 90, height: 20),
                                                key: key, parentKey: parent),
              surface: surface)
    }

    test("live screen: resolving an icon keeps its identity only in the same place and window") {
        let bounds = CGRect(x: 38, y: 41, width: 24, height: 24)
        let icon = LiveScreenObservation(role: .image, label: "", bounds: bounds,
                                         evidenceRect: bounds, visualCandidateRole: .button)
        func node(_ item: LiveScreenObservation, in surface: CGWindowID = 1) -> LiveScreenTree.Candidate {
            .init(observation: item, surface: surface)
        }
        var serial: UInt64 = 0
        let before = LiveScreenTree.update([], with: [node(icon)], nextID: &serial)
        let button = LiveScreenObservation(role: .popUpButton, label: "Appearance",
                                           bounds: bounds.insetBy(dx: -1, dy: -2), hitRect: bounds)
        let contour = LiveScreenObservation(role: .image, label: "", bounds: bounds)
        let after = LiveScreenTree.update(before, with: [node(contour), node(button)], nextID: &serial)
        let verified = after.first { $0.role == .popUpButton }
        expect(verified?.id, before.first?.id)
        check(verified?.canActivate == true, "the verified role takes precedence over a duplicate contour")
        let available = LiveScreenTree.update(after, with: [node(icon)], nextID: &serial)
        expect(available.first?.id, verified?.id)
        check(available.first?.canActivate == false, "the reading identity survives loss of verification")
        let otherWindow = LiveScreenTree.update(before, with: [node(button, in: 2)], nextID: &serial)
        check(otherWindow.first?.id != before.first?.id, "a candidate cannot follow the evidence into another window")
        var moved = button
        moved.bounds = moved.bounds.offsetBy(dx: 16, dy: 0)
        let otherSlot = LiveScreenTree.update(before, with: [node(moved)], nextID: &serial)
        check(otherSlot.first?.id != before.first?.id, "a neighboring slot gets its own identity")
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

    test("live screen: passive display containers do not hide the window while a real panel blocks it") {
        let bounds = CGRect(x: 0, y: 0, width: 900, height: 600)
        let panelBounds = CGRect(x: 90, y: 90, width: 90, height: 90)
        let dock = LiveScreenWindow(id: 2, pid: 70, bounds: bounds, layer: 20, isDisplayContainer: true)
        let panel = LiveScreenWindow(id: 3, pid: 70, bounds: panelBounds, layer: 20)
        let notificationContainer = LiveScreenWindow(id: 4, pid: 81, bounds: bounds, layer: 23, isDisplayContainer: true)
        let notification = LiveScreenWindow(id: 5, pid: 81, bounds: panelBounds, layer: 23)
        let target = LiveScreenWindow(id: 1, pid: 80, bounds: bounds, layer: 0)
        let point = CGPoint(x: 100, y: 100)
        check(LiveScreenWindow.receives(point, window: 1, in: [notificationContainer, dock, target]), "passive containers")
        check(!LiveScreenWindow.receives(point, window: 1, in: [dock, panel, target]), "the Dock panel still gets the click")
        check(!LiveScreenWindow.receives(point, window: 1, in: [notificationContainer, notification, dock, target]),
              "the real notification still gets the click")
    }

    test("live screen: WindowServer's cursor surface leaves the control below it usable") {
        let bounds = CGRect(x: 441, y: 376, width: 28, height: 40)
        let point = CGPoint(x: 447, y: 382)
        let level = Int(CGWindowLevelForKey(.cursorWindow))
        check(LiveScreenWindow.describesCursor(name: "Cursor", layer: level, bounds: bounds, pointer: point),
              "the cursor rectangle follows the current pointer")
        check(!LiveScreenWindow.describesCursor(name: "Cursor", layer: level, bounds: bounds, pointer: .zero),
              "an unrelated rectangle does not follow the pointer")
        check(!LiveScreenWindow.describesCursor(name: "Panel", layer: level, bounds: bounds, pointer: point),
              "a high-level panel still blocks the point")
        let target = LiveScreenWindow(id: 1, pid: 20, bounds: CGRect(x: 20, y: 151, width: 640, height: 532), layer: 0)
        let cursor = LiveScreenWindow(id: 2, pid: 30, bounds: bounds, layer: level, isCursorSurface: true)
        let panel = LiveScreenWindow(id: 3, pid: 40, bounds: bounds, layer: level)
        check(LiveScreenWindow.receives(point, window: 1, in: [cursor, target]), "the cursor does not block a visible control")
        check(!LiveScreenWindow.receives(point, window: 1, in: [cursor, panel, target]), "the panel still covers the control")
    }

    test("live screen: capture metadata accepts a rectangle dictionary and an NSValue") {
        let rect = CGRect(x: 20.25, y: 12.5, width: 440, height: 246)
        expect(LiveScreenPixelTransform.rectangle(from: rect.dictionaryRepresentation), rect)
        expect(LiveScreenPixelTransform.rectangle(from: NSValue(rect: rect)), rect)
        expect(LiveScreenPixelTransform.rectangle(from: ["width": 440]), nil)
    }

    test("live screen: a cropped capture maps through padding and fractional backing pixels") {
        let buffer = CGSize(width: 1200, height: 900)
        let bounds = CGRect(x: -920, y: -144, width: 800, height: 600)
        let content = CGRect(x: 62.5, y: 31.25, width: 600, height: 450)
        let transform = LiveScreenPixelTransform(contentRect: content, scaleFactor: 1.5, contentScale: 0.75,
                                                 bufferSize: buffer, screenBounds: bounds)
        expect(transform?.completePixels(in: buffer), CGRect(x: 94, y: 47, width: 899, height: 674))
        let glyph = CGRect(x: 206.25, y: 103.125, width: 18, height: 18)
        expect(transform?.screenRect(forPixels: glyph), CGRect(x: -820, y: -94, width: 16, height: 16))
        let hit = CGRect(x: -824, y: -96, width: 16, height: 20)
        expect(transform?.pixelCrop(forScreenRect: hit), CGRect(x: 201, y: 100, width: 19, height: 24))
        expect(transform?.pixelCrop(forScreenRect: CGRect(x: -930, y: -150, width: 5, height: 5)), nil)
    }

    test("live screen: a clipped capture and metadata from before a resize are rejected") {
        let buffer = CGSize(width: 1200, height: 900)
        let bounds = CGRect(x: -920, y: -144, width: 800, height: 600)
        let content = CGRect(x: 62.5, y: 31.25, width: 600, height: 450)
        let clipped = content.offsetBy(dx: 145, dy: 0)
        check(LiveScreenPixelTransform(contentRect: clipped, scaleFactor: 1.5, contentScale: 0.75,
                                      bufferSize: buffer, screenBounds: bounds) == nil, "padding cannot cover missing window content")
        let resized = CGRect(origin: bounds.origin, size: CGSize(width: 840, height: 630))
        check(LiveScreenPixelTransform(contentRect: content, scaleFactor: 1.5, contentScale: 0.75,
                                      bufferSize: buffer, screenBounds: resized) == nil, "same aspect ratio with stale capture scale")
    }

    test("live screen: a slider moves from its observed thumb and stops at either end") {
        let start = CGPoint(x: 25, y: 10), end = CGPoint(x: 125, y: 10)
        let slider = LiveScreenSlider(start: start, end: end, thumb: CGPoint(x: 75, y: 10))
        expect(slider.movement(increase: true)?.to, CGPoint(x: 80, y: 10))
        expect(slider.movement(increase: false)?.to, CGPoint(x: 70, y: 10))
        let atEnd = LiveScreenSlider(start: start, end: end, thumb: end)
        check(atEnd.movement(increase: true) == nil, "no drag past the endpoint")
    }

    test("live screen: losing the evidence of a switch or slider value cannot confirm a change") {
        let bounds = CGRect(x: 20, y: 20, width: 50, height: 20)
        func node(_ role: Role, value: LiveScreenValue? = nil, checked: Bool? = nil) -> LiveScreenNode {
            var next: UInt64 = 0
            let observation = LiveScreenObservation(role: role, label: "Volume", bounds: bounds,
                                                    state: .init(isChecked: checked), value: value)
            return LiveScreenTree.update([], with: [.init(observation: observation, surface: 1)], nextID: &next)[0]
        }
        let checked = node(.checkBox, checked: true)
        check(!LiveScreenActionConfirmation.observed(.activate, from: checked, to: node(.checkBox)), "unknown does not mean unchecked")
        check(LiveScreenActionConfirmation.observed(.activate, from: checked, to: node(.checkBox, checked: false)), "a visible clear mark confirms the change")
        let slider = node(.slider, value: .approximatePosition(0.40))
        check(!LiveScreenActionConfirmation.observed(.adjust(increase: true), from: slider, to: node(.slider)), "missing slider value")
        check(!LiveScreenActionConfirmation.observed(.adjust(increase: true), from: slider, to: node(.slider, value: .approximatePosition(0.406))), "sub-step recognition noise")
        check(!LiveScreenActionConfirmation.observed(.adjust(increase: true), from: slider, to: node(.slider, value: .approximatePosition(0.35))), "moved in the other direction")
        check(LiveScreenActionConfirmation.observed(.adjust(increase: true), from: slider, to: node(.slider, value: .approximatePosition(0.45))), "observed movement")
    }

    test("live screen: a bounded list can try an extension with one selected row") {
        let frame = CGRect(x: 40, y: 30, width: 180, height: 240)
        let row = LiveScreenObservation(role: .listItem, label: "Desktop", bounds: frame.insetBy(dx: 4, dy: 10),
                                        hitRect: frame.insetBy(dx: 4, dy: 10), parentKey: "items")
        func support(_ multiSelect: Bool?, learned: Bool = false) -> LiveScreenSelectionSupport {
            let list = LiveScreenObservation(role: .list, label: "", bounds: frame, key: "items", multiSelect: multiSelect)
            var next: UInt64 = 0
            let nodes = LiveScreenTree.update([], with: [
                .init(observation: list, surface: 1), .init(observation: row, surface: 1)
            ], nextID: &next)
            return LiveScreenSelectionSupport.forItem(nodes[1], in: nodes) { learned && $0 == nodes[0].id }
        }
        expect(support(nil), .possible)
        expect(support(nil, learned: true), .known)
        expect(support(false, learned: true), .unavailable)
        expect(support(true), .known)
        check(LiveScreenActionConfirmation.extensionObserved(before: .init(), after: .init(isSelected: true)), "observed addition")
        check(!LiveScreenActionConfirmation.extensionObserved(before: .init(isSelected: true), after: .init()), "lost selection evidence is not an observed removal")
        check(LiveScreenActionConfirmation.extensionObserved(before: .init(isSelected: true), after: .init(isSelected: false)), "observed removal")
    }
}
