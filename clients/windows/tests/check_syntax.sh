#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
WIN_DIR="$ROOT/clients/windows"
STUB_DIR="$WIN_DIR/tests/win_sdk_stubs"
CORE_INC="$ROOT/rust/qingkong-core/include"

echo "[check_syntax] Verifying Windows project structure..."
test -f "$WIN_DIR/CMakeLists.txt"
test -f "$WIN_DIR/docs/WDK_DRIVER_CONTRACT.md"
test -f "$CORE_INC/qingkong_core.h"

# Verify CMakeLists.txt references all .cpp sources in src/
for src in "$WIN_DIR"/src/*.cpp; do
    base="src/$(basename "$src")"
    if ! grep -Fq "$base" "$WIN_DIR/CMakeLists.txt"; then
        echo "ERROR: $base is missing from clients/windows/CMakeLists.txt" >&2
        exit 1
    fi
done

# Verify src/ never includes stub paths directly
if grep -rn "win_sdk_stubs" "$WIN_DIR/src"; then
    echo "ERROR: clients/windows/src must not reference win_sdk_stubs directly" >&2
    exit 1
fi

# Verify required Windows libraries are declared in CMakeLists.txt
for lib in d3d11 dxgi d3d12 ws2_32 mmdevapi ole32 user32 avrt qingkong_core; do
    if ! grep -Fq "$lib" "$WIN_DIR/CMakeLists.txt"; then
        echo "ERROR: library '$lib' missing from clients/windows/CMakeLists.txt" >&2
        exit 1
    fi
done

echo "[check_syntax] Running clang++ -std=c++20 -Wall -Wextra -Werror -fsyntax-only..."
CXX_BIN="${CXX:-clang++}"
for src in "$WIN_DIR"/src/*.cpp; do
    echo "  -> Checking $(basename "$src")"
    "$CXX_BIN" \
        -std=c++20 \
        -Wall -Wextra -Werror \
        -fsyntax-only \
        -I "$STUB_DIR" \
        -I "$CORE_INC" \
        -I "$WIN_DIR/src" \
        "$src"
done

echo "[check_syntax] PASS: All Windows C++20 sources and CMake/WDK contracts verified."
