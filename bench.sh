#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
files=()
for f in Sources/*.swift; do
  [[ "$f" == "Sources/App.swift" ]] || files+=("$f")
done
swiftc -O ${SWIFTFLAGS:-} -swift-version 5 -target "$(uname -m)-apple-macosx14.2" -import-objc-header Sources/Atomics.h "${files[@]}" Bench/main.swift -o "$tmp/bench"
if [[ "${CHECK_LEAKS:-}" == 1 ]]; then
    leaks --atExit -- "$tmp/bench"
else
    "$tmp/bench"
fi
