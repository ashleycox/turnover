# Profiling visual control recognition

These offline tools compare TurnOver's visual recognition with a typed detector. The app keeps its Vision and Accessibility paths. The reference detector is a research checkpoint that missed all text fields in the controlled samples and offered a radio button where a checkbox was drawn. Its weights, compiled model, and Python tooling are outside the shipped bundle.

## Reproduce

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
swiftc -O -package-name TurnOver Tools/screen-recognition/profile.swift \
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

The release-built offline probe repeated the 18/28 controlled result with three warm passes at 54–61 ms. A separate replay of the four desktop screenshots took 0.53–4.05 seconds per full image while a build was running. The offline probe uses the source image size. The live stream caps frames, coalesces changes and can reread a focused region, so these timings do not measure command response or capture-to-speech latency.

The optional Apple Foundation Models icon labeler named a synthetic 96 × 96 magnifying glass correctly in three local requests. The first took 14.21 seconds and the next two took 2.46 and 6.01 seconds. This is a one-icon smoke test. The labeler works asynchronously and leaves control geometry and actions to the deterministic detector.
