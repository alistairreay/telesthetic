# Telesthetic Cloud Micro-VM Verification Report

All Linux scale, window-manager, architecture, and network chaos benchmarks were executed on fresh disposable **Daytona** cloud micro-VMs (4 vCPU / 8 GiB RAM, cleaned up after completion; 0 temporary sandboxes retained) alongside local **Apple Silicon (`arm64`)** and **Rosetta 2 (`x86_64`)** macOS verification.

## 1. Cross-Platform Build & Test Matrix (All 4 Targets)

| Target | Toolchain | Native Host Tests | Blood Suite | Release Artifact |
|---|---|---|---|---|
| `macos-aarch64` (`aarch64-apple-darwin`) | Blood `v0.0.28` + Apple Clang + Rust `1.100.1` | 35/35 symbols, ASan+UBSan PASS, `leaks`: 0 B | 132/132 PASS, 0 lint | `.build/Telesthetic.app` (Universal `x86_64 arm64`, `codesign --strict` valid) |
| `macos-amd64` (`x86_64-apple-darwin`) | Blood `v0.0.28` (`--target x86_64-apple-darwin`) | 35/35 symbols, ASan+UBSan PASS under Rosetta 2 | Executed via `arch -x86_64` PASS | `.build/stage/telesthetic-x86_64` + Universal `.app` |
| `linux-amd64` (`x86_64-unknown-linux-gnu`) | Blood `v0.0.28` (`anomalyco/blood`) on Daytona | 35/35 symbols, C11 ASan+UBSan PASS | 131/131 PASS on Linux | `.build/telesthetic-linux-x86_64` (ELF64 stripped) |
| `linux-armv7-neon` (`armv7-unknown-linux-gnueabihf`) | Blood `v0.0.28` (`alistairreay/blood` `v0.0.28-linux-armv7-neon`, `--cpu cortex-a9`) | 35/35 symbols, `qemu-arm` NEON (`vld4.8`/`vst4.8`) PASS | Smoke + full CLI + live `x86_64`↔`armv7` QUIC pairing under `qemu-arm` PASS | `.build/telesthetic-linux-armv7-neon` (`cortex-a9`, `VFPv3`, `NEONv1`) |

## 2. Device / Monitor / Window-Manager Matrix (`tests/cloud_matrix/wm_matrix.sh`)

**Result: 9 / 9 PASS (0 lingering PIDs, 0 zombies).**

| Case | Status | Elapsed | Verified Behavior |
|---|---:|---:|---|
| `openbox/single_1080p` | **PASS** | 226.6 ms | 1920×1080 detected, X11 clipboard round-trip, clean exit |
| `openbox/mixed_dpi_dual` | **PASS** | 248.9 ms | XRandR 1.5 dual 3840×2160 + 1920×1080, X11 clipboard |
| `openbox/ultrawide_3440x1440` | **PASS** | 216.2 ms | 3440×1440 detected, X11 clipboard |
| `openbox/portrait_ipad_1536x2048` | **PASS** | 202.9 ms | 1536×2048 rotated portrait tablet geometry |
| `i3` | **PASS** | 1,022.2 ms | Real i3 tiling WM + live QUIC pair + `layout snap` + `auto-position` + `away` |
| `weston` | **PASS** | 568.4 ms | Real headless Weston Wayland compositor + D-Bus `StatusNotifierItem` + live Wayland viewer window (`WMessage.types` bug caught during initial run and fixed!) |
| `hyprland` | **PASS** | 1,017.4 ms | Hyprland IPC `j/monitors` (4K@144Hz 2× + 1080p@60Hz 1×), headless virtual display create/remove, active window drag/park |
| `headless` | **PASS** | 1,540.4 ms | All desktop/D-Bus env stripped; live QUIC pair, layout, away display, zero-crash degradation |
| `armv7` (`qemu-arm`) | **PASS** | 3,275.3 ms | ELF32 Cortex-A9 NEON binary running under `qemu-arm` + **live `x86_64` ↔ `armv7` Iroh QUIC pairing** + 1536×2048 virtual display |

## 3. 100-Device Cloud Micro-VM Scale Benchmark (`tests/cloud_matrix/scale_100_bench.py`)

**Result: PASS — 200 / 200 live daemons across 3 fresh Daytona micro-VMs (2×50 + 1×100), 0 crashes, 0 leaked FDs/sockets.**

| Metric (100-Node Live Mesh, 184 Concurrent QUIC Edges, 10 Active Video Streams) | Measured |
|---|---:|
| Startup wall-clock (100 live daemons) | **298.8 ms** (P50 41.6 ms / P95 60.7 ms) |
| Idle RSS memory per daemon | **32.58 MiB** P50 / 32.95 MiB P95 (9.0 FDs/daemon) |
| Idle CPU per daemon | **0.000%** P50 / **0.333%** mean |
| 10 desk clusters × 10 devices (90 pairs in parallel) | **1,781.6 ms** wall (SAS converge P50 **0.139 ms**) |
| 6-screen multi-hop chain (`x = 0..9600`) | **1,628.2 ms** wall, monotonic snap verified |
| 100-node star/mesh (Hub paired with 99/99 spokes simultaneously online) | **14.92 s** (P50 163.5 ms / P95 223.4 ms) |
| Active CPU (100 daemons, 184 edges, 10 streams) | **0.400%** P50 / **0.547%** mean / 5.594% max (Hub 0) |
| Active RSS (100 daemons) | **34.63 MiB** P50 / 69.76 MiB max (Hub 0 w/ 99 peers + 10 viewers) |
| Live Iroh QUIC RTT across all 99 peers | **1.127 ms** P50 / **1.248 ms** P95 / **1.377 ms** P99 (**0 ppm loss**) |
| Live QUIC RTT on 10 active streaming peers | **0.195 ms** P50 / **1.215 ms** P99 |

## 4. Network Chaos & Edge-Case Torture (`tests/cloud_matrix/network_chaos.py`)

**Result: 14 / 14 PASS across 6,369 live Iroh QUIC packets (3.26 MB) via real userspace `UdpChaosProxy`.**

| Scenario | Status | Measured |
|---|---:|---|
| Clean LAN baseline | **PASS** | RTT **484 µs**, 138 TX / 107 RX |
| Laggy / jittery Wi-Fi (150 ms ± 60 ms) | **PASS** | RTT **129.2 ms**, 598 TX / 560 RX, worst IPC P95 61.25 ms |
| 10% packet loss | **PASS** | RTT **707 µs**, zero disconnects or stuck keys |
| 25% packet loss | **PASS** | 367 dropped packets survived with full control responsiveness |
| 500 ms burst blackout | **PASS** | 42 blackout drops, immediate post-blackout recovery |
| 1000 kbps & 250 kbps throttling | **PASS** | 397 throttled packets; worst control IPC P95 **61.10 ms** (zero starvation) |
| Live UDP NAT port rebind | **PASS** | Socket rebound mid-QUIC; 501 RX packets continued on new socket |
| Away-from-Desk + 1280×720 virtual display | **PASS** | 2,740.8 kbps active stream, clean return (`away: false`) |
| Mid-session `SIGKILL` crash | **PASS** | Surviving peer cleared active state & staging cleanly |
| Wrong 6-digit SAS rejection | **PASS** | Rejected cleanly, excluded from `trust.json` |
| 2,000 malformed UDP packet flood | **PASS** | Zero crash, zero peer disruption |
| Revoked-peer reject + 100× pair/revoke cycles | **PASS** | 27.51 s (P50 287 ms); RSS flat 39.41 → 40.32 MiB, FDs **9 → 9** |
| 100× rapid IPC command burst | **PASS** | P50 60.83 ms / P95 61.46 ms, valid JSON across all state files |
