"""Process, pairing and IPC helpers for the Linux cloud matrix (Python 3.9+)."""
from __future__ import annotations

import argparse
import fcntl
import gzip
import ipaddress
import json
import math
import os
from pathlib import Path
import re
import shlex
import signal
import socketserver
import subprocess as sp
import tempfile
import threading
from time import monotonic, sleep

NODE = r"[a-fA-F0-9]{64}"
TICKET = re.compile(rf"tele1:({NODE})(?:\|a=([^|\s]+))?(?:\|r=([^|\s]+))?")
QEMU = ["qemu-arm", "-cpu", "cortex-a9", "-L", "/"]


def child_pids(parent_pid: int | None = None) -> list[int]:
    parent_pid = os.getpid() if parent_pid is None else parent_pid
    if parent_pid == os.getpid():
        try:
            children = Path(f"/proc/self/task/{parent_pid}/children").read_text()
            return [int(pid) for pid in children.split()]
        except FileNotFoundError:
            pass  # Kernel built without CONFIG_PROC_CHILDREN.
    result = []
    for stat in Path("/proc").glob("[0-9]*/stat"):
        if not stat.parent.name.isdigit():
            continue
        try:
            fields = stat.read_bytes().rsplit(b")", 1)[1].split()
        except (FileNotFoundError, ProcessLookupError):
            continue
        if int(fields[1]) == parent_pid:
            result.append(int(stat.parent.name))
    return result


def percentile(values: list[float], p: float) -> float:
    """Linear interpolation between adjacent ranks, p in [0, 100]."""
    if not values or not 0 <= p <= 100:
        raise ValueError("expected samples and a percentile in [0, 100]")
    samples = sorted(values)
    rank = (len(samples) - 1) * p / 100
    lo = math.floor(rank)
    return samples[lo] + (samples[math.ceil(rank)] - samples[lo]) * (rank - lo)


def _ticket_parts(ticket):
    match = TICKET.fullmatch(ticket)
    if not match:
        raise ValueError("invalid tele1 ticket")
    return match.groups()


def extract_ticket_addrs(ticket: str) -> list[tuple[str, int]]:
    _, addresses, _ = _ticket_parts(ticket)
    result = []
    for addr in addresses.split(",") if addresses else ():
        match = re.fullmatch(r"(\[[^\]]+\]|[^:]+):([0-9]+)", addr)
        if not match:
            raise ValueError(f"invalid socket address {addr!r}")
        host, port = match.groups()
        ip = ipaddress.ip_address(host.strip("[]"))
        if (ip.version == 6) != host.startswith("[") or ip.is_unspecified or not 0 < int(port) <= 65535:
            raise ValueError(f"invalid socket address {addr!r}")
        result.append((str(ip), int(port)))
    return result


def rewrite_ticket_addr(ticket: str, new_addr: str, *, drop_relay: bool = False) -> str:
    node, _, relay = _ticket_parts(ticket)
    extract_ticket_addrs(ticket)
    result = f"tele1:{node}|a={new_addr}"
    if "|" in new_addr or len(extract_ticket_addrs(result)) != 1:
        raise ValueError("expected one socket address")
    return result + (f"|r={relay}" if relay and not drop_relay else "")


def atomic_write(path: Path, data: str):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as tmp:
        try:
            tmp.write(data)
            tmp.close()
            os.replace(tmp.name, path)
        finally:
            Path(tmp.name).unlink(missing_ok=True)


def wait_for(check, timeout, description):
    deadline = monotonic() + timeout
    while True:
        result = check()
        if result:
            return result
        if monotonic() >= deadline:
            raise TimeoutError(f"waiting for {description}")
        sleep(0.02)


def elapsed(start):
    return round((monotonic() - start) * 1000, 3)


class DaemonHandle:
    """Use a dedicated home per handle. Configuration is ready before start()."""

    def __init__(self, binary, home_dir, device_name="tele-test", *, armv7=False,
                 headless=True, enable_ble=False, enable_mdns=False, enable_relay=False,
                 udp_port=0, clipboard_enabled=True, file_dnd_enabled=True,
                 away_displays_enabled=True, env=None):
        self.home_dir = Path(home_dir).resolve()
        self.home_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.env = dict(os.environ if env is None else env)
        self.argv = (QEMU if armv7 else []) + [str(Path(binary).resolve())]
        self.device_name = device_name
        self.config = dict(device_name=device_name, home_dir=str(self.home_dir),
                           headless=headless, enable_ble=enable_ble, enable_mdns=enable_mdns,
                           enable_relay=enable_relay, udp_port=udp_port,
                           clipboard_enabled=clipboard_enabled, clipboard_max_mb=16,
                           file_dnd_enabled=file_dnd_enabled, auto_position_default=True,
                           away_displays_enabled=away_displays_enabled, setup_completed=True)
        atomic_write(self.home_dir / "config.json", json.dumps(self.config))
        self.proc = None
        self.clean_exit = False
        self.ticket_addrs = []

    @property
    def pid(self):
        if self.proc is None:
            raise RuntimeError("daemon has not started")
        return self.proc.pid

    def start(self, timeout=20.0):
        if self.is_alive():
            raise RuntimeError("daemon already running")
        self.clean_exit = False
        args = self.argv + ["daemon", "--home", str(self.home_dir), "--name", self.device_name]
        if self.config["headless"]:
            args.append("--headless")
        for key in ("ble", "relay"):
            if not self.config["enable_" + key]:
                args.append("--no-" + key)
        if self.config["udp_port"]:
            args.extend(["--port", str(self.config["udp_port"])])
        for name in ("state.json", "ctl.cmd", "ctl.resp"):
            (self.home_dir / name).unlink(missing_ok=True)
        with (self.home_dir / "stdout.log").open("wb") as out, (
            self.home_dir / "stderr.log"
        ).open("wb") as err:
            self.proc = sp.Popen(args, env=self.env, stdout=out, stderr=err, stdin=sp.DEVNULL)
        try:
            self.read_state(timeout)
        except BaseException:
            self.kill()
            raise
        return self

    def read_state(self, timeout=2.0) -> dict:
        def snapshot():
            if self.proc is not None and not self.is_alive():
                raise RuntimeError(f"{self.device_name} exited ({self.proc.returncode})")
            try:
                state = json.loads((self.home_dir / "state.json").read_bytes())
            except (FileNotFoundError, ValueError):
                return None
            node = state.get("local_id") if isinstance(state, dict) else None
            if isinstance(node, str) and re.fullmatch(NODE, node):
                return state
        return wait_for(snapshot, timeout, f"{self.device_name} state.json with local_id")

    def cli(self, *args, timeout=15.0):
        cmd = self.argv + list(args)
        if args[0] != "doctor":
            cmd.extend(["--home", str(self.home_dir)])
        start = monotonic()
        result = sp.run(cmd, capture_output=True, text=True, timeout=timeout, env=self.env)
        return result.returncode, result.stdout, result.stderr, elapsed(start)

    def checked(self, *args, timeout=15.0):
        rc, out, err, ms = self.cli(*args, timeout=timeout)
        if rc:
            raise RuntimeError(f"{self.device_name} {args[0]} rc={rc}: {err or out}")
        return out.strip(), ms

    def ticket(self, timeout=15.0):
        output, _ = self.checked("ticket", timeout=timeout)
        fields = dict(line.split(": ", 1) for line in output.splitlines() if ": " in line)
        ticket = fields["ticket"]
        node = fields["node_id"]
        if _ticket_parts(ticket)[0] != node:
            raise ValueError("ticket identity differs from node_id")
        self.ticket_addrs = extract_ticket_addrs(ticket)
        return node, ticket

    def ctl_command(self, cmd, timeout=5.0):
        deadline = monotonic() + timeout
        request, reply = (self.home_dir / f"ctl.{ext}" for ext in ("cmd", "resp"))

        def acquire():
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return True
            except BlockingIOError:
                return False

        def response():
            try:
                return reply.read_text()
            except FileNotFoundError:
                return None

        with (self.home_dir / "ctl.lock").open("a") as lock:
            wait_for(acquire, timeout, "ctl.lock")
            atomic_write(reply, "")
            atomic_write(request, cmd)
            try:
                return wait_for(response, deadline - monotonic(), "ctl.resp")
            except TimeoutError:
                atomic_write(request, "")
                raise

    def quit(self, timeout=8.0):
        if not self.is_alive():
            return self.clean_exit
        deadline = monotonic() + timeout
        try:
            reply = self.ctl_command("quit", timeout)
            self.clean_exit = self.proc.wait(max(0, deadline - monotonic())) == 0 and reply == "ok"
        except (OSError, sp.TimeoutExpired, TimeoutError):
            try:
                self.proc.wait(max(0, deadline - monotonic()))
            except sp.TimeoutExpired:
                self.proc.terminate()
                try:
                    self.proc.wait(2)
                except sp.TimeoutExpired:
                    self.kill()
        return self.clean_exit

    def kill(self):
        if self.is_alive():
            self.clean_exit = False
            self.proc.kill()
            self.proc.wait()

    def is_alive(self):
        return self.proc is not None and self.proc.poll() is None

    def rss_kib(self):
        for line in Path(f"/proc/{self.pid}/status").read_text().splitlines():
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
        raise ProcessLookupError(self.pid)

    def cpu_ticks(self):
        fields = Path(f"/proc/{self.pid}/stat").read_text().rsplit(")", 1)[1].split()
        return int(fields[11]) + int(fields[12])

    def fd_count(self):
        return len(os.listdir(f"/proc/{self.pid}/fd"))


def pair_daemons(initiator: DaemonHandle, responder: DaemonHandle,
                 ticket_override: str | None = None, peer_name: str | None = None,
                 timeout: float = 20.0, *, fast=False) -> dict:
    start = monotonic()

    def remaining():
        left = timeout - (monotonic() - start)
        if left <= 0:
            raise TimeoutError("pairing deadline expired")
        return left

    a = initiator.read_state(remaining())["local_id"]
    b = responder.read_state(remaining())["local_id"]
    if a == b:
        raise ValueError("pairing requires distinct identities")
    then = monotonic()
    ticket = ticket_override
    if ticket is None:
        if fast:
            def export():
                value = responder.ctl_command("ticket", remaining())
                return value if value.startswith("tele1:") and extract_ticket_addrs(value) else None
            ticket = wait_for(export, remaining(), "direct ticket")
        else:
            ticket = responder.ticket(remaining())[1]
    if _ticket_parts(ticket)[0] != b:
        raise ValueError("ticket does not identify responder")
    timings = dict(initiator_id=a, responder_id=b, ticket_ms=elapsed(then))
    options = ["--name", peer_name] if peer_name else []
    if fast:
        then = monotonic()
        def connect():
            reply = initiator.ctl_command(f"pair {ticket} {peer_name or ''}", remaining())
            return None if reply in ("connection failed", "pairing in progress") else reply
        result = wait_for(connect, remaining(), "pair request")
        timings["pair_cmd_ms"] = elapsed(then)
    else:
        result, timings["pair_cmd_ms"] = initiator.checked("pair", ticket, *options, timeout=remaining())
    if result != b:
        raise RuntimeError("unexpected pair response")

    def shared_code():
        codes = []
        for handle, other in ((initiator, b), (responder, a)):
            pending = handle.read_state(remaining()).get("pairing") or {}
            if pending.get("peer_key") != other:
                return None
            codes.append(pending.get("sas", ""))
        if codes[0] == codes[1] and re.fullmatch("[0-9]{6}", codes[0]):
            return codes[0]

    def online(handle, other):
        return any(p["peer_key"] == other and p["online"] is True
                   for p in handle.read_state(remaining())["peers"])

    then = monotonic()
    sas = wait_for(shared_code, remaining(), "matching SAS")
    timings.update(sas=sas, sas_converge_ms=elapsed(then))
    then = monotonic()
    for handle in (initiator, responder):
        if fast:
            if handle.ctl_command("accept " + sas, remaining()) != "ok":
                raise RuntimeError("SAS rejected")
        else:
            handle.checked("accept", sas, timeout=remaining())
    timings["accept_ms"] = elapsed(then)
    then = monotonic()
    wait_for(lambda: online(initiator, b) and online(responder, a), remaining(), "mutual online")
    timings.update(online_ms=elapsed(then), total_ms=elapsed(start))
    return timings


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def command(handle, cmd, timeout=5):
    reply = handle.ctl_command(cmd, timeout)
    if cmd in ("status", "status --json", "layout show"):
        state = json.loads(reply)
        require(state["local_id"] == handle.read_state()["local_id"], "wrong status identity")
        return state
    require(reply == "ok", f"{handle.device_name}: {cmd}: {reply[:120]}")


def peer(state, key):
    return next((p for p in state["peers"] if p["peer_key"] == key), None)


def revoke(a, b):
    for h, other in ((a, b), (b, a)):
        key = other.read_state()["local_id"]
        command(h, "revoke " + key)
        def removed():
            trust = json.loads((h.home_dir / "trust.json").read_text())
            return not peer(h.read_state(), key) and key not in json.dumps(trust)
        wait_for(removed, 4, "mutual revocation")


def distribution(values):
    values = list(values)
    stats = {f"p{p}": round(percentile(values, p), 4) for p in (50, 95, 99)}
    return dict(stats, count=len(values), max=max(values), total=round(sum(values), 4),
                mean=round(sum(values) / len(values), 4))


def publish(args, report, markdown):
    print(markdown)
    for path, data in ((args.json_out, json.dumps(report, indent=2)), (args.md_out, markdown)):
        if path:
            target = Path(path)
            target.parent.mkdir(parents=True, exist_ok=True)
            atomic_write(target, data + chr(10))


class _Request(socketserver.BaseRequestHandler):
    def handle(self):
        # Hyprland clients wait for a reply without closing their write side.
        self.request.settimeout(1)
        data = self.request.recv(4096)
        if data:
            cmd = data.decode().strip()
            self.request.sendall(self.server.respond(cmd).encode())


class HyprlandMockServer(socketserver.UnixStreamServer):
    """Single ordered request loop on a background thread."""

    def __init__(self, xdg_runtime_dir, sig, log=None):
        if not sig or "/" in sig or sig in (".", ".."):
            raise ValueError("invalid Hyprland signature")
        self.path = Path(xdg_runtime_dir) / "hypr" / sig / ".socket.sock"
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.commands = []
        self.created, self.removed, self.specs = [], [], []
        self.outputs = {}
        self.log = Path(log) if log else None
        if self.log:
            atomic_write(self.log, "[]")
        super().__init__(str(self.path), _Request)
        self.thread = threading.Thread(target=self.serve_forever, args=(0.05,), daemon=True)

    def start(self):
        self.thread.start()
        return self

    def stop(self):
        if self.thread.is_alive():
            self.shutdown()
            self.thread.join()
        self.server_close()
        self.path.unlink(missing_ok=True)

    def respond(self, cmd):
        self.commands.append(cmd)
        if self.log:
            atomic_write(self.log, json.dumps(self.commands))
        if cmd == "j/monitors":
            return json.dumps([
                dict(id=0, name="DP-1", width=3840, height=2160, refreshRate=144.0,
                     scale=2.0, x=0, y=0, focused=True),
                dict(id=1, name="HDMI-A-1", width=1920, height=1080, refreshRate=60.0,
                     scale=1.0, x=1920, y=0, focused=False),
                *self.outputs.values()])
        if cmd == "j/activewindow":
            return json.dumps(dict(address="0x55aabbccdd", workspace={"id": 1}, pid=4242,
                                   at=[120, 80], size=[1280, 720], title="Telesthetic Editor"))
        if cmd.startswith("output create headless "):
            name = cmd.split(" ", 3)[3]
            self.created.append(name)
            self.outputs[name] = dict(id=len(self.created)+1, name=name, width=1920, height=1080,
                                      refreshRate=60.0, scale=1.0, x=3840, y=0, focused=False)
        elif cmd.startswith("keyword monitor "):
            spec = cmd.split(" ", 2)[2]
            self.specs.append(spec)
            m = re.fullmatch(r"([^,]+),(\d+)x(\d+)@(\d+(?:\.\d+)?),auto,(\d+(?:\.\d+)?)", spec)
            if m and m[1] in self.outputs:
                self.outputs[m[1]].update(width=int(m[2]), height=int(m[3]),
                                          refreshRate=float(m[4]), scale=float(m[5]))
        elif cmd.startswith("output remove "):
            name = cmd.split(" ", 2)[2]
            self.removed.append(name)
            self.outputs.pop(name, None)
        elif not cmd.startswith(("dispatch movecursor ", "dispatch movetoworkspacesilent ",
                                 "dispatch movewindowpixel ")):
            return "unknown request"
        return "ok"


class DaytonaCluster:
    """Never discover or adopt existing sandboxes. Retain failed deletions for retry."""

    def __init__(self):
        self.created_ids: list[str] = []
        self._owned = set()

    @staticmethod
    def _run(*args, timeout=660, check=True):
        return sp.run(["daytona", "sandbox", *args], text=True, capture_output=True,
                      timeout=timeout, check=check)

    def create(self, *, image=None, name=None, cpu=None, memory=None, disk=None,
               lifecycle_timeout="2h"):
        args = ["create", "-o", "json"]
        if image:
            args.extend(["--image", image])
        if name:
            args.extend(["--name", name])
        for flag, value in (("--cpu", cpu), ("--memory", memory), ("--disk", disk)):
            if value is not None:
                args.extend([flag, str(value)])
        args.extend(["--lifecycle-timeout", lifecycle_timeout, "--on-lifecycle-timeout", "delete"])
        result = json.loads(self._run(*args).stdout)
        sid = result.get("id")
        if not isinstance(sid, str) or not re.fullmatch(r"[A-Za-z0-9][\w-]*", sid):
            raise ValueError("missing or invalid sandbox ID in create result")
        self._owned.add(sid)
        self.created_ids.append(sid)
        return sid

    def _check(self, sid):
        if sid not in self._owned or sid not in self.created_ids:
            raise ValueError("sandbox outside this session")

    def cp(self, sid, local, remote, *, download=False, recursive=False):
        self._check(sid)
        endpoints = [str(Path(local).absolute()), f"{sid}:{remote}"]
        if download:
            endpoints.reverse()
        return self._run("cp", *(["-r"] if recursive else []), *endpoints)

    def upload_gz(self, sid, local, remote, *, executable=False, timeout=600):
        self._check(sid)
        dest = shlex.quote(str(remote))
        script = f'mkdir -p "$(dirname -- {dest})" && gzip -dc > {dest}'
        if executable:
            script += f" && chmod -- +x {dest}"
        payload = gzip.compress(Path(local).read_bytes(), compresslevel=6)
        return sp.run(["daytona", "sandbox", "exec", sid, "--timeout", f"{timeout}s",
                       "--execution-timeout", f"{timeout}s", "--shell", "--",
                       "sh", "-c", shlex.quote(script)], input=payload, capture_output=True,
                      timeout=timeout + 30, check=True)

    def exec(self, sid, *argv, timeout=1800, shell=False, check=True):
        self._check(sid)
        return self._run("exec", sid, "--timeout", f"{timeout}s",
                         "--execution-timeout", f"{timeout}s", *(["--shell"] if shell else []),
                         "--", *argv, timeout=timeout + 30, check=check)

    def cleanup(self):
        failures = []
        for sid in self.created_ids.copy():
            if sid not in self._owned:
                continue
            try:
                self._run("delete", "-y", sid)
            except (OSError, sp.SubprocessError) as exc:
                failures.append(f"{sid}: {exc}")
            else:
                self._owned.remove(sid)
                self.created_ids.remove(sid)
        if failures:
            raise RuntimeError("\n".join(failures))


def ensure_packages(cluster, sid, packages):
    script = """
        set -e
        missing=()
        for pkg do
            if [ "$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null)" != "install ok installed" ]; then
                missing+=("$pkg")
            fi
        done
        if ((${#missing[@]})); then
            elevate=()
            if ((EUID)); then elevate=(sudo); fi
            "${elevate[@]}" apt-get update &&
                "${elevate[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"
        fi
    """
    cluster.exec(sid, "bash", "-c", script, "ensure-packages", *packages)


def main():
    parser = argparse.ArgumentParser()
    mock = parser.add_subparsers(required=True).add_parser("hypr-mock")
    mock.add_argument("--runtime-dir", required=True)
    mock.add_argument("--sig", required=True)
    mock.add_argument("--log")
    args = parser.parse_args()
    done = threading.Event()
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda *_: done.set())
    server = HyprlandMockServer(args.runtime_dir, args.sig, args.log).start()
    try:
        done.wait()
    finally:
        server.stop()


if __name__ == "__main__":
    main()
