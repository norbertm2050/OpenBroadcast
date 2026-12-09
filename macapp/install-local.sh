#!/bin/sh
set -eu

project=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
app=${1:-"$project/dist/Eye Contact.app"}
if [ "$#" -gt 0 ]; then shift; fi
installed='/Applications/Eye Contact.app'
stage=$(mktemp -d '/Applications/.eyecontact-install.XXXXXXXX')
trap 'find "$stage" -depth -delete' EXIT

/usr/bin/ditto "$app" "$stage/Eye Contact.app"
codesign --verify --deep --strict "$stage/Eye Contact.app"

backup=''
if [ -e "$installed" ]; then
    mkdir -p "$project/.lab"
    backup=$(mktemp -d "$project/.lab/installed-eyecontact.XXXXXXXX")
    xcrun swift - "$installed" <<'SWIFT'
import AppKit
import Foundation

let path = CommandLine.arguments[1]
let running = NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.path == path }
for app in running where !app.terminate() { exit(1) }
let deadline = Date().addingTimeInterval(8)
while running.contains(where: { !$0.isTerminated }) && Date() < deadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
}
if running.contains(where: { !$0.isTerminated }) { exit(1) }
SWIFT
    mv "$installed" "$backup/Eye Contact.app"
fi

if ! mv "$stage/Eye Contact.app" "$installed" || ! open "$installed" --args --enable-correction "$@"; then
    if [ -e "$installed" ]; then mv "$installed" "$stage/failed.app"; fi
    if [ -n "$backup" ]; then
        mv "$backup/Eye Contact.app" "$installed"
        open "$installed" --args --enable-correction
    fi
    exit 1
fi

/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$installed/Contents/Info.plist"
if [ -n "$backup" ]; then printf 'Previous version saved at %s\n' "$backup/Eye Contact.app"; fi
