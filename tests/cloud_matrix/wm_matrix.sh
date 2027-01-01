#!/usr/bin/env bash
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
x86="$root/.build/telesthetic-linux-x86_64"
arm="$root/.build/telesthetic-linux-armv7-neon"
src=""
out=""
install=false
usage() {
    echo "Usage: $0 [--x86-bin PATH] [--arm-bin PATH] [--src-root PATH] [--install-deps] [--json-out PATH]"
}
while (($#)); do
    case "$1" in
        --x86-bin) x86=${2:?missing x86 binary}; shift 2 ;;
        --arm-bin) arm=${2:?missing ARM binary}; shift 2 ;;
        --src-root) src=${2:?missing source root}; shift 2 ;;
        --json-out) out=${2:?missing report path}; shift 2 ;;
        --install-deps) install=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
if [[ -z $src ]]; then
    for candidate in "$root" "$PWD"; do
        if [[ -f $candidate/libs/host/linux/host_linux.c ]]; then
            src=$candidate
            break
        fi
    done
elif [[ ! -f $src/libs/host/linux/host_linux.c ]]; then
    echo "Invalid source root: $src" >&2
    exit 2
fi

if $install; then
    elevate=()
    if ((EUID)); then elevate=(sudo); fi
    if ! dpkg --print-foreign-architectures | grep -qx armhf; then
        "${elevate[@]}" dpkg --add-architecture armhf
    fi
    missing=()
    for pkg in xvfb openbox i3 weston dbus-x11 dbus-daemon dbus-bin x11-xserver-utils \
               x11-utils wl-clipboard xclip iproute2 python3 qemu-user libc6:armhf libdbus-1-3:armhf; do
        if [[ $(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true) != "install ok installed" ]]; then
            missing+=("$pkg")
        fi
    done
    if ((${#missing[@]})); then
        "${elevate[@]}" apt-get update >&2
        "${elevate[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}" >&2
    fi
    if ! command -v sway >/dev/null && apt-cache show sway >/dev/null 2>&1; then
        "${elevate[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y sway >&2 || true
    fi
fi

# Only Weston inherits this private bus. Other scenarios discard all session variables.
session=()
if command -v dbus-run-session >/dev/null; then session=(dbus-run-session --); fi
exec "${session[@]}" python3 -B - "$here" "$x86" "$arm" "$src" "$out" "${#session[@]}" <<'PY'
import contextlib
import ctypes
import json
import os
from pathlib import Path
import pwd
import shutil
import signal
import struct
import subprocess as sp
import sys
import tempfile
from time import monotonic, sleep

here, x86, arm, source, report_path, private_bus = sys.argv[1:]
sys.path.insert(0, here)
from tele_harness import DaemonHandle, atomic_write, child_pids, elapsed, pair_daemons, wait_for


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def tail(path, length=1500):
    with path.open("rb") as f:
        f.seek(max(0, path.stat().st_size - length))
        return f.read().decode(errors="replace")


def isolated_env():
    env = os.environ.copy()
    for key in ("DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "HYPRLAND_INSTANCE_SIGNATURE",
                "DBUS_SESSION_BUS_ADDRESS", "XDG_RUNTIME_DIR", "XDG_SESSION_TYPE", "I3SOCK",
                "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "TELESTHETIC_HOME", "WAYLAND_DEBUG"):
        env.pop(key, None)
    return env


class Case(contextlib.ExitStack):
    def __init__(self, directory, details):
        super().__init__()
        self.dir = Path(directory)
        self.env = isolated_env()
        self.env["HOME"] = directory
        self.details = details
        self.handles = []
        self.services = []
        self.errors = []

    def run(self, *args, timeout=10, check=True):
        p = sp.run(args, env=self.env, text=True, capture_output=True, timeout=timeout)
        if check and p.returncode:
            raise RuntimeError(f"{args} rc={p.returncode}: {p.stderr[-1000:]} {p.stdout[-500:]}")
        return p

    def service(self, name, *args, data=None):
        log = self.dir / (name + ".log")
        with log.open("wb") as f:
            p = sp.Popen(args, env=self.env, stdout=f, stderr=sp.STDOUT,
                         stdin=sp.PIPE if data else sp.DEVNULL, start_new_session=True)
        self.services.append(p)
        self.callback(self.stop, p, name)
        if data:
            with p.stdin:
                p.stdin.write(data.encode())
        return p

    def stop(self, p, name):
        if p not in self.services:
            return
        if p.poll() is not None:
            self.errors.append(f"{name} exited early ({p.returncode})")
            return
        p.terminate()
        try:
            p.wait(4)
        except sp.TimeoutExpired:
            p.kill()
            p.wait()
            self.errors.append(f"{name} needed SIGKILL")

    def handle(self, name, *, live=False, armv7=False):
        env = self.env.copy() if live else isolated_env()
        env["HOME"] = str(self.dir)
        return DaemonHandle(arm if armv7 else x86, self.dir / name, name,
                            env=env, headless=not live, armv7=armv7)

    def start(self, handle):
        start = monotonic()
        self.handles.append(handle)
        handle.start(45 if handle.argv[0] == "qemu-arm" else 15)
        self.callback(self.quit, handle)
        self.details["daemons"][handle.device_name] = dict(pid=handle.pid, startup_ms=elapsed(start))
        return handle

    def quit(self, handle):
        row = self.details["daemons"][handle.device_name]
        start = monotonic()
        try:
            if handle.is_alive():
                row.update(rss_kib=handle.rss_kib(), cpu_ticks=handle.cpu_ticks(),
                           fd_count=handle.fd_count())
        finally:
            clean = handle.quit(15)
            row.update(clean_exit=clean, rc=handle.proc.returncode, quit_ms=elapsed(start))
            if not clean:
                self.errors.append(f"{handle.device_name} failed clean quit")

    def cli(self, handle, *args):
        result, ms = handle.checked(*args, timeout=40)
        self.details["commands"].append(dict(device=handle.device_name, args=args, ms=ms))
        if result.startswith("{"):
            return json.loads(result)
        require(result == "ok", f"{args}: {result[:300]}")
        return result

    def doctor(self, handle, arch="amd64"):
        result = self.cli(handle, "doctor", "--json")
        self.details["doctor"] = result
        require(result["arch"] == arch and result["os"] == "linux", result)

    def status(self, handle):
        result = self.cli(handle, "status", "--json")
        require(result["local_id"] == handle.read_state()["local_id"], "status identity mismatch")

    def pair(self, client, host):
        self.details["pair"] = pair_daemons(client, host, peer_name=host.device_name, timeout=60)
        return host.device_name

    def displays(self, handle, expected):
        screens = handle.read_state()["displays"]
        self.details["displays"] = screens
        keys = ("width", "height", "scale_milli", "refresh_mhz")[:len(expected[0])]
        actual = sorted(tuple(d[k] for k in keys) for d in screens)
        require(actual == sorted(expected), f"expected {expected}, got {actual}")

    def controls(self, handle, peer):
        key = self.details["pair"]["responder_id"]

        def remote(state):
            return next(row for row in state["peers"] if row["peer_key"] == key)

        require(remote(self.cli(handle, "layout", "show"))["online"], "layout peer offline")
        for edge, offset in (("right", "0"), ("left", "40")):
            self.cli(handle, "layout", "snap", peer, edge, offset)
            state = self.cli(handle, "layout", "show")
            local = next(row for row in state["peers"] if row["is_local"])
            delta = remote(state)["x"] - local["x"]
            require(delta > 0 if edge == "right" else delta < 0, f"snap {edge} failed")
        for mode in ("on", "off"):
            self.cli(handle, "auto-position", peer, mode)
            row = remote(self.cli(handle, "layout", "show"))
            require(row["auto_position"] == (mode == "on"), f"auto-position {mode} failed")
        self.cli(handle, "away", "on")
        require(self.cli(handle, "away", "list")["away"] is True, "away on failed")
        self.cli(handle, "away", "off")
        require(self.cli(handle, "status", "--json")["away"] is False, "away off failed")

    def display(self, client, peer, size, verify=None):
        self.cli(client, "display", "open", peer, "--virtual", size)
        try:
            if verify:
                verify()
            else:
                sleep(0.5)
            self.status(client)
        finally:
            self.cli(client, "display", "close", peer)

    def clipboard(self, wayland=False, *, weston_probe=False, prefix=()):
        value = "tele-clipboard-" + os.urandom(12).hex()
        if wayland:
            writer = ["wl-copy", "--foreground", "--type", "text/plain"]
            reader = ["wl-paste", "--no-newline", "--type", "text/plain"]
        else:
            writer = ["xclip", "-selection", "clipboard", "-quiet", "-in"]
            reader = ["xclip", "-selection", "clipboard", "-out"]
        name = "sway-clipboard" if wayland and not weston_probe else "clipboard"
        owner = self.service(name, *prefix, *writer, data=value)

        def matches():
            if owner.poll() is not None:
                if weston_probe and "Missing a seat" in tail(self.dir / "clipboard.log"):
                    self.services.remove(owner)  # Expected probe exit, already reaped.
                    return "no-seat"
                raise AssertionError("clipboard owner exited")
            result = self.run(*prefix, *reader, timeout=4, check=False)
            return result.returncode == 0 and result.stdout == value

        if wait_for(matches, 6, "clipboard round trip") == "no-seat":
            return False
        self.details["clipboard"] = "pass"
        return True


def x11(c, number, geometry, screens, tiling=False):
    display = f":{number}"
    require(not Path(f"/tmp/.X11-unix/X{number}").exists(), f"{display} already occupied")
    c.env.update(DISPLAY=display, XDG_RUNTIME_DIR=str(c.dir))
    xvfb = c.service("Xvfb", "Xvfb", display, "-screen", "0", geometry + "x24",
                     "+extension", "RANDR", "-nolisten", "tcp", "-noreset")
    wait_for(lambda: xvfb.poll() is None and c.run("xrandr", check=False).returncode == 0,
             8, "Xvfb")
    if len(screens) == 2:
        uhd = "3840/597x2160/336+0+0"
        c.run("xrandr", "--setmonitor", "TELE-UHD", uhd, "none")
        c.run("xrandr", "--setmonitor", "TELE-FHD", "1920/527x1080/296+3840+0", "none")
        # Some X servers keep an automatic third monitor until its output is claimed.
        monitors = c.run("xrandr", "--listactivemonitors").stdout
        if "Monitors: 3" in monitors and "screen" in monitors:
            c.run("xrandr", "--delmonitor", "TELE-UHD")
            c.run("xrandr", "--setmonitor", "TELE-UHD", uhd, "screen")
        c.details["randr"] = c.run("xrandr", "--listactivemonitors").stdout
    if tiling:
        config = c.dir / "i3.config"
        config.write_text("# i3 config file (v4)\nfont pango:monospace 8\nfocus_follows_mouse no\n")
        c.service("i3", "i3", "-c", config)
    else:
        c.service("openbox", "openbox", "--sm-disable")
    wait_for(lambda: "window id #" in c.run("xprop", "-root", "_NET_SUPPORTING_WM_CHECK",
                                           check=False).stdout, 8, "window manager")
    local = c.handle("desktop", live=True)
    c.doctor(local)
    c.start(local)
    c.displays(local, screens)
    if tiling:
        peer = c.pair(local, c.start(c.handle("tile-peer")))
        c.controls(local, peer)
    else:
        c.clipboard()
    c.status(local)


def wayland_clipboard(c):
    if c.clipboard(wayland=True, weston_probe=True):
        return
    if not shutil.which("sway"):
        c.details["clipboard"] = "skipped: weston headless has no wl_seat"
        return

    runtime = Path(c.enter_context(tempfile.TemporaryDirectory(prefix="tele-sway-")))
    config = runtime / "config"
    config.write_text("xwayland disable\n")
    prefix = []
    if os.geteuid() == 0:
        # Sway refuses to run as root on fresh Daytona images.
        user = pwd.getpwnam("nobody")
        os.chown(config, user.pw_uid, user.pw_gid)
        os.chown(runtime, user.pw_uid, user.pw_gid)
        prefix = ["setpriv", "--reuid", str(user.pw_uid), "--regid", str(user.pw_gid),
                  "--clear-groups"]
    c.env.pop("WAYLAND_DISPLAY", None)
    c.env.pop("DBUS_SESSION_BUS_ADDRESS", None)
    c.env.update(HOME=str(runtime), XDG_RUNTIME_DIR=str(runtime), WLR_BACKENDS="headless",
                 WLR_LIBINPUT_NO_DEVICES="1", WLR_NO_HARDWARE_CURSORS="1", WLR_RENDERER="pixman",
                 SWAYSOCK=str(runtime / "sway.sock"))
    sway = c.service("sway", *prefix, "sway", "-c", config)

    def socket_ready():
        require(sway.poll() is None, "headless sway exited")
        return next((p.name for p in runtime.glob("wayland-*") if p.is_socket()), None)

    c.env["WAYLAND_DISPLAY"] = wait_for(socket_ready, 8, "Sway Wayland socket")
    c.clipboard(wayland=True, prefix=prefix)
    c.details["clipboard"] = "pass (sway headless wl_seat)"


def weston(c):
    require(private_bus != "0", "dbus-run-session unavailable")
    c.env.update(XDG_RUNTIME_DIR=str(c.dir), WAYLAND_DISPLAY="wayland-tele-test",
                 DBUS_SESSION_BUS_ADDRESS=os.environ["DBUS_SESSION_BUS_ADDRESS"])
    help_result = c.run("weston", "--help", check=False)
    help_text = help_result.stdout + help_result.stderr
    backend = "headless-backend.so" if "headless-backend.so" in help_text else "headless"
    c.details["backend"] = backend
    server = c.service("weston", "weston", "--backend=" + backend, "--socket=wayland-tele-test",
                       "--idle-time=0", "--no-config")
    wait_for(lambda: server.poll() is None and (c.dir / "wayland-tele-test").is_socket(),
             10, "Weston socket")
    c.service("bus", "stdbuf", "-oL", "dbus-monitor", "--session")
    bus = c.dir / "bus.log"
    wait_for(lambda: "NameAcquired" in bus.read_text(), 5, "D-Bus monitor startup")
    local = c.handle("weston-viewer", live=True)
    local.env["WAYLAND_DEBUG"] = "client"
    c.start(local)
    prefix = f"org.kde.StatusNotifierItem-{local.pid}-"

    def tray():
        names = c.run("dbus-send", "--session", "--print-reply", "--dest=org.freedesktop.DBus",
                      "/org/freedesktop/DBus", "org.freedesktop.DBus.ListNames").stdout
        trace = bus.read_text()
        return prefix in names and all("member=" + method in trace for method in
                                       ("RegisterStatusNotifierItem", "NewStatus"))

    wait_for(tray, 6, "tray name, registration and NewStatus")
    c.details["tray"] = prefix
    peer = c.pair(local, c.start(c.handle("wayland-peer")))
    trace = local.home_dir / "stderr.log"

    def viewer():
        def ready():
            data = trace.read_text(errors="replace")
            return ("xdg_wm_base" in data and ".get_toplevel(" in data and "wl_shm" in data
                    and ".create_pool(" in data)
        wait_for(ready, 12, "xdg toplevel and wl_shm buffer pool")
        c.details["viewer"] = "xdg_wm_base + wl_shm"

    c.display(local, peer, "1280x720", viewer)
    wayland_clipboard(c)


PROBE = r"""
#include "telesthetic_host.h"
int main(void) {
    uint32_t h = tele_host_init(0);
    if (!h) return 1;
    TeleHostWindowInfo w = {0};
    uint8_t title[128];
    int failed = tele_host_active_drag_window(h, &w, title, sizeof title) != 1 ||
        w.pid != 4242 || tele_host_park_window(h, w.window_id, 1, 0, 0) ||
        tele_host_park_window(h, w.window_id, 0, 120, 80) ||
        tele_host_cursor_warp(h, 320, 240, 1);
    uint32_t id = tele_host_create_virtual_display(h, 1280, 720, 1000, 60000);
    if (!id || tele_host_destroy_virtual_display(h, id)) failed = 1;
    return tele_host_shutdown(h) || failed;
}
"""


def probe(c, commands):
    cc = shutil.which("gcc") or shutil.which("cc")
    if not source or not cc:
        c.details["probe"] = "skipped: requires source and C compiler"
        return
    host = Path(source).resolve() / "libs/host"
    src = c.dir / "probe.c"
    src.write_text(PROBE)
    exe = c.dir / "probe"
    c.run(cc, "-D_GNU_SOURCE", "-std=gnu11", "-I", host / "include", src,
          *sorted((host / "linux").glob("*.c")), "-pthread", "-ldl", "-lm", "-o", exe, timeout=60)
    offset = len(commands())
    c.run(exe)
    received = commands()[offset:]
    c.details["probe"] = received
    for prefix in ("j/activewindow", "dispatch movetoworkspacesilent special:telesthetic",
                   "dispatch movetoworkspacesilent 1,", "dispatch movewindowpixel exact 120 80",
                   "dispatch movecursor 320 240", "output create headless TELE-", "output remove TELE-"):
        require(any(line.startswith(prefix) for line in received), f"probe missing {prefix}")


def hyprland(c):
    sig = "tele-hypr-test"
    log = c.dir / "commands.json"
    c.env.update(XDG_RUNTIME_DIR=str(c.dir), HYPRLAND_INSTANCE_SIGNATURE=sig)
    c.service("mock", sys.executable, "-B", Path(here) / "tele_harness.py", "hypr-mock",
              "--runtime-dir", c.dir, "--sig", sig, "--log", log)
    wait_for((c.dir / "hypr" / sig / ".socket.sock").is_socket, 5, "Hyprland IPC")

    def commands():
        return json.loads(log.read_text())

    host = c.start(c.handle("hypr-host", live=True))
    c.displays(host, [(3840, 2160, 2000, 144000), (1920, 1080, 1000, 60000)])
    client = c.start(c.handle("hypr-client"))
    peer = c.pair(client, host)
    prefix = f"output create headless TELE-{host.pid}-"

    def configured():
        for line in commands():
            if line.startswith(prefix):
                name = line.split()[-1]
                if any(cmd.startswith(f"keyword monitor {name},1600x900@") for cmd in commands()):
                    return name

    def verify():
        c.details["output"] = wait_for(configured, 8, "headless create and monitor spec")

    c.display(client, peer, "1600x900", verify)
    wait_for(lambda: "output remove " + c.details["output"] in commands(), 8, "output removal")
    c.details["ipc"] = commands()
    probe(c, commands)


def headless(c):
    local = c.handle("ssh")
    c.doctor(local)
    c.start(local)
    peer = c.pair(local, c.start(c.handle("remote")))
    c.controls(local, peer)
    c.display(local, peer, "1280x720")


def armv7(c):
    with open(arm, "rb") as f:
        header = f.read(52)
    require(header[:6] == b"\x7fELF\x01\x01" and struct.unpack_from("<H", header, 18)[0] == 40
            and struct.unpack_from("<I", header, 36)[0] & 0x400, "expected ELF32 ARM hard-float")
    ipad = c.handle("ipad", armv7=True)
    c.doctor(ipad, "armv7")
    node, _ = ipad.ticket(timeout=45)
    c.details["ticket_id"] = node
    once = c.cli(ipad, "daemon", "--headless", "--once", "--no-ble", "--no-relay")
    status = c.cli(ipad, "status", "--json")
    require(node == once["local_id"] == status["local_id"], "inconsistent ARM identity")
    host = c.start(c.handle("native"))
    c.start(ipad)
    peer = c.pair(host, ipad)
    c.cli(host, "layout", "snap", peer, "right", "0")
    c.display(host, peer, "1536x2048")
    c.status(ipad)


def verify_exit(c):
    # All direct children have been waited for. Also check descendants adopted
    # via PR_SET_CHILD_SUBREAPER, including double-forked clipboard helpers.
    lingering = []
    for h in c.handles:
        if h.proc and Path(f"/proc/{h.pid}").exists():
            lingering.append(h.pid)
    zombies = []
    # A compositor can exit before its shell. Reap those helpers and check
    # again for newly adopted grandchildren before starting the next case.
    deadline = monotonic() + 3
    while children := child_pids():
        for pid in children:
            try:
                name, state = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)
                tele = "telesthetic" in name or "qemu-arm" in name
                if state.split()[0] == "Z":
                    if tele:
                        zombies.append(pid)
                elif not tele and monotonic() < deadline:
                    continue
                else:
                    os.kill(pid, signal.SIGKILL)
                if tele:
                    lingering.append(pid)
                os.waitpid(pid, 0)
            except (ChildProcessError, ProcessLookupError, FileNotFoundError):
                continue
        sleep(0.02)
        require(monotonic() < deadline + 3, "child processes did not drain")
    c.details.update(lingering_pids=lingering, zombies=len(zombies))
    require(not lingering and not zombies, f"lingering={lingering}, zombies={zombies}")


def scenario(name, function, *args):
    start = monotonic()
    row = dict(name=name, daemons={}, commands=[])
    with tempfile.TemporaryDirectory(prefix="tele-", dir="/tmp") as directory:
        c = Case(directory, row)
        try:
            with c:
                function(c, *args)
                require(all(p.poll() is None for p in c.services), "service exited unexpectedly")
        except Exception as exc:
            c.errors.append(f"{type(exc).__name__}: {exc}")
        try:
            verify_exit(c)
        except Exception as exc:
            c.errors.append(f"teardown: {exc}")
        if c.errors:
            row["errors"] = c.errors
            row["logs"] = {str(f.relative_to(directory)): tail(f) for f in c.dir.rglob("*.log")
                           if f.stat().st_size}
        row.update(status="fail" if c.errors else "pass", elapsed_ms=elapsed(start))
    print(name, row["status"], *c.errors, file=sys.stderr, flush=True)
    return row


def interrupt(*_):
    raise KeyboardInterrupt


signal.signal(signal.SIGTERM, interrupt)
require(sys.platform == "linux", "run this matrix on Linux")
require(ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0, "cannot enable child subreaper")
start = monotonic()
cases = [
    scenario("openbox/single_1080p", x11, 91, "1920x1080", [(1920, 1080)]),
    scenario("openbox/mixed_dpi_dual", x11, 92, "5760x2160", [(3840, 2160), (1920, 1080)]),
    scenario("openbox/ultrawide_3440x1440", x11, 93, "3440x1440", [(3440, 1440)]),
    scenario("openbox/portrait_ipad_1536x2048", x11, 94, "1536x2048", [(1536, 2048)]),
    scenario("i3", x11, 95, "1920x1080", [(1920, 1080)], True),
    scenario("weston", weston),
    scenario("hyprland", hyprland),
    scenario("headless", headless),
    scenario("armv7", armv7),
]
success = all(case["status"] == "pass" for case in cases)
report = json.dumps(dict(status="pass" if success else "fail", elapsed_ms=elapsed(start),
                         cases=cases), indent=2)
if report_path:
    path = Path(report_path)
    path.parent.mkdir(parents=True, exist_ok=True)
    atomic_write(path, report + "\n")
print(report)
sys.exit(0 if success else 1)
PY
