// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

func liveScreenMenuBandTests() {
    let frame = CGRect(x: -32, y: 8, width: 540, height: 250)
    let names = ["Project", "Build", "Inspect", "Window"]
    func captionBounds(_ index: Int) -> CGRect { CGRect(x: CGFloat(index) * 64, y: 48, width: 34, height: 10) }
    let captions = names.enumerated().map { index, name in
        LiveScreenDetection.TextLine(name, captionBounds(index))
    }
    let titles = [LiveScreenDetection.TextLine("Project Window", CGRect(x: 87, y: 16, width: 95, height: 13))]
    let marks = (0..<5).map { index in
        let bounds = CGRect(x: CGFloat(index) * 29 + 12, y: 63, width: 16, height: 16)
        return LiveScreenObservation(role: .image, label: "", bounds: bounds, visualCandidateRole: .button)
    }

    func image(at scale: CGFloat, hasEdge: Bool, labels: [LiveScreenDetection.TextLine] = [],
               edgeY: CGFloat = 41, clearTop: Bool = false, titleFill: Bool = false,
               separatorY: CGFloat? = nil, cellDivider: Bool = false) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int(frame.width * scale), height: Int(frame.height * scale),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: clearTop ? CGColorSpaceCreateDeviceRGB() : CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: clearTop ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.none.rawValue) else { return nil }
        context.translateBy(x: -frame.minX * scale, y: frame.maxY * scale)
        context.scaleBy(x: scale, y: -scale)
        context.setFillColor(gray: 0.92, alpha: 1)
        context.fill(frame)
        if clearTop {
            context.clear(CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: edgeY - frame.minY))
        }
        if titleFill {
            context.setFillColor(gray: 0.73, alpha: 1)
            context.fill(CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: edgeY - frame.minY))
        }
        if hasEdge {
            context.setFillColor(gray: 0.56, alpha: 1)
            context.fill(CGRect(x: frame.minX, y: edgeY, width: frame.width, height: 1))
        }
        if let separatorY {
            context.setFillColor(gray: 0.56, alpha: 1)
            context.fill(CGRect(x: frame.minX, y: separatorY, width: frame.width, height: 1))
        }
        if cellDivider {
            context.setFillColor(gray: 0.60, alpha: 1)
            context.fill(CGRect(x: 45, y: edgeY, width: 2, height: 20))
        }
        context.setFillColor(gray: 0.11, alpha: 1)
        for (index, _) in labels.enumerated() {
            for column in 0..<6 {
                context.fill(CGRect(x: CGFloat(index * 64 + column * 5), y: 49, width: 2, height: 7))
            }
        }
        for mark in marks { context.fillEllipse(in: mark.bounds) }
        return context.makeImage()
    }

    test("live screen menu band: chrome and an independent icon row locate each caption for activation") {
        for scale: CGFloat in [1, 2] {
            guard let capture = image(at: scale, hasEdge: true, labels: captions) else {
                return check(false, "render the menu strip")
            }
            let items = LiveScreenMenuBand.read(in: marks, lines: captions, image: capture, frame: frame)
            expect(items.first?.role, .menuBar)
            expect(items.dropFirst().map(\.label), names)
            check(items.dropFirst().allSatisfy { $0.role == .menuButton && $0.parentKey == items.first?.key },
                  "the observed captions form one menu bar")
            expect(items.first?.hitRect, nil)
            expect(items.dropFirst().compactMap(\.hitRect), names.indices.map(captionBounds))
            check(items.allSatisfy { !$0.allowsVisualVerification }, "caption targets never fall back to guessing icon actions")
        }
    }


    test("live screen menu band: independent dock tabs corroborate a taller flat header") {
        func tab(_ name: String, x: CGFloat, selected: Bool) -> LiveScreenObservation {
            .init(role: .tab, label: name, bounds: CGRect(x: x, y: 78, width: 62, height: 22),
                  state: .init(isSelected: selected))
        }
        let nearby = [tab("Layers", x: 10, selected: true), tab("History", x: 92, selected: false)]
        let otherDock = tab("Properties", x: 346, selected: true)
        guard let header = image(at: 2, hasEdge: true, labels: captions, edgeY: 31.5),
              let clearHeader = image(at: 2, hasEdge: false, labels: captions, edgeY: 32, clearTop: true),
              let flat = image(at: 2, hasEdge: false, labels: captions) else { return check(false, "render the headers") }
        let items = LiveScreenMenuBand.read(in: nearby + [otherDock], lines: captions, image: header, frame: frame)
        expect(items.dropFirst().map(\.label), names)
        let onClear = LiveScreenMenuBand.read(in: nearby + [otherDock], lines: captions, image: clearHeader, frame: frame)
        expect(onClear.dropFirst().map(\.label), names)
        check(LiveScreenMenuBand.read(in: nearby, lines: captions, image: header, frame: frame).isEmpty,
              "a single dock cannot establish a menu bar")
        check(LiveScreenMenuBand.read(in: nearby + [otherDock], lines: captions, image: flat, frame: frame).isEmpty,
              "the second dock cannot replace the backing edge")
    }

    test("live screen menu band: a title, a plain text toolbar and an uncorroborated row stay text") {
        guard let withEdge = image(at: 2, hasEdge: true, labels: captions),
              let withoutEdge = image(at: 2, hasEdge: false, labels: captions),
              let empty = image(at: 2, hasEdge: true) else { return check(false, "render separate chrome examples") }
        check(LiveScreenMenuBand.read(in: marks, lines: titles, image: withEdge, frame: frame).isEmpty,
              "a window title is not a menu bar")
        check(LiveScreenMenuBand.read(in: marks, lines: captions, image: withoutEdge, frame: frame).isEmpty,
              "row alignment and nearby marks cannot replace a backing edge")
        let buttons = names.enumerated().map { index, name in
            LiveScreenObservation(role: .button, label: name, bounds: captionBounds(index).insetBy(dx: -4, dy: -4))
        }
        check(LiveScreenMenuBand.read(in: marks + buttons, lines: captions, image: withEdge, frame: frame).isEmpty,
              "existing text toolbar buttons are not menu captions")
        check(LiveScreenMenuBand.read(in: [], lines: captions, image: withEdge, frame: frame).isEmpty,
              "the menu must have an independently observed icon row below it")
        check(LiveScreenMenuBand.read(in: marks, lines: captions, image: empty, frame: frame).isEmpty,
              "each caption requires its own visible ink")
    }

    test("live screen menu band: a title and a content separator can corroborate a flat menu strip") {
        let entries = captions + [LiveScreenDetection.TextLine("Help", captionBounds(4))]
        let chrome = [440.0, 468.0].map { x -> LiveScreenObservation in
            let glyph = CGRect(x: x, y: 18, width: 9, height: 9)
            return .init(role: .image, label: "", bounds: glyph, visualCandidateRole: .button, glyphBounds: glyph)
        }
        for scale: CGFloat in [1, 2] {
            guard let strip = image(at: scale, hasEdge: false, labels: entries, titleFill: true, separatorY: 65),
                  let noSeparator = image(at: scale, hasEdge: false, labels: entries, titleFill: true),
                  let tabbed = image(at: scale, hasEdge: false, labels: entries, titleFill: true, separatorY: 65,
                                     cellDivider: true) else { return check(false, "render the title and menu examples") }
            let item = LiveScreenMenuBand.read(in: chrome, lines: titles + entries, image: strip, frame: frame)
            expect(item.first?.role, .menuBar)
            expect(item.dropFirst().map(\.label), names + ["Help"])
            expect(item.dropFirst().compactMap(\.hitRect), (0...4).map(captionBounds))
            check(LiveScreenMenuBand.read(in: [], lines: titles + entries, image: strip, frame: frame).isEmpty,
                  "title text alone cannot corroborate the row")
            check(LiveScreenMenuBand.read(in: chrome, lines: titles + entries, image: noSeparator, frame: frame).isEmpty,
                  "the document boundary is required")
            check(LiveScreenMenuBand.read(in: chrome, lines: titles + entries, image: tabbed, frame: frame).isEmpty,
                  "a visible divider separates tab cells")
        }
    }
}
