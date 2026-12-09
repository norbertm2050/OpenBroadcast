# OpenBroadcast for Apple Silicon

OpenBroadcast is a macOS menu-bar app for offline eye contact correction in video calls. It sends 720p video to an OBS virtual camera or a separately signed Core Media I/O camera extension. In a model-equipped build, correction uses the NVIDIA Broadcast Eye Contact encoder and decoder.

The Mac pipeline can use the matching NVIDIA face detector, 126-point face landmarks, and 3D perspective normalization. It tracks the face on each frame, runs face detection when it needs to find a face again, and uses Metal-backed Core Image to warp and blend the result. The menu offers correction strength, correction range, and occlusion protection. A build with only the gaze model pair uses Apple Vision for eye localization.

## Build

Use an Apple Silicon Mac with macOS 14 or later and the Xcode Command Line Tools.

```sh
sh macapp/build.sh dist-local
"dist-local/Eye Contact.app/Contents/MacOS/EyeContact" --menu-smoke-test
```

The repository contains the application source and build tools. To enable correction, supply compatible Core ML assets you are authorized to use. A source-only build opens the menu and reports the missing model when you enable correction.

```text
model-assets/
  encoder.mlpackage
  decoder.mlpackage
  frontend/face-detector.mlpackage
  frontend/landmarks-126.mlpackage
  frontend/nvidia-geometry.json
```

The two gaze packages are required. The three frontend files together enable NVIDIA-based perspective normalization and the experimental NVIDIA comparison mode. The application expects the tensor bindings in [EyeContactModel.swift](macapp/Sources/EyeContactModel.swift) and [NativeGazeFrontend.swift](macapp/Sources/NativeGazeFrontend.swift). The geometry schema is in [NativeGazeGeometry.swift](macapp/Sources/NativeGazeGeometry.swift).

```sh
EYECONTACT_MODELS_DIR=/path/to/model-assets sh macapp/build.sh dist-models
```

## Use

1. Install OBS Studio and start its virtual camera once to activate the extension. Then stop the virtual camera in OBS.
2. Move the model-equipped `Eye Contact.app` to Applications. Open it from the menu bar and enable **视线校正**. Grant camera access when macOS asks.
3. Select **OBS Virtual Camera** in your video conferencing app. The menu under **校正设置** includes strength, range, and occlusion protection.

The application also includes source for its own virtual camera. A build with the extension requires Apple Developer ID signing, provisioning, and a shared App Group. The build script lists the necessary environment variables. [Apple's camera extension guide](https://developer.apple.com/documentation/coremediaio/creating-a-camera-extension-with-core-media-i-o) · [OBS virtual camera help](https://obsproject.com/kb/virtual-camera-troubleshooting)

The running output can be checked from a second process without saving video. With the installed app publishing frames and macOS camera access granted to the process running the check, run:

```sh
"/Applications/Eye Contact.app/Contents/MacOS/EyeContact" --check-virtual-camera
```

## Offline replay

Use a directory containing 1280 × 720 sRGB PNG frames, named in the intended playback order. The command writes the corrected PNGs and emits one JSON record per frame. With all frontend assets available, replace `--optimized-sequence` with `--native-sequence` to run the experimental reconstruction on the same input.

```sh
"dist-models/Eye Contact.app/Contents/MacOS/EyeContact" \
  --optimized-sequence /path/to/png-frames /path/to/output-frames
```

To compare the three paths, compile the benchmark and use the same sequence for each run. The benchmark warms the pipeline, then emits per-frame wall time, process CPU time, and correction status. It excludes camera capture, file encoding, and conferencing software.

```sh
mkdir -p .build
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos14.0 \
  $(find macapp/Sources -name '*.swift' ! -name main.swift) \
  scripts/benchmark_flows.swift -o .build/benchmark-flows
for mode in vision nvidia optimized optimized nvidia vision; do
  .build/benchmark-flows /path/to/png-frames \
    "dist-models/Eye Contact.app/Contents/Resources" "$mode"
done
```

In a 52-frame 720p replay on an M5 Mac, the optimized pipeline corrected all 44 unobstructed frames and left eight deliberately occluded frames untouched. Against the Windows Broadcast 2.3.0 output, mean eye-region RGB error fell from 2.50 to 1.18 intensity levels on stationary frames and from 2.39 to 1.55 during synthetic fast motion, compared with the Vision-based path. In one six-run comparison on the same machine, median processing time was 34.6 ms per frame with the optimized path, 36.2 ms with the experimental NVIDIA path, and 41.5 ms with the Vision-based path. These timings cover processing through rendering. Camera capture, conferencing latency, and whole-system power were outside this benchmark.

## License

You may use, study, modify, and share the project for noncommercial purposes. Commercial use requires prior written permission from the copyright holder, norbertm2050. This license covers the project source and documentation. NVIDIA models and assets carry their own terms. [License](LICENSE)
