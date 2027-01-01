#!/usr/bin/env python3
"""Run selected Linux suites in disposable Daytona sandboxes."""
import argparse
import json
from pathlib import Path
import signal
import sys
import tempfile
import uuid

from scale_100_bench import BIN, HERE, daytona, markdown as scale_markdown
from tele_harness import DaytonaCluster, atomic_write, ensure_packages, require

ROOT = HERE.parents[1]
REMOTE = "/tmp/tele-matrix"


def wm_markdown(data):
    lines = ["# Window managers", "", "| Case | Status | ms | Errors |", "|---|---|---:|---|"]
    for case in data["cases"]:
        errors = " ".join(" ".join(case.get("errors", [])).split()).replace("|", "/")
        lines.append(f"| {case['name']} | {case['status']} | {case['elapsed_ms']} | {errors} |")
    return "\n".join(lines)


def run_remote(args, suite):
    cluster = DaytonaCluster()
    try:
        sid = cluster.create(image=args.image, name=f"tele-{suite}-{uuid.uuid4().hex[:10]}")
        cluster.exec(sid, "mkdir", "-p", REMOTE)
        for script in ("tele_harness.py", "network_chaos.py", "scale_100_bench.py",
                       "run_daytona_suite.py", "wm_matrix.sh", "README.md"):
            cluster.cp(sid, HERE/script, REMOTE+"/"+script)
        cluster.upload_gz(sid, args.x86_bin, "/tmp/tele", executable=True)
        if suite == "wm":
            cluster.upload_gz(sid, args.arm_bin, "/tmp/arm", executable=True)
            cmd = ["bash", REMOTE+"/wm_matrix.sh", "--install-deps", "--x86-bin", "/tmp/tele",
                   "--arm-bin", "/tmp/arm"]
            if args.include_src:
                cluster.exec(sid, "mkdir", "-p", "/tmp/src/libs")
                cluster.cp(sid, ROOT/"libs/host", "/tmp/src/libs/host", recursive=True)
                cmd.extend(["--src-root", "/tmp/src"])
        else:
            ensure_packages(cluster, sid, ["libdbus-1-3", "iproute2"])
            cmd = ["python3", "-B", REMOTE+"/network_chaos.py", "--bin", "/tmp/tele",
                   "--md-out", "/tmp/report.md"]
        result = cluster.exec(sid, *cmd, "--json-out", "/tmp/report.json", timeout=3600, check=False)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/"report.json"
            try:
                cluster.cp(sid, path, "/tmp/report.json", download=True)
                data = json.loads(path.read_text())
                if suite == "chaos":
                    cluster.cp(sid, path.with_suffix(".md"), "/tmp/report.md", download=True)
                    md = path.with_suffix(".md").read_text()
                else:
                    md = wm_markdown(data)
            except Exception as exc:
                raise RuntimeError(f"{exc} {result.stderr[-1500:]}") from exc
        if result.returncode:
            data.update(status="fail", exit_code=result.returncode, stderr=result.stderr[-1500:])
        return data, md
    finally:
        cluster.cleanup()


def run_scale(args):
    options = argparse.Namespace(image=args.image, vms=args.scale_vms, nodes_per_vm=50,
                                 full_100_vm=args.full_100_vm, bin=args.x86_bin, cpu=4, memory=8192,
                                 out_dir=args.out_dir)
    data = daytona(options)
    return data, scale_markdown(data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--suites", default="wm,chaos,scale")
    parser.add_argument("--x86-bin", default=BIN)
    parser.add_argument("--arm-bin", default=".build/telesthetic-linux-armv7-neon")
    parser.add_argument("--image", default="rust199-bookworm")
    parser.add_argument("--scale-vms", type=int, default=2)
    parser.add_argument("--out-dir", type=Path, default=Path("/tmp/tele-cloud-results"))
    parser.add_argument("--full-100-vm", action="store_true")
    parser.add_argument("--include-src", action="store_true")
    args = parser.parse_args()
    suites = list(dict.fromkeys(name.strip() for name in args.suites.split(",")))
    if set(suites)-{"wm", "chaos", "scale"} or args.scale_vms < 1:
        parser.error("choose wm,chaos,scale and positive --scale-vms")
    for binary in [args.x86_bin] + ([args.arm_bin] if "wm" in suites else []):
        require(Path(binary).is_file(), f"missing binary {binary}")
    out = args.out_dir.resolve()
    out.mkdir(parents=True, exist_ok=True)
    summary = ["# Daytona results", "", "| Suite | Status | Report |", "|---|---|---|"]
    statuses = {}
    for suite in suites:
        try:
            data, md = run_scale(args) if suite == "scale" else run_remote(args, suite)
        except Exception as exc:
            error = f"{type(exc).__name__}: {exc}"
            print(error, file=sys.stderr)
            data, md = dict(status="fail", error=error), f"# {suite} failed\n\n{error}"
        atomic_write(out/f"{suite}.json", json.dumps(data, indent=2)+"\n")
        atomic_write(out/f"{suite}.md", md.rstrip()+"\n")
        statuses[suite] = data["status"]
        summary.append(f"| {suite} | {data['status']} | [{suite}.md]({suite}.md) |")
    print("\n".join(summary), "\n", out)
    atomic_write(out/"summary.md", "\n".join(summary)+"\n")
    atomic_write(out/"summary.json", json.dumps(statuses, indent=2)+"\n")
    return int(any(status != "pass" for status in statuses.values()))


if __name__ == "__main__":
    def interrupt(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupt)
    sys.exit(main())
