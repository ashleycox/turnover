# Full-window screen recognition benchmark

The benchmark compares recorded windows with diagnostic crops of the same originals. It uses existing public test documents, sample scenes and guest setup captures. The manifest pins the source files by SHA-256 and records target boxes in original image pixels. It includes held-out Wine, Blender, OrcaSlicer and FreeDOS screens, a GTK and SumatraPDF validation set, and companion captures from Windows 98 Setup, Debian's installer and Wine VLC. [Capture and target manifest](full-window-benchmark.json)

Use the lab directory containing the source screenshots. The tool reads it without changing the captures. Prepare and replay in a separate directory using Python 3.11 or later with Pillow, a built turnover-coretest executable and the compiled model from the app bundle.

```sh
lab="$HOME/Library/Developer/TurnOver/recognition-lab"
build="$HOME/Library/Developer/TurnOver/build-live-screen-recognition"
run="$lab/full-window-benchmark/check"
tool=Tools/screen-recognition/benchmark-controls.py

python3 "$tool" prepare Tools/screen-recognition/full-window-benchmark.json "$lab" "$run/fixtures"
python3 "$tool" replay "$build/release/turnover-coretest" "$run/fixtures" "$run/results" \
  --model "$build/TurnOver Developer.app/Contents/Resources/VisualControls.mlmodelc"
python3 "$tool" score "$run/fixtures" "$run/results/vision.jsonl"
python3 "$tool" score "$run/fixtures" "$run/results/model.jsonl" --model-only
python3 "$tool" score "$run/fixtures" "$run/results/combined.jsonl" \
  --json "$run/results/combined-details.json"
```

The measured geometry uses window points from the recorded ScreenCaptureKit stream. The Debian installer stream frames have a measured size of 800 × 640 points and 1,600 × 1,280 pixels. Assumed densities are explicit for captures with missing window dimensions. The simulated runs replay the same pixels at an alternate point size. The score groups by capture family, provenance and geometry so measured, assumed, simulated and cropped results remain identifiable.

The scorer matches each expected target to at most one observation per stage. Discovery requires box overlap regardless of role. The role result requires the correct published role. A read-only hint needs an explicit proposed role and its own geometry. Target state can require a Boolean, a literal displayed value, or a track position within 3.5 percentage points of the annotation. An omitted observation field stays unknown. Pointer geometry requires a proposed hit centre inside the annotated control. Keyboard geometry requires a corresponding published Return or Space route and index. For read-only targets, the geometry check verifies that the observation offers neither route. JSON output lists missing checks and related observations by target.

Keep the static scores separate from live outcomes. A recognised numeric field can earn credit for its role and visible value while remaining read-only. The pointer geometry score measures where the recognizer would aim. Live traces record whether input reached the intended window and how the control responded. For a text focus trial, retain the frames around the action so readers can check for a caret, selection or focus styling alongside the displayed value.

A full window can contain unreviewed controls. Unmatched hints are proposals outside the reviewed target set. A reviewed exclusion marks an area where a pointer hit was judged inappropriate, such as decorative setup indicators. Source image coordinates and optional caption bounds permit comparison with controls whose visible mark is much narrower than the spoken row.

The Vision pass includes detailed bitmap rereads. Pass `--prepare-accurate-ocr` to `replay` to prepare the numeric OCR worker before timing each detailed scan. The standalone model pass allows eight tiles and uses a 0.30 confidence threshold. Its raw boxes show what the model proposed in that pass. The combined pass may choose different crops using the Vision results. Use the two to locate discrepancies for review. The offline timings include recognition on the stored frame. Live session traces are needed to measure actual keyboard or pointer dispatch, retention of reading position, and the time until a change is spoken.

## Baseline on e598552

The signed baseline probe and bundled model were replayed on all 50 frames before evaluating changes. At the assumed 2× window density, standalone model proposals matched 17 of the 56 desktop targets by role and geometry. The combined scan matched 3 of those targets by geometry and published 2 matching read-only hints. It published no matching typed desktop controls. Crops of the same desktop sources matched 23 read-only hints.

| Full window at assumed 2× | Raw model roles | Combined discovery | Combined role | Combined hints | Pointer geometry |
| --- | ---: | ---: | ---: | ---: | ---: |
| Wine WinMerge | 3/17 | 1/17 | 0/17 | 0/17 | 0/17 |
| Blender | 3/10 | 0/10 | 0/10 | 0/10 | 0/10 |
| OrcaSlicer | 11/29 | 2/29 | 0/29 | 2/29 | 0/29 |

The full DOSZIP window matched all 11 marked checkbox boxes, states and pointer regions. Its diagnostic crop matched 10 roles and states with zero pointer regions. The three measured Debian installer stream captures matched all 15 menu roles, states and Return routes. VLC reported both visible playback times and offered no pointer geometry for the seek track. These counts describe the recorded frames at the stated geometry.

## Adaptive scan replay

On the same full desktop windows at assumed 2×, the updated pipeline with bundled weights found 5 of 56 reviewed regions and published 4 matching read-only hints. Both counts include two additional WinMerge icons. The crop replay retained all 23 matching hints and the full desktop windows still had zero verified pointer regions. Unmatched hints in those full desktop windows rose from 18 to 25. Parts of these toolbars have no review annotations, so the extra hints need separate review.

The four controlled magnifiers were recognised as read-only symbol hints with both light and dark backgrounds. The other 24 controls in that sample retained their hit regions. A separate disposable FreeDOS guest trial used TurnOver's recognised bracket coordinates to toggle and restore the checked mark of an actual DOSZIP option through QMP. Other observed checkbox states stayed the same.

## Why a full window loses controls

Add `--layouts` to the replay command, then run `funnel` with the same fixtures and results directories. This compares the grid, the density-based crop schedule, the schedule with aligned rows and columns, and crops pointed at reviewed panels. The three schedules use the same eight contextual predictions and up to three finer predictions. The grid makes eight contextual predictions. The known-panel pass uses the original full-window pixels and point scale. Separately cropped files show what happens with the rest of the window removed.

```sh
python3 "$tool" replay "$build/release/turnover-coretest" "$run/fixtures" "$run/results" \
  --model "$build/TurnOver Developer.app/Contents/Resources/VisualControls.mlmodelc" --layouts
python3 "$tool" funnel "$run/fixtures" "$run/results" --json "$run/results/funnel.json"
```

A target counts as covered when a single attempted tile contains its annotated bounds with the same three-pixel allowance used at inference. Role, publication and route are evaluated separately. A tile can contain a control that stays too small to detect. Where both are annotated, the glyph is used for localisation and the larger control cell is used for pointer geometry. A static score cannot verify a hover response, a dispatch or the effect of an action.

The December 4 holdout adds 118 reviewed marks in WinMerge, Blender and OrcaSlicer. ScreenCaptureKit measured the
windows at 1,288 × 719, 1,728 × 1,002 and 1,200 × 800 points, respectively, with two backing pixels per point.
The set records separate icon and cell bounds where visible, plus disabled controls and reviewed decorative
regions. Pass `real-window-benchmark.json` to the same `prepare` command to replay it. [Measured capture manifest](real-window-benchmark.json)

| Measured full window | Raw roles, density schedule | Raw roles, aligned schedule | Raw roles, reviewed panels | Published hints | Published pointer regions |
| --- | ---: | ---: | ---: | ---: | ---: |
| Blender | 9/39 | 11/39 | 19/39 | 6 | 0 |
| OrcaSlicer | 13/45 | 14/45 | 10/45 | 6 | 1 |
| Wine WinMerge | 13/34 | 13/34 | 10/34 | 8 | 0 |

Across the three windows the changed schedule produced 38 matching model roles, up from 35 at the same tile
budget. Most proposals still lack the visual or native evidence for a published route. The controlled light and
dark AppKit and canvas frames retained all 24 hit regions and the four magnifier reading hints.
The older assumed-2× desktop set gained two Blender hints, from 4 to 6 across its 56 targets, with zero published
pointer routes. The measured and assumed sets cover different controls.

The painted OrcaSlicer build plate logo had a published pointer region in the frozen replay. The recognizer now
requires live action evidence for an enclosed unlabelled glyph, and the separate negative region tests this rule.
The one matched OrcaSlicer toolbar route in the benchmark reads the Arrange glyph as “00”. Geometry and semantic
naming need separate verification even where the detector assigns the correct role.

## Calibrated model and independent visual checks

The integrated replay with the calibrated model found 43 of 118 reviewed regions in the measured full desktop
windows, up from 39 with the calibrated model and the previous visual code. Matching reading hints rose from
23 to 29. Blender's viewport contributes four of these hints at both captured and reduced backing densities.
The previously counted direct hit at OrcaSlicer's Arrange glyph became an unnamed reading hint. There were
no direct hits on the 103 reviewed pointer targets in these three full windows. Two reviewed decorations
produced reading hints. Neither supplied a hit region.

The independent WinMerge Options capture had seven checkboxes with ground truth from Win32. The integrated
full and cropped scans each published four correct checkbox states with tightly bounded hit regions, up from
zero on the prior replay. Some captions remained incomplete or garbled. The checkbox audit matches the hit
to the visible square, then checks its centre against the separately annotated clickable row.

## Native-resolution toolbar and field replay

The same trained model was used in both arms. The reviewed full windows were held out of its training and used
to diagnose the visual scan. The updated scan reads sharp toolbar strokes in their original pixels. It also
looks for separate arrows alongside repeated split buttons and confirms menu captions against a distinct band
of chrome and the toolbar below it. The replay prepared the numeric OCR worker before timing recognition.

| Measured full window | Discovery before | Discovery after | Reading hints before | Reading hints after | Matching published roles after |
| --- | ---: | ---: | ---: | ---: | ---: |
| Blender | 13/39 | 25/39 | 11/39 | 20/39 | 4/39 |
| OrcaSlicer | 13/45 | 30/45 | 7/45 | 22/45 | 2/45 |
| Wine WinMerge | 17/34 | 31/34 | 11/34 | 23/34 | 8/34 |
| Total | 43/118 | 86/118 | 29/118 | 65/118 | 14/118 |

The added roles include eight WinMerge menu captions and the two OrcaSlicer layer heights, both `0.2 mm`.
In Blender, the scan read Location X and Y as `0 m`, Rotation X and Y as `0°`, and Scale X and Y as `1.000`.
The reviewed full-window target set covers the location and rotation rows. No direct pointer geometry matched
the 103 reviewed pointer targets. All 24 hit regions and four magnifier hints matched in the controlled light
and dark AppKit and canvas fixtures.

On the separate Krita capture, crops matched eight of 29 reading hints, up from four. Its full window still
matched four. The older Blender and OrcaSlicer full windows still missed the reviewed targets at simulated
1× point geometry. The recorded Debian installer retained all 15 highlighted menu states and Return routes, and
the full DOSZIP capture retained all 11 checkbox states and pointer regions.

## Numeric field focus trial

The fast scan supplies a candidate column only after finding repeated cell edges and readable captions. A worker can reread that crop with Vision’s accurate recogniser. TurnOver checks the returned captions, values and cell edges in the original capture pixels, then checks the value and its immediate surroundings again before publishing it in a live window.

On an M1 Max running macOS 27.2.1, cold accurate OCR in the reader delayed a concurrent fast Vision request for about 61 seconds. The separate process prepared on a synthetic image in about 60 seconds and returned 13 small sample readings correctly after preparation, with a median of 175 ms and p95 of 333 ms. The first read of the full Blender field crop after preparation took 462 ms. A deliberately stalled worker was stopped at the 850 ms deadline. The reader can publish the fast results while Vision prepares.

Use a disposable document or isolated profile for live checks. Confirm the process, foreground window and target before posting input. Compare before and after frames and record the app or guest response separately where available. [Live trial instructions](LIVE-TRIAL.md)

On 4 December 2026, the Blender 5.2.0 LTS trial used a disposable copy of the generated Test Cube scene. A single direct click targeted the visible Location X value. Both post-click captures were pixel-identical to the pre-click frame. The field still displayed `0 m` with no visible caret, selection or focus styling. The Accessibility title acquired a modified marker, while the `.blend` file hash stayed the same. The trial supports reading the visible value. It leaves edit focus and the in-memory value unverified.

## Apple research applied here

Apple’s VoiceOver study used an on-device detector, OCR, separate evidence for clickability, and spatial grouping to reduce the number of steps through a screen. TurnOver uses alignment of similarly sized marks to propose detailed crops for both horizontal and vertical toolbars. Marks still need independent evidence for an action. This follows the distinction between locating elements, organising them and deciding whether users can operate them. [Screen Recognition paper](https://docs-assets.developer.apple.com/ml-research/papers/screen-recognition-chi-2021.pdf) · [Screen Parsing](https://machinelearning.apple.com/research/screen-parsing)

Apple’s Never-ending UI Learner gathered action outcomes from real interfaces. The desktop trials here use reversible actions and explicit receipts, retaining disabled and decorative examples alongside controls. Input in TurnOver remains tied to a user's request and verified against the live window. [Never-ending Learning of User Interfaces](https://machinelearning.apple.com/research/never-ending-learning)

Apple’s Ferret-UI 2 reports gains from retaining resolution in local regions. The comparison here measures that trade-off with the same Core ML weights and tile budget. In a separate test on the M1 Max, Apple's on-device image model offered useful shape descriptions for several of 18 icon crops, but repeatedly called a selected pointer “play”. Enlarging the input four times did not resolve it. An explicit **Describe icon** action labels the response as a possible description and leaves the reading cursor and control metadata alone. [Ferret-UI 2](https://machinelearning.apple.com/research/ferret-ui-2) · [Apple’s multimodal prompting documentation](https://developer.apple.com/documentation/foundationmodels/analyzing-images-with-multimodal-prompting)

The contextual ranking experiment borrowed the separate visual prediction of icon interactivity. On an independent
GTK4 sample, the bundled confidence ranked reviewed buttons better. [Contextual ranking results](ICON-RANKING.md)

On 4 December 2026, the available Apple on-device image model described six further held-out Blender, OrcaSlicer
and WinMerge icons. Adding a marked toolbar crop helped it identify a magnifier, but it also called WinMerge's
Last Difference arrow a folder. A second attachment kept the original glyph at full resolution and still did
not yield reliable control names. TurnOver uses these responses for optional shape descriptions.
