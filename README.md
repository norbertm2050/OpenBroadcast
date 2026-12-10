# OpenBroadcast for Apple Silicon

[Download from GitHub Releases](https://github.com/norbertm2050/OpenBroadcast/releases) · [macOS 0.4.7 source preview](https://github.com/norbertm2050/OpenBroadcast/tree/preview/macos-0.4.7)

OpenBroadcast is a macOS menu-bar app for offline eye contact correction in video calls. It sends 720p video to an OBS virtual camera or a separately signed Core Media I/O camera extension. In a model-equipped build, correction uses the NVIDIA Broadcast Eye Contact encoder and decoder.

The Mac pipeline can use the matching NVIDIA face detector, 126-point face landmarks, and 3D perspective normalization. Tracking can locate the next frame while the current frame is being corrected. The app replaces older waiting frames, uses Metal-backed Core Image to warp and blend, and reopens capture once if the input stalls. The late-frame correction cutoff measures time spent in the application so a camera's own delivery latency does not disable correction. The menu offers correction strength, range, occlusion protection and centered zoom. A build with only the gaze model pair uses Apple Vision for eye localization.

## Install

**Apple Silicon, macOS 14+.** On [GitHub Releases](https://github.com/norbertm2050/OpenBroadcast/releases), choose `OpenBroadcast-macOS-arm64.zip` under **Assets**, not GitHub's automatically generated “Source code” ZIP. Unzip it, move **Eye Contact.app** to Applications, and approve camera access when prompted.

**Check the release notes first.** The currently public **0.4.1** download is a passthrough build with optional local model import. For eye correction without a separate model setup, choose a published release that explicitly says all four models are bundled; a source preview is not an installer. To use the current build in calls, first enable **OBS Virtual Camera** or **GhaustCam** and select that device in both apps. OBS need not run in the background. A build with our own signed camera extension will explicitly say so. For ad-hoc builds, see [Apple's app launch guidance](https://support.apple.com/en-us/102445).

### Copy for your AI agent

```text
Install OpenBroadcast on this Apple Silicon Mac (macOS 14+) from https://github.com/norbertm2050/OpenBroadcast/releases. Use only a Release asset named OpenBroadcast-macOS-arm64.zip whose notes explicitly confirm the bundled models; don't use the Source code ZIP. If no such published release is available, stop and tell me. Verify the ZIP with the release's SHA256SUMS.txt, extract it, and put Eye Contact.app in /Applications. Ask before replacing an existing copy or installing any dependency. Let me approve macOS prompts myself. Do not bypass Gatekeeper or silently install OBS or GhaustCam. If this build requires one of those extensions and neither is enabled, tell me before claiming the camera is ready.
```

## Build

Use an Apple Silicon Mac with macOS 14 or later and the Xcode Command Line Tools.

```sh
sh macapp/build.sh dist-local
"dist-local/Eye Contact.app/Contents/MacOS/EyeContact" --menu-smoke-test
```

The repository contains the application source and build tools. This source checkout and the 0.4.1 download contain no NVIDIA models or calibration data. Supply the following files at runtime or include them in a local build.

```text
model-assets/
  encoder.mlpackage
  decoder.mlpackage
  frontend/face-detector.mlpackage
  frontend/landmarks-126.mlpackage
  frontend/nvidia-geometry.json
```

The two gaze packages are required for correction. The three frontend files together enable NVIDIA-based perspective normalization. The application expects the tensor bindings in [EyeContactModel.swift](macapp/Sources/EyeContactModel.swift) and [NativeGazeFrontend.swift](macapp/Sources/NativeGazeFrontend.swift). The geometry schema is in [NativeGazeGeometry.swift](macapp/Sources/NativeGazeGeometry.swift).

```sh
EYECONTACT_MODELS_DIR=/path/to/model-assets sh macapp/build.sh dist-models
```

## Use

1. Activate an available camera extension. Choose **OBS Virtual Camera** or **GhaustCam** in Eye Contact under **设备设置 → 虚拟摄像头** and in the video conferencing app.
2. Use **视线校正** to start correction or **设备设置 → 启动原画面** to test passthrough. Grant camera access when macOS asks.
3. Use **校正设置** to adjust correction. Use **设备设置 → 居中裁切** to change framing. **复制运行诊断** copies rates, drops, and processing timing without recording video. **测试虚拟摄像头** reads the camera output for five seconds and reports the sample rate when you next open the menu.

For OBS, activate its camera once from OBS Studio, stop the output in OBS, and quit OBS. For GhaustCam, install it from the Mac App Store, enable its camera extension, and leave its own video producer stopped. Eye Contact writes directly to the chosen extension. GhaustCam expects 1080p output. Eye Contact performs that scaling only at output.

The application also includes source for its own virtual camera. A build with this extension requires Apple Developer ID signing, provisioning, and a shared App Group. The build script lists the necessary environment variables. [Apple's camera extension guide](https://developer.apple.com/documentation/coremediaio/creating-a-camera-extension-with-core-media-i-o) · [OBS virtual camera help](https://obsproject.com/kb/virtual-camera-troubleshooting) · [GhaustCam](https://apps.apple.com/us/app/ghaust-cam/id6786411384?mt=12)

The running output can be checked from a second process without saving video. With the installed app publishing frames and macOS camera access granted to the process running the check, run:

```sh
"/Applications/Eye Contact.app/Contents/MacOS/EyeContact" --check-virtual-camera
```

## Offline replay

Use a directory containing 1280 × 720 sRGB PNG frames, named in the intended playback order. The command writes the corrected PNGs and emits one JSON record per frame. With all frontend assets available, replace `--optimized-sequence` with `--native-sequence` to run the reference reconstruction offline on the same input.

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

In a 52-frame 720p replay on an M5 Mac, the optimized pipeline corrected all 44 unobstructed frames and left eight deliberately occluded frames untouched. Against the Windows Broadcast 2.3.0 output, mean eye-region RGB error fell from 2.50 to 1.18 intensity levels on stationary frames and from 2.39 to 1.55 during synthetic fast motion, compared with the Vision-based path. In a six-run serial replay comparison on the same machine with v0.3.0, median processing time was 34.6 ms per frame with the optimized path, 36.2 ms with the experimental NVIDIA path, and 41.5 ms with the Vision-based path. This benchmark excludes live scheduling and conferencing latency.

## License

You may use, study, modify, and share the project for noncommercial purposes. Commercial use requires prior written permission from the copyright holder, norbertm2050. This license covers the project source and documentation. NVIDIA models and assets carry their own terms. [License](LICENSE)
