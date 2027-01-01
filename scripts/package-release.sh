#!/usr/bin/env bash
# Package Telesthetic release archives and SHA256SUMS.txt from .build/.
# Usage: ./scripts/package-release.sh <version-tag> [out-dir]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

TAG="${1:-v0.1.0}"
OUT_DIR="${2:-.build/release/$TAG}"
mkdir -p "$OUT_DIR"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

hash_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1"
  else
    sha256sum "$1"
  fi
}

pack_tar() {
  local name="$1" src_dir="$2"
  COPYFILE_DISABLE=1 tar -C "$src_dir" -czf "$OUT_DIR/$name" .
  echo "Packed $OUT_DIR/$name ($(wc -c < "$OUT_DIR/$name") bytes)"
}

# 1. macOS Universal .app bundle
if [[ -d .build/Telesthetic.app ]]; then
  zip_out="$OUT_DIR/Telesthetic-${TAG}-macos-universal.zip"
  rm -f "$zip_out"
  if command -v ditto >/dev/null 2>&1; then
    ditto -c -k --sequesterRsrc --keepParent .build/Telesthetic.app "$zip_out"
  else
    (cd .build && zip -qr -y "$ROOT/$zip_out" Telesthetic.app)
  fi
  echo "Packed $zip_out ($(wc -c < "$zip_out") bytes)"
fi

# 2. macOS standalone CLI slices (arm64 & x86_64)
for arch in arm64 x86_64; do
  bin=".build/stage/telesthetic-${arch}"
  if [[ -x "$bin" ]]; then
    dir="$STAGE/macos-${arch}/telesthetic-${TAG}-macos-${arch}"
    mkdir -p "$dir"
    install -m 0755 "$bin" "$dir/telesthetic"
    cp README.md packaging/macos/io.telesthetic.agent.plist "$dir/"
    pack_tar "telesthetic-${TAG}-macos-${arch}.tar.gz" "$STAGE/macos-${arch}"
  fi
done

# 3. Linux targets (x86_64, aarch64 & armv7-neon)
for target in linux-x86_64 linux-aarch64 linux-armv7-neon; do
  bin=".build/telesthetic-${target}"
  [[ -x "$bin" ]] || bin=".build/stage/telesthetic-${target}"
  if [[ -x "$bin" ]]; then
    dir="$STAGE/${target}/telesthetic-${TAG}-${target}"
    mkdir -p "$dir"
    install -m 0755 "$bin" "$dir/telesthetic"
    cp README.md packaging/linux/telesthetic.service packaging/linux/telesthetic.desktop "$dir/"
    pack_tar "telesthetic-${TAG}-${target}.tar.gz" "$STAGE/${target}"
  fi
done

# 4. Deterministic SHA256SUMS.txt
(
  cd "$OUT_DIR"
  rm -f SHA256SUMS.txt
  shopt -s nullglob
  files=(*.zip *.tar.gz)
  if ((${#files[@]} == 0)); then
    echo "package-release.sh: no build artifacts found under .build/" >&2
    exit 1
  fi
  for f in $(printf '%s\n' "${files[@]}" | LC_ALL=C sort); do
    hash_file "$f" >> SHA256SUMS.txt
  done
)
cat "$OUT_DIR/SHA256SUMS.txt"
