#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
echo "[VT-Bench] Compiling benchmarks/vt_4k120_bench.swift..."
swiftc -O -swift-version 5 -target arm64-apple-macos26.0 \
  benchmarks/vt_4k120_bench.swift \
  -framework Foundation -framework CoreVideo -framework CoreMedia \
  -framework VideoToolbox -framework IOSurface -framework Metal \
  -o build/vt_4k120_bench
echo "[VT-Bench] Running Apple M4 VideoToolbox 4K120 microbenchmark..."
./build/vt_4k120_bench | tee build/vt_4k120_latest.log
