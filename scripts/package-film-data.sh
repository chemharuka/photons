#!/bin/bash
# macOS host tool, including when the build destination is an iPad.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
unset SDKROOT MACOSX_DEPLOYMENT_TARGET IPHONEOS_DEPLOYMENT_TARGET SWIFT_EXEC
xcrun --sdk macosx swiftc -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
    "$root/Sources/PhotonsCore/FilmResourcePack.swift" "$root/scripts/film-pack/main.swift" -o "$tmp/film-pack"
"$tmp/film-pack" "$1" "$2" "$root/Sources/PhotonsCore/FilmData"
