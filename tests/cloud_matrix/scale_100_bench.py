#!/usr/bin/env python3
"""Real Linux daemon scale benchmark and parallel Daytona launcher."""
import argparse
import ctypes
import json
import os
from concurrent.futures import ThreadPoolExecutor
from itertools import zip_longest
from pathlib import Path
import signal
import sys
import tempfile
from time import monotonic, sleep
import uuid

from tele_harness import (DaemonHandle, DaytonaCluster, child_pids, command, distribution, elapsed,
                          ensure_packages, pair_daemons, peer, publish, require, wait_for)

HERE = Path(__file__).resolve().parent
BIN = ".build/telesthetic-linux-x86_64"


def parallel(fn, items, workers=16):
    with ThreadPoolExecutor(max_workers=workers) as pool:
        return list(pool.map(fn, items))


def start(h):
    t = monotonic()
    h.start()
    h.key = h.read_state()["local_id"]
    return elapsed(t)


def sample(handles, seconds):
    hz = os.sysconf("SC_CLK_TCK")
    before = [(h.cpu_ticks(), monotonic()) for h in handles]
    sleep(seconds)
    cpu = [100 * (h.cpu_ticks() - ticks) / hz / (monotonic() - t)
           for h, (ticks, t) in zip(handles, before)]
    return dict(cpu_pct=distribution(cpu), rss_mib=distribution(h.rss_kib()/1024 for h in handles),
                fds=distribution(h.fd_count() for h in handles))


def pair(a, b):
    return pair_daemons(a, b, peer_name=b.device_name, timeout=30.0, fast=True)


def timings(rows, t):
    return dict(pairs=len(rows), wall_ms=elapsed(t), **{
        k: distribution(r[k] for r in rows) for k in ("ticket_ms", "sas_converge_ms", "total_ms")
        if rows})


def clusters(nodes, groups, paired_edges):
    def desk(group):
        hub = group[0]
        return [(frozenset((hub, i)), pair(nodes[hub], nodes[i])) for i in group[1:]]

    t = monotonic()
    rows = []
    for desk_pairs in parallel(desk, groups):
        for edge, timing in desk_pairs:
            paired_edges.add(edge)
            rows.append(timing)
    return dict(count=len(groups), **timings(rows, t))


def chain(nodes, groups, length, paired_edges):
    # Interleave desks. With just one desk, put its hub last to minimise reuse.
    order = [i for column in zip_longest(*groups) for i in column if i is not None]
    if len(groups) == 1:
        order = order[1:] + order[:1]
    indices = order[:length]
    edges = []
    rows = []
    t = monotonic()
    for i, j in zip(indices, indices[1:]):
        a, b = nodes[i], nodes[j]
        edge = frozenset((i, j))
        if edge not in paired_edges:
            rows.append(pair(a, b))
            paired_edges.add(edge)
        edges.append((a, b))
        command(a, f"layout snap {b.key} right 0")
        command(b, f"layout snap {a.key} left 0")
    xs = [0]
    for a, b in edges:
        for h, other, sign in ((a, b, 1), (b, a, -1)):
            state = command(h, "layout show")
            remote = peer(state, other.key)
            require(remote and remote["online"] is True, "offline chain link")
            dx = remote["x"] - peer(state, h.key)["x"]
            require(sign * dx > 0, f"wrong snap direction {dx}")
            if sign > 0:
                xs.append(xs[-1] + dx)
    return dict(indices=indices, x=xs, **timings(rows, t))


def star(nodes, spokes, paired_edges):
    hub = nodes[0]
    t = monotonic()
    rows = []
    for i, h in enumerate(spokes, 1):
        edge = frozenset((0, i))
        if edge not in paired_edges:
            rows.append(pair(hub, h))
            paired_edges.add(edge)
    result = timings(rows, t)
    online = wait_for(lambda: online_rows(hub, spokes), 10, "all spokes online")
    result.update(already_paired=len(spokes)-len(rows), new_pairs=len(rows), online=len(online))
    return result


def online_rows(hub, spokes):
    rows = {p["peer_key"]: p for p in hub.read_state()["peers"] if p["online"] is True}
    if all(h.key in rows for h in spokes):
        return [rows[h.key] for h in spokes]


def ipc(h):
    results = []
    for _ in range(5):
        t = monotonic()
        command(h, "status --json")
        results.append(elapsed(t))
    return results


def active(nodes, spokes, count, report):
    hub = nodes[0]
    targets = spokes[:count]
    # One hub allocates distinct session IDs. Its mailbox serializes concurrent requests.
    opened = []

    def display(h):
        # Raw equivalent of display open PEER --virtual 640x480, with a longer lock timeout.
        command(hub, f"display open {h.key} 640 480", 10)
        opened.append(h)

    try:
        parallel(display, targets)
        data = report["active"] = dict(streams=len(opened), **sample(nodes, 2.5))
        data["ipc_ms"] = distribution(x for batch in parallel(ipc, [hub]+targets) for x in batch)
        rows = wait_for(lambda: online_rows(hub, spokes), 4, "star still online")
        fields = ("peer_key", "rtt_us", "jitter_us", "loss_ppm", "quality_score")
        data["paths"] = [{k: p[k] for k in fields} for p in rows]
        require(all(p["rtt_us"] > 0 for p in rows), "missing live RTT")
        for k in fields[1:]:
            data[k] = distribution(p[k] for p in rows)
        data["rtt_ms"] = distribution(p["rtt_us"]/1000 for p in rows)
        for k in fields[1:]:
            data["stream_"+k] = distribution(p[k] for p in rows[:count])
        data["stream_rtt_ms"] = distribution(p["rtt_us"]/1000 for p in rows[:count])
    finally:
        parallel(lambda h: command(hub, "display close " + h.key), opened)


def descriptors():
    result = set()
    for f in Path("/proc/self/fd").iterdir():
        try:
            result.add((f.name, os.readlink(f)))
        except FileNotFoundError:
            pass
    return result


def teardown(nodes, baseline):
    def stop(h):
        if not h.is_alive():
            return "crash" if h.proc else "unstarted"
        try:
            if h.quit():
                return "clean"
            return "crash" if h.proc.returncode not in (-9, -15, None) else "stuck"
        except Exception:
            return "stuck"
        finally:
            h.kill()

    outcomes = parallel(stop, nodes)
    leftovers = []
    while children := child_pids():
        for pid in children:
            leftovers.append(pid)
            try:
                os.kill(pid, signal.SIGKILL)
                os.waitpid(pid, 0)
            except (ProcessLookupError, ChildProcessError):
                pass
    leaks = descriptors() - baseline
    return dict(clean_exit=outcomes.count("clean"), crashes=outcomes.count("crash"),
                stuck=outcomes.count("stuck"), descendants=leftovers, leaked_fds=len(leaks),
                leaked_sockets=sum(target.startswith("socket:") for _, target in leaks))


def local(args):
    report = dict(nodes=args.nodes, status="fail")
    try:
        require(sys.platform == "linux", "local mode requires Linux")
        require(ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0, "child subreaper unavailable")
        baseline = descriptors()
        with tempfile.TemporaryDirectory(prefix="tele-scale-") as tmp:
            nodes = [DaemonHandle(args.bin, Path(tmp)/str(i), f"node-{i}") for i in range(args.nodes)]
            try:
                t = monotonic()
                starts = parallel(start, nodes)
                report.update(startup_wall_ms=elapsed(t), startup_ms=distribution(starts))
                require(len({h.key for h in nodes}) == len(nodes), "duplicate identity")
                report["idle"] = sample(nodes, 1.5)
                paired_edges: set[frozenset[int]] = set()
                size = args.cluster_size
                groups = [range(i, min(i+size, len(nodes))) for i in range(0, len(nodes), size)]
                report["clusters"] = clusters(nodes, groups, paired_edges)
                report["chain"] = chain(nodes, groups, args.chain_len, paired_edges)
                spokes = nodes[1:1+args.star_spokes]
                report["star"] = star(nodes, spokes, paired_edges)
                neighbours = [[] for _ in nodes]
                for i, j in paired_edges:
                    neighbours[i].append(nodes[j])
                    neighbours[j].append(nodes[i])
                wait_for(lambda: all(online_rows(h, peers) for h, peers in zip(nodes, neighbours)
                                     if peers), 10, "all topology links online")
                report["total_live_edges"] = len(paired_edges)
                active(nodes, spokes, args.active_streams, report)
            finally:
                end = report["teardown"] = teardown(nodes, baseline)
            require(end["clean_exit"] == len(nodes) and not end["descendants"]
                    and not end["leaked_fds"], f"teardown failed {end}")
        report["status"] = "pass"
    except Exception as exc:
        report["error"] = f"{type(exc).__name__}: {exc}"
    return report


def markdown(report):
    lines = ["# Telesthetic scale", "", "| Run | Metric | P50 | P95 | P99 | Max | Total |",
             "|---|---|---:|---:|---:|---:|---:|"]
    if "runs" in report:
        lines.insert(1, f"\n{report['status']} across {len(report['runs'])} VMs, "
                     f"{report['clean_exits']} clean exits from {report['nodes']} requested nodes.")
    for i, r in enumerate(report.get("runs", [report]), 1):
        label = f"{i} ({r['nodes']} nodes) {r['status']}"
        def row(name, value):
            if isinstance(value, dict):
                cells = " | ".join(f"{value[k]:.3f}" for k in ("p50","p95","p99","max","total"))
            else:
                cells = f" | | | | {value}"
            lines.append(f"| {label} | {name} | {cells} |")
        for k in ("startup_wall_ms", "startup_ms", "total_live_edges"):
            if k in r:
                row(k, r[k])
        for phase in ("idle", "clusters", "chain", "star", "active", "teardown"):
            for k, v in r.get(phase, {}).items():
                if isinstance(v, list):
                    continue
                row(f"{phase} {k}", v)
                if k == "cpu_pct":
                    row(f"{phase} CPU mean %", round(v["mean"], 3))
        if r.get("error"):
            row("error", " ".join(r["error"].split()).replace("|", "/"))
    return "\n".join(lines)


def daytona(args):
    cluster = DaytonaCluster()
    run = uuid.uuid4().hex[:10]
    sizes = [args.nodes_per_vm]*args.vms + ([100] if args.full_100_vm else [])
    def prepare(item):
        i, n = item
        sid = cluster.create(image=args.image, name=f"tele-scale-{run}-{i}",
                             cpu=args.cpu, memory=args.memory)
        for path in (HERE/"tele_harness.py", HERE/"scale_100_bench.py"):
            cluster.cp(sid, path, "/tmp/"+path.name)
        cluster.upload_gz(sid, args.bin, "/tmp/tele", executable=True)
        ensure_packages(cluster, sid, ["libdbus-1-3"])
        return sid, n

    def execute(item):
        index, (sid, n) = item
        try:
            result = cluster.exec(sid, "python3", "-B", "/tmp/scale_100_bench.py", "--mode",
                                  "local", "--bin", "/tmp/tele", "--nodes", str(n),
                                  "--json-out", "/tmp/scale.json", "--md-out", "/tmp/scale.md",
                                  timeout=3600, check=False)
            with tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp)/"scale.json"
                cluster.cp(sid, path, "/tmp/scale.json", download=True)
                data = json.loads(path.read_text())
                if getattr(args, "out_dir", None):
                    target = args.out_dir / f"scale-{index}"
                    target.with_suffix(".json").write_bytes(path.read_bytes())
                    cluster.cp(sid, target.with_suffix(".md"), "/tmp/scale.md", download=True)
            require(not result.returncode or data["status"] == "fail", result.stderr[-500:])
            return data
        except Exception as exc:
            return dict(nodes=n, status="fail", error=str(exc))

    try:
        ready = parallel(prepare, enumerate(sizes), len(sizes))
        results = parallel(execute, enumerate(ready), len(sizes))
        ok = all(r["status"] == "pass" for r in results)
        return dict(status="pass" if ok else "fail", nodes=sum(sizes), runs=results,
                    clean_exits=sum(r.get("teardown", {}).get("clean_exit", 0) for r in results))
    finally:
        cluster.cleanup()


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--mode", choices=["local", "daytona"], default="local")
    p.add_argument("--bin", default=BIN)
    p.add_argument("--image", default="rust199-bookworm")
    p.add_argument("--cpu", type=float, default=4)
    p.add_argument("--full-100-vm", action="store_true")
    for key, value in dict(nodes=100, cluster_size=10, chain_len=6, star_spokes=99,
                           active_streams=10, vms=2, nodes_per_vm=50, memory=8192).items():
        p.add_argument("--"+key.replace("_", "-"), type=int, default=value)
    p.add_argument("--md-out")
    p.add_argument("--json-out")
    args = p.parse_args()
    if min(args.nodes, args.nodes_per_vm, args.chain_len) < 2 or min(
            args.cluster_size, args.star_spokes, args.active_streams, args.vms, args.memory,
            args.cpu) <= 0:
        p.error("need at least two nodes and positive sizes")
    try:
        report = local(args) if args.mode == "local" else daytona(args)
    except Exception as exc:
        report = dict(status="fail", nodes=args.nodes_per_vm*args.vms + 100*args.full_100_vm,
                      error=f"{type(exc).__name__}: {exc}")
    publish(args, report, markdown(report))
    return int(report["status"] != "pass")


if __name__ == "__main__":
    def interrupt(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupt)
    sys.exit(main())
