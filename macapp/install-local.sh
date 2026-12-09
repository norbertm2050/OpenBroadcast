#!/bin/sh
set -eu
umask 077
project=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
read_key() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist"; }
check_only=0
if [ "${1:-}" = '--check-only' ]; then check_only=1; shift; fi
source_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$project/macapp/Support/Info.plist")
case "${1:-}" in ''|--*) app="$project/dist/v$source_version/Eye Contact.app" ;; *) app=$1; shift ;; esac
installed='/Applications/Eye Contact.app'
die() { printf '%s\n' "$*" >&2; exit 1; }
[ -d "$app" ] || die "No candidate at $app. Build the current version, or pass its explicit bundle path."
[ -x "$app/Contents/MacOS/EyeContact" ] && [ "$(read_key "$app" CFBundleExecutable)" = EyeContact ] || die "Not an Eye Contact bundle: $app"
codesign --verify --deep --strict "$app"
version=$(read_key "$app" CFBundleShortVersionString)
build=$(read_key "$app" CFBundleVersion)
# Compare numeric components (0.4.10 > 0.4.9); reject malformed or ambiguous
# metadata. A same-version rebuild must not decrease the build number.
ordered() {
    /usr/bin/awk -v a="$1" -v b="$2" -v olda="$3" -v oldb="$4" '
      function valid(s, v,n,i) {
        n=split(s,v,"[.]"); if(n<1 || n>4 || s !~ /^[0-9]/ || s !~ /[0-9]$/) return 0;
        for(i=1;i<=n;i++) if(v[i] !~ /^[0-9]+$/ || length(v[i])>8) return 0; return 1
      }
      function cmp(x,y, u,v,i) { split(x,u,"[.]"); split(y,v,"[.]");
        for(i=1;i<=4;i++) if(u[i]+0 != v[i]+0) return u[i]+0 > v[i]+0 ? 1 : -1; return 0 }
      BEGIN { if(!valid(a) || !valid(b) || !valid(olda) || !valid(oldb)) exit 1;
              c=cmp(a,olda); exit (c<0 || (c==0 && cmp(b,oldb)<0)) }'
}
preflight() {
    if [ -e "$installed" ]; then
        old_version=$(read_key "$installed" CFBundleShortVersionString)
        old_build=$(read_key "$installed" CFBundleVersion)
        [ "$(read_key "$installed" CFBundleIdentifier)" = "$(read_key "$app" CFBundleIdentifier)" ] ||
            die 'Refusing to replace an app with a different bundle ID.'
        ordered "$version" "$build" "$old_version" "$old_build" ||
            die "Refusing downgrade or invalid version: $old_version ($old_build) -> $version ($build)."
    else
        ordered "$version" "$build" 0 0 || die 'Invalid version/build.'
    fi
}
preflight
if [ "$check_only" = 1 ]; then printf 'Preflight OK: %s (%s) · %s\n' "$version" "$build" "$app"; exit 0; fi

lock='/Applications/.eyecontact-update.lock'
mkdir "$lock" || die "An update is already running, or its lock needs inspection: $lock"
stage=''
backup=''
armed=0
had_original=0
was_running=0
finish() {
    rc=$?
    trap - EXIT HUP INT TERM
    set +e
    preserve=0
    if [ "$armed" = 1 ] && { [ "$had_original" = 0 ] || [ -d "$stage/original.app" ]; }; then
        # Never rename a running new bundle underneath a live process.
        if [ -e "$installed" ]; then
            if "$stage/lifecycle" stop "$installed" && mv "$installed" "$stage/failed.app"; then :
            else preserve=1; fi
        fi
        if [ "$preserve" = 0 ] && [ "$had_original" = 1 ]; then
            if mv "$stage/original.app" "$installed"; then
                if [ "$was_running" = 1 ]; then
                    open "$installed" --args --enable-correction && "$stage/lifecycle" verify "$installed" ||
                        printf 'Previous bundle restored; restarting it could not be verified.\n' >&2
                fi
            else preserve=1; fi
        fi
        rc=1
    fi
    if [ "$preserve" = 1 ]; then
        printf 'Rollback incomplete; retained stage %s and backup %s. No forced termination was attempted.\n' "$stage" "$backup" >&2
    elif [ -n "$stage" ]; then find "$stage" -depth -delete; fi
    rmdir "$lock"
    exit "$rc"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM
preflight
stage=$(mktemp -d '/Applications/.eyecontact-install.XXXXXXXX')
/usr/bin/ditto "$app" "$stage/Eye Contact.app"
codesign --verify --deep --strict "$stage/Eye Contact.app"
cat > "$stage/lifecycle.swift" <<'SWIFT'
import AppKit
import Foundation
let action = CommandLine.arguments[1], target = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL.path
func matching() -> [NSRunningApplication] {
    NSWorkspace.shared.runningApplications.filter { !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == target }
}
func advanceRunLoop() { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
switch action {
case "running": exit(matching().isEmpty ? 1 : 0)
case "stop":
    let apps = matching()
    for app in apps where !app.terminate() { exit(1) }
    let end = ProcessInfo.processInfo.systemUptime + 10
    while !matching().isEmpty && ProcessInfo.processInfo.systemUptime < end { advanceRunLoop() }
    exit(matching().isEmpty ? 0 : 1)
case "verify":
    let end = ProcessInfo.processInfo.systemUptime + 12
    var first: (pid_t, TimeInterval)?
    while ProcessInfo.processInfo.systemUptime < end {
        let now = ProcessInfo.processInfo.systemUptime
        if let app = matching().first(where: { $0.isFinishedLaunching }) {
            if let previous = first, previous.0 == app.processIdentifier {
                if now - previous.1 >= 1.5 { print("Started PID \(previous.0)"); exit(0) }
            } else { first = (app.processIdentifier, now) }
        } else { first = nil }
        advanceRunLoop()
    }
    exit(1)
default: exit(2)
}
SWIFT
xcrun swiftc -swift-version 5 "$stage/lifecycle.swift" -o "$stage/lifecycle"
if [ -e "$installed" ]; then
    had_original=1
    mkdir -p "$project/.lab"
    backup=$(mktemp -d "$project/.lab/installed-eyecontact.XXXXXXXX")
    /usr/bin/ditto "$installed" "$backup/Eye Contact.app"
    codesign --verify --deep --strict "$backup/Eye Contact.app"
    if "$stage/lifecycle" running "$installed"; then was_running=1; fi
    "$stage/lifecycle" stop "$installed" || die 'Existing app did not stop; leaving the installed bundle in place.'
    armed=1
    mv "$installed" "$stage/original.app"
else
    armed=1
fi
mv "$stage/Eye Contact.app" "$installed"
open "$installed" --args --enable-correction "$@"
"$stage/lifecycle" verify "$installed" || die 'New app did not stay running after launch.'
armed=0
printf '%s (%s)\n' "$version" "$build"
if [ -n "$backup" ]; then printf 'Previous version saved at %s\n' "$backup/Eye Contact.app"; fi
