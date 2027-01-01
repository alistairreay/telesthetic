#!/usr/bin/env bash
# Install SHA-256-verified Blood v0.0.28 toolchain for macOS arm64, Linux x86_64,
# and Linux armv7 NEON (alistairreay/blood v0.0.28-linux-armv7-neon).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BLOOD_VER="0.0.28"
MODE="${1:-host}" # host | linux-armv7-neon

HOST_OS="$(uname -s)"
HOST_ARCH="$(uname -m)"

verify_sha256() {
  local expected="$1"
  local file="$2"
  if command -v shasum >/dev/null 2>&1; then
    printf '%s  %s\n' "$expected" "$file" | shasum -a 256 -c - >/dev/null
  else
    printf '%s  %s\n' "$expected" "$file" | sha256sum -c - >/dev/null
  fi
}

mkdir -p "$ROOT/.toolchain"

if [[ "$MODE" == "linux-armv7-neon" ]]; then
  DEST="$ROOT/.toolchain/blood-${BLOOD_VER}-armv7-neon"
  TAR="blood-${BLOOD_VER}-armv7-neon-cross-linux-x86_64.tar.gz"
  URL="https://github.com/alistairreay/blood/releases/download/v${BLOOD_VER}-linux-armv7-neon/${TAR}"
  SHA="6251f925ae6bb2057d868fa4941bc1cbe50ca300af85d74e1164b612f5ecf2aa"
  if [[ -x "$DEST/blood" ]]; then
    echo "Blood armv7 NEON toolchain already installed at $DEST/blood"
    exit 0
  fi
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  curl -fsSL --retry 3 "$URL" -o "$TMP/$TAR"
  verify_sha256 "$SHA" "$TMP/$TAR"
  mkdir -p "$DEST"
  tar -xzpf "$TMP/$TAR" -C "$DEST"
  chmod go-w "$DEST"
  ln -sfn "$DEST/blood" "$ROOT/.toolchain/blood-armv7-neon"
  echo "Installed $DEST/blood"
  exit 0
fi

case "${HOST_OS}/${HOST_ARCH}" in
  Darwin/arm64)
    PLATFORM="macos-arm64"
    SHA="67037f4b13d6e8eacfd9f320dac2a02f9f6fe393263bed06d02ba281db2d9ee1"
    ;;
  Linux/x86_64)
    PLATFORM="linux-x86_64"
    SHA="6722f48ec0407017595c0539682077132385607710f1657e3766884a6483365b"
    ;;
  Linux/aarch64|Linux/arm64)
    PLATFORM="linux-arm64"
    SHA="657610f36a2c0b04148a651f2f1308f58ef304e11f2991a4b7e0ad2207db1bce"
    ;;
  *)
    echo "install-toolchain.sh: unsupported host ${HOST_OS}/${HOST_ARCH}" >&2
    exit 1
    ;;
esac

DEST="$ROOT/.toolchain/blood-${BLOOD_VER}-${PLATFORM}"
TAR="blood-${BLOOD_VER}-${PLATFORM}.tar.gz"
URL="https://github.com/anomalyco/blood/releases/download/v${BLOOD_VER}/${TAR}"

if [[ ! -x "$DEST/blood" ]]; then
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  curl -fsSL --retry 3 "$URL" -o "$TMP/$TAR"
  verify_sha256 "$SHA" "$TMP/$TAR"
  mkdir -p "$DEST"
  tar -xzpf "$TMP/$TAR" -C "$DEST"
  chmod go-w "$DEST"
fi

ln -sfn "$DEST/blood" "$ROOT/.toolchain/blood"
echo "Installed $DEST/blood ($("$ROOT/.toolchain/blood" --version))"
