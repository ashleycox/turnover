// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit

/// Main owns the window, the published tree and the user action. Capture and recognition feed it value snapshots.
package final class LiveScreenSession {
    package static let shared = LiveScreenSession(readerOwns: { _ in Core.active })
    private let readerOwns: (NSRunningApplication) -> Bool
    private let reportRefusal: (String) -> Void
    package private(set) lazy var navigation = LiveScreenNavigation(session: self)

    package init(readerOwns: @escaping (NSRunningApplication) -> Bool,
                 reportRefusal: @escaping (String) -> Void = { Log.io("live screen action: \($0)") }) {
        self.readerOwns = readerOwns
        self.reportRefusal = reportRefusal
    }
    private let active = Locked(false)
    package nonisolated var isActive: Bool { active.value }
    package private(set) var nodes: [LiveScreenNode] = []
    package private(set) var popupOpenerID: UInt64?
    package var isWaitingForEditing: Bool { actionIntent?.kind == .edit }
    var hasPendingHandBack: Bool { isActive && onEnd != nil }
    package var isCurrentWindow: Bool {
        guard let primary, isActive, !privateScreen, let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier == primary.pid, readerOwns(app) else { return false }
        return InputManager.directPid != primary.pid && !InputManager.isAsleep(primary.pid)
    }
    private var editingID: UInt64?
    private var primary: LiveScreenWindow?
    private var overlay: LiveScreenWindow?
    private var automatic = false
    private var suppressed: CGWindowID?
    private var pauseUntilWake = false
    private var generation = 0
    private var nextID: UInt64 = 0
    private var streams: [CGWindowID: Task<Void, Never>] = [:]
    private var pendingFrames: [CGWindowID: LiveScreenFrame] = [:]
    private var publishedFrames: [CGWindowID: LiveScreenFrame] = [:]
    private var recognized: [CGWindowID: [LiveScreenTree.Candidate]] = [:]
    private var previousVisual: [CGWindowID: [LiveScreenObservation]] = [:]
    private var analysis: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?
    private var followup: Task<Void, Never>?
    private var captionTask: Task<Void, Never>?
    private var captionAttempts: Set<UInt64> = []
    private var captions: [UInt64: String] = [:]
    private var observations: [NSObjectProtocol] = []
    private var heartbeat: Timer?
    private var onEnd: (() -> Void)?
    private var lastNative: [LiveScreenNative.Element] = []
    private var nativeReadAt: ContinuousClock.Instant?
    private var refreshAX = true
    private var popupShown = false
    private var confirmedMultiSelect: Set<UInt64> = []
    private var windowsBeforePopup: Set<CGWindowID> = []

    private struct Intent {
        let kind: LiveScreenAction
        let node: LiveScreenNode
        let selectionBefore: Set<UInt64>
        var sentAt: ContinuousClock.Instant?
    }

    private var actionIntent: Intent?
    private var queuedAction: (kind: LiveScreenAction, node: LiveScreenNode, expires: ContinuousClock.Instant)?

    package func readerActivated() {
        guard observations.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        observations.append(workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                  object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.suppressed = nil
                self?.checkWindow()
            }
        })
        for event in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                      NSWorkspace.sessionDidResignActiveNotification] {
            observations.append(workspace.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.pauseUntilWake = true
                    self?.end(announce: false, suppressAutomatic: false)
                }
            })
        }
        for event in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observations.append(workspace.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pauseUntilWake = false }
            })
        }
        heartbeat = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkWindow() }
        }
        checkWindow()
    }

    package func readerDeactivated() {
        let workspace = NSWorkspace.shared.notificationCenter
        for token in observations { workspace.removeObserver(token) }
        observations.removeAll()
        heartbeat?.invalidate()
        heartbeat = nil
        end(announce: false, suppressAutomatic: false)
    }

    package func toggle() { toggle(onEnd: nil) }

    func toggle(onEnd callback: (() -> Void)?) {
        if isActive {
            if automatic, let callback {
                automatic = false
                onEnd = callback
                return
            }
            end()
            if let callback { callback() }
            return
        }
        guard !privateScreen, let app = NSWorkspace.shared.frontmostApplication, readerOwns(app),
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let window = LiveScreenWindow.primary(in: LiveScreenWindow.onScreen(), pid: app.processIdentifier) else {
            Speech.speakMessage(String(localized: "No window available for live screen recognition.", comment: "Spoken message"))
            callback?()
            return
        }
        guard ScreenCapturePermission.ensure() else { callback?(); return }
        begin(window, automatic: false, onEnd: callback)
    }

    package func end(announce: Bool = true, suppressAutomatic: Bool = true) {
        guard let old = primary else { return }
        if suppressAutomatic { suppressed = old.id }
        generation += 1
        active.value = false
        primary = nil
        overlay = nil
        for entry in streams.values { entry.cancel() }
        streams.removeAll()
        pendingFrames.removeAll()
        publishedFrames.removeAll()
        recognized.removeAll()
        previousVisual.removeAll()
        analysis?.cancel()
        analysis = nil
        actionTask?.cancel()
        actionTask = nil
        followup?.cancel()
        followup = nil
        captionTask?.cancel()
        captionAttempts = []
        captions = [:]
        actionIntent = nil
        queuedAction = nil
        lastNative = []
        nativeReadAt = nil
        refreshAX = true
        nodes = []
        confirmedMultiSelect = []
        editingID = nil
        clearPopup()
        navigation.didEndSession()
        if announce { Speech.speakMessage(String(localized: "Live screen recognition off", comment: "Spoken message")) }
        let callback = onEnd
        onEnd = nil
        callback?()
    }

    private func begin(_ window: LiveScreenWindow, automatic: Bool, onEnd callback: (() -> Void)?) {
        generation += 1
        self.automatic = automatic
        onEnd = callback
        primary = window
        active.value = true
        startStream(for: window)
    }

    private var privateScreen: Bool {
        pauseUntilWake || IsSecureEventInputEnabled() || API.focusObject?.role == .passwordEdit ||
            (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
    }

    /// A focused window can change without the foreground PID changing. Recheck separately from frame delivery.
    func checkWindow() {
        guard primary != nil || !config.recognition.liveBundles.isEmpty else { return }
        guard !privateScreen, let app = NSWorkspace.shared.frontmostApplication, readerOwns(app) else {
            end(announce: false, suppressAutomatic: false)
            return
        }
        let pid = app.processIdentifier
        let optedIn = app.bundleIdentifier.map { config.recognition.liveBundles.contains($0) } ?? false
        if primary == nil && (!optedIn || ScreenRecognition.shared.isOpen || !CGPreflightScreenCaptureAccess()) { return }
        if pid == ProcessInfo.processInfo.processIdentifier || InputManager.directPid == pid || InputManager.isAsleep(pid) {
            end(announce: false, suppressAutomatic: false)
            return
        }
        let windows = LiveScreenWindow.onScreen()
        if let main = primary, main.pid == pid {
            updateOverlay(in: windows, primary: main)
            if popupOpenerID != nil, popupShown, overlay == nil, recognized[main.id]?.contains(where: { $0.observation.role == .menuItem }) != true {
                finishPopup()
            }
            if automatic && !optedIn { end(announce: false, suppressAutomatic: false) }
        }
        let ignores = primary?.pid == pid ? overlay?.id : nil
        guard let current = LiveScreenWindow.primary(in: windows, pid: pid, ignoring: ignores) else {
            end(announce: false, suppressAutomatic: false)
            return
        }
        if let old = primary, old.id != current.id {
            let resume = !automatic && old.pid == current.pid && onEnd == nil
            end(announce: false, suppressAutomatic: false)
            if resume { begin(current, automatic: false, onEnd: nil); return }
        }
        guard primary == nil, optedIn, suppressed != current.id, !ScreenRecognition.shared.isOpen,
              CGPreflightScreenCaptureAccess() else { return }
        begin(current, automatic: true, onEnd: nil)
    }

    private func startStream(for window: LiveScreenWindow) {
        let cycle = generation
        let capture = LiveScreenCapture(window: window)
        streams[window.id] = Task { [weak self] in
            do {
                let stream = try await capture.open()
                for await frame in capture.frames {
                    guard !Task.isCancelled, let self, cycle == self.generation else { break }
                    self.receive(frame)
                }
                capture.finish()
                try? await stream.stopCapture()
            } catch {
                capture.finish()
            }
            guard !Task.isCancelled, let self, cycle == self.generation, self.primary?.id == window.id else { return }
            Speech.speakMessage(String(localized: "Could not capture this window for live screen recognition.", comment: "Spoken message"))
            self.end(announce: false)
        }
    }

    private func receive(_ frame: LiveScreenFrame) {
        guard !privateScreen, NSWorkspace.shared.frontmostApplication?.processIdentifier == frame.window.pid,
              frame.window.id == primary?.id || frame.window.id == overlay?.id else { return }
        pendingFrames[frame.window.id] = frame
        analyseNext()
    }

    private func analyseNext() {
        guard analysis == nil, let main = primary else { return }
        let preferred = overlay?.id ?? main.id
        guard let frame = pendingFrames.removeValue(forKey: preferred) ?? pendingFrames.removeValue(forKey: main.id) else { return }
        let cycle = generation
        let isPrimary = frame.window.id == main.id
        let anchor = popupOpenerID.flatMap { id in nodes.first { $0.id == id }?.bounds }
        let previousFrame = publishedFrames[frame.window.id]
        let unchanged = previousFrame?.window == frame.window
        let includeAX = isPrimary &&
            (refreshAX || !unchanged || nativeReadAt.map { $0.duration(to: .now) > .milliseconds(500) } != false)
        let previousAX = lastNative
        if unchanged && frame.dirty.isEmpty && !includeAX {
            analyseNext()
            return
        }
        // Dirty rectangles describe one frame transition. A coalesced or separately captured frame needs a full scan.
        let consecutive = previousFrame?.sequence.map { frame.sequence == $0 + 1 } == true
        let patch = unchanged && consecutive && anchor == nil ? scanRegion(for: frame) : nil
        if includeAX { refreshAX = false; nativeReadAt = .now }
        analysis = Task { [weak self] in
            let result = await Self.analyse(frame, popupAnchor: anchor, patch: patch,
                                            native: includeAX ? nil : (isPrimary ? previousAX : []))
            guard let self, !Task.isCancelled, cycle == self.generation else { return }
            self.analysis = nil
            if !self.privateScreen, NSWorkspace.shared.frontmostApplication?.processIdentifier == frame.window.pid,
               frame.window.id == self.primary?.id || frame.window.id == self.overlay?.id,
               self.publishedFrames[frame.window.id].map({ $0.receivedAt <= frame.receivedAt }) != false {
                let displacement = self.publishedFrames[frame.window.id].map {
                    CGPoint(x: frame.window.bounds.minX - $0.window.bounds.minX,
                            y: frame.window.bounds.minY - $0.window.bounds.minY)
                } ?? .zero
                if isPrimary { self.lastNative = result.native; self.primary = frame.window }
                self.recognized[frame.window.id] = result.nodes
                self.previousVisual[frame.window.id] = result.visual
                self.publishedFrames[frame.window.id] = frame
                self.removeChangedCaptions(in: frame)
                self.publish(displacement: displacement)
                if let editing = self.editingID, isPrimary,
                   self.nodes.first(where: { $0.id == editing })?.state.isFocused != true {
                    self.finishEditing()
                }
                self.confirm(from: frame)
            }
            self.analyseNext()
        }
    }

    private nonisolated struct Patch: Sendable {
        let area: CGRect
        let focus: LiveScreenObservation
        let earlier: [LiveScreenObservation]
    }

    private func scanRegion(for frame: LiveScreenFrame) -> Patch? {
        let id = actionIntent?.node.id ?? navigation.currentID
        guard !frame.dirty.isEmpty, let earlier = previousVisual[frame.window.id],
              let focus = nodes.first(where: { $0.id == id && $0.surface == frame.window.id }),
              [.checkBox, .radioButton, .slider, .editableText, .searchField].contains(focus.role) else { return nil }
        let evidence = focus.observation.evidenceRect ?? focus.bounds
        let area = evidence.insetBy(dx: -50, dy: -45).intersection(frame.window.bounds)
        guard area.width * area.height < frame.window.bounds.width * frame.window.bounds.height * 0.35,
              frame.dirty.allSatisfy({ area.contains($0) }),
              !earlier.contains(where: { observation in
                  let bounds = observation.evidenceRect ?? observation.bounds
                  return bounds.intersects(area) && (!area.contains(bounds) || observation.key != nil || observation.parentKey != nil)
              }) else { return nil }
        return Patch(area: area, focus: focus.observation, earlier: earlier)
    }

    @concurrent nonisolated private static func analyse(_ frame: LiveScreenFrame, popupAnchor: CGRect?, patch: Patch?,
                                                        native cached: [LiveScreenNative.Element]?) async
        -> (nodes: [LiveScreenTree.Candidate], native: [LiveScreenNative.Element], visual: [LiveScreenObservation]) {
        async let recognition = detect(frame, popupAnchor: popupAnchor, patch: patch)
        let native = cached ?? LiveScreenNative.read(pid: frame.window.pid, in: frame.window.bounds)
        let visual = await recognition
        return (LiveScreenNative.merge(visual, with: native, surface: frame.window.id), native, visual)
    }

    nonisolated private static func detect(_ frame: LiveScreenFrame, popupAnchor: CGRect?, patch: Patch?) async -> [LiveScreenObservation] {
        if let patch, let image = frame.crop(patch.area) {
            let local = await LiveScreenDetection.detect(image, frame: patch.area)
            if local.contains(where: { $0.role == patch.focus.role && $0.bounds.intersects(patch.focus.bounds) }) {
                let outside = patch.earlier.filter { !patch.area.intersects($0.evidenceRect ?? $0.bounds) }
                return outside + local
            }
        }
        return await LiveScreenDetection.detect(frame.image, frame: frame.window.bounds, popupAnchor: popupAnchor)
    }

    private func publish(displacement: CGPoint = .zero) {
        guard let main = primary else { return }
        let old = nodes
        var candidates = recognized[main.id] ?? []
        if let opener = old.first(where: { $0.id == popupOpenerID }),
           let index = candidates.firstIndex(where: { $0.observation.role == opener.role && $0.observation.bounds.intersects(opener.bounds) }) {
            let fallbackKey = "live-popup-opener"
            let openerKey = candidates[index].observation.key ?? fallbackKey
            candidates[index].observation.key = openerKey
            let overlayNodes = overlay.flatMap { recognized[$0.id] } ?? []
            candidates += overlayNodes
            let menuIndices = candidates.indices.filter { candidates[$0].observation.role == .popupMenu || candidates[$0].observation.role == .menu }
            for menu in menuIndices { candidates[menu].observation.parentKey = openerKey }
            let options = candidates.filter { [.menuItem, .checkMenuItem, .radioMenuItem].contains($0.observation.role) }
            if !options.isEmpty {
                popupShown = true
                candidates[index].observation.state.isExpanded = true
            }
        }
        candidates.sort { a, b in
            let ar = a.observation.bounds, br = b.observation.bounds
            let rowA = Int(ar.midY / 16), rowB = Int(br.midY / 16)
            if rowA != rowB { return rowA < rowB }
            if ar.minX != br.minX { return ar.minX < br.minX }
            return ar.minY < br.minY
        }
        nodes = LiveScreenTree.update(old, with: candidates, displacement: displacement, nextID: &nextID).map { node in
            guard node.label.isEmpty, let label = captions[node.id] else { return node }
            var named = node.observation
            named.label = label
            return LiveScreenNode(id: node.id, parentID: node.parentID, observation: named, native: node.native, surface: node.surface)
        }
        confirmedMultiSelect.formIntersection(nodes.map(\.id))
        if old.isEmpty, !nodes.isEmpty {
            Speech.speakMessage(String(localized: "Live screen recognition on", comment: "Spoken message"))
        }
        navigation.didPublish(previous: old)
        if let current = navigation.currentID { refineIcon(id: current) }
    }

    package func refineIcon(id: UInt64) {
        guard #available(macOS 27.0, *), captionTask == nil, captionAttempts.count < 10, !captionAttempts.contains(id),
              let node = nodes.first(where: { $0.id == id }), node.label.isEmpty, [.image, .button].contains(node.role),
              let frame = publishedFrames[node.surface], let crop = frame.crop(node.bounds) else { return }
        captionAttempts.insert(id)
        let cycle = generation
        captionTask = Task { [weak self] in
            let label = await LiveScreenIconLabels.label(for: crop)
            guard let self else { return }
            defer { self.captionTask = nil }
            guard self.generation == cycle, !Task.isCancelled, self.isCurrentWindow, let label,
                  let current = self.nodes.first(where: { $0.id == id }), current.label.isEmpty,
                  let live = self.publishedFrames[current.surface],
                  await Self.sameRegion(frame, live, region: node.bounds),
                  self.generation == cycle, self.publishedFrames[current.surface]?.receivedAt == live.receivedAt else { return }
            self.captions[id] = label
            self.publish()
        }
    }

    private func removeChangedCaptions(in frame: LiveScreenFrame) {
        for node in nodes where node.surface == frame.window.id && captions[node.id] != nil {
            if frame.dirty.contains(where: { $0.intersects(node.bounds) }) { captions[node.id] = nil }
        }
    }

    private func updateOverlay(in windows: [LiveScreenWindow], primary: LiveScreenWindow) {
        guard let opener = nodes.first(where: { $0.id == popupOpenerID }) else { return }
        let nearby = opener.bounds.insetBy(dx: -65, dy: -85)
        let current = windows.first {
            $0.pid == primary.pid && $0.id != primary.id &&
                ($0.id == overlay?.id || !windowsBeforePopup.contains($0.id)) &&
                $0.bounds.intersects(nearby) && $0.bounds.width >= 40 && $0.bounds.height >= 14 &&
                $0.bounds.width <= min(900, primary.bounds.width * 0.95) && $0.bounds.height <= 700
        }
        guard current?.id != overlay?.id else { return }
        if let old = overlay {
            streams.removeValue(forKey: old.id)?.cancel()
            recognized[old.id] = nil
            previousVisual[old.id] = nil
            pendingFrames[old.id] = nil
            publishedFrames[old.id] = nil
        }
        overlay = current
        if let current { startStream(for: current) }
        else if popupShown { finishPopup() }
    }

    private func finishPopup() {
        clearPopup()
        publish()
        confirmLatestAction()
    }

    private func clearPopup() {
        popupOpenerID = nil
        popupShown = false
        windowsBeforePopup = []
    }

    package func finishEditing() {
        if actionIntent?.kind == .edit {
            actionIntent = nil
            queuedAction = nil
            actionTask?.cancel()
            actionTask = nil
            followup?.cancel()
            followup = nil
        }
        guard editingID != nil else { return }
        editingID = nil
        navigation.didEndEditing()
    }

    package func perform(_ action: LiveScreenAction, on id: UInt64) {
        // The menu may have closed after the frame was published. Settle that action before
        // deciding whether the next user command has to wait.
        confirmLatestAction()
        guard let main = primary, isCurrentWindow,
              let node = nodes.first(where: { $0.id == id }), node.state.isEnabled != false else { return }
        if actionTask != nil || actionIntent != nil {
            if navigation.currentID == id {
                queuedAction = (action, node, .now + .seconds(2))
            }
            return
        }
        let windows = LiveScreenWindow.onScreen()
        guard ready(window: main, target: node.surface, windows: windows) else { actionUnavailable(); return }
        if action == .activate && [.popUpButton, .menuButton, .comboBox, .dropDownList].contains(node.role) {
            popupOpenerID = id
            popupShown = false
            windowsBeforePopup = Set(windows.map(\.id))
        }
        let cycle = generation
        let selection = action == .select(extend: true) ? selectedSiblings(of: node) : []
        actionIntent = Intent(kind: action, node: node, selectionBefore: selection)
        let oldFrame = publishedFrames[node.surface]
        actionTask = Task { [weak self] in
            guard let self else { return }
            let sentAt: ContinuousClock.Instant?
            if let native = node.native, native.supports(action) {
                sentAt = await Self.runNative(action, on: native)
            } else if action == .dismissPopup, self.popupShown {
                sentAt = self.postEscape()
            } else if let oldFrame {
                sentAt = await self.sendVisual(action, node: node, frame: oldFrame, primary: main, cycle: cycle)
            } else { sentAt = nil }
            guard !Task.isCancelled, self.generation == cycle else { return }
            self.actionTask = nil
            guard let sentAt else {
                self.actionIntent = nil
                if self.popupOpenerID == id && !self.popupShown { self.clearPopup(); self.publish() }
                self.actionUnavailable()
                self.completeAction()
                return
            }
            self.refreshAX = true
            if action == .activate && [.button, .link, .tab].contains(node.role) {
                // Sending the press does not require the button to redraw.
                self.completeAction()
                return
            }
            self.actionIntent?.sentAt = sentAt
            // A streamed frame may already show the result by the time the mouse button is released.
            self.confirmLatestAction()
            if self.actionIntent != nil { self.requestVerification(for: main, cycle: cycle) }
        }
    }

    @concurrent nonisolated private static func runNative(_ action: LiveScreenAction,
                                                        on element: LiveScreenNative.Element) async -> ContinuousClock.Instant? {
        guard !Task.isCancelled else { return nil }
        return LiveScreenNative.perform(action, element: element)
    }

    private func ready(window main: LiveScreenWindow, target: CGWindowID, windows: [LiveScreenWindow]) -> Bool {
        isCurrentWindow && NSWorkspace.shared.frontmostApplication?.processIdentifier == main.pid &&
            LiveScreenWindow.primary(in: windows, pid: main.pid, ignoring: overlay?.id)?.id == main.id &&
            (target == main.id || target == overlay?.id) &&
            windows.contains { $0.pid == main.pid && $0.id == target }
    }

    private func sendVisual(_ kind: LiveScreenAction, node: LiveScreenNode, frame: LiveScreenFrame,
                            primary main: LiveScreenWindow, cycle: Int) async -> ContinuousClock.Instant? {
        guard let hit = node.observation.hitRect else {
            reportRefusal("no verified hit region")
            return nil
        }
        let from: CGPoint
        let to: CGPoint
        var flags: CGEventFlags = []
        switch kind {
        case .adjust(let increase):
            guard let movement = node.observation.slider?.movement(increase: increase) else { Tones.edge(); return nil }
            (from, to) = movement
        case .activate, .edit, .select:
            guard kind != .edit || [.editableText, .searchField].contains(node.role) else { return nil }
            from = CGPoint(x: hit.midX, y: hit.midY)
            to = from
            if case .select(extend: true) = kind, node.role != .checkBox {
                let bundle = NSRunningApplication(processIdentifier: main.pid)?.bundleIdentifier?.lowercased() ?? ""
                // Windows and Linux guests typically use Control to extend a selection. Mac lists use Command.
                let guest = ["com.parallels.", "com.vmware.", "com.utmapp."].contains { bundle.hasPrefix($0) }
                flags = guest ? .maskControl : .maskCommand
            }
        case .dismissPopup: return nil
        }
        let first = LiveScreenWindow.onScreen()
        guard ready(window: main, target: node.surface, windows: first),
              LiveScreenWindow.receives(from, window: node.surface, in: first),
              LiveScreenWindow.receives(to, window: node.surface, in: first),
              let window = first.first(where: { $0.id == node.surface }) else {
            reportRefusal("the initial hit region is covered or its window changed")
            return nil
        }
        Mouse.move(to: from)
        try? await Task.sleep(for: .milliseconds(65))
        guard !Task.isCancelled, generation == cycle else { return nil }
        guard let fresh = try? await LiveScreenCapture.snapshot(of: window) else {
            reportRefusal("the target window could not be captured again")
            return nil
        }
        let region = (node.observation.evidenceRect ?? node.bounds).union(hit)
            .insetBy(dx: -2, dy: -2).intersection(window.bounds)
        guard await Self.sameRegion(frame, fresh, region: region) else {
            reportRefusal("the target pixels changed before input")
            return nil
        }
        let now = LiveScreenWindow.onScreen()
        guard !Task.isCancelled, generation == cycle,
              now.contains(where: { $0 == window }), ready(window: main, target: node.surface, windows: now),
              LiveScreenWindow.receives(from, window: node.surface, in: now),
              LiveScreenWindow.receives(to, window: node.surface, in: now),
              let down = Self.mouse(.leftMouseDown, at: from, flags: flags),
              let up = Self.mouse(.leftMouseUp, at: from, flags: flags) else {
            reportRefusal("the window or hit region changed before input")
            return nil
        }
        let dispatched = ContinuousClock.now
        down.post(tap: .cghidEventTap)
        var release = up
        // A cancellation or app change still has to release a button that was already pressed.
        defer { release.post(tap: .cghidEventTap) }
        try? await Task.sleep(for: .milliseconds(55))
        if from != to, !Task.isCancelled, generation == cycle {
            let latest = LiveScreenWindow.onScreen()
            guard ready(window: main, target: node.surface, windows: latest),
                  latest.contains(where: { $0 == window }),
                  LiveScreenWindow.receives(to, window: node.surface, in: latest),
                  let drag = Self.mouse(.leftMouseDragged, at: to, flags: flags),
                  let dragUp = Self.mouse(.leftMouseUp, at: to, flags: flags) else { return nil }
            drag.post(tap: .cghidEventTap)
            release = dragUp
            try? await Task.sleep(for: .milliseconds(30))
        }
        return !Task.isCancelled && generation == cycle ? dispatched : nil
    }

    @concurrent nonisolated private static func sameRegion(_ old: LiveScreenFrame, _ fresh: LiveScreenFrame, region: CGRect) async -> Bool {
        old.matches(fresh, in: region)
    }

    private static func mouse(_ type: CGEventType, at point: CGPoint, flags: CGEventFlags) -> CGEvent? {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { return nil }
        event.flags = flags
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        return event
    }

    private func postEscape() -> ContinuousClock.Instant? {
        guard let main = primary, ready(window: main, target: overlay?.id ?? main.id, windows: LiveScreenWindow.onScreen()),
              let escape = KeyboardGesture(identifier: "kb:escape"), KeyboardGesture.poster != nil else { return nil }
        let dispatched = ContinuousClock.now
        escape.send()
        return dispatched
    }

    private func requestVerification(for main: LiveScreenWindow, cycle: Int) {
        followup?.cancel()
        followup = Task { [weak self] in
            for delay in [130, 330, 700, 900] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, let self, self.generation == cycle, self.primary?.id == main.id,
                      self.actionIntent != nil else { return }
                self.checkWindow()
                guard let window = self.primary, self.generation == cycle else { return }
                if let frame = try? await LiveScreenCapture.snapshot(of: window), self.generation == cycle {
                    self.receive(frame)
                }
                self.expireIntent()
            }
            self?.expireIntent()
        }
    }

    private func completeAction() {
        actionIntent = nil
        followup?.cancel()
        followup = nil
        performQueuedAction()
    }

    private func performQueuedAction() {
        guard actionTask == nil, actionIntent == nil, let queued = queuedAction else { return }
        queuedAction = nil
        guard .now <= queued.expires, navigation.isReading, navigation.currentID == queued.node.id,
              let current = nodes.first(where: { $0.id == queued.node.id }),
              current.role == queued.node.role, current.surface == queued.node.surface,
              current.label == queued.node.label else { return }
        perform(queued.kind, on: current.id)
    }

    private func confirmLatestAction() {
        guard actionTask == nil, let intent = actionIntent else { return }
        if let frame = publishedFrames[intent.node.surface] ?? primary.flatMap({ publishedFrames[$0.id] }) {
            confirm(from: frame)
        }
    }

    private func confirm(from frame: LiveScreenFrame) {
        guard let intent = actionIntent, let sentAt = intent.sentAt, frame.receivedAt >= sentAt else { return }
        let current = nodes.first { $0.id == intent.node.id }
        switch intent.kind {
        case .edit:
            guard current?.state.isFocused == true else { expireIntent(); return }
            editingID = intent.node.id
            queuedAction = nil
            completeAction()
            navigation.didBeginEditing(id: intent.node.id)
        case .dismissPopup:
            guard popupOpenerID == nil || !popupShown else { expireIntent(); return }
            completeAction()
        case .select(extend: true):
            let remaining = intent.selectionBefore.subtracting([intent.node.id])
            let selected = current.map { selectedSiblings(of: $0) } ?? []
            if let current, LiveScreenActionConfirmation.extensionObserved(before: intent.node.state, after: current.state),
               remaining.isSubset(of: selected) {
                if let parent = current.parentID, selected.count >= 2 { confirmedMultiSelect.insert(parent) }
                completeAction()
            } else if let current, current.state.isSelected == true,
                      remaining.contains(where: { id in nodes.contains { $0.id == id && $0.state.isSelected == false } }) {
                Speech.speakMessage(String(localized: "The list replaced its selection.", comment: "Spoken message after trying to add an item to a selection"))
                completeAction()
            } else { expireIntent() }
        case .adjust, .select, .activate:
            let before = intent.node
            if popupOpenerID == before.id && popupShown ||
                (before.role == .menuItem && !popupShown && current == nil) ||
                LiveScreenActionConfirmation.observed(intent.kind, from: before, to: current) {
                completeAction()
            } else { expireIntent() }
        }
    }

    func selectionWasExtended(in group: UInt64) -> Bool { confirmedMultiSelect.contains(group) }

    private func selectedSiblings(of node: LiveScreenNode) -> Set<UInt64> {
        guard let group = node.parentID else { return node.state.isSelected == true ? [node.id] : [] }
        return Set(nodes.filter { $0.parentID == group && $0.state.isSelected == true }.map(\.id))
    }

    private func expireIntent() {
        guard let intent = actionIntent, let sentAt = intent.sentAt, sentAt.duration(to: .now) >= .seconds(2) else { return }
        actionIntent = nil
        if popupOpenerID == intent.node.id && !popupShown { clearPopup(); publish() }
        if intent.kind == .edit {
            Speech.speakMessage(String(localized: "Could not verify focus in this text field.", comment: "Spoken message"))
        } else {
            Speech.speakMessage(String(localized: "Could not confirm a change to this control.", comment: "Spoken message"))
        }
        completeAction()
    }

    private func actionUnavailable() {
        Speech.speakMessage(String(localized: "The control is no longer available for this action.", comment: "Spoken message"))
    }
}
