#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test -f Signing/leaf.sha1
previous="$1"
current='轻控.app'
policy(){ codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => //p'; }
hash(){ codesign -d --verbose=4 "$1" 2>&1 | sed -n 's/^CDHash=//p'; }
a="$(policy "$previous")"
b="$(policy "$current")"
test -n "$a" && test "$a" = "$b" || exit 1
test "$(hash "$previous")" != "$(hash "$current")"
expected=$(tr '[:upper:]' '[:lower:]' <Signing/leaf.sha1)
[[ "$a" == *"certificate leaf = H\"$expected\""* ]]
codesign --verify --strict --deep -R "=$a" "$current"
codesign --verify --strict --deep -R "=$b" "$previous"
printf 'PASS old code: %s\nPASS new code: %s\nMATCH %s\n' "$(hash "$previous")" "$(hash "$current")" "$a"
