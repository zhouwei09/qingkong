#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
BUNDLE_DIR="$BUILD_DIR/QingKongAudio.driver"
CONTENTS_DIR="$BUNDLE_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"

mkdir -p "$MACOS_DIR"

echo "[HAL] Building QingKongAudio.driver..."
clang -std=c11 -O2 -Wall -Wextra -Werror \
    -arch arm64 -arch x86_64 \
    -bundle \
    -fvisibility=hidden \
    -I"$ROOT_DIR/hal-audio/src" \
    "$ROOT_DIR/hal-audio/src/asrc.c" \
    "$ROOT_DIR/hal-audio/src/QingKongAudioPlugin.c" \
    -framework CoreAudio \
    -framework CoreFoundation \
    -o "$MACOS_DIR/QingKongAudio"

cp "$ROOT_DIR/hal-audio/Info.plist" "$CONTENTS_DIR/Info.plist"
plutil -lint "$CONTENTS_DIR/Info.plist"

echo "[HAL] Signing QingKongAudio.driver..."
codesign --force --sign - --timestamp=none "$BUNDLE_DIR"
codesign --verify --deep --strict --verbose=2 "$BUNDLE_DIR"

echo "[HAL] Building hal_host_test..."
clang -std=c11 -O2 -Wall -Wextra -Werror \
    "$ROOT_DIR/hal-audio/tests/hal_host_test.c" \
    -framework CoreAudio \
    -framework CoreFoundation \
    -o "$BUILD_DIR/hal_host_test"

echo "[HAL] Build complete:"
echo "  Driver: $BUNDLE_DIR"
echo "  Test:   $BUILD_DIR/hal_host_test"
