// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

/// Finds visible shapes and text. A description can be useful even when the pixels do not support an action.
nonisolated package enum LiveScreenDetection {
    package struct TextLine: Sendable {
        let text: String
        let rect: CGRect
        let initialWords: [CGRect]
        package init(_ text: String, _ rect: CGRect, initialWords: [CGRect] = []) {
            self.text = text
            self.rect = rect
            self.initialWords = initialWords
        }
    }

    package struct Contour: Sendable {
        let rect: CGRect
        let shape: Shape
        package enum Shape: Sendable { case rectangle, oval, chevron, other }
        package init(_ rect: CGRect, _ shape: Shape) { self.rect = rect; self.shape = shape }
    }

    package struct ScanTimings: Sendable {
        package var textureMilliseconds = 0.0
        package var visionMilliseconds = 0.0
        package var classificationMilliseconds = 0.0
        package var contourMaximumDimension = LiveScreenContourBudget.standardDimension
    }

    struct Scan: Sendable {
        var observations: [LiveScreenObservation] = []
        var detailAreas: [CGRect] = []
        var controlRows: [CGRect] = []
        var timings = ScanTimings()
    }

    @concurrent package static func detect(_ image: CGImage, frame: CGRect, popupAnchor: CGRect? = nil,
                                          includeDetail: Bool = false, accurateDetail: Bool = false,
                                          detector: LiveScreenControlDetector? = nil) async -> [LiveScreenObservation] {
        await detectProfiled(image, frame: frame, popupAnchor: popupAnchor, includeDetail: includeDetail,
                             accurateDetail: accurateDetail, detector: detector).observations
    }

    @concurrent package static func detectProfiled(_ image: CGImage, frame: CGRect, popupAnchor: CGRect? = nil,
                                                   includeDetail: Bool = false, accurateDetail: Bool = false,
                                                   detector: LiveScreenControlDetector? = nil,
                                                   allowAlternateScale: Bool = true, popupMeasurementScale: CGFloat = 1) async
        -> (observations: [LiveScreenObservation], fastScan: ScanTimings) {
        if let popupAnchor, popupMeasurementScale > 1, popupMeasurementScale.isFinite {
            let scan = scanPopup(image, frame: frame, anchor: popupAnchor, measurementScale: popupMeasurementScale)
            return (LiveScreenPaneLayout.ordered(scan.observations.map { .init(observation: $0, surface: 0) }).map(\.observation),
                    scan.timings)
        }
        let result = scan(image, frame: frame, popupAnchor: popupAnchor, findDetail: includeDetail || detector != nil,
                          contourScope: .window)
        let plan = LiveScreenDetailPlan(frame: frame, suggested: result.detailAreas, rows: result.controlRows)
        guard let transform = LiveScreenPixelTransform(
            pixels: CGRect(x: 0, y: 0, width: image.width, height: image.height), points: frame
        ) else { return (result.observations, result.timings) }
        async let guidance = LiveScreenControlFusion.guide(using: popupAnchor == nil ? detector : nil,
                                                            image: image, frame: frame, plan: plan,
                                                            allowAlternateScale: allowAlternateScale && popupAnchor == nil &&
                                                                (includeDetail || detector != nil))
        var observations = result.observations
        if includeDetail {
            for area in plan.local {
                guard !Task.isCancelled else { return ([], result.timings) }
                guard let rect = transform.pixelCrop(forScreenRect: area), let crop = image.cropping(to: rect) else { continue }
                let bounds = transform.screenRect(forPixels: rect)
                for accurate in accurateDetail ? [false, true] : [false] {
                    let detail = LiveScreenDetail.recover(crop, frame: bounds, accurateText: accurate, previousToggles: [])
                    observations = LiveScreenDetail.merge(observations, adding: detail)
                }
            }
            let quantities = await LiveScreenNumericFields.reread(image, frame: frame, existing: observations)
            observations = LiveScreenDetail.merge(observations, adding: quantities)
        }
        if let guidance = await guidance {
            let guided = await LiveScreenControlFusion.reread(guidance, image: image, frame: frame,
                                                              existing: observations, previousToggles: [])
            observations = recognizingMenu(in: LiveScreenDetail.merge(observations, adding: guided), image: image, frame: frame)
        }
        var candidates = observations.map { LiveScreenTree.Candidate(observation: $0, surface: 0) }
        if popupAnchor == nil {
            let panes = LiveScreenPaneLayout.division(in: image, frame: frame, observations: observations)
            LiveScreenPaneLayout.group(&candidates, by: panes, surface: 0)
        }
        return (LiveScreenPaneLayout.ordered(candidates).map(\.observation), result.timings)
    }

    static func scanPopup(_ image: CGImage, frame: CGRect, anchor: CGRect, measurementScale: CGFloat) -> Scan {
        let measurement = LiveScreenMeasurement(scale: measurementScale, origin: frame.origin)
        let result = scan(image, frame: frame.applying(measurement.toAnalysis),
                          popupAnchor: anchor.applying(measurement.toAnalysis), contourScope: .window)
        // Every option keeps its parent key and is projected back into the display's screen points.
        return .init(observations: result.observations.map(measurement.screen), timings: result.timings)
    }

    @concurrent package static func predictControls(_ image: CGImage, frame: CGRect, detector: LiveScreenControlDetector,
                                                    knownAreas: [CGRect]? = nil,
                                                    includeRows: Bool = true) async -> LiveScreenControlDetector.Inference {
        let result = knownAreas == nil ? scan(image, frame: frame, findDetail: true, contourScope: .window) : Scan()
        let plan = LiveScreenDetailPlan(frame: frame, suggested: knownAreas ?? result.detailAreas,
                                       rows: includeRows ? result.controlRows : [])
        return await LiveScreenControlFusion.predict(using: detector, image: image, frame: frame, plan: plan,
                                                    includePeripheralRows: includeRows && knownAreas == nil)
    }

    /// Reread an active control while full-window detail is paused for input.
    static func refreshControl(_ target: LiveScreenObservation, in source: LiveScreenFrame) -> LiveScreenObservation? {
        guard !Task.isCancelled, target.hitRect != nil, target.state.isEnabled != false else { return nil }
        let measurement = LiveScreenMeasurement(scale: target.measurementScale, origin: source.imageBounds.origin)
        let frame = measurement.analysis(source)
        let item = measurement.analysis(target)
        if LiveScreenNumericFields.isMeasuredInput(item) {
            return LiveScreenNumericFields.refreshedInput(item, in: frame).map(measurement.screen)
        }
        guard let hit = item.hitRect, item.role == .slider ||
            (target.measurementScale != 1 && [.radioButton, .popUpButton, .editableText, .searchField].contains(item.role))
        else { return nil }
        let area = (item.evidenceRect ?? item.bounds).union(hit).insetBy(dx: -32, dy: -56).intersection(frame.imageBounds)
        guard let crop = frame.cropWithBounds(area) else { return nil }
        let candidates = scan(crop.image, frame: crop.bounds).observations.filter { candidate in
            let nameMatches = candidate.label.compare(item.label, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            guard candidate.role == item.role, candidate.state.isEnabled != false,
                  nameMatches || (item.role == .slider && (candidate.label.isEmpty || item.label.isEmpty)),
                  let current = candidate.hitRect, LiveScreenGeometry.near(current, hit, within: 3) else { return false }
            if item.role == .slider, let start = item.slider?.start, let end = item.slider?.end, let slider = candidate.slider {
                return hypot(start.x - slider.start.x, start.y - slider.start.y) <= 3 &&
                    hypot(end.x - slider.end.x, end.y - slider.end.y) <= 3
            }
            return item.role != .slider
        }
        return candidates.count == 1 ? candidates.first.map(measurement.screen) : nil
    }

    static func scan(_ image: CGImage, frame: CGRect, popupAnchor: CGRect? = nil,
                     previousToggles: [ToggleReference] = [], findDetail: Bool = false,
                     accurateText: Bool = false, proposals: [LiveScreenControlDetector.Proposal] = [],
                     contourScope: LiveScreenContourBudget.Scope = .local) -> Scan {
        guard frame.width > 0, frame.height > 0, !Task.isCancelled else { return Scan() }
        let textureStart = ContinuousClock.now
        let maximumDimension = LiveScreenContourBudget.maximumDimension(for: image, scope: contourScope)
        guard !Task.isCancelled else { return Scan() }
        let visionStart = ContinuousClock.now
        let handler = VNImageRequestHandler(cgImage: image)
        let recognize = VNRecognizeTextRequest()
        recognize.recognitionLevel = accurateText ? .accurate : .fast
        recognize.automaticallyDetectsLanguage = true
        let outlineRequests = [true, false].map { darkOnLight in
            let request = VNDetectContoursRequest()
            request.maximumImageDimension = maximumDimension
            request.contrastAdjustment = 2
            request.detectsDarkOnLight = darkOnLight
            return request
        }
        // Dithered bitmap windows already have a small contour limit. Keep their thin borders intact.
        if contourScope == .window, maximumDimension != LiveScreenContourBudget.texturedDimension {
            _ = try? handler.perform([recognize])
            guard !Task.isCancelled else { return Scan() }
            // Vision 27.2 spent 19 seconds tracing text ink and its surrounding whitespace in
            // a 772 by 928 dialog on 4 Dec 2026. The outline pass needs control geometry. Keep
            // the original pixels for OCR and control classification, including icon/label detail.
            let text = (recognize.results ?? []).compactMap { result -> CGRect? in
                guard let candidate = result.topCandidates(1).first, candidate.confidence >= 0.5 else { return nil }
                return result.boundingBox
            }
            let outline = LiveScreenContourBudget.windowImage(image, maximumDimension: maximumDimension, text: text)
            guard !Task.isCancelled else { return Scan() }
            let outlineHandler = outline.map { VNImageRequestHandler(cgImage: $0) } ?? handler
            perform(outlineRequests, with: outlineHandler)
        } else {
            perform([recognize] + outlineRequests, with: handler)
        }
        guard !Task.isCancelled else { return Scan() }
        let classificationStart = ContinuousClock.now
        var originalText: [TextLine] = []
        let lines = (recognize.results ?? []).flatMap { result -> [TextLine] in
            guard let candidate = result.topCandidates(1).first, candidate.confidence >= 0.35 else { return [] }
            let bounds = screenRect(result.boundingBox, frame)
            originalText.append(TextLine(readable(candidate.string), bounds))
            return textLines(candidate, bounds: bounds, frame: frame)
        }
        guard !Task.isCancelled else { return Scan() }
        var contours: [Contour] = []
        var smallArrows: [CGRect] = []
        let pixelsPerPoint = min(CGFloat(image.width) / frame.width, CGFloat(image.height) / frame.height)
        for request in outlineRequests {
            var polarity: [Contour] = []
            for contour in request.results?.first?.topLevelContours ?? [] {
                collect(contour, frame: frame, depth: 0, pixelsPerPoint: pixelsPerPoint,
                        into: &polarity, smallArrows: &smallArrows)
                if polarity.count >= 500 { break }
            }
            contours.append(contentsOf: polarity)
            if Task.isCancelled { return Scan() }
        }
        guard !Task.isCancelled else { return Scan() }
        var baseline: [LiveScreenObservation]?
        let observations = classify(lines: lines, contours: contours, pixels: image, frame: frame,
                                    popupAnchor: popupAnchor, previousToggles: previousToggles, originalText: originalText,
                                    proposals: proposals, smallArrows: smallArrows,
                                    beforeCaptionedForms: findDetail ? { baseline = $0 } : nil)
        let layout = findDetail && popupAnchor == nil
            ? LiveScreenDetail.areas(frame: frame, image: image, contours: contours, observations: baseline ?? observations)
            : (regions: [], rows: [])
        let timings = ScanTimings(
            textureMilliseconds: milliseconds(textureStart.duration(to: visionStart)),
            visionMilliseconds: milliseconds(visionStart.duration(to: classificationStart)),
            classificationMilliseconds: milliseconds(classificationStart.duration(to: .now)),
            contourMaximumDimension: maximumDimension
        )
        return Scan(observations: observations, detailAreas: layout.regions, controlRows: layout.rows, timings: timings)
    }

    private static func perform(_ requests: [VNRequest], with handler: VNImageRequestHandler) {
        if (try? handler.perform(requests)) == nil {
            for request in requests where request.results == nil && !Task.isCancelled {
                _ = try? handler.perform([request])
            }
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }

    static func screenRect(_ box: CGRect, _ frame: CGRect) -> CGRect {
        CGRect(x: frame.minX + box.minX * frame.width, y: frame.minY + (1 - box.maxY) * frame.height,
               width: box.width * frame.width, height: box.height * frame.height)
    }

    static func textLines(_ candidate: VNRecognizedText, bounds: CGRect, frame: CGRect) -> [TextLine] {
        let source = candidate.string
        let words = source.split(whereSeparator: \.isWhitespace).compactMap { word -> (Substring, CGRect)? in
            guard let box = try? candidate.boundingBox(for: word.startIndex..<word.endIndex) else { return nil }
            return (word, screenRect(box.boundingBox, frame))
        }
        guard let first = words.first, words.count >= 2, words.count == source.split(whereSeparator: \.isWhitespace).count else {
            let label = readable(source)
            return label.isEmpty ? [] : [TextLine(label, bounds)]
        }
        var lines: [TextLine] = []
        var start = first.0.startIndex, end = first.0.endIndex, rect = first.1
        var initialWords = [first.1]
        for (word, box) in words.dropFirst() {
            // Vision occasionally describes everything on a horizontal line as one observation.
            if box.minX - rect.maxX > max(8, min(rect.height, box.height) * 0.72) {
                let label = readable(String(source[start..<end]))
                if !label.isEmpty { lines.append(TextLine(label, rect, initialWords: initialWords)) }
                start = word.startIndex
                rect = box
                initialWords = [box]
            } else {
                rect = rect.union(box)
                if initialWords.count < 3 { initialWords.append(box) }
            }
            end = word.endIndex
        }
        let label = readable(String(source[start..<end]))
        if !label.isEmpty { lines.append(TextLine(label, lines.isEmpty ? bounds : rect, initialWords: initialWords)) }
        return lines
    }

    static func readable(_ text: String) -> String {
        String(text.unicodeScalars.filter { ![0xFFFC, 0xFFFD, 0xFFFF].contains($0.value) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func collect(_ item: VNContour, frame: CGRect, depth: Int, pixelsPerPoint: CGFloat,
                                into output: inout [Contour], smallArrows: inout [CGRect]) {
        guard depth < 8, output.count < 500 else { return }
        let box = item.normalizedPath.boundingBoxOfPath
        let rect = screenRect(box, frame)
        if rect.width >= 2.8, rect.height >= 2.8, item.pointCount >= 4,
           rect.width < frame.width * 0.98, rect.height < frame.height * 0.98 {
            let points = item.normalizedPoints.map { point in
                CGPoint(x: (CGFloat(point.x) - box.minX) / box.width, y: (box.maxY - CGFloat(point.y)) / box.height)
            }
            output.append(Contour(rect, shape(points)))
        } else if smallArrows.count < 128, item.pointCount >= 3, rect.width <= 24, rect.height <= 14,
                  rect.height * pixelsPerPoint >= 1.85, rect.width * pixelsPerPoint >= 2.9,
                  (1.2...3).contains(rect.width / rect.height) {
            // A bitmap arrow is still several captured pixels wide at half-size. Keep it
            // available to the measured selector outline without treating it as a generic contour.
            smallArrows.append(rect)
        }
        for child in item.childContours {
            collect(child, frame: frame, depth: depth + 1, pixelsPerPoint: pixelsPerPoint,
                    into: &output, smallArrows: &smallArrows)
        }
    }

    private static func shape(_ points: [CGPoint]) -> Contour.Shape {
        if points.count >= 6, points.allSatisfy({ (0.57...1.37).contains(pow(2 * $0.x - 1, 2) + pow(2 * $0.y - 1, 2)) }) {
            return .oval
        }
        let corners = [CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1)]
        if corners.allSatisfy({ corner in points.contains { hypot(corner.x - $0.x, corner.y - $0.y) < 0.24 } }) {
            return .rectangle
        }
        let left = points.filter { $0.x < 0.17 }, right = points.filter { $0.x > 0.83 }, middle = points.filter { (0.3...0.7).contains($0.x) }
        if !left.isEmpty, !right.isEmpty, !middle.isEmpty {
            let ends = left + right
            if (ends.allSatisfy { $0.y < 0.62 } && middle.contains { $0.y > 0.83 })
                || (ends.allSatisfy { $0.y > 0.38 } && middle.contains { $0.y < 0.17 }) { return .chevron }
        }
        return .other
    }

    package struct ToggleReference: Sendable {
        let role: Role
        let label: String
        let hitRect: CGRect

        package init?(_ observation: LiveScreenObservation) {
            guard observation.role == .checkBox || observation.role == .radioButton,
                  observation.state.isChecked != nil, !observation.label.isEmpty,
                  let hitRect = observation.hitRect else { return nil }
            role = observation.role
            label = observation.label
            self.hitRect = hitRect
        }

        func matches(_ observation: LiveScreenObservation) -> Bool {
            guard observation.role == role,
                  label.compare(observation.label, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame,
                  let other = observation.hitRect else { return false }
            let overlap = hitRect.intersection(other)
            let area = max(hitRect.width * hitRect.height, other.width * other.height)
            return !overlap.isNull && overlap.width * overlap.height >= area * 0.65
        }
    }

    package static func classify(lines: [TextLine], contours: [Contour], pixels image: CGImage?, frame: CGRect,
                                 popupAnchor: CGRect? = nil, previousToggles: [ToggleReference] = [],
                                 originalText: [TextLine] = [],
                                 proposals: [LiveScreenControlDetector.Proposal] = [],
                                 smallArrows: [CGRect] = [],
                                 beforeCaptionedForms: (([LiveScreenObservation]) -> Void)? = nil) -> [LiveScreenObservation] {
        var text = Array(lines.prefix(600))
        text.removeAll { line in
            "oO○◯●0".contains(line.text) && line.text.count == 1 && contours.contains {
                $0.shape == .oval && (9...26).contains($0.rect.width) && $0.rect.insetBy(dx: -2, dy: -2).contains(center(line.rect))
            } && lines.contains { abs($0.rect.midY - line.rect.midY) <= 6 && (2...23).contains($0.rect.minX - line.rect.maxX) }
        }
        let pixels = image.flatMap { LiveScreenPixels(image: $0, frame: frame) }
        let enclosures = pixels.map { pixels in
            text.compactMap { line -> Contour? in
                if let box = pixels.enclosure(around: line.rect) { return Contour(box, .rectangle) }
                guard let arrow = contours.first(where: {
                    $0.shape == .chevron && (3...14).contains($0.rect.width) && (3...10).contains($0.rect.height)
                        && (7...104).contains($0.rect.minX - line.rect.maxX) && abs($0.rect.midY - line.rect.midY) <= 7
                }), let box = pixels.enclosure(around: line.rect.union(arrow.rect)) else { return nil }
                return Contour(box, .rectangle)
            }
        } ?? []
        let arrowBounds = smallArrows + contours.map(\.rect)
        let contours = distinctContours(contours + enclosures, within: frame, excluding: text)
        var usedText: Set<Int> = []
        var usedShapes: Set<Int> = []
        var result: [LiveScreenObservation] = []
        var captionedForms: [LiveScreenClassicFields.Match] = []

        var occupied: [CGRect] = []
        if let pixels {
            for selector in LiveScreenClassicSelectors.closed(in: pixels, frame: frame, arrows: arrowBounds) {
                let caption = LiveScreenClassicText.read(in: selector.captionBounds, pixels: pixels)
                    .last { line in line.text.last.map(":：.".contains) == true }
                let value = LiveScreenClassicText.valueReading(in: selector.valueBounds, focused: selector.isFocused == true,
                                                               pixels: pixels)
                let label = caption.map { $0.text.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) } ?? ""
                let evidence = caption.map { selector.bounds.union($0.rect) } ?? selector.bounds
                var item = LiveScreenObservation(role: .popUpButton, label: label, bounds: selector.bounds, hitRect: selector.hitRect,
                                                 state: .init(isFocused: selector.isFocused), value: value.map { .text($0.text) },
                                                 evidenceRect: evidence, clickWithoutHover: true)
                item.valueInkBounds = value?.inkBounds?.insetBy(dx: -4 * pixels.sampleSpacing, dy: -3 * pixels.sampleSpacing)
                    .intersection(selector.valueBounds)
                result.append(item)
                usedText.formUnion(text.indices.filter { evidence.contains(center(text[$0].rect)) })
                occupied.append(selector.bounds)
            }
        }
        if popupAnchor == nil, let pixels, let image {
            let choices = LiveScreenBackedChoices.read(lines: text, excluding: usedText, pixels: pixels, frame: frame)
                ?? LiveScreenTextChoices.recognize(lines: text, pixels: pixels, frame: frame, labels: originalText)
                ?? LiveScreenTextChoices.recover(lines: text, labels: originalText, image: image, pixels: pixels, frame: frame)
            if let choices {
                result += choices.observations
                usedText.formUnion(choices.usedText)
                occupied.append(choices.bounds)
                occupied += choices.observations.filter { $0.role == .button }.map(\.bounds)
            }
            for match in LiveScreenLinearControls.detect(lines: text, contours: contours, pixels: pixels, frame: frame, image: image)
                where usedText.isDisjoint(with: match.consumedText) && !occupied.contains(where: { $0.intersects(match.observation.bounds) }) {
                result.append(match.observation)
                usedText.formUnion(match.consumedText)
                occupied.append(match.observation.bounds)
            }
            if !originalText.isEmpty {
                for match in LiveScreenClassicFields.detect(lines: text, contours: contours, pixels: pixels, frame: frame, image: image)
                    where usedText.isDisjoint(with: match.consumedText) && !occupied.contains(where: { $0.intersects(match.observation.bounds) }) {
                    result.append(match.observation)
                    usedText.formUnion(match.consumedText)
                    occupied.append(match.observation.bounds)
                }
                let form = LiveScreenFormCells(pixels: pixels, frame: frame)
                let columns = form.columns(in: text, excluding: usedText)
                for selector in LiveScreenClassicSelectors.leading(in: text, excluding: usedText, columns: columns, scan: form) {
                    guard !occupied.contains(where: { $0.intersects(selector.bounds) }), let evidence = selector.evidenceRect else { continue }
                    result.append(selector)
                    usedText.formUnion(text.indices.filter { evidence.contains(center(text[$0].rect)) })
                    occupied.append(selector.bounds)
                }
                for match in LiveScreenNumericFields.detect(lines: text, excluding: usedText, scan: form, columns: columns)
                    where usedText.isDisjoint(with: match.consumedText) && !occupied.contains(where: { $0.intersects(match.box) }) {
                    result.append(match.observation)
                    usedText.formUnion(match.consumedText)
                    occupied.append(match.box)
                }
                let selectors = result.filter { $0.role == .popUpButton }.map(\.bounds)
                captionedForms = LiveScreenCaptionedControls.read(in: text, excluding: usedText, scan: form,
                                                                  knownSelectors: selectors).filter { match in
                    !occupied.contains { $0.intersects(match.observation.bounds) }
                }
            }
            // A published radio hit can guide another read while confirming the press. Re-read
            // the outline and its state immediately, without waiting for a second model pass.
            let radioLocations = previousToggles.filter { $0.role == .radioButton }.prefix(8).map {
                LiveScreenControlDetector.Proposal(role: $0.role, bounds: $0.hitRect, confidence: 1)
            }
            if let rings = LiveScreenRadioRings.recover(proposals: radioLocations + proposals, lines: text, pixels: pixels,
                                                       image: image, frame: frame) {
                result += rings.observations
                usedText.formUnion(rings.usedText)
                occupied += rings.observations.compactMap(\.hitRect)
            }
            for (index, choice) in classicChoices(in: pixels, image: originalText.isEmpty ? nil : image, frame: frame,
                                                   text: text, used: usedText, previous: previousToggles, proposals: proposals) {
                guard let hit = choice.hitRect, !occupied.contains(where: { $0.intersects(hit) }) else { continue }
                result.append(choice)
                usedText.insert(index)
                occupied.append(hit)
            }
            if !originalText.isEmpty {
                for choice in LiveScreenFocusedCheckboxes.recover(existing: result, pixels: pixels, image: image, frame: frame) {
                    guard let hit = choice.hitRect, !occupied.contains(where: { $0.intersects(hit) }) else { continue }
                    result.append(choice)
                    occupied.append(hit)
                    usedText.formUnion(text.indices.filter { choice.bounds.contains(center(text[$0].rect)) })
                }
            }
        }
        for index in contours.indices {
            let rect = contours[index].rect
            if occupied.contains(where: { $0.insetBy(dx: -3, dy: -3).contains(rect) }) { usedShapes.insert(index) }
        }

        @discardableResult
        func appendSlider(_ slider: LiveScreenSlider, bounds: CGRect, labelNear rect: CGRect) -> Bool {
            let label = labelBefore(rect, text: text, except: usedText)
            let visibleValue = valueAfter(bounds, text: text, except: usedText)
                ?? LiveScreenLinearControls.valueAboveThumb(of: slider, lines: text, excluding: usedText)
            guard label != nil || visibleValue != nil || pixels?.hasSliderBacking(in: bounds) == true else { return false }
            let offset = slider.start.y == slider.end.y
                ? (slider.thumb.x - slider.start.x) / (slider.end.x - slider.start.x)
                : (slider.thumb.y - slider.start.y) / (slider.end.y - slider.start.y)
            let value = visibleValue.map { LiveScreenValue.text(text[$0].text) }
                ?? .approximatePosition(Double(min(1, max(0, offset))))
            var caption = label.map { text[$0] }
            if caption == nil, popupAnchor == nil, let pixels {
                caption = LiveScreenLinearControls.sliderCaption(for: slider, bounds: bounds,
                                                                 beside: captionedForms.map(\.observation) + result,
                                                                 pixels: pixels, frame: frame)
                if let caption {
                    usedText.formUnion(text.indices.filter {
                        $0 != visibleValue && caption.rect.contains(center(text[$0].rect))
                            && caption.rect.intersection(text[$0].rect).width >= text[$0].rect.width * 0.65
                    })
                }
            }
            let evidence = [caption?.rect, visibleValue.map { text[$0].rect }].compactMap { $0 }.reduce(bounds) { $0.union($1) }
            result.append(LiveScreenObservation(role: .slider, label: caption?.text ?? "",
                                                bounds: bounds, hitRect: bounds, value: value,
                                                slider: slider, evidenceRect: evidence))
            if let label { usedText.insert(label) }
            if let visibleValue { usedText.insert(visibleValue) }
            return true
        }

        if let popupAnchor, let pixels, let panel = LiveScreenClassicSelectors.expanded(below: popupAnchor, in: pixels, frame: frame),
           !Task.isCancelled {
            let options = LiveScreenClassicText.readRows(in: panel.contentBounds, selected: panel.selectedBounds, pixels: pixels)
            if coherentOptions(in: panel.contentBounds, text: options, minimumSpacing: max(4, popupAnchor.height * 0.44)),
               !LiveScreenClassicSelectors.overlapsOpener(panel.bounds, opener: popupAnchor) || regularOverlappingOptions(options, in: panel) {
                if let index = result.firstIndex(where: { $0.role == .popUpButton && $0.bounds.intersects(popupAnchor) }) {
                    result[index].state.isExpanded = true
                } else {
                    // The attached panel can cover the opener's bottom rail. Keep the parent in the
                    // reading tree while its original hit is unavailable.
                    result.append(.init(role: .popUpButton, label: "", bounds: popupAnchor, state: .init(isExpanded: true)))
                }
                result += collection(panel.contentBounds, items: Array(options.indices), text: options, pixels: pixels,
                                     isMenu: true, selectedBand: panel.selectedBounds, clickWithoutHover: true)
                usedText.formUnion(text.indices.filter { panel.bounds.contains(center(text[$0].rect)) })
                usedShapes.formUnion(contours.indices.filter { panel.bounds.contains(center(contours[$0].rect)) })
            }
        }
        if let popupAnchor, let pixels, let image, !result.contains(where: { $0.role == .menu }),
           let menu = LiveScreenColumnMenu.read(below: popupAnchor, in: pixels, image: image, frame: frame) {
            if let index = result.firstIndex(where: { $0.role == .menuButton && $0.bounds.intersects(popupAnchor) }) {
                result[index].state.isExpanded = true
            } else {
                result.append(.init(role: .menuButton, label: "", bounds: popupAnchor, state: .init(isExpanded: true)))
            }
            var choices = collection(menu.bounds, items: Array(menu.options.indices), text: menu.options, pixels: pixels,
                                     isMenu: true, selectedBand: menu.selected, clickWithoutHover: true)
            for index in choices.indices where choices[index].role == .menuItem {
                if menu.selected == nil {
                    choices[index].state.isSelected = false
                    choices[index].state.isFocused = nil
                }
                if menu.muted.contains(where: { choices[index].bounds.contains(center(menu.options[$0].rect)) }) {
                    choices[index].state.isEnabled = false
                    choices[index].hitRect = nil
                    choices[index].clickWithoutHover = false
                }
            }
            result += choices
            usedText.formUnion(text.indices.filter { menu.bounds.contains(center(text[$0].rect)) })
            usedShapes.formUnion(contours.indices.filter { menu.bounds.contains(center(contours[$0].rect)) })
        }
        if let popupAnchor, !result.contains(where: { $0.role == .menu }),
           let menu = popup(in: frame, anchor: popupAnchor, contours: contours, text: text) {
            let items = text.indices.filter { menu.contains(center(text[$0].rect)) }
            if !items.isEmpty {
                if frame.contains(center(popupAnchor)),
                   !result.contains(where: { $0.role == .popUpButton && $0.bounds.intersects(popupAnchor) }) {
                    result.append(.init(role: .popUpButton, label: "", bounds: popupAnchor, state: .init(isExpanded: true)))
                }
                result.append(contentsOf: collection(menu, items: items, text: text, pixels: pixels, isMenu: true))
                usedText.formUnion(items)
            }
        }

        if popupAnchor == nil, let pixels, let image {
            var attempts = 0
            for (index, contour) in contours.enumerated() where !usedShapes.contains(index) {
                guard attempts < 2, !Task.isCancelled else { break }
                let rect = contour.rect
                guard contour.shape == .rectangle, rect.height >= 57, rect.width >= 44 else { continue }
                let contents = text.indices.filter {
                    !usedText.contains($0) && rect.insetBy(dx: 2, dy: 1).contains(center(text[$0].rect))
                }
                guard contents.count == 2,
                      let recovered = LiveScreenListRows.recoverMissing(between: contents.map { text[$0] }, in: rect,
                                                                        image: image, frame: frame, pixels: pixels,
                                                                        attempts: &attempts) else { continue }
                let rows = text + [recovered]
                let visible = contents + [text.count]
                guard list(in: rect, items: visible, text: rows, pixels: pixels) else { continue }
                result += collection(rect, items: visible, text: rows, pixels: pixels, isMenu: false)
                usedText.formUnion(contents)
                usedShapes.formUnion(contours.indices.filter { rect.insetBy(dx: -2, dy: -2).contains(contours[$0].rect) })
            }
        }

        for (index, contour) in contours.enumerated() where !usedShapes.contains(index) {
            let rect = contour.rect
            if let label = labelBeside(rect, text: text, except: usedText),
               (9...26).contains(rect.width), (9...26).contains(rect.height), abs(rect.width - rect.height) <= 4,
               min(rect.width, rect.height) >= text[label].rect.height * 0.72,
               contour.shape == .rectangle || contour.shape == .oval {
                let role: Role = contour.shape == .oval ? .radioButton : .checkBox
                // Status icons beside captions can have the same outline. Keep the caption readable
                // unless the enclosed pixels also show a tick, a radio dot, or a blank interior.
                guard let checked = pixels?.checked(in: rect, round: role == .radioButton) else { continue }
                let state = LiveScreenState(isChecked: checked)
                result.append(LiveScreenObservation(role: role, label: text[label].text, bounds: rect.union(text[label].rect),
                                                    hitRect: rect, state: state))
                usedText.insert(label)
                usedShapes.insert(index)
                continue
            }

            if let (slider, bounds, thumbIndex) = sliderGeometry(contour, contours: contours, pixels: pixels),
               !result.contains(where: { $0.role == .slider && $0.bounds.intersects(bounds) }),
               appendSlider(slider, bounds: bounds, labelNear: rect) {
                usedShapes.insert(index)
                if let thumbIndex { usedShapes.insert(thumbIndex) }
                continue
            }

            guard contour.shape == .rectangle, rect.width >= 18, rect.height >= 16 else { continue }
            let contents = text.indices.filter { !usedText.contains($0) && rect.insetBy(dx: 2, dy: 1).contains(center(text[$0].rect)) }
            if rect.height >= 57, contents.count >= 3, let pixels,
               list(in: rect, items: contents, text: text, pixels: pixels) {
                result.append(contentsOf: collection(rect, items: contents, text: text, pixels: pixels, isMenu: false))
                usedText.formUnion(contents)
                usedShapes.insert(index)
                continue
            }
            guard rect.height <= 44, contents.count <= 1 else { continue }
            if let label = contents.first, let pixels,
               LiveScreenGlyphCandidates.isIconFragment(text[label], inside: rect, pixels: pixels) {
                result.append(.init(role: .image, label: "", bounds: rect, evidenceRect: rect, visualCandidateRole: .button,
                                    hasIndependentShapeEvidence: true, glyphBounds: rect))
                usedText.insert(label)
                usedShapes.insert(index)
            } else if let (control, consumed) = enclosedControl(rect, contents: contents, contours: contours, text: text, pixels: pixels,
                                                                excluding: usedText) {
                result.append(control)
                usedText.formUnion(consumed)
                usedShapes.insert(index)
            } else if contents.isEmpty, (18...48).contains(rect.width), rect.height <= 48,
                      let glyph = contours.indices.first(where: { containedGlyph(contours[$0], in: rect, pixels: pixels) }) {
                // A decorative logo on a 3D surface can have the same enclosed silhouette as a button.
                result.append(LiveScreenObservation(role: .image, label: "", bounds: rect, evidenceRect: rect,
                                                    visualCandidateRole: .button, hasIndependentShapeEvidence: true,
                                                    glyphBounds: contours[glyph].rect))
                usedShapes.formUnion([index, glyph])
            }
        }

        if let pixels {
            recoverToggles(in: pixels, text: text, previous: previousToggles, proposals: proposals,
                           usedText: &usedText, observations: &result)
        }

        if popupAnchor == nil, let pixels {
            let reserved = result.compactMap { observation in
                // A read-only track and a keyboard row cannot be upgraded to drag targets by another detector.
                observation.role == .progressBar || observation.role == .slider || observation.keyboardChoiceIndex != nil
                    ? observation.bounds : observation.hitRect
            }
            for (slider, bounds) in pixels.mutedSliders(in: frame, excluding: reserved) {
                appendSlider(slider, bounds: bounds, labelNear: bounds)
            }
        }

        if popupAnchor == nil, let image {
            for tab in LiveScreenDockTabs.read(in: image, frame: frame, lines: text) {
                let caption = tab.evidenceRect ?? tab.bounds
                result.removeAll { item in
                    // A low-contrast tab recess can resemble an empty-label field. Prefer
                    // the backed tab relationship when both readings describe the same text.
                    guard item.role == .editableText, item.label.isEmpty, item.state.isFocused != true,
                          item.bounds.contains(center(caption)), abs(item.bounds.midY - caption.midY) <= 7,
                          case .text(let value) = item.value else { return false }
                    return value.compare(tab.label, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                }
                guard !result.contains(where: { item in
                    item.hitRect?.contains(center(caption)) == true ||
                        ([.tab, .listItem, .menuItem].contains(item.role) && item.bounds.contains(center(caption)))
                }) else { continue }
                result.append(tab)
                usedText.formUnion(text.indices.filter { caption.contains(center(text[$0].rect)) })
            }
        }

        // Keep compact glyphs available to read or name. A glyph alone could be a decorative image.
        for (index, contour) in contours.enumerated() where !usedShapes.contains(index) {
            let rect = contour.rect
            guard (13...48).contains(rect.width), (13...48).contains(rect.height), !contourIsInsideControl(rect, result),
                  contour.shape == .rectangle || contour.shape == .other,
                  !text.contains(where: { $0.rect.intersects(rect) }) else { continue }
            result.append(LiveScreenObservation(role: .image, label: "", bounds: rect))
        }

        for index in text.indices where !usedText.contains(index) {
            result.append(LiveScreenObservation(role: .staticText, label: text[index].text, bounds: text[index].rect))
        }
        if popupAnchor == nil, let image { result = recognizingMenu(in: result, image: image, frame: frame) }
        addRadioGroups(to: &result)
        if !captionedForms.isEmpty {
            // Replacing an OCR word can move the precision crop and hide the controls it
            // would corroborate. Detail planning sees the same observations as before.
            beforeCaptionedForms?(ordered(result))
            result = LiveScreenCaptionedControls.inserting(captionedForms, into: result, lines: text)
        }
        return ordered(result)
    }

    private static func ordered(_ observations: [LiveScreenObservation]) -> [LiveScreenObservation] {
        observations.sorted {
            let first = Int(($0.key == nil ? $0.bounds.midY : $0.bounds.minY) / 12)
            let second = Int(($1.key == nil ? $1.bounds.midY : $1.bounds.minY) / 12)
            if first != second { return first < second }
            if $0.bounds.minX != $1.bounds.minX { return $0.bounds.minX < $1.bounds.minX }
            return $0.key != nil && $1.key == nil
        }
    }

    static func recognizingMenu(in observations: [LiveScreenObservation], image: CGImage,
                               frame: CGRect) -> [LiveScreenObservation] {
        guard !observations.contains(where: { $0.role == .menuBar }) else { return observations }
        let lines = observations.compactMap { item in
            item.role == .staticText ? TextLine(item.label, item.bounds) : nil
        }
        let menu = LiveScreenMenuBand.read(in: observations, lines: lines, image: image, frame: frame)
        guard !menu.isEmpty else { return observations }
        let captions = menu.filter { $0.role == .menuButton }
        return observations.filter { item in
            if item.role == .staticText { return !captions.contains { $0.bounds.contains(center(item.bounds)) } }
            if item.role == .button, item.parentKey == nil, item.glyphBounds == nil, !item.hasIndependentShapeEvidence {
                return !captions.contains {
                    item.bounds.contains($0.bounds) &&
                        item.label.compare($0.label, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                }
            }
            return true
        } + menu
    }

    private static func classicChoices(in pixels: LiveScreenPixels, image: CGImage?, frame: CGRect, text: [TextLine], used: Set<Int>,
                                       previous: [ToggleReference],
                                       proposals: [LiveScreenControlDetector.Proposal]) -> [(Int, LiveScreenObservation)] {
        func observation(for glyph: LiveScreenChoiceGlyphs.Glyph, label: String, rect: CGRect) -> LiveScreenObservation {
            let bounds = glyph.rect.union(rect)
            return LiveScreenObservation(role: glyph.round ? .radioButton : .checkBox, label: label, bounds: bounds,
                                         hitRect: glyph.rect, state: .init(isChecked: glyph.isChecked), evidenceRect: bounds)
        }
        var squareRereads = 0
        let candidates = text.indices.compactMap { index -> (index: Int, glyph: LiveScreenChoiceGlyphs.Glyph,
                                                              item: LiveScreenObservation, merged: Bool)? in
            let line = text[index]
            guard !Task.isCancelled, !used.contains(index) else { return nil }
            let merged = LiveScreenChoiceGlyphs.atLeadingToken(of: line.text, rect: line.rect, in: pixels)
                ?? LiveScreenChoiceGlyphs.atLeadingSquare(of: line, in: pixels)
            guard var glyph = merged?.glyph ?? LiveScreenChoiceGlyphs.beside(line.rect, in: pixels),
                  !text.indices.contains(where: { $0 != index && text[$0].rect.intersects(glyph.rect) }) else { return nil }
            if !glyph.round, glyph.isChecked == nil, let image, let caption = merged?.rect, squareRereads < 2 {
                squareRereads += 1
                if let detailed = LiveScreenChoiceGlyphs.rereadSquare(glyph, beside: caption, image: image, frame: frame) {
                    glyph = detailed
                }
            }
            let item = observation(for: glyph, label: merged?.label ?? line.text, rect: merged?.rect ?? line.rect)
            return (index, glyph, item, merged != nil)
        }
        var choices = candidates.map { ($0.index, $0.item) }
        if let image {
            var known = candidates.map { $0.glyph.rect }
            var rereads = 0
            let adjacent = candidates.lazy.filter { $0.glyph.round && ($0.merged || $0.glyph.isChecked == false) }
            for candidate in adjacent.prefix(8) {
                // At reduced capture density, OCR can omit the selected option even though both
                // marks remain visible. Use the known empty ring to locate the missing selected one.
                guard !Task.isCancelled, rereads < 2 else { break }
                guard let sibling = LiveScreenChoiceGlyphs.rereadSibling(of: candidate.glyph, in: pixels, image: image,
                                                                          frame: frame, excluding: known, attempts: &rereads),
                      !text.indices.contains(where: {
                          $0 != candidate.index && text[$0].rect.intersects(sibling.rect)
                      }) else { continue }
                known.append(sibling.glyph.rect)
                choices.append((candidate.index, observation(for: sibling.glyph, label: sibling.label, rect: sibling.rect)))
            }
        }
        let readingOrder = choices.sorted { $0.1.bounds.midY < $1.1.bounds.midY }
        var supported = Set(choices.compactMap { index, choice in
            choice.state.isChecked == true || previous.contains(where: { $0.matches(choice) })
                || corroboratedToggle(choice, proposals: proposals) ? index : nil
        })
        // Repeated outlined marks with their own leading OCR token can establish an all-empty
        // checkbox form. A single blank square beside a caption still needs other evidence.
        let squares = candidates.filter { $0.merged && !$0.glyph.round && $0.glyph.isChecked != nil }
        for square in squares where squares.contains(where: {
            LiveScreenChoiceGlyphs.matchesFormSquare(square.glyph.rect, $0.glyph.rect, in: pixels)
        }) {
            supported.insert(square.index)
        }
        // An empty frame can be a badge. Follow only contiguous marks of the same kind from a known control.
        for columnOrder in [readingOrder, Array(readingOrder.reversed())] {
            for (index, choice) in columnOrder where !supported.contains(index) {
                guard let hit = choice.hitRect, choices.contains(where: { otherIndex, other in
                    guard supported.contains(otherIndex), other.role == choice.role, let rect = other.hitRect else { return false }
                    return alignedToggle(rect, with: hit)
                }) else { continue }
                supported.insert(index)
            }
        }
        return choices.filter { supported.contains($0.0) }
    }

    private static func recoverToggles(in pixels: LiveScreenPixels, text: [TextLine], previous: [ToggleReference],
                                       proposals: [LiveScreenControlDetector.Proposal], usedText: inout Set<Int>, observations: inout [LiveScreenObservation]) {
        let recovered = text.indices.compactMap { index -> (Int, LiveScreenObservation)? in
            guard !Task.isCancelled, !usedText.contains(index) else { return nil }
            let label = text[index]
            guard let toggle = pixels.toggleBeside(label.rect),
                  !text.indices.contains(where: { $0 != index && text[$0].rect.intersects(toggle.rect) }),
                  !observations.contains(where: { $0.hitRect?.intersects(toggle.rect) == true }) else { return nil }
            return (index, LiveScreenObservation(role: toggle.round ? .radioButton : .checkBox, label: label.text,
                                                 bounds: toggle.rect.union(label.rect), hitRect: toggle.rect,
                                                 state: LiveScreenState(isChecked: toggle.isChecked)))
        }
        let markedToggles = (observations + recovered.map { $0.1 }).compactMap { observation -> CGRect? in
            guard observation.role == .checkBox || observation.role == .radioButton,
                  observation.state.isChecked == true else { return nil }
            return observation.hitRect
        }
        for (index, node) in recovered {
            guard let rect = node.hitRect, !observations.contains(where: { $0.hitRect?.intersects(rect) == true }) else { continue }
            // Empty silhouettes can be status badges. Require a marked sibling or a match to earlier
            // evidence from this window. The latest pixels always determine the state and hit region.
            guard node.state.isChecked == true || previous.contains(where: { $0.matches(node) })
                || corroboratedToggle(node, proposals: proposals)
                || markedToggles.contains(where: { alignedToggle($0, with: rect) }) else { continue }
            observations.append(node)
            usedText.insert(index)
        }
    }

    private static func corroboratedToggle(_ observed: LiveScreenObservation,
                                            proposals: [LiveScreenControlDetector.Proposal]) -> Bool {
        guard observed.state.isChecked != nil, let chrome = observed.hitRect else { return false }
        // The model may confirm the role of a label and a quiet closed outline. Read both the
        // actual hit region and the mark from the pixels even when the model supplies a box.
        return proposals.contains {
            $0.confidence >= 0.30 && $0.role == observed.role && LiveScreenControlFusion.overlaps($0.bounds, chrome)
        }
    }

    private static func alignedToggle(_ other: CGRect, with rect: CGRect) -> Bool {
        let diameter = min(other.width, rect.width)
        return abs(other.minX - rect.minX) <= diameter * 0.25
            && (diameter * 0.875...diameter * 4).contains(abs(other.midY - rect.midY))
    }

    private static func distinctContours(_ contours: [Contour], within frame: CGRect, excluding text: [TextLine]) -> [Contour] {
        let ranked = contours.prefix(1_600).filter { contour in
            let rect = contour.rect
            guard !rect.isEmpty, frame.contains(rect) else { return false }
            return !text.contains { $0.rect.insetBy(dx: -1, dy: -1).contains(rect) }
        }.sorted { $0.rect.width * $0.rect.height > $1.rect.width * $1.rect.height }
        var distinct: [Contour] = []
        for contour in ranked {
            let rect = contour.rect
            guard !distinct.contains(where: {
                let old = $0.rect
                return abs(old.midX - rect.midX) < 2 && abs(old.midY - rect.midY) < 2
                    && abs(old.width - rect.width) <= max(3, rect.width * 0.07)
                    && abs(old.height - rect.height) <= max(3, rect.height * 0.07)
            }) else { continue }
            distinct.append(contour)
        }
        return distinct
    }

    private static func containedGlyph(_ glyph: Contour, in rect: CGRect, pixels: LiveScreenPixels?) -> Bool {
        let box = glyph.rect
        guard (7...28).contains(box.width), (7...28).contains(box.height), rect.insetBy(dx: 3, dy: 3).contains(box),
              abs(box.midX - rect.midX) <= 5, abs(box.midY - rect.midY) <= 5 else { return false }
        // The contour may be the other side of the same border. Require backing pixels between it and the outer edge.
        return pixels?.hasInsetGap(around: box, in: rect) == true
    }

    private static func labelBeside(_ rect: CGRect, text: [TextLine], except: Set<Int>) -> Int? {
        text.indices.filter {
            let label = text[$0].rect
            return !except.contains($0) && abs(label.midY - rect.midY) <= 6 && (2...23).contains(label.minX - rect.maxX)
        }.min { text[$0].rect.minX < text[$1].rect.minX }
    }

    private static func labelBefore(_ rect: CGRect, text: [TextLine], except: Set<Int>) -> Int? {
        text.indices.filter {
            let label = text[$0].rect
            let left = abs(label.midY - rect.midY) <= 7 && (2...25).contains(rect.minX - label.maxX)
            let above = abs(label.minX - rect.minX) <= 12 && (2...18).contains(rect.minY - label.maxY)
            return !except.contains($0) && (left || above)
        }.min { distance(text[$0].rect, rect) < distance(text[$1].rect, rect) }
    }

    private static func valueAfter(_ rect: CGRect, text: [TextLine], except: Set<Int>) -> Int? {
        text.indices.first {
            let line = text[$0]
            return !except.contains($0) && abs(line.rect.midY - rect.midY) <= 9
                && (2...35).contains(line.rect.minX - rect.maxX)
                && line.text.drop(while: { "+−-".contains($0) }).first?.isNumber == true
        }
    }

    private static func sliderGeometry(_ contour: Contour, contours: [Contour], pixels: LiveScreenPixels?) -> (LiveScreenSlider, CGRect, Int?)? {
        let rect = contour.rect
        if contour.shape == .rectangle, let track = sliderTrack(rect),
           let thumb = contours.indices.first(where: { sliderThumb(contours[$0], near: rect, horizontal: track.horizontal) }) {
            let knob = contours[thumb].rect
            return (LiveScreenSlider(start: track.start, end: track.end, thumb: center(knob)), rect.union(knob), thumb)
        }
        var footprint = rect
        var secondRail: Int?
        if let track = sliderTrack(rect), track.horizontal {
            // The handle can break the contour into two aligned pieces of track.
            secondRail = contours.indices.first { index in
                let other = contours[index].rect
                return contours[index].shape == .rectangle && (2...9).contains(other.height) && other.width >= 20
                    && abs(other.midY - rect.midY) < 2 && (6...32).contains(other.minX - rect.maxX)
            }
            if let secondRail {
                let right = contours[secondRail].rect
                let height = min(28, right.minX - rect.maxX + 4)
                footprint = CGRect(x: rect.minX, y: rect.midY - height / 2, width: right.maxX - rect.minX, height: height)
            }
        }
        if let slider = pixels?.mergedSlider(in: footprint) {
            let bounds = CGRect(x: slider.start.x, y: footprint.minY, width: slider.end.x - slider.start.x, height: footprint.height)
            return (slider, bounds, secondRail)
        }
        if contour.shape == .oval, let slider = pixels?.slider(aroundThumb: rect) {
            let bounds = CGRect(x: slider.start.x, y: rect.minY, width: slider.end.x - slider.start.x, height: rect.height)
            return (slider, bounds, nil)
        }
        return nil
    }

    private static func sliderTrack(_ rect: CGRect) -> (start: CGPoint, end: CGPoint, horizontal: Bool)? {
        if rect.width >= max(42, rect.height * 7), (2...9).contains(rect.height) {
            return (CGPoint(x: rect.minX, y: rect.midY), CGPoint(x: rect.maxX, y: rect.midY), true)
        }
        if rect.height >= max(42, rect.width * 7), (2...9).contains(rect.width) {
            return (CGPoint(x: rect.midX, y: rect.maxY), CGPoint(x: rect.midX, y: rect.minY), false)
        }
        return nil
    }

    private static func sliderThumb(_ candidate: Contour, near track: CGRect, horizontal: Bool) -> Bool {
        let knob = candidate.rect
        guard candidate.shape == .oval, (8...32).contains(knob.width), (8...32).contains(knob.height) else { return false }
        if horizontal { return (track.minX - 2...track.maxX + 2).contains(knob.midX) && abs(knob.midY - track.midY) <= 3 }
        return (track.minY - 2...track.maxY + 2).contains(knob.midY) && abs(knob.midX - track.midX) <= 3
    }

    static func addRadioGroups(to result: inout [LiveScreenObservation]) {
        result.removeAll { $0.role == .groupBox && $0.key?.hasPrefix("radio-") == true }
        for index in result.indices where result[index].role == .radioButton && result[index].parentKey?.hasPrefix("radio-") == true {
            result[index].parentKey = nil
        }
        var groups: [[Int]] = []
        let radios = result.indices.filter { result[$0].role == .radioButton }.sorted { result[$0].bounds.minY < result[$1].bounds.minY }
        for index in radios {
            let rect = result[index].hitRect ?? result[index].bounds
            if let group = groups.firstIndex(where: { members in
                guard let last = members.last else { return false }
                let previous = result[last].hitRect ?? result[last].bounds
                let diameter = min(rect.width, previous.width)
                let classic = result[index].evidenceRect != nil && result[last].evidenceRect != nil && diameter <= 16
                return abs(rect.minX - previous.minX) <= diameter * 0.25
                    && (diameter * 0.1...diameter * (classic ? 3.5 : 1.3)).contains(rect.minY - previous.maxY)
            }) {
                groups[group].append(index)
            } else {
                groups.append([index])
            }
        }
        for group in groups where group.count >= 2 {
            // Two checked circles cannot establish one exclusive group just from alignment.
            guard group.filter({ result[$0].state.isChecked == true }).count <= 1 else { continue }
            let bounds = group.reduce(CGRect.null) { $0.union(result[$1].bounds) }
            let key = "radio-\(Int(bounds.minX.rounded())),\(Int(bounds.minY.rounded()))"
            for index in group { result[index].parentKey = key }
            result.append(LiveScreenObservation(role: .groupBox, label: "", bounds: bounds, key: key))
        }
        LiveScreenRadioRings.groupHorizontal(in: &result)
    }

    private static func enclosedControl(_ rect: CGRect, contents: [Int], contours: [Contour], text: [TextLine], pixels: LiveScreenPixels?,
                                        excluding: Set<Int>) -> (LiveScreenObservation, [Int])? {
        let inside = contents.first.map { text[$0] }
        let before = labelBefore(rect, text: text, except: excluding)
        let label = before.map { text[$0].text }
        let evidence = before.map { rect.union(text[$0].rect) }
        let arrow = contours.contains { candidate in
            let arrow = candidate.rect
            return candidate.shape == .chevron && (3...19).contains(arrow.width) && (3...15).contains(arrow.height)
                && rect.contains(center(arrow)) && arrow.midX > rect.midX
                && abs(arrow.midY - rect.midY) <= 7 && (inside?.rect.maxX ?? rect.minX) + 3 < arrow.minX
        }
        let trailing = pixels.flatMap { LiveScreenClassicSelectors.trailingArrow(in: rect, pixels: $0) }
        if arrow || trailing.map({ $0.minX > (inside?.rect.maxX ?? rect.minX) + 3 }) == true
            || pixels?.popupMark(in: rect, after: inside?.rect.maxX ?? rect.midX) == true, inside != nil || label != nil {
            let caption = before ?? text.indices.first {
                let line = text[$0].rect
                return !excluding.contains($0) && abs(line.midY - rect.midY) <= rect.height * 0.30
                    && (3...rect.height * 2.7).contains(rect.minX - line.maxX)
            }
            return (LiveScreenObservation(role: .popUpButton, label: caption.map { text[$0].text } ?? inside?.text ?? "", bounds: rect,
                                          hitRect: rect,
                                          value: inside.map { .text($0.text) },
                                          evidenceRect: caption.map { rect.union(text[$0].rect) }),
                    contents + [caption].compactMap { $0 })
        }
        if let inside, abs(inside.rect.midX - rect.midX) <= max(4, rect.width * 0.10),
           inside.rect.width + 10 < rect.width, inside.text.count < 45 {
            return (LiveScreenObservation(role: .button, label: inside.text, bounds: rect, hitRect: rect), contents)
        }
        if rect.width >= max(72, rect.height * 3), before != nil || inside != nil,
           (inside.map { $0.rect.minX - rect.minX <= 18 && $0.rect.maxX < rect.midX + 25 } ?? true) {
            if let pixels, LiveScreenClassicFields.isCaptionBand(rect, contours: contours, pixels: pixels) { return nil }
            let masked = inside.map { !$0.text.isEmpty && $0.text.allSatisfy { "•●∙*".contains($0) } } == true
            let focused = !masked && pixels?.hasFieldFocusRing(in: rect) == true
            return (LiveScreenObservation(role: masked ? .passwordEdit : .editableText, label: label ?? "", bounds: rect,
                                          hitRect: rect, state: LiveScreenState(isFocused: focused ? true : nil),
                                          value: masked ? nil : inside.map { .text($0.text) }, evidenceRect: evidence),
                    contents + [before].compactMap { $0 })
        }
        return nil
    }

    private static func popup(in frame: CGRect, anchor: CGRect, contours: [Contour], text: [TextLine]) -> CGRect? {
        let center = center(anchor)
        let likely = contours.filter { contour in
            let rect = contour.rect
            return contour.shape == .rectangle && rect.width >= 44 && rect.height >= 24
                && rect.height <= frame.height * 0.85 && rect.width <= max(340, anchor.width * 2.5)
                && (rect.minX - 24...rect.maxX + 24).contains(center.x)
                && (abs(rect.minY - anchor.maxY) <= 40 || abs(rect.maxY - anchor.minY) <= 40)
                && coherentOptions(in: rect, text: text)
        }.min { distance($0.rect, anchor) < distance($1.rect, anchor) }
        if let likely { return likely.rect }
        // An explicit popup surface from capture may exclude the opening control and have no internal border.
        if !frame.contains(center), frame.width <= max(360, anchor.width * 2.5),
           frame.height <= 460, frame.insetBy(dx: -30, dy: -40).intersects(anchor), coherentOptions(in: frame, text: text) { return frame }
        return nil
    }

    private static func coherentOptions(in rect: CGRect, text: [TextLine], minimumSpacing: CGFloat = 10) -> Bool {
        let rows = text.map(\.rect).filter { rect.contains(center($0)) }.sorted { $0.midY < $1.midY }
        guard minimumSpacing <= 50, let first = rows.first, rows.count >= 2 else { return false }
        return rows.allSatisfy { abs($0.minX - first.minX) <= 16 }
            && zip(rows, rows.dropFirst()).allSatisfy { (minimumSpacing...50).contains($1.midY - $0.midY) }
    }

    private static func regularOverlappingOptions(_ text: [TextLine], in panel: LiveScreenClassicSelectors.Panel) -> Bool {
        let body = panel.contentBounds
        let rows = text.map(\.rect).sorted { $0.midY < $1.midY }
        guard let selected = panel.selectedBounds, let first = rows.first, let last = rows.last,
              rows.count >= 2, rows.lazy.filter({ selected.contains(center($0)) }).prefix(2).count == 1 else { return false }
        let pitch = selected.height
        // An enclosed list underneath the opener, a paragraph, or an unrelated caption must
        // not take over the reader just because a nearby box has a blue stripe.
        return first.midY - body.minY <= pitch * 0.86 && body.maxY - last.midY <= pitch * 0.86 &&
            rows.allSatisfy { $0.height <= pitch * 0.86 } &&
            zip(rows, rows.dropFirst()).allSatisfy { abs($1.midY - $0.midY - pitch) <= pitch * 0.23 }
    }

    private static func list(in rect: CGRect, items: [Int], text: [TextLine], pixels: LiveScreenPixels) -> Bool {
        let rows = items.map { text[$0].rect }.sorted { $0.midY < $1.midY }
        let separation = zip(rows, rows.dropFirst()).map { $1.midY - $0.midY }
        guard rows.allSatisfy({ abs($0.minX - rows[0].minX) <= 9 }),
              separation.allSatisfy({ (12...42).contains($0) }) else { return false }
        if rows.contains(where: { pixels.highlight(in: rect, at: $0.midY, rowHeight: $0.height + 8) }) { return true }

        // A list can start with no selection at all. Require repeated row dividers in the pixels in addition
        // to evenly spaced, short labels, since a box around aligned text can also be a block of prose.
        guard let shortest = separation.min(), let longest = separation.max(),
              longest - shortest <= max(4, shortest * 0.2),
              rows.allSatisfy({ $0.height <= shortest * 0.7 && $0.maxX < rect.maxX - 12 }),
              items.allSatisfy({ text[$0].text.split(whereSeparator: \.isWhitespace).count <= 8 }) else { return false }
        return zip(rows, rows.dropFirst()).allSatisfy { upper, lower in
            pixels.hasRowDivider(in: rect, between: upper.maxY, and: lower.minY)
        }
    }

    private static func collection(_ rect: CGRect, items: [Int], text: [TextLine], pixels: LiveScreenPixels?,
                                   isMenu: Bool, selectedBand: CGRect? = nil, clickWithoutHover: Bool = false) -> [LiveScreenObservation] {
        let role: Role = isMenu ? .menu : .list
        let key = "\(role.rawValue)-\(Int(rect.minX.rounded())),\(Int(rect.minY.rounded()))"
        let rows = items.sorted { text[$0].rect.midY < text[$1].rect.midY }
        var result = [LiveScreenObservation(role: role, label: "", bounds: rect, key: key)]
        var highlightedRows = 0
        for (row, index) in rows.enumerated() {
            let line = text[index]
            let lower = row > 0 ? (line.rect.midY + text[rows[row - 1]].rect.midY) / 2 : rect.minY
            let upper = row + 1 < rows.count ? (line.rect.midY + text[rows[row + 1]].rect.midY) / 2 : rect.maxY
            let bounds = CGRect(x: rect.minX, y: max(lower, line.rect.minY - 5), width: rect.width,
                                height: min(upper, line.rect.maxY + 5) - max(lower, line.rect.minY - 5))
            guard bounds.height > 1, bounds.contains(center(line.rect)) else { continue }
            let hit = line.rect.intersection(bounds.insetBy(dx: 1, dy: 1))
            guard hit.width >= 4, hit.height >= 3 else { continue }
            let selected = selectedBand.map { $0.contains(center(line.rect)) }
            let highlighted = selected ?? (pixels?.highlight(in: rect, at: line.rect.midY, rowHeight: bounds.height) == true)
            if highlighted { highlightedRows += 1 }
            let state = isMenu ? LiveScreenState(isSelected: selected, isFocused: highlighted ? true : nil)
                : LiveScreenState(isSelected: highlighted ? true : nil)
            result.append(LiveScreenObservation(role: isMenu ? .menuItem : .listItem, label: line.text, bounds: bounds,
                                                hitRect: hit, state: state, parentKey: key,
                                                clickWithoutHover: clickWithoutHover))
        }
        if !isMenu, highlightedRows >= 2 { result[0].multiSelect = true }
        return result
    }

    private static func contourIsInsideControl(_ rect: CGRect, _ observations: [LiveScreenObservation]) -> Bool {
        observations.contains { $0.bounds.contains(center(rect)) || $0.bounds.intersects(rect) }
    }

    private static func center(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }
    private static func distance(_ first: CGRect, _ second: CGRect) -> CGFloat {
        hypot(first.midX - second.midX, first.midY - second.midY)
    }
}
