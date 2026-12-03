// SPDX-License-Identifier: GPL-3.0-or-later
// Render AppKit controls and accompanying non-interactive content offscreen.
import AppKit

struct Annotation: Encodable {
    struct Coordinates: Encodable {
        let x: CGFloat
        let y: CGFloat
        let width: CGFloat
        let height: CGFloat
    }
    let label: String
    let coordinates: Coordinates
}

struct ImageAnnotation: Encodable {
    let imagefilename: String
    let annotation: [Annotation]
}

struct Generator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var word = state
        word = (word ^ (word >> 30)) &* 0xbf58476d1ce4e5b9
        word = (word ^ (word >> 27)) &* 0x94d049bb133111eb
        return word ^ (word >> 31)
    }
}

final class Panel: NSView {
    override var isFlipped: Bool { true }
    var rng: Generator
    let size: CGFloat
    let density: CGFloat
    let controlSize: NSControl.ControlSize
    var annotations: [Annotation] = []

    init(index: Int) {
        var seed = Generator(state: 5863 &+ UInt64(index))
        rng = seed
        size = [280, 320, 360, 400, 450].randomElement(using: &seed)!
        density = seed.next() % 4 == 0 ? 2 : 1
        controlSize = [.regular, .small, .mini].randomElement(using: &seed)!
        super.init(frame: CGRect(x: 0, y: 0, width: size, height: size))
        appearance = NSAppearance(named: seed.next().isMultiple(of: 2) ? .aqua : .darkAqua)
        rng = seed
        makeContents()
    }

    required init?(coder: NSCoder) { fatalError("Panels are constructed in code") }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
    }

    private func place(_ view: NSView, role: String? = nil, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        view.frame = CGRect(x: x, y: y, width: width, height: height)
        addSubview(view)
        if let role {
            let coords = Annotation.Coordinates(x: view.frame.midX * density, y: view.frame.midY * density,
                                                width: width * density, height: height * density)
            annotations.append(Annotation(label: role, coordinates: coords))
        }
    }

    private func label(_ title: String, x: CGFloat, y: CGFloat) {
        let text = NSTextField(labelWithString: title)
        text.font = .systemFont(ofSize: NSFont.systemFontSize(for: controlSize))
        let fit = text.fittingSize
        place(text, x: x, y: y + 3, width: fit.width, height: fit.height)
    }

    private func makeContents() {
        let names = ["Volume", "Quality", "Details", "Display", "Preview", "Next", "Options", "Export",
                     "Rendu", "Choisir", "Quelle", "Frequenz", "Calidad", "Guardar", "表示", "編集"]
        let symbols = ["magnifyingglass", "folder", "gearshape", "play.fill", "line.3.horizontal", "trash",
                       "backward.end.fill", "speaker.wave.2", "scribble", "plus", "arrow.clockwise", "square.and.arrow.up"]
        let margin = CGFloat(Int.random(in: 12...25, using: &rng))
        let height = CGFloat(Int.random(in: 18...25, using: &rng))
        var y = margin
        if rng.next().isMultiple(of: 2) {
            label(names.randomElement(using: &rng)!, x: margin, y: y)
            y += height + 7
        }
        if !rng.next().isMultiple(of: 3) {
            var x = margin
            for symbol in symbols.shuffled(using: &rng).prefix(Int.random(in: 4...8, using: &rng)) {
                guard x + 29 < size - margin, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) else { break }
                if rng.next().isMultiple(of: 3) {
                    let decorative = NSImageView(image: image)
                    decorative.imageScaling = .scaleProportionallyDown
                    place(decorative, x: x + 4, y: y + 6, width: 16, height: 15)
                } else {
                    let button = NSButton(image: image, target: nil, action: nil)
                    button.isBordered = rng.next().isMultiple(of: 2)
                    button.controlSize = controlSize
                    place(button, role: "button", x: x, y: y, width: 27, height: 25)
                }
                x += CGFloat(Int.random(in: 30...42, using: &rng))
            }
            y += 33
        }
        let columns = rng.next().isMultiple(of: 3) ? 1 : 2
        let cell = (size - 2 * margin) / CGFloat(columns)
        while y + height < size - margin {
            for col in 0..<columns {
                let title = names.randomElement(using: &rng)!
                let x = margin + CGFloat(col) * cell + CGFloat(Int.random(in: 0...10, using: &rng))
                let width = min(cell - 18, CGFloat(Int.random(in: 66...175, using: &rng)))
                switch rng.next() % 9 {
                case 0, 1:
                    let round = rng.next().isMultiple(of: 2)
                    let control = round ? NSButton(radioButtonWithTitle: "", target: nil, action: nil)
                        : NSButton(checkboxWithTitle: "", target: nil, action: nil)
                    control.controlSize = controlSize
                    control.state = rng.next().isMultiple(of: 2) ? .on : .off
                    let side: CGFloat = controlSize == .regular ? 17 : 14
                    place(control, role: round ? "radioButton" : "checkBox", x: x, y: y + 3, width: side, height: side)
                    if !rng.next().isMultiple(of: 7) { label(title, x: x + side + 4, y: y) }
                case 2:
                    let control = NSPopUpButton()
                    control.controlSize = controlSize
                    control.addItems(withTitles: [title, "Standard", "Custom"])
                    place(control, role: "popUpButton", x: x, y: y, width: width, height: height)
                case 3:
                    let control = NSTextField(string: rng.next().isMultiple(of: 3) ? "" : title)
                    control.controlSize = controlSize
                    control.font = .systemFont(ofSize: NSFont.systemFontSize(for: controlSize))
                    place(control, role: "textField", x: x, y: y, width: width, height: height)
                case 4:
                    let control = NSSlider(value: Double.random(in: 0...100, using: &rng), minValue: 0, maxValue: 100, target: nil, action: nil)
                    control.controlSize = controlSize
                    place(control, role: "slider", x: x, y: y, width: width, height: height)
                case 5:
                    let control = NSProgressIndicator()
                    control.isIndeterminate = false
                    control.doubleValue = Double.random(in: 0...100, using: &rng)
                    control.controlSize = controlSize
                    place(control, role: "progressBar", x: x, y: y + 5, width: width, height: 12)
                case 6:
                    let control = NSButton(title: title, target: nil, action: nil)
                    control.bezelStyle = [.push, .texturedRounded, .rounded, .recessed].randomElement(using: &rng)!
                    control.controlSize = controlSize
                    place(control, role: "button", x: x, y: y, width: width, height: height)
                default: label(title, x: x, y: y)
                }
            }
            y += height + CGFloat(Int.random(in: 5...16, using: &rng))
        }
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count == 2, let count = Int(arguments[1]), count > 0 else {
    FileHandle.standardError.write(Data("Usage: generate-appkit-controls <output directory> <number of panels>\n".utf8))
    exit(64)
}
let directory = URL(fileURLWithPath: arguments[0], isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
_ = NSApplication.shared.setActivationPolicy(.prohibited)
var entries: [ImageAnnotation] = []
for index in 0..<count {
    try autoreleasepool {
        let panel = Panel(index: index)
        let pixels = Int(panel.size * panel.density)
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0) else { fatalError("Could not allocate image") }
        bitmap.size = panel.bounds.size
        panel.cacheDisplay(in: panel.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { fatalError("Could not render panel") }
        let name = String(format: "appkit-%04d.png", index)
        try png.write(to: directory.appendingPathComponent(name))
        entries.append(ImageAnnotation(imagefilename: name, annotation: panel.annotations))
    }
}
let encoder = JSONEncoder()
try encoder.encode(entries).write(to: directory.appendingPathComponent("annotations.json"))
