# Eye Contact 0.4.7: install and verify on macOS

[中文安装手册](INSTALL-MAC.md)

**Requirements:** Apple Silicon, macOS 14 or later. The app bundles four models and calibration data. It does not need Python or a separate model download. Conference output uses a working OBS Virtual Camera or GhaustCam extension. The app is ad-hoc signed and is not Apple-notarized.

**For an agent:** Work through the sections in order and skip steps already completed. Get approval before replacing an existing app, adding OBS, accessing a camera, or opening a conferencing preview. Leave system approvals to the user. Do not join a meeting, save video or screenshots, remove quarantine attributes, disable macOS security, or install a dependency silently. Stop and report the exact step if the workstation has no authorized GUI or user available.

## 1. Check what is already installed

- In **Apple menu → About This Mac**, check that the Mac has an Apple chip and macOS 14 or later.
- Check Applications for Eye Contact, OBS, or GhaustCam. If Eye Contact is already working with an enabled virtual camera, reuse that camera. Do not replace an existing app without approval; do not downgrade or erase preferences.

## 2. Get and verify the app

Download the app ZIP and checksum from the [0.4.7 release](https://github.com/norbertm2050/OpenBroadcast/releases/tag/v0.4.7), not the generated source archive. The following command only downloads, checks, and extracts the files. It does not install or launch the app.

```sh
set -eu
work="$(mktemp -d "${TMPDIR:-/tmp}/openbroadcast-047.XXXXXXXX")"
cd "$work"
base='https://github.com/norbertm2050/OpenBroadcast/releases/download/v0.4.7'
curl -fLsS --proto '=https' --proto-redir '=https' -O "$base/OpenBroadcast-macOS-arm64.zip"
curl -fLsS --proto '=https' --proto-redir '=https' -O "$base/SHA256SUMS.txt"
shasum -a 256 -c SHA256SUMS.txt
printf '%s\n' '51099907b6cad7011ca7b47062e56e85ef1dd8d5a23990e810661795368a3711  OpenBroadcast-macOS-arm64.zip' | shasum -a 256 -c -
ditto -x -k OpenBroadcast-macOS-arm64.zip extracted
app="$work/extracted/Eye Contact.app"
codesign --verify --deep --strict "$app"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")" = '0.4.7'
for model in encoder decoder face-detector landmarks-126; do
  test -s "$app/Contents/Resources/$model.mlpackage/Manifest.json"
done
test -s "$app/Contents/Resources/nvidia-geometry.json"
printf 'Validated app: %s\n' "$app"
```

When authorized, move the validated app to Applications and open it there. If macOS reports that it cannot verify the developer, the user can consult [Apple's first-launch guidance](https://support.apple.com/en-us/102445) and decide whether to approve this app. Stop on integrity, malware, or administrator-policy errors. Check that the menu-bar item reports 0.4.7.

## 3. Enable OBS only if no working virtual camera exists

1. Ask the user before adding OBS. Download the **Apple Silicon / arm64** DMG from [the official OBS site](https://obsproject.com/download). Open it and move the intact OBS.app to Applications. Do not extract, modify, or re-sign its system extension.
2. Launch OBS. Do not set up streaming, recording, or physical sources. OBS does not need screen-recording or microphone permissions for this setup.
3. Let the user follow the extension prompt. On macOS 14, look in **System Settings → Privacy & Security**. On macOS 15 and later, start with **System Settings → General → Login Items & Extensions → Camera Extensions**; use the location shown by the system if it differs. See [OBS's official setup guide](https://obsproject.com/kb/virtual-camera-troubleshooting).
4. Quit and reopen OBS after approval. In **Controls**, click **Start Virtual Camera**. If it starts without an activation error, click **Stop Virtual Camera** and quit OBS. Leave OBS installed; it need not run in the background. If it cannot activate, report the error without weakening security or restarting the Mac without approval.

## 4. Verify output and correction separately

1. Select the enabled virtual camera in Eye Contact's device menu. With the user present and consenting, authorize camera access and start video passthrough.
2. Run the integrated virtual-camera test. Report the approximate five-second readback's frame count, resolution, and frame rate. OBS output should be 1280 × 720. A successful readback does not measure conference latency or prove gaze correction.
3. Stop readback before opening the local video preview in a conferencing app. Select the same virtual camera without joining a call. Ask the user to verify that the preview moves with them, then enable correction and check front-facing, turned, and tilted poses. If no one is available, report that live correction was not tested.

Report the installed version, verified ZIP hash, the virtual camera used, the local readback, what the user observed in the preview, and any pending permissions. Do not report untested checks as passed.
