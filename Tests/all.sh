#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source env.sh
bash Tests/unit.sh
bash Tests/bench.sh
build/bench cadence | tee Tests/Logs/cadence.log
if [[ ! -f build/Icon.png ]]; then swift Sources/Icon.swift; fi
bash Tests/preview.sh
bash Tests/webkit.sh
export TMPDIR="$PWD/build/linktmp"
STRESS=1 LOCAL_JITTER=1 node Tests/run.cjs normal 2732 20
node Tests/run.cjs normal 3840 20
node Tests/settings.cjs
