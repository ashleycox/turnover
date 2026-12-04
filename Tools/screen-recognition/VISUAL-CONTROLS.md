# Visual control detector

The bundled Core ML model proposes a rectangle and a role for each visible control. It runs in the background after TurnOver publishes its first reading tree. Native accessibility data supplies names and actions when available. Model proposals guide small Vision rereads of the original pixels. TurnOver uses those rereads to establish the label, state and hit region, then compares that evidence with a current window frame before publishing it.

The model is a convolutional detector with three feature scales. It predicts a centre, size and role for buttons, checkboxes, radio buttons, pop-up buttons, text fields, sliders and progress bars. It works on square input without stretching thin windows. The model sees several overlapping native-scale crops when the capture is large. The broader pass is bounded to eight tiles and two local rereads. Vision and the reader's own logic handle lists, menus, grouping, focus, visible values and action confirmation.

The transition study evaluates detector training on focus, hover and action frames, alongside a compact local verifier. [Control transition training and measurements](CONTROL-TRANSITIONS.md)

## Training data

The training corpus combines generated control panels, the AppKit live renderer, Qt 6 and Tk on Linux, and manually reviewed captures from desktop apps and guest windows. Generated panels cover light and dark palettes, different pixel densities, accent colours, disabled-looking chrome, blank fields and decorative glyphs. The lab includes Windows 98 Setup and open-source Windows apps running under Wine. The evaluated app and toolkit families have their own annotation folders. Kept-out app frames and their crops stay in the same split.

The source annotations are Apple's JSON format. Coordinates use the image's top-left origin, and the x and y values give the box centre. Radio and checkbox boxes surround the mark. Text fields, pop-up buttons and sliders cover the usable control, including a visible slider thumb. Empty annotation lists describe reviewed background regions. The [Create ML data format](https://developer.apple.com/documentation/createml/building-an-object-detector-data-source) also works for the comparison model.

## Rebuild and replay

The trained model in Resources builds with Xcode's Core ML compiler for macOS 14 or later. The app takes its model and all its inputs from the Mac. Training needs the following offline development tools.

```sh
study=$(mktemp -d "${TMPDIR%/}/visual-controls.XXXXXXXX")
uv venv --python 3.12 "$study/venv"
uv pip install --python "$study/venv/bin/python" \
  coremltools==9.0 torch==2.15.0 numpy==2.3.5 pillow==13.0.0
python="$study/venv/bin/python"
"$python" Tools/screen-recognition/generate-controls.py "$study/generated" --count 720
"$python" Tools/screen-recognition/generate-controls.py "$study/generated-validation" --validation --count 100
xcrun swift Tools/screen-recognition/generate-appkit-controls.swift "$study/appkit" 240
"$python" Tools/screen-recognition/prepare-controls.py mix "$study/base" "$study/generated" "$study/appkit" --copies 1
```

Append reviewed training-only directories after the base directory. The mixer repositions and resizes those native captures and adjusts their contrast. Build the validation directory with `--copies 1` and independent app or toolkit data.

```sh
"$python" Tools/screen-recognition/prepare-controls.py mix "$study/train" "$study/base" "$training_annotations" --copies 8
"$python" Tools/screen-recognition/prepare-controls.py mix "$study/validation" "$study/generated-validation" "$validation_annotations" --copies 1
PYTORCH_ENABLE_MPS_FALLBACK=1 "$python" Tools/screen-recognition/train-visual-controls.py \
  "$study/train" "$study/validation" "$study/VisualControls.mlpackage" --epochs 36
xcrun coremlcompiler compile "$study/VisualControls.mlpackage" "$study" --platform macOS --deployment-target 14.0
```

`train-controls.swift` trains the comparison model with Apple's Create ML object detector. It takes the training directory, the validation directory, the output `.mlmodel` and the iteration count.

Replay uses the same model loader and Vision passes as the app. Record model-only proposals, Vision with detail, and their combined result. The score compares role and geometry on annotated images. It also counts matched controls with an independently observed hit region.

```sh
build=${TURNOVER_BUILD:-$HOME/Library/Developer/TurnOver/build}
probe="$build/release/turnover-coretest"
model="$study/VisualControls.mlmodelc"
"$python" Tools/screen-recognition/prepare-controls.py replay "$test_annotations" "$study/replay"
"$probe" --live-screen-fixtures "$study/replay" --control-model "$model" --control-model-only > "$study/model.jsonl"
"$probe" --live-screen-fixtures "$study/replay" --with-detail > "$study/vision.jsonl"
"$probe" --live-screen-fixtures "$study/replay" --with-detail --control-model "$model" > "$study/fused.jsonl"
"$python" Tools/screen-recognition/score-controls.py "$test_annotations/annotations.json" \
  "$study/model.jsonl" "$study/vision.jsonl" "$study/fused.jsonl"
```

Use `--control-model-cpu` to profile CPU-only inference. The profile tool's `--control-plan` command reports Core ML's preferred device for each operation. Use the [live trial](LIVE-TRIAL.md) with `--control-model "$model"` for action and speech verification. Model proposals alone provide no evidence of an action succeeding.

For screenshots with measured window geometry, pass `--frame-sizes "$frame_sizes"` to `prepare-controls.py replay`. The JSON file maps image names to `pointWidth` and `pointHeight`, measured for the same rectangle represented by the image or crop. Use `--simulate-backing-scale 2` for a Retina simulation when those measurements are unavailable. Legacy replays assume one point per pixel. The probe records the source of the point dimensions and both coordinate spaces, so `score-controls.py` compares results with the original pixel annotations. It reports typed matches, hit geometry and visually corroborated read-only candidates separately. The `fastScan` timings cover texture sampling, the combined Vision requests for text and contours, and classification before any detail rereads.

On 3 December 2026, Vision on an M1 Max running macOS 27.2.1 spent 30.4 seconds on the two contour passes over a dithered FreeDOS progress bar. A texture check followed by a 384-pixel contour scan took about 55 ms on that crop, with OCR still reading the full image. The same check kept the 1,024-pixel contour scan for the FreeDOS boot menu, the DOSZIP options screen, the WinMerge toolbar, the OrcaSlicer controls and the GTK controls.

## Scheduling work on Apple silicon

On the M1 Max, Vision reported CPU support for the fast text request and CPU and GPU support for contours.
TurnOver lets Vision schedule the text request and both contour polarities together. A test of five ways to
schedule the same requests used seven warm, interleaved samples for each image. The batch kept the same OCR
text, boxes and contour fingerprints. Separate handlers and forcing contour placement did not yield consistent
latency gains. [Apple's Vision request guide](https://developer.apple.com/documentation/coreml/classifying-images-with-vision-and-core-ml)

| Capture | Separate requests p50 | Batched requests p50 |
| --- | ---: | ---: |
| Wine WinMerge full window | 368 ms | 262 ms |
| Blender full window | 687 ms | 610 ms |
| Blender Properties crop | 128 ms | 90 ms |
| OrcaSlicer quality controls crop | 113 ms | 66 ms |
| FreeDOS progress bar | 58 ms | 32 ms |
| Wine WinMerge Options full window | 5,088 ms | 4,644 ms |

The Core ML tile predictions can run while Vision rereads local regions. Their results still wait for the
same independent visual checks before reaching the reading tree. Separately, drawing into a cleared raster
using Core Graphics copy blending kept all pixels identical in nine full-window and crop samples, including
transparent margins and Display P3 captures. On four large captures, the median raster time fell by roughly
0.10 ms, or 28–30%. The measured Metal-backed Core Image and Accelerate vImage paths took more time for this
raster and changed some evidence pixels.

In three paired end-to-end replays of the eight measured full windows and crops, the sum of the detection times
fell in every pair. The median reduction across the pairs was 18.6%. All 24 paired frame reports published the
same observations, values and routes. The timing starts after capture and ends before live input or speech.
In the broader replay, the revised scan also published the visible Reset and Back buttons on the Windows 98
component selection screen. The replay verifies their geometry.

The bundled model still requests the CPU and Neural Engine. The Core ML compute plan prefers the Neural Engine
for 36 operations in the calibrated graph and the CPU for four. A comparison using 24 scheduled tiles
from Blender, WinMerge and OrcaSlicer found that batches of four preconverted inputs lowered median prediction
time for an eight-tile window from 7.7 to 3.6 ms compared with direct serial prediction. Proposal geometry
and confidence stayed identical. The production comparison included converting the real crops.
It took 134.6 ms with Core ML's image conversion
and direct batches, compared with 20.0 ms through the existing Vision model path. Faster buffer conversions
changed some model outputs. TurnOver retains the Vision model path and overlaps it with the local reread.
[Apple's Core ML batching and concurrency guide](https://developer.apple.com/videos/play/wwdc2023/10049/)

## Apple Silicon verification

On an M1 Max running macOS 27.2.1, the selected model trained on 1,372 image examples after augmentation and used 137 validation images. Training included reviewed Wine captures from 7-Zip, Notepad++, VLC, grepWin and Audacity. Wine SumatraPDF was assigned to validation and Wine WinMerge to the test set. The Wine lab supplied 16 grepWin crops at two densities, including 74 labelled control instances and empty result-area samples.

On the seven manually reviewed Debian GTK and SumatraPDF images, at intersection-over-union 0.35, the chosen model proposed 12 of 27 roles at confidence 0.30. The larger Create ML comparison trained on the earlier mixed corpus proposed 3 of 27 at confidence 0.35. The compact model's warm preparation, prediction and decoding took a median of 11.7 ms and p95 of 13.4 ms across these frames. The Create ML comparison measured 75.2 ms and 116.2 ms respectively. Model timings use bounded image crops and exclude window capture, OCR, action confirmation and speech.

On the nine held-out WinMerge, Blender, OrcaSlicer and FreeDOS crops, the compact model placed 9 of 71 reviewed controls with correct role and geometry. It also made 210 unmatched proposals. This is why the live scan requires independent corroboration before it publishes an interactive result.

On the exact three review frames from the GTK slider and radio fixture, the model and targeted visual reread identified both radio choices and verified all six displayed states. The first two frames supplied one model box each. A nearby caption and an independently visible ring supplied the location of the other control. The selected choice changed from Studio to Field in the third frame. The open-popup and background images produced no group.

Instruments recorded 413 Neural Engine prediction intervals for the compact model. Median hardware time was 0.29 ms and p95 was 0.31 ms. On the same seven validation images, CPU-only preparation, prediction and decoding measured 19.2 ms median and 28.5 ms p95.
