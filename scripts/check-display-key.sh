#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/module-cache
display=macos/Sources/Features/Display
swiftc -swift-version 5 -warnings-as-errors -module-cache-path build/module-cache \
    -import-objc-header "$display/LoginKeychain.h" "$display/DisplayKey.swift" \
    macos/Tests/DisplayKey/main.swift -o build/check-display-key
build/check-display-key
