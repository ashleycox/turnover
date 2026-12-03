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

    test("live screen text choices: a bright desktop selection highlight alone gives no keyboard menu") {
        let result = LiveScreenDetection.classify(lines: lines, contours: [],
                                                   pixels: try fixture(selected: 2, brightBackground: true), frame: frame)
        check(!result.contains { $0.keyboardChoiceIndex != nil }, "an app list selection is not a terminal affordance")
    }
}
