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
