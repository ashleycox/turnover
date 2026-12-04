// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit

/// Main owns the window, the published tree and the user action. Capture and recognition feed it value snapshots.
package final class LiveScreenSession {
    nonisolated package enum ActionPhase: String, Sendable {
        case dispatched, frameReceived, localReadStarted, localReadFinished, statePublished, statePublishedLocally, framePublished
        case inputPosted, effectObserved, effectUnobserved
    }

    package static let shared = LiveScreenSession(readerOwns: { _ in Core.active })
    private let readerOwns: (NSRunningApplication) -> Bool
    private let controlDetector: LiveScreenControlDetector
    private let reportRefusal: (String) -> Void
    package var actionTrace: ((ActionPhase, UInt64) -> Void)?
    package private(set) lazy var navigation = LiveScreenNavigation(session: self)

    package init(readerOwns: @escaping (NSRunningApplication) -> Bool,
                 controlDetector: LiveScreenControlDetector? = nil,
                 reportRefusal: @escaping (String) -> Void = { Log.io("live screen action: \($0)") }) {
        self.readerOwns = readerOwns
        self.controlDetector = controlDetector ?? .bundled
        self.reportRefusal = reportRefusal
    }
    private let active = Locked(false)
    package nonisolated var isActive: Bool { active.value }
    package private(set) var nodes: [LiveScreenNode] = []
    package private(set) var popupOpenerID: UInt64?
    package var isWaitingForEditing: Bool { actionIntent?.kind == .edit }
    var isWaitingForKeyboardChoice: Bool {
        guard let anchor = actionIntent?.keyboardAnchor, navigation.currentID == anchor.origin.id else { return false }
        return anchor.isActivation || !nodes.contains {
            $0.id == anchor.origin.id && $0.isKeyboardChoice && $0.state.isFocused == true
        }
    }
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
    private var snapshotFallbacks: [CGWindowID: Task<Void, Never>] = [:]
    private var deliveringStreams: Set<CGWindowID> = []
    private var pendingFrames: [CGWindowID: LiveScreenFrame] = [:]
    private var publishedFrames: [CGWindowID: LiveScreenFrame] = [:]
    private var recognized: [CGWindowID: [LiveScreenTree.Candidate]] = [:]
    private var previousVisual: [CGWindowID: [LiveScreenObservation]] = [:]
    private var initialNativeRead: Task<Void, Never>?
    private var announcesStart = true
    private var analysis: Task<Void, Never>?
    private var geometryRefresh: Task<Void, Never>?
    private var geometryChecked: LiveScreenWindow?
    private var detailTask: Task<Void, Never>?
    private var pendingDetail: Detail?
    private var detailed: Detail?
    private var detailStartedAt: ContinuousClock.Instant?
    private var actionTask: Task<Void, Never>?
    private var actionRead: Task<Void, Never>?
    private var applicationFocusRead: Task<Void, Never>?
    private var verifiedStateThrough: [CGWindowID: ContinuousClock.Instant] = [:]
    private var followup: Task<Void, Never>?
    private var observations: [NSObjectProtocol] = []
    private var heartbeat: Timer?
    private var onEnd: (() -> Void)?
    private var lastNative: [LiveScreenNative.Element] = []
    private var nativeRevision = 0
    private var nativeReadAt: ContinuousClock.Instant?
    private var refreshAX = true
    private var popupShown = false
    private var confirmedMultiSelect: Set<UInt64> = []
    private var controlSelectionGroups: Set<UInt64> = []
    private var windowsBeforePopup: Set<CGWindowID> = []
    private var bookmarks: [WindowBookmark] = []
    private var activationWatch: ActivationWatch?
    private var activationExpiry: Task<Void, Never>?

    private struct WindowBookmark {
        let window: LiveScreenWindow
        let item: LiveScreenNode
    }

    private struct ActivationWatch {
        let node: LiveScreenNode
        let nodes: [LiveScreenNode]
        let windows: Set<CGWindowID>
        let sentAt: ContinuousClock.Instant
    }

    private struct Intent {
        let kind: LiveScreenAction
        let node: LiveScreenNode
        let selectionBefore: Set<UInt64>
        let keyboardAnchor: LiveScreenNavigation.KeyboardChoiceAnchor?
        var sentAt: ContinuousClock.Instant?
        var checkbox: LiveScreenCheckboxChange.Evidence?
        var actionFrame: LiveScreenFrame?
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
        Speech.speakMessage(String(localized: "Reading the window", comment: "Live screen recognition is preparing its first results"))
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
        for entry in snapshotFallbacks.values { entry.cancel() }
        snapshotFallbacks.removeAll()
        deliveringStreams.removeAll()
        pendingFrames.removeAll()
        publishedFrames.removeAll()
        recognized.removeAll()
        previousVisual.removeAll()
        initialNativeRead?.cancel()
        initialNativeRead = nil
        analysis?.cancel()
        analysis = nil
        geometryRefresh?.cancel()
        geometryRefresh = nil
        geometryChecked = nil
        detailTask?.cancel()
        detailTask = nil
        pendingDetail = nil
        detailed = nil
        detailStartedAt = nil
        actionTask?.cancel()
        actionTask = nil
        actionRead?.cancel()
        actionRead = nil
        cancelApplicationFocus()
        verifiedStateThrough.removeAll()
        followup?.cancel()
        followup = nil
        actionIntent = nil
        queuedAction = nil
        bookmarks.removeAll()
        stopWatchingActivation()
        lastNative = []
        nativeReadAt = nil
        refreshAX = true
        nodes = []
        confirmedMultiSelect = []
        controlSelectionGroups = []
        editingID = nil
        clearPopup()
        navigation.didEndSession()
        if announce { Speech.speakMessage(String(localized: "Live screen recognition off", comment: "Spoken message")) }
        let callback = onEnd
        onEnd = nil
        callback?()
    }

    private func begin(_ window: LiveScreenWindow, automatic: Bool, onEnd callback: (() -> Void)?, announce: Bool = true) {
        generation += 1
        self.automatic = automatic
        onEnd = callback
        primary = window
        geometryChecked = window
        announcesStart = announce
        active.value = true
        seedNative(window)
        startStream(for: window)
    }

    private func seedNative(_ window: LiveScreenWindow) {
        let cycle = generation
        let revision = nativeRevision
        initialNativeRead = Task { [weak self] in
            let items = await Self.readNative(window)
            guard let self, !Task.isCancelled, self.generation == cycle else { return }
            self.initialNativeRead = nil
            guard self.primary == window, self.isCurrentWindow, self.nativeRevision == revision,
                  self.publishedFrames[window.id] == nil, !items.isEmpty else { return }
            self.lastNative = items
            self.nativeRevision += 1
            self.nativeReadAt = .now
            self.refreshAX = false
            self.recognized[window.id] = LiveScreenNative.merge([], with: items, surface: window.id)
            self.publish()
        }
    }

    @concurrent nonisolated private static func readNative(_ window: LiveScreenWindow) async -> [LiveScreenNative.Element] {
        LiveScreenNative.read(pid: window.pid, in: window.bounds)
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
        let followsFocus = primary?.pid == pid && navigation.usesApplicationKeyboard
        if let old = primary, old.id != current.id {
            let sameApplication = old.pid == current.pid && onEnd == nil
            let resume = !automatic && sameApplication
            var retained = sameApplication ? bookmarks : []
            if sameApplication, let item = nodes.first(where: { $0.id == navigation.currentID && $0.surface == old.id }) {
                retained.removeAll { $0.window.id == old.id }
                retained.append(.init(window: old, item: item))
            }
            if sameApplication, let watch = activationWatch, !watch.windows.contains(current.id) {
                trace(.effectObserved)
            }
            end(announce: false, suppressAutomatic: false)
            if resume || (sameApplication && optedIn) { bookmarks = Array(retained.suffix(4)) }
            if resume {
                begin(current, automatic: false, onEnd: nil, announce: false)
                navigation.setApplicationKeyboard(followsFocus)
                if followsFocus { refreshApplicationFocus() }
                return
            }
        }
        if primary?.id == current.id, geometryChecked?.bounds != current.bounds {
            refreshGeometry(of: current)
        }
        guard primary == nil, optedIn, suppressed != current.id, !ScreenRecognition.shared.isOpen,
              CGPreflightScreenCaptureAccess() else { return }
        begin(current, automatic: true, onEnd: nil, announce: bookmarks.isEmpty)
        if followsFocus {
            navigation.setApplicationKeyboard(true)
            refreshApplicationFocus()
        }
    }

    private func startStream(for window: LiveScreenWindow) {
        let cycle = generation
        let capture = LiveScreenCapture(window: window)
        startSnapshotFallback(for: window.id)
        streams[window.id] = Task { [weak self] in
            do {
                let stream = try await capture.open()
                var resize = LiveScreenCapture.ResizePolicy()
                for await frame in capture.frames {
                    guard !Task.isCancelled, let self, cycle == self.generation else { break }
                    self.deliveringStreams.insert(window.id)
                    self.receive(frame)
                    if let sizing = frame.streamSize,
                       let size = resize.update(for: sizing, at: frame.receivedAt) {
                        // The current stream continues if changing its output configuration fails.
                        try? await capture.updateSize(of: stream, to: size)
                    }
                }
                capture.finish()
                try? await stream.stopCapture()
            } catch {
                capture.finish()
            }
            guard !Task.isCancelled, let self, cycle == self.generation,
                  self.primary?.id == window.id || self.overlay?.id == window.id else { return }
            self.deliveringStreams.remove(window.id)
            self.streams[window.id] = nil
            self.startSnapshotFallback(for: window.id)
        }
    }

    private func startSnapshotFallback(for surface: CGWindowID) {
        guard snapshotFallbacks[surface] == nil else { return }
        let cycle = generation
        // A static window may not deliver a complete stream frame until it repaints. A bounded
        // snapshot also keeps a window readable if its stream fails during the session.
        snapshotFallbacks[surface] = Task(priority: .userInitiated) { [weak self] in
            var failures = 0
            var previous: LiveScreenFrame?
            defer {
                if let self, cycle == self.generation, !Task.isCancelled { self.snapshotFallbacks[surface] = nil }
            }
            while !Task.isCancelled {
                guard let self, cycle == self.generation, !self.deliveringStreams.contains(surface),
                      self.isCurrentWindow, let main = self.primary else { return }
                let windows = LiveScreenWindow.onScreen()
                if self.ready(window: main, target: surface, windows: windows),
                   let target = windows.first(where: { $0.id == surface }),
                   self.analysis == nil || self.pendingFrames[surface] == nil {
                    do {
                        let frame = try await LiveScreenCapture.snapshot(of: target)
                        guard !Task.isCancelled, cycle == self.generation, !self.deliveringStreams.contains(surface) else { return }
                        failures = 0
                        if let previous, await Self.identicalSnapshot(previous, frame) {
                            // Repeated still images need no Vision pass.
                        } else if !Task.isCancelled, cycle == self.generation, !self.deliveringStreams.contains(surface) {
                            previous = frame
                            self.receive(frame)
                        }
                    } catch {
                        guard !Task.isCancelled, cycle == self.generation, !self.deliveringStreams.contains(surface) else { return }
                        failures += 1
                        if failures == 4, self.primary?.id == surface {
                            Speech.speakMessage(String(localized: "Could not capture this window for live screen recognition.",
                                                       comment: "Spoken message"))
                            self.end(announce: false)
                            return
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(850))
            }
        }
    }

    @concurrent nonisolated private static func identicalSnapshot(_ previous: LiveScreenFrame, _ current: LiveScreenFrame) async -> Bool {
        guard previous.window == current.window, previous.imageBounds == current.imageBounds,
              previous.pixelSize == current.pixelSize,
              let first = previous.image.dataProvider?.data, let second = current.image.dataProvider?.data else { return false }
        return CFEqual(first, second)
    }

    private func refreshGeometry(of window: LiveScreenWindow) {
        // On macOS 27.2.1 a pure move does not always produce another complete stream frame.
        // A resize can also change the reported bounds before the app has drawn its new layout.
        // Check against the window server and request an independent frame after the transition.
        guard geometryRefresh == nil else { return }
        let cycle = generation
        geometryRefresh = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            let fresh = try? await LiveScreenCapture.snapshot(of: window)
            guard let self, !Task.isCancelled, cycle == self.generation else { return }
            self.geometryRefresh = nil
            guard let fresh, self.primary?.id == window.id else { return }
            self.geometryChecked = window
            self.receive(fresh)
        }
    }

    private func receive(_ frame: LiveScreenFrame) {
        guard !privateScreen, NSWorkspace.shared.frontmostApplication?.processIdentifier == frame.window.pid,
              frame.window.id == primary?.id || frame.window.id == overlay?.id,
              pendingFrames[frame.window.id].map({ $0.receivedAt < frame.receivedAt }) != false else { return }
        pendingFrames[frame.window.id] = frame
        offerActionFrame(frame)
        analyseNext()
    }

    private func analyseNext() {
        guard analysis == nil, let main = primary else { return }
        if let pending = pendingDetail {
            pendingDetail = nil
            if pending.frame.window == main, let current = publishedFrames[main.id],
               popupOpenerID == nil, actionIntent == nil, editingID == nil,
               pending.nearbyID == nil || pending.nearbyID == navigation.currentID {
                applyDetail(pending, to: current)
                return
            }
        }
        let preferred = overlay?.id ?? main.id
        guard let frame = pendingFrames.removeValue(forKey: preferred) ?? pendingFrames.removeValue(forKey: main.id) else { return }
        let cycle = generation
        let isPrimary = frame.window.id == main.id
        let anchor = popupOpenerID.flatMap { id in nodes.first { $0.id == id }?.bounds }
        let previousFrame = publishedFrames[frame.window.id]
        let unchanged = previousFrame.map {
            $0.window == frame.window && $0.imageBounds == frame.imageBounds &&
                $0.image.width == frame.image.width && $0.image.height == frame.image.height
        } ?? false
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
        let previousToggles = unchanged ? previousVisual[frame.window.id, default: []]
            .compactMap(LiveScreenDetection.ToggleReference.init) : []
        let findDetail = isPrimary && patch == nil && anchor == nil && detailTask == nil && editingID == nil &&
            actionIntent == nil && (detailStartedAt.map { $0.duration(to: .now) >= .seconds(1) } ?? true)
        let detail = isPrimary && unchanged ? detailed : nil
        let nativeRevision = self.nativeRevision
        if includeAX { refreshAX = false; nativeReadAt = .now }
        analysis = Task { [weak self] in
            let result = await Self.analyse(frame, popupAnchor: anchor, patch: patch,
                                            native: includeAX ? nil : (isPrimary ? previousAX : []),
                                            previousToggles: previousToggles, detail: detail, findDetail: findDetail)
            guard let self, !Task.isCancelled, cycle == self.generation else { return }
            self.analysis = nil
            if !self.privateScreen, NSWorkspace.shared.frontmostApplication?.processIdentifier == frame.window.pid,
               frame.window.id == self.primary?.id || frame.window.id == self.overlay?.id,
               self.verifiedStateThrough[frame.window.id].map({ $0 <= frame.receivedAt }) != false,
               self.publishedFrames[frame.window.id].map({ $0.receivedAt <= frame.receivedAt }) != false {
                let displacement = self.publishedFrames[frame.window.id].map {
                    CGPoint(x: frame.window.bounds.minX - $0.window.bounds.minX,
                            y: frame.window.bounds.minY - $0.window.bounds.minY)
                } ?? .zero
                let newerNative = isPrimary && self.nativeRevision != nativeRevision
                if isPrimary {
                    if !newerNative { self.lastNative = result.native }
                    self.primary = frame.window
                    if !unchanged { self.detailed = nil }
                }
                self.recognized[frame.window.id] = newerNative
                    ? LiveScreenNative.merge(result.visual, with: self.lastNative, surface: frame.window.id)
                    : result.nodes
                self.previousVisual[frame.window.id] = result.visual
                self.publishedFrames[frame.window.id] = frame
                let oldBounds = previousFrame?.window.bounds
                let resized = oldBounds.flatMap { bounds -> LiveScreenTree.Resize? in
                    bounds.size == frame.window.bounds.size ? nil :
                        LiveScreenTree.Resize(surface: frame.window.id, from: bounds, to: frame.window.bounds)
                }
                if resized != nil { self.queuedAction = nil }
                self.publish(displacement: displacement, resize: resized)
                self.trace(.framePublished)
                self.observeActivation(in: frame)
                if let editing = self.editingID, isPrimary,
                   self.nodes.first(where: { $0.id == editing })?.state.isFocused != true {
                    self.finishEditing()
                }
                self.confirm(from: frame)
                if findDetail, self.detailTask == nil {
                    self.startDetail(of: frame, areas: result.detailAreas, rows: result.controlRows,
                                     changes: unchanged && consecutive ? frame.dirty : [], existing: result.visual,
                                     previousToggles: previousToggles)
                }
            }
            self.analyseNext()
        }
    }

    private nonisolated struct Patch: Sendable {
        let area: CGRect
        let focus: LiveScreenObservation
        let earlier: [LiveScreenObservation]
    }

    private nonisolated struct Detail: Sendable {
        let frame: LiveScreenFrame
        let observations: [LiveScreenObservation]
        var nearbyID: UInt64?

        func verified(in fresh: LiveScreenFrame) -> [LiveScreenObservation] {
            observations.filter { item in
                guard let hit = item.hitRect ?? (item.visualCandidateRole != nil ? item.evidenceRect : nil),
                      !hit.isEmpty else { return false }
                let evidence = (item.evidenceRect ?? item.bounds).union(hit).intersection(frame.window.bounds)
                return frame.matches(fresh, in: hit) && (evidence == hit || frame.matches(fresh, in: evidence))
            }
        }
    }

    private func startDetail(of frame: LiveScreenFrame, areas: [CGRect], rows: [CGRect], changes: [CGRect], existing: [LiveScreenObservation],
                             previousToggles: [LiveScreenDetection.ToggleReference], nearbyID: UInt64? = nil) {
        let cycle = generation
        let target = nodes.first { $0.id == navigation.currentID && $0.surface == frame.window.id && !$0.canActivate }
        let plan = LiveScreenDetailPlan(frame: frame.imageBounds, suggested: areas, rows: rows, focus: target?.bounds, changes: changes)
        detailStartedAt = .now
        detailTask = Task(priority: nearbyID == nil ? .utility : .userInitiated) { [weak self] in
            let source = await Self.detailSource(for: frame)
            guard let self, !Task.isCancelled, cycle == self.generation else { return }
            defer {
                if cycle == self.generation, !Task.isCancelled { self.detailTask = nil }
            }
            guard self.isCurrentWindow, self.primary == frame.window, self.popupOpenerID == nil,
                  nearbyID == nil || self.navigation.currentID == nearbyID else { return }
            let found = await Self.recoverDetail(of: source, areas: plan.local, previousToggles: previousToggles)
            guard !Task.isCancelled, cycle == self.generation, self.primary == frame.window,
                  nearbyID == nil || self.navigation.currentID == nearbyID else { return }
            if !found.isEmpty {
                self.pendingDetail = Detail(frame: source, observations: found, nearbyID: nearbyID)
                self.analyseNext()
            }
            let visual = LiveScreenDetail.merge(existing, adding: found)
            let region = nearbyID == nil ? nil : areas.first.flatMap { source.cropWithBounds($0) }
            let modelFrame = region?.bounds ?? source.imageBounds
            let modelPlan = region == nil ? plan : LiveScreenDetailPlan(frame: modelFrame, suggested: [modelFrame])
            let guided = await LiveScreenControlFusion.reread(using: self.controlDetector, image: region?.image ?? source.image,
                                                               frame: modelFrame, plan: modelPlan, existing: visual,
                                                               previousToggles: previousToggles)
            guard !Task.isCancelled, cycle == self.generation, self.primary == frame.window,
                  self.isCurrentWindow, !guided.isEmpty, nearbyID == nil || self.navigation.currentID == nearbyID else { return }
            self.pendingDetail = Detail(frame: source, observations: LiveScreenDetail.merge(found, adding: guided), nearbyID: nearbyID)
            self.analyseNext()
        }
    }

    private func applyDetail(_ found: Detail, to current: LiveScreenFrame) {
        let cycle = generation
        let existing = detailed
        let previousNative = lastNative
        let nativeRevision = self.nativeRevision
        analysis = Task { [weak self] in
            let (confirmed, native) = await Self.verifyDetail(found, previous: existing, native: previousNative, in: current)
            guard let self, !Task.isCancelled, cycle == self.generation else { return }
            self.analysis = nil
            if !confirmed.isEmpty, self.isCurrentWindow, self.primary == current.window,
               found.nearbyID == nil || found.nearbyID == self.navigation.currentID,
               self.popupOpenerID == nil, self.actionIntent == nil, self.editingID == nil,
               self.verifiedStateThrough[current.window.id].map({ $0 <= current.receivedAt }) != false,
               let previous = self.previousVisual[current.window.id] {
                self.detailed = Detail(frame: current, observations: confirmed)
                let visual = LiveScreenDetail.merge(previous, adding: confirmed)
                // An application key can publish newer native focus while pixel checks are in flight.
                let refreshedNative = self.nativeRevision == nativeRevision ? native : self.lastNative
                if visual != previous || refreshedNative.count != self.lastNative.count {
                    self.lastNative = refreshedNative
                    self.previousVisual[current.window.id] = visual
                    self.recognized[current.window.id] = LiveScreenNative.merge(visual, with: refreshedNative,
                                                                               surface: current.window.id)
                    self.publish()
                }
            }
            self.analyseNext()
        }
    }

    @concurrent nonisolated private static func verifyDetail(_ detail: Detail, previous: Detail?,
                                                              native: [LiveScreenNative.Element], in frame: LiveScreenFrame) async
        -> ([LiveScreenObservation], [LiveScreenNative.Element]) {
        let verified = LiveScreenDetail.merge(previous?.verified(in: frame) ?? [], adding: detail.verified(in: frame))
        let enriched = LiveScreenNative.supplement(native, candidates: verified, pid: frame.window.pid, frame: frame.window.bounds)
        return (verified, enriched)
    }

    @concurrent nonisolated private static func detailSource(for frame: LiveScreenFrame) async -> LiveScreenFrame {
        // At the stream's size cap range some Retina detail may still be available in a single screenshot.
        let image = frame.image
        let capped = max(image.width, image.height) >= 2_550
        let capture = capped ? try? await LiveScreenCapture.snapshot(of: frame.window, highDetail: true) : nil
        return capture ?? frame
    }

    @concurrent nonisolated private static func recoverDetail(of source: LiveScreenFrame, areas: [CGRect],
                                                               previousToggles: [LiveScreenDetection.ToggleReference]) async -> [LiveScreenObservation] {
        var observations: [LiveScreenObservation] = []
        for area in areas {
            guard !Task.isCancelled else { return [] }
            guard let crop = source.cropWithBounds(area) else { continue }
            // On 3 Dec 2026, macOS 27.2.1 serialized accurate OCR's cold model loading with fast
            // requests in the same process. Keep the live reread on fast OCR at another image scale.
            let local = LiveScreenDetail.recover(crop.image, frame: crop.bounds, accurateText: false,
                                                 previousToggles: previousToggles)
            observations = LiveScreenDetail.merge(observations, adding: local)
        }
        return observations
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
                                                        native cached: [LiveScreenNative.Element]?,
                                                        previousToggles: [LiveScreenDetection.ToggleReference],
                                                        detail: Detail?, findDetail: Bool) async
        -> (nodes: [LiveScreenTree.Candidate], native: [LiveScreenNative.Element],
            visual: [LiveScreenObservation], detailAreas: [CGRect], controlRows: [CGRect]) {
        async let recognition = detect(frame, popupAnchor: popupAnchor, patch: patch,
                                       previousToggles: previousToggles, findDetail: findDetail)
        let native = cached ?? LiveScreenNative.read(pid: frame.window.pid, in: frame.window.bounds)
        let scan = await recognition
        let verified = detail?.verified(in: frame) ?? []
        let visual = LiveScreenDetail.merge(scan.observations, adding: verified)
        let enriched = cached ?? LiveScreenNative.supplement(native, candidates: verified, pid: frame.window.pid, frame: frame.window.bounds)
        return (LiveScreenNative.merge(visual, with: enriched, surface: frame.window.id), enriched, visual,
                scan.detailAreas, scan.controlRows)
    }

    @concurrent nonisolated private static func detect(_ frame: LiveScreenFrame, popupAnchor: CGRect?, patch: Patch?,
                                                       previousToggles: [LiveScreenDetection.ToggleReference],
                                                       findDetail: Bool) async -> LiveScreenDetection.Scan {
        if let patch, let crop = frame.cropWithBounds(patch.area), !patch.earlier.contains(where: {
            let bounds = $0.evidenceRect ?? $0.bounds
            return bounds.intersects(crop.bounds) && (!crop.bounds.contains(bounds) || $0.key != nil || $0.parentKey != nil)
        }) {
            let local = LiveScreenDetection.scan(crop.image, frame: crop.bounds, previousToggles: previousToggles).observations
            if local.contains(where: { $0.role == patch.focus.role && $0.bounds.intersects(patch.focus.bounds) }) {
                let outside = patch.earlier.filter { !crop.bounds.intersects($0.evidenceRect ?? $0.bounds) }
                return .init(observations: outside + local)
            }
        }
        return LiveScreenDetection.scan(frame.image, frame: frame.imageBounds, popupAnchor: popupAnchor,
                                        previousToggles: previousToggles, findDetail: findDetail)
    }

    private func publish(displacement: CGPoint = .zero, resize: LiveScreenTree.Resize? = nil) {
        guard let main = primary else { return }
        let old = nodes
        var candidates = recognized[main.id] ?? []
        if let intent = actionIntent, actionTask != nil, intent.kind == .activate,
           intent.node.role == .image, intent.node.observation.visualCandidateRole == .button,
           intent.node.surface == main.id, intent.node.id == navigation.currentID {
            // Hover can redraw a candidate as a bordered button. Hold its reading anchor while the action
            // independently checks those pixels, so the repaint cannot move the cursor between hover and press.
            let anchor = intent.node
            candidates.removeAll { candidate in
                let box = candidate.observation.bounds
                return [.image, .button].contains(candidate.observation.role) &&
                    anchor.bounds.contains(CGPoint(x: box.midX, y: box.midY)) &&
                    box.width <= anchor.bounds.width * 1.7 && box.height <= anchor.bounds.height * 1.7
            }
            candidates.append(.init(observation: anchor.observation, native: nil, surface: anchor.surface))
        }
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
        nodes = LiveScreenTree.update(old, with: candidates, displacement: displacement, resize: resize, nextID: &nextID)
        confirmedMultiSelect.formIntersection(nodes.map(\.id))
        controlSelectionGroups.formIntersection(confirmedMultiSelect)
        if announcesStart, !nodes.isEmpty {
            announcesStart = false
            Speech.speakMessage(String(localized: "Live screen recognition on", comment: "Spoken message"))
        }
        let intent = actionIntent
        let followKeyboardHighlight: Bool
        if let surface = intent?.keyboardAnchor?.origin.surface, let sentAt = intent?.sentAt,
           let frame = publishedFrames[surface] {
            followKeyboardHighlight = frame.receivedAt >= sentAt
        } else {
            followKeyboardHighlight = false
        }
        traceCheckboxPublication(using: publishedFrames[intent?.node.surface ?? main.id])
        var restore: UInt64?
        if !nodes.isEmpty, let index = bookmarks.firstIndex(where: { $0.window.id == main.id && $0.window.pid == main.pid }) {
            let saved = bookmarks[index]
            restore = LiveScreenNavigation.returnedCursor(saved.item, from: saved.window.bounds, to: main.bounds, in: nodes)
            if restore != nil || publishedFrames[main.id] != nil { bookmarks.remove(at: index) }
        }
        navigation.didPublish(previous: old, keeping: intent?.keyboardAnchor, restoring: restore,
                              followKeyboardHighlight: followKeyboardHighlight)
    }

    /// A deliberate read of the current control. Only the caller's inspection report uses this result.
    package func inspect(id: UInt64) async -> LiveScreenObservation? {
        guard isCurrentWindow, navigation.currentID == id, editingID == nil,
              let node = nodes.first(where: { $0.id == id }), node.role != .passwordEdit,
              let previous = publishedFrames[node.surface] else { return nil }
        let cycle = generation
        guard let fresh = try? await LiveScreenCapture.snapshot(of: previous.window, matchingSize: previous.pixelSize),
              generation == cycle, !Task.isCancelled, isCurrentWindow else { return nil }
        let inspected = await LiveScreenInspection.read(node.observation, previous: previous, fresh: fresh)
        guard let inspected, !Task.isCancelled, generation == cycle, isCurrentWindow, navigation.currentID == id,
              let latest = publishedFrames[node.surface], latest.window == fresh.window else { return nil }
        if latest.receivedAt > fresh.receivedAt {
            let region = (inspected.evidenceRect ?? inspected.bounds).union(node.bounds).intersection(fresh.imageBounds)
            guard !region.isEmpty, await Self.sameRegion(fresh, latest, region: region), generation == cycle,
                  !Task.isCancelled, isCurrentWindow, navigation.currentID == id,
                  publishedFrames[node.surface]?.receivedAt == latest.receivedAt else { return nil }
        }
        let windows = LiveScreenWindow.onScreen()
        guard let main = primary, ready(window: main, target: node.surface, windows: windows), windows.contains(fresh.window) else { return nil }
        return inspected
    }

    package func scanNearby(id: UInt64) -> Bool {
        guard isCurrentWindow, navigation.currentID == id, let primary, popupOpenerID == nil,
              actionIntent == nil, editingID == nil, let frame = publishedFrames[primary.id],
              let node = nodes.first(where: { $0.id == id && $0.surface == primary.id }), node.role != .passwordEdit,
              let region = LiveScreenInspection.nearby(node.bounds, in: frame.imageBounds) else { return false }
        detailTask?.cancel()
        pendingDetail = nil
        let existing = previousVisual[primary.id, default: []]
        startDetail(of: frame, areas: [region], rows: [], changes: [], existing: existing,
                    previousToggles: existing.compactMap(LiveScreenDetection.ToggleReference.init), nearbyID: id)
        return true
    }

    private nonisolated enum ApplicationFocusCue: Sendable {
        case native(LiveScreenNative.Element)
        case visual(UInt64)
    }

    func cancelApplicationFocus() {
        applicationFocusRead?.cancel()
        applicationFocusRead = nil
    }

    func sendApplicationKey(_ gesture: KeyboardGesture) {
        guard navigation.usesApplicationKeyboard, actionTask == nil, KeyboardGesture.poster != nil,
              let main = primary,
              ready(window: main, target: overlay?.id ?? main.id, windows: LiveScreenWindow.onScreen()) else { return }
        let before = publishedFrames[overlay?.id ?? main.id]
        bookmarks.removeAll { $0.window.id == main.id }
        queuedAction = nil
        stopWatchingActivation()
        if actionIntent != nil { completeAction(effectObserved: false) }
        gesture.send()
        refreshApplicationFocus(before: before)
    }

    func refreshApplicationFocus(before previous: LiveScreenFrame? = nil) {
        guard navigation.usesApplicationKeyboard, isCurrentWindow, let main = primary else { return }
        cancelApplicationFocus()
        let window = overlay ?? main
        let before = previous ?? publishedFrames[window.id]
        let cycle = generation
        let oldCursor = navigation.currentID
        let targets = nodes.filter { node in
            node.surface == window.id && node.state.isEnabled != false &&
                (node.canActivate || node.observation.visualCandidateRole != nil || node.role == .editableText)
        }
        applicationFocusRead = Task(priority: .userInitiated) { [weak self] in
            for delay in [80, 155] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard let self, self.applicationFocusIsCurrent(main: main, window: window, cycle: cycle, cursor: oldCursor)
                else { return }
                let found = await Self.applicationFocus(in: window, before: before, candidates: targets)
                guard self.applicationFocusIsCurrent(main: main, window: window, cycle: cycle, cursor: oldCursor) else { return }
                let id: UInt64?
                switch found {
                case .native(let focused):
                    id = self.publishApplicationFocus(focused, on: window)
                case .visual(let target):
                    guard self.nodes.contains(where: { item in
                        item.id == target && targets.contains { $0.id == target && $0.role == item.role &&
                            $0.label == item.label && LiveScreenGeometry.near($0.bounds, item.bounds, within: 3) }
                    }) else { continue }
                    id = target
                case nil: id = nil
                }
                if let id, id != oldCursor {
                    self.navigation.followApplicationFocus(id)
                    break
                }
            }
        }
    }

    private func applicationFocusIsCurrent(main: LiveScreenWindow, window: LiveScreenWindow, cycle: Int,
                                           cursor: UInt64?) -> Bool {
        !Task.isCancelled && generation == cycle && primary == main && navigation.usesApplicationKeyboard &&
            (navigation.currentID == cursor || !nodes.contains { $0.id == cursor }) &&
            ready(window: main, target: window.id, windows: LiveScreenWindow.onScreen())
    }

    private func publishApplicationFocus(_ focused: LiveScreenNative.Element, on window: LiveScreenWindow) -> UInt64? {
        let old = window.id == primary?.id ? lastNative : recognized[window.id, default: []].compactMap(\.native)
        let metadata = LiveScreenNative.markFocused(focused, among: old)
        if window.id == primary?.id {
            lastNative = metadata
            nativeRevision += 1
        }
        recognized[window.id] = LiveScreenNative.merge(previousVisual[window.id, default: []], with: metadata, surface: window.id)
        publish()
        return nodes.first { $0.surface == window.id && $0.native?.identity == focused.identity }?.id
    }

    @concurrent nonisolated private static func applicationFocus(in window: LiveScreenWindow, before: LiveScreenFrame?,
                                                                 candidates: [LiveScreenNode]) async -> ApplicationFocusCue? {
        if let focused = LiveScreenNative.focusedLeaf(pid: window.pid, in: window.bounds) { return .native(focused) }
        guard let before, before.window == window, !candidates.isEmpty, !Task.isCancelled,
              let fresh = try? await LiveScreenCapture.snapshot(of: window, matchingSize: before.pixelSize),
              fresh.window == window, fresh.receivedAt > before.receivedAt else { return nil }
        let limited = candidates.prefix(120)
        let indices = limited.map { $0.observation.hitRect ?? $0.bounds }
        guard let index = LiveScreenFocusEvidence.newlyFocused(in: indices, before: before.image,
                                                               beforeBounds: before.imageBounds,
                                                               after: fresh.image, afterBounds: fresh.imageBounds) else { return nil }
        return .visual(limited[limited.startIndex + index].id)
    }

    package func describeIcon(id: UInt64) async -> String? {
        guard isCurrentWindow, navigation.currentID == id, editingID == nil,
              let node = nodes.first(where: { $0.id == id }), LiveScreenIconLabels.canDescribe(node.observation),
              let frame = publishedFrames[node.surface] else { return nil }
        let cycle = generation
        let window = frame.window, bounds = node.bounds
        guard let fresh = try? await LiveScreenCapture.snapshot(of: window, matchingSize: frame.pixelSize),
              generation == cycle, !Task.isCancelled, isCurrentWindow, navigation.currentID == id,
              await Self.sameRegion(frame, fresh, region: bounds),
              generation == cycle, !Task.isCancelled, isCurrentWindow, navigation.currentID == id,
              let crop = fresh.crop(bounds), let description = await LiveScreenIconLabels.label(for: crop),
              generation == cycle, !Task.isCancelled, isCurrentWindow, navigation.currentID == id,
              let latest = try? await LiveScreenCapture.snapshot(of: window, matchingSize: frame.pixelSize),
              await Self.sameRegion(fresh, latest, region: bounds), generation == cycle,
              !Task.isCancelled, isCurrentWindow, navigation.currentID == id,
              let main = primary, ready(window: main, target: node.surface, windows: LiveScreenWindow.onScreen()) else { return nil }
        return description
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
            snapshotFallbacks.removeValue(forKey: old.id)?.cancel()
            deliveringStreams.remove(old.id)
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
        let proposedButton = action == .activate && node.role == .image && node.observation.visualCandidateRole == .button
        guard !proposedButton || node.observation.allowsVisualVerification || node.native?.supports(.activate) == true else {
            actionUnavailable()
            return
        }
        if actionTask != nil || actionIntent != nil {
            // A second request must verify the image currently at the reading cursor.
            if navigation.currentID == id, !proposedButton {
                queuedAction = (action, node, .now + .seconds(2))
            }
            return
        }
        let windows = LiveScreenWindow.onScreen()
        guard ready(window: main, target: node.surface, windows: windows) else { actionUnavailable(); return }
        let canPointToChoice = action == .activate && node.observation.keyboardChoiceUsesSpace && node.observation.hitRect != nil
        let useKeyboard = node.isKeyboardChoice && (!canPointToChoice || node.state.isFocused == true)
        if useKeyboard, node.state.isFocused != true {
            Speech.speakMessage(String(localized: "Use Up or Down to highlight the choice before activating it.",
                                       comment: "The recognised menu item can only activate when the application highlights it"))
            return
        }
        if action == .activate && [.popUpButton, .menuButton, .comboBox, .dropDownList].contains(node.role) {
            popupOpenerID = id
            popupShown = false
            windowsBeforePopup = Set(windows.map(\.id))
        }
        let cycle = generation
        stopWatchingActivation()
        let observesActivation = action == .activate && ([.button, .link, .tab].contains(node.role) || proposedButton)
        let priorNodes = observesActivation ? nodes.filter { $0.surface == node.surface } : []
        let selection = action.extendsSelection ? selectedSiblings(of: node) : []
        let keyboardAnchor: LiveScreenNavigation.KeyboardChoiceAnchor?
        switch action {
        case .moveChoice where node.isKeyboardChoice,
             .activate where node.isKeyboardChoice && !node.observation.keyboardChoiceUsesSpace:
            keyboardAnchor = nodes.first(where: { $0.id == node.parentID })
                .map { .init(origin: node, group: $0, isActivation: action == .activate) }
        default:
            keyboardAnchor = nil
        }
        actionIntent = Intent(kind: action, node: node, selectionBefore: selection, keyboardAnchor: keyboardAnchor)
        let oldFrame = publishedFrames[node.surface]
        actionTask = Task { [weak self] in
            guard let self else { return }
            let sentAt: ContinuousClock.Instant?
            if let native = node.native, native.supports(action) {
                sentAt = await Self.runNative(action, on: native)
            } else if useKeyboard, let oldFrame {
                sentAt = await self.sendKeyboardChoice(action, node: node, frame: oldFrame, primary: main, cycle: cycle)
            } else if action == .dismissPopup, self.popupShown {
                sentAt = self.postEscape()
            } else if proposedButton, let oldFrame {
                sentAt = await self.sendProposedButton(node, frame: oldFrame, primary: main, cycle: cycle)
            } else if let oldFrame {
                sentAt = await self.sendVisual(action, node: node, frame: oldFrame, primary: main, cycle: cycle)
            } else { sentAt = nil }
            guard !Task.isCancelled, self.generation == cycle else { return }
            self.actionTask = nil
            guard let sentAt else {
                self.actionIntent = nil
                self.releaseKeyboardAnchor(keyboardAnchor)
                if self.popupOpenerID == id && !self.popupShown { self.clearPopup(); self.publish() }
                self.actionUnavailable()
                self.completeAction(effectObserved: false)
                return
            }
            self.refreshAX = true
            self.trace(.inputPosted)
            if observesActivation {
                self.watchActivation(.init(node: node, nodes: priorNodes, windows: Set(windows.map(\.id)), sentAt: sentAt))
                self.completeAction(effectObserved: false)
                return
            }
            self.actionIntent?.sentAt = sentAt
            // A streamed frame may already show the result by the time the mouse button is released.
            self.confirmLatestAction()
            if self.actionIntent != nil {
                self.readActionFrame()
                self.requestVerification(for: main, cycle: cycle)
            }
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

    private func settledVisualTarget(_ node: LiveScreenNode, frame: LiveScreenFrame, primary main: LiveScreenWindow,
                                     cycle: Int) async -> (LiveScreenNode, LiveScreenFrame)? {
        guard let sizing = frame.streamSize, sizing.preferred.differsMeaningfully(from: sizing.current) else {
            return (node, frame)
        }
        let start = ContinuousClock.now
        let cursor = navigation.currentID
        var requestedSnapshot = false
        while start.duration(to: .now) < .milliseconds(1_400) {
            guard !Task.isCancelled, generation == cycle, isCurrentWindow, primary?.id == main.id,
                  navigation.currentID == cursor,
                  let current = nodes.first(where: { $0.id == node.id && $0.surface == node.surface }),
                  current.role == node.role, current.label == node.label, current.state == node.state,
                  let oldHit = node.observation.hitRect, let newHit = current.observation.hitRect,
                  LiveScreenGeometry.near(oldHit, newHit, within: 4) else { return nil }
            if let latest = publishedFrames[node.surface], latest.window == frame.window, latest.receivedAt > frame.receivedAt,
               latest.streamSize.map({ !$0.preferred.differsMeaningfully(from: $0.current) }) != false {
                guard sameVisualValue(node.value, current.value) else { return nil }
                return (current, latest)
            }
            if !requestedSnapshot, start.duration(to: .now) >= .milliseconds(500) {
                // A view can hold still after resizing. Give the normal analysis another frame even if the stream goes idle.
                requestedSnapshot = true
                if let fresh = try? await LiveScreenCapture.snapshot(of: frame.window),
                   !Task.isCancelled, generation == cycle, start.duration(to: .now) < .milliseconds(1_400) {
                    receive(fresh)
                }
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return nil
    }

    private func sameVisualValue(_ old: LiveScreenValue?, _ new: LiveScreenValue?) -> Bool {
        if case .approximatePosition(let a) = old, case .approximatePosition(let b) = new {
            return abs(a - b) <= 0.025
        }
        return old == new
    }

    private func sendKeyboardChoice(_ action: LiveScreenAction, node: LiveScreenNode, frame: LiveScreenFrame,
                                    primary main: LiveScreenWindow, cycle: Int) async -> ContinuousClock.Instant? {
        let name: String
        switch action {
        case .activate: name = node.observation.keyboardChoiceUsesSpace ? "space" : "enter"
        case .moveChoice(let forward): name = forward ? "downArrow" : "upArrow"
        default: return nil
        }
        guard let group = node.parentID, node.surface == main.id, navigation.currentID == node.id,
              LiveScreenNavigation.focusedChoice(in: nodes, group: group)?.id == node.id,
              let gesture = KeyboardGesture(identifier: "kb:\(name)"), KeyboardGesture.poster != nil,
              frame.window == main else { return nil }
        let region = (node.observation.evidenceRect ?? node.bounds).intersection(frame.imageBounds)
        guard !region.isEmpty else { return nil }
        // Verify the highlight before activating. A checklist also needs a fresh mark and focus before moving.
        if action == .activate || node.observation.keyboardChoiceUsesSpace {
            guard let fresh = try? await LiveScreenCapture.snapshot(of: main, matchingSize: frame.pixelSize) else {
                reportRefusal("the keyboard choice could not be captured again")
                return nil
            }
            guard await Self.recheckKeyboardChoice(node.observation, in: frame, against: fresh, region: region) else {
                reportRefusal("the keyboard highlight changed before input")
                return nil
            }
        }
        let windows = LiveScreenWindow.onScreen()
        guard !Task.isCancelled, generation == cycle, navigation.currentID == node.id,
              LiveScreenNavigation.focusedChoice(in: nodes, group: group)?.id == node.id,
              ready(window: main, target: node.surface, windows: windows), windows.contains(main),
              LiveScreenWindow.receives(CGPoint(x: region.midX, y: region.midY), window: main.id, in: windows),
              !IsSecureEventInputEnabled() else { return nil }
        let sentAt = ContinuousClock.now
        gesture.send()
        return sentAt
    }

    @concurrent nonisolated private static func recheckKeyboardChoice(_ choice: LiveScreenObservation, in old: LiveScreenFrame,
                                                                      against fresh: LiveScreenFrame, region: CGRect) async -> Bool {
        guard !Task.isCancelled, old.window == fresh.window else { return false }
        if !choice.keyboardChoiceUsesSpace, old.matches(fresh, in: region) { return true }
        // ScreenCaptureKit's stream and screenshot can sample the same text differently. Accept a second
        // recognition only when its unique highlight still names the same row at the same location.
        let observations = LiveScreenDetection.scan(fresh.image, frame: fresh.imageBounds).observations
        return LiveScreenActionConfirmation.sameHighlightedChoice(choice, observations)
    }

    private func sendProposedButton(_ node: LiveScreenNode, frame: LiveScreenFrame, primary main: LiveScreenWindow,
                                    cycle: Int) async -> ContinuousClock.Instant? {
        let cell = node.bounds
        let target = if (10...48).contains(cell.width), (10...48).contains(cell.height) {
            cell
        } else if let glyph = node.observation.glyphBounds, cell.contains(glyph),
                  (10...48).contains(glyph.width), (10...48).contains(glyph.height) {
            glyph
        } else {
            cell
        }
        let point = CGPoint(x: target.midX, y: target.midY)
        let evidence = node.observation.evidenceRect ?? target
        let comparison = LiveScreenPointerEvidence.comparisonBounds(around: target)
        func currentTarget() -> Bool {
            let windows = LiveScreenWindow.onScreen()
            return !Task.isCancelled && generation == cycle && navigation.currentID == node.id && overlay == nil &&
                ready(window: main, target: node.surface, windows: windows) && windows.contains(main) &&
                LiveScreenWindow.receives(point, window: node.surface, in: windows) &&
                nodes.contains { $0.id == node.id && $0.surface == node.surface &&
                    $0.observation.visualCandidateRole == .button && $0.observation.allowsVisualVerification &&
                    LiveScreenGeometry.near($0.bounds, cell, within: 2) }
        }
        func pointerIsAt(_ expected: CGPoint) -> Bool {
            guard let pointer = CGEvent(source: nil)?.location else { return false }
            return hypot(pointer.x - expected.x, pointer.y - expected.y) <= 3
        }
        func refused(_ reason: String) -> ContinuousClock.Instant? {
            reportRefusal(reason)
            return nil
        }
        guard node.observation.allowsVisualVerification, node.surface == main.id, frame.window == main, currentTarget()
        else { return nil }
        let discovery = await Self.lookupNative(node.observation, in: main)
        guard currentTarget() else { return nil }
        if case .blocked = discovery { return refused("the native hit does not support this activation") }
        let originalPointerPosition = CGEvent(source: nil)?.location
        guard let initial = try? await LiveScreenCapture.snapshot(of: main, matchingSize: frame.pixelSize),
              await Self.sameRegion(frame, initial, region: evidence), currentTarget() else {
            return refused("the glyph changed before activation could be verified")
        }
        switch discovery {
        case .control(let element):
            guard [.button, .link, .tab].contains(element.observation.role),
                  element.supports(.activate), element.observation.state.isEnabled != false else { return nil }
            return await Self.runNative(.activate, on: element)
        case .blocked: return nil
        case .unavailable: break
        }

        // Only explicit activation may move the pointer. Shape evidence or a toolbar peer
        // locates the mark. A separate hover response still has to verify the press.
        let hasPeer = LiveScreenPointerEvidence.hasPeer(node.observation,
                  among: nodes.filter { $0.surface == main.id }.map(\.observation))
        guard node.observation.hasIndependentShapeEvidence || hasPeer else {
            return refused("the glyph has no independent shape or nearby toolbar evidence")
        }
        guard let originalPointer = originalPointerPosition, pointerIsAt(originalPointer) else {
            return refused("the pointer moved before hover verification")
        }

        var pointer = originalPointer
        var moved = false
        var sent = false
        let started = ContinuousClock.now
        defer {
            if moved, !sent, pointerIsAt(pointer), generation == cycle, isCurrentWindow {
                let windows = LiveScreenWindow.onScreen()
                if LiveScreenWindow.receives(originalPointer, window: node.surface, in: windows) {
                    Mouse.move(to: originalPointer)
                }
            }
        }
        func neutralPoint() -> CGPoint? {
            let windows = LiveScreenWindow.onScreen()
            let possible = [originalPointer,
                CGPoint(x: point.x, y: comparison.maxY + 9), CGPoint(x: point.x, y: comparison.minY - 9),
                CGPoint(x: comparison.maxX + 9, y: point.y), CGPoint(x: comparison.minX - 9, y: point.y)]
            return possible.first { candidate in
                initial.imageBounds.contains(candidate) && !comparison.contains(candidate) &&
                    LiveScreenWindow.receives(candidate, window: node.surface, in: windows) &&
                    !nodes.contains { item in
                        guard item.surface == node.surface,
                              let hit = item.observation.hitRect ?? (item.observation.visualCandidateRole != nil ? item.bounds : nil)
                        else { return false }
                        return hit.insetBy(dx: -4, dy: -4).contains(candidate)
                    }
            }
        }
        func probe(at next: CGPoint, delay: Duration = .milliseconds(95)) async -> LiveScreenFrame? {
            guard currentTarget(), pointerIsAt(pointer), started.duration(to: .now) < .milliseconds(1_200),
                  LiveScreenWindow.receives(next, window: node.surface, in: LiveScreenWindow.onScreen()) else { return nil }
            if next != pointer {
                Mouse.move(to: next)
                pointer = next
                moved = true
            }
            try? await Task.sleep(for: delay)
            guard currentTarget(), pointerIsAt(next),
                  let capture = try? await LiveScreenCapture.snapshot(of: main, matchingSize: initial.pixelSize),
                  currentTarget(), pointerIsAt(next), started.duration(to: .now) < .milliseconds(1_200) else { return nil }
            return capture
        }

        var baseline = initial
        if comparison.contains(originalPointer) {
            // If the user was already resting over the control, capture its genuine off state.
            guard let neutral = neutralPoint(), let away = await probe(at: neutral) else {
                return refused("a stable pointer-off baseline was unavailable")
            }
            if !target.contains(originalPointer), !(await Self.sameRegion(initial, away, region: evidence)) {
                return refused("the glyph changed while establishing the pointer-off baseline")
            }
            baseline = away
        }
        guard var hovered = await probe(at: point) else {
            return refused("the pointer or window changed during hover verification")
        }
        var assessment = await Self.checkHover(before: baseline, after: hovered, target: target)
        if assessment == .refused(.noResponse), let later = await probe(at: point) {
            hovered = later
            assessment = await Self.checkHover(before: baseline, after: later, target: target)
        }
        if case .needsReversal(let response) = assessment {
            guard response != .ink || hasPeer else {
                return refused("the recoloured glyph has no corroborating toolbar peer")
            }
            guard let neutral = neutralPoint(), let away = await probe(at: neutral),
                  let again = await probe(at: point) else {
                return refused("a fresh pointer-off and pointer-on comparison was unavailable")
            }
            assessment = await Self.checkHover(before: baseline, after: hovered, departed: away, reentered: again,
                                               target: target, response: response)
            hovered = again
        }
        if case .refused(let reason) = assessment { return refused(reason.rawValue) }
        guard case .verified = assessment else { return nil }
        if target.contains(originalPointer), !(await Self.sameRegion(initial, hovered, region: evidence)) {
            return refused("the glyph no longer matches the original hover")
        }
        guard currentTarget(), pointerIsAt(point), started.duration(to: .now) < .milliseconds(1_200) else {
            return refused("the pointer or glyph moved after hover verification")
        }

        var confirmed = node.observation
        confirmed.role = .button
        confirmed.hitRect = target
        let pointerTarget = LiveScreenNode(id: node.id, parentID: node.parentID, observation: confirmed,
                                           native: nil, surface: node.surface)
        let result = await sendVisual(.activate, node: pointerTarget, frame: hovered, primary: main, cycle: cycle,
                                      hoverDeadline: started.advanced(by: .milliseconds(1_200)))
        sent = result != nil
        return result
    }

    @concurrent nonisolated private static func lookupNative(_ candidate: LiveScreenObservation,
                                                             in window: LiveScreenWindow) async -> LiveScreenNative.Hit {
        LiveScreenNative.hit(candidate, pid: window.pid, frame: window.bounds)
    }

    @concurrent nonisolated private static func checkHover(before: LiveScreenFrame, after: LiveScreenFrame,
                                                            target: CGRect) async -> LiveScreenPointerEvidence.Assessment {
        guard !Task.isCancelled, before.window == after.window,
              let baseline = LiveScreenPointerEvidence.sample(before, around: target),
              let hovered = LiveScreenPointerEvidence.sample(after, around: target) else { return .refused(.captureGeometry) }
        return LiveScreenPointerEvidence.assess(before: baseline, hovered: hovered, target: target)
    }

    @concurrent nonisolated private static func checkHover(before: LiveScreenFrame, after: LiveScreenFrame, departed: LiveScreenFrame,
                                                            reentered: LiveScreenFrame, target: CGRect,
                                                            response: LiveScreenPointerEvidence.Response) async -> LiveScreenPointerEvidence.Assessment {
        guard !Task.isCancelled, [after, departed, reentered].allSatisfy({ $0.window == before.window }),
              let baseline = LiveScreenPointerEvidence.sample(before, around: target),
              let hovered = LiveScreenPointerEvidence.sample(after, around: target),
              let off = LiveScreenPointerEvidence.sample(departed, around: target),
              let on = LiveScreenPointerEvidence.sample(reentered, around: target) else { return .refused(.captureGeometry) }
        return LiveScreenPointerEvidence.repeats(before: baseline, hovered: hovered, departed: off, reentered: on,
                                                  target: target, response: response)
    }

    private func sendVisual(_ kind: LiveScreenAction, node requested: LiveScreenNode, frame previous: LiveScreenFrame,
                            primary main: LiveScreenWindow, cycle: Int,
                            hoverDeadline: ContinuousClock.Instant? = nil) async -> ContinuousClock.Instant? {
        let cursor = navigation.currentID
        guard let (node, frame) = await settledVisualTarget(requested, frame: previous, primary: main, cycle: cycle) else {
            reportRefusal("the target did not settle at the resized window's capture resolution")
            return nil
        }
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
        case .activate, .edit, .select, .extendSelectionWithControl:
            guard kind != .edit || [.editableText, .searchField].contains(node.role) else { return nil }
            from = CGPoint(x: hit.midX, y: hit.midY)
            to = from
            if kind.extendsSelection, node.role != .checkBox {
                let useControl = kind == .extendSelectionWithControl ||
                    node.parentID.map { controlSelectionGroups.contains($0) } == true
                flags = useControl ? .maskControl : .maskCommand
            }
        case .dismissPopup, .moveChoice: return nil
        }
        let first = LiveScreenWindow.onScreen()
        guard ready(window: main, target: node.surface, windows: first),
              LiveScreenWindow.receives(from, window: node.surface, in: first),
              LiveScreenWindow.receives(to, window: node.surface, in: first),
              let window = first.first(where: { $0.id == node.surface }),
              LiveScreenGeometry.near(frame.window.bounds, window.bounds, within: 1) else {
            reportRefusal("the initial hit region is covered or its window changed")
            return nil
        }
        if hoverDeadline != nil {
            guard let pointer = CGEvent(source: nil)?.location, hypot(pointer.x - from.x, pointer.y - from.y) <= 3 else {
                reportRefusal("the pointer moved after hover verification")
                return nil
            }
        } else {
            Mouse.move(to: from)
            try? await Task.sleep(for: .milliseconds(65))
        }
        guard !Task.isCancelled, generation == cycle else { return nil }
        // Compare equally sampled pixels while a resized window is still using the previous stream size.
        // A full-density screenshot can render the same text and borders differently at that moment.
        guard let fresh = try? await LiveScreenCapture.snapshot(of: window, matchingSize: frame.pixelSize) else {
            reportRefusal("the target window could not be captured again")
            return nil
        }
        let shared = frame.imageBounds.intersection(fresh.imageBounds)
        let region = (node.observation.evidenceRect ?? node.bounds).union(hit).insetBy(dx: -2, dy: -2).intersection(shared)
        let unchanged = if hoverDeadline != nil {
            await Self.sameRegion(frame, fresh, region: region)
        } else {
            await Self.recheckPointedTarget(node.observation, in: frame, against: fresh, region: region)
        }
        guard shared.contains(hit), unchanged else {
            reportRefusal("the target changed before input")
            return nil
        }
        let now = LiveScreenWindow.onScreen()
        guard !Task.isCancelled, generation == cycle, !IsSecureEventInputEnabled() else { return nil }
        guard navigation.currentID == cursor else {
            reportRefusal("the reading cursor moved before input")
            return nil
        }
        guard let pointer = CGEvent(source: nil)?.location, hypot(pointer.x - from.x, pointer.y - from.y) <= 3 else {
            reportRefusal("the pointer moved before input")
            return nil
        }
        guard now.contains(where: { $0 == window }), ready(window: main, target: node.surface, windows: now),
              LiveScreenWindow.receives(from, window: node.surface, in: now),
              LiveScreenWindow.receives(to, window: node.surface, in: now),
              let down = Self.mouse(.leftMouseDown, at: from, flags: flags),
              let up = Self.mouse(.leftMouseUp, at: from, flags: flags) else {
            reportRefusal("the window or hit region changed before input")
            return nil
        }
        if kind == .activate, actionIntent?.node.id == node.id {
            actionIntent?.checkbox = LiveScreenCheckboxChange.Evidence(frame: fresh, node: node)
        }
        let dispatched = ContinuousClock.now
        guard hoverDeadline.map({ dispatched <= $0 }) != false else {
            reportRefusal("hover evidence expired before input")
            return nil
        }
        if kind == .activate, node.role == .checkBox { trace(.dispatched) }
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

    @concurrent nonisolated private static func recheckPointedTarget(_ target: LiveScreenObservation,
                                                                     in old: LiveScreenFrame, against fresh: LiveScreenFrame,
                                                                     region: CGRect) async -> Bool {
        guard !Task.isCancelled, old.window == fresh.window else { return false }
        if target.keyboardChoiceUsesSpace {
            // A text-mode pointer target depends on the surrounding dialog, beyond this checkbox row.
            let observations = LiveScreenDetection.scan(fresh.image, frame: fresh.imageBounds).observations
            return !Task.isCancelled && LiveScreenActionConfirmation.sameNamedTarget(target, in: observations)
        }
        if old.matches(fresh, in: region) { return true }
        // Hover can recolor a real control. Verify the named target in place before sending the press.
        let bounds = region.insetBy(dx: -30, dy: -22).intersection(fresh.imageBounds)
        guard !target.label.isEmpty, let crop = fresh.cropWithBounds(bounds) else { return false }
        let local = LiveScreenDetection.scan(crop.image, frame: crop.bounds).observations
        return !Task.isCancelled && LiveScreenActionConfirmation.sameNamedTarget(target, in: local)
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

    private func offerActionFrame(_ frame: LiveScreenFrame) {
        guard let intent = actionIntent, intent.node.role == .checkBox, intent.node.surface == frame.window.id,
              intent.actionFrame.map({ $0.receivedAt < frame.receivedAt }) != false else { return }
        trace(.frameReceived)
        guard intent.checkbox != nil else { return }
        actionIntent?.actionFrame = frame
        readActionFrame()
    }

    private func readActionFrame() {
        guard actionTask == nil, actionRead == nil, let intent = actionIntent, let sentAt = intent.sentAt,
              let reference = intent.checkbox, let frame = intent.actionFrame,
              frame.receivedAt >= sentAt, frame.window == reference.frame.window,
              navigation.currentID == intent.node.id, isCurrentWindow else { return }
        actionIntent?.actionFrame = nil
        let cycle = generation
        trace(.localReadStarted)
        actionRead = Task(priority: .userInitiated) { [weak self] in
            let checked = await reference.read(in: frame)
            guard let self, !Task.isCancelled, self.generation == cycle, self.actionIntent?.sentAt == sentAt else { return }
            self.actionRead = nil
            self.trace(.localReadFinished)
            if let checked, self.publishCheckbox(checked, from: frame, intent: intent) { return }
            self.readActionFrame()
        }
    }

    private func publishCheckbox(_ checked: Bool, from frame: LiveScreenFrame, intent: Intent) -> Bool {
        let surface = frame.window.id
        guard let main = primary, isCurrentWindow, navigation.currentID == intent.node.id,
              primary == frame.window || overlay == frame.window,
              ready(window: main, target: surface, windows: LiveScreenWindow.onScreen()),
              publishedFrames[surface].map({ $0.receivedAt <= frame.receivedAt }) == true,
              let mark = intent.checkbox?.mark,
              let index = nodes.firstIndex(where: { $0.id == intent.node.id }), nodes[index].surface == surface else { return false }
        func same(_ item: LiveScreenObservation) -> Bool {
            item.role == .checkBox && item.label == intent.node.label && item.state.isEnabled != false &&
                item.state.isChecked == intent.node.state.isChecked &&
                item.hitRect.map { LiveScreenGeometry.near($0, mark, within: 2) } == true
        }
        guard nodes[index].native == nil, same(nodes[index].observation),
              let items = recognized[surface], let visual = previousVisual[surface] else { return false }
        let candidates = items.indices.filter { items[$0].native == nil && same(items[$0].observation) }
        let priors = visual.indices.filter { same(visual[$0]) }
        guard candidates.count == 1, let candidateIndex = candidates.first,
              priors.count == 1, let priorIndex = priors.first else { return false }
        let old = nodes
        let node = old[index]
        var updated = node.observation
        updated.state.isChecked = checked
        nodes[index] = LiveScreenNode(id: node.id, parentID: node.parentID, observation: updated, native: nil, surface: surface)
        recognized[surface]?[candidateIndex].observation.state.isChecked = checked
        previousVisual[surface]?[priorIndex].state.isChecked = checked
        verifiedStateThrough[surface] = frame.receivedAt
        traceCheckboxPublication(using: frame, phase: .statePublishedLocally)
        navigation.didPublish(previous: old)
        completeAction()
        return true
    }

    private func trace(_ phase: ActionPhase) {
        actionTrace?(phase, DispatchTime.now().uptimeNanoseconds)
    }

    private func watchActivation(_ watch: ActivationWatch) {
        activationWatch = watch
        if let frame = publishedFrames[watch.node.surface] { observeActivation(in: frame) }
        guard activationWatch != nil else { return }
        activationExpiry = Task { [weak self, sentAt = watch.sentAt] in
            for delay in [220, 850] {
                try? await Task.sleep(until: sentAt + .milliseconds(delay), clock: .continuous)
                guard !Task.isCancelled, let self, self.activationWatch?.sentAt == sentAt, self.isCurrentWindow else { return }
                self.checkWindow()
                guard self.activationWatch?.sentAt == sentAt, let window = self.primary else { return }
                if self.publishedFrames[window.id].map({ $0.receivedAt >= sentAt }) != true,
                   let frame = try? await LiveScreenCapture.snapshot(of: window), !Task.isCancelled,
                   self.activationWatch?.sentAt == sentAt {
                    self.receive(frame)
                }
            }
            try? await Task.sleep(until: sentAt + .seconds(2), clock: .continuous)
            guard !Task.isCancelled, let self, self.activationWatch?.sentAt == sentAt else { return }
            self.trace(.effectUnobserved)
            self.stopWatchingActivation()
        }
    }

    private func observeActivation(in frame: LiveScreenFrame) {
        guard let watch = activationWatch, isCurrentWindow, frame.receivedAt >= watch.sentAt,
              frame.window.id == watch.node.surface else { return }
        let current = nodes.filter { $0.surface == watch.node.surface }
        guard LiveScreenActionConfirmation.activationEffect(of: watch.node, before: watch.nodes, after: current) else { return }
        trace(.effectObserved)
        stopWatchingActivation()
    }

    private func stopWatchingActivation() {
        activationWatch = nil
        activationExpiry?.cancel()
        activationExpiry = nil
    }

    private func traceCheckboxPublication(using frame: LiveScreenFrame?, phase: ActionPhase = .statePublished) {
        guard actionTrace != nil, let frame, let intent = actionIntent, let sentAt = intent.sentAt,
              intent.node.role == .checkBox, frame.window.id == intent.node.surface, frame.receivedAt >= sentAt,
              let current = nodes.first(where: { $0.id == intent.node.id }), let checked = current.state.isChecked,
              checked != intent.node.state.isChecked else { return }
        trace(phase)
    }

    private func completeAction(effectObserved: Bool = true) {
        if effectObserved { trace(.effectObserved) }
        actionIntent = nil
        actionRead?.cancel()
        actionRead = nil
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
        case .moveChoice:
            guard frame.window.id == intent.node.surface, let anchor = intent.keyboardAnchor,
                  let focused = LiveScreenNavigation.focusedChoice(in: nodes, following: anchor),
                  focused.observation.keyboardChoiceIndex != intent.node.observation.keyboardChoiceIndex else {
                expireIntent()
                return
            }
            completeKeyboardAction(anchor)
        case .activate where intent.node.observation.keyboardChoiceUsesSpace && intent.node.isKeyboardChoice
            && intent.node.state.isFocused == true:
            guard frame.window.id == intent.node.surface, let current, current.isKeyboardChoice,
                  current.observation.keyboardChoiceUsesSpace, current.state.isFocused == true,
                  current.observation.keyboardChoiceIndex == intent.node.observation.keyboardChoiceIndex,
                  let before = intent.node.state.isChecked, let after = current.state.isChecked, before != after else {
                expireIntent()
                return
            }
            completeAction()
        case .activate where intent.keyboardAnchor != nil:
            guard frame.window.id == intent.node.surface, let anchor = intent.keyboardAnchor,
                  LiveScreenNavigation.focusedChoice(in: nodes, following: anchor) != nil else {
                expireIntent()
                return
            }
            completeKeyboardAction(anchor)
        case .select(extend: true), .extendSelectionWithControl:
            let remaining = intent.selectionBefore.subtracting([intent.node.id])
            let selected = current.map { selectedSiblings(of: $0) } ?? []
            if let current, LiveScreenActionConfirmation.extensionObserved(before: intent.node.state, after: current.state),
               remaining.isSubset(of: selected) {
                if let parent = current.parentID, selected.count >= 2 {
                    confirmedMultiSelect.insert(parent)
                    if intent.kind == .extendSelectionWithControl { controlSelectionGroups.insert(parent) }
                }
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

    private func completeKeyboardAction(_ anchor: LiveScreenNavigation.KeyboardChoiceAnchor) {
        // A frame can publish before the key dispatch returns and records its timestamp.
        if navigation.currentID == anchor.origin.id {
            navigation.didPublish(previous: [anchor.group, anchor.origin], keeping: anchor)
        }
        completeAction()
    }

    private func releaseKeyboardAnchor(_ anchor: LiveScreenNavigation.KeyboardChoiceAnchor?) {
        guard let anchor, navigation.currentID == anchor.origin.id else { return }
        navigation.didPublish(previous: [anchor.group, anchor.origin])
    }

    private func expireIntent() {
        guard let intent = actionIntent, let sentAt = intent.sentAt, sentAt.duration(to: .now) >= .seconds(2) else { return }
        actionIntent = nil
        releaseKeyboardAnchor(intent.keyboardAnchor)
        if popupOpenerID == intent.node.id && !popupShown { clearPopup(); publish() }
        let leftChoices = intent.keyboardAnchor?.isActivation == true
            && publishedFrames[intent.node.surface].map { $0.receivedAt >= sentAt } == true
            && !nodes.contains { $0.surface == intent.node.surface && $0.isKeyboardChoice }
        if intent.kind == .edit {
            Speech.speakMessage(String(localized: "Could not verify focus in this text field.", comment: "Spoken message"))
        } else if !leftChoices {
            Speech.speakMessage(String(localized: "Could not confirm a change to this control.", comment: "Spoken message"))
        }
        trace(leftChoices ? .effectObserved : .effectUnobserved)
        completeAction(effectObserved: false)
    }

    private func actionUnavailable() {
        Speech.speakMessage(String(localized: "The control is no longer available for this action.", comment: "Spoken message"))
    }
}
