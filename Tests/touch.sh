#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/touch/tmp Tests/Logs/touch
TMPDIR=build/touch/tmp/ swiftc -module-cache-path build/touch/modules Sources/Control.swift Tests/touch.swift -o build/touch/validation
build/touch/validation 2>&1 | tee Tests/Logs/touch/swift.log
node Tests/touch.cjs
