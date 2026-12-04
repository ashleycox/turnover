# Desktop control specialists

This follow-up tests whether additional real desktop observations improve the bundled Retina control detector. It keeps the seven proposal roles and the existing Core ML tensor interface. The research outputs supply neither verified focus nor permission to post input. The current app continues to use the calibrated model described in [Native-resolution control localisation and state](RETINA-CONTROLS.md).

## Data and splits

DeskForge-1M records real open-source Linux applications and exposes visible element geometry, AT-SPI role and state, and independently recorded action transitions. Its Windows and macOS presets use Linux themes. The dataset is marked MIT. Application graphics and other original content remain under their respective terms. The training script downloads indexed byte ranges for chosen observations, verifies the published per-member SHA-256 digests, and stores cropped rasters and provenance outside the repository. [DeskForge-1M pinned revision](https://huggingface.co/datasets/docling-project/DeskForge-1M/tree/7a3923760e65974825aba6f21073e4e146a361c5) · [DeskForge paper](https://arxiv.org/abs/2610.02320)

The staged training set has 324 native-resolution tiles from 12 applications and over 1,600 typed button, checkbox, radio, pop-up and editable text boxes. It includes 344 static caption exclusion rectangles and 167 disabled controls. Other supported control classes still use the prior lab corpus. The only sliders in DeskForge's indexed action targets came from apps reserved for selection or omitted from the training corpus. List, tab and menu annotations are retained for investigation. The proposal decoder still has seven roles.

The warm start uses at most one capture per indexed training episode. Nearby controls from other app families do not provide labels. Visual areas without applicable annotations remain unknown. The calibration adds Pluma and GNOME System Monitor tiles to the previous independent GTK selection set. Blender, OrcaSlicer, WinMerge, Krita, ReactOS LiveCD and OpenMPT are whole-family holdouts, as is Godot in the capture lab. The OpenMPT font setting and ReactOS language and keyboard snapshots include independently observed transitions.

PeaZip adds 30 tiles around manually reviewed controls from its public-content Wine window, including a native archive-test button receipt. The original raster digest is `84b0e348e398e3ddd1a66033462f9d1772c725a4363a1fb4404391958e96e6c9`. The separate Audacity addition uses 14 manually reviewed crops from the public UI-Vision annotations. Review excluded a tempo stepper from the seven-role training set, marked the dotted toolbar handle as a negative, and cut the playback button out of a separate speed slider box. The lab records both additions in `deskforge-plus-peazip.json` and `deskforge-peazip-audacity.json`, with crop and source digests. [UI-Vision pinned revision](https://huggingface.co/datasets/ServiceNow/ui-vision/tree/766c66aeffef16608d4916525902d9fb2598d7ce)

## Reproduce

Use the offline Python environment from the Retina study and add `pyarrow==22.0.0`. These commands download four metadata indexes totalling about 264 MB. The crop builder downloads only the indexed samples it selects. Use the version of `turnover-coretest` built from the same source for both sides of each comparison.

```sh
lab="$HOME/Library/Developer/TurnOver/recognition-lab"
study=$(mktemp -d "$lab/deskforge-controls.XXXXXXXX")
revision=7a3923760e65974825aba6f21073e4e146a361c5
source="https://huggingface.co/datasets/docling-project/DeskForge-1M/resolve/$revision"
python="$lab/custom-controls/venv/bin/python"
curl -fsSL "$source/index/observations/train.parquet" -o "$study/train.parquet"
curl -fsSL "$source/index/observations/test_app.parquet" -o "$study/test_app.parquet"
curl -fsSL "$source/index/transitions/train.parquet" -o "$study/train-transitions.parquet"
curl -fsSL "$source/index/shard_members.parquet" -o "$study/shard_members.parquet"
"$python" Tools/screen-recognition/fetch-deskforge-controls.py "$study" "$study/native-tiles" \
  --multiplier 2 --selection-per-app 56
```

The baseline model in this replay is the existing calibrated `VisualControls.mlpackage`, also used as the initial weights. The prior Retina study documents the Qt, ttk and UI-Vision fixtures. Add independently reviewed supplemental capture manifests with `--holdout` before training. The desktop supplement can include a `checked` Boolean, explicitly disabled controls and scoped exclusions. Set `interactionObserved` only when a capture is paired with an independent native action receipt. The shipped model ignores this training attribute.

```sh
transition="$lab/transition-controls.hCjdVe"
bundled="$study/VisualControls.mlmodelc"
probe="$HOME/Library/Developer/TurnOver/build/release/turnover-coretest"
xcrun coremlcompiler compile Resources/ScreenRecognition/VisualControls.mlpackage "$study" \
  --platform macOS --deployment-target 14.0
PYTORCH_ENABLE_MPS_FALLBACK=1 "$python" -u Tools/screen-recognition/train-retina-controls.py \
  "$lab" "$transition/capture-qt6/sequences.json" "$transition/capture-ttk-v2/sequences.json" \
  "$study/retina" --bootstrap Resources/ScreenRecognition/VisualControls.mlpackage \
  --holdout Tools/screen-recognition/full-window-benchmark.json \
  --holdout Tools/screen-recognition/real-window-benchmark.json \
  --icon-training "$ui_vision_training_manifest" \
  --desktop-supplement "$study/native-tiles/training.json" \
  --desktop-selection "$study/native-tiles/selection.json" --epochs 8 --batch 12
xcrun coremlcompiler compile "$study/retina/RetinaVisualControls.mlpackage" "$study/retina" \
  --platform macOS --deployment-target 14.0
"$python" -B Tools/screen-recognition/calibrate-retina-controls.py "$lab" "$probe" "$bundled" \
  "$study/retina/RetinaVisualControls.mlmodelc" "$study/retina/weights.pt" "$study/calibrated" \
  --desktop-selection "$study/native-tiles/selection.json" --per-role
```

The .35 grid calibration fits the existing raw proposal score budgets. During a scheduled replay, the proposal scores include the exported offsets while the scanner uses its usual .30 proposal threshold and higher glyph reread gates. The `compare-retina-detectors.py` `--toolbar-supplement` mode checks an additive button-only model without changing any baseline observation. It considers up to two extra read-only hints per frame. Each requires an already published toolbar, a visible glyph, a spatially matching model proposal and a gap in the baseline hints.

## Detector results on 4 December 2026

The M1 Max fitted 2,190 training tiles and selected the checkpoint from 245 application- and toolkit-disjoint tiles. The PeaZip fit used 2,250 tiles. The final PeaZip and Audacity fit used 2,278. Bootstrap parity retained every strong peak on three training examples against the bundled Core ML graph. Uncalibrated DeskForge fine-tuning improved raw matches at the cost of more proposals and reviewed negatives. Global calibration at 0.49 met its false-positive budget at the cost of typed matches. Calibrating each role independently recovered the button gains while lowering the number of raw proposals. On the reserved calibration data the button threshold of 0.39 produced 183 typed matches for 634 boxes and 20 reviewed negatives. The shipped model gave 129 for 814 and 24.

| Frozen probe and captures | Shipped | DeskForge | Per-role calibrated | Plus PeaZip | Plus PeaZip and Audacity |
| --- | ---: | ---: | ---: | ---: | ---: |
| Blender, OrcaSlicer and WinMerge, full roles / 118 | 42 | 45 | 45 | 46 | 47 |
| Same full frames, raw reviewed exclusions | 4 | 5 | 3 | 5 | 4 |
| Same full frames, raw wrong roles | 4 | 6 | 1 | 8 | 11 |
| Same applications, cropped roles / 77 | 47 | 54 | 51 | 53 | 52 |
| Krita, full roles / 29 | 6 | 6 | 4 | 5 | 7 |
| WinMerge Options, full roles / 20 | 7 | 7 | 7 | 7 | 7 |
| ReactOS, six full frames, roles / 40 | 2 | 9 | 6 | 8 | 9 |
| ReactOS, raw reviewed exclusions | 42 | 86 | 37 | 102 | 69 |
| OpenMPT, three dialog states, roles / 24 | 15 | 15 | 15 | 18 | 18 |
| OpenMPT, raw reviewed exclusions | 13 | 53 | 19 | 58 | 45 |
| Godot on Wine and OpenGL, full roles / 32 | 0 | 0 | 0 | 0 | 0 |

In the full vision and control replay the per-role calibration added one matched hint across the three measured applications (29 to 30). It also supplied one matched typed OrcaSlicer role and pointer region. Both models had two read-only hints and zero hit regions in reviewed exclusions across those applications. The per-role model kept four correct full-window Krita hints and increased unmatched hints from 18 to 23. WinMerge Options fell from seven to six typed matches and from one to zero observed states. OpenMPT's three independently verified dialog frames had eight matching roles after per-role calibration and six with the shipped weights, with zero matching states on that frozen probe. The frozen ReactOS probe produced zero fused role and state matches for both models. Both included a false slider in the decorative plate in all six screenshots. The new model added one read-only exclusion-centred hint. The toolbar-restricted additive replay recovered no new matched hints in these samples. These results favour retaining the shipped weights.

At the fixed 0.50 additive threshold, the combined PeaZip and Audacity fit recovered three raw OpenMPT targets without extra reviewed errors. All three boxes identify the same OK button in successive dialog states. The same union recovered one additional crop target in Krita, held both full-window role counts in the measured and Krita sets, and added one wrong-role proposal in ReactOS. Godot's verified Wine OpenGL Compatibility render yielded 18 location matches but zero typed controls, matched hints or states for the shipped and per-role models. Raw and fused comparisons remain separate from successful activation.

On a prepared 256-pixel Krita tile, the globally calibrated candidate's CPU prediction p50 and p95 were 1.379 and 2.223 ms. CPU plus Neural Engine measured 0.996 and 2.191 ms. The shipped model measured 1.198 and 1.766 ms on CPU, and 1.118 and 4.192 ms with CPU and Neural Engine on the same busy host. Both CPU and Neural Engine plans preferred 36 ANE operations and four CPU operations. This profiles model prediction, with the crop already prepared.

## Checked-state research

`train-check-state.py` learns checked versus unchecked on a 48-pixel image of an independently located mark. The seed comparison uses native Qt receipts for training and a separate ttk toolkit for checkpoint selection. The desktop comparison adds the pinned DeskForge checkbox and radio labels. Both require separately reviewed mark coordinates at replay. Neither proposes a checkable role, identifies focus or authorises activation.

```sh
"$python" -u Tools/screen-recognition/train-check-state.py \
  "$transition/capture-qt6/sequences.json" "$transition/capture-ttk-v2/sequences.json" \
  "$transition/holdout/sequences.json" "$study/check-state-desktop" \
  --desktop "$study/native-tiles/training.json" --reviewed "$winmerge_options_annotations"
```

Omit `--desktop` and select a fresh output directory for the Qt-only comparison. The report includes the probability and replay geometry for every held-out state.

Across 45 reviewed states from Windows 98, GTK3, FreeDOS and WinMerge, Qt-only training identified 30 of 45 and adding DeskForge raised it to 40 of 45. The production pixel predicate read 32 correctly, abstaining on the other 13. Applying the desktop model only to abstentions added 12 correct cases and zero wrong cases at .25/.75, even when all nine sample offsets within two pixels had to agree. Every added case was FreeDOS, where TurnOver also has a separate text-mode checkbox parser. On fresh OpenMPT the existing pixel predicate read all nine independently verified boxes correctly. The learned model read eight, confidently misreporting the checked enlarged-font setting with 0.1825 checked probability. This compact classifier remains an offline experiment.

The 48-pixel desktop-trained model measured 0.091 and 0.172 ms p50 and p95 on CPU and 0.087 and 0.140 ms configured for CPU plus Neural Engine. These timings do not establish hardware placement or state reliability.
