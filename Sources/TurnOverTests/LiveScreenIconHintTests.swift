// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TurnOverCore

func liveScreenIconHintTests() {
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
