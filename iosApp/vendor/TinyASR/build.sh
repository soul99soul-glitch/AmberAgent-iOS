#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export IPHONEOS_DEPLOYMENT_TARGET=26.0
if [[ $# == 0 ]]; then set -- aarch64-apple-ios aarch64-apple-ios-sim; fi
for arch in "$@"; do
  case "$arch" in
    aarch64-apple-ios|aarch64-apple-ios-sim) ;;
    *) echo "Unsupported iOS target: $arch" >&2; exit 2 ;;
  esac
  cargo build --frozen --release --target "$arch" --features c-api --target-dir target
done
