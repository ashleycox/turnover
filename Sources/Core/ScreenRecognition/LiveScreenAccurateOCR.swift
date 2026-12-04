// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreML
import Darwin
import Foundation
import ImageIO
import os
import TurnOverControl
import UniformTypeIdentifiers
import Vision

/// A small cropped image goes to a separate copy of the executable. On macOS 27.2.1 accurate
/// OCR blocked an unrelated in-process fast request for 61 seconds (4 Dec 2026).
nonisolated package enum LiveScreenAccurateOCR {
    package struct Line: Codable, Sendable {
        package let text: String
        /// Top-left coordinates in the unit rectangle of the supplied crop.
        package let normalizedBounds: CGRect
        package let confidence: Float

        package init(text: String, normalizedBounds: CGRect, confidence: Float) {
            self.text = text
            self.normalizedBounds = normalizedBounds
            self.confidence = confidence
        }
    }

    package static let workerArgument = "--live-screen-accurate-ocr-worker"
    private static let inputLimit = 262_144
    private static let replyLimit = 8_192
    private struct Worker {
        var executable: URL?
        var warmup: Task<Bool, Never>?
        var ready = false
        var busy = false
    }
    private static let state = OSAllocatedUnfairLock(initialState: Worker())

    package static func configure(executable: URL?) {
        state.withLock { $0.executable = executable }
    }

    /// Replay can explicitly wait for the one cold preparation requested lazily by ordinary reads.
    package static func prepare() async {
        _ = await startWarmup()?.value
    }

    private static func startWarmup() -> Task<Bool, Never>? {
        state.withLock { worker in
            guard worker.warmup == nil, let executable = worker.executable else { return worker.warmup }
            // The once-per-launch warmup may outlive the first crop that requested it.
            worker.warmup = Task.detached(priority: .utility) {
                let ready = await withCheckedContinuation { continuation in
                    // Vision can take a minute to initialise. Keep the blocking socket off the Swift executor.
                    DispatchQueue.global(qos: .utility).async {
                        continuation.resume(returning: warmup(executable))
                    }
                }
                state.withLock { $0.ready = ready }
                return ready
            }
            return worker.warmup
        }
    }

    private static func warmup(_ executable: URL) -> Bool {
        let canvas = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        canvas?.setFillColor(gray: 1, alpha: 1)
        canvas?.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        canvas?.setFillColor(gray: 0, alpha: 1)
        canvas?.fillEllipse(in: CGRect(x: 19, y: 5, width: 26, height: 38))
        canvas?.setFillColor(gray: 1, alpha: 1)
        canvas?.fillEllipse(in: CGRect(x: 25, y: 11, width: 14, height: 26))
        guard let image = canvas?.makeImage(), let input = encode(image) else { return false }
        let reply = exchange(input, with: executable, until: .now + .seconds(120))
        return reply.flatMap { try? JSONDecoder().decode([Line].self, from: $0) } != nil
    }

    @concurrent package static func read(_ image: CGImage,
                                        onPreparation: @Sendable (Task<Bool, Never>) -> Void = { _ in }) async -> [Line] {
        guard !Task.isCancelled, valid(width: image.width, height: image.height) else { return [] }
        let preparation = startWarmup()
        let (ready, executable) = state.withLock { worker -> (Bool, URL?) in
            guard worker.ready, !worker.busy, let executable = worker.executable else { return (worker.ready, nil) }
            worker.busy = true
            return (true, executable)
        }
        guard let executable else {
            if !ready, let preparation { onPreparation(preparation) }
            return []
        }
        defer { state.withLock { $0.busy = false } }
        let deadline = ContinuousClock.now + .milliseconds(850)
        guard let data = encode(image), !Task.isCancelled,
              let response = exchange(data, with: executable, until: deadline), !Task.isCancelled else { return [] }
        return (try? JSONDecoder().decode([Line].self, from: response)) ?? []
    }

    private static func encode(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), data.length <= inputLimit else { return nil }
        return data as Data
    }

    private static func exchange(_ data: Data, with executable: URL, until deadline: ContinuousClock.Instant) -> Data? {
        var sockets: [Int32] = [-1, -1]
        guard .now < deadline, socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { return nil }
        let parent = sockets[0], child = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
        defer { Darwin.close(parent); try? child.close() }
        guard sockets.allSatisfy({ fcntl($0, F_SETFD, FD_CLOEXEC) == 0 }), ControlChannel.prepareSocket(parent) else { return nil }
        let process = Process()
        process.executableURL = executable
        process.arguments = [workerArgument]
        process.standardInput = child
        process.standardOutput = child
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        try? child.close()
        guard ControlChannel.writeAll(data, to: parent, deadline: deadline), shutdown(parent, SHUT_WR) == 0 else { return nil }
        var reply = Data(), buffer = [UInt8](repeating: 0, count: 2_048)
        while !Task.isCancelled, .now < deadline {
            var reader = pollfd(fd: parent, events: Int16(POLLIN), revents: 0)
            let ready = poll(&reader, 1, 15)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0, reader.revents & Int16(POLLERR | POLLNVAL) == 0 else { return nil }
            let count = recv(parent, &buffer, buffer.count, MSG_DONTWAIT)
            if count == 0 { return .now < deadline ? reply : nil }
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0, count <= replyLimit - reply.count else { return nil }
            reply.append(contentsOf: buffer.prefix(count))
        }
        return nil
    }

    package static func runWorker() -> Int32 {
        // Limit the worker even if the requesting app exits while Vision is running.
        alarm(121)
        do {
            var data = Data()
            while let bytes = try FileHandle.standardInput.read(upToCount: min(16_384, inputLimit + 1 - data.count)), !bytes.isEmpty {
                data.append(bytes)
                guard data.count <= inputLimit else { return 2 }
            }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(source) as String? == UTType.png.identifier, CGImageSourceGetCount(source) == 1,
                  let geometry = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
                  let width = geometry[kCGImagePropertyPixelWidth as String] as? Int,
                  let height = geometry[kCGImagePropertyPixelHeight as String] as? Int, valid(width: width, height: height),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return 2 }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            // The worker reads numbers and unit abbreviations.
            request.automaticallyDetectsLanguage = false
            request.recognitionLanguages = ["en-US"]
            if let stages = try? request.supportedComputeStageDevices {
                for (stage, devices) in stages {
                    for case let .cpu(cpu) in devices {
                        request.setComputeDevice(.cpu(cpu), for: stage)
                        break
                    }
                }
            }
            try VNImageRequestHandler(cgImage: image).perform([request])
            // Vision can return an entire caption column before any of its values.
            let lines: [Line] = (request.results ?? []).prefix(32).compactMap { observation in
                guard let recognized = observation.topCandidates(1).first, recognized.confidence >= 0.5 else { return nil }
                let text = LiveScreenDetection.readable(recognized.string)
                guard !text.isEmpty, text.utf8.count <= 160 else { return nil }
                let box = observation.boundingBox.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                guard !box.isEmpty else { return nil }
                return .init(text: text, normalizedBounds: CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height),
                             confidence: recognized.confidence)
            }
            let reply = try JSONEncoder().encode(lines)
            guard reply.count <= replyLimit else { return 2 }
            try FileHandle.standardOutput.write(contentsOf: reply)
            return 0
        } catch { return 1 }
    }

    private static func valid(width: Int, height: Int) -> Bool {
        (6...1_024).contains(width) && (6...512).contains(height)
    }
}
