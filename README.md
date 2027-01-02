# Telesthetic

Share a keyboard, pointer, clipboard and displays across Macs and Linux machines.

## Overview and philosophy

Each device owns its identity and pairs directly without an account. Telesthetic lives in the macOS menu bar or Linux system tray. Native OS shims handle input, capture and presentation.

The core is pure Blood. Blood packages depend only on the standard library and workspace code. Protocol, layout, spatial, streaming and sharing libraries declare `caps: []` so their logic can run deterministically without OS access. The only external integration is a Rust bridge for `iroh` and `iroh-ble-transport`, with Tokio as its runtime. See the [architecture](docs/ARCHITECTURE.md).

## Core features

- **Universal Control** moves keyboard and pointer control across shared display edges. Arrange displays manually and adjust the offset where the pointer crosses.
- **Sensors and ultrasonic auto-positioning** combine motion sensors and Bluetooth proximity with optional 18.5–21.5 kHz ranging. After a device settles, distance and direction estimates inform the layout.
- **Window Teleport and Away-from-Desk displays** stream one window into a native proxy or show a whole physical or virtual display. The TailRemote-inspired TailVision method adjusts bitrate, resolution and frame rate to content and network feedback.
- **Clipboard and native file drag-and-drop** sync text, HTML, RTF and PNG with privacy filtering. File transfers use paced chunks and SHA-256 verification.
- **Iroh + BLE zero-jitter transport** prioritises input datagrams over bulk transfers. Reliable QUIC streams carry control, clipboard and files. BLE provides a fallback for small input packets during Wi-Fi stalls. Zero jitter is a design goal.

## Supported targets

| Target | Build argument | Rust target |
| --- | --- | --- |
| macos-aarch64 | `--arch arm64` | `aarch64-apple-darwin` |
| macos-amd64 | `--arch x86_64` | `x86_64-apple-darwin` |
| linux-amd64 | `--arch linux-x86_64` | `x86_64-unknown-linux-gnu` |
| linux-armv7-neon | `--arch linux-armv7-neon` | `armv7-unknown-linux-gnueabihf` |

## Quick start and pairing

Install Rust with Cargo, Bash and a native C toolchain. Use Xcode Command Line Tools on macOS. Linux needs D-Bus development files, pkg-config and sanitizer runtimes for tests.

From the repository root on Apple Silicon or x86-64 Linux, run

```sh
./scripts/install-toolchain.sh
./scripts/build.sh --dev --no-bundle
export PATH="$PWD/.build:$PATH"
telesthetic --version
telesthetic doctor
```

The installer pins Blood 0.0.28. Intel Macs and native ARMv7 hosts need a compatible compiler supplied separately at `.toolchain/blood`.

### Session permissions

- **macOS** — Allow Accessibility for input control, Screen Recording for window and display capture, Bluetooth for BLE and Local Network for LAN discovery. Microphone access is optional for ultrasonic ranging.
- **Linux** — Run in the graphical user session with access to D-Bus and the Wayland or X11 socket. Grant access to the required evdev input devices and `/dev/uinput` for direct input. On Wayland, approve compositor or portal prompts for input and PipeWire capture.

For a touch-only tablet, run `telesthetic setup --receive-only --non-interactive` to save the role, or start with `telesthetic daemon --receive-only`. Receive-only keeps incoming control, sharing and spatial positioning enabled while disabling outbound edge crossings. Control-only declines incoming KVM. The default is bidirectional.

### Remote cursor feedback

Choose **Edge Indicator** in macOS Settings or run `telesthetic edge-indicator prism` to change the style while the daemon is running. Run `telesthetic edge-indicator` to see the current choice. The saved `edge_indicator_style` can be `bayer` (default), `filament`, `stipple`, `vernier`, `prism` or `off`. On Linux the overlay requires a Wayland compositor with `zwlr_layer_shell_v1`. X11 and other compositors retain the preference without showing a strip.

Use `telesthetic status --json` to inspect each peer’s last 64 matched heartbeat replies. The fields `rtt_p50_ms`, `rtt_p95_ms` and `rtt_max_ms` describe round-trip time. The field `jitter_ms` is the mean absolute difference between consecutive RTTs. Check `rtt_samples` before interpreting zeros. Heartbeats travel over Iroh, while `lan_rtt_us` measures the separate UDP path.

### Pair two devices

1. Start `telesthetic daemon` on both devices with LAN or BLE discovery enabled.
2. Run `telesthetic pair-wait` on the tablet, then `telesthetic pair TICKET` on the other device using the tablet’s `telesthetic ticket` output.
3. Compare the six-digit short authentication string (SAS) on both screens. If the codes differ, cancel pairing.
4. If they match, press Enter at the prompt and confirm on the other device. For an existing request, run `telesthetic accept` and press Enter. Use `n` to cancel.
5. Jump to the tablet with `telesthetic focus "My Tablet"` and return with `telesthetic focus local` or Escape.

## CLI reference

| Command | Purpose |
| --- | --- |
| `telesthetic --version` | Print the application version |
| `telesthetic doctor` | Check host capabilities and permissions |
| `telesthetic daemon` | Start the desktop agent |
| `telesthetic daemon --headless --once --no-ble` | Run one headless cycle with Bluetooth disabled |
| `telesthetic role [ROLE]` | Read or save `bidirectional`, `receive-only` or `control-only`, even offline. Setup and daemon also accept `--role ROLE`. |
| `telesthetic focus PEER` | Focus a trusted online device by name, full ID or unique ID prefix. Use `local` to return. |
| `telesthetic pair TICKET` | Begin pairing |
| `telesthetic accept [CODE] [--yes]` | Confirm by prompt or six digits, including leading zeros |
| `telesthetic pair-wait [--timeout SECS] [--yes]` | Wait 1–3600 seconds (default 60) for a request, then confirm |
| `telesthetic pair-cancel` | Cancel pending pairing |

`--yes` (or `-y`) skips the verification prompt. With `pair-wait`, it accepts the first request automatically.

## Build, packaging and tests

```sh
./scripts/build.sh                              # release for this host
./scripts/build.sh --arch universal --unsigned  # macOS, ad-hoc signature
./scripts/test.sh                               # native host suite
```

The build stages the target's Iroh archive and header under `libs/net/vendor/iroh`, building missing archives automatically. After Rust changes, refresh an existing archive with `./scripts/build-iroh-bridge.sh <target>` using the first column above. Build targets sequentially because they share the vendor directory. Set `BLOOD_DB` to select the Blood database.

Blood writes to `.build/stage/`. The final executable is `.build/telesthetic`. Both `--arch VALUE` and `--arch=VALUE` select a target. Choose `--dev` or `--release` and override macOS bundling with `--bundle` or `--no-bundle`.

### macOS

For universal builds install both Rust targets with `rustup target add aarch64-apple-darwin x86_64-apple-darwin`. The host slice builds last. The script combines both with lipo and validates the staged bundle’s Info.plist before replacing `.build/Telesthetic.app`.

Set `VERSION` and `BUILD_VERSION` to override `0.1.1` and `1`. Set `TELESTHETIC_CODESIGN_ID` to sign with a local identity and enable the hardened runtime. An unset identity or `--unsigned` selects ad-hoc signing. The script verifies the signature. The plist declares macOS 13.0, while the bridge helper defaults to a 14.0 deployment target. Check the linked binary before distributing for macOS 13.

For login startup, copy the app to `/Applications/Telesthetic.app` and the [LaunchAgent](packaging/macos/io.telesthetic.agent.plist) to `~/Library/LaunchAgents/`. Log in again or run `launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/io.telesthetic.agent.plist"`.

### Linux

```sh
mkdir -p "$HOME/.local/bin"
install -m 0755 .build/telesthetic "$HOME/.local/bin/telesthetic"
```

Choose one login mechanism to avoid duplicate daemons.

- **systemd** — Copy the [user unit](packaging/linux/telesthetic.service) to `~/.config/systemd/user/`, then run `systemctl --user daemon-reload` and `systemctl --user enable telesthetic.service`. The session must permit `Nice=-5`.
- **XDG autostart** — Copy the [desktop entry](packaging/linux/telesthetic.desktop) to `~/.config/autostart/` and include `~/.local/bin` in the desktop session's PATH.

### Linux ARMv7 NEON cross-build

For ARMv7 cross-builds on x86-64 Linux, provide a hard-float cross compiler, sysroot and target D-Bus libraries. Configure the C compiler and linker for Cortex-A9 NEON hard float, then run

```sh
rustup target add armv7-unknown-linux-gnueabihf
./scripts/install-toolchain.sh linux-armv7-neon
./scripts/build.sh --arch linux-armv7-neon
```

`BLOOD_ARMV7_BIN` overrides `.toolchain/blood-armv7-neon`. The fallback `.toolchain/blood` must support `--target linux-armv7 --cpu cortex-a9`.

For remote builds, `./scripts/build-linux-daytona.sh --sandbox ID` builds both Linux targets and downloads the binaries to `.build/`. Use a dedicated remote checkout because sync replaces its source directories. Add `--only-armv7` for ARM alone.

### Tests

`./scripts/test.sh` checks the 750-line limit, shell syntax and macOS plists on Darwin. It runs locked Rust tests, stages the host bridge, runs Blood check, test and lint, then exercises the native host under AddressSanitizer and UndefinedBehaviorSanitizer. It finishes with a development build and the three CLI smoke invocations for version, diagnostics and one headless cycle.
