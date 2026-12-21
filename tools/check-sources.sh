#!/bin/bash
# Run from the repository root on Linux or macOS; no network or account required.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Link just the two SignKit utilities used by the loader so no Xcode project is needed.
swiftc -swift-version 5 -O -parse-as-library -whole-module-optimization -emit-object \
  -module-name SignKit -emit-module-path "$work/SignKit.swiftmodule" \
  Packages/SignKit/Sources/SignKit/Util/{Bytes,Version}.swift -o "$work/SignKit.o"
swiftc -swift-version 5 -O -parse-as-library -I "$work" "$work/SignKit.o" \
  App/Signer/Model/{Models,SourceFeed,SourceLoader}.swift tools/check-sources.swift -o "$work/check-sources"
"$work/check-sources"
