#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
bridge="$ROOT/deps/iroh_bridge"
host=$(rustc -vV | awk '/^host:/ {print $2}')
case "${1:-$host}" in
  macos-arm64|macos-aarch64|aarch64-apple-darwin)
    RUST_TARGET=aarch64-apple-darwin
    dir=macos-arm64
    export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}" ;;
  macos-x86_64|macos-amd64|x86_64-apple-darwin)
    RUST_TARGET=x86_64-apple-darwin
    dir=macos-x86_64
    export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}" ;;
  linux-x86_64|linux-amd64|x86_64-unknown-linux-gnu)
    RUST_TARGET=x86_64-unknown-linux-gnu
    dir=linux-x86_64 ;;
  linux-aarch64|linux-arm64|aarch64-unknown-linux-gnu)
    RUST_TARGET=aarch64-unknown-linux-gnu
    dir=linux-aarch64
    export RUSTFLAGS="${RUSTFLAGS:-} -C target-cpu=generic" ;;
  linux-armv7-neon|armv7-unknown-linux-gnueabihf)
    RUST_TARGET=armv7-unknown-linux-gnueabihf
    dir=linux-armv7-neon
    export RUSTFLAGS="${RUSTFLAGS:-} -C target-cpu=cortex-a9 -C target-feature=+neon" ;;
  *) echo "Unsupported target: ${1:-$host}" >&2; exit 2 ;;
esac

build=(cargo)
if command -v cargo-gc >/dev/null; then build+=(gc); fi
export CARGO_TARGET_DIR="$bridge/target"
"${build[@]}" build --release --manifest-path "$bridge/Cargo.toml" --target "$RUST_TARGET"
archive=libtelesthetic_iroh.a
out="$bridge/lib/$dir/$archive"
mkdir -p "$bridge/lib/$dir"
cp "$CARGO_TARGET_DIR/$RUST_TARGET/release/$archive" "$out"
if [[ "$RUST_TARGET" == "$host" ]]; then
  ln -sfn "$dir/$archive" "$bridge/lib/$archive"
fi
printf '%s (%d bytes)\n' "$out" "$(wc -c < "$out")"
