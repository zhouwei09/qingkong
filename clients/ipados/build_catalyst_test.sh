#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
IPADOS_DIR="$ROOT/clients/ipados"
CORE_INC="$ROOT/rust/qingkong-core/include"
CORE_LIB="$ROOT/rust/qingkong-core/target/release/libqingkong_core.a"
BRIDGE_INC="$IPADOS_DIR/Sources/CQingKongCore/include"

SDK_PATH="$(xcrun --show-sdk-path --sdk macosx)"
IOS_FRAMEWORKS="$SDK_PATH/System/iOSSupport/System/Library/Frameworks"
IOS_USR_INC="$SDK_PATH/System/iOSSupport/usr/include"
IOS_USR_LIB="$SDK_PATH/System/iOSSupport/usr/lib"

TMP_DIR="$(mktemp -d /tmp/qk_ipados_test.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== [1/2] Mac Catalyst (arm64-apple-ios18.0-macabi) Full Build + @main Unit Tests ==="
test -f "$CORE_INC/qingkong_core.h" || { echo "Missing $CORE_INC/qingkong_core.h" >&2; exit 1; }
test -d "$IOS_FRAMEWORKS" || { echo "Missing Catalyst frameworks at $IOS_FRAMEWORKS" >&2; exit 1; }

clang \
    -target arm64-apple-ios18.0-macabi \
    -isysroot "$SDK_PATH" \
    -I "$CORE_INC" \
    -Wall -Wextra -Werror \
    -c "$IPADOS_DIR/Tests/core_abi_stub.c" \
    -o "$TMP_DIR/core_abi_stub.o"

SWIFT_SOURCES=(
    "$IPADOS_DIR/Sources/CoreFFI/CoreSession.swift"
    "$IPADOS_DIR/Sources/Decoder/VideoToolboxDecoder.swift"
    "$IPADOS_DIR/Sources/Renderer/MetalViewportView.swift"
    "$IPADOS_DIR/Sources/Input/TouchPencilInputHandler.swift"
    "$IPADOS_DIR/Sources/Audio/AudioEngineBridge.swift"
    "$IPADOS_DIR/Sources/App/QingKongiPadApp.swift"
    "$IPADOS_DIR/Tests/iPadClientTests.swift"
)

swiftc \
    -parse-as-library \
    -DQINGKONG_TEST_RUNNER \
    -target arm64-apple-ios18.0-macabi \
    -sdk "$SDK_PATH" \
    -F "$IOS_FRAMEWORKS" \
    -I "$IOS_USR_INC" \
    -I "$BRIDGE_INC" \
    -I "$CORE_INC" \
    -L "$IOS_USR_LIB" \
    -L "$IOS_FRAMEWORKS" \
    -framework UIKit \
    -framework SwiftUI \
    -framework Metal \
    -framework MetalKit \
    -framework VideoToolbox \
    -framework AVFoundation \
    -framework CoreMedia \
    -framework CoreVideo \
    -framework CoreHaptics \
    -framework GameController \
    -framework Network \
    "${SWIFT_SOURCES[@]}" \
    "$TMP_DIR/core_abi_stub.o" \
    -o "$TMP_DIR/iPadClientTests_catalyst"

echo "Running Catalyst test binary..."
"$TMP_DIR/iPadClientTests_catalyst"

echo ""
echo "=== [2/2] arm64-apple-darwin Real libqingkong_core.a FFI Loopback Integration Test ==="
test -f "$CORE_LIB" || { echo "Missing real Rust static lib at $CORE_LIB" >&2; exit 1; }

swiftc \
    -parse-as-library \
    -target arm64-apple-macosx15.0 \
    -sdk "$SDK_PATH" \
    -I "$BRIDGE_INC" \
    -I "$CORE_INC" \
    "$IPADOS_DIR/Sources/CoreFFI/CoreSession.swift" \
    "$IPADOS_DIR/Tests/DarwinFFIIntegrationTest.swift" \
    "$CORE_LIB" \
    -framework Foundation \
    -framework Security \
    -framework SystemConfiguration \
    -lc++ \
    -o "$TMP_DIR/DarwinFFIIntegrationTest"

echo "Running Darwin real libqingkong_core.a FFI loopback test..."
"$TMP_DIR/DarwinFFIIntegrationTest"

echo ""
echo "PASS: Milestone 2B (iPadOS Catalyst Build+Tests + Darwin Real libqingkong_core.a FFI) ALL GREEN."
