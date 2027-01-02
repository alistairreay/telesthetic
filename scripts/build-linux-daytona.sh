#!/usr/bin/env bash
# Build Telesthetic in a persistent Daytona Linux sandbox.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SANDBOX_ID="${DAYTONA_SANDBOX_ID:-}"
REMOTE_DIR="${DAYTONA_REMOTE_DIR:-/work/telesthetic-blood}"
bootstrap=1 iroh=1 tests=1 pure=0 x86=1 arm=1

usage() {
  cat <<HELP
Usage: scripts/build-linux-daytona.sh [options]
Build both Linux targets and download executables to .build/ by default.

  --sandbox ID      Daytona sandbox ID (or set DAYTONA_SANDBOX_ID)
  --remote-dir DIR  Dedicated checkout (DAYTONA_REMOTE_DIR, default $REMOTE_DIR)
                    Sync replaces remote source directories in this checkout.
  --skip-bootstrap  Skip toolchain and apt checks
  --skip-iroh       Reuse remote bridge archives
  --skip-tests      Skip Cargo and Blood suites (ARM smoke checks still run)
  --pure-only       Only pure x86_64 tests and ARM smoke, no bridge or app
  --only-x86_64     Select native Linux only
  --only-armv7      Select ARMv7 NEON only
  -h, --help        Show this help

DAYTONA_CARGO_TARGET_DIR overrides the remote Cargo cache (/dev/shm or /tmp).
HELP
}

die() { echo "build-linux-daytona.sh: $*" >&2; exit 2; }
while (($#)); do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --sandbox|--remote-dir)
      [[ -n ${2:-} && $2 != -* ]] || die "$1 needs a value"
      if [[ $1 == --sandbox ]]; then SANDBOX_ID=$2; else REMOTE_DIR=$2; fi
      shift ;;
    --skip-bootstrap) bootstrap=0 ;;
    --skip-iroh) iroh=0 ;;
    --skip-tests) tests=0 ;;
    --pure-only) pure=1 iroh=0 ;;
    --only-x86_64) arm=0 ;;
    --only-armv7) x86=0 ;;
    *) die "unknown option $1 (see --help)" ;;
  esac
  shift
done
((x86 || arm)) || die "choose only one target filter"
[[ -n $SANDBOX_ID ]] || die "pass --sandbox ID or set DAYTONA_SANDBOX_ID"
[[ $REMOTE_DIR == /* && /$REMOTE_DIR/ != */../* ]] || die "use an absolute checkout path without .."
command -v daytona >/dev/null || die "daytona CLI required"
info=$(daytona sandbox get "$SANDBOX_ID" --output json)
status=$(printf '%s\n' "$info" | tr ',' '\n' | sed -nE 's/.*"(status|state)"[[:space:]]*:[[:space:]]*"([^"]+)".*/\2/p' | tr '[:upper:]' '[:lower:]')
case "${status%%$'\n'*}" in
  paused) daytona sandbox resume "$SANDBOX_ID" ;;
  stopped) daytona sandbox start "$SANDBOX_ID" ;;
esac

remote() {
  daytona sandbox exec "$SANDBOX_ID" --shell --timeout 2h --env "REMOTE_DIR=$REMOTE_DIR" \
    --env "DAYTONA_CARGO_TARGET_DIR=${DAYTONA_CARGO_TARGET_DIR:-}" -- "$@"
}

if ((bootstrap)); then
  remote bash -s <<'BOOTSTRAP'
set -euo pipefail
export PATH="/usr/local/cargo/bin:$PATH"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
install_blood() {
  local dest="/opt/blood-0.0.28-$1" url="https://github.com/$2/blood/releases/download/$3/$4" sha=$5
  if [[ ! -x $dest/blood || ! -f $dest/.$sha ]] ||
     ! (cd "$dest" && sha256sum -c ".$sha" >/dev/null); then
    curl -fsSL --retry 3 "$url" -o "$tmp/blood.tar.gz"
    printf '%s  %s\n' "$sha" "$tmp/blood.tar.gz" | sha256sum -c -
    mkdir -p "$dest"
    tar -xzpf "$tmp/blood.tar.gz" -C "$dest"
    chmod go-w "$dest"
    (cd "$dest" && sha256sum blood > ".$sha")
  fi
  "$dest/blood" --version
}
install_blood linux-x86_64 anomalyco v0.0.28 blood-0.0.28-linux-x86_64.tar.gz \
  6722f48ec0407017595c0539682077132385607710f1657e3766884a6483365b
install_blood armv7-neon alistairreay v0.0.28-linux-armv7-neon blood-0.0.28-armv7-neon-cross-linux-x86_64.tar.gz \
  6251f925ae6bb2057d868fa4941bc1cbe50ca300af85d74e1164b612f5ecf2aa

if ! dpkg --print-foreign-architectures | grep -Fxq armhf; then
  dpkg --add-architecture armhf
fi
packages=(libdbus-1-dev:amd64 libdbus-1-dev:armhf)
for pkg in "${packages[@]}"; do
  if [[ $(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true) != 'install ok installed' ]]; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
    break
  fi
done
rustup target add x86_64-unknown-linux-gnu armv7-unknown-linux-gnueabihf

# Leave FPU selection to Blood's --cpu cortex-a9.
for cc in clang-23 clang-22 clang-21 clang; do
  command -v "$cc" >/dev/null || continue
  major=$("$cc" -dumpversion | cut -d. -f1)
  ld=lld-$major
  if ! command -v "ld.$ld" >/dev/null; then
    command -v ld.lld >/dev/null && [[ $(ld.lld --version) == "LLD $major."* ]] || continue
    ld=lld
  fi
  gcc=$(dirname "$(arm-linux-gnueabihf-gcc -print-libgcc-file-name)")
  cat > "$tmp/wrapper" <<WRAPPER
#!/usr/bin/env bash
exec $cc -Qunused-arguments -U_TIME_BITS --target=armv7-unknown-linux-gnueabihf --gcc-toolchain=/usr \\
  -B$gcc -L$gcc -B/usr/arm-linux-gnueabihf/lib -L/usr/arm-linux-gnueabihf/lib \\
  -B/usr/lib/arm-linux-gnueabihf -L/usr/lib/arm-linux-gnueabihf \\
  -isystem /usr/arm-linux-gnueabihf/include -fuse-ld=$ld "\$@"
WRAPPER
  break
done
[[ -s $tmp/wrapper ]] || { echo "Need Clang and matching LLD" >&2; exit 1; }
wrapper=/usr/local/bin/armv7-plain-clang
if [[ ! -x $wrapper ]] || ! cmp -s "$tmp/wrapper" "$wrapper"; then
  install -m 755 "$tmp/wrapper" "$wrapper"
fi
BOOTSTRAP
fi

cd "$ROOT"
export COPYFILE_DISABLE=1
options=(--exclude=target --exclude=deps/iroh_bridge/lib --exclude=libs/net/vendor/iroh/lib
         --exclude=.DS_Store --exclude='*.o' --exclude='*.a')
for flag in --no-xattrs --no-mac-metadata; do
  if tar "$flag" -cf /dev/null workspace.blood 2>/dev/null; then options+=("$flag"); fi
done
echo "Syncing to $SANDBOX_ID:$REMOTE_DIR"
tar "${options[@]}" -czf - workspace.blood deps/iroh_bridge libs src cmd scripts | remote '
  set -eu
  mkdir -p "$REMOTE_DIR"
  cd -P "$REMOTE_DIR"
  case "$PWD" in /*/*) ;; *) echo "Unsafe checkout directory" >&2; exit 1 ;; esac
  test ! -L deps && test ! -L deps/iroh_bridge || exit 1
  rm -rf libs src cmd scripts deps/iroh_bridge/src deps/iroh_bridge/include
  tar -xzf -
'

remote bash -s -- "$x86" "$arm" "$iroh" "$tests" "$pure" <<'BUILD'
set -euo pipefail
x86=$1 arm=$2 iroh=$3 tests=$4 pure=$5
cd "$REMOTE_DIR"
export PATH="/usr/local/cargo/bin:$PATH"
native=/opt/blood-0.0.28-linux-x86_64/blood
cross=/opt/blood-0.0.28-armv7-neon/blood
bridge=$REMOTE_DIR/deps/iroh_bridge
archive=libtelesthetic_iroh.a
vendor=$REMOTE_DIR/libs/net/vendor/iroh
out=$REMOTE_DIR/.build
tmp=$(mktemp -d)
cleanup() {
  rm -rf "$tmp"
  if [[ -f $bridge/lib/linux-x86_64/$archive ]]; then
    mkdir -p "$vendor/lib"
    cp "$bridge/lib/linux-x86_64/$archive" "$vendor/lib/$archive"
  fi
}
trap cleanup EXIT
verify_arm() {
  arm-linux-gnueabihf-readelf -h "$1" | tee "$tmp/header"
  grep -Eq 'Class: +ELF32' "$tmp/header"
  grep -Eq 'Machine: +ARM' "$tmp/header"
  grep -q 'Version5 EABI' "$tmp/header"
  arm-linux-gnueabihf-readelf -A "$1" | tee "$tmp/attrs"
  grep -Eq 'Tag_FP_arch: VFPv3$' "$tmp/attrs"
  grep -q 'Tag_Advanced_SIMD_arch: NEONv1' "$tmp/attrs"
  grep -q 'Tag_ABI_VFP_args: VFP registers' "$tmp/attrs"
  if [[ $2 == binary ]]; then
    grep -qi 'Tag_CPU_name: "cortex-a9"' "$tmp/attrs"
    grep -q 'hard-float ABI' "$tmp/header"
  fi
}
build_bridge() {
  local target=$1 dir=$2 nm=$3 lib="lib/$2/$archive" member
  "${cargo_cmd[@]}" build --release --locked --target "$target"
  mkdir -p "lib/$dir"
  cp "$CARGO_TARGET_DIR/$target/release/$archive" "$lib"
  printf '%s (%d bytes)\n' "$lib" "$(wc -c < "$lib")"
  "$nm" -g --defined-only "$lib" | awk '$NF ~ /^tele_iroh_/ {print $NF}' | sort -u > "$tmp/actual"
  diff -u "$tmp/expected" "$tmp/actual"
  if [[ $dir == linux-armv7-neon ]]; then
    member=$(arm-linux-gnueabihf-ar t "$lib" | awk '/^telesthetic_iroh.*\.o$/ && !found {print; found=1}')
    [[ -n $member ]]
    arm-linux-gnueabihf-ar p "$lib" "$member" > "$tmp/bridge.o"
    verify_arm "$tmp/bridge.o" object
  fi
}

if ((iroh)); then (
  cd "$bridge"
  export CARGO_TARGET_DIR="${DAYTONA_CARGO_TARGET_DIR:-/dev/shm/telesthetic-iroh-target}"
  if [[ -z $DAYTONA_CARGO_TARGET_DIR ]] && { [[ ! -w /dev/shm ]] ||
      ! df -Pk /dev/shm | awk 'NR==2 {ok=($4>=2097152)} END {exit !ok}'; }; then
    export CARGO_TARGET_DIR=/tmp/telesthetic-iroh-target
  fi
  cargo_cmd=(cargo)
  if command -v cargo-gc >/dev/null; then cargo_cmd+=(gc); fi
  sed -nE 's/^[a-z0-9_]+ (tele_iroh_[a-z_]+)\(.*/\1/p' include/telesthetic_iroh.h | sort -u > "$tmp/expected"
  [[ $(wc -l < "$tmp/expected") -eq 17 ]]
  if ((x86)); then
    if ((tests)); then "${cargo_cmd[@]}" test --locked; fi
    build_bridge x86_64-unknown-linux-gnu linux-x86_64 nm
  fi
  if ((arm)); then
    export CARGO_TARGET_ARMV7_UNKNOWN_LINUX_GNUEABIHF_LINKER=arm-linux-gnueabihf-gcc
    export CC_armv7_unknown_linux_gnueabihf=arm-linux-gnueabihf-gcc
    export AR_armv7_unknown_linux_gnueabihf=arm-linux-gnueabihf-ar
    export PKG_CONFIG_ALLOW_CROSS=1 PKG_CONFIG_LIBDIR=/usr/lib/arm-linux-gnueabihf/pkgconfig:/usr/share/pkgconfig
    export RUSTFLAGS="-C target-cpu=cortex-a9 -C target-feature=+neon"
    build_bridge armv7-unknown-linux-gnueabihf linux-armv7-neon arm-linux-gnueabihf-nm
  fi
); fi

unset BLOOD_STD_STORE BLOOD_CPU BLOOD_CC BLOOD_DIRECT_LD
if ((!pure)); then
  mkdir -p "$vendor/include" "$vendor/lib" "$out"
  cp "$bridge/include/telesthetic_iroh.h" "$vendor/include/"
fi
if ((x86)); then
  export BLOOD_DB=/tmp/tele-blood-daytona-x86_64
  if ((pure)); then
    if ((tests)); then "$native" test tele_proto tele_layout tele_spatial tele_stream tele_share; fi
  else
    cp "$bridge/lib/linux-x86_64/$archive" "$vendor/lib/"
    "$native" check
    if ((tests)); then "$native" test; fi
    "$native" build telesthetic.main --release --opt 3 -o "$out/telesthetic-linux-x86_64"
    file "$out/telesthetic-linux-x86_64" | tee "$tmp/file"
    grep -Eq 'ELF 64-bit.*x86-64' "$tmp/file"
  fi
fi
if ((arm)); then
  export BLOOD_CC=/usr/local/bin/armv7-plain-clang BLOOD_DB=/tmp/tele-blood-daytona-armv7
  flags=(--target linux-armv7 --cpu cortex-a9 --release --opt 3)
  qemu=(timeout -k 2s 10s qemu-arm -cpu cortex-a9 -L /)
  if ((!pure)); then cp "$bridge/lib/linux-armv7-neon/$archive" "$vendor/lib/"; fi
  (
    mkdir -p "$tmp/tele-armv7-smoke"
    cd "$tmp/tele-armv7-smoke"
    cp -R "$REMOTE_DIR"/libs/{proto,spatial,stream} .
    mkdir app
    cat > workspace.blood <<'WORKSPACE'
Workspace {
    toolchain: "0.0.28"
    members: ["proto", "spatial", "stream", "app"]
}
WORKSPACE
    cat > app/package.blood <<'PACKAGE'
Package {
    name: "smoke"
    entry: "smoke.main"
    caps: [.Stdio]
    deps: [
        Dep { name: "tele_proto" }
        Dep { name: "tele_spatial" }
        Dep { name: "tele_stream" }
    ]
}
PACKAGE
    cat > app/main.blood <<'MAIN'
namespace smoke

priv fn println(s: str) needs { std.sys.Stdio } {
    try { std.sys.Stdio.write_out("${s}\n")? } catch { _ => {} }
}

pub fn main() -> u8 needs { std.sys.Stdio } {
    let msg = tele_proto.Datagram.new(42u32, 123456789u64, .PointerMotion { dx: -17i32, dy: 29i32, seq_dup: 2u8 })
    let encoded = try { tele_proto.encode_datagram(msg)? } catch { _ => return 1u8 }
    let decoded = try { tele_proto.decode_datagram(encoded)? } catch { _ => return 2u8 }
    if decoded != msg { return 3u8 }

    let chirp = tele_spatial.generate_chirp(0u32, 48000u32, 10u32, 0.8f32)
    let rx = Vec.filled<f32>(1200u64, 0.0f32)
    for i in 0u64..chirp.len() { rx[320u64 + i] = chirp[i] }
    let det = tele_spatial.matched_filter_detect(rx, chirp)
    if !det.valid || det.sample_index < 319.0 || det.sample_index > 321.0 { return 4u8 }

    let frame = Vec.filled<u8>(32u64 * 32u64 * 4u64, 0u8)
    for y in 0u64..32u64 {
        for x in 0u64..32u64 {
            let p = (y * 32u64 + x) * 4u64
            frame[p] = (x * 8u64).to_u8()
            frame[p + 1u64] = (y * 8u64).to_u8()
            frame[p + 2u64] = ((x ^ y) * 4u64).to_u8()
            frame[p + 3u64] = 255u8
        }
    }
    let enc = tele_stream.TileEncoder.new()
    let dec = tele_stream.TileDecoder.new()
    let coded = match enc.encode_frame(frame, 32u32, 32u32, true) {
        .Ok(f) => f,
        .Err(_) => return 5u8,
    }
    let out = match dec.decode_frame(coded.bytes) {
        .Ok(buf) => buf,
        .Err(_) => return 6u8,
    }
    if out.len() != frame.len() { return 7u8 }
    for i in 0u64..frame.len() { if out[i] != frame[i] { return 8u8 } }

    let enc_len = encoded.len()
    let lag = det.sample_index
    let tiles = coded.total_tiles
    let coded_len = coded.bytes.len()
    println("OK: tele_armv7_smoke proto=${enc_len}B spatial_lag=${lag} stream_tiles=${tiles} coded=${coded_len}B")
    0u8
}
MAIN
    BLOOD_DB="$tmp/smoke-db" "$cross" build smoke.main "${flags[@]}" -o "$PWD/smoke.bin"
    verify_arm "$PWD/smoke.bin" binary
    "${qemu[@]}" "$PWD/smoke.bin"
  )
  if ((!pure)); then
    app=$out/telesthetic-linux-armv7-neon
    "$cross" build telesthetic.main "${flags[@]}" -o "$app"
    file "$app"
    verify_arm "$app" binary
    "${qemu[@]}" "$app" --help || "${qemu[@]}" "$app" --version || "${qemu[@]}" "$app"
  fi
fi
BUILD

fetch() {
  local dest="$ROOT/.build/$1"
  daytona sandbox cp "$SANDBOX_ID:$REMOTE_DIR/.build/$1" "$dest"
  chmod +x "$dest"
  ls -lh "$dest"
  if command -v shasum >/dev/null; then shasum -a 256 "$dest"; else sha256sum "$dest"; fi
}
if ((!pure)); then
  mkdir -p "$ROOT/.build"
  if ((x86)); then fetch telesthetic-linux-x86_64; fi
  if ((arm)); then fetch telesthetic-linux-armv7-neon; fi
fi
