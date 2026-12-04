// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ApplicationServices
import TurnOverCore
import TurnOverSpeech

/// Drives the production session against the public fixture. It owns neither a keyboard tap nor a reader handover.
@MainActor
final class LiveScreenTrial {
    private static let bundle = "org.turnover.screen-fixture"

    private struct Ledger: Decodable {
        struct Window: Decodable {
            struct State: Decodable {
                let preview: Bool
                let format: String
                let popupOpen: Bool
                let selection: [String]
                let preset: String
                let volume: Int
                let balance: Int
                let name: String
                let comment: String
                let focus: String?
                let nativePresses: Int
            }

            let windowID: CGWindowID
            let bounds: CGRect
            let screenPreview: CGRect
            let screenGlyphs: [String: CGRect]?
            let state: State
        }

        struct Event: Decodable {
            let sequence: Int
            let uptimeNanoseconds: UInt64?
            let window: String
            let control: String
            let kind: String
            let value: String
        }

        let pid: pid_t
        let mode: String
        let front: String?
        let windows: [String: Window]
        let events: [Event]
        let lastCommand: Int
    }

    private struct Command: Encodable {
        let serial: Int
        let operation: String
        let window: String
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private let directory: URL
    private let pid: pid_t
    private let session: LiveScreenSession
    private var serial: Int
    private var spoken: [(text: String, time: UInt64, isPrivate: Bool)] = []
    private var actionPhases: [(phase: LiveScreenSession.ActionPhase, time: UInt64)] = []

    private var navigation: LiveScreenNavigation { session.navigation }
    private static func ledger(in directory: URL) throws -> Ledger {
        try JSONDecoder().decode(Ledger.self, from: Data(contentsOf: directory.appendingPathComponent("ledger.json")))
    }

    private func ledger() throws -> Ledger {
        let current = try Self.ledger(in: directory)
        guard current.pid == pid else { throw Failure("The fixture process changed.") }
        return current
    }

    init(directory: URL, detector: LiveScreenControlDetector?) throws {
        guard CGPreflightScreenCaptureAccess(), CGPreflightPostEventAccess(), AXIsProcessTrusted() else {
            throw Failure("The probe needs Screen Recording, Accessibility and event posting permissions.")
        }
        let fixture = try Self.ledger(in: directory)
        let pid = fixture.pid
        let appURL = directory.appendingPathComponent("TurnOver Screen Fixture.app").resolvingSymlinksInPath()
        func fixtureOwnsReader(_ app: NSRunningApplication) -> Bool {
            app.processIdentifier == pid && app.bundleIdentifier == Self.bundle &&
                app.bundleURL?.resolvingSymlinksInPath() == appURL
        }
        guard let front = NSWorkspace.shared.frontmostApplication, fixtureOwnsReader(front) else {
            throw Failure("The fixture in the requested directory must be the foreground application.")
        }
        self.directory = directory
        self.pid = pid
        serial = fixture.lastCommand
        session = LiveScreenSession(readerOwns: fixtureOwnsReader, controlDetector: detector) { print("REFUSED \($0)") }
    }

    func run(check selected: String?) async throws {
        guard try ledger().front == "primary" else { throw Failure("Start with the primary fixture window in front.") }
        let oldSink = Speech.sink
        let oldMode = Speech.mode
        let oldMute = AudioOutput.muted
        Speech.mode = .off
        AudioOutput.muted = true
        Speech.sink = { [weak self] text in
            self?.spoken.append((text, DispatchTime.now().uptimeNanoseconds, Speech.isPrivateNow))
        }
        session.actionTrace = { [weak self] phase, time in self?.actionPhases.append((phase, time)) }
        session.readerActivated()
        defer {
            session.readerDeactivated()
            session.actionTrace = nil
            Speech.sink = oldSink
            Speech.mode = oldMode
            AudioOutput.muted = oldMute
        }

        let mode = try ledger().mode
        let checks = mode == "glyphs" ? ["glyph-toolbar"] :
            ["checkbox", "chooser"] + (mode == "canvas" ? [] : ["native"]) +
            (mode == "native" ? [] : ["popup", "list", "radio", "volume", "balance", "inspection", "editing", "keyboard", "resize"]) + ["window"]
        if let selected, !checks.contains(selected) {
            throw Failure("Available checks in \(mode): \(checks.joined(separator: ", ")).")
        }
        let started = ContinuousClock.now
        session.toggle()
        try await until("Initial recognition") { self.navigation.isReading }
        timing("Initial live tree available", since: started)
        if mode != "glyphs" {
            try await until("The first checkbox is available") { self.node("Preview", .checkBox) != nil }
        }
        for check in checks where selected == nil || check == selected {
            switch check {
            case "checkbox": try await checkCheckbox()
            case "chooser": try await checkRecognizedChooser()
            case "native": try await checkNativeButton()
            case "popup": try await checkPopup()
            case "list": try await checkList()
            case "radio": try await checkRadio()
            case "volume": try await checkSlider("Volume", value: "42%")
            case "balance": try await checkSlider("Balance", value: nil)
            case "inspection": try await checkInspection()
            case "editing": try await checkEditing()
            case "keyboard": try await checkApplicationKeyboard()
            case "resize": try await checkResize()
            case "window": try await checkWindowSwitch()
            case "glyph-toolbar": try await checkGlyphToolbar()
            default: break
            }
        }
        print("Live screen fixture passed (\(mode), \(selected ?? "all checks")).")
    }

    private func node(_ label: String, _ role: Role) -> LiveScreenNode? {
        session.nodes.first { $0.label == label && $0.role == role }
    }

    private func focus(_ label: String, _ role: Role) throws -> LiveScreenNode {
        guard navigation.isReading, let wanted = node(label, role) else {
            throw Failure("Could not find \(label) as \(role.rawValue). Tree: \(summary()).")
        }
        try focus(wanted)
        return wanted
    }

    private func focus(_ wanted: LiveScreenNode) throws {
        if navigation.currentID == wanted.id { return }
        _ = navigation.edge(last: false, wholeWindow: true)
        for _ in 0..<session.nodes.count {
            if navigation.currentID == wanted.id { return }
            _ = navigation.step(forward: true)
        }
        throw Failure("Could not navigate to \(wanted.label). Tree: \(summary()).")
    }

    private func checkGlyphToolbar() async throws {
        let window = try primaryWindow()
        guard let boxes = window.screenGlyphs, boxes["Decoration"] != nil, boxes["Isolated Search"] != nil else {
            throw Failure("The glyph fixture did not publish its reference bounds.")
        }
        func candidate(_ name: String) -> LiveScreenNode? {
            guard let box = boxes[name] else { return nil }
            return session.nodes.first { node in
                // A toolbar neighbour can be readable from layout alone. The trial needs a glyph
                // that is eligible to request hover evidence, with no pre-established hit target.
                guard node.role == .image, node.observation.visualCandidateRole == .button,
                      node.observation.allowsVisualVerification, node.observation.hitRect == nil,
                      !node.canActivate else { return false }
                let center = CGPoint(x: node.bounds.midX, y: node.bounds.midY)
                return box.contains(center)
            }
        }
        let actions = boxes.keys.filter { $0 != "Decoration" && $0 != "Isolated Search" }.sorted()
        func availableAction() -> (String, LiveScreenNode)? {
            let eligible = actions.compactMap { name in candidate(name).map { (name, $0) } }
            return eligible.first { $0.1.observation.hasIndependentShapeEvidence } ?? eligible.first
        }
        try await until("Hover-eligible read-only candidates for a toolbar control and matching decoration") {
            availableAction() != nil && candidate("Decoration") != nil
        }
        guard let (name, control) = availableAction() else { throw Failure("The toolbar candidate disappeared.") }
        try await checkGlyphTooltip(name, at: control)
        try await until("The app's toolbar returned to its normal state") { candidate(name) != nil }
        guard let restored = candidate(name) else { throw Failure("The toolbar candidate disappeared after hover.") }
        try await checkGlyphPress(name, at: restored)
        try await until("An isolated search glyph is independently recognised") { candidate("Isolated Search") != nil }
        guard let isolated = candidate("Isolated Search") else { throw Failure("The isolated glyph disappeared.") }
        try await checkGlyphPress("Isolated Search", at: isolated)
        guard let decoration = candidate("Decoration") else { throw Failure("The decorative glyph disappeared.") }
        try focus(decoration)
        let beforeRefusal = try ledger().events.last?.sequence ?? 0
        let requested = DispatchTime.now().uptimeNanoseconds
        _ = navigation.activate()
        try await until("The decoration was hovered and the action refused") {
            let hovered = try self.ledger().events.contains { $0.sequence > beforeRefusal && $0.window == "primary" &&
                $0.control == "toolbar" && $0.kind == "hover" && $0.value == "Decoration" }
            return hovered && self.spoken.contains { $0.time >= requested &&
                $0.text.localizedCaseInsensitiveContains("no longer available for this action") }
        }
        let refused = try ledger().events.filter { $0.sequence > beforeRefusal && $0.window == "primary" }
        guard !refused.contains(where: { ["pointerDown", "pointerUp", "activate"].contains($0.kind) }),
              navigation.currentID == decoration.id else {
            throw Failure("TurnOver clicked the decoration or moved the reading cursor.")
        }
        print("PASS toolbar and isolated glyphs each verified one click, and decoration stayed read-only.")
        try await until("The isolated glyph returned for an explicit mouse click") { candidate("Isolated Search") != nil }
        guard let target = candidate("Isolated Search") else { throw Failure("The isolated glyph disappeared after the decoration trial.") }
        try focus(target)
        let beforeClick = try ledger().events.last?.sequence ?? 0
        let pointer = CGEvent(source: nil)?.location
        guard navigation.click(double: false) else { throw Failure("The recognised mouse-click command was not handled.") }
        try await until("The explicit click reached the isolated glyph") {
            try self.ledger().events.contains { $0.sequence > beforeClick && $0.kind == "activate" && $0.value == "Isolated Search" }
        }
        try await Task.sleep(for: .milliseconds(180))
        let directed = try ledger().events.filter { $0.sequence > beforeClick && $0.window == "primary" }
        guard directed.filter({ $0.kind == "pointerDown" }).count == 1,
              directed.filter({ $0.kind == "pointerUp" }).count == 1,
              navigation.currentID == target.id, CGEvent(source: nil)?.location == pointer else {
            throw Failure("The explicit click did not retain the reading cursor and mouse position.")
        }
        print("PASS explicit mouse click used the visible mark and retained both cursor positions.")
    }

    private func checkGlyphTooltip(_ name: String, at item: LiveScreenNode) async throws {
        let before = try ledger().events.last?.sequence ?? 0
        let pointer = CGEvent(source: nil)?.location
        _ = navigation.edge(last: true, wholeWindow: true)
        try focus(item)
        _ = navigation.reportCurrent()
        try await until("Reading the \(name) icon discovers its name and button role") {
            guard self.navigation.currentID == item.id, let presentation = self.navigation.brailleItem() else { return false }
            return presentation.role == .button && presentation.words.contains {
                $0.localizedCaseInsensitiveCompare(name) == .orderedSame
            }
        }
        _ = navigation.edge(last: false, wholeWindow: true)
        try focus(item)
        guard let presentation = navigation.brailleItem(), presentation.role == .button,
              presentation.words.contains(where: { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
            throw Failure("The verified tooltip name did not survive rereading the glyph.")
        }
        if let pointer, let current = CGEvent(source: nil)?.location,
           hypot(pointer.x - current.x, pointer.y - current.y) > 3 {
            throw Failure("Naming the glyph left the pointer at the hover target.")
        }
        let events = try ledger().events.filter { $0.sequence > before }
        guard events.contains(where: { $0.kind == "hover" && $0.value == name }),
              !events.contains(where: { ["pointerDown", "pointerUp", "activate"].contains($0.kind) }) else {
            throw Failure("Reading the tooltip did not stay within a pointer hover.")
        }
        print("PASS navigation named the verified toolbar button, kept its name on revisit, and restored the pointer without a click.")
    }

    private func checkGlyphPress(_ name: String, at control: LiveScreenNode) async throws {
        try focus(control)
        print("Verifying the \(name) glyph.")
        let beforeAction = try ledger().events.last?.sequence ?? 0
        _ = navigation.activate()
        _ = navigation.activate()
        try await until("The \(name) glyph received its click") {
            try self.ledger().events.contains { $0.sequence > beforeAction && $0.window == "primary" &&
                $0.control == "toolbar" && $0.kind == "activate" && $0.value == name }
        }
        try await Task.sleep(for: .milliseconds(650))
        let activity = try ledger().events.filter { $0.sequence > beforeAction && $0.window == "primary" }
        guard let hover = activity.first(where: { $0.control == "toolbar" && $0.kind == "hover" && $0.value == name }),
              let press = activity.first(where: { $0.kind == "pointerDown" }), hover.sequence < press.sequence,
              activity.filter({ $0.kind == "pointerDown" }).count == 1,
              activity.filter({ $0.kind == "pointerUp" }).count == 1,
              activity.filter({ $0.kind == "activate" }).count == 1, navigation.currentID == control.id else {
            throw Failure("A fresh hover response did not precede one click at the retained glyph.")
        }
    }

    private func checkCheckbox() async throws {
        let node = try focus("Preview", .checkBox)
        let before = try ledger().events.last?.sequence ?? 0
        let started = DispatchTime.now().uptimeNanoseconds
        _ = navigation.activate()
        try await until("Checkbox event") {
            try self.ledger().events.contains { $0.sequence > before && $0.window == "primary" &&
                $0.control == "preview" && $0.value == "true" }
        }
        let actions = try ledger().events.filter { $0.sequence > before && $0.control == "preview" }
        func checkedSpeech() -> UInt64? {
            spoken.first {
                $0.time >= started && $0.text.localizedCaseInsensitiveContains("checked") &&
                    !$0.text.localizedCaseInsensitiveContains("not checked")
            }?.time
        }
        try await until("Recognised checked state") {
            self.node("Preview", .checkBox)?.state.isChecked == true && checkedSpeech() != nil
        }
        if actionPhases.contains(where: { $0.time >= started && $0.phase == .statePublishedLocally }),
           let spokenAt = checkedSpeech() {
            try await until("Full-frame publication after local checkbox feedback") {
                self.actionPhases.contains { $0.time >= spokenAt && $0.phase == .framePublished }
            }
        }
        guard navigation.currentID == node.id else { throw Failure("The checkbox lost its reading position.") }
        let count = try ledger().events.filter { $0.sequence > before && $0.control == "preview" }.count
        guard count == 1 else { throw Failure("Expected one checkbox action, saw \(count).") }
        let announcements = self.spoken.filter {
            $0.time >= started && $0.text.localizedCaseInsensitiveContains("checked") &&
                !$0.text.localizedCaseInsensitiveContains("not checked")
        }
        guard announcements.count == 1 else {
            throw Failure("Expected one checked-state announcement, saw \(announcements.count).")
        }
        if let spoken = checkedSpeech() {
            print("PASS Checkbox command to speech: \((spoken - started) / 1_000_000) ms")
            if let changed = actions.first?.uptimeNanoseconds, spoken >= changed {
                print("PASS Checkbox state change to speech: \((spoken - changed) / 1_000_000) ms")
            }
            for item in actionPhases.filter({ $0.time >= started && $0.time <= spoken }).prefix(40) {
                print("TRACE checkbox \(item.phase.rawValue) \((item.time - started) / 1_000_000) ms after command")
            }
        }
    }

    private func checkNativeButton() async throws {
        _ = try focus("Native status", .button)
        let before = try ledger().windows["primary"]?.state.nativePresses
        _ = navigation.activate()
        try await until("Native button action") { try self.ledger().windows["primary"]?.state.nativePresses == (before ?? 0) + 1 }
        print("PASS native action reached its control.")
    }

    private func checkPopup() async throws {
        let opener = try focus("Format", .popUpButton)
        _ = navigation.activate()
        try await until("Popup open with its genuine choices") {
            try self.ledger().windows["primary"]?.state.popupOpen == true && self.node("Large", .menuItem) != nil
        }
        _ = try focus("Small", .menuItem)
        guard let large = node("Large", .menuItem),
              navigation.quickArrow("downArrow", search: (["AXLink"], "links")), navigation.currentID == large.id else {
            throw Failure("Quick Nav's rotor kind intercepted Down in the open popup.")
        }
        try await command("updatePopup", window: "primary")
        try await until("Inserted choice became navigable") { self.node("Medium", .menuItem) != nil }
        guard navigation.currentID == large.id else { throw Failure("Popup insertion moved the reading cursor.") }
        _ = navigation.activate()
        try await until("Original choice selected after insertion") {
            try self.ledger().windows["primary"]?.state.format == "Large" && self.session.popupOpenerID == nil &&
                self.node("Format", .popUpButton)?.value == .text("Large")
        }
        guard navigation.currentID == opener.id else { throw Failure("The reading cursor did not return to Format.") }
        print("PASS dynamic popup preserved the choice and returned to its opener.")
    }

    private func checkList() async throws {
        guard try ledger().windows["primary"]?.state.selection == ["Local"] else {
            throw Failure("The fixture list must start with a single selection.")
        }
        _ = try focus("Remote", .listItem)
        guard navigation.select(extend: true) else { throw Failure("The recognised list offered no extended selection.") }
        try await until("Both rows selected and observed") {
            try self.ledger().windows["primary"]?.state.selection == ["Local", "Remote"] &&
                self.node("Local", .listItem)?.state.isSelected == true &&
                self.node("Remote", .listItem)?.state.isSelected == true
        }
        print("PASS a modifier click extended an initially single selection.")
        try await command("clearSelection", window: "primary")
        try await until("The empty list kept its rows") {
            try self.primaryState().selection.isEmpty && self.node("Archive", .listItem) != nil &&
                self.node("Local", .listItem)?.state.isSelected != true &&
                self.node("Remote", .listItem)?.state.isSelected != true
        }
        _ = try focus("Archive", .listItem)
        guard navigation.select(extend: true) else { throw Failure("The empty list offered no extended selection.") }
        try await until("A row was selected from the empty list") {
            try self.primaryState().selection == ["Archive"] && self.node("Archive", .listItem)?.state.isSelected == true
        }
        print("PASS the list accepted a first selection from zero selected rows.")
    }

    private func checkRadio() async throws {
        guard node("Studio", .radioButton)?.state.isChecked == true else {
            throw Failure("The initially selected radio button was not observed.")
        }
        _ = try focus("Field", .radioButton)
        _ = navigation.activate()
        try await until("Radio group switched its selection") {
            try self.primaryState().preset == "Field" && self.node("Field", .radioButton)?.state.isChecked == true &&
                self.node("Studio", .radioButton)?.state.isChecked == false
        }
        print("PASS choosing a radio button changed the group’s selected value.")
    }

    private func checkSlider(_ label: String, value: String?) async throws {
        let node = try focus(label, .slider)
        if let value {
            guard node.value == .text(value) else { throw Failure("Expected displayed \(label) value \(value).") }
        } else {
            guard case .approximatePosition(let position) = node.value, abs(position - 0.63) < 0.05 else {
                throw Failure("Expected an estimated Balance position near 63 percent.")
            }
        }
        let before = try primaryState()
        _ = navigation.interact()
        let started = ContinuousClock.now
        _ = navigation.quickArrow("upArrow", search: (["AXLink"], "links"))
        try await until("\(label) increased and reported a new value") {
            let state = try self.ledger().windows["primary"]?.state
            let increased = value != nil ? (state?.volume ?? 0) > before.volume : (state?.balance ?? 0) > before.balance
            return increased && self.node(label, .slider)?.value != nil && self.node(label, .slider)?.value != node.value
        }
        _ = navigation.stopInteracting()
        timing("\(label) command to new published value", since: started)
    }

    private func checkInspection() async throws {
        try await until("The Volume slider has a displayed value") { self.node("Volume", .slider)?.value != nil }
        let target = try focus("Volume", .slider)
        guard case .text(let value) = target.value else { throw Failure("Volume should have a displayed value.") }
        let percentage = value.hasSuffix("%") ? Int(value.dropLast().trimmingCharacters(in: .whitespaces)) : nil
        let spokenValue = percentage.map { Phrases.percent($0) } ?? value
        let before = try ledger().events.last?.sequence ?? 0
        let pointer = CGEvent(source: nil)?.location
        let requested = DispatchTime.now().uptimeNanoseconds
        guard navigation.inspectCurrent(expectedID: target.id) else { throw Failure("Inspection was not available.") }
        func reports(named name: String, since request: UInt64) -> [(text: String, time: UInt64, isPrivate: Bool)] {
            spoken.filter { $0.time >= request && $0.text.localizedCaseInsensitiveContains(name) &&
                $0.text.localizedCaseInsensitiveContains("Available actions") }
        }
        try await until("Private inspection reports the slider value and available actions") {
            reports(named: "Volume", since: requested).contains {
                $0.isPrivate && ($0.text.contains(value) || $0.text.contains(spokenValue)) &&
                    $0.text.localizedCaseInsensitiveContains("Increase") &&
                    $0.text.localizedCaseInsensitiveContains("Decrease")
            }
        }
        guard navigation.currentID == target.id, reports(named: "Volume", since: requested).count == 1 else {
            throw Failure("Inspection moved the reading cursor or repeated its report.")
        }

        let movedAt = DispatchTime.now().uptimeNanoseconds
        _ = navigation.inspectCurrent(expectedID: target.id)
        let preview = try focus("Preview", .checkBox)
        _ = navigation.inspectCurrent(expectedID: preview.id)
        try await until("The new cursor can be inspected") {
            reports(named: "Preview", since: movedAt).contains { $0.isPrivate }
        }
        guard session.scanNearby(id: preview.id) else { throw Failure("The nearby scan was not available.") }
        try await Task.sleep(for: .milliseconds(250))
        let activity = try ledger().events.filter { $0.sequence > before && $0.window == "primary" }
        let inputEvents: Set<String> = ["pointerDown", "pointerUp", "focus", "edit", "text", "activate"]
        guard reports(named: "Volume", since: movedAt).isEmpty, navigation.currentID == preview.id,
              CGEvent(source: nil)?.location == pointer,
              !activity.contains(where: { inputEvents.contains($0.kind) }) else {
            throw Failure("Inspection or the nearby scan lost the reading cursor or sent input to the fixture.")
        }
        print("PASS inspection spoke privately, dropped its stale result, and a nearby scan kept the cursor and sent no input.")
    }

    private func checkEditing() async throws {
        _ = try focus("Name", .editableText)
        _ = navigation.activate()
        try await until("Focus verified before typing") {
            try self.ledger().windows["primary"]?.state.focus == "name" && self.navigation.isEditing
        }
        let before = try primaryState()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, session.isCurrentWindow,
              navigation.isEditing, try ledger().front == "primary", try primaryState().focus == "name" else {
            throw Failure("The fixture lost focus before typing.")
        }
        // Deliver one character directly to the fixture PID. This probe does not install a keyboard tap.
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
            event.flags = []
            var text: [UniChar] = [33]
            event.keyboardSetUnicodeString(stringLength: text.count, unicodeString: &text)
            event.postToPid(pid)
        }
        try await until("Only the focused field received typing") {
            let state = try self.ledger().windows["primary"]?.state
            return state?.name == before.name + "!" && state?.comment == before.comment
        }
        try await command("focusOther", window: "primary")
        try await until("Reader left editing when focus moved") { !self.navigation.isEditing }
        print("PASS focus was verified and retired, typing reached only its field.")
    }

    private func checkRecognizedChooser() async throws {
        guard let preview = node("Preview", .checkBox), let other = session.nodes.first(where: { $0.id != preview.id }),
              let down = KeyboardGesture(identifier: "kb:downArrow"),
              let right = KeyboardGesture(identifier: "kb:rightArrow"),
              let enter = KeyboardGesture(identifier: "kb:enter") else {
            throw Failure("The chooser fixture needs Preview, another item and menu keys.")
        }
        let menu = TurnOverMenu.shared
        defer { if menu.isOpen { menu.close() } }
        let before = try primaryState()
        let receipt = try ledger().events.last?.sequence ?? 0

        func selectPreview() throws {
            let speechStart = spoken.count
            for character in "preview" {
                guard let key = KeyboardGesture(identifier: "kb:\(character)") else { throw Failure("Could not form a filter key.") }
                menu.handle(key)
            }
            guard let count = menu.debugPosition?.count else { throw Failure("The recognised list did not open.") }
            for _ in 0..<count {
                if let title = menu.debugPosition?.title, title.localizedCaseInsensitiveContains("Preview"),
                   title.localizedCaseInsensitiveContains(Role.checkBox.displayString) {
                    guard spoken.dropFirst(speechStart).contains(where: {
                        $0.isPrivate && $0.text.localizedCaseInsensitiveContains("Preview")
                    }) else { throw Failure("The list did not speak the recognised name privately.") }
                    menu.handle(enter)
                    guard !menu.isOpen, navigation.currentID == preview.id else {
                        throw Failure("Selecting a recognised list item did not move the reading cursor.")
                    }
                    return
                }
                menu.handle(down)
            }
            throw Failure("Preview was missing from the recognised list.")
        }

        try focus(other)
        ItemChooser.open(live: navigation)
        try selectPreview()

        try focus(other)
        guard ItemChooser.openRecognizedRotor(live: navigation) else { throw Failure("The recognised rotor did not open.") }
        for _ in 0..<16 {
            if menu.debugOutline().components(separatedBy: "\n").contains(where: {
                $0.localizedCaseInsensitiveContains("Preview") && $0.localizedCaseInsensitiveContains(Role.checkBox.displayString)
            }) { break }
            menu.handle(right)
        }
        try selectPreview()

        let after = try primaryState()
        let posted = try ledger().events.contains { $0.sequence > receipt && ["pointerDown", "pointerUp", "tab"].contains($0.kind) }
        guard !posted, after.preview == before.preview, after.focus == before.focus else {
            throw Failure("The recognised chooser sent input or moved the app's focus.")
        }
        print("PASS the item chooser and rotor filtered to Preview, moved only the reading cursor and kept its speech private.")
    }

    private func checkApplicationKeyboard() async throws {
        try await command("focusOther", window: "primary")
        guard let tab = KeyboardGesture(identifier: "kb:tab"), let right = KeyboardGesture(identifier: "kb:rightArrow") else {
            throw Failure("Could not create the application navigation keys.")
        }
        let before = try ledger().events.last?.sequence ?? 0
        let oldPoster = KeyboardGesture.poster
        let pid = self.pid
        KeyboardGesture.poster = { key in
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key.keyCode), keyDown: down) else { continue }
                event.flags = key.flags
                event.postToPid(pid)
            }
        }
        defer {
            navigation.useApplicationKeyboard(false)
            KeyboardGesture.poster = oldPoster
        }
        let origin = try focus("Comment", .editableText)
        guard ArrowQuickNav.ownsArrows(whenConfigured: true, in: navigation) else {
            throw Failure("Quick Nav did not own arrows in screen recognition navigation.")
        }
        navigation.useApplicationKeyboard(true)
        guard !ArrowQuickNav.ownsArrows(whenConfigured: true, in: navigation),
              navigation.currentID == origin.id, navigation.queuePlainKey(tab) else {
            throw Failure("Application keyboard navigation did not take Tab or release Quick Nav's arrows.")
        }
        try await until("The application handled Tab and the reader followed its visual focus") {
            guard let name = self.node("Name", .editableText) else { return false }
            return try self.primaryState().focus == "name" && self.navigation.currentID == name.id
        }
        let keys = try ledger().events.filter { $0.sequence > before && $0.window == "primary" && $0.kind == "tab" }
        guard keys.count == 1 else { throw Failure("The fixture did not receive exactly one Tab.") }
        guard navigation.queuePlainKey(right) else { throw Failure("Application keyboard navigation did not take Right.") }
        try await until("The fixture received Right") {
            try self.ledger().events.contains { $0.sequence > before && $0.window == "primary" && $0.kind == "rightArrow" }
        }
        let arrows = try ledger().events.filter { $0.sequence > before && $0.window == "primary" && $0.kind == "rightArrow" }
        navigation.useApplicationKeyboard(false)
        guard arrows.count == 1, ArrowQuickNav.ownsArrows(whenConfigured: true, in: navigation) else {
            throw Failure("Right reached the app more than once or Quick Nav did not resume.")
        }
        print("PASS the app handled Tab and Right with Quick Nav enabled, and the reading cursor followed the Tab focus.")
    }

    private func checkResize() async throws {
        let target = try focus("Preview", .checkBox)
        let original = try primaryWindow()
        try await command("move", window: "primary")
        let moved = try primaryWindow()
        guard moved.windowID == original.windowID, moved.bounds.origin != original.bounds.origin,
              moved.bounds.size == original.bounds.size else {
            throw Failure("The fixture did not move the same window.")
        }
        try await verifyPreview(target.id, in: moved, after: "the window moved")
        print("PASS the reading cursor stayed on Preview after moving the window.")

        try await command("resizeGuest", window: "primary")
        let resized = try primaryWindow()
        guard resized.windowID == moved.windowID, resized.bounds.size != moved.bounds.size,
              !resized.screenPreview.intersects(moved.screenPreview) else {
            throw Failure("The letterboxed guest did not move Preview out of its old hit region.")
        }
        try await verifyPreview(target.id, in: resized, after: "the letterboxed guest resized")

        let before = try ledger().events.last?.sequence ?? 0
        _ = navigation.activate()
        try await until("A click reached the resized Preview and TurnOver observed its new state") {
            let current = try self.ledger()
            let expected = !resized.state.preview
            return current.windows["primary"]?.state.preview == expected &&
                self.node("Preview", .checkBox)?.state.isChecked == expected &&
                current.events.contains { $0.sequence > before && $0.window == "primary" &&
                    $0.control == "preview" && $0.kind == "toggle" && $0.value == String(expected) }
        }
        let receipts = try ledger().events.filter { $0.sequence > before }
        guard receipts.filter({ $0.control == "preview" && $0.kind == "toggle" }).count == 1,
              receipts.filter({ $0.window == "primary" && $0.kind == "pointerDown" }).count == 1,
              receipts.filter({ $0.window == "primary" && $0.kind == "pointerUp" }).count == 1,
              navigation.currentID == target.id else {
            throw Failure("The action after resizing did not produce one pointer click at the retained control.")
        }
        print("PASS the letterboxed guest retained focus and received one click at Preview's new position.")

        try await command("restoreGuest", window: "primary")
        let restored = try primaryWindow()
        guard restored.windowID == moved.windowID, restored.bounds == moved.bounds,
              restored.screenPreview == moved.screenPreview else {
            throw Failure("The fixture did not restore the guest's original size and target geometry.")
        }
        try await verifyPreview(target.id, in: restored, after: "the guest size was restored")
    }

    private func verifyPreview(_ id: UInt64, in window: Ledger.Window, after transition: String) async throws {
        do {
            try await until("Preview geometry updated after \(transition)") {
                guard let hit = self.node("Preview", .checkBox)?.observation.hitRect else { return false }
                return window.screenPreview.insetBy(dx: -2, dy: -2).contains(CGPoint(x: hit.midX, y: hit.midY))
            }
        } catch {
            let latest = try? primaryWindow()
            let preview = node("Preview", .checkBox)
            print("Expected fixture window \(window.windowID) at \(window.bounds), Preview at \(window.screenPreview), checked \(window.state.preview).")
            print("Latest fixture window \(String(describing: latest?.windowID)) at \(String(describing: latest?.bounds)), " +
                  "Preview at \(String(describing: latest?.screenPreview)), checked \(String(describing: latest?.state.preview)).")
            print("TurnOver hit \(String(describing: preview?.observation.hitRect)), bounds \(String(describing: preview?.bounds)), " +
                  "checked \(String(describing: preview?.state.isChecked)), item \(String(describing: preview?.id)), " +
                  "cursor \(String(describing: navigation.currentID)).")
            throw error
        }
        guard node("Preview", .checkBox)?.id == id, navigation.currentID == id else {
            throw Failure("The reading cursor left Preview after \(transition). Tree: \(summary()).")
        }
    }

    private func checkWindowSwitch() async throws {
        let old = try focus("Preview", .checkBox)
        let before = try ledger().events.filter { $0.control == "preview" }.count
        try await command("cover", window: "primary")
        session.perform(.activate, on: old.id)
        try await Task.sleep(for: .milliseconds(350))
        guard try ledger().events.filter({ $0.control == "preview" }).count == before else {
            throw Failure("A click reached the covered checkbox.")
        }
        try await command("uncover", window: "primary")
        print("PASS the covered target received no click.")
        try await command("front", window: "secondary")
        guard try ledger().front == "secondary" else { throw Failure("Second window never became frontmost.") }
        session.perform(.activate, on: old.id)
        try await Task.sleep(for: .milliseconds(450))
        let after = try ledger().events.filter { $0.control == "preview" }.count
        guard after == before else { throw Failure("A stale action reached a control after the window switch.") }
        print("PASS no stale click reached the same-process replacement window.")
        try await command("front", window: "primary")
        try await until("The original window recovered its reading cursor") {
            guard let preview = self.node("Preview", .checkBox) else { return false }
            return self.navigation.currentID == preview.id && preview.id != old.id
        }
        print("PASS the original window restores its reading place with a fresh target identity.")
    }

    private func command(_ operation: String, window: String) async throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            throw Failure("Stopped because the fixture left the foreground.")
        }
        serial += 1
        let command = Command(serial: serial, operation: operation, window: window)
        try JSONEncoder().encode(command).write(to: directory.appendingPathComponent("control.json"), options: .atomic)
        try await until("Fixture acknowledged \(operation)") { try self.ledger().lastCommand == command.serial }
    }

    private func until(_ description: String, condition: () throws -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(8)
        while .now < end {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                throw Failure("Stopped because the fixture left the foreground.")
            }
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        let tail = spoken.suffix(4).map(\.text).joined(separator: " / ")
        throw Failure("\(description) timed out. Recent speech: \(tail). Tree: \(summary()).")
    }

    private func primaryWindow() throws -> Ledger.Window {
        guard let window = try ledger().windows["primary"] else { throw Failure("Primary fixture window disappeared.") }
        return window
    }

    private func primaryState() throws -> Ledger.Window.State { try primaryWindow().state }

    private func summary() -> String {
        session.nodes.prefix(24).map { item in
            let description = "\(item.label) (\(item.role.rawValue))"
            guard item.observation.visualCandidateRole != nil else { return description }
            return description + (item.observation.allowsVisualVerification ? " hover eligible" : " read-only hint")
        }.joined(separator: ", ")
    }

    private func timing(_ description: String, since start: ContinuousClock.Instant) {
        let duration = start.duration(to: .now).components
        let milliseconds = Int(duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000)
        print("PASS \(description): \(milliseconds) ms")
    }
}
