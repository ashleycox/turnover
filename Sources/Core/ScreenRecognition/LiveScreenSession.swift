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
    private var popupOpener: LiveScreenNode? {
        guard let id = popupOpenerID else { return nil }
        return nodes.first { $0.id == id } ?? (actionIntent?.node).flatMap { $0.id == id ? $0 : nil }
    }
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
    private var latestFrames: [CGWindowID: LiveScreenFrame] = [:]
    private var pendingFrames: [CGWindowID: LiveScreenFrame] = [:]
    private var publishedFrames: [CGWindowID: LiveScreenFrame] = [:]
    private var recognized: [CGWindowID: [LiveScreenTree.Candidate]] = [:]
    private var previousVisual: [CGWindowID: [LiveScreenObservation]] = [:]
    private var paneDivision: LiveScreenPaneLayout.Division?
    private var initialNativeRead: Task<Void, Never>?
    private var announcesStart = true
    private var analysis: Task<Void, Never>?
    private var geometryRefresh: Task<Void, Never>?
    private var geometryChecked: LiveScreenWindow?
    private var detailTask: Task<Void, Never>?
    private var numericPreparation: Task<Void, Never>?
    private var pendingDetail: Detail?
    private var detailed: Detail?
    private var captionRequestedAt: ContinuousClock.Instant?
    private var detailStartedAt: ContinuousClock.Instant?
    private var actionTask: Task<Void, Never>?
    private var actionRead: Task<Void, Never>?
    private var applicationFocusRead: Task<Void, Never>?
    private var applicationFocusOutline: ApplicationFocusOutline?
    private var verifiedCheckboxes: [CGWindowID: VerifiedCheckbox] = [:]
    private var tooltipAnchor: LiveScreenNode?
    private let iconHints = LiveScreenIconHints()
    private var tooltipNames: [TooltipName] = []
    private var tooltipFailures: [UInt64: ContinuousClock.Instant] = [:]
    private var scheduledTooltip: Task<Void, Never>?
    private var scheduledTooltipToken: UUID?
    private var tooltipProbeToken: UUID?
    private var interruptTooltip: (() -> Void)?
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
        var requestedDetail = false
    }

    private struct Intent {
        let kind: LiveScreenAction
        let node: LiveScreenNode
        let position: LiveScreenNavigation.ActionPosition
        let openingPopup: Bool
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
        cancelTooltipProbe()
        iconHints.reset()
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
        latestFrames.removeAll()
        pendingFrames.removeAll()
        publishedFrames.removeAll()
        recognized.removeAll()
        previousVisual.removeAll()
        paneDivision = nil
        initialNativeRead?.cancel()
        initialNativeRead = nil
        analysis?.cancel()
        analysis = nil
        geometryRefresh?.cancel()
        geometryRefresh = nil
        geometryChecked = nil
        detailTask?.cancel()
        detailTask = nil
        numericPreparation?.cancel()
        numericPreparation = nil
        pendingDetail = nil
        detailed = nil
        detailStartedAt = nil
        captionRequestedAt = nil
        actionTask?.cancel()
        actionTask = nil
        actionRead?.cancel()
        actionRead = nil
        cancelApplicationFocus()
        verifiedCheckboxes.removeAll()
        tooltipAnchor = nil
        tooltipNames.removeAll()
        tooltipFailures.removeAll()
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
              latestFrames[frame.window.id].map({ $0.receivedAt < frame.receivedAt }) != false else { return }
        latestFrames[frame.window.id] = frame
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
        let anchor = popupOpener?.observation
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
        let readPanes = isPrimary && popupOpenerID == nil && patch == nil &&
            (!unchanged || !frame.dirty.isEmpty || paneDivision == nil)
        let previousToggles = unchanged ? previousVisual[frame.window.id, default: []]
            .compactMap(LiveScreenDetection.ToggleReference.init) : []
        let visibleList = previousFrame?.window == frame.window && anchor == nil ? readingList(on: frame.window.id) : nil
        let editor = isPrimary ? (editingID.flatMap { id in nodes.first { $0.id == id } }
            ?? (actionIntent?.kind == .edit && actionIntent?.sentAt != nil ? actionIntent?.node : nil)) : nil
        let active = anchor == nil ? (editor ?? actionIntent.flatMap { intent in
            guard let sent = intent.sentAt, sent <= frame.receivedAt, intent.node.surface == frame.window.id else { return nil }
            return intent.node
        }) : nil
        let findDetail = isPrimary && patch == nil && anchor == nil && detailTask == nil && editingID == nil &&
            actionIntent == nil && (detailStartedAt.map { $0.duration(to: .now) >= .seconds(1) } ?? true)
        let detail = isPrimary && unchanged ? detailed : nil
        let checkbox = verifiedCheckboxes[frame.window.id]
        let nativeRevision = self.nativeRevision
        if includeAX { refreshAX = false; nativeReadAt = .now }
        analysis = Task { [weak self] in
            let result = await Self.analyse(frame, popupAnchor: anchor, patch: patch,
                                            native: includeAX ? nil : (isPrimary ? previousAX : []),
                                            previousToggles: previousToggles, detail: detail, checkbox: checkbox,
                                            visibleList: visibleList, findDetail: findDetail, readPanes: readPanes,
                                            editor: editor, tracked: active?.observation)
            guard let self, !Task.isCancelled, cycle == self.generation else { return }
            self.analysis = nil
            if !self.privateScreen, NSWorkspace.shared.frontmostApplication?.processIdentifier == frame.window.pid,
               frame.window.id == self.primary?.id || frame.window.id == self.overlay?.id,
               self.verifiedCheckboxes[frame.window.id].map({ $0.frame.receivedAt <= frame.receivedAt }) != false,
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
                    if readPanes || !unchanged { self.paneDivision = result.panes }
                }
                let local = self.verifiedCheckboxes[frame.window.id].flatMap { verified in
                    verified.frame.receivedAt == frame.receivedAt ? verified.observation : nil
                }
                let visual = local.map { VerifiedCheckbox.merge($0, into: result.visual) } ?? result.visual
                self.recognized[frame.window.id] = newerNative || local != nil
                    ? LiveScreenNative.merge(visual, with: isPrimary ? self.lastNative : [], surface: frame.window.id)
                    : result.nodes
                self.previousVisual[frame.window.id] = visual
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
                self.confirm(from: frame, focusedEditor: newerNative ? nil : result.focusedEditor)
                if findDetail, self.detailTask == nil {
                    self.startDetail(of: frame, areas: result.detailAreas, rows: result.controlRows,
                                     changes: unchanged && consecutive ? frame.dirty : [], existing: visual,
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

    private nonisolated struct VerifiedCheckbox: Sendable {
        let id: UInt64
        let frame: LiveScreenFrame
        let observation: LiveScreenObservation

        func read(in fresh: LiveScreenFrame) -> LiveScreenObservation? {
            guard let evidence = LiveScreenCheckboxChange.Evidence(frame: frame, observation: observation),
                  let checked = evidence.visibleMark(in: fresh) else { return nil }
            var freshObservation = observation
            freshObservation.state.isChecked = checked
            return freshObservation
        }

        static func merge(_ verified: LiveScreenObservation, into items: [LiveScreenObservation]) -> [LiveScreenObservation] {
            guard let hit = verified.hitRect else { return items }
            // OCR can lose a caption completely when its focus outline appears. The old reading place
            // survives only when the new image independently supplies its caption, chrome and mark.
            let others = items.filter { item in
                guard let current = item.hitRect, item.role == .checkBox else { return true }
                return !LiveScreenGeometry.near(hit, current, within: 2)
            }
            return LiveScreenDetail.merge(others, adding: [verified])
        }
    }

    private nonisolated struct VisibleList: Sendable {
        let group: LiveScreenObservation
        let rows: [LiveScreenObservation]

        func recover(in frame: LiveScreenFrame, from observations: [LiveScreenObservation]) -> [LiveScreenObservation] {
            LiveScreenListRows.recover(group, rows: rows, in: observations, image: frame.image, frame: frame.imageBounds)
        }
    }

    private func readingList(on window: CGWindowID) -> VisibleList? {
        let cursor = actionIntent?.node.id ?? navigation.currentID
        guard let current = nodes.first(where: { $0.id == cursor && $0.surface == window }),
              let group = nodes.first(where: {
                  $0.id == (current.role == .list ? current.id : current.parentID) && $0.role == .list &&
                      $0.surface == window && $0.native == nil
              }) else { return nil }
        let rows = nodes.filter { $0.parentID == group.id && $0.role == .listItem && $0.surface == window && $0.native == nil }
        guard (3...12).contains(rows.count),
              rows.allSatisfy({ $0.observation.hitRect != nil && !$0.isKeyboardChoice }) else { return nil }
        return VisibleList(group: group.observation, rows: rows.map(\.observation))
    }

    private nonisolated struct Detail: Sendable {
        let frame: LiveScreenFrame
        let observations: [LiveScreenObservation]
        var nearbyID: UInt64?
        var captions: [LiveScreenVisualCaptions.Correction] = []

        func verifiedCaptions(in fresh: LiveScreenFrame, protected: [CGRect]) -> [LiveScreenVisualCaptions.Correction] {
            captions.filter { reading in
                !protected.contains(where: { $0.intersects(reading.area) })
                    && LiveScreenVisualCaptions.unchanged(reading.area, from: frame, to: fresh)
            }
        }

        func verified(in fresh: LiveScreenFrame) -> [LiveScreenObservation] {
            observations.filter { item in
                let numeric = LiveScreenDetail.isNumericReading(item)
                let reading = numeric || item.visualCandidateRole != nil
                guard let hit = item.hitRect ?? (reading ? item.evidenceRect : nil),
                      !hit.isEmpty else { return false }
                let evidence = (item.evidenceRect ?? item.bounds).union(hit).intersection(frame.window.bounds)
                return frame.matches(fresh, in: hit) && (evidence == hit || frame.matches(fresh, in: evidence)) &&
                    (!numeric || frame.matches(fresh, in: item.bounds))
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
            // Keep the capture's sampling grid. A second image of the window can
            // alias small marks differently even when the layout did not change.
            let source = frame
            guard let self, !Task.isCancelled, cycle == self.generation else { return }
            defer {
                if cycle == self.generation, !Task.isCancelled { self.detailTask = nil }
            }
            guard self.isCurrentWindow, self.primary == frame.window, self.popupOpenerID == nil,
                  nearbyID == nil || self.navigation.currentID == nearbyID else { return }
            let region = nearbyID == nil ? nil : areas.first.flatMap { source.cropWithBounds($0) }
            let modelImage = region?.image ?? source.image
            let modelFrame = region?.bounds ?? source.imageBounds
            let modelPlan = region == nil ? plan : LiveScreenDetailPlan(frame: modelFrame, suggested: [modelFrame])
            // Tile inference runs beside the local Vision scan. Wait for visual evidence before fusing its proposals.
            async let guidance = LiveScreenControlFusion.guide(using: self.controlDetector, image: modelImage,
                                                                frame: modelFrame, plan: modelPlan)
            let found = await Self.recoverDetail(of: source, areas: plan.local, previousToggles: previousToggles)
            guard !Task.isCancelled, cycle == self.generation, self.primary == frame.window,
                  nearbyID == nil || self.navigation.currentID == nearbyID else { return }
            if !found.isEmpty {
                self.pendingDetail = Detail(frame: source, observations: found, nearbyID: nearbyID)
                self.analyseNext()
            }
            let visual = LiveScreenDetail.merge(existing, adding: found)
            async let numeric = LiveScreenNumericFields.reread(modelImage, frame: modelFrame, existing: visual) {
                [weak self] preparation in
                onMain { self?.refreshAfterNumericPreparation(preparation, cycle: cycle) }
            }
            let guided = await LiveScreenControlFusion.reread(await guidance, image: modelImage,
                                                               frame: modelFrame, existing: visual,
                                                               previousToggles: previousToggles)
            let quantities = await numeric
            guard !Task.isCancelled, cycle == self.generation, self.primary == frame.window,
                  self.isCurrentWindow, nearbyID == nil || self.navigation.currentID == nearbyID else { return }
            let observations = LiveScreenDetail.merge(found, adding: quantities + guided)
            if !observations.isEmpty {
                self.pendingDetail = Detail(frame: source, observations: observations, nearbyID: nearbyID)
                self.analyseNext()
            }
            guard self.captionRequestedAt != source.receivedAt, !self.privateScreen,
                  self.editingID == nil, self.actionIntent == nil, self.popupOpenerID == nil,
                  self.publishedFrames[source.window.id]?.receivedAt == source.receivedAt else { return }
            let targets = self.nodes.flatMap { node -> [LiveScreenVisualCaptions.Target] in
                guard node.native == nil, node.surface == source.window.id else { return [] }
                return LiveScreenVisualCaptions.targets(id: node.id, for: node.observation)
            }
            guard !targets.isEmpty, !Speech.typingIntoSecretField, API.focusObject?.role != .passwordEdit else { return }
            let protected = Self.secureAreas(in: self.nodes.map(\.observation) + self.lastNative.map(\.observation) + visual)
            self.captionRequestedAt = source.receivedAt
            let captions = await LiveScreenVisualCaptions.reread(source.image, frame: source.imageBounds,
                                                                 targets: targets, protected: protected) {
                [weak self] preparation in
                onMain { self?.refreshAfterNumericPreparation(preparation, cycle: cycle) }
            }
            guard !captions.isEmpty, !Task.isCancelled, cycle == self.generation,
                  self.primary == source.window, self.isCurrentWindow, !self.privateScreen,
                  self.editingID == nil, self.actionIntent == nil, self.popupOpenerID == nil,
                  !Speech.typingIntoSecretField, API.focusObject?.role != .passwordEdit,
                  nearbyID == nil || self.navigation.currentID == nearbyID else { return }
            let pending = self.pendingDetail?.frame.receivedAt == source.receivedAt ? self.pendingDetail?.observations ?? [] : []
            self.pendingDetail = Detail(frame: source, observations: pending, nearbyID: nearbyID, captions: captions)
            self.analyseNext()
        }
    }

    private func refreshAfterNumericPreparation(_ preparation: Task<Bool, Never>, cycle: Int) {
        guard cycle == generation, numericPreparation == nil else { return }
        // A stationary window may never deliver another changed frame after Vision becomes ready.
        numericPreparation = Task { [weak self] in
            guard await preparation.value, !Task.isCancelled, let self, cycle == self.generation,
                  self.isCurrentWindow, let window = self.primary,
                  let fresh = try? await LiveScreenCapture.snapshot(of: window), !Task.isCancelled,
                  cycle == self.generation, self.primary == window, self.isCurrentWindow else { return }
            self.detailStartedAt = nil
            self.captionRequestedAt = nil
            self.refreshAX = true
            self.receive(fresh)
        }
    }

    private func applyDetail(_ found: Detail, to current: LiveScreenFrame) {
        let cycle = generation
        let existing = detailed
        let previous = previousVisual[current.window.id, default: []]
        let previousNative = lastNative
        let nativeRevision = self.nativeRevision
        let newest = latestFrames[current.window.id] ?? current
        analysis = Task { [weak self] in
            let (verified, native, enrichedVisual, captionReadings) = await Self.verifyDetail(
                found, previous: existing, observations: previous, native: previousNative, in: current, newest: newest)

            guard let self, !Task.isCancelled, cycle == self.generation else { return }
            self.analysis = nil
            let confirmed = self.latestFrames[current.window.id].flatMap { latest -> [LiveScreenObservation]? in
                guard latest.receivedAt > current.receivedAt else { return nil }
                return verified.filter { item in
                    guard LiveScreenDetail.isNumericReading(item), let evidence = item.evidenceRect else { return true }
                    return current.matches(latest, in: item.bounds) && current.matches(latest, in: evidence)
                }
            } ?? verified
            let newestIsCurrent = self.latestFrames[current.window.id]?.receivedAt ?? current.receivedAt
            let captions: [LiveScreenVisualCaptions.Correction]
            if !captionReadings.isEmpty, newestIsCurrent == newest.receivedAt, !self.privateScreen,
               !Speech.typingIntoSecretField, API.focusObject?.role != .passwordEdit {
                let protected = Self.secureAreas(in: self.nodes.map(\.observation) + self.lastNative.map(\.observation))
                captions = captionReadings.filter { candidate in
                    !protected.contains(where: { $0.intersects(candidate.area) }) && self.nodes.contains {
                        $0.id == candidate.target.id && $0.native == nil && $0.surface == current.window.id
                    }
                }
            } else { captions = [] }
            if !confirmed.isEmpty || !captions.isEmpty, self.isCurrentWindow, self.primary == current.window,
               found.nearbyID == nil || found.nearbyID == self.navigation.currentID,
               self.popupOpenerID == nil, self.actionIntent == nil, self.editingID == nil,
               self.verifiedCheckboxes[current.window.id].map({ $0.frame.receivedAt <= current.receivedAt }) != false,
               let recent = self.previousVisual[current.window.id] {
                self.detailed = Detail(frame: current, observations: confirmed, captions: captions)
                let merged = recent == previous && confirmed.count == verified.count ? enrichedVisual :
                    LiveScreenDetail.merge(recent, adding: confirmed)
                let visual = Self.withCaptions(captions, on: merged)
                // An application key can publish newer native focus while pixel checks are in flight.
                let refreshedNative = self.nativeRevision == nativeRevision ? native : self.lastNative
                if visual != recent || refreshedNative.count != self.lastNative.count {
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

    @concurrent nonisolated private static func verifyDetail(_ detail: Detail, previous: Detail?, observations: [LiveScreenObservation],
                                                              native: [LiveScreenNative.Element], in frame: LiveScreenFrame,
                                                              newest: LiveScreenFrame) async
        -> ([LiveScreenObservation], [LiveScreenNative.Element], [LiveScreenObservation], [LiveScreenVisualCaptions.Correction]) {
        let verified = LiveScreenDetail.merge(previous?.verified(in: frame) ?? [], adding: detail.verified(in: frame))
        let enriched = LiveScreenNative.supplement(native, candidates: verified, pid: frame.window.pid, frame: frame.window.bounds)
        let merged = LiveScreenDetail.merge(observations, adding: verified)
        let visual = LiveScreenDetection.recognizingMenu(in: merged, image: frame.image, frame: frame.imageBounds)
        let protected = secureAreas(in: visual + enriched.map(\.observation))
        let existing = previous?.verifiedCaptions(in: frame, protected: protected) ?? []
        let new = detail.verifiedCaptions(in: frame, protected: protected)
        let captions = (existing.filter { entry in
            !new.contains { $0.target.id == entry.target.id && $0.target.component == entry.target.component }
        } + new)
            .filter { LiveScreenVisualCaptions.unchanged($0.area, from: frame, to: newest) }
        return (verified, enriched, visual, captions)
    }

    private nonisolated static func secureAreas(in observations: [LiveScreenObservation]) -> [CGRect] {
        observations.filter { $0.role == .passwordEdit }.map(\.bounds)
    }

    private nonisolated static func withCaptions(_ captions: [LiveScreenVisualCaptions.Correction],
                                                  on observations: [LiveScreenObservation]) -> [LiveScreenObservation] {
        guard !captions.isEmpty else { return observations }
        var result = observations
        for reading in captions {
            let matches = result.indices.filter { reading.observed(as: result[$0]) != nil }
            if matches.count == 1, let index = matches.first, let row = reading.observed(as: result[index]) {
                result[index] = row
            }
        }
        return result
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

    @concurrent nonisolated private static func analyse(_ frame: LiveScreenFrame, popupAnchor: LiveScreenObservation?, patch: Patch?,
                                                        native cached: [LiveScreenNative.Element]?,
                                                        previousToggles: [LiveScreenDetection.ToggleReference],
                                                        detail: Detail?, checkbox: VerifiedCheckbox?,
                                                        visibleList: VisibleList?, findDetail: Bool, readPanes: Bool,
                                                        editor: LiveScreenNode?, tracked: LiveScreenObservation?) async
        -> (nodes: [LiveScreenTree.Candidate], native: [LiveScreenNative.Element], visual: [LiveScreenObservation],
            detailAreas: [CGRect], controlRows: [CGRect], panes: LiveScreenPaneLayout.Division?, focusedEditor: UInt64?) {
        async let recognition = detect(frame, popupAnchor: popupAnchor, patch: patch,
                                       previousToggles: previousToggles, findDetail: findDetail)
        var native = cached ?? LiveScreenNative.read(pid: frame.window.pid, in: frame.window.bounds)
        var focusedEditor: UInt64?
        if cached == nil, let editor,
           let focused = LiveScreenNative.focusedLeaf(pid: frame.window.pid, in: frame.window.bounds) {
            if LiveScreenNative.isFocusedEditor(focused, for: editor) { focusedEditor = editor.id }
            // An AX setter can accept the request while focus remains elsewhere. Even a different
            // focused element provides fresher state than the individual focus flags in the walk.
            native = LiveScreenNative.markFocused(focused, among: native)
        }
        let scan = await recognition
        let verified = detail?.verified(in: frame) ?? []
        var observations = visibleList?.recover(in: frame, from: scan.observations) ?? scan.observations
        if let tracked, let refreshed = LiveScreenDetection.refreshControl(tracked, in: frame), let hit = refreshed.hitRect {
            let tolerance = 3 * refreshed.measurementScale
            if let index = observations.firstIndex(where: { item in
                item.role == refreshed.role && item.hitRect.map { LiveScreenGeometry.near($0, hit, within: tolerance) } == true
                    && item.label.compare(refreshed.label, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }) {
                if observations[index].state.isEnabled != false { observations[index] = refreshed }
            } else {
                observations = LiveScreenDetail.merge(observations, adding: [refreshed])
            }
        }
        let merged = LiveScreenDetail.merge(observations, adding: verified)
        let scanned = popupAnchor == nil && !verified.isEmpty
            ? LiveScreenDetection.recognizingMenu(in: merged, image: frame.image, frame: frame.imageBounds) : merged
        let raw = checkbox?.read(in: frame).map { VerifiedCheckbox.merge($0, into: scanned) } ?? scanned
        let enriched = cached ?? LiveScreenNative.supplement(native, candidates: verified, pid: frame.window.pid, frame: frame.window.bounds)
        let visual: [LiveScreenObservation]
        if let detail, !detail.captions.isEmpty {
            let protected = secureAreas(in: raw + enriched.map(\.observation))
            visual = withCaptions(detail.verifiedCaptions(in: frame, protected: protected), on: raw)
        } else { visual = raw }
        let panes = readPanes ? LiveScreenPaneLayout.division(in: frame.image, frame: frame.imageBounds, observations: visual) : nil
        return (LiveScreenNative.merge(visual, with: enriched, surface: frame.window.id), enriched, visual,
                scan.detailAreas, scan.controlRows, panes, focusedEditor)
    }

    @concurrent nonisolated private static func detect(_ frame: LiveScreenFrame, popupAnchor: LiveScreenObservation?, patch: Patch?,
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
        if let popupAnchor, popupAnchor.measurementScale != 1 {
            return LiveScreenDetection.scanPopup(frame.image, frame: frame.imageBounds, anchor: popupAnchor.bounds,
                                                 measurementScale: popupAnchor.measurementScale)
        }
        return LiveScreenDetection.scan(frame.image, frame: frame.imageBounds, popupAnchor: popupAnchor?.bounds,
                                        previousToggles: previousToggles, findDetail: findDetail, contourScope: .window)
    }

    private func publish(displacement: CGPoint = .zero, resize: LiveScreenTree.Resize? = nil) {
        guard let main = primary else { return }
        let old = nodes
        var candidates = recognized[main.id] ?? []
        if let focus = visibleApplicationOutline(on: main) {
            candidates.append(.init(observation: focus, surface: main.id))
        }
        let hovering: LiveScreenNode?
        if let intent = actionIntent, actionTask != nil, intent.kind == .activate,
           intent.node.role == .image, intent.node.observation.visualCandidateRole == .button,
           intent.node.surface == main.id, intent.node.id == navigation.currentID {
            hovering = intent.node
        } else if let tooltipAnchor, tooltipAnchor.surface == main.id, tooltipAnchor.id == navigation.currentID,
                  resize == nil, displacement == .zero {
            var observation = tooltipAnchor.observation
            observation.allowsVisualVerification = false
            hovering = .init(id: tooltipAnchor.id, parentID: tooltipAnchor.parentID, observation: observation,
                             native: nil, surface: tooltipAnchor.surface)
        } else {
            hovering = nil
        }
        if let anchor = hovering {
            // A hover repaint can change a glyph into a bordered button. Keep the current reading place
            // while the press or tooltip request verifies the pixels independently.
            candidates.removeAll { candidate in
                let box = candidate.observation.bounds
                return [.image, .button].contains(candidate.observation.role) &&
                    anchor.bounds.contains(CGPoint(x: box.midX, y: box.midY)) &&
                    box.width <= anchor.bounds.width * 1.7 && box.height <= anchor.bounds.height * 1.7
            }
            candidates.append(.init(observation: anchor.observation, native: nil, surface: anchor.surface))
        }
        if let watch = activationWatch, watch.node.id == navigation.currentID, watch.node.surface == main.id,
           watch.node.observation.visualCandidateRole == .button, resize == nil, displacement == .zero,
           !candidates.contains(where: { candidate in
               candidate.surface == main.id && LiveScreenTree.redrewGlyph(watch.node.observation, as: candidate.observation)
           }) {
            // A fast pass can omit a detail-only icon as the app redraws. Keep its reading place
            // while a fresh detail scan runs. A placeholder does not carry input evidence.
            var anchor = watch.node.observation
            anchor.allowsVisualVerification = false
            candidates.append(.init(observation: anchor, surface: main.id))
        }
        if let opener = popupOpener, opener.surface == main.id {
            let overlayNodes = overlay.flatMap { recognized[$0.id] } ?? []
            var openerIndex = candidates.firstIndex {
                $0.surface == opener.surface && $0.observation.role == opener.role && $0.observation.bounds.intersects(opener.bounds)
            }
            if openerIndex == nil, overlayNodes.contains(where: { [.menu, .popupMenu].contains($0.observation.role) }),
               overlayNodes.contains(where: { [.menuItem, .checkMenuItem, .radioMenuItem].contains($0.observation.role) }) {
                // An independently captured menu can cover or redraw its opener. Retain a reading anchor with no hit region.
                var anchor = opener.observation
                anchor.hitRect = nil
                anchor.state.isExpanded = true
                openerIndex = candidates.count
                candidates.append(.init(observation: anchor, surface: main.id))
            }
            if let index = openerIndex {
                if candidates[index].observation.state.isExpanded == true, candidates[index].observation.label.isEmpty,
                   candidates[index].observation.hitRect == nil {
                    candidates[index].observation.label = opener.label
                    candidates[index].observation.value = opener.value
                }
                let openerKey = candidates[index].observation.key ?? "live-popup-opener"
                candidates[index].observation.key = openerKey
                candidates += overlayNodes
                let menuIndices = candidates.indices.filter { [.popupMenu, .menu].contains(candidates[$0].observation.role) }
                for menu in menuIndices { candidates[menu].observation.parentKey = openerKey }
                if candidates.contains(where: { [.menuItem, .checkMenuItem, .radioMenuItem].contains($0.observation.role) }) {
                    popupShown = true
                    candidates[index].observation.state.isExpanded = true
                }
            }
        }
        if popupOpenerID == nil {
            LiveScreenPaneLayout.group(&candidates, by: paneDivision, surface: main.id)
        }
        nodes = LiveScreenTree.update(old, with: LiveScreenPaneLayout.ordered(candidates), displacement: displacement,
                                      resize: resize, nextID: &nextID)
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
              let region = LiveScreenInspection.nearby(node.bounds, in: frame.imageBounds,
                                                       includingIconContext: node.observation.visualCandidateRole == .button) else { return false }
        detailTask?.cancel()
        pendingDetail = nil
        let existing = previousVisual[primary.id, default: []]
        startDetail(of: frame, areas: [region], rows: [], changes: [], existing: existing,
                    previousToggles: existing.compactMap(LiveScreenDetection.ToggleReference.init), nearbyID: id)
        return true
    }

    func refreshRedrawnIcon(_ id: UInt64) -> Bool {
        guard let watch = activationWatch, watch.node.id == id, watch.node.observation.visualCandidateRole == .button,
              nodes.contains(where: { $0.id == id && !$0.observation.allowsVisualVerification }) else { return false }
        guard watch.requestedDetail || scanNearby(id: id) else { return false }
        // A replacement glyph can occupy the same spot. Keep the reading place through the redraw
        // and wait for an explicit press on the new observation.
        activationWatch?.requestedDetail = true
        return true
    }

    private nonisolated enum ApplicationFocusCue: Sendable {
        case native(LiveScreenNative.Element)
        case visual(UInt64?, LiveScreenFrame)
    }

    private struct ApplicationFocusOutline {
        static let key = "visual-application-focus"
        let observation: LiveScreenObservation
        let window: LiveScreenWindow
        let capturedAt: ContinuousClock.Instant
        let appearance: LiveScreenFrame.Appearance
    }

    func cancelApplicationFocus(keepOutline: Bool = false) {
        applicationFocusRead?.cancel()
        applicationFocusRead = nil
        if !keepOutline { applicationFocusOutline = nil }
    }

    func sendApplicationKey(_ gesture: KeyboardGesture, transient: Bool = false) {
        guard (navigation.usesApplicationKeyboard || transient), actionTask == nil, KeyboardGesture.poster != nil,
              let main = primary,
              ready(window: main, target: overlay?.id ?? main.id, windows: LiveScreenWindow.onScreen()) else { return }
        // OCR can still be reading an earlier focus state when the app receives the next Tab.
        // Compare against the newest captured image without delaying delivery of the user's key.
        let before = latestFrames[overlay?.id ?? main.id]
        let tabPointer = gesture.keyName == "tab" ? CGEvent(source: nil)?.location : nil
        bookmarks.removeAll { $0.window.id == main.id }
        queuedAction = nil
        stopWatchingActivation()
        if actionIntent != nil { completeAction(effectObserved: false) }
        gesture.send()
        refreshApplicationFocus(before: before, reason: transient ? .transientKey : .follow, tabPointer: tabPointer)
    }

    enum ApplicationFocusRead { case follow, transientKey, query }

    func refreshApplicationFocus(before previous: LiveScreenFrame? = nil, reason: ApplicationFocusRead = .follow,
                                 tabPointer: CGPoint? = nil) {
        guard (navigation.usesApplicationKeyboard || reason != .follow), isCurrentWindow, let main = primary else { return }
        cancelApplicationFocus(keepOutline: true)
        let window = overlay ?? main
        let before = reason == .query ? nil : (previous ?? publishedFrames[window.id])
        let cycle = generation
        let oldCursor = navigation.currentID
        let targets = nodes.filter { node in
            node.surface == window.id && node.state.isEnabled != false &&
                (node.canActivate || node.observation.visualCandidateRole != nil || node.role == .editableText)
        }
        applicationFocusRead = Task(priority: .userInitiated) { [weak self] in
            var firstOutline: CGRect?
            let delays = tabPointer != nil ? [80, 115, 145] : [80, 155]
            for delay in reason == .query ? [0] : delays {
                try? await Task.sleep(for: .milliseconds(delay))
                guard let self, self.applicationFocusIsCurrent(main: main, window: window, cycle: cycle, cursor: oldCursor,
                                                              reason: reason)
                else { return }
                let found = await Self.applicationFocus(in: window, before: before, candidates: targets, lookForOutline: tabPointer != nil)
                guard self.applicationFocusIsCurrent(main: main, window: window, cycle: cycle, cursor: oldCursor,
                                                     reason: reason) else { return }
                let id: UInt64?
                switch found {
                case .native(let focused):
                    id = self.publishApplicationFocus(focused, on: window)
                case .visual(let target, let fresh):
                    if let target, self.visibleFocusStillMatches(target, among: targets),
                       self.navigation.followApplicationFocus(target, repeatReport: false) {
                        self.applicationFocusOutline = nil
                        return
                    }
                    guard let before, let tabPointer, window.id == main.id,
                          Self.pointerStayed(at: tabPointer), !IsSecureEventInputEnabled(),
                          let rect = await Self.applicationOutline(before: before, after: fresh),
                          self.applicationFocusIsCurrent(main: main, window: window, cycle: cycle, cursor: oldCursor, reason: reason),
                          Self.pointerStayed(at: tabPointer), !rect.insetBy(dx: -3, dy: -3).contains(tabPointer) else {
                        firstOutline = nil
                        continue
                    }
                    guard firstOutline.map({ LiveScreenGeometry.near($0, rect, within: 3) }) == true else {
                        firstOutline = rect
                        continue
                    }
                    let label = await Self.readApplicationOutline(rect, before: before, after: fresh)
                    guard self.applicationFocusIsCurrent(main: main, window: window, cycle: cycle, cursor: oldCursor, reason: reason),
                          Self.pointerStayed(at: tabPointer), !IsSecureEventInputEnabled() else { return }
                    id = self.publishApplicationOutline(rect, label: label, frame: fresh)
                case nil: id = nil
                }
                if let id, self.navigation.followApplicationFocus(id, repeatReport: reason == .query) { return }
            }
            if reason == .query {
                if let self, self.visibleApplicationOutline(on: main) != nil,
                   let focus = self.nodes.first(where: { $0.observation.key == ApplicationFocusOutline.key }),
                   self.navigation.followApplicationFocus(focus.id, repeatReport: true) { return }
                Speech.speakMessage(String(localized: "no focus", comment: "Spoken message"))
            }
        }
    }

    private func applicationFocusIsCurrent(main: LiveScreenWindow, window: LiveScreenWindow, cycle: Int,
                                           cursor: UInt64?, reason: ApplicationFocusRead) -> Bool {
        let formerVanished = cursor.map { id in !nodes.contains { $0.id == id } } ?? false
        return !Task.isCancelled && generation == cycle && primary == main && (navigation.usesApplicationKeyboard || reason != .follow) &&
            (navigation.currentID == cursor || (reason != .query && formerVanished)) &&
            ready(window: main, target: window.id, windows: LiveScreenWindow.onScreen())
    }

    private func publishApplicationFocus(_ focused: LiveScreenNative.Element, on window: LiveScreenWindow) -> UInt64? {
        applicationFocusOutline = nil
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
                                                                 candidates: [LiveScreenNode], lookForOutline: Bool) async -> ApplicationFocusCue? {
        if let focused = LiveScreenNative.focusedLeaf(pid: window.pid, in: window.bounds) { return .native(focused) }
        guard let before, before.window == window, (lookForOutline || !candidates.isEmpty), !Task.isCancelled,
              let fresh = try? await LiveScreenCapture.snapshot(of: window, matchingSize: before.pixelSize),
              fresh.window == window, fresh.receivedAt > before.receivedAt else { return nil }
        let limited = candidates.prefix(120)
        let indices = limited.map { $0.observation.hitRect ?? $0.bounds }
        let index = LiveScreenFocusEvidence.newlyFocused(in: indices, before: before.image, beforeBounds: before.imageBounds,
                                                         after: fresh.image, afterBounds: fresh.imageBounds)
        return .visual(index.map { limited[limited.startIndex + $0].id }, fresh)
    }

    private func visibleFocusStillMatches(_ id: UInt64, among targets: [LiveScreenNode]) -> Bool {
        guard let old = targets.first(where: { $0.id == id }),
              let item = nodes.first(where: { $0.id == id && $0.surface == old.surface }),
              item.role == old.role, item.label == old.label else { return false }
        let a = old.observation.hitRect ?? old.bounds
        let b = item.observation.hitRect ?? item.bounds
        let overlap = a.intersection(b)
        // A thick focus outline can move the drawn field edges several points at low density.
        return hypot(a.midX - b.midX, a.midY - b.midY) <= 3 && !overlap.isEmpty &&
            overlap.width * overlap.height >= max(a.width * a.height, b.width * b.height) * 0.75
    }

    private static func pointerStayed(at expected: CGPoint) -> Bool {
        guard let current = CGEvent(source: nil)?.location else { return false }
        return hypot(current.x - expected.x, current.y - expected.y) <= 3
    }

    @concurrent nonisolated private static func applicationOutline(before: LiveScreenFrame, after: LiveScreenFrame) async -> CGRect? {
        guard before.imageBounds == after.imageBounds else { return nil }
        return LiveScreenFocusEvidence.newOutline(before: before.image, after: after.image, frame: after.imageBounds)
    }

    @concurrent nonisolated private static func readApplicationOutline(_ rect: CGRect, before: LiveScreenFrame,
                                                                      after: LiveScreenFrame) async -> String? {
        func caption(in frame: LiveScreenFrame) -> String? {
            guard !Task.isCancelled, let crop = frame.cropWithBounds(rect),
                  let pixels = LiveScreenPixels(image: crop.image, frame: crop.bounds) else { return nil }
            // A short bitmap caption can lose its capital strokes when inset in proportion to the control height.
            let margin = max(1, pixels.sampleSpacing)
            let words = LiveScreenClassicText.read(in: rect.insetBy(dx: margin, dy: margin), pixels: pixels)
            guard words.count == 1, let text = words.first?.text, (2...100).contains(text.count),
                  text.contains(where: \.isLetter), !text.contains(where: "•●⦁".contains) else { return nil }
            return text
        }
        // Paint can outline the label itself, so corroborate it with the earlier frame at the same position.
        guard let name = caption(in: after), name == caption(in: before) else { return nil }
        return name
    }

    private func publishApplicationOutline(_ rect: CGRect, label: String?, frame: LiveScreenFrame) -> UInt64? {
        guard popupOpenerID == nil, let appearance = frame.appearance(in: rect),
              !nodes.contains(where: { $0.role == .passwordEdit && $0.bounds.intersects(rect) }) else { return nil }
        if let id = LiveScreenPaneLayout.activeDialog(in: nodes),
           nodes.first(where: { $0.id == id })?.bounds.contains(rect) != true { return nil }
        let name = label ?? String(localized: "Focused control", comment: "Visible keyboard focus with an unknown control type")
        let item = LiveScreenObservation(role: .unknown, label: name, bounds: rect,
                                         state: .init(isFocused: true), key: ApplicationFocusOutline.key,
                                         allowsVisualVerification: false)
        applicationFocusOutline = .init(observation: item, window: frame.window, capturedAt: frame.receivedAt, appearance: appearance)
        publish()
        return nodes.first { $0.observation.key == ApplicationFocusOutline.key }?.id
    }

    private func visibleApplicationOutline(on window: LiveScreenWindow) -> LiveScreenObservation? {
        guard let outline = applicationFocusOutline else { return nil }
        guard outline.window == window, popupOpenerID == nil, !IsSecureEventInputEnabled() else {
            applicationFocusOutline = nil
            return nil
        }
        if let frame = latestFrames[window.id], frame.receivedAt > outline.capturedAt,
           (frame.window != window || frame.appearance(in: outline.observation.bounds)?.resembles(outline.appearance) != true) {
            applicationFocusOutline = nil
            return nil
        }
        return outline.observation
    }

    package func describeIcon(id: UInt64) async -> String? {
        guard isCurrentWindow, navigation.currentID == id, editingID == nil,
              let node = nodes.first(where: { $0.id == id }), LiveScreenIconLabels.canDescribe(node.observation),
              let frame = publishedFrames[node.surface] else { return nil }
        if let description = knownIconHint(for: node) { return description }
        iconHints.cancel()
        let cycle = generation
        let window = frame.window, bounds = node.observation.glyphBounds ?? node.bounds
        guard let fresh = try? await LiveScreenCapture.snapshot(of: window, matchingSize: frame.pixelSize),
              generation == cycle, !Task.isCancelled, isCurrentWindow, navigation.currentID == id,
              await Self.sameRegion(frame, fresh, region: bounds),
              generation == cycle, !Task.isCancelled, isCurrentWindow, navigation.currentID == id,
              let crop = Self.iconCrop(bounds, in: fresh), let description = await LiveScreenIconLabels.label(for: crop),
              generation == cycle, !Task.isCancelled, isCurrentWindow, navigation.currentID == id,
              let latest = try? await LiveScreenCapture.snapshot(of: window, matchingSize: frame.pixelSize),
              await Self.sameRegion(fresh, latest, region: bounds), generation == cycle,
              !Task.isCancelled, isCurrentWindow, navigation.currentID == id,
              let main = primary, ready(window: main, target: node.surface, windows: LiveScreenWindow.onScreen()) else { return nil }
        iconHints.remember(description, for: node, in: latest)
        return description
    }

    private static func iconCrop(_ glyph: CGRect, in frame: LiveScreenFrame) -> CGImage? {
        let padding = min(glyph.width, glyph.height) * 0.13
        return frame.crop(glyph.insetBy(dx: -padding, dy: -padding).intersection(frame.imageBounds))
    }

    func cancelIconHint() { iconHints.cancel() }

    func knownIconHint(for item: LiveScreenNode) -> String? {
        guard item.displayLabel.isEmpty, let frame = latestFrames[item.surface] else { return nil }
        return iconHints.description(for: item, in: frame)
    }

    func scheduleIconHint(for item: LiveScreenNode) {
        guard item.displayLabel.isEmpty, item.observation.glyphBounds != nil,
              item.role == .button || item.observation.visualCandidateRole != nil,
              !TurnOverMenu.anyOpen.value, actionTask == nil, actionIntent == nil,
              let frame = latestFrames[item.surface], !iconHints.wasRead(item, in: frame), knownTooltipName(for: item) == nil else { return }
        let id = item.id, cycle = generation
        iconHints.schedule(id: id) { [weak self] in
            try? await Task.sleep(for: .milliseconds(410))
            guard let self, self.generation == cycle, let (target, start) = self.currentIconHintTarget(id),
                  let glyph = target.observation.glyphBounds,
                  LiveScreenIconLabels.canDescribe(target.observation),
                  let crop = Self.iconCrop(glyph, in: start) else { return }
            let description = await LiveScreenIconLabels.label(for: crop)
            guard self.generation == cycle, let (current, latest) = self.currentIconHintTarget(id),
                  let visible = current.observation.glyphBounds, LiveScreenGeometry.near(glyph, visible, within: 2),
                  start.matches(latest, in: glyph) else { return }
            self.iconHints.remember(description, for: current, in: latest)
            if description != nil { self.navigation.didResolveIconHint(id: id) }
        }
    }

    private func currentIconHintTarget(_ id: UInt64) -> (LiveScreenNode, LiveScreenFrame)? {
        guard !Task.isCancelled, navigation.isReading, navigation.currentID == id,
              !TurnOverMenu.anyOpen.value, !FindPrompt.shared.isOpen, !InputManager.isInputHelpActive,
              actionTask == nil, actionIntent == nil, popupOpenerID == nil,
              let main = primary, let item = nodes.first(where: { $0.id == id && $0.surface == main.id }),
              item.displayLabel.isEmpty, knownTooltipName(for: item) == nil,
              let glyph = item.observation.glyphBounds, let frame = latestFrames[item.surface], frame.window == main else { return nil }
        let windows = LiveScreenWindow.onScreen()
        guard ready(window: main, target: item.surface, windows: windows),
              LiveScreenWindow.receives(CGPoint(x: glyph.midX, y: glyph.midY), window: item.surface, in: windows) else { return nil }
        return (item, frame)
    }

    func scheduleTooltip(for id: UInt64) {
        // A shape name such as “magnifier” can describe the ink without identifying the control.
        guard scheduledTooltip == nil, tooltipProbeToken == nil, popupOpenerID == nil,
              !TurnOverMenu.anyOpen.value, isCurrentWindow,
              let item = nodes.first(where: { $0.id == id }), item.surface == primary?.id,
              (item.native == nil && item.observation.visualCandidateRole != nil) ||
                (item.role == .button && item.displayLabel.isEmpty && item.observation.glyphBounds != nil),
              LiveScreenTooltipEvidence.canRead(item.observation), knownTooltipName(for: item) == nil,
              tooltipFailures[id].map({ $0 <= .now }) != false else { return }
        let activity = TooltipActivity(), token = UUID(), cycle = generation
        scheduledTooltipToken = token
        scheduledTooltip = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.scheduledTooltipToken == token {
                    self.scheduledTooltip = nil
                    self.scheduledTooltipToken = nil
                }
            }
            try? await Task.sleep(for: .milliseconds(425))
            guard !Task.isCancelled, self.generation == cycle, self.navigation.currentID == id,
                  activity == TooltipActivity(), !TurnOverMenu.anyOpen.value else { return }
            if await self.tooltip(for: id) != nil {
                self.navigation.didResolveTooltip(id: id)
            } else if !Task.isCancelled, self.generation == cycle {
                self.tooltipFailures = self.tooltipFailures.filter { $0.value > .now }
                self.tooltipFailures[id] = .now + .seconds(8)
            }
        }
    }

    func cancelTooltipProbe() {
        scheduledTooltip?.cancel()
        scheduledTooltip = nil
        scheduledTooltipToken = nil
        interruptTooltip?()
    }

    private struct TooltipActivity: Equatable {
        let moves = CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved)
        let pointing = [CGEventType.leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                        .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel].map {
            CGEventSource.counterForEventType(.hidSystemState, eventType: $0)
        }
        let keyDown = CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown)

        static var buttonsHeld: Bool {
            [CGMouseButton.left, .right, .center].contains { CGEventSource.buttonState(.hidSystemState, button: $0) }
        }
    }

    /// Read an app's visible caption. Restore the pointer before OCR can wait for Vision.
    package func tooltip(for id: UInt64) async -> String? {
        guard tooltipProbeToken == nil, !TurnOverMenu.anyOpen.value, !TooltipActivity.buttonsHeld,
              let main = primary, let item = nodes.first(where: { $0.id == id && $0.surface == main.id }),
              LiveScreenTooltipEvidence.canRead(item.observation), let frame = publishedFrames[main.id],
              let original = CGEvent(source: nil)?.location, let mouse = CGEventSource(stateID: .privateState) else { return nil }
        // Leave real input enabled while TurnOver moves the pointer.
        mouse.localEventsSuppressionInterval = 0
        let activity = TooltipActivity()
        let glyph = item.observation.glyphBounds ?? item.bounds
        let target = CGPoint(x: glyph.midX, y: glyph.midY)
        let cycle = generation, token = UUID()
        let deadline = ContinuousClock.now + .seconds(4)
        var pointer = original
        var postedMoves: UInt32 = 0
        var released = false, interrupted = false
        var stage = "finding a clear path"
        var resolved = false
        func pointerStayed() -> Bool {
            let current = TooltipActivity()
            // macOS 27.2.1, 4 Dec 2026: our private-source move arrived in the HID counter after the
            // cursor reached its destination. Allow one such update per post only at our expected point.
            guard activity.pointing == current.pointing, let point = CGEvent(source: nil)?.location else { return false }
            return LiveScreenPointerEvidence.stayedAtPostedPoint(point, expected: pointer, movesBefore: activity.moves,
                                                                 movesNow: current.moves, postedMoves: postedMoves)
        }
        func eligible() -> Bool {
            !interrupted && !Task.isCancelled && .now < deadline && !TurnOverMenu.anyOpen.value &&
                activity.keyDown == TooltipActivity().keyDown && !TooltipActivity.buttonsHeld &&
                generation == cycle && navigation.currentID == id && primary == main &&
                overlay == nil && popupOpenerID == nil && actionTask == nil && actionIntent == nil && editingID == nil &&
                isCurrentWindow && nodes.contains {
                    $0.id == id && $0.surface == item.surface && LiveScreenGeometry.near($0.bounds, item.bounds, within: 3)
                }
        }
        func postMove(_ point: CGPoint) -> Bool {
            guard let event = CGEvent(mouseEventSource: mouse, mouseType: .mouseMoved,
                                      mouseCursorPosition: point, mouseButton: .left) else { return false }
            event.post(tap: .cghidEventTap)
            postedMoves += 1
            pointer = point
            return true
        }
        func move(_ point: CGPoint) -> Bool {
            let windows = LiveScreenWindow.onScreen()
            guard eligible(), pointerStayed(), ready(window: main, target: main.id, windows: windows),
                  LiveScreenWindow.receives(point, window: main.id, in: windows) else { return false }
            return point == pointer || postMove(point)
        }
        func restore() {
            guard !released else { return }
            released = true
            guard pointer != original, pointerStayed(), generation == cycle, primary == main,
                  isCurrentWindow, actionTask == nil, actionIntent == nil else { return }
            _ = postMove(original)
        }
        tooltipProbeToken = token
        interruptTooltip = {
            interrupted = true
            restore()
        }
        defer {
            restore()
            if tooltipProbeToken == token {
                tooltipProbeToken = nil
                interruptTooltip = nil
                tooltipAnchor = nil
            }
            if !resolved, !interrupted, !Task.isCancelled { reportRefusal("tooltip stopped while \(stage)") }
        }

        let clearance: CGFloat = 85
        // Leave the toolbar lane first. The pointer may have been over an unrecognised neighbour.
        let alternatives = [CGPoint(x: target.x, y: target.y + clearance), CGPoint(x: target.x, y: target.y - clearance),
                            CGPoint(x: target.x - clearance, y: target.y), CGPoint(x: target.x + clearance, y: target.y), original]
        let windows = LiveScreenWindow.onScreen()
        guard let neutral = alternatives.first(where: { point in
            hypot(point.x - target.x, point.y - target.y) >= clearance * 0.85 && frame.imageBounds.contains(point) &&
                LiveScreenWindow.receives(point, window: main.id, in: windows) && !nodes.contains {
                    guard $0.surface == main.id, let bounds = $0.observation.hitRect ?? $0.observation.glyphBounds else { return false }
                    return bounds.insetBy(dx: -4, dy: -4).contains(point)
                }
        }) else { return nil }
        if item.native == nil, item.role == .image { tooltipAnchor = item }
        func capture(after delay: Int) async -> LiveScreenFrame? {
            try? await Task.sleep(for: .milliseconds(delay))
            guard eligible(), pointerStayed(), let result = try? await LiveScreenCapture.snapshot(of: main, matchingSize: frame.pixelSize),
                  eligible(), pointerStayed(), result.window == main else { return nil }
            return result
        }
        func reveal(from baseline: LiveScreenFrame) async -> (early: LiveScreenFrame, late: LiveScreenFrame, panel: CGRect)? {
            guard move(target), let early = await capture(after: 145) else { return nil }
            var hovered = early
            for delay in [225, 400, 420] {
                if let panel = await Self.tooltipPanel(before: baseline, after: hovered, target: glyph), eligible(), pointerStayed() {
                    return (early, hovered, panel)
                }
                guard let next = await capture(after: delay) else { return nil }
                hovered = next
            }
            guard let panel = await Self.tooltipPanel(before: baseline, after: hovered, target: glyph),
                  eligible(), pointerStayed() else { return nil }
            return (early, hovered, panel)
        }
        stage = "capturing the resting icon"
        guard move(neutral), let firstOff = await capture(after: 160) else { return nil }
        if !glyph.contains(original) {
            guard await Self.sameRegion(frame, firstOff, region: glyph) else { return nil }
        }
        stage = "waiting for the first caption"
        guard let firstOn = await reveal(from: firstOff) else { return nil }
        stage = "checking that the caption disappears"
        guard move(neutral), let secondOff = await capture(after: 165),
              await Self.sameRegion(firstOff, secondOff, region: firstOn.panel.union(glyph)),
              eligible() else { return nil }
        stage = "confirming the second caption"
        guard let secondOn = await reveal(from: secondOff),
              LiveScreenGeometry.near(firstOn.panel, secondOn.panel, within: 9),
              await Self.sameRegion(firstOn.late, secondOn.late, region: firstOn.panel.intersection(secondOn.panel)),
              eligible(), pointerStayed() else { return nil }
        restore()
        stage = "reading the caption"
        let hasPeer = LiveScreenPointerEvidence.hasPeer(item.observation,
                        among: nodes.filter { $0.surface == main.id }.map(\.observation))
        let button = item.native == nil && item.observation.visualCandidateRole == .button &&
            (item.observation.hasIndependentShapeEvidence || hasPeer)
        async let verifiedButton = Self.verifyTooltipButton(before: firstOff, hovered: firstOn.early,
            departed: secondOff, reentered: secondOn.early, target: item.bounds, mayVerify: button, allowsInk: hasPeer)
        guard let reading = await Self.readTooltip(before: secondOff, after: secondOn.late, target: glyph),
              eligible() else { return nil }
        let verified = await verifiedButton
        guard eligible() else { return nil }
        let region = glyph.insetBy(dx: -3, dy: -3).intersection(secondOff.imageBounds)
        if canUseTooltipName(for: item),
           let off = secondOff.appearance(in: region), let on = secondOn.late.appearance(in: region) {
            tooltipNames.removeAll { $0.id == id }
            tooltipNames.append(.init(id: id, window: secondOff.window, glyph: glyph, region: region,
                                      off: off, on: on, text: reading.text, shortcut: reading.shortcut, verifiedButton: verified))
            if tooltipNames.count > 48 { tooltipNames.removeFirst() }
        }
        resolved = true
        return reading.text
    }

    private struct TooltipName {
        let id: UInt64
        let window: LiveScreenWindow
        let glyph: CGRect
        let region: CGRect
        let off: LiveScreenFrame.Appearance
        let on: LiveScreenFrame.Appearance
        let text: String
        let shortcut: String?
        let verifiedButton: Bool
    }

    func knownTooltipName(for item: LiveScreenNode) -> String? { knownTooltip(for: item)?.text }

    func knownTooltipButton(for item: LiveScreenNode) -> Bool { knownTooltip(for: item)?.verifiedButton == true }

    func knownTooltipShortcut(for item: LiveScreenNode) -> String? { knownTooltip(for: item)?.shortcut }

    func tooltipPresentation(for item: LiveScreenNode) -> (name: String, button: Bool)? {
        knownTooltip(for: item).map { ($0.text, $0.verifiedButton) }
    }

    private func canUseTooltipName(for item: LiveScreenNode) -> Bool {
        item.displayLabel.isEmpty || (item.native == nil && item.observation.visualCandidateRole != nil)
    }

    private func knownTooltip(for item: LiveScreenNode) -> TooltipName? {
        guard canUseTooltipName(for: item),
              let entry = tooltipNames.last(where: { $0.id == item.id }),
              let frame = latestFrames[item.surface], frame.window == entry.window,
              LiveScreenGeometry.near(item.observation.glyphBounds ?? item.bounds, entry.glyph, within: 2),
              let current = frame.appearance(in: entry.region),
              current.resembles(entry.off) || current.resembles(entry.on) else { return nil }
        return entry
    }

    @concurrent nonisolated private static func tooltipPanel(before: LiveScreenFrame, after: LiveScreenFrame, target: CGRect) async -> CGRect? {
        LiveScreenTooltipEvidence.panel(before: .init(image: before.image, bounds: before.imageBounds),
                                        hovered: .init(image: after.image, bounds: after.imageBounds), target: target)
    }

    @concurrent nonisolated private static func readTooltip(before: LiveScreenFrame, after: LiveScreenFrame, target: CGRect) async -> LiveScreenTooltipEvidence.Reading? {
        LiveScreenTooltipEvidence.read(before: .init(image: before.image, bounds: before.imageBounds),
                                       hovered: .init(image: after.image, bounds: after.imageBounds), target: target)
    }

    @concurrent nonisolated private static func verifyTooltipButton(before: LiveScreenFrame, hovered: LiveScreenFrame,
            departed: LiveScreenFrame, reentered: LiveScreenFrame, target: CGRect, mayVerify: Bool, allowsInk: Bool) async -> Bool {
        guard mayVerify, !Task.isCancelled,
              let before = LiveScreenPointerEvidence.sample(before, around: target),
              let hovered = LiveScreenPointerEvidence.sample(hovered, around: target),
              let departed = LiveScreenPointerEvidence.sample(departed, around: target),
              let reentered = LiveScreenPointerEvidence.sample(reentered, around: target) else { return false }
        return LiveScreenTooltipEvidence.verifiesButton(before: before, hovered: hovered, departed: departed,
                                                        reentered: reentered, target: target, allowsInk: allowsInk)
    }

    private func updateOverlay(in windows: [LiveScreenWindow], primary: LiveScreenWindow) {
        guard let opener = popupOpener, opener.surface == primary.id else { return }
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
            latestFrames[old.id] = nil
            pendingFrames[old.id] = nil
            publishedFrames[old.id] = nil
            verifiedCheckboxes[old.id] = nil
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
        guard let edited = editingID else { return }
        editingID = nil
        navigation.didEndEditing()
        if let item = nodes.first(where: { $0.id == edited && $0.native == nil }),
           item.observation.valueInkBounds != nil, item.observation.refinedTextValue == nil {
            captionRequestedAt = nil
            _ = scanNearby(id: edited)
        }
    }

    package func perform(_ action: LiveScreenAction, on id: UInt64) {
        perform(action, on: id, pointExplicitly: false)
    }

    func click(on id: UInt64) {
        perform(.activate, on: id, pointExplicitly: true)
    }

    private func perform(_ action: LiveScreenAction, on id: UInt64, pointExplicitly: Bool) {
        let position = navigation.actionPosition
        cancelTooltipProbe()
        // The menu may have closed after the frame was published. Settle that action before
        // deciding whether the next user command has to wait.
        confirmLatestAction()
        guard navigation.actionPosition == position, let main = primary, isCurrentWindow, navigation.containsActionTarget(id),
              let node = nodes.first(where: { $0.id == id }), node.state.isEnabled != false else { return }
        let explicitHit = pointExplicitly ? node.pointerClickRect : nil
        if pointExplicitly && explicitHit == nil { actionUnavailable(); return }
        let proposedButton = action == .activate && node.isVisualButtonMark
        if actionTask != nil || actionIntent != nil {
            // A second request must verify the image currently at the reading cursor.
            if navigation.currentID == id, !proposedButton, !pointExplicitly {
                queuedAction = (action, node, .now + .seconds(2))
            }
            return
        }
        let windows = LiveScreenWindow.onScreen()
        guard ready(window: main, target: node.surface, windows: windows) else { actionUnavailable(); return }
        let canPointToChoice = action == .activate && node.observation.keyboardChoiceUsesSpace && node.observation.hitRect != nil
        let useKeyboard = !pointExplicitly && node.isKeyboardChoice && (!canPointToChoice || node.state.isFocused == true)
        if useKeyboard, node.state.isFocused != true {
            Speech.speakMessage(String(localized: "Use Up or Down to highlight the choice before activating it.",
                                       comment: "The recognised menu item can only activate when the application highlights it"))
            return
        }
        let openingPopup = action == .activate && ([.popUpButton, .menuButton, .comboBox, .dropDownList].contains(node.role) ||
            pointExplicitly && node.observation.visualCandidateRole == .popUpButton)
        if openingPopup {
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
        actionIntent = Intent(kind: action, node: node, position: position, openingPopup: openingPopup,
                              selectionBefore: selection, keyboardAnchor: keyboardAnchor)
        let published = publishedFrames[node.surface]
        let checkedFrame = verifiedCheckboxes[node.surface].flatMap { verified -> LiveScreenFrame? in
            guard verified.id == node.id, node.role == .checkBox, node.observation == verified.observation,
                  published.map({ $0.window == verified.frame.window && $0.receivedAt <= verified.frame.receivedAt }) == true else { return nil }
            return verified.frame
        }
        // The local checkbox check can publish state before the full-window scan finishes.
        // The next press needs the frame that established that state.
        let oldFrame = checkedFrame ?? published
        actionTask = Task { [weak self] in
            guard let self else { return }
            let sentAt: ContinuousClock.Instant?
            if !self.canDispatch(node, cycle: cycle) {
                self.reportRefusal("the reading position or active dialog changed before input")
                sentAt = nil
            } else if let explicitHit, let oldFrame {
                var observation = node.observation
                observation.hitRect = explicitHit
                observation.clickWithoutHover = true
                let target = LiveScreenNode(id: node.id, parentID: node.parentID, observation: observation,
                                            native: nil, surface: node.surface)
                sentAt = await self.sendVisual(.activate, node: target, frame: oldFrame, primary: main, cycle: cycle,
                                               strictPointer: true)
            } else if pointExplicitly {
                sentAt = nil
            } else if action == .edit, let oldFrame, LiveScreenNumericFields.isMeasuredInput(node.observation) {
                sentAt = await self.sendVisual(action, node: node, frame: oldFrame, primary: main, cycle: cycle)
            } else if let native = node.native, native.supports(action) {
                let windows = LiveScreenWindow.onScreen()
                if self.ready(window: main, target: node.surface, windows: windows),
                   Self.nativeTargetIsVisible(node, windows: windows) {
                    sentAt = await Self.runNative(action, on: native)
                } else {
                    self.reportRefusal("the native control is covered or its window changed")
                    sentAt = nil
                }
            } else if useKeyboard, let oldFrame {
                sentAt = await self.sendKeyboardChoice(action, node: node, frame: oldFrame, primary: main, cycle: cycle)
            } else if action == .dismissPopup, self.popupShown {
                sentAt = self.postEscape()
            } else if proposedButton, let oldFrame {
                sentAt = await self.sendProposedButton(node, frame: oldFrame, primary: main, cycle: cycle)
            } else if action == .activate, node.role == .menuItem, node.native == nil, node.observation.clickWithoutHover,
                      self.overlay == nil,
                      let oldFrame, let opener = self.nodes.first(where: { $0.id == self.popupOpenerID }),
                      opener.role == .popUpButton,
                      let menu = self.nodes.first(where: { $0.id == node.parentID && $0.role == .menu && $0.surface == node.surface }),
                      !LiveScreenClassicSelectors.overlapsOpener(menu.bounds, opener: opener.bounds),
                      let enter = KeyboardGesture(identifier: "kb:enter"), KeyboardGesture.poster != nil {
                sentAt = await self.chooseClassicOption(node, opener: opener, frame: oldFrame, primary: main,
                                                        enter: enter, cycle: cycle)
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

    private func canDispatch(_ node: LiveScreenNode, cycle: Int) -> Bool {
        guard !Task.isCancelled, generation == cycle, let intent = actionIntent,
              intent.node.id == node.id, intent.node.surface == node.surface,
              navigation.actionPosition.matches(intent.position, openingPopup: intent.openingPopup ? node.id : nil),
              navigation.containsActionTarget(node.id) else { return false }
        return nodes.contains { $0.id == node.id && $0.surface == node.surface && $0.state.isEnabled != false }
    }

    private static func nativeTargetIsVisible(_ node: LiveScreenNode, windows: [LiveScreenWindow]) -> Bool {
        let bounds = node.observation.hitRect ?? node.bounds
        var columns = [bounds.midX]
        if node.observation.hitRect == nil, [.checkBox, .radioButton, .switchControl].contains(node.role) {
            // AX can report a wide rectangle that includes a caption. The centre may be
            // exposed while the visible state mark at either end is covered.
            let inset = min(bounds.width / 2, bounds.height * 0.4)
            columns += [bounds.minX + inset, bounds.maxX - inset]
        }
        return columns.allSatisfy {
            LiveScreenWindow.receives(CGPoint(x: $0, y: bounds.midY), window: node.surface, in: windows)
        }
    }

    private func settledVisualTarget(_ node: LiveScreenNode, frame: LiveScreenFrame, primary main: LiveScreenWindow,
                                     cycle: Int) async -> (LiveScreenNode, LiveScreenFrame)? {
        guard let sizing = frame.streamSize, sizing.preferred.differsMeaningfully(from: sizing.current) else {
            return (node, frame)
        }
        let start = ContinuousClock.now
        guard let hit = node.observation.hitRect else { return nil }
        func inScope() -> Bool {
            let windows = LiveScreenWindow.onScreen()
            return canDispatch(node, cycle: cycle)
                && ready(window: main, target: node.surface, windows: windows) && windows.contains(frame.window)
        }
        guard inScope() else { return nil }
        // A stream can keep delivering its old output size during the first redraw.
        // Verify the intended position in a separate capture while the tree catches up.
        if let fresh = try? await LiveScreenCapture.snapshot(of: frame.window, matchingSize: sizing.preferred), inScope() {
            let region = (node.observation.evidenceRect ?? node.bounds).union(hit).insetBy(dx: -2, dy: -2)
                .intersection(frame.imageBounds).intersection(fresh.imageBounds)
            if region.contains(hit), await LiveScreenActionConfirmation.pointedTarget(node.observation, in: frame, against: fresh, region: region),
               inScope(), nodes.contains(where: {
                   $0.id == node.id && $0.surface == node.surface && $0.role == node.role &&
                       $0.label == node.label && $0.state.isEnabled != false
               }) {
                return (node, fresh)
            }
        }
        while start.duration(to: .now) < .milliseconds(1_400) {
            guard inScope() else { return nil }
            if let latest = publishedFrames[node.surface], latest.window == frame.window, latest.receivedAt > frame.receivedAt,
               latest.streamSize.map({ !$0.preferred.differsMeaningfully(from: $0.current) }) != false,
               let current = nodes.first(where: { $0.id == node.id && $0.surface == node.surface }),
               current.role == node.role, current.label == node.label, current.state == node.state,
               let currentHit = current.observation.hitRect, LiveScreenGeometry.near(hit, currentHit, within: 4),
               sameVisualValue(node.value, current.value) {
                return (current, latest)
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
        let observations = LiveScreenDetection.scan(fresh.image, frame: fresh.imageBounds, contourScope: .window).observations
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
            return canDispatch(node, cycle: cycle) && navigation.currentID == node.id && overlay == nil &&
                ready(window: main, target: node.surface, windows: windows) && windows.contains(main) &&
                LiveScreenWindow.receives(point, window: node.surface, in: windows) &&
                nodes.contains { $0.id == node.id && $0.surface == node.surface &&
                    $0.isVisualButtonMark &&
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
        guard node.isVisualButtonMark, node.surface == main.id, frame.window == main, currentTarget()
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
        guard canProbeButton(node), node.observation.hasIndependentShapeEvidence || hasPeer else {
            return refused("the glyph has no independent shape or nearby toolbar evidence")
        }
        guard let originalPointer = originalPointerPosition, pointerIsAt(originalPointer) else {
            return refused("the pointer moved before hover verification")
        }

        var pointer = originalPointer
        let started = ContinuousClock.now
        defer {
            if pointer != originalPointer, pointerIsAt(pointer), generation == cycle {
                let windows = LiveScreenWindow.onScreen()
                if ready(window: main, target: node.surface, windows: windows), windows.contains(main),
                   LiveScreenWindow.receives(originalPointer, window: node.surface, in: windows) {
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
        // The last frame in a reversible hover sequence is recent even when the full sequence
        // used most of its budget. Bound the final capture independently against that frame.
        return await sendVisual(.activate, node: pointerTarget, frame: hovered, primary: main, cycle: cycle,
                                hoverDeadline: hovered.receivedAt.advanced(by: .milliseconds(550)))
    }

    func canProbeButton(_ node: LiveScreenNode) -> Bool {
        guard node.isVisualButtonMark else { return false }
        if node.observation.allowsVisualVerification || knownTooltipButton(for: node) { return true }
        guard let parent = node.parentID,
              nodes.contains(where: { $0.id == parent && $0.surface == node.surface && $0.role == .toolBar }) else { return false }
        return LiveScreenPointerEvidence.hasPeer(node.observation, among: nodes.filter {
            $0.surface == node.surface && $0.parentID == parent
        }.map(\.observation))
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

    private func chooseClassicOption(_ node: LiveScreenNode, opener: LiveScreenNode, frame: LiveScreenFrame,
                                     primary main: LiveScreenWindow, enter: KeyboardGesture, cycle: Int) async -> ContinuousClock.Instant? {
        guard frame.window == main, node.surface == main.id, let hit = node.observation.hitRect,
              let original = CGEvent(source: nil)?.location else { return nil }
        let inset = min(30, node.bounds.width / 4)
        let point = CGPoint(x: min(node.bounds.maxX - inset, max(hit.maxX + 6, node.bounds.midX)), y: hit.midY)
        let cursor = navigation.currentID
        func inScope() -> Bool {
            let windows = LiveScreenWindow.onScreen()
            return !Task.isCancelled && generation == cycle && navigation.currentID == cursor &&
                popupOpenerID == opener.id && popupShown && overlay == nil && !IsSecureEventInputEnabled() &&
                ready(window: main, target: node.surface, windows: windows) && windows.contains(main) &&
                LiveScreenWindow.receives(point, window: node.surface, in: windows)
        }
        func pointerStayed() -> Bool {
            CGEvent(source: nil).map { hypot($0.location.x - point.x, $0.location.y - point.y) <= 3 } == true
        }
        guard node.bounds.contains(point), inScope() else { return nil }
        Mouse.move(to: point)
        defer {
            if point != original, pointerStayed(), generation == cycle, isCurrentWindow,
               LiveScreenWindow.receives(original, window: node.surface, in: LiveScreenWindow.onScreen()) {
                Mouse.move(to: original)
            }
        }
        for delay in [90, 120] {
            try? await Task.sleep(for: .milliseconds(delay))
            guard inScope(), pointerStayed() else { return nil }
            guard let fresh = try? await LiveScreenCapture.snapshot(of: main, matchingSize: frame.pixelSize),
                  await Self.highlightedClassicOption(node.observation, hit: hit, opener: opener.observation, in: fresh)
            else { continue }
            // In QEMU's ReactOS setup on 4 Dec 2026, hovering a row moved the visible highlight.
            // Return accepted the highlighted choice and closed the list.
            guard inScope(), pointerStayed(), KeyboardGesture.poster != nil else { return nil }
            let dispatched = ContinuousClock.now
            enter.send()
            try? await Task.sleep(for: .milliseconds(50))
            return dispatched
        }
        reportRefusal("the menu did not highlight the verified option")
        return nil
    }

    @concurrent nonisolated private static func highlightedClassicOption(_ option: LiveScreenObservation, hit: CGRect, opener: LiveScreenObservation,
                                                                         in source: LiveScreenFrame) async -> Bool {
        let measurement = LiveScreenMeasurement(scale: opener.measurementScale, origin: source.imageBounds.origin)
        let frame = measurement.analysis(source)
        let hit = hit.applying(measurement.toAnalysis)
        let anchor = opener.bounds.applying(measurement.toAnalysis)
        guard !Task.isCancelled, let pixels = LiveScreenPixels(image: frame.image, frame: frame.imageBounds),
              let panel = LiveScreenClassicSelectors.expanded(below: anchor, in: pixels, frame: frame.imageBounds),
              let selected = panel.selectedBounds, selected.contains(CGPoint(x: hit.midX, y: hit.midY)) else { return false }
        let captions = LiveScreenClassicText.readRows(in: panel.contentBounds, selected: selected, pixels: pixels).filter {
            selected.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY))
        }
        guard captions.count == 1, let caption = captions.first else { return false }
        return caption.rect.intersects(hit) &&
            caption.text.compare(option.label, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }

    private func sendVisual(_ kind: LiveScreenAction, node requested: LiveScreenNode, frame previous: LiveScreenFrame,
                            primary main: LiveScreenWindow, cycle: Int,
                            hoverDeadline: ContinuousClock.Instant? = nil, strictPointer: Bool = false) async -> ContinuousClock.Instant? {
        guard canDispatch(requested, cycle: cycle) else { return nil }
        guard let (node, frame) = await settledVisualTarget(requested, frame: previous, primary: main, cycle: cycle) else {
            reportRefusal("the target did not settle at the resized window's capture resolution")
            return nil
        }
        guard canDispatch(node, cycle: cycle) else { return nil }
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
        let expectedPointer: CGPoint
        let directClick = node.observation.clickWithoutHover && hoverDeadline == nil && from == to
        let returnPointer = directClick || (kind == .activate && node.role == .checkBox) ? CGEvent(source: nil)?.location : nil
        if directClick {
            // ReactOS in QEMU on 4 Dec 2026 drew its guest cursor over the selector arrow during a
            // pointer move. A posted click at the verified location reached the guest without that redraw.
            guard let pointer = CGEvent(source: nil)?.location else { return nil }
            expectedPointer = pointer
        } else if hoverDeadline != nil {
            guard let pointer = CGEvent(source: nil)?.location, hypot(pointer.x - from.x, pointer.y - from.y) <= 3 else {
                reportRefusal("the pointer moved after hover verification")
                return nil
            }
            expectedPointer = from
        } else {
            Mouse.move(to: from)
            expectedPointer = from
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
        let unchanged = if hoverDeadline != nil || strictPointer {
            await Self.sameRegion(frame, fresh, region: region)
        } else {
            await LiveScreenActionConfirmation.pointedTarget(node.observation, in: frame, against: fresh, region: region)
        }
        guard shared.contains(hit), unchanged else {
            reportRefusal("the target changed before input")
            return nil
        }
        let now = LiveScreenWindow.onScreen()
        guard !Task.isCancelled, generation == cycle, !IsSecureEventInputEnabled() else { return nil }
        guard canDispatch(node, cycle: cycle) else {
            reportRefusal("the reading position or active dialog changed before input")
            return nil
        }
        guard let pointer = CGEvent(source: nil)?.location,
              hypot(pointer.x - expectedPointer.x, pointer.y - expectedPointer.y) <= 3 else {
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
        var released = false
        func restorePointer() {
            if let returnPointer, returnPointer != from, !Task.isCancelled, generation == cycle,
               let pointer = CGEvent(source: nil)?.location,
               hypot(pointer.x - from.x, pointer.y - from.y) <= 3 ||
                (directClick && hypot(pointer.x - returnPointer.x, pointer.y - returnPointer.y) <= 3) {
                let latest = LiveScreenWindow.onScreen()
                if ready(window: main, target: node.surface, windows: latest), latest.contains(window),
                   LiveScreenWindow.receives(returnPointer, window: node.surface, in: latest) {
                    Mouse.move(to: returnPointer)
                }
            }
        }
        // A cancellation or app change still has to release a button that was already pressed.
        defer {
            if !released { release.post(tap: .cghidEventTap) }
            if !directClick { restorePointer() }
        }
        try? await Task.sleep(for: .milliseconds(55))
        if from != to {
            let latest = LiveScreenWindow.onScreen()
            guard canDispatch(node, cycle: cycle), ready(window: main, target: node.surface, windows: latest),
                  latest.contains(where: { $0 == window }),
                  LiveScreenWindow.receives(to, window: node.surface, in: latest),
                  let drag = Self.mouse(.leftMouseDragged, at: to, flags: flags),
                  let dragUp = Self.mouse(.leftMouseUp, at: to, flags: flags) else { return nil }
            drag.post(tap: .cghidEventTap)
            release = dragUp
            try? await Task.sleep(for: .milliseconds(30))
        }
        if directClick, returnPointer != from {
            release.post(tap: .cghidEventTap)
            released = true
            // QEMU can apply the pointer move while the guest is still processing the release.
            // Let the selector finish opening before clearing its pointer from the captured arrow.
            try? await Task.sleep(for: .milliseconds(180))
            restorePointer()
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
            guard let self, let intent = self.actionIntent, let sent = intent.sentAt else { return }
            try? await Task.sleep(until: sent + Self.verificationDelay(for: intent), clock: .continuous)
            guard !Task.isCancelled, self.generation == cycle, self.actionIntent?.sentAt == sent else { return }
            self.expireIntent()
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
        verifiedCheckboxes[surface] = VerifiedCheckbox(id: node.id, frame: frame, observation: updated)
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
            let graphical = watch.node.observation.visualCandidateRole == .button
            let wait = graphical ? Duration.milliseconds(2_800) : .seconds(2)
            try? await Task.sleep(until: sentAt + wait, clock: .continuous)
            guard !Task.isCancelled, let self, self.activationWatch?.sentAt == sentAt else { return }
            if graphical, self.navigation.currentID == watch.node.id, self.isCurrentWindow,
               self.detailTask != nil || self.pendingDetail != nil {
                // A busy desktop can finish the nearby reread after the normal effect deadline.
                // Keep the reading place during that bounded check. Activation still needs a fresh glyph.
                try? await Task.sleep(until: sentAt + .milliseconds(4_400), clock: .continuous)
                guard !Task.isCancelled, self.activationWatch?.sentAt == sentAt else { return }
            }
            self.trace(.effectUnobserved)
            self.stopWatchingActivation()
            if graphical { self.publish() }
        }
    }

    private func observeActivation(in frame: LiveScreenFrame) {
        guard let watch = activationWatch, isCurrentWindow, frame.receivedAt >= watch.sentAt,
              frame.window.id == watch.node.surface else { return }
        let current = nodes.filter { $0.surface == watch.node.surface }
        if LiveScreenActionConfirmation.activationEffect(of: watch.node, before: watch.nodes, after: current) {
            trace(.effectObserved)
            stopWatchingActivation()
        } else if watch.node.observation.visualCandidateRole == .button, !watch.requestedDetail,
                  current.contains(where: { $0.id == watch.node.id && !$0.observation.allowsVisualVerification }),
                  scanNearby(id: watch.node.id) {
            activationWatch?.requestedDetail = true
        }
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

    private func confirm(from frame: LiveScreenFrame, focusedEditor: UInt64? = nil) {
        guard let intent = actionIntent, let sentAt = intent.sentAt, frame.receivedAt >= sentAt else { return }
        let current = nodes.first { $0.id == intent.node.id }
        switch intent.kind {
        case .edit:
            guard frame.window.id == intent.node.surface,
                  LiveScreenActionConfirmation.editingFocusObserved(from: intent.node, to: current,
                      requiresNativeFocus: intent.node.native != nil || current?.native != nil, focusedEditor: focusedEditor) else {
                expireIntent()
                return
            }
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

    private static func verificationDelay(for intent: Intent) -> Duration {
        // The ReactOS guest's verified menu close published just after two seconds on
        // 4 Dec 2026. Keep the scoped intent through the first closed frame.
        let classicPopup = intent.node.observation.clickWithoutHover &&
            [.popUpButton, .menuItem].contains(intent.node.role)
        return classicPopup ? .seconds(3) : .seconds(2)
    }

    private func expireIntent() {
        guard let intent = actionIntent, let sentAt = intent.sentAt,
              sentAt.duration(to: .now) >= Self.verificationDelay(for: intent) else { return }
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
