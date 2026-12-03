// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ApplicationServices
import CoreImage
import CoreMedia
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
    let isDockContainer: Bool

    package init(id: CGWindowID, pid: pid_t, bounds: CGRect, layer: Int, isDockContainer: Bool = false) {
        self.id = id
        self.pid = pid
        self.bounds = bounds
        self.layer = layer
        self.isDockContainer = isDockContainer
    }

    static func onScreen() -> [Self] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            guard let id = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  let dictionary = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary), !bounds.isEmpty,
                  ((entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0.05 else { return nil }
            let dockContainer: Bool
            if layer == CGWindowLevelForKey(.dockWindow), entry[kCGWindowName as String] as? String == "Dock",
               let bytes = (entry[kCGWindowMemoryUsage as String] as? NSNumber)?.intValue, bytes <= 16_384,
               isSystemDock(pid) {
                var display = CGDirectDisplayID.zero
                var count: UInt32 = 0
                dockContainer = CGGetDisplaysWithRect(bounds, 1, &display, &count) == .success &&
                    count == 1 && LiveScreenGeometry.near(bounds, CGDisplayBounds(display), within: 1)
            } else { dockContainer = false }
            return Self(id: id, pid: pid, bounds: bounds, layer: layer, isDockContainer: dockContainer)
        }
    }

    private static func isSystemDock(_ pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.bundleIdentifier == "com.apple.dock" && app.bundleURL?.path == "/System/Library/CoreServices/Dock.app"
    }

    package static func primary(in windows: [Self], pid: pid_t, ignoring: CGWindowID? = nil) -> Self? {
        let own = windows.filter { $0.pid == pid && $0.id != ignoring }
        return own.first { $0.layer == 0 && $0.bounds.width >= 80 && $0.bounds.height >= 60 }
            ?? own.first { $0.bounds.width >= 400 && $0.bounds.height >= 240 && $0.layer >= 0 }
    }

    /// A desktop-independent capture can see underneath other windows. Only send a point to its visible surface.
    /// On macOS 27.2.1 (3 Dec 2026) Dock reported a display-sized 2,432-byte container above the fixture, even
    /// though the point belonged to the fixture. The Dock's actual windows and panels still block their own points.
    package static func receives(_ point: CGPoint, window id: CGWindowID, in windows: [Self]) -> Bool {
        windows.first { !$0.isDockContainer && $0.bounds.contains(point) }?.id == id
    }
}

nonisolated struct LiveScreenFrame: Sendable {
    let image: CGImage
    let window: LiveScreenWindow
    let dirty: [CGRect]
    let receivedAt: ContinuousClock.Instant
    var sequence: UInt64? = nil

    func crop(_ points: CGRect) -> CGImage? {
        let bounds = window.bounds
        let sx = CGFloat(image.width) / bounds.width, sy = CGFloat(image.height) / bounds.height
        let rect = CGRect(x: (points.minX - bounds.minX) * sx, y: (points.minY - bounds.minY) * sy,
                          width: points.width * sx, height: points.height * sy).integral
        guard CGRect(x: 0, y: 0, width: image.width, height: image.height).contains(rect) else { return nil }
        return image.cropping(to: rect)
    }

    /// Check the action region against a new screenshot immediately before posting. Resize, scroll and replacements
    /// can invalidate a hit even if the window server says the same window still owns these points.
    func matches(_ other: LiveScreenFrame, in rect: CGRect) -> Bool {
        guard window.id == other.window.id, LiveScreenGeometry.near(window.bounds, other.window.bounds, within: 1),
              let a = crop(rect), let b = other.crop(rect),
              let first = Self.samples(a), let second = Self.samples(b) else { return false }
        let differences = zip(first, second).map { abs(Int($0) - Int($1)) }
        return differences.reduce(0, +) <= 5 * differences.count &&
            differences.lazy.filter { $0 > 28 }.prefix(10).count < 10
    }

    private static func samples(_ image: CGImage) -> [UInt8]? {
        var data = [UInt8](repeating: 0, count: 32 * 20 * 4)
        let success = data.withUnsafeMutableBytes { pixels -> Bool in
            guard let context = CGContext(data: pixels.baseAddress, width: 32, height: 20, bitsPerComponent: 8,
                                          bytesPerRow: 32 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 20))
            return true
        }
        return success ? data : nil
    }
}

/// The stream delivers on this object's serial queue. Buffering newest(1) drops frames while inference is busy.
nonisolated final class LiveScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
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

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, let buffer = sampleBuffer.imageBuffer,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              info[.status] as? Int == SCFrameStatus.complete.rawValue,
              let window = LiveScreenWindow.onScreen().first(where: { $0.id == original.id && $0.pid == original.pid }) else { return }
        let number = sequence.withLock { counter in counter += 1; return counter }
        let image = CIImage(cvPixelBuffer: buffer)
        let scale = (info[.scaleFactor] as? NSNumber)?.doubleValue ?? 1
        let content = (info[.contentRect] as? CGRect).map {
            CGRect(x: $0.minX * scale, y: $0.minY * scale, width: $0.width * scale, height: $0.height * scale)
        }?.integral ?? image.extent
        let area = content.intersection(image.extent)
        guard area.width > 1, area.height > 1 else { return }
        let crop = CGRect(x: area.minX, y: image.extent.height - area.maxY, width: area.width, height: area.height)
        guard let snapshot = context.createCGImage(image, from: crop) else { return }
        let sx = window.bounds.width / area.width, sy = window.bounds.height / area.height
        let updates = (info[.dirtyRects] as? [CGRect]).map { rectangles in
            rectangles.map { dirty in
                CGRect(x: window.bounds.minX + (dirty.minX - area.minX) * sx,
                       y: window.bounds.minY + (dirty.minY - area.minY) * sy,
                       width: dirty.width * sx, height: dirty.height * sy).intersection(window.bounds)
            }.filter { !$0.isNull && !$0.isEmpty }
        } ?? [window.bounds]
        continuation.yield(.init(image: snapshot, window: window, dirty: updates, receivedAt: .now, sequence: number))
    }

    static func snapshot(of window: LiveScreenWindow) async throws -> LiveScreenFrame {
        let (filter, options) = try await filter(for: window)
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: options)
        return LiveScreenFrame(image: image, window: window, dirty: [window.bounds], receivedAt: .now)
    }

    private static func filter(for window: LiveScreenWindow) async throws -> (SCContentFilter, SCStreamConfiguration) {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let match = content.windows.first(where: { $0.windowID == window.id && $0.owningApplication?.processID == window.pid && $0.isOnScreen })
        else { throw CocoaError(.fileNoSuchFile) }
        let filter = SCContentFilter(desktopIndependentWindow: match)
        let options = SCStreamConfiguration()
        let ratio = min(CGFloat(filter.pointPixelScale), 2560 / max(window.bounds.width, window.bounds.height))
        options.width = max(1, Int(window.bounds.width * ratio))
        options.height = max(1, Int(window.bounds.height * ratio))
        options.showsCursor = false
        options.ignoreShadowsSingleWindow = true
        options.minimumFrameInterval = CMTime(value: 1, timescale: 10)
        return (filter, options)
    }
}
