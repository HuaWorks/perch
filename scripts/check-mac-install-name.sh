#!/bin/bash
# Exercise the real Launch Services relaunch with an isolated app, outside /Applications.
set -euo pipefail
cd "$(dirname "$0")/.."
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
stage=$(cd "$stage" && pwd -P)
old="$stage/Agent Daily Tools.app"
new="$stage/Perch.app"
mkdir -p "$old/Contents/MacOS" "$old/Contents/Resources"

cat > "$stage/main.swift" <<'SWIFT'
import AppKit
import UniformTypeIdentifiers

final class Probe: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            let url = Bundle.main.bundleURL
            let parent = url.deletingLastPathComponent()
            // Mirror startup before creating the panel or starting Sparkle.
            let relaunched = await LegacyInstallation.relaunchIfNeeded(applications: [parent])
            if url.lastPathComponent == "Perch.app" {
                let ws = NSWorkspace.shared
                func rendered(_ image: NSImage) -> Data? {
                    let sized = NSImage(size: NSSize(width: 64, height: 64))
                    sized.lockFocus()
                    image.draw(in: NSRect(x: 0, y: 0, width: 64, height: 64))
                    sized.unlockFocus()
                    return sized.tiffRepresentation
                }
                let icon = rendered(ws.icon(forFile: url.path))
                precondition(icon != nil && icon != rendered(ws.icon(for: .applicationBundle)),
                             "Finder still resolves a generic application icon")
            }
            let outcome = relaunched ? "migrated" : "started"
            let report = parent.appendingPathComponent(url.lastPathComponent + "." + outcome)
            try! url.path.write(to: report, atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }
}
let app = NSApplication.shared
let delegate = Probe()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
SWIFT
swiftc -swift-version 5 -module-cache-path build/module-cache macos/Sources/App/LegacyInstallation.swift "$stage/main.swift" -o "$old/Contents/MacOS/Probe"
cp macos/Info.plist "$old/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string "local.perch.migration-test.$(uuidgen)" "$old/Contents/Info.plist"
plutil -replace CFBundleExecutable -string Probe "$old/Contents/Info.plist"

wait_for() {
    for ((i=0; i<150; i++)); do
        [[ -f "$1" ]] && return
        sleep .1
    done
    echo "Missing migration result: $1" >&2
    return 1
}

# Start from the historical path with a generic icon, then simulate the
# in-place replacement that Sparkle delivers before the app is relaunched.
plutil -remove CFBundleIconFile "$old/Contents/Info.plist"
codesign --force --sign - "$old"

# A destination, even an empty directory, must never be replaced.
mkdir "$new"
open -n "$old"
wait_for "$old.started"
test -d "$old"
rmdir "$new"
cp shared/brand/perch.icns "$old/Contents/Resources/"
plutil -insert CFBundleIconFile -string perch.icns "$old/Contents/Info.plist"
codesign --force --sign - "$old"

# Launch Services must run the same bundle from its new path and retain its seal.
open -n "$old"
wait_for "$old.migrated"
wait_for "$new.started"
test ! -e "$old"
test "$(cat "$new.started")" = "$new"
codesign --verify --strict "$new"
echo "Existing destination preserved; legacy app relaunched as Perch.app with its branded icon and valid signature."
