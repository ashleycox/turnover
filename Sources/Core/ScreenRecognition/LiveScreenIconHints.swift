// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Owns the bounded, session-local descriptions. Requests deliver through main, after the
/// capture owner has confirmed the same focus, the same window and the same visible pixels.
package final class LiveScreenIconHints {
    private struct Work {
        let id: UInt64
        let run: @MainActor () async -> Void
    }

    private struct Entry {
        let id: UInt64
        let window: LiveScreenWindow
        let bounds: CGRect
        let appearance: LiveScreenFrame.Appearance
        let description: String?
        let retryAfter: ContinuousClock.Instant
    }

    private var waiting: Work?
    private var running: (id: UInt64, task: Task<Void, Never>)?
    private var entries: [Entry] = []

    package init() {}

    /// Cancel a previous cursor's request and keep at most one successor. A cancelled
    /// request can still be leaving Foundation Models when the user moves again.
    package func schedule(id: UInt64, run: @escaping @MainActor () async -> Void) {
        if waiting?.id == id || (running?.id == id && running?.task.isCancelled == false) { return }
        waiting = Work(id: id, run: run)
        running?.task.cancel()
        startNext()
    }

    package func cancel() {
        waiting = nil
        running?.task.cancel()
    }

    func reset() {
        cancel()
        entries.removeAll()
    }

    private func startNext() {
        guard running == nil, let work = waiting else { return }
        waiting = nil
        let task = Task(priority: .utility) { [weak self] in
            if !Task.isCancelled { await work.run() }
            guard let self else { return }
            self.running = nil
            self.startNext()
        }
        running = (work.id, task)
    }

    func description(for item: LiveScreenNode, in frame: LiveScreenFrame) -> String? {
        previous(item, in: frame)?.description
    }

    func wasRead(_ item: LiveScreenNode, in frame: LiveScreenFrame) -> Bool {
        guard let entry = previous(item, in: frame) else { return false }
        return entry.description != nil || .now < entry.retryAfter
    }

    func remember(_ description: String?, for item: LiveScreenNode, in frame: LiveScreenFrame) {
        guard let bounds = item.observation.glyphBounds,
              let appearance = frame.appearance(in: bounds) else { return }
        entries.removeAll { $0.id == item.id }
        entries.append(Entry(id: item.id, window: frame.window, bounds: bounds, appearance: appearance,
                             description: description, retryAfter: .now + .seconds(15)))
        if entries.count > 40 { entries.removeFirst() }
    }

    private func previous(_ item: LiveScreenNode, in frame: LiveScreenFrame) -> Entry? {
        guard let entry = entries.last(where: { $0.id == item.id && $0.window == frame.window }),
              let glyph = item.observation.glyphBounds, LiveScreenGeometry.near(glyph, entry.bounds, within: 2),
              let appearance = frame.appearance(in: entry.bounds), appearance.resembles(entry.appearance) else { return nil }
        return entry
    }
}
