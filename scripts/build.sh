#!/usr/bin/env bash
#
# Builds DepthCam with SwiftPM and wraps it in build/DepthCam.app.
#
#   scripts/build.sh            release build
#   scripts/build.sh --debug    debug build
#
# Environment:
#   CODESIGN_IDENTITY   signing identity (default "-", ad hoc). Signing with a stable identity, such as an
#                       "Apple Development" certificate, keeps the camera permission across rebuilds.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
configuration=release
for argument in "$@"; do
    case "$argument" in
        --debug) configuration=debug ;;
        --release) configuration=release ;;
        -h|--help) sed -n '2,12p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) echo "build: unknown option $argument" >&2; exit 2 ;;
    esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "build: DepthCam builds on macOS only" >&2
    exit 1
fi
if [[ "$(uname -m)" != "arm64" ]]; then
    echo "build: DepthCam needs an Apple silicon Mac" >&2
    exit 1
fi
if ! xcrun --find swift >/dev/null 2>&1; then
    echo "build: no Swift toolchain; install Xcode 16 or later, or run: xcode-select --install" >&2
    exit 1
fi

echo "build: swift build -c $configuration"
swift build -c "$configuration" --package-path "$repo" --arch arm64
binary="$(swift build -c "$configuration" --package-path "$repo" --arch arm64 --show-bin-path)/DepthCam"

app="$repo/build/DepthCam.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/DepthCam"
cp "$repo/Support/Info.plist" "$app/Contents/Info.plist"
printf 'APPL????' > "$app/Contents/PkgInfo"

identity="${CODESIGN_IDENTITY:--}"
codesign --force --sign "$identity" --timestamp=none "$app" >/dev/null
echo "build: $app"
