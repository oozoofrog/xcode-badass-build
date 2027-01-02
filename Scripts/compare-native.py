#!/usr/bin/env python3
"""Compare local macOS Debug products. Run inside a build lock in a new scratch directory."""
import argparse
import hashlib
import itertools
import json
import os
import pathlib
import platform
import plistlib
import re
import statistics
import subprocess
import sys

Path = pathlib.Path


def command(*args, cwd=None):
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data)


def create_package(root, model):
    repo = root / "MeasureKit"
    names = ["MeasureOne", "MeasureTwo", "MeasureThree"]
    products = ", ".join(f'.library(name: "{s}", targets: ["{s}"])' for s in names)
    targets = ", ".join(f'.target(name: "{s}")' for s in names)
    manifest = f'''// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "MeasureKit", products: [{products}], targets: [{targets}])
'''
    write(repo / "Package.swift", manifest)
    for name in names:
        write(repo / "Sources" / name / "Value.swift", f"public func {name}Value() -> Int {{ 1 }}\n")
    def git(*args):
        return command("/usr/bin/git", "-c", "core.hooksPath=/dev/null", "-c", "user.name=Fixture",
                       "-c", "user.email=fixture@localhost", "-c", "commit.gpgsign=false", *args, cwd=repo)
    git("init", "-q")
    git("add", "Package.swift", "Sources")
    git("commit", "-qm", "Measure")
    git("tag", "--no-sign", "1.0.0")
    revision = git("rev-parse", "HEAD")
    model["packages"] = [{"kind": "remote", "repository": repo.as_uri(), "version": {"version": "1.0.0"}}]
    model["targets"][0]["package-product-members"] = [
        {"product-name": name, "package": "MeasureKit", "build-phase": {"build-phase": "frameworks"}}
        for name in names
    ]
    pins = {"version": 2, "pins": [{"identity": "measurekit", "kind": "remoteSourceControl",
                                     "location": repo.as_uri(), "state": {"version": "1.0.0", "revision": revision}}]}
    write(root / "Probe.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved", json.dumps(pins))
    return names


def fixture(root, args):
    sources = root / "Sources"
    sources.mkdir()
    project = root / "Probe.xcodeproj"
    command(args.xbb, "project", "init", project, "--sources", "Sources")
    model = json.loads(command(args.xbb, "project", "export", project))
    names = create_package(root, model) if args.packages else []
    model["targets"][0]["build-settings"].update({
        "ENABLE_DEBUG_DYLIB": "NO", "COMPILER_INDEX_STORE_ENABLE": "NO",
        "ONLY_ACTIVE_ARCH": "YES", "CODE_SIGN_IDENTITY": "-", "DEBUG_INFORMATION_FORMAT": "dwarf",
    })
    config = root / "config.json"
    write(config, json.dumps(model, indent=2))
    command(args.xbb, "project", "apply", project, "--from", config)
    parts = [f"{n}Value()" for n in names]
    for i in range(args.files):
        # Offset the number by one in exactly one file for the forward edit.
        source = f'''import Foundation
enum Value{i} {{
    static func read() -> Int {{
        let s = String({i + 10000})
        return Int(s)!
    }}
}}
'''
        write(sources / f"Value{i}.swift", source)
        parts.append(f"Value{i}.read()")
    main = "".join(f"import {n}\n" for n in names)
    write(sources / "main.swift", main + "let numbers = [" + ", ".join(parts) + "]\nprint(numbers.reduce(0, +))\n")
    return sources / "Value0.swift", sum(range(10000, 10000 + args.files)) + len(names)


def host():
    swap = command("/usr/sbin/sysctl", "-n", "vm.swapusage")
    processes = command("/bin/ps", "-Aco", "pid=,time=,comm=").splitlines()
    # An idle test runner can live for hours. Detect work, not just presence.
    observed = {}
    for line in processes:
        fields = line.split(maxsplit=2)
        if len(fields) != 3:
            continue
        pid, cpu, name = fields
        # ps reports the invoked symlink while KERN_PROC reports the image.
        # In particular, the required outer lock can appear under both names.
        if name == "eyebuild":
            name = "xbb"
        if name in {"swift-build", "swift-test", "xcodebuild", "xctest", "swift-frontend", "swiftc", "clang", "clang++",
                    "ld", "xbb", "SWBBuildService", "XCBBuildService"}:
            seconds = 0
            for part in cpu.split(":"):
                seconds = seconds * 60 + float(part)
            observed[f"{name}/{pid}"] = seconds
    return {"swap_mib": float(re.search(r'used\s*=\s*([0-9.]+)M', swap)[1]),
            "other_builds": observed,
            "load": os.getloadavg()[0]}


def outside_activity(before, sample, after):
    initial, final = before["other_builds"], after["other_builds"]
    # A compiler can start between ps and the sampler's own initial snapshot.
    during_startup = set(sample["prior_builds"]) - initial.keys()
    # Compare integer ps ticks so subtraction cannot push an exact allowance over the limit.
    ticks = sum(max(0, round(final[k] * 100) - round(initial[k] * 100)) for k in initial.keys() & final.keys())
    # Two centiseconds or 2% of one core, whichever is greater.
    changed = (sample["other_build_seen"] or bool(during_startup) or initial.keys() != final.keys()
               or ticks > max(2, sample["wall_seconds"] * 2))
    return changed, ticks / 100


def build(root, args, engine, output, stage, round_no, expected):
    prefix = output / stage
    project = root / "Probe.xcodeproj"
    if engine == "apple":
        dd = output / "dd"
        cmd = ["/usr/bin/xcodebuild", "-project", project, "-scheme", "Probe", "-configuration", "Debug",
               "-sdk", "macosx", "-destination", "generic/platform=macOS", "-derivedDataPath", dd,
               "-jobs", str(args.jobs), f"ARCHS={platform.machine()}", f"SYMROOT={dd}/Products",
               f"OBJROOT={dd}/Intermediates.noindex", f"DSTROOT={dd}/Dst", f"SHARED_PRECOMPS_DIR={dd}/PCH",
               "-skipPackageUpdates", "build"]
        product = dd / "Products/Debug/Probe.app"
    else:
        tool = getattr(args, engine)
        cmd = [tool, "build", "--project", project, "--target", "Probe", "--sdk", "macosx", "--no-profile",
               "--build-dir", output / "out", "--state-dir", output / "state"]
        product = output / "out/Probe.app"
    report = prefix.with_suffix(".json")
    log = prefix.with_suffix(".log")
    err = prefix.with_suffix(".err")
    before = host()
    result = subprocess.run([args.sampler, "--check-load", "--interval-ms", str(args.interval_ms),
                             "--timeout-s", "300", "--output", report,
                             "--stdout", log, "--stderr", err, "--cwd", root, "--", *cmd])
    after = host()
    if result.returncode:
        raise RuntimeError(f"{engine} {stage}: {log.read_text()[-1200:]}\n{err.read_text()[-1200:]}")
    sample = json.loads(report.read_text())
    if (sample["exit_code"] or sample["timed_out"] or sample["interrupted"]
            or sample["interval_ms"] != args.interval_ms):
        raise RuntimeError(f"Invalid sample at {prefix}")
    command("/usr/bin/codesign", "--verify", "--deep", "--strict", product)
    info = plistlib.loads((product / "Contents/Info.plist").read_bytes())
    binary = product / "Contents/MacOS/Probe"
    if (info.get("CFBundleIdentifier") != "com.example.Probe" or info.get("CFBundleExecutable") != "Probe"
            or info.get("CFBundlePackageType") != "APPL" or command(binary) != str(expected)):
        raise RuntimeError(f"Stale or invalid output at {prefix}")
    if (product / "Contents/Resources/Marker.txt").read_bytes() != (root / "Sources/Marker.txt").read_bytes():
        raise RuntimeError(f"Stale resource at {prefix}")
    if stage == "clean" and engine != "apple":
        messages = log.read_text()
        if "[resources]" not in messages or "[swift " not in messages:
            raise RuntimeError(f"Unexpected reuse on a clean build at {prefix}")
    wall = sample["wall_seconds"]
    cpu = sample["wait4_total_cpu_seconds"]
    mb = sample["tree_peak_footprint_mb"]
    changes, outside_cpu = outside_activity(before, sample, after)
    print(f"{round_no:2d} {engine:8s} {stage:8s} {wall:7.3f}s {cpu:7.3f}cpu {mb:7.1f}MiB"
          f" pressure={sample['max_vm_pressure_level']} other={int(changes)} missed={sample['missed_proc_reads']}", flush=True)
    row = {k: sample[k] for k in ["wall_seconds", "wait4_total_cpu_seconds", "tree_peak_footprint_mb",
                                   "max_vm_pressure_level", "missed_proc_reads", "sample_count", "observed_process_count",
                                   "cpu_accounting_consistent", "low_cpu_magnitude", "cpu_crosscheck_rel_diff",
                                   "prior_builds", "other_build_seen"]}
    return dict(row, engine=engine, step=stage, round=round_no, before=before, after=after,
                other_activity=changes, outside_cpu_seconds=outside_cpu, expected=expected, verified=True)


def exclusions(rows):
    # Retain every sample. If a comparison is noisy, omit the whole round
    # across engines and workload steps to keep the groups paired.
    return sorted({r["round"] for r in rows if r["round"]
                   and (r["other_activity"] or r["max_vm_pressure_level"] != 1 or not r["sample_count"])})


def cpu_exclusions(rows, step):
    return sorted({r["round"] for r in rows if r["step"] == step and r["round"]
                   and not r["cpu_accounting_consistent"] and not r["low_cpu_magnitude"]})


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--xbb", type=Path, required=True)
    p.add_argument("--baseline", type=Path)
    p.add_argument("--sampler", type=Path, required=True)
    p.add_argument("--output", type=Path, required=True)
    p.add_argument("--rounds", type=int, default=6)
    p.add_argument("--files", type=int, default=32)
    p.add_argument("--jobs", type=int, default=4)
    p.add_argument("--interval-ms", type=int, default=10, help="Process tree sample interval in milliseconds (1–60000).")
    p.add_argument("--packages", action="store_true", help="Three products from one pinned local Git package.")
    p.add_argument("--skip-apple", action="store_true")
    p.add_argument("--check-load", action="store_true", help="Omit rounds with pressure or other observed builds or tests.")
    args = p.parse_args()
    if os.environ.get("EYEBUILD_GLOBAL_LOCK_HELD") != "1":
        p.error("Run inside xbb lock or eyebuild lock to keep queue waits out of the measurements.")
    if min(args.files, args.jobs, args.rounds) < 1:
        p.error("Use positive jobs, rounds and file counts.")
    if not 1 <= args.interval_ms <= 60000:
        p.error("Use a sampling interval between 1 and 60000 ms.")
    engines = ["xbb"] + (["baseline"] if args.baseline else []) + ([] if args.skip_apple else ["apple"])
    for key in ["sampler", "xbb", "baseline"]:
        if getattr(args, key):
            setattr(args, key, getattr(args, key).resolve(strict=True))
    os.environ.update({"XBB_JOBS": str(args.jobs), "XBB_GOVERNOR": "1", "XBB_CAS": "0"})
    root = args.output.resolve()
    root.mkdir(parents=True, exist_ok=False)
    edit, initial = fixture(root, args)
    original = edit.read_text()
    changed = original.replace("10000", "10001")
    if original == changed or len(original) != len(changed):
        raise ValueError("Fixture requires a same-length source change")
    rows = []
    def versions():
        return {e: sha(getattr(args, e)) if e != "apple" else command("xcodebuild", "-version") for e in engines}

    steps = ["clean", "edit", "unchanged", "restore"]
    report = {"files": args.files, "jobs": args.jobs, "packages": args.packages, "machine": platform.machine(),
              "engines": versions(), "sampler_sha256": sha(args.sampler), "interval_ms": args.interval_ms,
              "rounds": args.rounds,
              "complete": False, "check_load": args.check_load, "omitted": [0], "rows": rows}
    orders = []
    for order in itertools.permutations(engines):
        if order not in orders:
            orders.append(order)
            if len(order) > 1:
                orders.append(order[::-1])
    if args.rounds % len(orders):
        print(f"Diagnostic only. Use a multiple of {len(orders)} rounds to balance orders.", file=sys.stderr)
    write(root / "results.json", json.dumps(report, indent=2))
    try:
        for r in range(args.rounds + 1):
            for engine in orders[(r - 1) % len(orders)]:
                output = root / f"{r}-{engine}"
                output.mkdir()
                # Force a real cold resource action without disabling the normal
                # stat cache. The marker is stable for the next three calls.
                write(root / "Sources/Marker.txt", hashlib.sha256(str(output).encode()).hexdigest())
                for step in steps:
                    if step == "edit":
                        edit.write_text(changed)
                    elif step == "restore":
                        edit.write_text(original)
                    value = initial + (step in ["edit", "unchanged"])
                    rows.append(build(root, args, engine, output, step, r, value))
                    report["omitted"] = [0] + (exclusions(rows) if args.check_load else [])
                    write(root / "results.json", json.dumps(report, indent=2))
    finally:
        if edit.read_text() != original:
            edit.write_text(original)
    if versions() != report["engines"] or sha(args.sampler) != report["sampler_sha256"]:
        raise RuntimeError("The sampler, Xcode or a tested binary changed during the measurement")
    report["cpu_omitted"] = {step: cpu_exclusions(rows, step) for step in steps}
    report["surviving_rounds"] = args.rounds + 1 - len(report["omitted"])
    counts = [0] * len(orders)
    for r in range(1, args.rounds + 1):
        if r not in report["omitted"]:
            counts[(r - 1) % len(orders)] += 1
    report["order_counts"] = [{"order": o, "count": n} for o, n in zip(orders, counts)]
    report["balanced_order"] = min(counts) > 0 and len(set(counts)) == 1
    report["complete"] = True
    write(root / "results.json", json.dumps(report, indent=2))
    print("Omitted rounds (0 is warmup):", report["omitted"])
    if not report["surviving_rounds"]:
        raise SystemExit("No measured rounds survived the load check.")
    for step in steps:
        for engine in engines:
            selected = [r for r in rows if r["round"] not in report["omitted"]
                        and r["engine"] == engine and r["step"] == step]
            cpu = [r["wait4_total_cpu_seconds"] for r in selected if r["round"] not in report["cpu_omitted"][step]]
            print(f"{step:10s} {engine:9s}",
                  f"wall={statistics.median(r['wall_seconds'] for r in selected):.3f}s",
                  f"CPU={statistics.median(cpu):.3f}s" if cpu else "CPU=unavailable",
                  f"peak={statistics.median(r['tree_peak_footprint_mb'] for r in selected):.2f}MiB",
                  f"rounds={len(selected)} CPU_rounds={len(cpu)} missed={sum(r['missed_proc_reads'] for r in selected)}")


if __name__ == "__main__":
    main()
