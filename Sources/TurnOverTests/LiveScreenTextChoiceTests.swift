// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import TurnOverCore

func liveScreenTextChoiceTests() {
    let frame = CGRect(x: 0, y: 0, width: 256, height: 180)
    let lines: [LiveScreenDetection.TextLine] = [
        .init("First option", CGRect(x: 32, y: 32, width: 68, height: 12)),
        .init("Second option", CGRect(x: 32, y: 52, width: 73, height: 12)),
        .init("Third option", CGRect(x: 32, y: 72, width: 68, height: 12)),
        .init("Fourth option", CGRect(x: 32, y: 92, width: 79, height: 12)),
        .init("A status footer", CGRect(x: 32, y: 145, width: 85, height: 12)),
    ]

    func fixture(selected: Int, brightBackground: Bool = false) throws -> CGImage {
        let background: [UInt8] = brightBackground ? [255, 255, 255, 255] : [0, 0, 156, 255]
        let highlight: [UInt8] = brightBackground ? [22, 99, 223, 255] : [168, 168, 168, 255]
        let width = Int(frame.width), height = Int(frame.height)
        var bytes: [UInt8] = []
        for y in 0..<height {
            for x in 0..<width {
                let first = 30 + selected * 20
                bytes.append(contentsOf: (20..<220).contains(x) && (first..<(first + 16)).contains(y) ? highlight : background)
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return image
    }

    test("live screen text choices: inverse video yields ordered keyboard options and retires a footer") {
        let before = LiveScreenDetection.classify(lines: lines, contours: [], pixels: try fixture(selected: 0), frame: frame)
        let after = LiveScreenDetection.classify(lines: lines, contours: [], pixels: try fixture(selected: 2), frame: frame)
        let rows = before.filter { $0.role == .menuItem }.sorted { $0.bounds.midY < $1.bounds.midY }
        let newRows = after.filter { $0.role == .menuItem }.sorted { $0.bounds.midY < $1.bounds.midY }
        expect(rows.map(\.label), ["First option", "Second option", "Third option", "Fourth option"])
        expect(rows.map(\.keyboardChoiceIndex), [0, 1, 2, 3])
        expect(rows.map(\.state.isSelected), [true, false, false, false])
        expect(newRows.map(\.state.isFocused), [false, false, true, false])
        check(rows.allSatisfy { $0.hitRect == nil }, "the terminal band supplies no mouse hit target")
        check(after.contains { $0.role == .staticText && $0.label == "A status footer" }, "the footer remains readable text")
    }

    test("live screen text choices: a short selected caption needs extra ink before it is reread") {
        var captions = lines
        captions[1] = .init("On", CGRect(x: 32, y: 52, width: 12, height: 12))
        let recognized = LiveScreenDetection.classify(lines: captions, contours: [], pixels: try fixture(selected: 1),
                                                      frame: frame, originalText: captions)
        let active = recognized.filter { $0.state.isFocused == true }
        expect(active.map(\.label), ["On"])
        expect(active.first?.keyboardChoiceIndex, 1)
        expect(active.first?.hitRect, nil)
    }

    test("live screen text choices: a bright desktop selection highlight alone gives no keyboard menu") {
        let result = LiveScreenDetection.classify(lines: lines, contours: [],
                                                   pixels: try fixture(selected: 2, brightBackground: true), frame: frame)
        check(!result.contains { $0.keyboardChoiceIndex != nil }, "an app list selection is not a terminal affordance")
    }

    let toggleFrame = CGRect(x: 0, y: 0, width: 260, height: 145)
    func bracketLines(transform: (CGRect) -> CGRect = { $0 }) -> [LiveScreenDetection.TextLine] {
        [
            .init("Ixl Show latency", transform(CGRect(x: 32, y: 33, width: 130, height: 14))),
            .init("I l Keep history", transform(CGRect(x: 32, y: 55, width: 130, height: 14))),
            .init("Ixl Play sound", transform(CGRect(x: 32, y: 77, width: 120, height: 14)))
        ]
    }

    enum DialogChrome {
        case none, panel, oneButton, twoButtons
    }

    func bracketFixture(focused: Int?, checked: [Bool], drawBrackets: Bool = true,
                        chrome: DialogChrome = .none, title: Bool = false, shadow: Bool = false) throws -> CGImage {
        let width = Int(toggleFrame.width), height = Int(toggleFrame.height)
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let row = (y - 29) / 22
                let start = 33 + row * 22
                let line = (0..<3).contains(row) && (start..<(start + 14)).contains(y)
                let focus = focused == row && (20..<224).contains(x) && ((start - 4)..<(start + 18)).contains(y)
                let arm = y == start || y == start + 13
                let stem = (32..<34).contains(x) || (58..<60).contains(x)
                let corner = arm && ((32..<38).contains(x) || (54..<60).contains(x))
                let dy = y - start
                let mark = line && checked[row] && (3...10).contains(dy)
                    && (abs(x - (42 + dy - 3)) <= 1 || abs(x - (49 - dy + 3)) <= 1)
                let panel = chrome != .none && (12..<230).contains(x) && ((title ? 21 : 15)..<133).contains(y)
                let firstButton = (chrome == .oneButton || chrome == .twoButtons) && (45..<103).contains(x)
                let secondButton = chrome == .twoButtons && (125..<194).contains(x)
                let button = (firstButton || secondButton) && (105..<123).contains(y)
                let ink = y >= 109 && y < 117 && ((59..<80).contains(x) || (142..<177).contains(x))
                    && x % 5 < 2
                let titleBand = title && (12..<230).contains(x) && (7..<21).contains(y)
                let titleInk = (85..<161).contains(x) && (11..<17).contains(y) && x % 5 < 2
                let dropShadow = shadow && ((230..<244).contains(x) && (18..<143).contains(y)
                    || (22..<244).contains(x) && (133..<143).contains(y))
                let shade: UInt8
                if drawBrackets && line && (stem || corner || mark) {
                    shade = focus || panel ? 0 : 255
                } else if button {
                    shade = ink ? 254 : 52
                } else if titleBand {
                    shade = titleInk ? 0 : 240
                } else if dropShadow {
                    shade = 14
                } else {
                    shade = focus || panel ? 172 : title ? 92 : 14
                }
                let pixel = (y * width + x) * 4
                bytes[pixel] = shade
                bytes[pixel + 1] = shade
                bytes[pixel + 2] = shade
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return image
    }

    func readBrackets(focused: Int?, checked: [Bool], drawBrackets: Bool = true,
                      chrome: DialogChrome = .none) throws -> [LiveScreenObservation] {
        let image = try bracketFixture(focused: focused, checked: checked, drawBrackets: drawBrackets, chrome: chrome)
        return LiveScreenDetection.classify(lines: bracketLines(), contours: [], pixels: image, frame: toggleFrame)
            .filter { $0.role == .checkBox }.sorted { $0.bounds.midY < $1.bounds.midY }
    }

    test("live screen text checkboxes: highlight and checked state come from separate visual evidence") {
        let before = try readBrackets(focused: 1, checked: [true, false, true])
        let after = try readBrackets(focused: 1, checked: [true, true, true])
        expect(before.map(\.label), ["Show latency", "Keep history", "Play sound"])
        expect(before.map(\.state.isChecked), [true, false, true])
        expect(after.map(\.state.isChecked), [true, true, true])
        expect(before.map(\.state.isFocused), [false, true, false])
        expect(before.map(\.keyboardChoiceIndex), [0, 1, 2])
        check(before.allSatisfy { $0.keyboardChoiceUsesSpace && $0.hitRect == nil }, "Space operates the focused row")
        if before.count == 3, after.count == 3 {
            check(LiveScreenActionConfirmation.sameHighlightedChoice(before[1], before), "a fresh matching state validates input")
            check(!LiveScreenActionConfirmation.sameHighlightedChoice(before[1], after), "a changed state stops a stale toggle")
        }
    }

    test("live screen text checkboxes: bracket transcription alone cannot supply a role or keyboard focus") {
        let withoutFocus = try readBrackets(focused: nil, checked: [true, false, true])
        expect(withoutFocus.map(\.state.isChecked), [true, false, true])
        check(withoutFocus.allSatisfy { $0.keyboardChoiceIndex == nil && $0.keyboardChoiceUsesSpace },
              "a checkbox is readable when it lacks visual focus evidence")
        let withoutBrackets = try readBrackets(focused: 1, checked: [true, false, true], drawBrackets: false)
        check(withoutBrackets.isEmpty, "the bitmap must show a bracketed mark")
    }

    test("live screen text checkboxes: only a corroborated dialog exposes pointer targets on the brackets") {
        let states = [true, false, true]
        for chrome in [DialogChrome.none, .panel, .oneButton] {
            let rows = try readBrackets(focused: nil, checked: states, chrome: chrome)
            expect(rows.map(\.state.isChecked), states.map(Optional.some))
            check(rows.allSatisfy { $0.hitRect == nil }, "plain checklists and unverified panels do not receive clicks")
        }
        let modal = try readBrackets(focused: nil, checked: states, chrome: .twoButtons)
        expect(modal.map(\.state.isChecked), states.map(Optional.some))
        expect(modal.compactMap(\.hitRect).count, 3)
        for (index, row) in modal.enumerated() {
            check(row.hitRect?.contains(CGPoint(x: 46, y: 40 + index * 22)) == true,
                  "the click target is centered on the visible mark")
            check((row.hitRect?.maxX ?? 200) < 62, "the target excludes the label and adjacent rows")
            check(row.keyboardChoiceIndex == nil, "the modal chrome supplies no keyboard highlight")
        }
    }

    test("live screen dialog scope: a proven overlay contains its controls and keeps the background separate") {
        let states = [true, false, true]
        let title = LiveScreenDetection.TextLine("Device opt ions", CGRect(x: 85, y: 10, width: 76, height: 8), initialWords: [
            CGRect(x: 85, y: 10, width: 26, height: 8), CGRect(x: 120, y: 10, width: 13, height: 8),
            CGRect(x: 135, y: 10, width: 26, height: 8),
        ])
        let outside = LiveScreenDetection.TextLine("Sidebar", CGRect(x: 232, y: 41, width: 16, height: 10))
        let apply = LiveScreenDetection.TextLine("Apply", CGRect(x: 59, y: 109, width: 21, height: 8))
        let cancel = LiveScreenDetection.TextLine("Cancel", CGRect(x: 142, y: 109, width: 35, height: 8))
        let labels = bracketLines() + [title, outside, apply, cancel]
        @MainActor
        func recognize(chrome: DialogChrome, titleBand: Bool, shadow: Bool) throws -> [LiveScreenObservation] {
            let image = try bracketFixture(focused: nil, checked: states, chrome: chrome, title: titleBand, shadow: shadow)
            return LiveScreenDetection.classify(lines: labels, contours: [], pixels: image, frame: toggleFrame)
        }

        let modal = try recognize(chrome: .twoButtons, titleBand: true, shadow: true)
        for open in [(DialogChrome.twoButtons, false, true), (.twoButtons, true, false), (.oneButton, true, true)] {
            let panel = try recognize(chrome: open.0, titleBand: open.1, shadow: open.2)
            check(!panel.contains { $0.role == .dialog }, "each independent part of the overlay evidence is required")
        }
        var candidates = modal.map { LiveScreenTree.Candidate(observation: $0, surface: 1) }
        LiveScreenPaneLayout.group(&candidates, by: nil, surface: 1)
        var nextID: UInt64 = 0
        let tree = LiveScreenTree.update([], with: LiveScreenPaneLayout.ordered(candidates), nextID: &nextID)
        guard let root = LiveScreenPaneLayout.activeDialog(in: tree),
              let dialog = tree.first(where: { $0.id == root }) else { return check(false, "an enclosed overlay participates in navigation") }
        expect(dialog.label, "Device options")
        expect(tree.filter { $0.label == "Device options" }.count, 1, "the header is the dialog name")
        let descendants = LiveScreenNavigation.descendants(in: tree, of: root)
        expect(descendants.filter { $0.role == .checkBox }.map(\.label), ["Show latency", "Keep history", "Play sound"])
        let buttons = descendants.filter { $0.role == .button }
        expect(buttons.map(\.label), ["Apply", "Cancel"])
        check(buttons.allSatisfy { $0.canActivate && $0.parentID == root }, "the footer is available inside the dialog")
        expect(descendants.filter { $0.label == "Apply" || $0.label == "Cancel" }.count, 2, "speak each button once")
        check(!descendants.contains { $0.label == "Sidebar" }, "outside text stays outside the dialog")
        check(tree.contains { $0.label == "Sidebar" && $0.parentID == nil }, "keep the background for when it becomes active")
    }

    test("live screen text checkboxes: dense bitmap capture preserves the same pointer targets in fewer points") {
        let states = [true, false, true]
        let image = try bracketFixture(focused: nil, checked: states, chrome: .twoButtons)
        let origin = CGPoint(x: -60, y: 31)
        func screenRect(_ rect: CGRect) -> CGRect {
            CGRect(x: origin.x + rect.minX / 3, y: origin.y + rect.minY / 3,
                   width: rect.width / 3, height: rect.height / 3)
        }
        let lines = bracketLines(transform: screenRect)
        let rows = LiveScreenDetection.classify(lines: lines, contours: [], pixels: image, frame: screenRect(toggleFrame))
            .filter { $0.role == .checkBox }.sorted { $0.bounds.midY < $1.bounds.midY }
        expect(rows.map(\.state.isChecked), states.map(Optional.some))
        expect(rows.map(\.label), ["Show latency", "Keep history", "Play sound"])
        expect(rows.compactMap(\.hitRect).count, 3)
        for (index, row) in rows.enumerated() {
            let point = CGPoint(x: origin.x + 46.0 / 3, y: origin.y + CGFloat(40 + index * 22) / 3)
            check(row.hitRect?.contains(point) == true, "keep the hit target in screen points")
            check(row.keyboardChoiceIndex == nil, "resolution cannot provide missing keyboard focus")
        }
    }
}
