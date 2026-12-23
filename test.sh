#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
files=()
for f in Sources/*.swift; do
  [[ "$f" == "Sources/App.swift" ]] || files+=("$f")
done
swiftc -O ${SWIFTFLAGS:-} -swift-version 5 -target "$(uname -m)-apple-macosx14.2" -import-objc-header Sources/Atomics.h "${files[@]}" Tests/main.swift -o "$tmp/tests"
"$tmp/tests"
