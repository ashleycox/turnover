// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

func liveScreenControlFusionTests() {
    test("live recognition: a detector proposal needs corroborated control geometry") {
        let chrome = CGRect(x: 130, y: 54, width: 12, height: 12)
        let proposal = LiveScreenControlDetector.Proposal(role: .checkBox, bounds: chrome.insetBy(dx: -1, dy: -1), confidence: 0.9)
        let label = CGRect(x: 147, y: 54, width: 35, height: 13)
        let checkedControl = LiveScreenObservation(role: .checkBox, label: "Preview", bounds: chrome.union(label), hitRect: chrome,
                                          state: .init(isChecked: false))
        let uncertain = LiveScreenObservation(role: .checkBox, label: "Sample", bounds: chrome)
        let radio = LiveScreenObservation(role: .radioButton, label: "Preview", bounds: chrome, hitRect: chrome)
        let unrelated = LiveScreenObservation(role: .checkBox, label: "Other", bounds: label, hitRect: label)
        check(LiveScreenControlFusion.corroborated([uncertain, radio, unrelated, checkedControl], by: [proposal]) == [checkedControl],
              "the proposal uses the independent observation's exact hit region, label and selected state")
        check(LiveScreenControlFusion.corroborated([checkedControl], by: []).isEmpty,
              "the model-guided path requires overlapping proposals")
    }

    test("live recognition: a proposal can locate a verified radio group") {
        let left = CGRect(x: 20, y: 34, width: 14, height: 14)
        let right = left.offsetBy(dx: 65, dy: 0)
        let studio = LiveScreenObservation(role: .radioButton, label: "Studio", bounds: left, hitRect: left,
                                           state: .init(isChecked: true), parentKey: "preset")
        let field = LiveScreenObservation(role: .radioButton, label: "Field", bounds: right, hitRect: right,
                                          state: .init(isChecked: false), parentKey: "preset")
        let proposal = LiveScreenControlDetector.Proposal(role: .radioButton, bounds: right, confidence: 0.48)
        var unrelated = studio
        unrelated.parentKey = "other"
        check(LiveScreenControlFusion.corroborated([studio, field, unrelated], by: [proposal]) == [studio, field],
              "the missed sibling is already visually verified in the same group")
    }
}
