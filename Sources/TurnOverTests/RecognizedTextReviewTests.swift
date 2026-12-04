// SPDX-License-Identifier: GPL-3.0-or-later
import TurnOverCore

func recognizedTextReviewTests() {
    test("recognised text review: words and lines follow grapheme boundaries") {
        var cursor = RecognizedTextCursor(id: 1, text: "Brush ✏️\n\nLayer height")
        expect(cursor.unit(.word), "Brush")
        check(cursor.move(.line, by: 1), "move to the blank line")
        expect(cursor.unit(.line), "")
        cursor.edge(ofLine: true, last: true)
        expect(cursor.unit(.line), "", "line end stays inside a blank line")
        check(cursor.move(.line, by: -1), "return to the first line")
        cursor.edge(ofLine: true, last: true)
        expect(cursor.unit(.character), "✏️", "the variation selector belongs to the same character")
        expect(cursor.linePart(toCursor: true), "Brush ")
        expect(cursor.linePart(toCursor: false), "✏️")
        cursor.edge(ofLine: false, last: true)
        expect(cursor.unit(.word), "Layer")
        check(cursor.move(.word, by: 1), "move to the next word")
        expect(cursor.unit(.word), "height")
        check(!cursor.move(.word, by: 1), "cannot pass the last word")
    }

    test("recognised text review: refreshed text keeps the place in unchanged text") {
        var cursor = RecognizedTextCursor(id: 7, text: "Name Spectrum")
        check(cursor.move(.word, by: 1), "read the second word")
        expect(cursor.updated(text: "Name Spectrum edited").unit(.word), "Spectrum", "append after the cursor")
        expect(cursor.updated(text: "Project Name Spectrum").unit(.word), "Spectrum", "insert before the cursor")
        expect(cursor.updated(text: "New value").unit(.word), "New", "restart after unrelated content replaces the text")
    }
}
