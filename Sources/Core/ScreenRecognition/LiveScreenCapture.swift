// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ApplicationServices
import CoreImage
import CoreMedia
import Darwin
import Foundation
import os
import ScreenCaptureKit

nonisolated enum LiveScreenGeometry {
    static func near(_ a: CGRect, _ b: CGRect, within tolerance: CGFloat) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance &&
            abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }
}

nonisolated package struct LiveScreenWindow: Equatable, Sendable {
    package let id: CGWindowID
    let pid: pid_t
    let bounds: CGRect
    let layer: Int
    let isDisplayContainer: Bool
    let isCursorSurface: Bool

    package init(id: CGWindowID, pid: pid_t, bounds: CGRect, layer: Int,
                 isDisplayContainer: Bool = false, isCursorSurface: Bool = false) {
        self.id = id
        self.pid = pid
        self.bounds = bounds
        self.layer = layer
        self.isDisplayContainer = isDisplayContainer
        self.isCursorSurface = isCursorSurface
    }

    static func onScreen() -> [Self] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let pointer = CGEvent(source: nil)?.location
        return list.compactMap { entry in
            guard let id = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  let dictionary = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary), !bounds.isEmpty,
                  ((entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0.05 else { return nil }
            let name = entry[kCGWindowName as String] as? String
            let displayContainer: Bool
            if let name, let owner = displayContainerOwner(name: name, layer: layer),
               let bytes = (entry[kCGWindowMemoryUsage as String] as? NSNumber)?.intValue, bytes <= 16_384,
               let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == owner.bundle,
               app.bundleURL?.resolvingSymlinksInPath().path == owner.path {
                var display = CGDirectDisplayID.zero
                var count: UInt32 = 0
                displayContainer = CGGetDisplaysWithRect(bounds, 1, &display, &count) == .success &&
                    count == 1 && LiveScreenGeometry.near(bounds, CGDisplayBounds(display), within: 1)
            } else { displayContainer = false }
            let cursorSurface = describesCursor(name: name, layer: layer, bounds: bounds, pointer: pointer)
                && isWindowServer(pid)
            return Self(id: id, pid: pid, bounds: bounds, layer: layer, isDisplayContainer: displayContainer,
                        isCursorSurface: cursorSurface)
        }
    }

    private static func displayContainerOwner(name: String, layer: Int) -> (bundle: String, path: String)? {
        if name == "Dock", layer == CGWindowLevelForKey(.dockWindow) {
            return ("com.apple.dock", "/System/Library/CoreServices/Dock.app")
        }
        // macOS 27.2.1, 4 Dec 2026: the 2,432-byte Notification Center surface filled a display at
        // layer 23 during a QEMU capture. A system-wide AX hit at the point returned QEMU's window.
        if name == "Notification Center", layer == 23 {
            return ("com.apple.notificationcenterui", "/System/Library/CoreServices/NotificationCenter.app")
        }
        return nil
    }

    package static func describesCursor(name: String?, layer: Int, bounds: CGRect, pointer: CGPoint?) -> Bool {
        guard name == "Cursor", layer == CGWindowLevelForKey(.cursorWindow), let pointer,
              (1...256).contains(bounds.width), (1...256).contains(bounds.height) else { return false }
        return bounds.contains(pointer)
    }

    private static func isWindowServer(_ pid: pid_t) -> Bool {
        var bytes = [UInt8](repeating: 0, count: 4_096)
        let length = proc_pidpath(pid, &bytes, UInt32(bytes.count))
        guard length > 0 else { return false }
        let path = String(decoding: bytes.prefix(Int(length)), as: UTF8.self)
        return path == windowServerPath
    }

    private static let windowServerPath = URL(fileURLWithPath:
        "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer").resolvingSymlinksInPath().path

    package static func primary(in windows: [Self], pid: pid_t, ignoring: CGWindowID? = nil) -> Self? {
        let own = windows.filter { $0.pid == pid && $0.id != ignoring }
        return own.first { $0.layer == 0 && $0.bounds.width >= 80 && $0.bounds.height >= 60 }
            ?? own.first { $0.bounds.width >= 400 && $0.bounds.height >= 240 && $0.layer >= 0 }
    }

    /// A desktop-independent capture can see underneath other windows. Only send a point to its visible surface.
    /// On macOS 27.2.1 (3 Dec 2026) Dock reported a display-sized 2,432-byte container above the fixture, even
    /// though the point belonged to the fixture. These system apps' panels still block their own points.
    /// The same release listed WindowServer's pointer as a topmost Cursor surface. It moves with the pointer and
    /// a stationary cursor must not prevent clicking an otherwise visible control beneath it.
    package static func receives(_ point: CGPoint, window id: CGWindowID, in windows: [Self]) -> Bool {
        windows.first { !$0.isDisplayContainer && !$0.isCursorSurface && $0.bounds.contains(point) }?.id == id
    }
}

nonisolated struct LiveScreenCrop: Sendable {
    let image: CGImage
    let bounds: CGRect
}

nonisolated struct LiveScreenFrame: Sendable {
    struct Appearance: Sendable {
        fileprivate let samples: [UInt8]

        func resembles(_ other: Self) -> Bool {
            let differences = zip(samples, other.samples).map { abs(Int($0) - Int($1)) }
            return differences.reduce(0, +) <= 5 * differences.count &&
                differences.lazy.filter { $0 > 28 }.prefix(10).count < 10
        }
    }

    let image: CGImage
    let imageBounds: CGRect
    let window: LiveScreenWindow
    let dirty: [CGRect]
    let receivedAt: ContinuousClock.Instant
    var sequence: UInt64? = nil
    var streamSize: LiveScreenCapture.StreamSize? = nil

    var pixelSize: LiveScreenCapture.Size {
        LiveScreenCapture.Size(pixels: CGSize(width: image.width, height: image.height))
    }

    func crop(_ points: CGRect) -> CGImage? {
        cropWithBounds(points)?.image
    }

    func cropWithBounds(_ points: CGRect) -> LiveScreenCrop? {
        guard let transform = LiveScreenPixelTransform(
            pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height), points: imageBounds
        ), let rect = transform.pixelCrop(forScreenRect: points),
           let cropped = image.cropping(to: rect) else { return nil }
        return LiveScreenCrop(image: cropped, bounds: transform.screenRect(forPixels: rect))
    }

    /// Check the action region against a new screenshot immediately before posting. Resize, scroll and replacements
    /// can invalidate a hit even if the window server says the same window still owns these points.
    func matches(_ other: LiveScreenFrame, in rect: CGRect) -> Bool {
        guard window.id == other.window.id, window.pid == other.window.pid,
              LiveScreenGeometry.near(window.bounds, other.window.bounds, within: 1),
              let first = appearance(in: rect), let second = other.appearance(in: rect) else { return false }
        return first.resembles(second)
    }

    func appearance(in rect: CGRect) -> Appearance? {
        guard !rect.isEmpty, let crop = cropWithBounds(rect), let samples = Self.samples(crop, in: rect) else { return nil }
        return Appearance(samples: samples)
    }

    private static func samples(_ crop: LiveScreenCrop, in rect: CGRect) -> [UInt8]? {
        var data = [UInt8](repeating: 0, count: 32 * 20 * 4)
        let success = data.withUnsafeMutableBytes { pixels -> Bool in
            guard let context = CGContext(data: pixels.baseAddress, width: 32, height: 20, bitsPerComponent: 8,
                                          bytesPerRow: 32 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .low
            let sx = 32 / rect.width, sy = 20 / rect.height
            context.draw(crop.image, in: CGRect(x: (crop.bounds.minX - rect.minX) * sx,
                                               y: (rect.maxY - crop.bounds.maxY) * sy,
                                               width: crop.bounds.width * sx, height: crop.bounds.height * sy))
            return true
        }
        return success ? data : nil
    }
}

/// The stream delivers on this object's serial queue. Buffering newest(1) drops frames while inference is busy.
nonisolated final class LiveScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    struct Size: Equatable, Sendable {
        let width: Int
        let height: Int

        init(pixels: CGSize) {
            width = Int(pixels.width)
            height = Int(pixels.height)
        }

        init(bounds: CGRect, scale: CGFloat, maximumDimension: CGFloat) {
            let ratio = min(scale, maximumDimension / max(bounds.width, bounds.height))
            width = max(1, Int(bounds.width * ratio))
            height = max(1, Int(bounds.height * ratio))
        }

        func differsMeaningfully(from other: Self) -> Bool {
            func differs(_ dimension: Int, _ previous: Int) -> Bool {
                abs(dimension - previous) >= max(32, previous / 10)
            }
            return differs(width, other.width) || differs(height, other.height)
        }
    }

    struct StreamSize: Sendable {
        let current: Size
        let preferred: Size
    }

    /// The session's capture task owns this policy and awaits each configuration change.
    struct ResizePolicy {
        private var pending: (size: Size, since: ContinuousClock.Instant)?
        private var lastRequest: ContinuousClock.Instant?

        mutating func update(for frame: StreamSize, at time: ContinuousClock.Instant) -> Size? {
            guard frame.preferred.differsMeaningfully(from: frame.current) else {
                pending = nil
                return nil
            }
            guard let target = pending, target.size == frame.preferred else {
                pending = (frame.preferred, time)
                return nil
            }
            guard target.since.duration(to: time) >= .milliseconds(180),
                  lastRequest.map({ $0.duration(to: time) >= .seconds(1) }) != false else { return nil }
            pending = nil
            lastRequest = time
            return frame.preferred
        }
    }

    private static let maximumSnapshotDimension: CGFloat = 4096
    private let original: LiveScreenWindow
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let queue = DispatchQueue(label: "turnover.screen-recognition.capture", qos: .userInitiated)
    private let sequence = OSAllocatedUnfairLock(initialState: UInt64(0))
    private let continuation: AsyncStream<LiveScreenFrame>.Continuation
    let frames: AsyncStream<LiveScreenFrame>

    init(window: LiveScreenWindow) {
        self.original = window
        (frames, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func open() async throws -> SCStream {
        let (filter, options) = try await Self.filter(for: original)
        let stream = SCStream(filter: filter, configuration: options, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        return stream
    }

    func finish() { continuation.finish() }

    func stream(_ stream: SCStream, didStopWithError error: any Error) { finish() }

    func updateSize(of stream: SCStream, to size: Size) async throws {
        try Task.checkCancellation()
        try await stream.updateConfiguration(Self.configuration(size: size))
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, let buffer = sampleBuffer.imageBuffer,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              info[.status] as? Int == SCFrameStatus.complete.rawValue,
              let window = LiveScreenWindow.onScreen().first(where: { $0.id == original.id && $0.pid == original.pid }) else { return }
        let number = sequence.withLock { counter in counter += 1; return counter }
        let image = CIImage(cvPixelBuffer: buffer)
        // ScreenCaptureKit reports the content rectangle in output points and dirty rectangles in buffer pixels.
        guard let content = LiveScreenPixelTransform.rectangle(from: info[.contentRect]),
              let scale = info[.scaleFactor] as? NSNumber,
              let transform = LiveScreenPixelTransform(contentRect: content, scaleFactor: CGFloat(scale.doubleValue),
                                                       contentScale: (info[.contentScale] as? NSNumber).map { CGFloat($0.doubleValue) },
                                                       bufferSize: image.extent.size, screenBounds: window.bounds) else { return }
        let area = transform.completePixels(in: image.extent.size)
        guard area.width > 1, area.height > 1 else { return }
        let crop = CGRect(x: area.minX, y: image.extent.height - area.maxY, width: area.width, height: area.height)
        guard let snapshot = context.createCGImage(image, from: crop) else { return }
        let bounds = transform.screenRect(forPixels: area)
        let updates = (info[.dirtyRects] as? [CGRect]).map { rectangles in
            rectangles.map { $0.intersection(area) }.filter { !$0.isEmpty }.map(transform.screenRect(forPixels:))
        } ?? [bounds]
        let output = StreamSize(current: Size(pixels: image.extent.size),
                                preferred: Size(pixels: LiveScreenPixelTransform.captureSize(
                                    for: window.bounds.size, scale: CGFloat(scale.doubleValue))))
        continuation.yield(.init(image: snapshot, imageBounds: bounds, window: window, dirty: updates,
                                 receivedAt: .now, sequence: number, streamSize: output))
    }

    @concurrent static func snapshot(of window: LiveScreenWindow, highDetail: Bool = false,
                                     matchingSize: Size? = nil) async throws -> LiveScreenFrame {
        let (filter, options) = try await filter(for: window, highDetail: highDetail)
        if let matchingSize {
            // The stream can downsample a resized window before its output configuration catches up.
            // Use the same content pixel dimensions for the fresh evidence comparison.
            let width = CGFloat(matchingSize.width), height = CGFloat(matchingSize.height)
            let fittedHeight = width * window.bounds.height / window.bounds.width
            let fittedWidth = height * window.bounds.width / window.bounds.height
            guard width > 1, height > 1, max(width, height) <= maximumSnapshotDimension,
                  min(abs(fittedHeight - height), abs(fittedWidth - width)) <= 2 else { throw CocoaError(.fileReadCorruptFile) }
            options.width = matchingSize.width
            options.height = matchingSize.height
        }
        try Task.checkCancellation()
        var image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: options)
        try Task.checkCancellation()
        if LiveScreenPixelTransform.hasTransparentPadding(in: image),
           LiveScreenWindow.onScreen().contains(where: {
               $0.id != window.id && $0.pid == window.pid && $0.layer == 0
                   && $0.bounds.contains(window.bounds) && $0.bounds.size != window.bounds.size
           }) {
            // Wine 11 on macOS 27.2.1 returned the scaled parent composite for a
            // dialog filter on 4 Dec 2026. Compose only the selected window at
            // its real display location when that independent surface is padded.
            image = try await compositedSnapshot(of: window, size: Size(pixels: CGSize(width: options.width, height: options.height)))
        }
        try Task.checkCancellation()
        guard image.width == options.width, image.height == options.height,
              LiveScreenWindow.onScreen().contains(window) else { throw CocoaError(.fileReadCorruptFile) }
        return LiveScreenFrame(image: image, imageBounds: window.bounds, window: window, dirty: [window.bounds], receivedAt: .now)
    }

    private static func filter(for window: LiveScreenWindow, highDetail: Bool = false) async throws
        -> (SCContentFilter, SCStreamConfiguration) {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let match = content.windows.first(where: { $0.windowID == window.id && $0.owningApplication?.processID == window.pid && $0.isOnScreen })
        else { throw CocoaError(.fileNoSuchFile) }
        let filter = SCContentFilter(desktopIndependentWindow: match)
        let scale = CGFloat(filter.pointPixelScale)
        let size = highDetail ? Size(bounds: window.bounds, scale: scale, maximumDimension: maximumSnapshotDimension)
            : Size(pixels: LiveScreenPixelTransform.captureSize(for: window.bounds.size, scale: scale))
        return (filter, configuration(size: size))
    }

    private static func compositedSnapshot(of window: LiveScreenWindow, size: Size) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let target = content.windows.first(where: {
            $0.windowID == window.id && $0.owningApplication?.processID == window.pid && $0.isOnScreen
                && LiveScreenGeometry.near($0.frame, window.bounds, within: 1)
        }), let display = content.displays.first(where: { $0.frame.contains(window.bounds) }),
           NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid,
           LiveScreenWindow.onScreen().contains(window) else { throw CocoaError(.fileReadCorruptFile) }
        let filter = SCContentFilter(display: display, including: [target])
        if #available(macOS 14.2, *) { filter.includeMenuBar = false }
        let options = configuration(size: size)
        options.sourceRect = window.bounds.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: options)
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid,
              !LiveScreenPixelTransform.hasTransparentPadding(in: image) else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }

    private static func configuration(size: Size) -> SCStreamConfiguration {
        let options = SCStreamConfiguration()
        options.width = size.width
        options.height = size.height
        options.showsCursor = false
        options.ignoreShadowsSingleWindow = true
        options.minimumFrameInterval = CMTime(value: 1, timescale: 10)
        return options
    }
}
