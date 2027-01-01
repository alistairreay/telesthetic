# Telesthetic — Agent & Engineering Rules

Telesthetic is a clean-slate, ultra-low-profile, decentralized Universal Control,
spatial auto-positioning, window-teleport, file drag-and-drop, clipboard sync,
and away-from-desk display streaming system written in **Blood**.

## Non-Negotiable Constraints

1. **Zero external dependencies (except `iroh` + `iroh-ble-transport`):**
   - Blood packages depend ONLY on Blood `std` and sibling workspace packages.
   - Do NOT add external Blood `pkg/*` packages, Electron, Chromium, GTK, FFmpeg, OpenH264, or `libwebrtc`.
   - The ONLY external dependency is `deps/iroh_bridge` (a minimal Rust staticlib wrapping `iroh` + `iroh-ble-transport` + `tokio` runtime).
   - Native OS shims (`libs/host/mac/*.m`, `libs/host/linux/*.c`) link ONLY OS system frameworks (macOS) or standard libc + runtime `dlopen` of OS libraries (Linux).
2. **All 4 targets supported from Day 1:**
   - `macos-aarch64` (`aarch64-apple-darwin`)
   - `macos-amd64` (`x86_64-apple-darwin`)
   - `linux-amd64` (`x86_64-unknown-linux-gnu`)
   - `linux-armv7-neon` (`armv7-unknown-linux-gnueabihf`, `-mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard`)
3. **32-bit + 64-bit C ABI discipline:**
   - Every C/ObjC FFI function taking a Blood slice `[T]` or `mut [T]` MUST declare its length parameter as `size_t` (never `uint64_t`) so `armv7` (32-bit `size_t`) and 64-bit targets share one identical ABI.
   - Never use `bool` across C FFI structs; use `uint8_t` (0/1).
4. **Blood v0.0.28 compiler compatibility (macOS arm64, macOS x86_64, Linux x86_64, Linux armv7 NEON via `alistairreay/blood` `v0.0.28-linux-armv7-neon`):**
   - Explicit `pub`/`priv` on definitions, no `;` statement packing, no `/* */` comments, `.Some(x)`/`.None`/`.Ok(x)`/`.Err(e)`, explicit integer types when unconstrained, `.len()` method, `@target(os: "macos")` / `@target(os: "linux")` for OS splits.
   - **32-bit armv7 FFI guard:** In `extern service` declarations, NEVER use ambiguous plain `u64`/`i64` for C words — use Blood slices `[T]`/`mut [T]` (C `size_t` len), `std.ffi.CSize`, `std.ffi.CU64`, `std.ffi.CI64`, `std.ffi.Ptr<T>`, `std.ffi.MutPtr<T>`, or `@repr(transparent)` opaque handles, and `u32`/`i32`/`u16`/`u8`/`f32`/`f64`.
   - Keep pure packages (`libs/proto`, `libs/layout`, `libs/spatial`, `libs/stream`, `libs/share`) strictly `caps: []` so they compile, test, and fuzz deterministically everywhere.
   - Keep every `.blood`, `.c`, `.m`, and `.rs` file tight, readable, and `<= 750` lines.
5. **Native, low-profile OS feel (Apple HIG on macOS, zero developer jargon):**
   - macOS: `LSUIElement = YES` (no Dock icon), crisp template `NSStatusItem` SF Symbol icon, Apple Control Center vibrancy `NSPopover`, Displays-style arrangement canvas, native Settings/Onboarding window with a **live draggable `.app` icon + animated walkthrough** for System Settings → Privacy & Security → Accessibility (`acceptsFirstMouse = YES`, `NSDraggingContextOutsideApplication`), subtle edge glow, native borderless proxy windows. Never show raw `BleStatus.*`, `tele1:`, or internal hex/protocol noise in primary UI.
   - Linux: D-Bus `StatusNotifierItem` tray + lightweight Wayland/X11 surface + systemd user unit + scriptable CLI.
   - Every test invocation MUST pass an isolated `--home <tempdir>` so tests never overwrite `~/Library/Application Support/Telesthetic/config.json` or live user state.
6. **Real-Host Verification Gate (No Mock-Only Passes):**
   - Headless/simulated (`SimHost`) tests validate pure protocol/layout state machines only—**never** declare KVM, input, keymaps, audio, or UI working from mocks or microVM tests alone.
   - Before installing or reporting ready, verify the real OS driver paths:
     - **Zero double control:** `CGEventTap` suppression returns `NULL` for all local events while remote-controlling (0% leak to macOS), cleanly releases pre-held local keys/buttons, and guarantees cursor re-association/visibility restore on return, hotkey, peer timeout/disconnect, or signal/shutdown (never async-signal-unsafe CoreGraphics calls in signal handlers).
     - **Keycodes & scroll:** Full macOS `kVK_*` ↔ canonical Linux `EV_KEY` round-trip (including Left/Right Command, Shift/Arrow/F-key releases with `value & 1`), plus hi-res `REL_WHEEL_HI_RES` scrolling without wheel explosions.
     - **60/120 Hz smoothness & low CPU:** Real dual-process Iroh QUIC motion test confirming sustained `>= 60–120 Hz`, low p95 latency/jitter (zero blocking IIO/ALSA/pasteboard XPC stalls on the input loop, monotonic `PointerAbs` ordering so late packets never snap the cursor backward, `< 2%` idle CPU, non-blocking peer connect).
     - **Visual UI audit:** Render and inspect Dark + Light mode PNGs across connected, empty, multi-display (including negative origin offsets), missing-permission, and drag-walkthrough states.
   - Run **one** focused adversarial review pass on non-trivial changes, fix every reproducible P0/P1, re-verify once, and stop.
7. **Build & test commands:**
   - `./.toolchain/blood check`
   - `./.toolchain/blood test`
   - `./.toolchain/blood lint`
   - `./scripts/build-iroh-bridge.sh <target>`
   - `./scripts/test.sh` (must isolate `--home`)
   - `./scripts/build.sh`
