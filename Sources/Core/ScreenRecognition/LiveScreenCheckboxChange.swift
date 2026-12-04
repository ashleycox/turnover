// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics

/// Read the mark of an already verified square checkbox. Keep the whole-window reader for ambiguous controls.
nonisolated package enum LiveScreenCheckboxChange {
    nonisolated struct Evidence: Sendable {
        let frame: LiveScreenFrame
        let mark: CGRect
        let caption: CGRect
        let checked: Bool
        private let measurement: LiveScreenMeasurement

        init?(frame: LiveScreenFrame, node: LiveScreenNode) {
            guard node.native == nil else { return nil }
            self.init(frame: frame, observation: node.observation)
        }

        init?(frame original: LiveScreenFrame, observation target: LiveScreenObservation) {
            let measurement = LiveScreenMeasurement(scale: target.measurementScale, origin: original.imageBounds.origin)
            let item = measurement.analysis(target)
            let frame = measurement.analysis(original)
            guard item.role == .checkBox, !item.keyboardChoiceUsesSpace,
                  item.state.isEnabled != false, let checked = item.state.isChecked,
                  !item.label.isEmpty, let mark = item.hitRect,
                  (9...48).contains(mark.width), (9...48).contains(mark.height),
                  abs(mark.width - mark.height) <= max(mark.height, mark.width) * 0.24 else { return nil }
            let left = mark.maxX + 2
            let caption = CGRect(x: left, y: item.bounds.minY, width: item.bounds.maxX - left, height: item.bounds.height)
            guard (10...300).contains(caption.width), (5...48).contains(caption.height),
                  frame.imageBounds.contains(caption), frame.imageBounds.contains(Self.region(for: mark)) else { return nil }
            self.frame = frame
            self.mark = mark.applying(measurement.toScreen)
            self.caption = caption
            self.checked = checked
            self.measurement = measurement
        }

        static func region(for mark: CGRect) -> CGRect { mark.insetBy(dx: -6, dy: -6) }

        func matches(in fresh: LiveScreenFrame) -> Bool {
            visibleMark(in: fresh) == checked
        }

        @concurrent func read(in fresh: LiveScreenFrame) async -> Bool? {
            guard let current = visibleMark(in: fresh), current != checked else { return nil }
            return current
        }

        func visibleMark(in original: LiveScreenFrame) -> Bool? {
            let fresh = measurement.analysis(original)
            let mark = mark.applying(measurement.toAnalysis)
            guard !Task.isCancelled, fresh.window == frame.window,
                  fresh.imageBounds.contains(caption), fresh.imageBounds.contains(Self.region(for: mark)),
                  captionMatches(in: fresh),
                  let old = frame.cropWithBounds(Self.region(for: mark)),
                  let new = fresh.cropWithBounds(Self.region(for: mark)),
                  checked == LiveScreenCheckboxChange.mark(in: old.image, bounds: old.bounds, at: mark) else { return nil }
            return LiveScreenCheckboxChange.mark(in: new.image, bounds: new.bounds, at: mark)
        }

        private func captionMatches(in fresh: LiveScreenFrame) -> Bool {
            if frame.matches(fresh, in: caption) { return true }
            // Wine 11 on macOS 27.2.1, 4 Dec 2026: focusing the checkbox drew a dotted
            // outline through the outer point of the caption. The text pixels stayed identical.
            // Recheck the caption inside that margin and still require the original square in both frames.
            let margin = min(1, caption.height * 0.12)
            return frame.matches(fresh, in: caption.insetBy(dx: margin, dy: margin))
        }
    }

    package static func mark(in image: CGImage, bounds: CGRect, at mark: CGRect) -> Bool? {
        guard mark.width >= 9, mark.height >= 9, bounds.contains(mark),
              let pixels = LiveScreenPixels(image: image, frame: bounds) else { return nil }
        let around = [0.25, 0.50, 0.75]
        func side(horizontal: Bool, far: Bool) -> Bool {
            let edge: CGFloat = far ? 1 : 0
            let outward: CGFloat = far ? 1 : -1
            let delta = horizontal ? max(1.5, mark.height * 0.12) : max(1.5, mark.width * 0.12)
            let origin = horizontal ? mark.minY + edge * mark.height : mark.minX + edge * mark.width
            func sample(_ offset: CGFloat, along part: CGFloat) -> LiveScreenPixels.Colour? {
                let position = origin + outward * offset
                return pixels.colour(at: horizontal
                    ? CGPoint(x: mark.minX + part * mark.width, y: position)
                    : CGPoint(x: position, y: mark.minY + part * mark.height))
            }
            let edges = around.filter { part in
                guard let outside = sample(delta, along: part), let farther = sample(delta * 1.5, along: part),
                      outside.distance(to: farther) <= 0.09 else { return false }
                return [0, -delta, -delta * 2].contains { offset in
                    sample(offset, along: part).map { $0.distance(to: outside) >= 0.18 } == true
                }
            }
            return edges.count >= 2
        }
        // A vanished checkbox leaves a blank interior too. Require visible chrome on multiple edges.
        let visibleEdges = [side(horizontal: true, far: false), side(horizontal: true, far: true),
                            side(horizontal: false, far: false), side(horizontal: false, far: true)]
        guard visibleEdges.filter({ $0 }).count >= 3 else { return nil }
        return pixels.checked(in: mark, round: false)
    }
}
