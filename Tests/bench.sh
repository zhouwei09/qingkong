#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source env.sh
build_link -tags bench
swiftc -O -D BENCH "${bridge[@]}" Sources/Media.swift Tests/Bench.swift "${libs[@]}" \
  -framework ScreenCaptureKit -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreImage \
  -o build/bench
