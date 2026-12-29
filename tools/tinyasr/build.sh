#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
src="${TINYASR_SOURCE:-/tmp/tinyasr-poc/tinyasr}"
out="$PWD/../../macApp/build/tinyasr"
export CARGO_NET_OFFLINE=true
export MACOSX_DEPLOYMENT_TARGET=15.0
mkdir -p "$out"
# Work on a copy. Sparse checkouts must never fetch missing objects or write a lockfile upstream.
work="$(mktemp -d "$out/source.XXXXXX")"
trap 'rm -rf "$work"' EXIT
cp -R "$src"/{Cargo.toml,src,include,LICENSE,LICENSE-EXCEPTION.md,README.md} "$work/"
cargo build --manifest-path "$work/Cargo.toml" --target-dir "$out/rust" --target aarch64-apple-darwin \
    --release --features c-api --offline
flags=(--scratch-path "$out/swift" --disable-automatic-resolution --arch arm64 -c release
    -Xcc "-I$src/include" -Xlinker "-L$out/rust/aarch64-apple-darwin/release")
swift build "${flags[@]}"
bin="$(swift build "${flags[@]}" --show-bin-path)/tinyasr"
test "$(lipo -archs "$bin")" = arm64
install -m 755 "$bin" "$out/tinyasr"
echo "$out/tinyasr"
if [[ "${1:-}" == test ]]; then swift test "${flags[@]}"; fi
