// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

private enum Mode: String, Codable { case canvas, native, hybrid, glyphs }

private enum Layout {
    static let frame = CGRect(x: 0, y: 0, width: 640, height: 500)
    static let letterboxSize = CGSize(width: 800, height: 535)
    static let apply = CGRect(x: 43, y: 46, width: 94, height: 28)
    static let preview = CGRect(x: 43, y: 94, width: 18, height: 18)
    static let format = CGRect(x: 115, y: 130, width: 148, height: 29)
    static let popup = CGRect(x: 116, y: 166, width: 149, height: 107)
    static let list = CGRect(x: 386, y: 149, width: 177, height: 96)
    static let volume = CGRect(x: 116, y: 270, width: 218, height: 24)
    static let balance = CGRect(x: 116, y: 310, width: 218, height: 24)
    static let name = CGRect(x: 116, y: 360, width: 226, height: 27)
    static let comment = CGRect(x: 116, y: 401, width: 226, height: 27)
    static let nativeStatus = CGRect(x: 386, y: 354, width: 125, height: 32)
    static let studio = CGRect(x: 386, y: 291, width: 18, height: 18)
    static let field = CGRect(x: 386, y: 324, width: 18, height: 18)
    static let destinations = ["Local", "Remote", "Archive"]

    struct Glyph {
        let name: String
        let symbol: String
        let bounds: CGRect
        let actionable: Bool
    }

    static let glyphs: [Glyph] = [
        Glyph(name: "Search", symbol: "magnifyingglass", bounds: CGRect(x: 40, y: 27, width: 26, height: 26), actionable: true),
        Glyph(name: "Folder", symbol: "folder", bounds: CGRect(x: 72, y: 27, width: 26, height: 26), actionable: true),
        Glyph(name: "Preview", symbol: "play.fill", bounds: CGRect(x: 104, y: 27, width: 26, height: 26), actionable: true),
        Glyph(name: "Decoration", symbol: "magnifyingglass", bounds: CGRect(x: 136, y: 27, width: 26, height: 26), actionable: false),
        Glyph(name: "Refresh", symbol: "arrow.clockwise", bounds: CGRect(x: 168, y: 27, width: 26, height: 26), actionable: true),
        Glyph(name: "Isolated Search", symbol: "magnifyingglass", bounds: CGRect(x: 375, y: 168, width: 26, height: 26), actionable: true)
    ]

    static func menuRow(_ index: Int) -> CGRect {
        CGRect(x: popup.minX + 4, y: popup.minY + 6 + CGFloat(index) * 25, width: popup.width - 8, height: 25)
    }

    static func listRow(_ index: Int) -> CGRect {
        CGRect(x: list.minX + 5, y: list.minY + 7 + CGFloat(index) * 27, width: list.width - 10, height: 27)
    }
}

private struct State: Codable {
    var checkboxLabel = "Preview"
    var preview = false
    var format = "Original"
    var options = ["Original", "Small", "Large"]
    var popupOpen = false
    var selection = ["Local"]
    var preset = "Studio"
    var volume = 42
    var balance = 63
    var name = "Sample title"
    var comment = "Public example"
    var focus: String? = nil
    var applies = 0
    var nativePresses = 0
}

private struct Event: Codable {
    let sequence: Int
    let uptimeNanoseconds: UInt64
    let window: String
    let control: String
    let kind: String
    let value: String
}

private struct Command: Decodable {
    let serial: Int
    let operation: String
    let window: String?
}

@MainActor
private final class FixtureWindow: NSObject, NSWindowDelegate, NSTextFieldDelegate, NSMenuDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let id: String
    let window: NSWindow
    let view: FixtureView
    var state = State()
    var didChange: ((String, String, String, String) -> Void)?
    private var preview: NSButton?
    private var nativeStatus: NSButton?
    private var popup: NSPopUpButton?
    private var nameField: NSTextField?
    private var commentField: NSTextField?
    private var volumeValue: NSTextField?
    private var radioButtons: [NSButton] = []
    private var destinationTable: NSTableView?
    private var frameBeforeGuestResize: CGRect?

    init(id: String, mode: Mode, appearance: NSAppearance) {
        self.id = id
        view = FixtureView(mode: mode)
        window = NSWindow(contentRect: Layout.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "TurnOver Screen Fixture \(id)"
        window.identifier = NSUserInterfaceItemIdentifier(id)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = view
        window.delegate = self
        view.owner = self
        if mode == .native { addNativeControls() }
        if mode == .native || mode == .hybrid {
            let status = NSButton(title: "Native status", target: self, action: #selector(pressNative))
            nativeStatus = status
            add(status, at: Layout.nativeStatus)
        }
        window.initialFirstResponder = view
        if mode == .glyphs { window.acceptsMouseMovedEvents = true }
    }

    func record(_ control: String, _ kind: String, _ value: String = "") {
        view.needsDisplay = true
        didChange?(id, control, kind, value)
    }

    func setFocus(_ focus: String?) {
        guard state.focus != focus else { return }
        state.focus = focus
        record(focus ?? "window", "focus", focus ?? "none")
    }

    func focusOther() {
        if let commentField { window.makeFirstResponder(commentField) }
        else { window.makeFirstResponder(view); setFocus("comment") }
    }

    func changeOptions(replacing: Bool) {
        if replacing {
            guard let index = state.options.firstIndex(of: "Small") else { return }
            state.options[index] = "Compact"
        } else {
            guard !state.options.contains("Medium") else { return }
            state.options.insert("Medium", at: min(2, state.options.count))
        }
        if let popup {
            popup.removeAllItems()
            popup.addItems(withTitles: state.options)
            popup.selectItem(withTitle: state.format)
        }
        record("format", "options", state.options.joined(separator: ","))
    }

    func replaceCheckbox() {
        state.checkboxLabel = "Share externally"
        preview?.title = state.checkboxLabel
        record("preview", "label", state.checkboxLabel)
    }

    func clearSelection() {
        destinationTable?.deselectAll(nil)
        setDestinations([])
    }

    func setDestinations(_ selection: [String]) {
        guard state.selection != selection else { return }
        state.selection = selection
        record("destinations", "select", selection.joined(separator: ","))
    }

    func windowDidBecomeKey(_ notification: Notification) { record("window", "front") }
    func windowDidResignKey(_ notification: Notification) { record("window", "resign") }
    func windowDidMove(_ notification: Notification) { record("window", "move") }
    func windowDidResize(_ notification: Notification) {
        updateGuestLayout()
        record("window", "resize")
    }

    func resizeGuest() {
        guard view.mode != .native, frameBeforeGuestResize == nil, let screen = window.screen else { return }
        let original = window.frame
        let available = screen.visibleFrame.insetBy(dx: 12, dy: 12)
        let proposed = window.frameRect(forContentRect: CGRect(origin: .zero, size: Layout.letterboxSize))
        let width = min(proposed.width, available.width)
        let height = min(proposed.height, available.height)
        let x = min(max(original.minX, available.minX), available.maxX - width)
        let y = min(max(original.maxY - height, available.minY), available.maxY - height)
        frameBeforeGuestResize = original
        view.letterboxed = true
        window.setFrame(CGRect(x: x, y: y, width: width, height: height), display: true)
        updateGuestLayout()
    }

    func restoreGuest() {
        guard let frame = frameBeforeGuestResize else { return }
        frameBeforeGuestResize = nil
        view.letterboxed = false
        window.setFrame(frame, display: true)
        updateGuestLayout()
    }

    var screenPreview: CGRect { screenRect(Layout.preview) }

    var screenGlyphs: [String: CGRect] {
        guard view.mode == .glyphs else { return [:] }
        return Dictionary(uniqueKeysWithValues: Layout.glyphs.map { ($0.name, screenRect($0.bounds)) })
    }

    private func screenRect(_ rect: CGRect) -> CGRect {
        let local = view.convert(view.displayRect(rect), to: nil)
        let screen = window.convertToScreen(local)
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: screen.minX, y: top - screen.maxY, width: screen.width, height: screen.height)
    }

    private func updateGuestLayout() {
        nativeStatus?.frame = view.displayRect(Layout.nativeStatus)
        view.needsDisplay = true
    }

    private func add(_ control: NSView, at frame: CGRect) {
        control.frame = frame
        view.addSubview(control)
    }

    private func addNativeControls() {
        add(NSButton(title: "Apply", target: self, action: #selector(pressApply)), at: Layout.apply)
        let check = NSButton(checkboxWithTitle: state.checkboxLabel, target: self, action: #selector(changePreview(_:)))
        preview = check
        add(check, at: CGRect(x: 42, y: 90, width: 160, height: 26))

        let popup = NSPopUpButton(frame: .zero)
        popup.addItems(withTitles: state.options)
        popup.setAccessibilityLabel("Format")
        popup.target = self
        popup.action = #selector(changeFormat(_:))
        popup.menu?.delegate = self
        self.popup = popup
        add(popup, at: Layout.format)

        let list = NSTableView()
        list.headerView = nil
        list.rowHeight = 27
        list.allowsMultipleSelection = true
        list.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("destination")))
        list.tableColumns.first?.width = Layout.list.width - 3
        list.setAccessibilityLabel("Destinations")
        list.dataSource = self
        let scroll = NSScrollView(frame: Layout.list)
        scroll.borderType = .lineBorder
        scroll.documentView = list
        add(scroll, at: Layout.list)
        list.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        list.delegate = self
        destinationTable = list

        for (label, rect) in [("Studio", Layout.studio), ("Field", Layout.field)] {
            let radio = NSButton(radioButtonWithTitle: label, target: self, action: #selector(changePreset(_:)))
            radio.state = label == state.preset ? .on : .off
            radioButtons.append(radio)
            add(radio, at: CGRect(x: rect.minX, y: rect.minY - 4, width: 125, height: 26))
        }

        let volume = NSSlider(value: Double(state.volume), minValue: 0, maxValue: 100, target: self, action: #selector(changeSlider(_:)))
        volume.tag = 1
        volume.isContinuous = true
        volume.setAccessibilityLabel("Volume")
        add(volume, at: Layout.volume)
        let value = NSTextField(labelWithString: "\(state.volume)%")
        volumeValue = value
        add(value, at: CGRect(x: 350, y: Layout.volume.minY + 4, width: 45, height: 19))
        let balance = NSSlider(value: Double(state.balance), minValue: 0, maxValue: 100, target: self, action: #selector(changeSlider(_:)))
        balance.tag = 2
        balance.isContinuous = true
        balance.setAccessibilityLabel("Balance")
        add(balance, at: Layout.balance)

        let name = NSTextField(string: state.name)
        name.tag = 1
        name.setAccessibilityLabel("Name")
        name.delegate = self
        nameField = name
        add(name, at: Layout.name)
        let comment = NSTextField(string: state.comment)
        comment.tag = 2
        comment.setAccessibilityLabel("Comment")
        comment.delegate = self
        commentField = comment
        add(comment, at: Layout.comment)
    }

    @objc func pressApply() { state.applies += 1; record("apply", "press", String(state.applies)) }
    @objc private func pressNative() { state.nativePresses += 1; record("native", "press", String(state.nativePresses)) }

    @objc private func changePreview(_ sender: NSButton) {
        state.preview = sender.state == .on
        record("preview", "toggle", String(state.preview))
    }

    @objc private func changeFormat(_ sender: NSPopUpButton) {
        guard let choice = sender.titleOfSelectedItem else { return }
        state.format = choice
        record("format", "choose", choice)
    }

    func menuWillOpen(_ menu: NSMenu) { state.popupOpen = true; record("format", "open") }
    func menuDidClose(_ menu: NSMenu) { state.popupOpen = false; record("format", "close") }

    @objc private func changePreset(_ sender: NSButton) { setPreset(sender.title) }

    func setPreset(_ preset: String) {
        guard state.preset != preset else { return }
        state.preset = preset
        for radio in radioButtons { radio.state = radio.title == preset ? .on : .off }
        record("preset", "choose", preset)
    }

    @objc private func changeSlider(_ sender: NSSlider) { setSlider(sender.tag == 1 ? "volume" : "balance", to: sender.integerValue) }

    func setSlider(_ id: String, to value: Int) {
        if id == "volume" {
            guard state.volume != value else { return }
            state.volume = value
            volumeValue?.stringValue = "\(value)%"
        } else {
            guard state.balance != value else { return }
            state.balance = value
        }
        record(id, "value", String(value))
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        setFocus(field.tag == 1 ? "name" : "comment")
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        let id = field.tag == 1 ? "name" : "comment"
        setFocus(id)
        setText(id, to: field.stringValue)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        if state.focus == (field.tag == 1 ? "name" : "comment") { setFocus(nil) }
    }

    func setText(_ id: String, to value: String) {
        if id == "name" {
            guard value != state.name else { return }
            state.name = value
        } else {
            guard value != state.comment else { return }
            state.comment = value
        }
        record(id, "text", value)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { Layout.destinations.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        NSTextField(labelWithString: Layout.destinations[row])
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let table = notification.object as? NSTableView else { return }
        setDestinations(table.selectedRowIndexes.map { Layout.destinations[$0] })
    }
}

@MainActor
private final class FixtureView: NSView {
    let mode: Mode
    weak var owner: FixtureWindow?
    var letterboxed = false
    private var activeSlider: String?
    private var pointerDown: CGPoint?
    private var glyphTracking: NSTrackingArea?
    private var hoveredGlyph: String?

    init(mode: Mode) { self.mode = mode; super.init(frame: Layout.frame) }
    required init?(coder: NSCoder) { fatalError("Use init(mode:)") }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard mode == .glyphs else { return }
        if let glyphTracking { removeTrackingArea(glyphTracking) }
        let tracking = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
                                      owner: self, userInfo: nil)
        glyphTracking = tracking
        addTrackingArea(tracking)
    }

    override func mouseMoved(with event: NSEvent) {
        guard mode == .glyphs else { return }
        let point = guestPoint(convert(event.locationInWindow, from: nil))
        setHoveredGlyph(Layout.glyphs.first { $0.bounds.contains(point) }?.name)
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { setHoveredGlyph(nil) }

    private func setHoveredGlyph(_ name: String?) {
        guard hoveredGlyph != name else { return }
        hoveredGlyph = name
        owner?.record("toolbar", "hover", name ?? "")
        needsDisplay = true
    }

    private var dark: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    private var ink: NSColor { dark ? .white : NSColor(white: 0.08, alpha: 1) }
    private var paper: NSColor { NSColor(white: dark ? 0.15 : 0.97, alpha: 1) }
    private var border: NSColor { NSColor(white: dark ? 0.74 : 0.21, alpha: 1) }
    private let blue = NSColor(srgbRed: 0.08, green: 0.37, blue: 0.87, alpha: 1)

    private var guestScale: CGFloat {
        guard letterboxed else { return 1 }
        return min(bounds.width / Layout.frame.width, bounds.height / Layout.frame.height)
    }

    private var guestOrigin: CGPoint {
        guard letterboxed else { return .zero }
        return CGPoint(x: (bounds.width - Layout.frame.width * guestScale) / 2,
                       y: (bounds.height - Layout.frame.height * guestScale) / 2)
    }

    func displayRect(_ rect: CGRect) -> CGRect {
        let scale = guestScale, origin = guestOrigin
        return CGRect(x: origin.x + rect.minX * scale, y: origin.y + rect.minY * scale,
                      width: rect.width * scale, height: rect.height * scale)
    }

    private func guestPoint(_ point: CGPoint) -> CGPoint {
        let scale = guestScale, origin = guestOrigin
        return CGPoint(x: (point.x - origin.x) / scale, y: (point.y - origin.y) / scale)
    }

    override func draw(_ dirtyRect: NSRect) {
        if letterboxed { NSColor.black.setFill(); bounds.fill() }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let transform = NSAffineTransform()
        transform.translateX(by: guestOrigin.x, yBy: guestOrigin.y)
        transform.scale(by: guestScale)
        transform.concat()
        paper.setFill(); (letterboxed ? Layout.frame : bounds).fill()
        guard let state = owner?.state else { return }
        if mode == .glyphs { drawGlyphToolbar(); return }
        text("Export settings", at: CGPoint(x: 43, y: 14), size: 21)
        label("Format", atY: 135)
        text("Destinations", at: CGPoint(x: 386, y: 115))
        text("Preset", at: CGPoint(x: 386, y: 251))
        label("Volume", atY: 272)
        label("Balance", atY: 312)
        label("Name", atY: 364)
        label("Comment", atY: 405)
        guard mode != .native else { return }
        box(Layout.apply, fill: blue)
        text("Apply", at: CGPoint(x: 71, y: 51), color: .white)
        let checkedFill = dark ? NSColor(white: 0.73, alpha: 1) : blue
        box(Layout.preview, fill: state.preview ? checkedFill : NSColor(white: dark ? 0.68 : 0.45, alpha: 1), radius: 1)
        if state.preview { drawCheck() }
        text(state.checkboxLabel, at: CGPoint(x: 79, y: 92))
        box(Layout.format, fill: paper, outline: border)
        text(state.format, at: CGPoint(x: 125, y: 135))
        drawChevron(at: CGPoint(x: 249, y: 144))
        box(Layout.list, fill: paper, outline: border, radius: 1)
        for (index, destination) in Layout.destinations.enumerated() {
            let row = Layout.listRow(index)
            drawRow(destination, at: row.insetBy(dx: 0, dy: 3), selected: state.selection.contains(destination))
            if index < Layout.destinations.count - 1 {
                box(CGRect(x: Layout.list.minX + 3, y: row.maxY, width: Layout.list.width - 6, height: 1),
                    fill: border, radius: 0)
            }
        }
        radio(Layout.studio, label: "Studio", selected: state.preset == "Studio")
        radio(Layout.field, label: "Field", selected: state.preset == "Field")
        slider(Layout.volume, value: state.volume)
        if dark {
            box(CGRect(x: 347, y: 269, width: 51, height: 25), fill: NSColor(white: 0.88, alpha: 1), radius: 12)
        }
        text("\(state.volume)%", at: CGPoint(x: 351, y: 271), size: 18, color: dark ? .black : nil)
        slider(Layout.balance, value: state.balance)
        field(Layout.name, value: state.name, focused: state.focus == "name")
        field(Layout.comment, value: state.comment, focused: state.focus == "comment")
        if state.popupOpen {
            box(Layout.popup, fill: paper, outline: border, radius: 1)
            for (index, option) in state.options.enumerated() {
                drawRow(option, at: Layout.menuRow(index), selected: option == state.format)
            }
        }
    }

    private func drawGlyphToolbar() {
        for item in Layout.glyphs {
            let hovered = item.actionable && item.name == hoveredGlyph
            if hovered {
                let highlight = NSColor(white: dark ? 0.34 : 0.82, alpha: 1)
                box(item.bounds.insetBy(dx: 2, dy: 2), fill: highlight, outline: border, radius: 2, lineWidth: 1)
                let tooltip = CGRect(x: item.bounds.minX, y: item.bounds.maxY + 15, width: 78, height: 22)
                let tooltipBacking = NSColor(white: dark ? 0.35 : 0.80, alpha: 1)
                box(tooltip, fill: tooltipBacking, outline: border, radius: 2, lineWidth: 1)
                text(item.name, at: CGPoint(x: tooltip.minX + 5, y: tooltip.minY + 3), size: 12)
            }
            let configuration = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
                .applying(NSImage.SymbolConfiguration(paletteColors: [ink]))
            guard let symbol = NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration) else { continue }
            let size = symbol.size
            let imageBounds = CGRect(x: item.bounds.midX - size.width / 2, y: item.bounds.midY - size.height / 2,
                                     width: size.width, height: size.height)
            symbol.draw(in: imageBounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }

    private func drawRow(_ value: String, at rect: CGRect, selected: Bool) {
        if selected { box(rect, fill: blue, radius: 0) }
        text(value, at: CGPoint(x: rect.minX + 9, y: rect.minY + 3), color: selected ? .white : ink)
    }

    private func box(_ rect: CGRect, fill: NSColor, outline: NSColor? = nil, radius: CGFloat = 4, lineWidth: CGFloat = 1.4) {
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        fill.setFill(); path.fill()
        if let outline { outline.setStroke(); path.lineWidth = lineWidth; path.stroke() }
    }

    private func text(_ value: String, at point: CGPoint, size: CGFloat = 15, color: NSColor? = nil) {
        (value as NSString).draw(at: point, withAttributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: color ?? ink])
    }

    private func label(_ value: String, atY y: CGFloat) {
        let width = (value as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 15)]).width
        text(value, at: CGPoint(x: Layout.format.minX - 12 - width, y: y))
    }

    private func drawChevron(at point: CGPoint) {
        let path = NSBezierPath()
        path.move(to: CGPoint(x: point.x - 5, y: point.y - 2))
        path.line(to: CGPoint(x: point.x, y: point.y + 2))
        path.line(to: CGPoint(x: point.x + 5, y: point.y - 2))
        path.lineWidth = 2
        ink.setStroke(); path.stroke()
    }

    private func drawCheck() {
        let box = Layout.preview
        let path = NSBezierPath()
        path.move(to: CGPoint(x: box.minX + 4, y: box.minY + 9))
        path.line(to: CGPoint(x: box.minX + 8, y: box.minY + 13))
        path.line(to: CGPoint(x: box.minX + 14, y: box.minY + 5))
        path.lineWidth = 2
        (dark ? NSColor.black : .white).setStroke(); path.stroke()
    }

    private func slider(_ rect: CGRect, value: Int) {
        box(CGRect(x: rect.minX, y: rect.midY - 2, width: rect.width, height: 4), fill: border, radius: 1)
        let x = rect.minX + rect.width * CGFloat(value) / 100
        box(CGRect(x: x - 8, y: rect.midY - 8, width: 16, height: 16), fill: blue, radius: 8)
    }

    private func radio(_ rect: CGRect, label: String, selected: Bool) {
        let ring = NSBezierPath(ovalIn: rect)
        paper.setFill(); ring.fill()
        border.setStroke(); ring.lineWidth = 1.5; ring.stroke()
        if selected {
            blue.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 5, dy: 5)).fill()
        }
        text(label, at: CGPoint(x: rect.maxX + 18, y: rect.minY - 1))
    }

    private func field(_ rect: CGRect, value: String, focused: Bool) {
        box(rect, fill: paper, outline: focused ? blue : border, radius: 1, lineWidth: focused ? 3 : 1.4)
        text(value, at: CGPoint(x: rect.minX + 6, y: rect.minY + 4))
    }

    override func mouseDown(with event: NSEvent) {
        guard mode != .native, let owner else { return }
        let point = convert(event.locationInWindow, from: nil)
        recordPointer(point, kind: "pointerDown", in: owner)
        window?.makeFirstResponder(self)
        let target = guestPoint(point)
        pointerDown = target
        if mode == .glyphs { return }
        guard !owner.state.popupOpen else { return }
        if Layout.volume.contains(target) { activeSlider = "volume" }
        else if Layout.balance.contains(target) { activeSlider = "balance" }
        if activeSlider != nil { moveSlider(to: target) }
    }

    override func mouseDragged(with event: NSEvent) {
        moveSlider(to: guestPoint(convert(event.locationInWindow, from: nil)))
    }

    override func mouseUp(with event: NSEvent) {
        defer { pointerDown = nil; activeSlider = nil }
        guard mode != .native, let owner, let down = pointerDown else { return }
        let rawPoint = convert(event.locationInWindow, from: nil)
        recordPointer(rawPoint, kind: "pointerUp", in: owner)
        let point = guestPoint(rawPoint)
        if activeSlider != nil { moveSlider(to: point); return }
        func hit(_ rect: CGRect) -> Bool { rect.contains(down) && rect.contains(point) }
        if mode == .glyphs {
            if let item = Layout.glyphs.first(where: { $0.actionable && hit($0.bounds) }) {
                owner.record("toolbar", "activate", item.name)
            }
            return
        }
        if owner.state.popupOpen {
            if let option = owner.state.options.enumerated().first(where: { hit(Layout.menuRow($0.offset)) })?.element {
                owner.state.format = option
                owner.record("format", "choose", option)
            }
            closePopup(owner)
            return
        }
        if hit(Layout.name) { owner.setFocus("name"); return }
        if hit(Layout.comment) { owner.setFocus("comment"); return }
        owner.setFocus(nil)
        if hit(Layout.apply) { owner.pressApply() }
        else if hit(Layout.preview) {
            owner.state.preview.toggle()
            owner.record("preview", "toggle", String(owner.state.preview))
        } else if hit(Layout.format) {
            owner.state.popupOpen = true
            owner.record("format", "open")
        } else if hit(Layout.studio) {
            owner.setPreset("Studio")
        } else if hit(Layout.field) {
            owner.setPreset("Field")
        } else if let option = Layout.destinations.enumerated().first(where: { hit(Layout.listRow($0.offset)) })?.element {
            var selection = Set(owner.state.selection)
            if event.modifierFlags.intersection([.command, .control]).isEmpty { selection = [option] }
            else if !selection.insert(option).inserted { selection.remove(option) }
            owner.setDestinations(Layout.destinations.filter { selection.contains($0) })
        }
    }

    private func moveSlider(to point: CGPoint) {
        guard let owner, let sliderID = activeSlider else { return }
        let rect = sliderID == "volume" ? Layout.volume : Layout.balance
        let value = Int((min(1, max(0, (point.x - rect.minX) / rect.width)) * 100).rounded())
        owner.setFocus(nil)
        owner.setSlider(sliderID, to: value)
    }

    private func recordPointer(_ point: CGPoint, kind: String, in owner: FixtureWindow) {
        owner.record("window", kind, "\(Int(point.x.rounded())),\(Int(point.y.rounded()))")
    }

    private func closePopup(_ owner: FixtureWindow) {
        owner.state.popupOpen = false
        owner.record("format", "close")
    }

    override func keyDown(with event: NSEvent) {
        guard mode != .native, let owner else { super.keyDown(with: event); return }
        if event.keyCode == 53 {
            if owner.state.popupOpen { closePopup(owner) }
            else { owner.setFocus(nil) }
            return
        }
        if event.keyCode == 48 {
            owner.setFocus(owner.state.focus == "name" ? "comment" : "name")
            owner.record("window", "tab", owner.state.focus ?? "none")
            return
        }
        if event.keyCode == 124 {
            owner.record("window", "rightArrow")
            return
        }
        guard let focus = owner.state.focus else { return }
        var value = focus == "name" ? owner.state.name : owner.state.comment
        if event.keyCode == 51 {
            if !value.isEmpty { value.removeLast() }
        } else if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "v" {
            value += NSPasteboard.general.string(forType: .string) ?? ""
        } else if let characters = event.characters, event.modifierFlags.intersection([.command, .control]).isEmpty,
                  characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
            value += characters
        }
        owner.setText(focus, to: String(value.prefix(100)))
    }
}

@MainActor
private final class FixtureApp: NSObject, NSApplicationDelegate {
    private struct WindowRecord: Codable {
        let title: String
        let windowID: Int
        let bounds: CGRect
        let screenPreview: CGRect
        let screenGlyphs: [String: CGRect]
        let state: State
    }
    private struct Ledger: Codable {
        let pid: Int32
        let mode: Mode
        let front: String?
        let lastCommand: Int
        let windows: [String: WindowRecord]
        let events: [Event]
    }

    private let mode: Mode
    private let ledgerURL: URL
    private let controlURL: URL?
    private let appearance: NSAppearance
    private var windows: [String: FixtureWindow] = [:]
    private var events: [Event] = []
    private var lastCommand = 0
    private var processingCommand = false
    private var sequence = 0
    private var poll: Timer?
    private var cover: NSPanel?

    init(mode: Mode, ledger: URL, control: URL?, dark: Bool) {
        self.mode = mode; ledgerURL = ledger; controlURL = control
        appearance = NSAppearance(named: dark ? .darkAqua : .aqua) ?? NSApplication.shared.effectiveAppearance
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        for id in ["secondary", "primary"] {
            let fixture = FixtureWindow(id: id, mode: mode, appearance: appearance)
            fixture.didChange = { [weak self] id, control, kind, value in self?.record(id, control, kind, value) }
            windows[id] = fixture
            fixture.window.center()
            if let screen = fixture.window.screen, screen.visibleFrame.width >= 1_300 {
                // Keep the fixture clear of the central Screen Recording notice on wide displays.
                // Occlusion is exercised separately with the fixture's own panel.
                let frame = screen.visibleFrame
                fixture.window.setFrameOrigin(CGPoint(x: frame.minX + 20, y: fixture.window.frame.minY))
            }
            if id == "secondary" {
                let point = fixture.window.frame.origin
                fixture.window.setFrameOrigin(CGPoint(x: point.x + 34, y: point.y - 32))
                fixture.window.orderBack(nil)
            }
        }
        writeLedger()
        DispatchQueue.main.async { [weak self] in
            self?.front("primary")
            self?.writeLedger()
        }
        if controlURL != nil {
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.runCommand() }
            }
            poll = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func front(_ id: String) {
        guard let fixture = windows[id] else { return }
        NSApp.activate(ignoringOtherApps: true)
        fixture.window.orderFrontRegardless()
        fixture.window.makeKeyAndOrderFront(nil)
    }

    private func record(_ id: String, _ control: String, _ kind: String, _ value: String = "") {
        sequence += 1
        events.append(Event(sequence: sequence, uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds,
                            window: id, control: control, kind: kind, value: value))
        if events.count > 512 { events.removeFirst(events.count - 512) }
        writeLedger()
    }

    private func writeLedger() {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let records = windows.mapValues { fixture in
            let frame = fixture.window.frame
            let bounds = CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height)
            return WindowRecord(title: fixture.window.title, windowID: fixture.window.windowNumber, bounds: bounds,
                                screenPreview: fixture.screenPreview, screenGlyphs: fixture.screenGlyphs, state: fixture.state)
        }
        let front = windows.first { $0.value.window.isKeyWindow }?.key
        let ledger = Ledger(pid: ProcessInfo.processInfo.processIdentifier, mode: mode, front: front,
                            lastCommand: lastCommand, windows: records, events: events)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(ledger).write(to: ledgerURL, options: .atomic)
        } catch {
            FileHandle.standardError.write(Data("ledger write failed: \(error)\n".utf8))
        }
    }

    private func runCommand() {
        guard !processingCommand, let controlURL, let data = try? Data(contentsOf: controlURL),
              let command = try? JSONDecoder().decode(Command.self, from: data), command.serial > lastCommand else { return }
        processingCommand = true
        defer { processingCommand = false }
        let id = command.window ?? "primary"
        if let fixture = windows[id] {
            switch command.operation {
            case "front": front(id)
            case "move":
                let point = fixture.window.frame.origin
                fixture.window.setFrameOrigin(CGPoint(x: point.x + 63, y: point.y - 41))
            case "resizeGuest": fixture.resizeGuest()
            case "restoreGuest": fixture.restoreGuest()
            case "cover": coverPreview(in: fixture)
            case "uncover": cover?.orderOut(nil); cover = nil
            case "updatePopup": fixture.changeOptions(replacing: false)
            case "replaceChoice": fixture.changeOptions(replacing: true)
            case "replaceCheckbox": fixture.replaceCheckbox()
            case "clearSelection": fixture.clearSelection()
            case "focusOther": fixture.focusOther()
            case "quit":
                lastCommand = command.serial
                writeLedger()
                NSApp.terminate(nil)
            default: break
            }
        }
        lastCommand = command.serial
        record(id, "fixture", "command", command.operation)
    }

    private func coverPreview(in fixture: FixtureWindow) {
        cover?.orderOut(nil)
        let box = fixture.view.displayRect(Layout.preview).insetBy(dx: -12, dy: -12)
        let local = fixture.view.convert(box, to: nil)
        let screen = fixture.window.convertToScreen(local)
        let panel = NSPanel(contentRect: screen, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = true
        panel.backgroundColor = .systemOrange
        panel.orderFront(nil)
        cover = panel
    }
}

@main
private enum Main {
    private struct ImageFixture: Encodable {
        let name: String
        let width: Double
        let height: Double
    }

    // Capture the actual drawing surface, without opening live windows or acquiring screen permission.
    @MainActor private static func render(to folder: URL) throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var fixtures: [ImageFixture] = []
        for mode in [Mode.canvas, .native, .hybrid, .glyphs] {
            for dark in [false, true] {
                let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) ?? NSApplication.shared.effectiveAppearance
                let fixture = FixtureWindow(id: "render", mode: mode, appearance: appearance)
                let states = mode == .native || mode == .glyphs
                    ? ["initial"] : ["initial", "popup", "focused", "unselected", "checked", "letterbox"]
                for state in states {
                    fixture.state.popupOpen = state == "popup"
                    fixture.state.focus = state == "focused" ? "name" : nil
                    fixture.state.selection = state == "unselected" ? [] : ["Local"]
                    fixture.state.preview = state == "checked"
                    if state == "letterbox" {
                        fixture.view.letterboxed = true
                        fixture.window.setContentSize(Layout.letterboxSize)
                    }
                    fixture.view.needsDisplay = true
                    let name = "\(mode.rawValue)-\(dark ? "dark" : "light")-\(state)"
                    guard let bitmap = fixture.view.bitmapImageRepForCachingDisplay(in: fixture.view.bounds) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    fixture.view.cacheDisplay(in: fixture.view.bounds, to: bitmap)
                    guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
                    try png.write(to: folder.appendingPathComponent(name + ".png"))
                    fixtures.append(ImageFixture(name: name, width: fixture.view.bounds.width, height: fixture.view.bounds.height))
                }
            }
        }
        try JSONEncoder().encode(fixtures).write(to: folder.appendingPathComponent("fixtures.json"))
    }

    @MainActor static func main() {
        let arguments = CommandLine.arguments
        func option(_ name: String) -> String? {
            guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
            return arguments[index + 1]
        }
        if let folder = option("--render") {
            do { try render(to: URL(fileURLWithPath: folder, isDirectory: true)) }
            catch { FileHandle.standardError.write(Data("fixture render failed: \(error)\n".utf8)); exit(1) }
            return
        }
        guard let ledger = option("--ledger"), let mode = Mode(rawValue: option("--mode") ?? "canvas") else {
            print("usage: TurnOverScreenFixture --ledger <file> [--control <file>] [--mode canvas|native|hybrid|glyphs] [--dark], or --render <folder>")
            exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = FixtureApp(mode: mode, ledger: URL(fileURLWithPath: ledger),
                                  control: option("--control").map { URL(fileURLWithPath: $0) }, dark: arguments.contains("--dark"))
        app.delegate = delegate
        app.run()
    }
}
