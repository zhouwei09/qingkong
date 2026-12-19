#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
source env.sh

echo "[1/5] Building Rust shared kernel (rust/qingkong-core)..."
(cd rust/qingkong-core && cargo build --release --offline)

echo "[2/5] Building Go/WebRTC compatibility archive (link.a)..."
build_link

echo "[3/5] Building CoreAudio HAL driver (hal-audio)..."
bash hal-audio/build_hal.sh

stage=$(mktemp -d "$PWD/build/release.XXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/轻控.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources" build/AppIcon.iconset
cp Sources/Info.plist "$app/Info.plist"
swift Sources/Icon.swift
for size in 16 32 128 256 512; do
  sips -s format png -z "$size" "$size" build/Icon.png --out "build/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
  sips -s format png -z "$((size*2))" "$((size*2))" build/Icon.png --out "build/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns build/AppIcon.iconset -o "$app/Resources/AppIcon.icns"
cp Vendor/Notices.txt "$app/Resources/"

echo "[4/5] Compiling 轻控.app..."
rust_lib="rust/qingkong-core/target/release/libqingkong_core.a"
mac_frameworks=(
  -framework ScreenCaptureKit
  -framework VideoToolbox
  -framework CoreAudio
  -framework AudioToolbox
  -framework CoreMedia
  -framework CoreVideo
  -framework IOKit
  -framework AppKit
  -framework CoreGraphics
  -framework CoreImage
)
swiftc -O "${bridge[@]}" \
  Sources/{Availability,Control,DisplayTopology,AudioBridge,NativeSession,Media,Main}.swift \
  "${libs[@]}" "$rust_lib" -liconv -lm "${mac_frameworks[@]}" \
  -o "$app/MacOS/QingKong"

echo "[5/5] Signing and verifying 轻控.app..."
bash Signing/sign.sh "$stage/轻控.app"
codesign --verify --deep --strict --verbose=2 "$stage/轻控.app"

cdhash() { codesign -d --verbose=4 "$1" 2>&1 | sed -n 's/^CDHash=//p'; }
prev_snapshot=""
if [[ -d 轻控.app ]]; then
  old_hash="$(cdhash "轻控.app" || true)"
  new_hash="$(cdhash "$stage/轻控.app" || true)"
  if [[ -n "$old_hash" && "$old_hash" != "$new_hash" ]]; then
    prev_snapshot="$PWD/build/prev_qingkong.app"
    rm -rf "$prev_snapshot"
    /usr/bin/rsync -a "轻控.app/" "$prev_snapshot/"
  fi
  # Keep existing processes on their original executable inode during an upgrade.
  /usr/bin/rsync -a --checksum --delay-updates "$stage/轻控.app/" "轻控.app/"
else
  mv "$stage/轻控.app" 轻控.app
fi

codesign --verify --deep --strict --verbose=2 "轻控.app"
expected_leaf=$(tr '[:upper:]' '[:lower:]' <Signing/leaf.sha1)
req_str=$(codesign -d -r- "轻控.app" 2>&1 | sed -n 's/^designated => //p')
if [[ "$req_str" != *"certificate leaf = H\"$expected_leaf\""* ]]; then
  echo "ERROR: Signing leaf mismatch! got: $req_str" >&2
  exit 1
fi
bundle_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "轻控.app/Contents/Info.plist")
if [[ "$bundle_id" != "local.zhou.qingkong" ]]; then
  echo "ERROR: CFBundleIdentifier mismatch! got: $bundle_id" >&2
  exit 1
fi
if [[ -n "$prev_snapshot" && -d "$prev_snapshot" ]]; then
  bash Tests/identity.sh "$prev_snapshot"
  rm -rf "$prev_snapshot"
else
  echo "PASS identity check: leaf=$expected_leaf bundle_id=$bundle_id"
fi
