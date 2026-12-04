// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Vision

/// Recognises choices drawn as text. A visible highlight is evidence of the active keyboard row.
nonisolated enum LiveScreenTextChoices {
    struct Match {
        let observations: [LiveScreenObservation]
        let usedText: Set<Int>
        let bounds: CGRect
    }

    private struct Row {
        var text: String
        var rect: CGRect
        var indices: Set<Int>

        var cell: CGFloat {
            rect.width / CGFloat(max(1, text.count))
        }

        var startsWithMarker: Bool { LiveScreenTextChoices.startsWithMarker(text) }
        var textStart: CGFloat { rect.minX + (startsWithMarker ? cell : 0) }
    }

    private struct Selection {
        let rows: [Row]
        let highlighted: Int
        let menu: Bool
        let extent: CGRect
        var band: Band? = nil
    }

    private struct Band {
        let bounds: CGRect
        let inside: LiveScreenPixels.Colour
        let outside: LiveScreenPixels.Colour
    }

    static func recognize(lines: [LiveScreenDetection.TextLine], pixels: LiveScreenPixels, frame: CGRect,
                          labels: [LiveScreenDetection.TextLine] = []) -> Match? {
        if let toggles = toggleChoices(lines: lines, labels: labels, pixels: pixels, frame: frame) { return toggles }
        let rows = joinedRows(lines)
        var best: Selection?
        for active in rows {
            guard !Task.isCancelled else { return nil }
            let selection = filledSelection(active, among: rows, in: frame, pixels: pixels)
                ?? markedSelection(active, among: rows, pixels: pixels)
            if let selection, selection.rows.count > (best?.rows.count ?? 0) {
                best = selection
            }
        }
        guard let best else { return nil }
        let group: Role = best.menu ? .menu : .list
        let item: Role = best.menu ? .menuItem : .listItem
        let bounds = best.rows.reduce(best.extent) { $0.union($1.rect) }
        let key = "text-choices-\(Int(bounds.minX / 8))-\(Int(bounds.minY / 8))"
        var complete = best.rows.map { completeLabel(for: $0, labels: labels, segments: lines, in: bounds) }
        let active = complete[best.highlighted]
        if !labels.isEmpty, let band = best.band,
           let label = LiveScreenSelectedLabel.reread(active.text, bounds: active.rect, band: band.bounds,
                                                     background: band.inside, pixels: pixels, frame: frame) {
            complete[best.highlighted].text = label
        }
        let observations = complete.enumerated().map { index, row in
            let selected = index == best.highlighted
            return LiveScreenObservation(role: item, label: choiceLabel(row.text), bounds: row.rect,
                                         state: .init(isSelected: selected, isFocused: selected),
                                         parentKey: key, keyboardChoiceIndex: index)
        }
        return Match(observations: [LiveScreenObservation(role: group, label: "", bounds: bounds, key: key)] + observations,
                     usedText: Set(complete.flatMap(\.indices)), bounds: bounds)
    }

    private static func toggleChoices(lines: [LiveScreenDetection.TextLine], labels: [LiveScreenDetection.TextLine],
                                      pixels: LiveScreenPixels, frame: CGRect) -> Match? {
        let choices = LiveScreenTextToggles.choices(lines: lines, labels: labels, pixels: pixels, frame: frame)
        guard !choices.isEmpty else { return nil }
        let bounds = choices.reduce(CGRect.null) { $0.union($1.bounds) }
        let key = "text-toggles-\(Int(bounds.minX / 8))-\(Int(bounds.minY / 8))"
        let focus = choices.indices.compactMap { index -> (Int, Band)? in
            let choice = choices[index]
            let row = Row(text: choice.label, rect: choice.bounds, indices: choice.used)
            guard let band = selectionBand(around: row, in: frame, pixels: pixels),
                  band.bounds.minX <= bounds.minX + row.rect.height * 0.45,
                  choices.indices.filter({ $0 != index }).allSatisfy({ sibling in
                      let rect = choices[sibling].bounds
                      return colour(band.bounds.minX + rect.height * 0.12, rect.midY, pixels)
                          .map { $0.distance(to: band.outside) <= 0.13 } == true
                  }) else { return nil }
            return (index, band)
        }
        let confirmed = focus.count == 1 ? focus.first : nil
        let enclosure = LiveScreenTextToggleDialog.enclosure(of: choices, bounds: bounds, pixels: pixels)
        let dialog = enclosure.flatMap { titledDialog($0, lines: lines, pixels: pixels, frame: frame) }
        let items = choices.enumerated().map { index, choice in
            let focused = confirmed.map { $0.0 == index }
            let evidence = focused == true ? confirmed?.1.bounds.union(choice.bounds) : choice.bounds
            return LiveScreenObservation(role: .checkBox, label: choice.label, bounds: choice.bounds,
                                         hitRect: enclosure == nil ? nil : choice.brackets,
                                         state: .init(isChecked: choice.checked, isFocused: focused), parentKey: key,
                                         evidenceRect: evidence, keyboardChoiceUsesSpace: true,
                                         keyboardChoiceIndex: confirmed == nil ? nil : index)
        }
        let group = LiveScreenObservation(role: .groupBox, label: "", bounds: bounds,
                                          key: key, parentKey: dialog?.key)
        let buttons = dialog.flatMap { _ in enclosure.map { dialogButtons($0, lines: lines, pixels: pixels) } } ?? []
        let chrome = buttons.map(\.bounds) + [dialog?.evidenceRect].compactMap { $0 }
        let usedChrome = lines.indices.filter { index in
            let rect = lines[index].rect
            return chrome.contains { $0.contains(CGPoint(x: rect.midX, y: rect.midY)) }
        }
        let groups = dialog.map { [$0, group] } ?? [group]
        return Match(observations: groups + items + buttons,
                     usedText: Set(choices.flatMap(\.used)).union(usedChrome), bounds: bounds)
    }

    private static func dialogButtons(_ enclosure: LiveScreenTextToggleDialog.Enclosure, lines: [LiveScreenDetection.TextLine],
                                      pixels: LiveScreenPixels) -> [LiveScreenObservation] {
        enclosure.buttons.compactMap { button in
            let visible = lines.filter { button.contains($0.rect) && $0.text.contains(where: \.isLetter) }
                .sorted { $0.rect.minX < $1.rect.minX }.map(\.text).joined(separator: " ")
            let height = enclosure.rowHeight
            // Short controls need more trim to keep their side borders out of the OCR strip.
            // A wider button can have genuine caption ink near the inner edge.
            let inset = height * (button.width < height * 7 ? 0.42 : 0.12)
            let strip = button.insetBy(dx: inset, dy: -height * 0.05)
            let refined = LiveScreenClassicText.read(in: strip, pixels: pixels)
            let label = if refined.count == 1, let line = refined.first,
                           visible.isEmpty || line.text.filter(\.isLetter).count > visible.filter(\.isLetter).count {
                line.text
            } else { visible }
            guard !label.isEmpty else { return nil }
            return .init(role: .button, label: label, bounds: button, hitRect: button,
                         parentKey: LiveScreenPaneLayout.activeDialogKey, evidenceRect: button)
        }
    }

    private static func titledDialog(_ enclosure: LiveScreenTextToggleDialog.Enclosure, lines: [LiveScreenDetection.TextLine],
                                     pixels: LiveScreenPixels, frame: CGRect) -> LiveScreenObservation? {
        guard let band = LiveScreenTextToggleDialog.titleBand(of: enclosure, pixels: pixels, frame: frame) else { return nil }
        let height = enclosure.rowHeight
        let inner = band.insetBy(dx: height * 0.5, dy: -1)
        func inside(_ line: LiveScreenDetection.TextLine) -> Bool {
            inner.contains(line.rect) && line.text.contains(where: \.isLetter)
        }
        var captions = lines.filter(inside).sorted { $0.rect.minX < $1.rect.minX }
        let missingMiddle = zip(captions, captions.dropFirst()).contains { $1.rect.minX - $0.rect.maxX > height * 1.6 }
        if captions.isEmpty || missingMiddle {
            // A single bitmap title can be split into distant fragments by whole-window OCR.
            let strip = band.insetBy(dx: band.width * 0.06, dy: -height * 0.05).intersection(frame)
            let refined = LiveScreenClassicText.read(in: strip, pixels: pixels).filter(inside)
            if refined.count == 1, let line = refined.first,
               line.text.filter(\.isLetter).count > captions.map(\.text).joined().filter(\.isLetter).count,
               captions.allSatisfy({ line.rect.minX - height <= $0.rect.midX && $0.rect.midX <= line.rect.maxX + height }) {
                captions = [line]
            }
        }
        guard !captions.isEmpty else { return nil }
        let caption = captions.reduce(CGRect.null) { $0.union($1.rect) }
        guard abs(caption.midX - band.midX) <= band.width * 0.16 else { return nil }
        let title = captions.map { line -> String in
            let words = line.text.split(whereSeparator: \.isWhitespace)
            guard words.count > 1, words.count == line.initialWords.count else { return line.text }
            // Ignore OCR's inserted spaces within a bitmap word when the empty cell it would occupy is absent.
            var text = String(words[0])
            for index in words.indices.dropFirst() {
                let gap = line.initialWords[index].minX - line.initialWords[index - 1].maxX
                if gap >= enclosure.rowHeight * 0.54 { text += " " }
                text += words[index]
            }
            return text
        }.joined(separator: " ")
        return .init(role: .dialog, label: title,
                     bounds: band.union(enclosure.bounds), key: LiveScreenPaneLayout.activeDialogKey,
                     evidenceRect: band, allowsVisualVerification: false)
    }

    /// A small, low-density capture can make Vision skip otherwise legible bitmap rows.
    /// Reread only when the first pass found part of a plausible highlighted layout.
    static func recover(lines: [LiveScreenDetection.TextLine], labels: [LiveScreenDetection.TextLine],
                        image: CGImage, pixels: LiveScreenPixels, frame: CGRect) -> Match? {
        guard !Task.isCancelled, frame.width > 0, frame.height > 0, labels.count >= 2,
              image.width <= 1_100, image.height <= 1_100, image.width * image.height <= 720_000,
              CGFloat(image.width) <= frame.width * 1.25, CGFloat(image.height) <= frame.height * 1.25,
              missingRows(near: joinedRows(labels), in: frame, pixels: pixels),
              let enlarged = enlargedBitmap(image),
              let enlargedPixels = LiveScreenPixels(image: enlarged, frame: frame) else { return nil }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.automaticallyDetectsLanguage = true
        try? VNImageRequestHandler(cgImage: enlarged).perform([request])
        guard !Task.isCancelled else { return nil }

        var original: [LiveScreenDetection.TextLine] = []
        let refined = (request.results ?? []).flatMap { result -> [LiveScreenDetection.TextLine] in
            guard let candidate = result.topCandidates(1).first, candidate.confidence >= 0.35 else { return [] }
            let bounds = LiveScreenDetection.screenRect(result.boundingBox, frame)
            original.append(.init(LiveScreenDetection.readable(candidate.string), bounds))
            return LiveScreenDetection.textLines(candidate, bounds: bounds, frame: frame)
        }
        guard let match = recognize(lines: refined, pixels: enlargedPixels, frame: frame, labels: original) else { return nil }
        let rows = match.observations.filter { $0.keyboardChoiceIndex != nil || $0.keyboardChoiceUsesSpace }
        let chrome = match.observations.filter {
            $0.key == LiveScreenPaneLayout.activeDialogKey || $0.role == .button
        }.compactMap(\.evidenceRect)
        let used = lines.indices.filter { index in
            let rect = lines[index].rect
            return chrome.contains { $0.contains(CGPoint(x: rect.midX, y: rect.midY)) } || rows.contains { row in
                let overlap = row.bounds.intersection(rect)
                return !overlap.isNull && overlap.width * overlap.height >= rect.width * rect.height * 0.55
            }
        }
        return Match(observations: match.observations, usedText: Set(used), bounds: match.bounds)
    }

    private static func enlargedBitmap(_ source: CGImage) -> CGImage? {
        let width = source.width * 2, height = source.height * 2
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: source.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .none
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func missingRows(near rows: [Row], in frame: CGRect, pixels: LiveScreenPixels) -> Bool {
        rows.contains { active in
            let height = active.rect.height
            guard (6...25).contains(height), active.rect.width >= height else { return false }
            // At 1× Vision can recognise the marker as a hash attached to a word.
            // Treat it only as a hint to reread. Selection still needs normal glyph and ink evidence.
            let markerHint = active.startsWithMarker || (active.text.first == "#" && active.text.dropFirst().first?.isLetter == true)
            let column = active.rect.minX + (markerHint ? active.cell : 0)
            let near = rows.filter {
                $0.indices != active.indices && abs($0.textStart - column) <= height * 0.60
                    && (height * 0.80...height * 6.0).contains(abs($0.rect.midY - active.rect.midY))
                    && (height * 0.60...height * 1.55).contains($0.rect.height)
            }
            guard !near.isEmpty else { return false }
            if markerHint,
               let background = colour(active.rect.maxX + height * 0.32, active.rect.midY, pixels),
               background.r + background.g + background.b < 1.45 {
                return near.contains { row in
                    colour(row.rect.maxX + height * 0.32, row.rect.midY, pixels)
                        .map { $0.distance(to: background) <= 0.10 } == true
                }
            }
            guard let band = selectionBand(around: active, in: frame, pixels: pixels),
                  band.outside.r + band.outside.g + band.outside.b < 1.45 else { return false }
            return near.contains { row in
                row.rect.midX >= band.bounds.minX && row.rect.midX <= band.bounds.maxX
                    && colour(row.rect.maxX + height * 0.32, row.rect.midY, pixels)
                        .map { $0.distance(to: band.outside) <= 0.10 } == true
            }
        }
    }

    private static func choiceLabel(_ text: String) -> String {
        startsWithMarker(text) ? String(text.dropFirst()).trimmingCharacters(in: .whitespaces) : text
    }

    private static func startsWithMarker(_ text: String) -> Bool {
        // At small captures Vision can transcribe the same leading marker as a
        // bullet or dot. The contrasting ink across the row must still agree.
        text.first.map { "*•·●".contains($0) } == true
    }

    private static func completeLabel(for row: Row, labels: [LiveScreenDetection.TextLine],
                                      segments: [LiveScreenDetection.TextLine], in bounds: CGRect) -> Row {
        func letters(_ text: String) -> String {
            choiceLabel(text).filter { !$0.isWhitespace }.lowercased()
        }
        let prefix = letters(row.text)
        let height = row.rect.height
        // Vision sometimes returns an entire terminal row with large spaces between words.
        // The main scan splits on those gaps. Use the complete candidate only for a row
        // already verified from pixels, with the same start, prefix and vertical position.
        let choices = labels.filter {
            $0.text.count <= 85 && abs($0.rect.midY - row.rect.midY) <= height * 0.45
                && abs($0.rect.minX - row.rect.minX) <= height * 0.55
                && $0.rect.maxX <= bounds.maxX + height && $0.rect.maxX >= row.rect.maxX
                && letters($0.text).hasPrefix(prefix)
        }
        guard let label = choices.max(by: { $0.rect.maxX < $1.rect.maxX }),
              letters(label.text).count > prefix.count else { return row }
        let tail = segments.indices.filter {
            let rect = segments[$0].rect
            return rect.minX >= row.rect.minX - 1 && rect.maxX <= label.rect.maxX + 1
                && abs(rect.midY - label.rect.midY) <= height * 0.45
        }
        return Row(text: label.text, rect: row.rect.union(label.rect), indices: row.indices.union(tail))
    }

    private static func joinedRows(_ lines: [LiveScreenDetection.TextLine]) -> [Row] {
        let indices = lines.indices.sorted {
            if lines[$0].rect.midY != lines[$1].rect.midY { return lines[$0].rect.midY < lines[$1].rect.midY }
            return lines[$0].rect.minX < lines[$1].rect.minX
        }
        var rows: [Row] = []
        for index in indices {
            let line = lines[index]
            guard !line.text.isEmpty, line.text.count <= 85, (4...65).contains(line.rect.height) else { continue }
            if let candidate = rows.indices.last(where: { i in
                let old = rows[i]
                let gap = max(line.rect.minX - old.rect.maxX, old.rect.minX - line.rect.maxX)
                let height = min(old.rect.height, line.rect.height)
                return abs(old.rect.midY - line.rect.midY) <= height * 0.38 && gap >= -height * 0.24 && gap <= height * 1.65
            }) {
                if line.rect.minX < rows[candidate].rect.minX {
                    rows[candidate].text = line.text + " " + rows[candidate].text
                } else {
                    rows[candidate].text += " " + line.text
                }
                rows[candidate].rect = rows[candidate].rect.union(line.rect)
                rows[candidate].indices.insert(index)
            } else {
                rows.append(Row(text: line.text, rect: line.rect, indices: [index]))
            }
        }
        return rows.filter { $0.text.count <= 85 }
    }

    private static func filledSelection(_ active: Row, among rows: [Row], in frame: CGRect,
                                        pixels: LiveScreenPixels) -> Selection? {
        let height = active.rect.height
        guard let band = selectionBand(around: active, in: frame, pixels: pixels) else { return nil }
        let extent = band.bounds
        let selection = band.inside
        let above = band.outside
        let terminalPanel = above.r + above.g + above.b <= 1.45
        let chromaticHighlight = selection.chroma >= 0.50 && above.chroma <= 0.15
            && max(above.r, above.g, above.b) <= 0.78
        guard terminalPanel || chromaticHighlight else { return nil }
        var group = alignedGroup(active, among: rows, maxGap: terminalPanel ? 5.25 : 2.40) { row in
            guard row.rect.minX >= extent.minX - height * 0.45, row.rect.maxX <= extent.maxX + height,
                  let background = colour(row.rect.maxX + height * 0.32, row.rect.midY, pixels) else { return false }
            return background.distance(to: above) <= 0.10
        }
        if terminalPanel, group.count >= 5, let last = group.last, last.indices != active.indices {
            let previous = group[group.count - 2]
            let typicalHeight = group.map(\.rect.height).sorted()[group.count / 2]
            // A lone line after a broad blank gap can be a footer, even when the terminal
            // draws it at the same column and in the same palette as its choices.
            if last.rect.midY - previous.rect.midY > typicalHeight * 3 {
                group.removeLast()
            }
        }
        guard let selected = group.firstIndex(where: { $0.indices == active.indices }) else { return nil }
        let prefix = group.count == 2 && group.allSatisfy { hasPrefixInk($0, background: $0.indices == active.indices ? selection : above, pixels: pixels) }
        guard group.count >= 3 || (terminalPanel && prefix && extent.width >= active.rect.width * 1.50) else { return nil }
        guard compatibleGlyphWidths(group) else { return nil }
        return Selection(rows: group, highlighted: selected, menu: terminalPanel, extent: extent, band: band)
    }

    private static func selectionBand(around row: Row, in frame: CGRect, pixels: LiveScreenPixels) -> Band? {
        // The previous row can be longer than the highlighted row. Probe a few places to
        // its right so an earlier line's lettering cannot hide the change in background.
        [0.24, 0.8, 1.5, 2.7, 4.4].lazy.compactMap { units in
            paintedBand(x: row.rect.maxX + max(2, row.rect.height * units), row: row, frame: frame, pixels: pixels)
        }.first
    }

    private static func paintedBand(x: CGFloat, row: Row, frame: CGRect, pixels: LiveScreenPixels) -> Band? {
        let height = row.rect.height
        let y = row.rect.midY
        guard let selection = colour(x, y, pixels),
              let above = colour(x, y - height, pixels),
              let below = colour(x, y + height, pixels),
              above.distance(to: below) <= 0.10, selection.distance(to: above) >= 0.26,
              let extent = filledBand(x: x, y: y, height: height, colour: selection, frame: frame, pixels: pixels),
              extent.minX <= row.rect.minX + height * 0.38,
              extent.width >= row.rect.width + height * 0.65 else { return nil }
        return Band(bounds: extent, inside: selection, outside: above)
    }

    private static func filledBand(x: CGFloat, y: CGFloat, height: CGFloat, colour selected: LiveScreenPixels.Colour,
                                   frame: CGRect, pixels: LiveScreenPixels) -> CGRect? {
        func matches(_ x: CGFloat, _ y: CGFloat) -> Bool {
            colour(x, y, pixels).map { $0.distance(to: selected) <= 0.10 } == true
        }
        let step = max(0.5, height / 40)
        var top = y, bottom = y
        while y - top < height && matches(x, top - step) { top -= step }
        while bottom - y < height && matches(x, bottom + step) { bottom += step }
        guard (height * 0.75...height * 1.90).contains(bottom - top) else { return nil }
        // The top part of the band is commonly clear of ink. Taking the larger of both strips
        // keeps a word stroke from looking like the end of the highlight.
        let strips = [top + (bottom - top) * 0.13, bottom - (bottom - top) * 0.13]
        let spacing = max(1, height * 0.17)
        var left = x, right = x
        for strip in strips where matches(x, strip) {
            var lo = x, hi = x
            while lo - spacing >= frame.minX && matches(lo - spacing, strip) { lo -= spacing }
            while hi + spacing < frame.maxX && matches(hi + spacing, strip) { hi += spacing }
            left = min(left, lo)
            right = max(right, hi)
        }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    private static func markedSelection(_ active: Row, among rows: [Row], pixels: LiveScreenPixels) -> Selection? {
        let height = active.rect.height
        let x = active.rect.maxX + max(2, height * 0.24)
        guard let background = colour(x, active.rect.midY, pixels),
              background.r + background.g + background.b < 1.45,
              let ink = foreground(in: active.rect, contrasting: background, strongest: active.startsWithMarker,
                                   pixels: pixels) else { return nil }
        let group = alignedGroup(active, among: rows, maxGap: 2.1) { row in
            colour(row.rect.maxX + height * 0.32, row.rect.midY, pixels)
                .map { $0.distance(to: background) <= 0.10 } == true
        }
        guard group.count >= 4, compatibleGlyphWidths(group),
              let selected = group.firstIndex(where: { $0.indices == active.indices }) else { return nil }
        let inks = group.filter { $0.indices != active.indices }.compactMap {
            foreground(in: $0.rect, contrasting: background, strongest: active.startsWithMarker, pixels: pixels)
        }
        guard let siblingInk = inks.first, inks.count == group.count - 1,
              inks.allSatisfy({ $0.distance(to: siblingInk) <= 0.16 && ink.distance(to: $0) >= 0.24 }),
              active.startsWithMarker || (ink.r + ink.g + ink.b >= siblingInk.r + siblingInk.g + siblingInk.b + 0.32
                    && hasPrefixInk(active, background: background, matching: ink, pixels: pixels)) else { return nil }
        return Selection(rows: group, highlighted: selected, menu: true, extent: active.rect)
    }

    private static func alignedGroup(_ active: Row, among rows: [Row], maxGap: CGFloat,
                                     compatible: (Row) -> Bool) -> [Row] {
        let height = active.rect.height
        let others = rows.filter { row in
            row.indices != active.indices
                && abs(row.textStart - active.textStart) <= height * 0.48
                && (height * 0.61...height * 1.52).contains(row.rect.height)
                && compatible(row)
        }
        let step = height * 0.88
        func section(_ candidates: [Row], direction: CGFloat) -> [Row] {
            var y = active.rect.midY
            var selected: [Row] = []
            for row in candidates where (row.rect.midY - y) * direction >= step {
                guard (row.rect.midY - y) * direction <= height * maxGap else { break }
                selected.append(row)
                y = row.rect.midY
            }
            return selected
        }
        let sorted = others.sorted { $0.rect.midY < $1.rect.midY }
        return section(Array(sorted.reversed()), direction: -1).reversed() + [active] + section(sorted, direction: 1)
    }

    private static func compatibleGlyphWidths(_ rows: [Row]) -> Bool {
        let widths = rows.map(\.cell).sorted()
        guard let min = widths.first, let max = widths.last, min > 1 else { return false }
        return max / min <= 1.48
    }

    private static func hasPrefixInk(_ row: Row, background: LiveScreenPixels.Colour,
                                     matching ink: LiveScreenPixels.Colour? = nil, pixels: LiveScreenPixels) -> Bool {
        let height = row.rect.height
        let xs = stride(from: row.rect.minX - height * 3.8, to: row.rect.minX - height * 0.60, by: max(0.5, height / 14))
        for x in xs {
            for offset in [-0.25, 0, 0.25] {
                if let sample = colour(x, row.rect.midY + height * offset, pixels), sample.distance(to: background) >= 0.28,
                   ink.map({ sample.distance(to: $0) <= 0.16 }) != false { return true }
            }
        }
        return false
    }

    private static func foreground(in rect: CGRect, contrasting background: LiveScreenPixels.Colour,
                                   strongest: Bool, pixels: LiveScreenPixels) -> LiveScreenPixels.Colour? {
        var samples: [Int: (colour: LiveScreenPixels.Colour, count: Int)] = [:]
        let spacing = max(0.75, rect.height / 8)
        for y in stride(from: rect.minY, to: rect.maxY, by: spacing) {
            for x in stride(from: rect.minX, to: rect.maxX, by: spacing) {
                guard let ink = colour(x, y, pixels), ink.distance(to: background) >= 0.25 else { continue }
                let key = Int(ink.r * 7) * 64 + Int(ink.g * 7) * 8 + Int(ink.b * 7)
                samples[key] = (ink, (samples[key]?.count ?? 0) + 1)
            }
        }
        let total = samples.values.reduce(0, { $0 + $1.count })
        var ink = Array(samples.values)
        if strongest, total >= 18 {
            // A capture can make the anti-aliased fringe more common than the actual
            // ink. With a visible marker, compare the strongest third of each row.
            let ranked = ink.sorted { $0.colour.distance(to: background) > $1.colour.distance(to: background) }
            ink = []
            var count = 0
            for sample in ranked {
                ink.append(sample)
                count += sample.count
                if count * 3 >= total { break }
            }
        }
        guard let best = ink.max(by: { $0.count < $1.count }), best.count >= 4 else { return nil }
        // Resampling text splits similar ink across nearby bins. Require a majority of
        // contrasting samples to support the modal shade even when no single bin does.
        let supported = ink.reduce(0) { count, sample in
            count + (sample.colour.distance(to: best.colour) <= 0.20 ? sample.count : 0)
        }
        return supported * 2 >= ink.reduce(0, { $0 + $1.count }) ? best.colour : nil
    }

    private static func colour(_ x: CGFloat, _ y: CGFloat, _ pixels: LiveScreenPixels) -> LiveScreenPixels.Colour? {
        pixels.colour(at: CGPoint(x: x, y: y))
    }
}
