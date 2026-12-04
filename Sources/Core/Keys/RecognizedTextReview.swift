// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Offsets stay in the visible text for one recognised item. All ranges use Swift's character boundaries.
package struct RecognizedTextCursor {
    package let id: UInt64
    package let text: String
    private var position: String.Index

    package init(id: UInt64, text: String) {
        self.id = id
        self.text = text
        position = text.startIndex
    }

    private func ranges(_ unit: TextUnit) -> [Range<String.Index>] {
        let options: String.EnumerationOptions
        switch unit {
        case .character: options = .byComposedCharacterSequences
        case .word: options = .byWords
        case .line: options = .byLines
        case .sentence: options = .bySentences
        case .paragraph: options = .byParagraphs
        case .readingChunk, .story: return [text.startIndex..<text.endIndex]
        }
        var ranges: [Range<String.Index>] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [options, .substringNotRequired]) { _, range, _, _ in
            if unit == .line || !range.isEmpty { ranges.append(range) }
        }
        return ranges
    }

    private func current(in ranges: [Range<String.Index>]) -> Int? {
        ranges.lastIndex { $0.lowerBound <= position } ?? ranges.indices.first
    }

    package func unit(_ unit: TextUnit) -> String {
        let ranges = ranges(unit)
        guard let index = current(in: ranges) else { return unit == .word ? String(text[position...].prefix(1)) : "" }
        return String(text[ranges[index]])
    }

    package mutating func move(_ unit: TextUnit, by count: Int) -> Bool {
        let ranges = ranges(unit)
        guard let index = current(in: ranges) else { return false }
        let next = min(ranges.count - 1, max(0, index + count))
        guard next != index else { return false }
        position = ranges[next].lowerBound
        return true
    }

    package mutating func edge(ofLine: Bool, last: Bool) {
        let lines = ranges(.line)
        guard let index = current(in: lines) else { return }
        let line = lines[index]
        if ofLine {
            position = last && !line.isEmpty ? text.index(before: line.upperBound) : line.lowerBound
        } else {
            position = last ? lines[lines.count - 1].lowerBound : lines[0].lowerBound
        }
    }

    package func linePart(toCursor: Bool) -> String {
        let lines = ranges(.line)
        guard let index = current(in: lines) else { return "" }
        let line = lines[index]
        let limit = min(line.upperBound, max(line.lowerBound, position))
        return String(text[toCursor ? line.lowerBound..<limit : limit..<line.upperBound])
    }

    package func updated(text newText: String) -> Self {
        guard newText != text else { return self }
        var updated = Self(id: id, text: newText)
        let offset = text.distance(from: text.startIndex, to: position)
        let prefix = zip(text, newText).prefix { $0 == $1 }.count
        if offset <= prefix {
            updated.position = newText.index(newText.startIndex, offsetBy: offset)
        } else {
            let trailing = text.distance(from: position, to: text.endIndex)
            let suffix = zip(text.reversed(), newText.reversed()).prefix { $0 == $1 }.count
            if trailing <= suffix { updated.position = newText.index(newText.endIndex, offsetBy: -trailing) }
        }
        return updated
    }

    fileprivate var remaining: String { String(text[position...]) }
}

/// Text review shares the live object cursor's current item and never changes the application's caret.
enum RecognizedTextReview {
    private static var cursor: RecognizedTextCursor?
    private static let live = LiveScreenNavigation.shared

    static func reset() { cursor = nil }

    @discardableResult
    private static func refresh() -> Bool {
        guard let item = live.reviewTextItem() else { reset(); return false }
        if let text = item.text, !text.isEmpty {
            if let previous = cursor, previous.id == item.id { cursor = previous.updated(text: text) }
            else { cursor = .init(id: item.id, text: text) }
        } else { reset() }
        return true
    }

    private static func speak(_ text: String, as unit: TextUnit, repeated: Bool = false) {
        guard !text.isEmpty else { Speech.speakMessage(Phrases.blank); return }
        Speech.asSource("live screen recognition") {
            Speech.asPrivate {
                if repeated { Speech.speakSpelling(text) }
                else if unit == .character, let character = text.first { Speech.speakText(Symbols.name(of: character)) }
                else { Speech.speakText(text) }
            }
        }
    }

    static func report(_ unit: TextUnit) -> Bool {
        guard refresh() else { return false }
        if let cursor { speak(cursor.unit(unit), as: unit, repeated: ScriptHandler.lastScriptRepeatCount > 0) }
        else { _ = live.reportCurrent() }
        return true
    }

    static func move(_ unit: TextUnit, by count: Int) -> Bool {
        guard refresh() else { return false }
        if cursor?.move(unit, by: count) == true, let cursor { speak(cursor.unit(unit), as: unit) }
        else if unit == .line { _ = live.vertical(down: count > 0) }
        else { Tones.edge() }
        return true
    }

    static func edge(ofLine: Bool = false, last: Bool) -> Bool {
        guard refresh() else { return false }
        if cursor == nil, !ofLine { _ = live.edge(last: last, wholeWindow: true); return true }
        guard cursor != nil else { _ = live.reportCurrent(); return true }
        cursor?.edge(ofLine: ofLine, last: last)
        let unit: TextUnit = ofLine ? .character : .line
        if let cursor { speak(cursor.unit(unit), as: unit) }
        return true
    }

    static func reportLinePart(toCursor: Bool) -> Bool {
        guard refresh() else { return false }
        if let cursor { speak(cursor.linePart(toCursor: toCursor), as: .line, repeated: ScriptHandler.lastScriptRepeatCount > 0) }
        else { _ = live.reportCurrent() }
        return true
    }

    static func readRemaining() -> Bool {
        guard refresh() else { return false }
        if let cursor { speak(cursor.remaining, as: .story) }
        else { _ = live.reportCurrent() }
        return true
    }
}
