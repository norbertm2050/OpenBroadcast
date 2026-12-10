# OpenBroadcast for macOS

[中文说明](README.zh-CN.md)

OpenBroadcast is an Apple Silicon menu-bar app that corrects eye contact locally for video calls. Version 0.4.7 includes four Core ML models and the calibration data. It needs no model download, Python, or account.

## Install

- **Requirements:** Apple Silicon and macOS 14 or later.
- [Download the macOS app](https://github.com/norbertm2050/OpenBroadcast/releases/download/v0.4.7/OpenBroadcast-macOS-arm64.zip) or [view the 0.4.7 release and checksums](https://github.com/norbertm2050/OpenBroadcast/releases/tag/v0.4.7). Download the app ZIP, not GitHub's generated source archive.
- Extract it, move **Eye Contact.app** to Applications, and grant camera access when prompted. The app is ad-hoc signed and is not Apple-notarized. If macOS blocks the first launch, review [Apple's guidance](https://support.apple.com/en-us/102445) and decide whether to approve this specific verified app.
- To use it in calls, select the same enabled virtual camera in Eye Contact and your conferencing app. This release uses **OBS Virtual Camera** or **GhaustCam**. If using OBS, enable the extension once, stop OBS's own virtual-camera output, then quit OBS. Do not uninstall it; it does not need to run in the background.

[Step-by-step installation and verification](INSTALL-MAC.en.md)

**Copy for your agent:** “Follow [INSTALL-MAC.en.md](https://github.com/norbertm2050/OpenBroadcast/blob/main/INSTALL-MAC.en.md) on this Mac. Verify the pinned release, reuse a working virtual camera, and ask before replacing an app, adding a dependency, or accessing the camera. Report the local readback and the conferencing preview separately.”

## What’s in 0.4.7

- In live capture, the pipeline keeps only the newest waiting frame and checks freshness before inference and output. Pacing uses the camera's media clock.
- Eye visibility is evaluated separately for each eye, and correction fades back in after sustained reliable tracking. The pipeline does not reuse eye placement from an old frame.
- The menu offers continuous center crop, capture-resolution requests of 480p, 720p, and 1080p, and a local virtual-camera readback test. The selected input request does not determine the output resolution.

## Build from source

On an Apple Silicon Mac with the Xcode Command Line Tools:

```sh
EYECONTACT_INCLUDE_MODELS=0 sh macapp/build.sh dist-local
"dist-local/Eye Contact.app/Contents/MacOS/EyeContact" --menu-smoke-test
```

The source checkout does not include model assets. Use the release above for the bundled-model app. To build with authorized local models, set `EYECONTACT_INCLUDE_MODELS=1` and `EYECONTACT_MODELS_DIR` to a directory containing `encoder.mlpackage`, `decoder.mlpackage`, `frontend/face-detector.mlpackage`, `frontend/landmarks-126.mlpackage`, and `frontend/nvidia-geometry.json`. The source for the built-in camera extension is present but is not enabled in the current distributed app.

[License](LICENSE). The project source license does not grant rights to third-party model assets.
