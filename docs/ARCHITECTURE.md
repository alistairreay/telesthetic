# Telesthetic Architecture

## 1. Philosophy
Telesthetic is built from scratch in **Blood** with **zero external dependencies except Iroh (with Bluetooth BLE transport enabled)**. Every component is engineered for sub-millisecond input responsiveness, zero-bloat native OS integration, and seamless peer-to-peer continuity both at the desk and away from the desk.

## 2. Package Graph

```
cmd/telesthetic  (thin binary: daemon, native tray/menu-bar app, CLI)
      │
     src         (pure Blood app coordinator: KVM arbiter, pairing, window-teleport, away-from-desk, config, local IPC)
    / | \ \ \ \
   /  |  \ \ \ \
proto layout spatial stream share net
                                   │
                                  host (mac/*.m, linux/*.c, libtelesthetic_iroh.a)
                                   │
                            deps/iroh_bridge (Rust staticlib: iroh + iroh-ble-transport)
```

Strict capability isolation:
- `libs/proto`, `libs/layout`, `libs/spatial`, `libs/stream`, `libs/share`: `caps: []` (100% pure, deterministic, unit + property tested).
- `libs/net`: `caps: [.Clock, .Random, .Scheduler, .Fs]` (Iroh FFI + multipath anti-lag/anti-jitter controller + pairing).
- `libs/host`: thin OS shims + `libtelesthetic_iroh.a` linkage. Zero business logic.
- `src`: `caps: [.Clock, .Random, .Scheduler, .Fs, .Env, .Stdio]`.
- `cmd/telesthetic`: binary root wiring live host layers + CLI/daemon/UI.

## 3. Transport: Iroh + Bluetooth BLE Anti-Lag/Anti-Jitter Stack
- **Identity:** Persistent Ed25519 keypair per device (32-byte NodeId). No accounts, no central broker.
- **Concurrent Transports:** `iroh::Endpoint` binds IP (direct LAN UDP + mDNS local discovery + WAN NAT hole-punching + relay fallback) AND `iroh-ble-transport` (`unstable-custom-transports`) concurrently — never clearing IP transports.
- **Simple Pairing:**
  - Nearby devices auto-discover over BLE advertising + LAN mDNS.
  - Ephemeral pairing handshake derives a 6-digit Short Authentication String (SAS) from `SHA-256("telesthetic-sas-v1" || min(id_a, id_b) || max(id_a, id_b) || nonce_a || nonce_b)`.
  - One-click confirm in the native popover or `telesthetic pair` / `telesthetic accept <code>`.
- **Zero-Jitter Dual-Channel Wire (`ALPN = b"telesthetic/1"`):**
  - **QUIC Unreliable Datagrams (Zero HoL Blocking):** high-frequency relative/absolute mouse motion, button/key transitions (with 2x micro-redundancy + monotonic sequence dedup when loss > 0.5%), smooth scroll, trackpad gestures, video frame slices, NACK/TWCC feedback, ultrasonic timing beacons.
  - **QUIC Reliable Bi-Streams:**
    1. Control & Pairing (`STREAM_CONTROL`): Hello, SAS verify, layout topology sync, window-teleport control, Away-from-Desk display requests, keepalive telemetry.
    2. Clipboard (`STREAM_CLIPBOARD`): 3-state Lamport LWW payloads (text/HTML/RTF/PNG) with privacy filter and byte budget.
    3. File Drag-and-Drop (`STREAM_FILES`): chunked, paced, SHA-256-verified file/directory transfers (paced below KVM/video priority so input never jitters).
- **Lag/Jitter Fighting:**
  - Continuous RTT, EWMA jitter, packet loss, and BLE RSSI telemetry per peer.
  - Each peer in status JSON also reports the last 64 matched application heartbeat round trips over Iroh, including queueing time. `rtt_p50_ms` and `rtt_p95_ms` use nearest rank, `rtt_max_ms` is the window maximum, and `jitter_ms` is the mean absolute difference between successive RTTs. `rtt_samples` resets to zero on disconnect. These probes are separate from direct UDP `lan_rtt_us` and the cursor smoother’s packet timing.
  - When Wi-Fi stalls or switches APs, BLE maintains QUIC liveness and carries micro-input packets until direct IP recovers, preventing cursor freezes.
  - Automatic Away-from-Desk detection when BLE proximity drops below threshold and path migrates off LAN.

## 4. Spatial Display Positioning (Manual + Sensors + Ultrasonic Audio)
- **Manual Layout:** 2D canvas of peer displays (width, height, HiDPI scale, position x/y, snapped edges Left/Right/Top/Bottom + pixel offset, multi-hop chaining).
- **Per-Device `auto_position` Toggle:**
  - **Movement Detection:** Samples macOS IOKit AppleSPU/HID accelerometer/gyro/lid sensors or Linux IIO (`/sys/bus/iio/devices/`) / evdev IMU + BLE RSSI. Computes sliding acceleration variance and orientation delta; waits for a calm settlement window (400 ms) after movement before ranging.
  - **Ultrasonic Acoustic Ranging (18.5–21.5 kHz @ 48 kHz):**
    - Generates smooth Hann-windowed linear FMCW orthogonal chirps (inaudible, zero click).
    - **BeepBeep Two-Way Ranging (TWR):** Peer A transmits chirp A (records self-echo $t_{AA}$), Peer B detects $t_{BA}$, responds after fixed turnaround with chirp B (records self-echo $t_{BB}$), Peer A detects $t_{AB}$. Pairwise distance $d = \frac{c}{2}((t_{AB} - t_{AA}) - (t_{BB} - t_{BA}))$ eliminates inter-device clock offset (1–2 cm accuracy).
    - **Stereo GCC-PHAT AoA:** Dual-microphone cross-correlation yields sub-sample Inter-Microphone Time Difference $\Delta\tau = \frac{d_{\text{mic}} \sin\theta}{c}$, directly resolving Left vs. Right azimuth.
  - **Sensor Fusion & Hysteresis Solver:** Combines TWR distances, GCC-PHAT azimuths, IMU gravity/rotation/displacement vectors, and BLE RSSI via weighted least-squares layout solving with confidence gating and hysteresis so minor desk vibrations never jitter display edges.

## 5. TailRemote-Style Streaming (Window Teleport & Away-from-Desk Displays)
Inspired by TailRemote's zero-bloat TailVision architecture, implemented natively in Blood + OS APIs over Iroh:
- **TailVision Adaptive Loop (`libs/stream`):**
  - Content-type classifier (Static UI, Scrolling Text, Motion/Video).
  - Dynamic encoder actuator (bitrate, QP, target FPS up to 120 Hz, resolution scale, IDR pacing).
  - Trendline bandwidth estimation (TWCC-style arrival-time filter), NACK/RTX retransmission, PLI/FIR keyframe recovery, bounded jitter buffer, and frame budget pacer.
- **Native Hardware Capture & Codecs:**
  - **macOS (aarch64 & amd64):** `ScreenCaptureKit` (full displays AND `SCContentFilter(desktopIndependentWindow:)` for single dragged windows), `CGVirtualDisplay` (dynamic HiDPI virtual displays when away from desk), `VideoToolbox` real-time HEVC/H.264 encode & decode (`AllowFrameReordering = false`), Metal zero-copy `CVPixelBuffer` presentation.
  - **Linux (amd64 & armv7 NEON):** Wayland `wlr-screencopy`/PipeWire + X11 `XShm`/`XDamage`/`XComposite` capture, Hyprland/Wayland/XRandR virtual outputs, runtime-`dlopen` VA-API / V4L2 M2M hardware H.264/HEVC codec, PLUS a **pure-Blood SIMD/NEON zero-dependency delta-tile YUV codec** (`TELE_CODEC_TILE_NEON`) that guarantees real video streaming even on armv7 NEON or headless machines with zero external libraries.
- **Seamless Window Teleport:**
  - Grabbing a native window and pushing the pointer across a peer's screen edge starts a Window Teleport stream: the source captures that window cleanly and parks it off-edge; the target opens a borderless native proxy window right under the cursor with matched title/size/DPI and forwards all pointer/keyboard/resize/focus events back to the source. Dragging back across the edge restores the window seamlessly.
- **Away-from-Desk Separate Displays:**
  - When away from the desk (or toggled manually), remote paired devices appear as separate streamed displays (physical display or HiDPI virtual display sized to your local viewport), rendered in native fullscreen Space or native resizable display windows.

## 6. Clipboard & File Drag-and-Drop
- **Clipboard:** Bidirectional text/HTML/RTF/PNG sync with 3-state Lamport LWW, loop-proof canonical digest + custom pasteboard marker, concealed/password-manager type filtering, and pre-allocation `ByteBudget`.
- **File Drag-and-Drop:** Detects active OS file drag across a screen edge, sends file manifest over `STREAM_FILES`, synthesizes a native OS drag session on the target so drop targets highlight natively, and streams chunks with SHA-256 verification and symlink/path-traversal protection on drop.
