#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source env.sh
swiftc -parse-as-library Tests/WebKit.swift -o build/webkit
build/bench normal 1920 > Tests/Logs/webkit-server.log 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
for i in {1..100}; do
  if grep -q '"t":"ready"' Tests/Logs/webkit-server.log; then break; fi
  kill -0 "$server" || break
  sleep .1
done
grep -q '"t":"ready"' Tests/Logs/webkit-server.log
build/webkit 2>&1 | tee Tests/Logs/webkit.log
