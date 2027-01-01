#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source ./scripts/build.sh

echo '==> [1/7] Checking source line limits'
count=0
max_lines=0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
find libs src cmd deps/iroh_bridge/src -type f \
  \( -name '*.blood' -o -name '*.c' -o -name '*.m' -o -name '*.rs' \) -print0 > "$tmp/sources"
while IFS= read -r -d '' path; do
  lines=$(awk "END {print NR+0}" "$path")
  count=$((count + 1))
  if ((lines > max_lines)); then max_lines=$lines; fi
  if ((lines > 750)); then
    echo "$path exceeds 750 lines ($lines)" >&2
    exit 1
  fi
done < "$tmp/sources"
echo "Checked $count source files (maximum $max_lines lines)"

echo '==> [2/7] Checking shell scripts and macOS plists'
for script in scripts/*.sh; do bash -n "$script"; done
host=$(host_arch)
if [[ $host != linux-* ]]; then
  plutil -lint packaging/macos/Info.plist.in packaging/macos/io.telesthetic.agent.plist
fi

echo '==> [3/7] Testing the Iroh bridge'
(
  cd deps/iroh_bridge
  export CARGO_TARGET_DIR="$PWD/target"
  if command -v cargo-gc >/dev/null; then
    cargo gc test --locked
  else
    cargo test --locked
  fi
)

echo '==> [4/7] Staging the host bridge and running Blood check, test and lint'
stage_bridge "$host"
./.toolchain/blood check
./.toolchain/blood test
./.toolchain/blood lint

echo '==> [5/7] Running native host tests with ASan and UBSan'
(
  cd libs/host
  common=(-Wall -Wextra -Werror -fsanitize=address,undefined -Iinclude -o "$tmp/test_host")
  if [[ $host == linux-* ]]; then
    "${CC:-cc}" -std=c11 -D_GNU_SOURCE -D_FILE_OFFSET_BITS=64 -pthread "${common[@]}" -Ilinux \
      linux/tests/test_linux_host.c linux/{host,input,display,audio_sensor,share,ui,bt_kvm,bt_dbus}_linux.c \
      -lm -lpthread -ldl
  else
    clang -fobjc-arc -DTELE_TEST_WITH_ONBOARDING "${common[@]}" -Imac \
      mac/tests/test_mac_host.m mac/{host,input,display,viewer,audio_sensor,share,canvas,onboarding_views,onboarding,ui,bt_kvm}_mac.m \
      -framework Foundation -framework AppKit -framework CoreGraphics -framework CoreFoundation \
      -framework CoreVideo -framework CoreMedia -framework ScreenCaptureKit -framework VideoToolbox \
      -framework Metal -framework QuartzCore -framework CoreAudio -framework AudioToolbox \
      -framework IOKit -framework ApplicationServices -framework IOBluetooth -framework CoreBluetooth -lm -lpthread
  fi
  "$tmp/test_host"
)

echo '==> [6/7] Building the development CLI'
./scripts/build.sh --dev --no-bundle

echo '==> [7/7] Running CLI smoke checks'
.build/telesthetic --version
.build/telesthetic doctor
.build/telesthetic daemon --home "$tmp/smoke" --headless --once --no-ble
