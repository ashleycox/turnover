# Profiling visual control recognition

Live recognition combines a bundled visual control detector with Vision, Accessibility and the current frame. [Custom detector training and verification](VISUAL-CONTROLS.md). The experiments below compare an earlier recognition build against a research detector. The reference detector is a research checkpoint that missed all text fields in the controlled samples and offered a radio button where a checkbox was drawn. Its weights, compiled model, and Python tooling are outside the shipped bundle.

## Profile the research checkpoint

Use a Mac with Xcode 27.2. The reference checkpoint is IBM Research and ETH Zurich's ScreenParser, with Apache 2.0 declared on its model card. The Ultralytics implementation is a separate dependency for local conversion. The optional desktop data comes from UI-Vision. The app and the Swift profiler require neither Python nor a network connection. [ScreenParser model card](https://huggingface.co/docling-project/ScreenParser) · [UI-Vision dataset](https://huggingface.co/datasets/ServiceNow/ui-vision)

Run these commands from the repository root with `uv` and Python 3.12 installed.

```sh
study=$(mktemp -d "${TMPDIR%/}/turnover-recognition.XXXXXXXX")
uv venv --python 3.12 "$study/venv"
uv pip install --python "$study/venv/bin/python" \
  coremltools==9.0 torch==2.15.0 torchvision==0.29.2 numpy==2.3.5 ultralytics==8.4.226
curl -fL https://huggingface.co/docling-project/ScreenParser/resolve/f029e565f1206577402e43206454522075be3f72/best.pt \
  -o "$study/screenparser.pt"
YOLO_CONFIG_DIR="$study/ultralytics" "$study/venv/bin/python" Tools/screen-recognition/export-screenparser.py \
  "$study/screenparser.pt" "$study/ScreenParser.mlpackage"
xcrun coremlcompiler compile "$study/ScreenParser.mlpackage" "$study"
swift Tools/screen-recognition/fixtures.swift "$study/fixtures"
swiftc -O -package-name TurnOver Tools/screen-recognition/{profile,fusion}.swift \
  Sources/Core/ScreenRecognition/ScreenInterface.swift -o "$study/profile"
"$study/profile" "$study/ScreenParser.mlmodelc" "$study/fixtures" 32
"$study/profile" "$study/ScreenParser.mlmodelc" "$study/fixtures" 1 vision
```

Use the same fixture directory with the built `turnover-coretest`. Its offline command loads local images and calls the live Vision detector without screen capture or Accessibility.

```sh
build=${TURNOVER_BUILD:-$HOME/Library/Developer/TurnOver/build}
"$build/release/turnover-coretest" --live-screen-fixtures "$study/fixtures" > "$study/live-results.jsonl"
"$study/profile" --compare-live "$study/fixtures" "$study/live-results.jsonl"
python3 Tools/screen-recognition/fetch-desktop-fixtures.py "$study/desktop-fixtures"
"$study/profile" "$study/ScreenParser.mlmodelc" "$study/desktop-fixtures" 32 all
"$study/profile" "$study/ScreenParser.mlmodelc" "$study/desktop-fixtures" 4 all --tile 960
"$study/profile" "$study/ScreenParser.mlmodelc" "$study/desktop-fixtures" 4 all --tile 640
"$study/profile" "$study/ScreenParser.mlmodelc" "$study/fixtures" 4 all --tile 640
"$build/release/turnover-coretest" --live-screen-fixtures "$study/desktop-fixtures" > "$study/desktop-live-results.jsonl"
"$study/profile" --compare-live "$study/desktop-fixtures" "$study/desktop-live-results.jsonl"
```

The Core ML profiler times input preparation, prediction and decoding, after four warm-up frames per configuration. Its model is 49 MiB compiled at 640 × 640, with 25 million parameters. The reported compute plan counts non-constant operations for their preferred device. Record hardware execution separately from the latency run.

```sh
xcrun xctrace record --template 'Core ML' --no-prompt --time-limit 8s \
  --output "$study/ane.trace" --launch -- "$study/profile" \
  "$study/ScreenParser.mlmodelc" "$study/fixtures" 150 cpu+ane
xcrun xctrace export --input "$study/ane.trace" \
  --xpath '/trace-toc/run[@number="1"]/data/table[@schema="ane-hw-intervals"]' \
  --output "$study/ane-hardware.xml"
```

Adjust the trace time to cover the requested inference count on the Mac being measured. The ANE table includes model-specific `AneInference Prediction` intervals.

## Apple M1 Max, macOS 27.2.1, 3 December 2026

| Compute units | Prediction p50 / p95 | Prepare, predict, decode p50 / p95 | Preferred operations |
| --- | ---: | ---: | --- |
| CPU | 113.42 / 332.36 ms | 126.11 / 346.77 ms | 458 CPU |
| CPU + Neural Engine | 19.46 / 21.40 ms | 32.54 / 35.97 ms | 456 ANE, 2 CPU |
| CPU + GPU | 28.94 / 49.73 ms | 50.11 / 94.49 ms | 458 GPU |
| All | 18.48 / 26.74 ms | 27.63 / 45.39 ms | 456 ANE, 2 CPU |

A separate Instruments run with CPU + Neural Engine recorded 154 `ScreenParser_main__Op1_AneInference Prediction` hardware intervals. Their p50 was 19.35 ms and p95 was 23.60 ms. Prediction time varies with the machine's workload. This measures detector inference on processed frames independently of capture, recognition fusion, focus changes and speech.

The controlled sample has seven target controls in each of four 1280 × 800 images, from two appearances of a native AppKit panel and a panel drawn without native child controls. A typed match requires the correct role and a prediction centred on the real control, with dimensions bounded by the annotated target. The score counts only the interactive roles listed in the profiler. ScreenParser uses a 0.25 confidence threshold. The synthetic labels do not measure keyboard input, checked-state accuracy or AX enrichment.

| Detector | Controlled typed matches | Other typed proposals | UI-Vision annotated button matches |
| --- | ---: | ---: | ---: |
| Existing snapshot Vision and contours | 3 / 28 | 1 | — |
| Live Vision | 18 / 28 | 0 | 0 / 17 |
| ScreenParser full frame | 17 / 28 | 4 | 0 / 17 |
| ScreenParser 640-pixel tiles | 15 / 28 | 11 | 0 / 17 |

Live Vision recognised all four closed popups and text fields and three sliders in these images. Its three warm controlled passes took 50–70 ms. The legacy document recogniser's first two passes took 109 s and 55 s during cold Vision model compilation on this Mac, then 434 and 215 ms.

The UI-Vision fixtures use sparsely annotated buttons from Darktable, FreeCAD, Qt Creator and LibreOffice. Their annotations measure target matches only, since other visible controls may be valid. Most annotated buttons are small toolbar icons. The model yielded zero typed matches at whole-frame scale and with either 960- or 640-pixel overlapping tiles. Tiling increased the per-frame cost and false proposals on the controlled sample. A better model needs training and validation on desktop controls at their native scales, with icon-only and custom-rendered interfaces held out by app.

## Combining model proposals with visible evidence

Run the comparison with the same fixture manifests and Vision results captured above.

```sh
"$study/profile" --evaluate-fusion "$study/ScreenParser.mlmodelc" "$study/fixtures" "$study/live-results.jsonl"
"$study/profile" --evaluate-fusion "$study/ScreenParser.mlmodelc" "$study/desktop-fixtures" "$study/desktop-live-results.jsonl"
```

The comparison preserves all existing Vision results for the additive alternatives. The glyph alternatives add a read-only suggestion only if a model button proposal overlaps exactly one Vision glyph, each rectangle contains the other's centre, and no competing role or existing typed control covers it. They use whole-frame proposals at 0.50 and 0.25 confidence, then 160-pixel crops around Vision glyphs at 0.50. The local contour alternative starts with previously untyped compact model button proposals at 0.25 and uses a separate full-resolution 240-pixel crop and Vision contour request to look for a visible mark. The crop corroborates a glyph's presence. It cannot establish what a click would do.

| Method | Button / 8 | Checkbox / 4 | Radio / 4 | Popup / 4 | Slider / 4 | Text field / 4 | False on controlled fixtures |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Live Vision | 4 | 1 | 2 | 4 | 3 | 4 | 0 |
| ScreenParser | 8 | 2 | 2 | 4 | 1 | 0 | 4 radio proposals |
| Require agreement for existing controls | 4 | 0 | 2 | 4 | 0 | 0 | 0 |
| Vision plus glyph suggestions at 0.50 | 4 | 1 | 2 | 4 | 3 | 4 | 0 |
| Vision plus glyph suggestions at 0.25 | 5 | 1 | 2 | 4 | 3 | 4 | 0 |
| Vision plus 160-pixel glyph crops | 4 | 1 | 2 | 4 | 3 | 4 | 0 |
| Vision plus independent local contours | 6 | 1 | 2 | 4 | 3 | 4 | 0 |
| Vision plus contrast-adjusted local contours | 8 | 1 | 2 | 4 | 3 | 4 | 0 |

Requiring agreement discarded an otherwise correct checkbox, three sliders, and all four text fields. The local contour experiment added two light-appearance magnifier hints in the controlled sample. The 148 Vision glyph crops on the public desktop fixtures added zero matches against the 17 annotated toolbar buttons. Whole-frame glyph corroboration also added zero. Local contours added one unverified proposal at a symbol resembling Qt Creator's right-sidebar toggle. Even using the annotated button locations as advance information gave zero desktop matches with 96-, 160-, or 256-pixel crops. On the controlled fixtures those same crop sizes recovered zero, zero and four of the eight buttons, respectively. [Qt Creator sidebar controls](https://doc.qt.io/qtcreator/creator-how-to-show-and-hide-sidebars.html)

The 20/28 result for Vision plus local contours consists of 18 controls with a Vision hit region and two read-only icon hints. The remaining eight are three checkboxes, two radio buttons, the light AppKit slider, and both dark-appearance magnifiers. The profile reports the two forms of coverage separately. A hit region by itself does not establish that an action succeeds.

Add `--details` to `--compare-live` or `--evaluate-fusion` to print missed targets and nearby proposals. The fusion details describe the contrast-adjusted local contour combination. For example, the light AppKit slider has a model box around its thumb, and the AppKit checkbox labels appear in OCR while the model proposes radio buttons at their glyphs. The report shows positions and roles. The live trial measures interaction and feedback.

The contrast-adjusted pass retries a missed model proposal's existing crop at neutral Vision contrast, then lifts the shadows in a grayscale copy. It recovered both dark magnifiers as read-only hints. That gives 22/28 on the original images, with 18 Vision hit regions and four hints. The UI-Vision result was still 0/17.

The decoration variation adds a pixel-identical copy of the magnifier in each panel. The original local contour pass proposed two of the four decorations as read-only hints. The contrast-adjusted pass proposed all four while retaining the 22 target matches. The shape supports a glyph description. Enabling activation requires additional evidence of an interactive control.

```sh
swift Tools/screen-recognition/fixtures.swift "$study/decorations" --decoration
"$build/release/turnover-coretest" --live-screen-fixtures "$study/decorations" > "$study/decoration-results.jsonl"
"$study/profile" --evaluate-fusion "$study/ScreenParser.mlmodelc" "$study/decorations" "$study/decoration-results.jsonl"
```

Keep the app's current Vision and AX evidence for interaction. A future detector could provide read-only icon descriptions where native-scale geometry independently corroborates the proposal, with its confidence and effect measured against held-out desktop data. The improvement on two controlled images is too narrow to justify the reference checkpoint in the app.

The release-built offline probe repeated the 18/28 controlled result with three warm passes at 54–61 ms. A separate replay of the four desktop screenshots took 0.53–4.05 seconds per full image while a build was running. The offline probe uses the source image size. The live stream caps frames, coalesces changes and can reread a focused region, so these timings do not measure command response or capture-to-speech latency.

The optional Apple Foundation Models icon labeler named a synthetic 96 × 96 magnifying glass correctly in three local requests. The first took 14.21 seconds and the next two took 2.46 and 6.01 seconds. This is a one-icon smoke test. The labeler works asynchronously and leaves control geometry and actions to the deterministic detector.

## Control recovery prototype

On the original four images, an offline trial recovered five more checkbox or radio controls and one slider. The checkbox and radio pass looked for control chrome beside an otherwise unused OCR label and read the mark from the pixels. It required an aligned marked neighbour for weak empty chrome. The slider pass found two aligned sections of rail, then checked the pixels above and below the rail for the wider thumb. Neither pass added or removed a typed proposal on the four desktop images.

Combining the two passes with contrast-adjusted local contours matched 28 of 28 targets in the original images. Twenty-four had proposed hit regions and four were read-only magnifier hints. The trial scored role and location. The proposed hit regions still need a live input trial. The checkbox and radio pass found all eight at the original 2× scale and at a simulated 1.5×. It found six at a simulated 1×, where OCR missed both labels on the dark canvas. A separate challenge sheet with quiet controls and decorations improved from three to eight of ten checkbox and radio targets. It retained five erroneous proposals from the baseline.

Before enabling the prototype, verify that a checkbox remains in place after its mark disappears and that a weak rail still yields a usable drag point. For borderless buttons, use native Accessibility or observed focus, hover or tooltip behaviour to corroborate an action. Evaluate those changes on held-out desktop toolbars and guest displays at native scale, including decorative icons and text that looks like a control.

## Scale-aware live detector

The production scan incorporates the toggle and rail checks. On the original Retina images it matches 24 of 28 controls with hit regions. The four borderless magnifiers still require independent action evidence. On simulated 1× images, the first scan matches 18 of 28 and the live detail pass matches 19 of 28, including seven of eight toggles. An offline accurate OCR pass raises those counts to 21 of 28 and eight of eight. The scorer checks geometry and roles, while the interactive fixture checks input and focus.

Add `--with-detail` to the fixture replay command to run the live detector's native-crop and resampling passes. Add `--with-accurate-detail` to measure Vision's accurate OCR as well. On macOS 27.2.1, a concurrent accurate request held the internal Vision queue used by fast OCR during cold model loading. The live session uses fast OCR for both passes, publishes the first scan independently, and verifies the crop against a current frame before applying its results.

The [native-resolution training and profiling study](RETINA-CONTROLS.md) covers the bundled detector's
fine-tuning, independent desktop and guest coverage, and Core ML placement on Apple Silicon.
