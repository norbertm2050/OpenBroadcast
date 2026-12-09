#!/bin/sh
set -eu

project=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
output=${1:-"$project/dist"}
mkdir -p "$output"
output=$(CDPATH='' cd -- "$output" && pwd)
bundle=${EYECONTACT_BUNDLE_ID:-local.nveye2mac.EyeContact}
identity=${EYECONTACT_SIGNING_IDENTITY:--}
case "$bundle" in *[!A-Za-z0-9.-]*|'') echo "Invalid bundle identifier" >&2; exit 2 ;; esac
app_name='Eye Contact.app'
archive_name='Eye Contact-macOS-arm64.zip'
if [ -e "$output/$app_name" ] || [ -e "$output/$archive_name" ]; then
    echo "Choose a new build directory or move the previous app and archive." >&2
    exit 2
fi

target=arm64-apple-macos14.0
scratch=$(mktemp -d "${TMPDIR:-/tmp}/eyecontact-build.XXXXXXXX")
# The scratch directory only contains files produced by this build.
trap 'find "$scratch" -depth -delete' EXIT
app="$scratch/$app_name"
archive="$scratch/$archive_name"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
cp "$project/macapp/Support/Info.plist" "$contents/Info.plist"
if [ -f "$project/LICENSE" ]; then cp "$project/LICENSE" "$contents/Resources/"; fi
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $bundle" "$contents/Info.plist"
xcrun swiftc -O -swift-version 5 -target "$target" "$project"/macapp/Sources/*.swift \
    -o "$contents/MacOS/EyeContact"

if [ "${EYECONTACT_INCLUDE_MODELS:-1}" = "1" ]; then
    assets=${EYECONTACT_MODELS_DIR:-"$project/models"}
    for name in encoder decoder frontend/face-detector frontend/landmarks-126; do
        package="$assets/$name.mlpackage"
        name=${name##*/}
        if [ ! -d "$package" ]; then continue; fi
        dest="$contents/Resources/$name.mlpackage"
        # Copy model entries explicitly to omit Finder metadata from the signed package.
        mkdir -p "$dest"
        cp "$package/Manifest.json" "$dest/"
        /usr/bin/ditto --norsrc --noextattr "$package/Data" "$dest/Data"
    done
    if [ -f "$assets/frontend/nvidia-geometry.json" ]; then
        cp "$assets/frontend/nvidia-geometry.json" "$contents/Resources/nvidia-geometry.json"
    fi
fi

icons="$scratch/EyeContact.iconset"
mkdir "$icons"
xcrun swift "$project/macapp/Support/make_icon.swift" "$icons/icon_512x512@2x.png"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$icons/icon_512x512@2x.png" --out "$icons/icon_${size}x${size}.png" >/dev/null
    if [ "$size" -lt 512 ]; then
        double=$((size * 2))
        sips -z "$double" "$double" "$icons/icon_512x512@2x.png" --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
    fi
done
iconutil -c icns "$icons" -o "$contents/Resources/EyeContact.icns"

extensionID="$bundle.camera-extension"
extension="$scratch/$extensionID.systemextension"
mkdir -p "$extension/Contents/MacOS"
cp "$project/macapp/Support/CameraExtension.plist" "$extension/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $extensionID" "$extension/Contents/Info.plist"
xcrun swiftc -O -swift-version 5 -target "$target" "$project/macapp/Sources/VirtualCamera.swift" \
    "$project/macapp/CameraExtension/main.swift" -o "$extension/Contents/MacOS/EyeContactCamera"

if [ "$identity" = "-" ]; then
    codesign --force --sign - --options runtime --entitlements "$project/macapp/Support/Camera.entitlements" "$app"
else
    : "${EYECONTACT_APP_GROUP:?Set the App Group approved by your Apple team}"
    : "${EYECONTACT_HOST_PROFILE:?Set the host app Developer ID provisioning profile path}"
    : "${EYECONTACT_CAMERA_PROFILE:?Set the camera extension Developer ID provisioning profile path}"
    case "$EYECONTACT_APP_GROUP" in *[!A-Za-z0-9.-]*|'') echo "Invalid app group" >&2; exit 2 ;; esac
    cp "$EYECONTACT_HOST_PROFILE" "$contents/embedded.provisionprofile"
    cp "$EYECONTACT_CAMERA_PROFILE" "$extension/Contents/embedded.provisionprofile"
    /usr/libexec/PlistBuddy -c "Set :CMIOExtension:CMIOExtensionMachServiceName $EYECONTACT_APP_GROUP.camera-extension" \
        "$extension/Contents/Info.plist"
    cp "$project/macapp/Support/Camera.entitlements" "$scratch/Host.entitlements"
    /usr/libexec/PlistBuddy -c "Add :com.apple.developer.system-extension.install bool true" "$scratch/Host.entitlements"
    plutil -create xml1 "$scratch/Extension.entitlements"
    /usr/libexec/PlistBuddy -c "Add :com.apple.security.app-sandbox bool true" "$scratch/Extension.entitlements"
    for entitlements in "$scratch/Host.entitlements" "$scratch/Extension.entitlements"; do
        /usr/libexec/PlistBuddy -c "Add :com.apple.security.application-groups array" \
            -c "Add :com.apple.security.application-groups:0 string $EYECONTACT_APP_GROUP" "$entitlements"
    done
    codesign --force --sign "$identity" --options runtime --timestamp \
        --entitlements "$scratch/Extension.entitlements" "$extension"
    mkdir -p "$contents/Library/SystemExtensions"
    mv "$extension" "$contents/Library/SystemExtensions/"
    /usr/libexec/PlistBuddy -c "Set :EmbeddedCameraExtension true" "$contents/Info.plist"
    codesign --force --sign "$identity" --options runtime --timestamp \
        --entitlements "$scratch/Host.entitlements" "$app"
fi

codesign --verify --deep --strict "$app"
/usr/bin/ditto -c -k --keepParent "$app" "$archive"
mv "$app" "$archive" "$output/"
printf '%s\n%s\n' "$output/$app_name" "$output/$archive_name"
