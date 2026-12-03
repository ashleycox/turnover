# Learning from control transitions

Use the same window before focus, after focus, after hover and after an action to record visible evidence. Keep the entire toolkit and capture session in one split, including full frames, crops and variations. Record disabled controls and decorative copies under the same conditions as active controls. An input receipt can establish that an action happened. It needs corresponding pixels to train visual evidence.

The experiment uses two Core ML packages. The detector learns positions and roles from static frames observed during real widget changes. It uses the existing seven control classes and the same input and output shapes as the bundled detector. The local verifier takes two aligned crops and predicts role, available or decorative appearance, visible check or radio state, and the kind of visual response. Its role scores assume a proposed crop already exists. Both packages are development artifacts and supply no authority to post input.

## Record and prepare

Run the captures in the lab's existing Ubuntu 24.04 image with Python, Pillow, Xvfb, PyQt6 and Tk. The lab's toolkit fixture scripts provide the two native panel layouts and their geometry APIs. No guest network or macOS desktop capture is used.

```sh
lab="$HOME/Library/Developer/TurnOver/recognition-lab"
study=$(mktemp -d "${TMPDIR%/}/control-transitions.XXXXXXXX")
capture() {
  docker run --rm --init --network none -e PYTHONPATH=/kit \
    --mount "type=bind,source=$lab/guest-toolkit-controls,target=/kit,readonly" \
    --mount "type=bind,source=$PWD/Tools/screen-recognition,target=/tools,readonly" \
    --mount "type=bind,source=$study,target=/study" \
    turnover-guest-toolkit-data:ubuntu2404 /kit/with-xvfb.sh \
    /usr/bin/python3 /tools/capture-control-transitions.py "$@"
}
capture qt6 train native-widget-qt /study/qt6
capture ttk validation native-widget-tk /study/ttk
```

The Qt test interface delivers widget keyboard and pointer events and reads state from the widgets. The Tk runner uses native event delivery and widget operations in the isolated fixture. The sequence manifest gives each phase a PNG, an image-pixel target rectangle and the observed value. The copied checkbox glyph is a display-only decoration. The corresponding disabled widget retains its role in object-detection training.

The real-world study data uses checked and unchecked screenshots from a disposable FreeDOS guest, Windows 98 Setup, a Debian GTK 3 fixture, VLC under Wine and previously reviewed Windows and Mac desktop controls. Freeze those images and their annotations before selecting a checkpoint. The four older macOS trial ledgers describe observed input and final state. Their event histories lack aligned frame pairs and remain in the provenance report.

```sh
python="$lab/custom-controls/venv/bin/python"
"$python" Tools/screen-recognition/prepare-control-transition-holdouts.py \
  "$lab" "$doszip_before_checked_restored" "$study/holdout"
"$python" Tools/screen-recognition/prepare-transition-detector.py \
  "$study/detector-data" "$lab/custom-controls/wine-expanded-train" \
  "$study/qt6/sequences.json" "$study/ttk/sequences.json"
```

Use a directory with `beep-before.png`, `beep-checked.png` and `beep-restored.png` for the DOSZIP frames. The held-out source paths and reviewed coordinates are in the holdout builder. It links the original images. The verifier rejects identical image pixels across splits and cross-split reuse of a toolkit or capture session. The detector builder reserves known historical test applications and Tk-family input from the reference training corpus. Its provenance file records which source names it excluded. The earlier bundled model's corpus had examples from Windows 98 Setup and VLC, so only the new experiment's fitting excludes those families.

## Train and compare

```sh
PYTORCH_ENABLE_MPS_FALLBACK=1 "$python" Tools/screen-recognition/train-control-transitions.py \
  "$study/verifier" "$study/qt6/sequences.json" "$study/ttk/sequences.json" "$study/holdout/sequences.json"
PYTORCH_ENABLE_MPS_FALLBACK=1 "$python" Tools/screen-recognition/train-visual-controls.py \
  "$study/detector-data/train" "$study/detector-data/validation" "$study/TransitionVisualControls.mlpackage"
xcrun coremlcompiler compile "$study/TransitionVisualControls.mlpackage" "$study" \
  --platform macOS --deployment-target 14.0
```

Evaluate each detector with the same compiled probe, input geometry, proposal confidence and intersection-over-union threshold. Run both model-only and fused replay. The model-only scores measure localization and role. The fused scores measure typed geometry and independently corroborated hints. The production input checks still apply. [Detector replay commands](VISUAL-CONTROLS.md)

The local verifier reports separate role, appearance, check state and visible-response scores. Its pixel-change baseline uses the same aligned crops. Hardware measurement uses the Core ML compute plan and an Instruments trace. Selecting CPU + Neural Engine allows the runtime to keep a small model on the CPU.

## Local verifier result

On an M1 Max running macOS 27.2.1, the first candidate used 200 Qt sequences and selected its checkpoint on 112 ttk sequences. Its 95,104-byte weights identified 116 of 336 validation roles and 99 of 144 validation check states. On 82 real-world targets with reviewed crop geometry it identified 55 roles and 13 of 19 checked states. It found 3 of 8 visually changed responses, with zero false changes among 17 unchanged examples. The aligned pixel-change baseline found all 8 with one false change. The model recognized none of the three held-out disabled or decorative examples.

For 144 warm predictions per mode, CPU measured 0.260 ms median and 0.377 ms p95. CPU plus Neural Engine measured 0.255 ms and 0.350 ms. Core ML preferred the CPU for all 36 non-constant operations. Instruments recorded no Neural Engine hardware intervals for this candidate. Crop preparation and screen capture are outside these timings. The verifier remains a research artifact because the cross-toolkit misses and appearance errors make it unsuitable for live decisions.

## Detector result

The new detector used 1,244 filtered reference examples and 308 Qt transition examples for training. Its checkpoint used 308 ttk window and crop examples for validation. The real desktop comparisons use the same probe for each pair of weights, confidence 0.30, and intersection-over-union 0.35. Precision here counts matches divided by all typed proposals. Some screenshots annotate a subset of visible controls, so the unmatched column includes any additional proposal outside that reviewed set.

| Replay | Bundled matches | New matches | Bundled unmatched | New unmatched | Precision, bundled → new |
| --- | ---: | ---: | ---: | ---: | ---: |
| Native ttk validation | 639 / 1,144 | 527 / 1,144 | 662 | 1,199 | 49.1% → 30.5% |
| Held-out GUI regions, 5 images | 9 / 56 | 17 / 56 | 94 | 109 | 8.7% → 13.5% |
| Held-out coverage crops, 71 images | 11 / 71 | 11 / 71 | 78 | 110 | 12.4% → 9.1% |

Warm model-only CPU plus Neural Engine p50/p95 on the new detector were 13.6/22.4 ms on the GUI regions and 2.9/5.2 ms on the coverage crops. CPU-only measurements were 16.8/23.5 ms and 3.0/6.0 ms. The timings include tile preparation, prediction and decoding. The placement plan prefers the Neural Engine for 36 operations and the CPU for four.

An Instruments replay of the new detector recorded 60 Neural Engine prediction intervals. Hardware p50 was 0.288 ms and p95 was 0.313 ms.

Production fusion on the current probe preserved zero typed matches on both hard crop sets when substituting the new weights. The GUI regions went from three matched read-only hints and one unmatched hint to two matched and five unmatched. The coverage crops gained one matched and one unmatched read-only hint, with two unmatched typed observations for both models.

The three complete held-out desktop windows at assumed 2× produced 17/56 bundled and 16/56 new raw role matches. Fusion with the smaller tiles produced 4 matching read-only hints with the bundled detector and 12 with the new detector. Unmatched hints went from 25 to 32, with zero verified desktop pointer regions for either model. Independent toolkit validation and the additional unmatched hints favour retaining the bundled weights.
