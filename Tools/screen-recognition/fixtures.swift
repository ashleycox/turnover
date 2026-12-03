// SPDX-License-Identifier: GPL-3.0-or-later
// Render public sample controls without opening, recording, or interacting with any running app.
import AppKit

struct Control: Codable {
    let role: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(_ role: String, _ rect: CGRect) {
        self.role = role
        (x, y, width, height) = (rect.minX, rect.minY, rect.width, rect.height)
    }
}

struct Fixture: Codable {
    let name: String
    let width: Double
    let height: Double
    let controls: [Control]
}

let width = 640.0, height = 400.0

final class FixtureView: NSView {
    override var isFlipped: Bool { true }
    let dark: Bool
    let native: Bool
    private(set) var controls: [Control] = []

    init(dark: Bool, native: Bool) {
        self.dark = dark
        self.native = native
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: height))
        appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        if native { addNativeControls() }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func add(_ role: String, _ control: NSView, at rect: CGRect) {
        control.frame = rect
        addSubview(control)
        controls.append(Control(role, rect))
    }

    private func addNativeControls() {
        add("button", NSButton(title: "Apply", target: nil, action: nil), at: CGRect(x: 40, y: 80, width: 94, height: 28))
        add("checkbox", NSButton(checkboxWithTitle: "Preview", target: nil, action: nil), at: CGRect(x: 42, y: 124, width: 94, height: 24))
        let radio = NSButton(radioButtonWithTitle: "Studio", target: nil, action: nil)
        radio.state = .on
        add("radiobox", radio, at: CGRect(x: 42, y: 162, width: 94, height: 24))
        let menu = NSPopUpButton()
        menu.addItems(withTitles: ["Original", "Small", "Large"])
        add("select", menu, at: CGRect(x: 40, y: 206, width: 148, height: 32))
        add("slider", NSSlider(value: 48, minValue: 0, maxValue: 100, target: nil, action: nil), at: CGRect(x: 43, y: 256, width: 222, height: 24))
        add("text input", NSTextField(string: "Sample title"), at: CGRect(x: 43, y: 303, width: 230, height: 26))
        let icon = NSButton(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)!, target: nil, action: nil)
        icon.isBordered = false
        add("button", icon, at: CGRect(x: 502, y: 83, width: 30, height: 28))
    }

    private func box(_ rect: CGRect, color: NSColor, outline: NSColor? = nil, radius: CGFloat = 5) {
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        color.setFill()
        path.fill()
        if let outline {
            outline.setStroke()
            path.lineWidth = 1.5
            path.stroke()
        }
    }

    private func label(_ title: String, x: CGFloat, y: CGFloat, size: CGFloat = 15, color: NSColor) {
        (title as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: color])
    }

    override func draw(_ dirtyRect: NSRect) {
        let ink: NSColor = dark ? .white : NSColor(white: 0.09, alpha: 1)
        let panel = NSColor(white: dark ? 0.16 : 0.96, alpha: 1)
        let outline = NSColor(white: dark ? 0.69 : 0.33, alpha: 1)
        panel.setFill()
        bounds.fill()
        label("Export settings", x: 41, y: 28, size: 21, color: ink)
        label("Sample output", x: 353, y: 126, size: 16, color: ink)
        box(CGRect(x: 353, y: 154, width: 221, height: 125), color: NSColor(white: dark ? 0.23 : 0.90, alpha: 1))
        label("Preview only", x: 417, y: 209, color: ink)
        guard !native else { return }
        controls.removeAll(keepingCapacity: true)
        func control(_ role: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
            let rect = CGRect(x: x, y: y, width: w, height: h)
            controls.append(Control(role, rect))
            return rect
        }
        let button = control("button", 40, 80, 94, 28)
        box(button, color: .systemBlue)
        label("Apply", x: 66, y: 84, color: .white)
        _ = control("checkbox", 42, 124, 91, 22)
        box(CGRect(x: 43, y: 126, width: 18, height: 18), color: .systemBlue, radius: 2)
        label("✓", x: 45, y: 122, color: .white)
        label("Preview", x: 71, y: 124, color: ink)
        _ = control("radiobox", 42, 162, 91, 22)
        box(CGRect(x: 43, y: 164, width: 18, height: 18), color: panel, outline: outline, radius: 9)
        box(CGRect(x: 48, y: 169, width: 8, height: 8), color: .systemBlue, radius: 4)
        label("Studio", x: 71, y: 162, color: ink)
        let popup = control("select", 41, 206, 148, 29)
        box(popup, color: panel, outline: outline)
        label("Original      ▾", x: 53, y: 210, color: ink)
        _ = control("slider", 43, 256, 222, 22)
        box(CGRect(x: 44, y: 265, width: 220, height: 4), color: outline, radius: 2)
        box(CGRect(x: 139, y: 258, width: 18, height: 18), color: .systemBlue, radius: 9)
        let field = control("text input", 43, 303, 230, 26)
        box(field, color: panel, outline: outline, radius: 2)
        label("Sample title", x: 49, y: 306, color: ink)
        let icon = control("button", 501, 80, 30, 28)
        let finder = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)!
        finder.draw(in: icon.insetBy(dx: 5, dy: 4), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

private enum FixtureError: Error { case decorationRenderFailed }

private func addingPrintedGlyph(to bitmap: NSBitmapImageRep) throws -> NSBitmapImageRep {
    guard let image = bitmap.cgImage, let color = CGColorSpace(name: CGColorSpace.sRGB) else {
        throw FixtureError.decorationRenderFailed
    }
    let sx = CGFloat(image.width) / width, sy = CGFloat(image.height) / height
    let source = CGRect(x: 497 * sx, y: 77.5 * sy, width: 37 * sx, height: 36.5 * sy).integral
    let destination = CGRect(x: (310 * sx).rounded(), y: CGFloat(image.height) - source.maxY,
                             width: source.width, height: source.height)
    guard let glyph = image.cropping(to: source),
          let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: color, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw FixtureError.decorationRenderFailed
    }
    context.interpolationQuality = .none
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    // Repeat the same pixels as a decoration and leave the actionable target annotations unchanged.
    context.draw(glyph, in: destination)
    guard let decorated = context.makeImage() else { throw FixtureError.decorationRenderFailed }
    return NSBitmapImageRep(cgImage: decorated)
}

let destination = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let showDecoration = CommandLine.arguments.dropFirst(2).contains("--decoration")
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
NSApplication.shared.setActivationPolicy(.prohibited)
var fixtures: [Fixture] = []
for native in [true, false] {
    for dark in [false, true] {
        let name = "\(native ? "appkit" : "canvas")-\(dark ? "dark" : "light")"
        let view = FixtureView(dark: dark, native: native)
        let window = NSWindow(contentRect: view.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = view.appearance
        window.contentView = view
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let output = showDecoration ? try addingPrintedGlyph(to: bitmap) : bitmap
        try output.representation(using: .png, properties: [:])!.write(to: destination.appendingPathComponent(name + ".png"))
        fixtures.append(Fixture(name: name, width: width, height: height, controls: view.controls))
    }
}
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
try encoder.encode(fixtures).write(to: destination.appendingPathComponent("fixtures.json"))
