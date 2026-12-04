// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import TurnOverCore

func liveScreenIconHintTests() {
    func icon(size: Int, dark: Bool, drawing: (CGContext) -> Void) -> CGImage? {
        guard let bitmap = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.scaleBy(x: CGFloat(size), y: CGFloat(size))
        bitmap.setFillColor(gray: dark ? 0.14 : 0.89, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        bitmap.setFillColor(gray: dark ? 0.93 : 0.22, alpha: 1)
        bitmap.setStrokeColor(gray: dark ? 0.93 : 0.22, alpha: 1)
        drawing(bitmap)
        return bitmap.makeImage()
    }

    test("live screen icon geometry: bars and a chevron preserve direction at both scales") {
        for (size, dark) in [(24, true), (48, false)] {
            let bars = icon(size: size, dark: dark) { context in
                for x in [0.29, 0.59] {
                    context.fill(CGRect(x: x, y: 0.23, width: 0.13, height: 0.54))
                }
            }
            expect(bars.flatMap(LiveScreenIconGeometry.shape), .verticalBars)
            let pointer = icon(size: size, dark: dark) { context in
                context.setLineWidth(0.095)
                context.setLineJoin(.round)
                context.move(to: CGPoint(x: 0.23, y: 0.33))
                context.addLine(to: CGPoint(x: 0.50, y: 0.67))
                context.addLine(to: CGPoint(x: 0.77, y: 0.33))
                context.strokePath()
            }
            expect(pointer.flatMap(LiveScreenIconGeometry.shape), .upChevron)
        }
    }

    test("live screen icon geometry: a heavy arrow does not become a plus or chevron") {
        let arrow = icon(size: 54, dark: false) { context in
            context.setLineWidth(0.13)
            context.setLineJoin(.round)
            context.move(to: CGPoint(x: 0.23, y: 0.50))
            context.addLine(to: CGPoint(x: 0.77, y: 0.50))
            context.move(to: CGPoint(x: 0.50, y: 0.33))
            context.addLine(to: CGPoint(x: 0.77, y: 0.50))
            context.addLine(to: CGPoint(x: 0.50, y: 0.67))
            context.strokePath()
        }
        guard let arrow else { return check(false, "draw the arrow to compare") }
        expect(LiveScreenIconGeometry.shape(in: arrow), nil)
    }

    @MainActor func waitFor(_ ready: () -> Bool) {
        let end = Date().addingTimeInterval(2)
        while !ready(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    test("live screen icon hints: rapid cursor moves keep only the latest pending item") {
        let hints = LiveScreenIconHints()
        var finish: CheckedContinuation<Void, Never>?
        var requests: [UInt64] = []
        var oldWasCancelled = false
        hints.schedule(id: 1) {
            requests.append(1)
            await withCheckedContinuation { finish = $0 }
            oldWasCancelled = Task.isCancelled
        }
        waitFor { finish != nil }
        guard let finish else { return check(false, "first icon request started") }
        hints.schedule(id: 1) { requests.append(11) }
        hints.schedule(id: 2) { requests.append(2) }
        hints.schedule(id: 3) { requests.append(3) }
        expect(requests, [1], "a generation can finish before the next one starts")
        finish.resume()
        waitFor { requests.contains(3) }
        expect(requests, [1, 3], "duplicate and passed icons are not submitted to the model")
        check(oldWasCancelled, "the departed item cannot deliver a hint")
    }

    test("live screen icon hints: leaving the reading context cancels a waiting request") {
        let hints = LiveScreenIconHints()
        var finish: CheckedContinuation<Void, Never>?
        var requests: [UInt64] = []
        hints.schedule(id: 1) {
            requests.append(1)
            await withCheckedContinuation { finish = $0 }
        }
        waitFor { finish != nil }
        guard let finish else { return check(false, "first icon request started") }
        hints.schedule(id: 2) { requests.append(2) }
        hints.cancel()
        hints.schedule(id: 1) { requests.append(3) }
        finish.resume()
        waitFor { requests.contains(3) }
        expect(requests, [1, 3], "the cancelled request is dropped and a return to the same ID can request fresh pixels")
    }
}
