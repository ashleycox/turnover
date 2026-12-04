// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

func liveScreenDockTabTests() {
    let frame = CGRect(x: -15, y: 22, width: 480, height: 240)
    let pane = CGRect(x: 15, y: 92, width: 360, height: 145)
    let first = CGRect(x: 15, y: 62, width: 109, height: 30)
    let second = CGRect(x: 125, y: 62, width: 109, height: 30)
    let labels = [
        LiveScreenDetection.TextLine("Summary", CGRect(x: 30, y: 70, width: 66, height: 14)),
        LiveScreenDetection.TextLine("Details", CGRect(x: 140, y: 70, width: 52, height: 14)),
    ]

    func image(selected: CGRect, scale: CGFloat, attached: Bool) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int(frame.width * scale), height: Int(frame.height * scale),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.translateBy(x: -frame.minX * scale, y: frame.maxY * scale)
        context.scaleBy(x: scale, y: -scale)
        context.setFillColor(gray: 0.96, alpha: 1)
        context.fill(frame)
        context.setFillColor(gray: 0.80, alpha: 1)
        context.fill(pane)
        context.fill(CGRect(x: selected.minX, y: selected.minY, width: selected.width,
                            height: attached ? selected.height : selected.height - 3))
        return context.makeImage()
    }

    test("live screen dock tabs: pane backing verifies either selected tab without an input target") {
        for scale: CGFloat in [1, 2] {
            for (selected, name) in [(first, "Summary"), (second, "Details")] {
                guard let capture = image(selected: selected, scale: scale, attached: true) else {
                    return check(false, "render connected tab backing")
                }
                let strips = LiveScreenDockTabs.geometry(in: capture, frame: frame)
                expect(strips.map(\.selectedBounds), [selected])
                let items = LiveScreenDockTabs.read(in: capture, frame: frame, lines: labels)
                expect(items.count, 2)
                expect(items.first(where: { $0.state.isSelected == true })?.label, name)
                expect(items.first(where: { $0.state.isSelected == false })?.label, name == "Summary" ? "Details" : "Summary")
                check(items.allSatisfy { $0.role == .tab && $0.hitRect == nil && !$0.allowsVisualVerification },
                      "visual tab evidence stays read-only")
            }
        }
    }

    test("live screen dock tabs: detached chrome and a single caption do not form a tab group") {
        guard let detached = image(selected: second, scale: 2, attached: false),
              let attached = image(selected: second, scale: 2, attached: true) else {
            return check(false, "render detached tab backing")
        }
        check(LiveScreenDockTabs.geometry(in: detached, frame: frame).isEmpty, "toolbar stays separate from panel")
        check(LiveScreenDockTabs.read(in: attached, frame: frame, lines: [labels[1]]).isEmpty, "no peer caption")
    }
}
