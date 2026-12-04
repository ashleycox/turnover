# Native-resolution control localisation and state

This study separates finding a control, identifying its role and reading its visible state. Apple's Screen Recognition uses separate evidence for clickability. Ferret-UI 2 retains detail in adaptive local crops. The Never-ending UI Learner records outcomes instead of assuming that a glyph can be pressed. TurnOver uses those ideas in three ways. Training samples include native-resolution details at several scales, role and checked state have separate outputs, and interaction labels require a fixture receipt or an explicitly disabled or decorative control. [Screen Recognition](https://machinelearning.apple.com/research/creating-accessibility-metadata) · [Ferret-UI 2](https://machinelearning.apple.com/research/ferret-ui-2) · [Never-ending Learning of User Interfaces](https://machinelearning.apple.com/research/never-ending-learning)

## Data and models

The training corpus includes generated panels, AppKit, native Qt 6 receipts, and public-content captures from Audacity, OpenSCAD, Wine grepWin, Notepad++ and 7-Zip. Audacity's illustrated tick, the OpenSCAD mesh, grepWin's empty results and copied checkbox glyphs provide known negatives. The compact detector starts from these data. The subsequent fits add 91 UI-Vision windows from 13 other applications and their 166 reviewed button icons. Unknown pixels in these partially labelled windows are masked from the background loss. These annotations supply geometry and role. [Pinned UI-Vision data](https://huggingface.co/datasets/ServiceNow/ui-vision/tree/766c66aeffef16608d4916525902d9fb2598d7ce)

The compact model has 31,909 parameters, a 256-pixel input and a stride-two proposal map. The wider version has 180,253 parameters and uses dense convolutions in the middle feature scales, deliberately samples more desktop tiles, balances rare role and attribute examples, and learns overlap as well as box size and offset. Both merge features from 2-, 4-, 8-, and 16-pixel scales. Core ML exports the existing `heatmap` and `boxes` outputs, plus `attributes` for checked state and interaction evidence. These attributes do not carry action authority.

A separate experiment reconstructs the exact shipped convolution graph from the archived Core ML package, including fused biases. It verifies reconstruction on three training images before fine-tuning. The warm start keeps the shipped stride-four proposal map and fits a new attribute head. Teacher agreement constrains high-confidence locations with no new annotation, while reviewed labels and negatives can still change a prediction.

GTK4 and the separate Mousepad, Galculator and Xarchiver fixtures select a checkpoint along with recorded ttk state transitions. State supervision is attached only to the target's own captured frame. Neighbouring controls can have a different state after a radio selection. WinMerge, Blender, OrcaSlicer, FreeDOS and the Debian installer come from the separate benchmark manifests. The training tool checks for byte-identical RGB rasters crossing the splits before fitting. The Krita compositor capture and the WinMerge Options capture are independent evaluations outside checkpoint and confidence selection. All weights were built locally, starting from random initialisation or the previous TurnOver detector.

## Train and replay locally

Use the existing transition lab and the same Python environment as the original detector. Each model writes its checkpoint, compiled source and a training manifest outside the repository.

```sh
lab="$HOME/Library/Developer/TurnOver/recognition-lab"
transition="$lab/transition-controls.hCjdVe"
python="$lab/custom-controls/venv/bin/python"
study=$(mktemp -d "$lab/retina-controls.XXXXXXXX")
train() {
  variant=$1
  shift
  PYTORCH_ENABLE_MPS_FALLBACK=1 "$python" -u Tools/screen-recognition/train-retina-controls.py \
    "$lab" "$transition/capture-qt6/sequences.json" "$transition/capture-ttk-v2/sequences.json" \
    "$study/$variant" --holdout Tools/screen-recognition/full-window-benchmark.json \
    --holdout Tools/screen-recognition/real-window-benchmark.json --batch 12 "$@"
  xcrun coremlcompiler compile "$study/$variant/RetinaVisualControls.mlpackage" "$study/$variant" \
    --platform macOS --deployment-target 14.0
}
"$python" Tools/screen-recognition/fetch-icon-training.py "$study/ui-vision"
train compact --epochs 16
train desktop --epochs 8 --resume "$study/compact/weights.pt" --icon-training "$study/ui-vision/training.json"
train wide --epochs 14 --wide --icon-training "$study/ui-vision/training.json"
train warm --epochs 8 --bootstrap "$lab/custom-controls/VisualControlsWine.mlpackage" \
  --icon-training "$study/ui-vision/training.json"
```

Use the same `turnover-coretest` build for every model and the bundled weights archived alongside the transition study. Keep the original window density and tile settings fixed. The companion comparison counts reviewed role confusions and exclusion-region proposals separately from unreviewed proposals. Its fixed 0.50 supplement keeps every baseline proposal and tests whether extra non-overlapping boxes are useful without attributing any click to them.

```sh
probe="$lab/panel-recognition.H4REzN7z/final-hover-live/turnover-coretest"
bundled="$transition/VisualControls.mlmodelc"
bench=Tools/screen-recognition/benchmark-controls.py
"$python" "$bench" prepare Tools/screen-recognition/real-window-benchmark.json "$lab" "$study/held-measured"
"$python" "$bench" prepare Tools/screen-recognition/full-window-benchmark.json "$lab" "$study/held-broad"
for set in measured broad; do
  "$probe" --live-screen-fixtures "$study/held-$set" --control-model "$bundled" \
    --control-model-only --control-model-layout scheduled > "$study/bundled-$set.jsonl"
  for variant in compact desktop wide warm; do
    "$probe" --live-screen-fixtures "$study/held-$set" \
      --control-model "$study/$variant/RetinaVisualControls.mlmodelc" \
      --control-model-only --control-model-layout scheduled > "$study/$variant-$set.jsonl"
    "$python" -B Tools/screen-recognition/compare-retina-detectors.py "$study/held-$set" \
      "$study/bundled-$set.jsonl" "$study/$variant-$set.jsonl" "$study/$variant-$set-audit.json"
  done
done
"$python" Tools/screen-recognition/check-retina-attributes.py \
  "$study/desktop/RetinaVisualControls.mlpackage" "$transition/holdout/sequences.json" \
  "$study/desktop-attributes.json" --compiled "$study/desktop/RetinaVisualControls.mlmodelc" --baseline "$bundled"
```

The attribute replay gives the model two chances. One samples the known annotation centre. The other requires that the model localise the same role at intersection over union 0.35 and confidence 0.30 before it can supply a state. The annotation-centred result is conditional on already having the right control. Unknown actions stay unlabelled. The high-confidence report treats probabilities between 0.35 and 0.65 as abstentions.

Select the proposal confidence on the 37 whole GTK4, Mousepad, Galculator and Xarchiver selection frames. The calibration command finds the threshold with the most typed matches among thresholds that stay within the previous detector's number of raw proposals and reviewed role errors or exclusion centres. It exports the role and box heads with the confidence shift built in. The calibration replay compares both archived models at 0.35 with the same detector and independent Vision evidence. The live proposal schedules use 0.30 before fusion applies its own evidence checks.

```sh
"$python" Tools/screen-recognition/calibrate-retina-controls.py \
  "$lab" "$probe" "$bundled" "$study/warm/RetinaVisualControls.mlmodelc" \
  "$study/warm/weights.pt" "$study/calibration"
xcrun coremlcompiler compile "$study/calibration/CalibratedControls.mlpackage" "$study/calibration" \
  --platform macOS --deployment-target 14.0
candidate="$study/calibration/CalibratedControls.mlmodelc"
for set in measured broad; do
  "$probe" --live-screen-fixtures "$study/held-$set" --control-model "$candidate" \
    --control-model-only --control-model-layout scheduled > "$study/calibrated-$set.jsonl"
  "$probe" --live-screen-fixtures "$study/held-$set" --control-model "$bundled" \
    --with-detail > "$study/bundled-$set-fused.jsonl"
  "$probe" --live-screen-fixtures "$study/held-$set" --control-model "$candidate" \
    --with-detail > "$study/calibrated-$set-fused.jsonl"
  "$python" -B Tools/screen-recognition/compare-retina-detectors.py "$study/held-$set" \
    "$study/bundled-$set.jsonl" "$study/calibrated-$set.jsonl" "$study/calibrated-$set-audit.json" \
    --fused "$study/bundled-$set-fused.jsonl" "$study/calibrated-$set-fused.jsonl"
done
```

The fresh 29-control Krita and 20-control WinMerge Options annotations are in the local capture lab. The public-content rasters have SHA-256 digests `20801c3742b16f2ec926ed9d6682a5bcf0465b3e0f3037ccfefefa9cae3c29f7` and `eb9105ceb3563d50c1b4a6cc14e0aabc0024d8e2cc67c68ef484bd7e4500ab7b`. Use their measured 2× geometry and their reviewed panels for the crop replay. The same commands work after preparing the two-window manifest with `benchmark-controls.py prepare`.

## Results on 4 December 2026

The M1 Max trained each model locally on macOS 27.2.1. The compact fit used 1,427 tiles. The desktop, wider and warm-start fits used 1,669 tiles across 856 source images. All four used 193 independent selection tiles. Checked-state labels came from the original fixture values. The warm-start compiler parity check preserved every strong peak on three training images, with mean box differences from 0.011 to 0.012 grid cells. Fine-tuning ran for eight epochs at initial learning rate 0.00012.

At measured native window density, the denser heatmap retained fewer correctly typed controls than the bundled detector. The full windows include 17 controls with roles outside these seven detector classes. The count retains those targets for every model. At the 0.50 gate, adding the wider model's novel geometry recovered one additional crop target and no additional full-window target. It produced two additional wrong-role proposals in the reviewed full-window set.

| Model | Measured full roles | Measured crop roles | Full proposals in reviewed exclusions | Full proposals with a reviewed wrong role |
| --- | ---: | ---: | ---: | ---: |
| Bundled | 38 / 118 | 43 / 77 | 2 | 6 |
| Compact | 17 / 118 | 20 / 77 | 3 | 8 |
| Compact with additional desktop icons | 18 / 118 | 25 / 77 | 0 | 10 |
| Wider balanced | 22 / 118 | 23 / 77 | 2 | 9 |
| Warm start | 47 / 118 | 52 / 77 | 4 | 9 |
| Calibrated warm start | 42 / 118 | 47 / 77 | 4 | 4 |

The bundled detector found eight of the 57 reviewed targets whose smaller dimension was below 16 points. The desktop-adapted compact model found three. For the 61 larger targets, the comparison was 30 versus 15. When each model was substituted into the normal independent evidence pipeline, the wider replay retained the one pointer region inside its expected desktop control. It lost 14 full-window read-only hints, going from 20 to six. Sparse background annotations mean the remaining unmatched proposals cannot be treated as confirmed false positives.

On the real held-out transition crops, the desktop-adapted compact model identified 35 of 38 checked states when given the exact centre. Its localiser identified only 11 of those control centres under the replay criterion, and seven states were then correct. All three disabled or decorative interaction negatives received a positive interaction score at the annotated centre. The wider model identified 31 of 38 checked states with the annotated centre and six after localising the control. It also assigned positive scores to all three reviewed interaction negatives. State confidence cannot substitute for checking the current visual change and target geometry.

## Calibrated detector in the app

The calibrated warm start supplies the bundled proposal model. It won independent confidence selection at 0.43 on the warm-start scores, equivalent to subtracting 0.33719 from the logits at the calibration cutoff of 0.35. The selection comparison rose from 211 to 265 correctly typed controls as raw proposals fell from 468 to 458 and reviewed errors from 59 to 35. The released graph has only `heatmap` and `boxes` outputs. It proposes geometry and a visual role. A published action or verified state still requires independent runtime evidence.

On the measured Blender, OrcaSlicer and Wine WinMerge full windows, the calibrated model increased raw proposals from 235 to 236. Matches rose from 37 to 41 buttons and from zero to one checkbox. The previous detector's sole correctly typed pop-up was missed. The count on the 57 targets under 16 points in their shorter dimension stayed at eight. Fused full-window read-only hints matched 23 targets, up from 20, with the same published role count and the same one known pointer region. The exact AppKit and canvas controls in both light and dark retained all 24 matched hit regions and four matched read-only magnifiers, with no extra findings in the four frames.

| Fresh held-out replay | Raw roles, previous → calibrated | Raw reviewed exclusions, previous → calibrated | Fused roles and hints, previous → calibrated |
| --- | ---: | ---: | --- |
| Krita full | 4 → 6 / 29 | 0 → 2 | 1 → 1 roles, 2 → 3 hints |
| Krita reviewed crops | 14 → 12 / 29 | 0 → 0 | 1 → 1 roles, 4 → 3 hints |
| WinMerge Options full | 4 → 4 / 20 | 5 → 4 | 6 → 6 roles, 0 → 0 hints |
| WinMerge Options crop | 12 → 13 / 20 | 1 → 2 | 5 → 5 roles, 0 → 0 hints |

The original measured suite had one excluded fused read-only hint in OrcaSlicer. The calibrated replacement retained it and added one in Blender. Neither model produced a fused hit region in a reviewed exclusion. Neither fresh held-out window produced a fused hint or hit region in a reviewed exclusion. The result still adds noise elsewhere. Unmatched read-only hints grew from 17 to 29 on Krita's crops and from zero to six in the WinMerge Options full window. Unmatched observations include unlabelled controls outside the reviewed targets.

The older mixed-density study's assumed 2× held-out windows gained eight typed full-window matches (23 to 31 of 81), with one extra reviewed raw exclusion. The corresponding crops gained two (42 to 44 of 76), with reviewed raw exclusions rising from 10 to 11. The simulated 1× full windows stayed at one of 81. In the companion assumed 1× group, typed coverage fell from four to two of ten and reviewed raw exclusion proposals rose from zero to four. The separate assumed 2× validation group rose from two to three raw exclusions on its full windows. The measured companion guest captures stayed at zero of 15 typed matches. Transcript-level guest interaction and list or menu structure depend on the reader's separate evidence. A fixed 0.50 additive second model scan produced no additional measured full-window matches.

The final checkpoint's research state head found 16 of 38 check states when given the true control centre, and six when it had to localise the control itself. At the 0.50 cutoff it misclassified all three reviewed interaction negatives. With the abstention band it misclassified one and abstained on two. The fused replays verified no states among Krita's 12 or on the 14 WinMerge Options targets with state annotations. The WinMerge checkbox states were independently checked against the Wine provider. Successful opening of the real Options dialog does not establish individual control activation.

### Core ML timing and provenance

These are warm p50 and p95 prediction times on the same prepared 256-pixel Krita tile, with 180 iterations per model and compute setting. The host was also compiling other software. Window recognition includes capture, preprocessing, multiple tiles, OCR and fusion.

| Compute units | Previous model p50 / p95 | Calibrated p50 / p95 |
| --- | ---: | ---: |
| CPU only | 1.205 / 1.592 ms | 1.130 / 1.260 ms |
| CPU and GPU | 2.994 / 14.953 ms | 1.883 / 2.226 ms |
| CPU and Neural Engine | 0.650 / 0.829 ms | 0.738 / 0.978 ms |
| All | 1.043 / 6.270 ms | 0.595 / 0.833 ms |

Core ML's CPU and Neural Engine compute plan assigns 36 operations to the Neural Engine and four to the CPU for either proposal graph. An Instruments run of the calibrated graph recorded 11 prediction intervals on the Neural Engine at hardware p50 0.295 ms and p95 0.317 ms. Hardware intervals cover the Neural Engine segment of a prediction.

```sh
image="$lab/real-workflows.71r24GWE/krita/before/snapshot.png"
profile=Tools/screen-recognition/profile-retina-controls.py
"$python" "$profile" "$image" "$bundled" "$candidate" --crop 1770 452 --iterations 180 --plan
xcrun xctrace record --template 'Core ML' --no-prompt --time-limit 9s \
  --output "$study/calibrated-ane.trace" --launch -- "$python" "$profile" \
  "$image" "$candidate" --crop 1770 452 --units CPU_AND_NE --iterations 4500
xcrun xctrace export --input "$study/calibrated-ane.trace" \
  --xpath '/trace-toc/run[@number="1"]/data/table[@schema="ane-hw-intervals"]' \
  --output "$study/calibrated-ane.xml"
```

`Resources/ScreenRecognition/VisualControls.mlpackage` contains 130,163 parameters. The compiled model occupies 294,340 bytes of file contents. The source `model.mlmodel` SHA-256 is `009d8e8e38a1cd63b5ebe496b5028910a474ac8703f077910c7f7365e4622af7`. The FP16 `weight.bin` SHA-256 is `c1978cfcf85f6585d6ff71436a8ba36632b1defe8ba036946987f2d35136ee27`. The source and weights are marked GPL-3.0-or-later. The archived warm-start input `weight.bin` is `188544b3c44403acd8974b32131ffd4b35df5a7fec98dc720fabf9f2939b177c`.

The publisher marks UI-Vision MIT at the pinned revision. The fetch script records the source revision, selected app families, annotations and per-image digests. The package contains the resulting weights and no original screenshots or annotations. The dataset's MIT designation is the publisher's licence for its released material. The underlying application interfaces retain their own copyright. [UI-Vision by ServiceNow Research](https://huggingface.co/datasets/ServiceNow/ui-vision/tree/766c66aeffef16608d4916525902d9fb2598d7ce)
