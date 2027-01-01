#!/usr/bin/env bash
set -euo pipefail

# Shared with test.sh so workspace checks see the same bridge as the binary.
host_arch() {
  case "$(uname -s)/$(uname -m)" in
    Darwin/arm64) echo arm64 ;;
    Darwin/x86_64) echo x86_64 ;;
    Linux/x86_64) echo linux-x86_64 ;;
    Linux/aarch64|Linux/arm64) echo linux-aarch64 ;;
    Linux/armv7*) echo linux-armv7-neon ;;
    *) echo "Unsupported host: $(uname -sm)" >&2; return 1 ;;
  esac
}

stage_bridge() {
  local target=$1 bridge=deps/iroh_bridge vendor=libs/net/vendor/iroh
  local archive=libtelesthetic_iroh.a header=telesthetic_iroh.h
  case "$target" in
    arm64|x86_64) target=macos-$target ;;
  esac
  if [[ ! -f "$bridge/lib/$target/$archive" ]]; then
    ./scripts/build-iroh-bridge.sh "$target"
  fi
  mkdir -p "$vendor/lib" "$vendor/include"
  if ! cmp -s "$bridge/lib/$target/$archive" "$vendor/lib/$archive"; then
    cp "$bridge/lib/$target/$archive" "$vendor/lib/$archive"
  fi
  if ! cmp -s "$bridge/include/$header" "$vendor/include/$header"; then
    cp "$bridge/include/$header" "$vendor/include/$header"
  fi
}

usage() {
  echo 'Usage: ./scripts/build.sh [--dev|--release] [--arch VALUE|--arch=VALUE] [--bundle|--no-bundle] [--unsigned]'
  echo 'Architectures: arm64, x86_64, universal, linux-x86_64, linux-aarch64, linux-armv7-neon'
}

build_slice() {
  local slice=$1 compiler=./.toolchain/blood
  local args=(build telesthetic.main "$profile" -o ".build/stage/telesthetic-$slice")
  case "$slice" in
    arm64) if [[ $host != arm64 ]]; then args+=(--target aarch64-apple-darwin); fi ;;
    x86_64) if [[ $host != x86_64 ]]; then args+=(--target x86_64-apple-darwin); fi ;;
    linux-aarch64) ;;
    linux-armv7-neon)
      if [[ -n ${BLOOD_ARMV7_BIN:-} ]]; then
        compiler=$BLOOD_ARMV7_BIN
      elif [[ -x ./.toolchain/blood-armv7-neon ]]; then
        compiler=./.toolchain/blood-armv7-neon
      fi
      args+=(--target linux-armv7 --cpu cortex-a9) ;;
  esac
  if [[ ! -f $compiler || ! -x $compiler ]]; then
    local installer=./scripts/install-toolchain.sh
    if [[ $slice == linux-armv7-neon ]]; then installer+=" linux-armv7-neon"; fi
    echo "Blood compiler missing or not executable: $compiler. Run $installer" >&2
    return 1
  fi
  stage_bridge "$slice"
  if [[ $slice == linux-aarch64 ]]; then
    BLOOD_CPU="${BLOOD_CPU:-generic}" "$compiler" "${args[@]}"
  else
    "$compiler" "${args[@]}"
  fi
}

make_bundle() {
  local app=.build/Telesthetic.app staged_app=.build/stage/Telesthetic.app identity=-
  local version=${VERSION:-0.1.7} build_version=${BUILD_VERSION:-7}
  if [[ ! $version =~ ^[0-9]+(\.[0-9]+){0,2}$ || ! $build_version =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
    echo 'VERSION and BUILD_VERSION must contain one to three numeric components' >&2
    return 1
  fi
  # Never publish Blood output directly here. Its .publish.lock breaks signing.
  rm -rf "$staged_app"
  mkdir -p "$staged_app/Contents/MacOS"
  install -m 0755 .build/telesthetic "$staged_app/Contents/MacOS/telesthetic"
  sed -e "s/@VERSION@/$version/g" -e "s/@BUILD_VERSION@/$build_version/g" \
    packaging/macos/Info.plist.in > "$staged_app/Contents/Info.plist"
  plutil -lint "$staged_app/Contents/Info.plist"
  rm -rf "$app"
  mv "$staged_app" "$app"
  if [[ $unsigned == no ]]; then identity=${TELESTHETIC_CODESIGN_ID:--}; fi
  local signing=(--force --deep --sign "$identity")
  if [[ $identity != - ]]; then signing+=(--options runtime --entitlements packaging/macos/entitlements.plist); fi
  codesign "${signing[@]}" "$app"
  codesign --verify --deep --strict "$app"
  echo "Assembled $app"
}

main() {
  cd "$(dirname "$0")/.."
  local profile=--release arch='' bundle=auto unsigned=no host other
  while (($#)); do
    case "$1" in
      --dev|--release) profile=$1 ;;
      --arch) [[ $# -ge 2 && -n $2 ]] || { usage >&2; return 2; }
              arch=$2; shift ;;
      --arch=) usage >&2; return 2 ;;
      --arch=*) arch=${1#--arch=} ;;
      --bundle) bundle=yes ;;
      --no-bundle) bundle=no ;;
      --unsigned) unsigned=yes ;;
      -h|--help) usage; return 0 ;;
      *) usage >&2; return 2 ;;
    esac
    shift
  done
  host=$(host_arch)
  arch=${arch:-$host}
  case "$host/$arch" in
    arm64/arm64|arm64/x86_64|arm64/universal|x86_64/arm64|x86_64/x86_64|x86_64/universal)
      if [[ $bundle == auto ]]; then bundle=yes; fi ;;
    linux-x86_64/linux-x86_64|linux-aarch64/linux-aarch64|linux-*/linux-armv7-neon)
      if [[ $bundle == yes ]]; then echo '--bundle requires macOS' >&2; return 2; fi ;;
    *) echo "Unsupported architecture $arch on $host" >&2; return 2 ;;
  esac

  mkdir -p .build/stage
  local staged=.build/stage/telesthetic-$arch binary=.build/telesthetic
  if [[ $arch == universal ]]; then
    other=arm64
    if [[ $host == arm64 ]]; then other=x86_64; fi
    build_slice "$other"
    build_slice "$host"
    lipo -create ".build/stage/telesthetic-$other" ".build/stage/telesthetic-$host" -output "$staged"
  else
    build_slice "$arch"
  fi

  local description
  description=$(file "$staged")
  echo "$description"
  case "$arch" in
    linux-x86_64) [[ $description == *ELF*64-bit*x86-64* ]] ;;
    linux-aarch64) [[ $description == *ELF*64-bit*aarch64* ]] ;;
    linux-armv7-neon) [[ $description == *ELF*32-bit*ARM* ]] ;;
    *)
      lipo -info "$staged"
      if [[ $arch == universal ]]; then
        lipo "$staged" -verify_arch arm64 && lipo "$staged" -verify_arch x86_64
      else
        lipo "$staged" -verify_arch "$arch"
      fi ;;
  esac || { echo "Expected $arch binary" >&2; return 1; }

  install -m 0755 "$staged" "$binary"
  if [[ $bundle == yes ]]; then make_bundle; fi
  printf '%s (%d bytes)\n' "$binary" "$(wc -c < "$binary")"
  if [[ $arch != linux-* ]]; then
    otool -L "$binary"
  elif command -v readelf >/dev/null; then
    readelf -d "$binary"
  elif [[ $arch == "$host" ]] && command -v ldd >/dev/null; then
    ldd "$binary" || echo 'No dynamic linkage reported'
  else
    echo "Install readelf to inspect $arch linkage" >&2
  fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
