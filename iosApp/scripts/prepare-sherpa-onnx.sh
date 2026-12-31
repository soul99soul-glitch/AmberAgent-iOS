#!/usr/bin/env bash
# Run before xcodegen on a fresh checkout. Optionally pass a cached release ZIP.
set -euo pipefail
cd "$(dirname "$0")/.."
archive=sherpa-onnx-v2.0.4-ios-shared-onnxruntime-static.xcframework.zip
sha=0b32e79eb69e2bca443ec173a84045e91415293eb772abc64822097f0d5d5c15
destination=SherpaOnnxC.xcframework
if [[ -d "$destination" ]]; then
  for slice in ios-arm64 ios-arm64_x86_64-simulator; do
    test -f "$destination/$slice/SherpaOnnxC.framework/SherpaOnnxC"
  done
  exit 0
fi
stage="$(mktemp -d ./sherpa-stage.XXXXXX)"
trap 'rm -rf "$stage"' EXIT
zip="${1:-$stage/$archive}"
if [[ $# == 0 ]]; then
  curl --location --fail --output "$zip" "https://github.com/k2-fsa/sherpa-onnx/releases/download/xcframework/$archive"
fi
printf '%s  %s\n' "$sha" "$zip" | shasum -a 256 --check
ditto -x -k "$zip" "$stage"
mv "$stage/$destination" "$destination"
