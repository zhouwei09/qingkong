#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source env.sh
mkdir -p Tests/Logs/link
clang -c Tests/stub.c -o build/linktmp/stub.o
prepare_link
(cd build/link; export TMPDIR="$PWD/../linktmp"; go test -mod=vendor -race -count=1 -ldflags="-extldflags=$PWD/../linktmp/stub.o" -v .) 2>&1 | tee Tests/Logs/link/race.log
swiftc Sources/Availability.swift Tests/lifecycle.swift -o build/lifecycle
build/lifecycle | tee Tests/Logs/lifecycle.log
bash Tests/touch.sh
