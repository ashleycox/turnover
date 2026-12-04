# Ranking proposed toolbar buttons

This experiment leaves the detector's boxes and roles fixed and compares the order in which they would receive a closer look. Apple's Screen Recognition uses a separate contextual prediction for icon interactivity. The Never-ending UI Learner records interactions and mines difficult cases. This experiment uses previously recorded local transitions and reviewed desktop images. No applications receive input during the experiment. [Apple Screen Recognition](https://machinelearning.apple.com/research/creating-accessibility-metadata) · [Never-ending Learning of User Interfaces](https://machinelearning.apple.com/research/never-ending-learning)

The ranker uses 30 features from a 48 × 48 grey and colour crop centred on the proposed box. It measures the glyph, surrounding chrome, edge patterns and box aspect ratio. Logistic regression fits those features independently of the detector's confidence. The trial compares five fixed blend weights, including detector confidence alone and context alone. A higher score can move an existing proposal up the inspection queue. The score cannot establish that a control is enabled, provide a hit region, or authorise input.

## Training, selection and replay

The first fit uses 103 button examples and 94 reviewed exclusions or known non-button controls. The button and negative crops span macOS Audacity and OpenSCAD, Wine grepWin and Qt 6. OpenSCAD's rendered mesh and Audacity's decorated tick are explicit read-only regions. Salient patches from those regions and the empty grepWin results area provide real desktop negatives. Qt contributes enabled buttons that changed a value after fixture input, disabled widgets and decorative copies. The second fit adds eight positive and 22 negative proposals emitted by the bundled detector in the non-held-out desktop images. Only proposals matching a reviewed target or exclusion supply training labels.

GTK4 chooses the blend. None of the WinMerge, Blender or OrcaSlicer sources participate in fitting or selection. The three full-window captures use the previously recorded assumed 2× geometry. Crops of those originals stay in the held-out group. A proposal matches a reviewed button when its centre is in the target and the intersection over union is at least 0.35. Proposals directly overlapping a confirmed different role or centred in a reviewed exclusion are negatives. Other proposals remain unreviewed. Reviewed average precision omits unreviewed proposals. The top-k results count them separately and count each annotated target once, even if several boxes propose it.

Run from the repository root, with the existing control-transition and full-window benchmark artifacts. The frozen detector and probe are development inputs. The tool saves the fitted parameters, source hashes and per-family results in a fresh lab directory.

```sh
lab="$HOME/Library/Developer/TurnOver/recognition-lab"
study=$(mktemp -d "$lab/contextual-ranking.XXXXXXXX")
transition="$lab/transition-controls.hCjdVe"
full="$lab/full-window-benchmark"
"$lab/custom-controls/venv/bin/python" Tools/screen-recognition/rank-icon-proposals.py \
  "$lab" "$transition/capture-qt6/sequences.json" \
  "$transition/current-probe/turnover-coretest" "$transition/VisualControls.mlmodelc" \
  "$full/final-fixtures" "$full/baseline-e598552/final-stages/model.jsonl" "$study/results"
```

## Results on 4 December 2026

GTK4 had 54 correct button proposals, 27 reviewed negatives and 126 unreviewed proposals. Detector confidence alone won for both fits. Context with mined proposals at weight 0.25 reached 69.6% reviewed average precision against 80.1% for detector confidence. Context alone reached 57.6%. The four-per-frame budget fell from 37 correct GTK4 targets to 30 at 0.25, and 20 with context alone. All three rankings at that budget included 12 reviewed negatives.

| Replay and budget | Detector confidence | Context alone, with mining |
| --- | ---: | ---: |
| Full desktop windows, first 2 per frame | 0 / 49 | 2 / 49 |
| Full desktop windows, first 4 per frame | 2 / 49 | 3 / 49 |
| Full desktop windows, first 8 per frame | 3 / 49 | 6 / 49 |
| Desktop crops, first 8 per frame | 21 / 49 | 22 / 49 |

The full windows had 15 correct button proposals, one reviewed negative and 83 unreviewed proposals before ranking. The crop set had 37 correct proposals, three reviewed negatives and one unreviewed proposal. The first eight proposals per crop contained three reviewed negatives with detector confidence and two with context alone. No reviewed negatives reached that budget in the full-window run. There were 21 unreviewed proposals with confidence and 18 with context. The context-only desktop figures are diagnostic. Selection had already kept detector confidence, and the scores do not verify any new action. The fit without mining reached seven of 49 targets in the full-window eight-proposal diagnostic and reached 22 of 49 in the crop diagnostic. Mining increased the supply of realistic negatives without changing the selected ranking.

Keep confidence as the ranking in production. A held-out result for a wider model needs denser toolbar annotations with the background, disabled glyphs and decorative lookalikes reviewed. Lab receipts for focus, hover and reversible activation would give those visual labels a firmer basis.

## System Vision feature prints

On 4 December 2026, a follow-up compared the 197-reference catalogue above with `VNGenerateImageFeaturePrintRequest` revision 2 on an M1 Max. It used 103 reviewed positive examples and 94 reviewed negatives as image references, including Qt controls confirmed by fixture input. It compared the mean distance to the nearest three positive references with the nearest three negatives. The references and query images supplied distances directly. The held-out proposal labels supplied evaluation only. Apple's public Vision API generates the features locally. Its MobileCLIP research checkpoints have separate terms that exclude product development. [Apple Vision feature prints](https://developer.apple.com/documentation/vision/vngenerateimagefeatureprintrequest) · [Apple's image similarity example](https://developer.apple.com/videos/play/wwdc2026/297/) · [MobileCLIP model licence](https://github.com/apple-aiml-research/ml-mobileclip/blob/main/LICENSE_MODELS)

The replay used tight colour crops, larger context crops, and tight glyph crops normalised to dark ink against a light background using the median border colour. The GTK4 selection group contained 207 proposals, of which 81 were reviewed. The full-window and crop holdouts included Blender, OrcaSlicer, Wine WinMerge, Krita, WinMerge Options, OpenMPT and Godot with 525 proposals, of which 138 were reviewed. At a fixed four-per-frame budget after the detector's 0.42 cutoff and within its top eight proposals, a 25% blend of normalised-glyph distance recovered 33 instead of 30 selected GTK4 targets for the same 12 known negatives. The equivalent full-window holdout changed from seven to eight matches with zero known negatives at that budget. At two of six, it lost one correct full-window target. The best reviewed AP on GTK4 used the larger context crop and improved 80.1% to 84.2%, but it recovered fewer correct targets at the four-per-frame budget.

The integrated replay considered seven full windows with proposals above the cutoff. It used up to four native-scale rereads in both arms, skipping a proposal already covered by a chosen crop, and merged only the separately corroborated read-only button hints into the original full-window report. Plain confidence and the feature shortlist made different crop schedules on five windows. Both recovered OrcaSlicer's Add Model as an extra hint, produced three extra unmatched hints in OpenMPT, and retained the same two hints in reviewed exclusions. The published results were identical.

| Seven full windows | Matched hints | Unmatched hints | Hints in reviewed exclusions |
| --- | ---: | ---: | ---: |
| Existing fusion | 33 | 38 | 2 |
| Confidence-guided additional crops | 34 | 41 | 2 |
| Feature-print-guided additional crops | 34 | 41 | 2 |

Across 2,787 prepared crops, Vision returned 768 floats per feature print. Its first prediction took 144.7 ms and warm predictions took 5.35 ms median and 10.64 ms p95. The API advertised Neural Engine, GPU and CPU support for the request. The timed runs used Vision's default compute placement. Eight sequential feature requests add about 43 ms at that median. Four targeted crop rereads took about 89 to 683 ms across the seven windows and dominate the cost. For naming, `VNClassifyImageRequest` supplied zero useful names for six independently verified controls on either their tight or contextual crops. It called the Blender cursor a dartboard and the Projection grid a portal or window. Warm predictions took about 9.7 ms median.

The local replay is in `recognition-lab/vision-toolbar-prints.bY0IGQ79`. It contains the Swift `FeaturePrint.swift` and `Classify.swift` probes, the `stage-toolbar-prints.py` and `score-toolbar-prints.py` catalogue and ranking tools, and the exact crop mappings, frame reports and `stage-shortlist-replays.py` and `score-shortlist-replays.py` tools for the integrated comparison. The deterministic toolbar row and hover evidence remain the stronger basis for recovering a missed control and obtaining the app's own label.
