#!/usr/bin/env python3
"""Linux loopback impairment and lifecycle tests for isolated headless daemons."""
import argparse
from contextlib import contextmanager
import heapq
import json
import os
from pathlib import Path
import random
import select
import signal
import socket
import subprocess
import sys
import tempfile
import threading
from time import monotonic, sleep

from tele_harness import (DaemonHandle, command, distribution, elapsed, extract_ticket_addrs,
                          pair_daemons, peer, publish, require, revoke, rewrite_ticket_addr, wait_for)

LOCAL = "127.0.0.1"


def udp():
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind((LOCAL, 0))
    sock.setblocking(False)
    return sock


class UdpChaosProxy:
    """One client mapping. tx/rx count successful forwards towards B/A respectively."""

    def __init__(self, target, **settings):
        self.target = target
        self.client = None
        self.front, self.back = udp(), udp()
        self.port = self.front.getsockname()[1]
        self.lock = threading.Lock()
        self.stop = threading.Event()
        self.error = None
        self.queue = [[], []]
        self.seq = 0
        self.counters = dict(tx_packets=0, rx_packets=0, dropped_loss=0, dropped_blackout=0,
                             throttled_packets=0, bytes_a_to_b=0, bytes_b_to_a=0,
                             rebind_count=0, dropped_queue=0)
        self.configure(**settings)
        self.thread = threading.Thread(target=self.loop, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.stop.set()
        self.thread.join()
        self.front.close()
        self.back.close()
        self.snapshot()

    def snapshot(self):
        with self.lock:
            if self.error:
                raise RuntimeError("UDP proxy failed") from self.error
            return self.counters.copy()

    def configure(self, delay_ms=None, jitter_ms=None, loss_rate=None, blackout=None, rate_kbps=None):
        with self.lock:
            for name, value in (("delay_ms", delay_ms), ("jitter_ms", jitter_ms),
                                ("loss_rate", loss_rate), ("blackout", blackout),
                                ("rate_kbps", rate_kbps)):
                if value is None:
                    value = getattr(self, name, 0)
                if value < 0 or (name == "loss_rate" and value > 1):
                    raise ValueError(name)
                setattr(self, name, value)
            if self.blackout:
                for q in self.queue:
                    self.counters["dropped_blackout"] += len(q)
                    q.clear()
            if rate_kbps is not None or not hasattr(self, "tokens"):
                self.tokens = [1500., 1500.]
                self.updated = [monotonic()]*2

    def rebind_upstream_socket(self):
        with self.lock:
            old = self.back
            self.back = udp()
            old.close()
            self.counters["rebind_count"] += 1
            return self.back.getsockname()[1]

    def enqueue(self, side, data):
        c = self.counters
        if self.blackout:
            c["dropped_blackout"] += 1
        elif random.random() < self.loss_rate:
            c["dropped_loss"] += 1
        elif len(self.queue[side]) >= 512:
            c["dropped_queue"] += 1
        else:
            self.seq += 1
            delay = self.delay_ms + random.uniform(-self.jitter_ms, self.jitter_ms)
            heapq.heappush(self.queue[side], [monotonic()+max(0, delay)/1000, self.seq, data, False])

    def drain(self, side):
        q = self.queue[side]
        while q:
            now = monotonic()
            due, _, data, counted = q[0]
            if due > now:
                return due - now
            size = len(data)
            rate = self.rate_kbps * 125
            if rate:
                self.tokens[side] = min(max(1500, size), self.tokens[side]+rate*(now-self.updated[side]))
                self.updated[side] = now
                if self.tokens[side] < size:
                    if not counted:
                        self.counters["throttled_packets"] += 1
                        q[0][3] = True
                    return (size-self.tokens[side])/rate
                self.tokens[side] -= size
            heapq.heappop(q)
            sock, addr = (self.front, self.client) if side else (self.back, self.target)
            try:
                sock.sendto(data, addr)
            except BlockingIOError:
                self.counters["dropped_queue"] += 1
                continue
            self.counters["rx_packets" if side else "tx_packets"] += 1
            self.counters["bytes_b_to_a" if side else "bytes_a_to_b"] += size
        return 0.01

    def loop(self):
        try:
            while not self.stop.is_set():
                with self.lock:
                    delay = min(0.01, self.drain(0), self.drain(1))
                    sockets = [self.front, self.back]
                try:
                    ready = select.select(sockets, [], [], delay)[0]
                except (OSError, ValueError):
                    if sockets[1] is not self.back:
                        continue
                    raise
                with self.lock:
                    for sock in ready:
                        if sock not in (self.front, self.back):
                            continue
                        side = int(sock is self.back)
                        for _ in range(32):
                            try:
                                data, addr = sock.recvfrom(65535)
                            except BlockingIOError:
                                break
                            if side:
                                if addr != self.target or not self.client:
                                    continue
                            elif self.client is None:
                                self.client = addr
                            elif self.client != addr:
                                continue
                            self.enqueue(side, data)
        except Exception as exc:
            self.error = exc


def probe_tc(report):
    def tc(*args):
        return subprocess.run(["tc", "qdisc", *args], text=True, capture_output=True, timeout=5)

    def measure():
        with udp() as s:
            s.settimeout(1)
            t = monotonic()
            s.sendto(b"probe", s.getsockname())
            require(s.recv(32) == b"probe", "loopback probe")
            return elapsed(t)

    report["tc_netem_available"] = False
    try:
        show = tc("show", "dev", "lo")
    except FileNotFoundError:
        report["tc_reason"] = "tc not installed"
        return
    if show.returncode or any("root" in line and "noqueue" not in line
                              for line in show.stdout.splitlines()):
        report["tc_reason"] = show.stderr or "existing root qdisc"
        return
    base = measure()
    # Defer termination across the short add/measure/delete transaction.
    previous = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM})
    try:
        added = tc("add", "dev", "lo", "root", "netem", "delay", "25ms")
        if added.returncode:
            report["tc_reason"] = added.stderr.strip()
            return
        report["tc_netem_available"] = True
        report["tc_delay_ms"] = measure() - base
        require(report["tc_delay_ms"] >= 20, "netem delay missing")
    finally:
        try:
            if report["tc_netem_available"]:
                reset = tc("del", "dev", "lo", "root")
                require(reset.returncode == 0, f"failed to remove netem: {reset.stderr}")
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, previous)


def port(ticket):
    addrs = extract_ticket_addrs(ticket)
    for host, p in addrs:
        if host == LOCAL:
            return p
    return next(p for host, p in addrs if ":" not in host)


def display(a, size):
    args = ("open", "peer-b", "--virtual", size) if size else ("close", "peer-b")
    reply, _ = a.checked("display", *args)
    require(reply == "ok", reply)


def online(a, b):
    for h, other in ((a, b), (b, a)):
        row = peer(h.read_state(), other.key)
        require(row and row["online"] is True, f"{h.device_name} lost peer")


def delta(proxy, prev):
    return {k: n-prev[k] for k, n in proxy.snapshot().items()}


def flowing(c):
    return c["tx_packets"] > 0 and c["rx_packets"] > 0


def hold(a, b, proxy, row, seconds, controls=True):
    t = monotonic()
    prev = proxy.snapshot()
    samples = {}
    while monotonic()-t < seconds:
        online(a, b)
        if controls:
            for cmd in ("layout snap peer-b right 0", "status --json",
                        "auto-position peer-b on", "auto-position peer-b off"):
                start = monotonic()
                command(a, cmd, 2)
                samples.setdefault(cmd, []).append(elapsed(start))
        sleep(min(.15, max(0, seconds-(monotonic()-t))))
    online(a, b)
    counters = delta(proxy, prev)
    duration = monotonic()-t
    row.update(counters=counters, seconds=duration, rtt_us=peer(a.read_state(), b.key)["rtt_us"],
               kbps=(counters["bytes_a_to_b"]+counters["bytes_b_to_a"])*.008/duration,
               ipc_ms={k: distribution(v) for k, v in samples.items()})
    require(flowing(counters), "no bidirectional proxy traffic")
    require(row["rtt_us"] > 0, "missing RTT sample")
    if not controls:
        require(counters["rx_packets"] > seconds*5, "insufficient traffic to distinguish heartbeats")


def wrong_code(a, c):
    key, ticket = c.ticket()
    require(a.ctl_command("pair "+ticket) == key, "untrusted connection failed")
    def pending():
        p = a.read_state().get("pairing") or {}
        return p.get("peer_key") == key and p["sas"]
    code = wait_for(pending, 10, "SAS")
    require(a.ctl_command(f"accept {(int(code)+1)%1000000:06d}") == "error", "wrong SAS accepted")
    wait_for(lambda: not a.read_state().get("pairing"), 3, "pair cancellation")
    require(not peer(command(a, "status"), key), "untrusted peer listed")
    require(key not in (a.home_dir/"trust.json").read_text(), "untrusted identity saved")


def malformed(a):
    before = command(a, "status")
    dest = (LOCAL, port(a.ticket()[1]))
    with udp() as s:
        for i in range(2000):
            size = (0, 63, 1200, 42, 1450)[i % 5]
            data = os.urandom(size)
            if i % 5 in (2, 3):
                data = (b"\xc0" if i % 5 == 2 else b"\x40") + data[1:]
            s.sendto(data, dest)
    after = command(a, "status --json")
    require(not after.get("pairing") and [p["peer_key"] for p in before["peers"]] ==
            [p["peer_key"] for p in after["peers"]], "peer set changed")


def burst(a, b, row):
    pair_daemons(a, b, peer_name=b.device_name, fast=True)
    cmds = (f"layout snap {b.key} right 0", f"auto-position {b.key} on", f"auto-position {b.key} off",
            "away on", "away off", "status --json", "layout show")
    times = []
    for i in range(100):
        t = monotonic()
        command(a, cmds[i % len(cmds)])
        times.append(elapsed(t))
    online(a, b)
    for name in ("state", "layout", "trust"):
        json.loads((a.home_dir/(name+".json")).read_text())
    row["burst_ms"] = distribution(times)


def revoked_inbound(a, rev_test):
    pair_daemons(a, rev_test, peer_name=rev_test.device_name, fast=True)
    revoke(a, rev_test)
    key, a_ticket = a.ticket()
    require(key == a.key and extract_ticket_addrs(a_ticket), "missing direct ticket for A")
    reply = rev_test.ctl_command("pair " + a_ticket)
    # The dial can return the target ID before the remote endpoint closes QUIC.
    require(reply in (a.key, "connection failed"), f"unexpected dial response: {reply}")
    deadline = monotonic() + 1.5
    while True:
        state = a.read_state()
        pending = state.get("pairing") or {}
        require(not peer(state, rev_test.key) and pending.get("peer_key") != rev_test.key,
                "revoked peer reappeared on A")
        if monotonic() >= deadline:
            return reply
        sleep(.02)


def cycles(a, fresh, count, row):
    with fresh("rev-test") as rev_test:
        row["revoked_dial_reply"] = revoked_inbound(a, rev_test)
        row["revoked_inbound_rejected"] = True

    row.update(completed=0, rss_before_mib=a.rss_kib()/1024, fds_before=a.fd_count())
    times = []
    t = monotonic()
    try:
        for i in range(count):
            start = monotonic()
            with fresh(f"cyc-{i}", f"cycle-{i}") as p:
                pair_daemons(a, p, peer_name=p.device_name, fast=True)
                command(a, "revoke " + p.key)

                def removed():
                    trust = json.loads((a.home_dir / "trust.json").read_text())
                    return not peer(a.read_state(), p.key) and p.key not in json.dumps(trust)

                wait_for(removed, 4, f"cycle {i} revocation")
            times.append(elapsed(start))
            row["completed"] = len(times)
    finally:
        row.update(total_ms=elapsed(t), rss_after_mib=a.rss_kib()/1024, fds_after=a.fd_count())
        if times:
            row["cycle_ms"] = distribution(times)


def killed(a, b, row):
    staging = a.home_dir/"staging"
    staging.mkdir(exist_ok=True)
    dummy = staging/"unrelated.part"
    dummy.write_bytes(b"untouched")
    require(b.is_alive(), "B crashed before SIGKILL")
    b.kill()
    require(b.proc.returncode == -signal.SIGKILL, "expected SIGKILL")
    t = monotonic()
    def offline():
        state = command(a, "status --json", 2)
        return peer(state, b.key)["online"] is False and not state["window_teleports"]
    wait_for(offline, 38, "disconnect and window cleanup")
    row["disconnect_ms"] = elapsed(t)
    # Newer daemons may expose non-window streams in addition to window_teleports.
    state = command(a, "status")
    row["stream_state_available"] = "streams" in state
    require(not state.get("streams"), "stream still active after disconnect")
    require(dummy.read_bytes() == b"untouched", "unrelated staging file changed")
    require(not command(a, "layout show")["window_teleports"], "window still parked")
    row["staging_sentinel_intact"] = True


def exercise(args, root, report):
    handles = []
    def launch(name, subdir=None):
        h = DaemonHandle(args.bin, root/(subdir or name), name)
        handles.append(h)
        h.start()
        h.key = h.read_state()["local_id"]
        return h

    @contextmanager
    def fresh(name, subdir=None):
        h = launch(name, subdir)
        try:
            yield h
        finally:
            clean = h.quit()
            if clean:
                handles.remove(h)
            require(clean, f"{name} failed to quit")

    def case(name, fn):
        row = dict(name=name, status="fail")
        report["cases"].append(row)
        try:
            fn(row)
            row["status"] = "pass"
        except Exception as exc:
            row["error"] = f"{type(exc).__name__}: {exc}"
        return row

    try:
        a, b = launch("peer-a"), launch("peer-b")
        ticket = b.ticket()[1]
        with UdpChaosProxy((LOCAL, port(ticket))) as proxy:
            rewritten = rewrite_ticket_addr(ticket, f"{LOCAL}:{proxy.port}", drop_relay=True)
            pair_daemons(a, b, rewritten, "peer-b", fast=True)
            display(a, "640x480")
            case("LAN", lambda r: hold(a, b, proxy, r, 2.5, False))

            def wifi(r):
                proxy.configure(delay_ms=75, jitter_ms=30)
                hold(a, b, proxy, r, 4)
                require(r["rtt_us"] >= 100000, "RTT under 100 ms, check path bypass")
            case("Wi-Fi", wifi)
            proxy.configure(delay_ms=0, jitter_ms=0)
            for loss in (10, 25):
                proxy.configure(loss_rate=loss/100)
                def lossy(r):
                    hold(a, b, proxy, r, 3)
                    require(r["counters"]["dropped_loss"], "no observed drops")
                case(f"{loss}% loss", lossy)

            def blackout(r):
                prev = proxy.snapshot()
                proxy.configure(blackout=True)
                try:
                    sleep(.5)
                finally:
                    proxy.configure(blackout=False, loss_rate=0)
                r["counters"] = delta(proxy, prev)
                post = proxy.snapshot()
                wait_for(lambda: flowing(delta(proxy, post)), 4, "post-blackout traffic")
                online(a, b)
                command(a, "status --json")
                require(r["counters"]["dropped_blackout"], "no packets during blackout")
            case("500 ms blackout", blackout)
            display(a, None)
            display(a, "1280x720")
            for rate in (1000, 250):
                proxy.configure(rate_kbps=rate)
                def limited(r):
                    hold(a, b, proxy, r, 3)
                    for direction in ("bytes_a_to_b", "bytes_b_to_a"):
                        require(r["counters"][direction] <= 1500+rate*125*r["seconds"],
                                "rate limit exceeded")
                case(f"{rate} kbps", limited)
            proxy.configure(rate_kbps=0)

            def migrate(r):
                r["old_port"] = proxy.back.getsockname()[1]
                r["new_port"] = proxy.rebind_upstream_socket()
                require(r["old_port"] != r["new_port"], "unchanged upstream port")
                prev = proxy.snapshot()
                wait_for(lambda: flowing(delta(proxy, prev)), 8, "new path replies")
                online(a, b)
                r["counters"] = delta(proxy, prev)
            case("NAT rebind", migrate)
            display(a, None)

            def away(r):
                command(a, "away on")
                state = command(a, "status")
                require(state["away"] is True and any(p["peer_key"] == b.key
                        for p in state["away_targets"]), "missing away target")
                try:
                    display(a, "1280x720")
                    hold(a, b, proxy, r, 2, False)
                finally:
                    display(a, None)
                    command(a, "away off")
                require(command(a, "status")["away"] is False, "still away")
            case("Away", away)
            display(a, "640x480")
            sleep(.5)
            case("SIGKILL", lambda r: killed(a, b, r))
            report["proxy"] = proxy.snapshot()
        command(a, "revoke "+b.key)
        c = launch("peer-c")
        case("Wrong SAS", lambda r: wrong_code(a, c))
        case("Malformed UDP", lambda r: malformed(a))
        case("Pair/revoke", lambda r: cycles(a, fresh, args.torture_cycles, r))

        def ipc_burst(row):
            with fresh("burst-peer") as burst_peer:
                burst(a, burst_peer, row)
        case("IPC burst", ipc_burst)
    finally:
        report["shutdown"] = {}
        for h in reversed(handles):
            try:
                if h.proc and h.proc.poll() == -9 and h is handles[1]:
                    report["shutdown"][h.home_dir.name] = "SIGKILL"
                else:
                    report["shutdown"][h.home_dir.name] = h.quit()
            except Exception:
                report["shutdown"][h.home_dir.name] = False
            finally:
                h.kill()


def markdown(report):
    lines = ["# Network chaos", "", f"Kernel netem available: {report['tc_netem_available']}",
             "", "| Case | Result | RTT µs | kbps | TX / RX | Notes |", "|---|---|---:|---:|---:|---|"]
    for row in report["cases"]:
        c = row.get("counters", {})
        note = row.get("error", "")
        for k in ("cycle_ms", "burst_ms"):
            if k in row:
                d = row[k]
                note += f" {d['count']} runs, P50/P95 {d['p50']}/{d['p95']} ms"
        if row.get("revoked_inbound_rejected"):
            note += " revoked dial rejected"
        if "fds_after" in row:
            note += (f" RSS {row['rss_before_mib']:.3f} → {row['rss_after_mib']:.3f} MiB,"
                     f" FDs {row['fds_before']} → {row['fds_after']}")
        if row.get("ipc_ms"):
            note += f" worst IPC P95 {max(v['p95'] for v in row['ipc_ms'].values()):.2f} ms"
        if "disconnect_ms" in row:
            note += f" {row['disconnect_ms']} ms"
        lines.append(f"| {row['name']} | {row['status']} | {row.get('rtt_us','')} | "
                     f"{round(row.get('kbps',0),2)} | {c.get('tx_packets','-')} / "
                     f"{c.get('rx_packets','-')} | {note.replace('|','/')} |")
    lines.extend(["", report["status"], report.get("error", "")])
    if "tc_reason" in report:
        lines.append(report["tc_reason"])
    if "tc_delay_ms" in report:
        lines.append(f"Measured netem delay {report['tc_delay_ms']:.2f} ms")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin", default=".build/telesthetic-linux-x86_64")
    parser.add_argument("--torture-cycles", type=int, default=100)
    parser.add_argument("--json-out")
    parser.add_argument("--md-out")
    args = parser.parse_args()
    if args.torture_cycles < 1:
        parser.error("cycles must be positive")
    report = dict(status="fail", cases=[], tc_netem_available=False)
    try:
        require(sys.platform == "linux", "requires Linux")
        probe_tc(report)
        with tempfile.TemporaryDirectory(prefix="tele-chaos-") as tmp:
            exercise(args, Path(tmp), report)
        require(False not in report["shutdown"].values(), "unclean shutdown")
        if all(r["status"] == "pass" for r in report["cases"]):
            report["status"] = "pass"
    except Exception as exc:
        report["error"] = f"{type(exc).__name__}: {exc}"
    publish(args, report, markdown(report))
    return int(report["status"] != "pass")


if __name__ == "__main__":
    def interrupt(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupt)
    sys.exit(main())
