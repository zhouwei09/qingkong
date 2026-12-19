#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source env.sh
if [[ ! -f rust/qingkong-core/target/release/libqingkong_core.a ]]; then
  (cd rust/qingkong-core && cargo build --release --offline)
fi
if [[ ! -f build/link.a ]]; then
  build_link
fi
mkdir -p Tests/Logs
sed '/^@main @MainActor final class App/,$d' Sources/Main.swift >build/View.swift
swiftc "${bridge[@]}" \
  Sources/{Availability,Control,DisplayTopology,AudioBridge,NativeSession,Media}.swift \
  build/View.swift Tests/Preview.swift \
  "${libs[@]}" rust/qingkong-core/target/release/libqingkong_core.a -liconv -lm \
  -framework CoreAudio -framework AudioToolbox -framework ScreenCaptureKit -framework VideoToolbox -framework IOKit \
  -o build/preview
build/preview | tee Tests/Logs/preview.log
