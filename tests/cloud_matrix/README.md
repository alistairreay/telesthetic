# Telesthetic cloud matrix

Run from the repository root with Python 3.9+ and prebuilt Linux binaries.
Python uses only the standard library. Use a disposable Linux VM for local
tests, with procfs mounted and enough memory, file descriptors and process
slots. Headless tests isolate each daemon home and disable BLE, mDNS and relays.

## Local Linux

```sh
T=tests/cloud_matrix
bash "$T/wm_matrix.sh" --install-deps --src-root . --json-out /tmp/wm.json
python3 "$T/scale_100_bench.py" --mode local --nodes 100 --cluster-size 10 \
  --chain-len 6 --star-spokes 99 --active-streams 10 \
  --json-out /tmp/scale.json --md-out /tmp/scale.md
python3 "$T/network_chaos.py" --torture-cycles 100 \
  --json-out /tmp/chaos.json --md-out /tmp/chaos.md
```

- `tele_harness.py` provides daemon lifecycle, atomic IPC, ticket parsing,
  mutual SAS pairing, the Hyprland mock and Daytona helpers.
- `wm_matrix.sh` checks Openbox, i3, mixed DPI, Weston, Hyprland IPC,
  clipboard, headless operation and ARMv7 under QEMU. On Debian,
  `--install-deps` enables armhf and installs missing packages with apt.
  Supply host sources and a C compiler for the extra Hyprland probe.
- `scale_100_bench.py` measures wall and per-daemon startup, 1.5 s idle and
  2.5 s active CPU (100% per core), RSS in MiB, FDs, ticket/SAS/full pairing
  latency, chain offsets, online spokes, status IPC, RTT, jitter, loss and
  quality. The chain accumulates relative x offsets from each local layout.
  The hub opens concurrent virtual displays through one locked mailbox.
  The daemon supports up to 16 sessions. Teardown checks exits, surviving
  descendants and new runner descriptors including sockets. Percentiles use
  linear interpolation. Summed pairing times can exceed elapsed wall time.
- `network_chaos.py` temporarily adds 25 ms netem delay to **all loopback
  traffic** if permitted, measures delivery and removes its qdisc in
  `finally`. It skips an existing custom root. The userspace UDP proxy runs
  independently. TX/RX count successful forwards to B/A. Throughput combines
  both directions, with separate 1,500-byte token buckets per direction.
  Reports cover LAN, jitter, loss, blackout, bandwidth limits, NAT rebinding,
  away mode, SIGKILL, wrong SAS, malformed loopback UDP, revocation and IPC.
  The staging sentinel checks unrelated data survives disconnect.
  Encrypted traffic and RTT are indirect evidence of stream activity.
  State exposes window teleports but no per-display frame or teardown counters.

Both Python tests print Markdown and exit nonzero on failure. For a short
run use `--nodes 6` or `--torture-cycles 3`. Override the x86 binary with
`--bin PATH`. Chain length, spokes and active streams shrink to fit.

## Daytona

Authenticate the Daytona CLI first. The default image is `rust199-bookworm`.
Provisioning consumes cloud resources. Run from the repository root.

```sh
python3 tests/cloud_matrix/scale_100_bench.py --mode daytona \
  --vms 2 --nodes-per-vm 50 --cpu 4 --memory 8192 --full-100-vm \
  --json-out /tmp/cloud-scale.json --md-out /tmp/cloud-scale.md

python3 tests/cloud_matrix/run_daytona_suite.py --suites wm,chaos,scale \
  --x86-bin .build/telesthetic-linux-x86_64 \
  --arm-bin .build/telesthetic-linux-armv7-neon --include-src \
  --scale-vms 2 --full-100-vm --out-dir /tmp/tele-cloud-results
```

The scale launcher prepares all VMs before starting parallel, independent
local runs. Two 50-node VMs each test 49 spokes. `--full-100-vm` adds a
third VM for a 99-spoke star. The suite runner accepts subsets such as
`--suites chaos,scale` and saves per-suite JSON and Markdown, per-VM scale
files and a unified summary. WM Markdown is generated from downloaded JSON.

Each launcher tracks only IDs returned by its own successful create calls.
Cleanup in `finally` attempts every tracked ID and reports deletion failures.
It never lists, adopts or deletes by prefix. A two-hour delete lifecycle
backs up cleanup if the launcher is killed or loses connectivity.
