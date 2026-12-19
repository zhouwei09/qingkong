#!/bin/bash
set -euo pipefail
swiftc Signing/KeychainKey.swift -o build/keychain-key
clang -fobjc-arc -framework Foundation -framework Security Signing/Sign.m -o build/sign-local
python3 Signing/sign.py "$1"
