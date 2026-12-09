# OpenBroadcast for Apple Silicon

**macOS 0.4.7 source preview (build 17).** This branch contains Swift source and build tools, not a downloadable 0.4.7 application. It does not replace the [existing releases](https://github.com/norbertm2050/OpenBroadcast/releases). No model weights, calibration data, video, or test images are included.

OpenBroadcast is a macOS menu-bar app that can send the camera image to a virtual camera. It runs locally. You can build and test the menu without any models. Passthrough requires a camera and a compatible virtual-camera endpoint; **eye contact correction additionally requires compatible Core ML models that you are authorized to use.**

## Build and check the preview

On an Apple Silicon Mac with macOS 14 or later and the Xcode Command Line Tools, use a new output directory:

```sh
EYECONTACT_INCLUDE_MODELS=0 sh macapp/build.sh dist-preview
app="dist-preview/Eye Contact.app"
codesign --verify --deep --strict "$app"
"$app/Contents/MacOS/EyeContact" --menu-smoke-test
```

The script writes an ad-hoc-signed app and a zip **locally**. The smoke test exercises the native menu and exits without starting capture. On a fresh model-free setup it reports `Eye Contact 0.4.7` and `local gaze models missing`. No installation is required. If you choose to open the app normally, start passthrough with **设备设置 → 启动原画面**. Passthrough does not redirect gaze.

## Changes since 0.4.1

- An occluded or unreliable eye is left untouched independently of the other eye. Returning eyes need two reliable observations before correction resumes. This reduces one-frame flashes during blinks, head rolls and partial occlusion; strong or uncertain poses can still pass through uncorrected.
- On the full tracking path, the app tolerates a small amount of missing context at the frame edge only when the eye regions and their blend margin remain visible. It does not reuse the last corrected eye after tracking loss.
- Camera pacing follows the media clock when available. Capture resolution can be requested at 480p, 720p or 1080p; diagnostics distinguish the request, the actual input frames and the virtual-camera output. What the camera delivers depends on the device and capture session.
- In controlled model-equipped offline checks, a 52-frame sample and a 74-frame synthetic roll/occlusion sample matched the comparison build's rendered RGB on all 126 frames. The preview applied correction on 47/52 and 66/74 frames, respectively. In a separate recovery test at 5 and 6 observations/second, it withheld correction on the first valid sample and restored it on the second. These are fixture-specific checks, not user acceptance rates, live frame rates, or promises about all head poses. Those inputs and third-party assets are not distributed here.

## Optional: bring your own models

Choose **添加本地模型…** to select a folder containing the gaze encoder and decoder. These must use the tensor bindings in [EyeContactModel.swift](macapp/Sources/EyeContactModel.swift). With just that pair, the app uses Apple Vision to locate the eyes. The additional detector, landmarks model and geometry are used together by the [full frontend](macapp/Sources/NativeGazeFrontend.swift); the geometry schema is defined in [NativeGazeGeometry.swift](macapp/Sources/NativeGazeGeometry.swift). The expected layout is:

```text
model-assets/
  encoder.mlpackage
  decoder.mlpackage
  frontend/face-detector.mlpackage
  frontend/landmarks-126.mlpackage
  frontend/nvidia-geometry.json
```

The build does not download these files. To run a model-equipped **local** offline replay, explicitly include authorized assets in a private build, then pass a directory of 1280 × 720 sRGB PNG frames in filename order and a new output directory:

```sh
EYECONTACT_INCLUDE_MODELS=1 EYECONTACT_MODELS_DIR=/path/to/model-assets \
  sh macapp/build.sh dist-local-models
"dist-local-models/Eye Contact.app/Contents/MacOS/EyeContact" \
  --optimized-sequence /path/to/png-frames /path/to/new-output
```

The command writes PNGs and reports timing and correction status for each frame. With the full frontend, `--native-sequence` runs the reference path. [The optional benchmark](scripts/benchmark_flows.swift) compares Vision, native and optimized paths on the same inputs. These offline measurements exclude physical capture, virtual-camera transport and the conferencing app.

## Virtual cameras and diagnostics

For **OBS Virtual Camera**, activate the virtual camera once in OBS Studio, stop its output and quit OBS before using Eye Contact as the producer. For **GhaustCam**, enable its camera extension and stop its own video producer first. Choose the same output under **设备设置 → 虚拟摄像头** and in the conferencing app. OBS output is 720p and GhaustCam output is 1080p, independently of camera input resolution. The provided source for the separate Eye Contact camera extension requires Developer ID signing, provisioning and a shared App Group to embed and activate; the default ad-hoc build does not install it.

**复制运行诊断** reports timing and dropped frames without recording video. **测试虚拟摄像头** checks the output when the app is already publishing. The preview's model-free build and menu check do not exercise a physical camera, these endpoints, or live correction.

## License

The [OpenBroadcast Noncommercial Source License](LICENSE) covers this project's source and documentation. Commercial use requires prior written permission from the copyright holder. No rights to third-party models, calibration data or assets are granted.
