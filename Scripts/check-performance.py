#!/usr/bin/env python3
"""Recalculate build medians from verified samples and enforce the requested speedup."""
import argparse
import json
import math
from pathlib import Path
import runpy
import statistics
import sys

ENGINES = ("xcodebuild", "xbb")


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def samples(rows, group):
    result = {e: [] for e in ENGINES}
    require(len(rows) >= 5, f"{group} needs at least five timed pairs")
    require({r["order"][0] for r in rows} == set(ENGINES), "both engines must lead")
    for row in rows:
        require(row["verified"] and len(row["source_memberships"]) == 4, "unverified build")
        if group == "incremental":
            pair, check = row["builds"], row["verification"]
        else:
            pair = row["scenarios"][group]
            check = pair["verification"]
        require(check["exit_code"] == 0, "bundle mismatch")
        require(pair["xbb"]["lint_files"] == pair["xcodebuild"]["lint_files"], "different lint coverage")
        for engine in ENGINES:
            build = pair[engine]
            require(build["exit_code"] == build["errors"] == build["warnings"] == 0, "build diagnostics")
            require(build["lint_files"] and min(build["lint_files"]) > 0 and build["lint_violations"] == [0], "lint failure")
            require(math.isfinite(build["seconds"]) and build["seconds"] > 0, "invalid wall time")
            result[engine].append(build["seconds"])
    return [statistics.median(result[e]) for e in ENGINES]


def runners_heart(directory):
    clean = json.loads((directory / "RunnersHeart.json").read_text())
    edit = json.loads((directory / "RunnersHeart-Incremental.json").read_text())
    for key in ("xcode", "swift", "xbb_sha256", "commands"):
        require(clean[key] == edit[key], f"different {key}")
    require(clean["commit"] == edit["from_commit"], "different starting commits")
    require(edit["changed_swift_files"] and edit["build_only_marker"], "missing Swift edit probe")
    full = [r for r in clean["rounds"] if not r["warmup"]]
    changes = [r for r in edit["rounds"] if r["phase"] == "measured"]
    require(len(full) == clean["runs_requested"] and len(changes) == edit["runs_requested"], "incomplete run")
    last = edit["from_commit"]
    for r in changes:
        require(r["commit"] != last and r["commit"] in (edit["from_commit"], edit["to_commit"]), "unchanged edit")
        last = r["commit"]
        for engine in ENGINES:
            expected = r["commit"] == edit["to_commit"]
            require(r["builds"][engine]["binary_contains_marker"] == expected, "stale binary")
    for kind, rows in [("clean", full), ("incremental", changes), ("unchanged", full)]:
        yield kind, len(rows), samples(rows, kind)


def scale(file, traces=False):
    data = json.loads(file.read_text())
    if traces:
        xbb_events = runpy.run_path(str(Path(__file__).with_name("verify-scale.py")))["xbb_events"]
    graph, rounds = data["summary"], data["rounds"]
    require(graph["reachableProjects"] == 138 and graph["targets"] == 322, "unexpected workspace size")
    require(graph["features"]["crossProject.link"]["occurrences"] == 510, "different link graph")
    require(data["swiftlint"] and graph["features"]["script"]["occurrences"] == 137,
            "use verify-scale.py --with-lint for the full comparison")
    require(len(rounds) == data["runs"] + 1 and data["runs"] >= 5, "need warmup and at least five complete pairs")
    steps = ("clean", "first-noop", "noop", "edit", "restore", "shared-edit", "shared-restore")
    end = 0
    for i, row in enumerate(rounds):
        order = ENGINES[::-1] if i % 2 else ENGINES
        require(row["warmup"] is (i == 0) and tuple(row["order"]) == order, "wrong warmup or pair order")
        for engine in order:
            for step in steps:
                sample = row["samples"][engine][step]
                start, duration = sample["started_at_unix"], sample["seconds"]
                require(math.isfinite(start) and start >= end - 0.001 and math.isfinite(duration) and duration > 0,
                        "overlapping or invalid measurements")
                end = start + duration
                require(sample["scripts"] == (137 if step == "clean" else 0), "different script coverage")
                # The same edit must reach both build engines. The no-op steps
                # may sign products but must not compile or link another target.
                swift, clang = (225, 59) if step == "clean" else (0, 0) if "noop" in step else (1, 0)
                require((sample["swift"], sample["clang"]) == (swift, clang),
                        f"unexpected {engine} compilation count in round {i}, {step}")
                if engine == "xbb":
                    require(sample["code_hits"] == 284 - swift - clang and sample["relink"] == 0,
                            f"unexpected XBB reuse or relink in round {i}, {step}")
                    if traces:
                        trace = file.parent / f"xbb-{i}-{step}.json"
                        counts = xbb_events(trace, step, data["xbb_sha256"], duration)
                        require(all(sample[key] == n for key, n in counts.items()), f"counts disagree with {trace}")
                else:
                    # Xcode uses Libtool for the three static libraries.
                    require(sample["link"] == (281 if step == "clean" else swift),
                            f"unexpected Xcode link count in round {i}, {step}")
    for step in steps:
        medians = [statistics.median(row["samples"][engine][step]["seconds"] for row in rounds[1:])
                   for engine in ENGINES]
        require(medians == [data["median_seconds"][engine][step] for engine in ENGINES], "inconsistent medians")
        yield step, len(rounds) - 1, medians


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    inputs = parser.add_mutually_exclusive_group()
    inputs.add_argument("--directory", type=Path,
                        default=Path(__file__).resolve().parents[1] / "Benchmarks/RunnersHeart-Balanced")
    inputs.add_argument("--scale", type=Path, help="Check a paired verify-scale.py --with-lint results.json")
    parser.add_argument("--traces", action="store_true", help="Check every XBB build report next to --scale")
    parser.add_argument("--require-speedup", type=float, default=3.0)
    args = parser.parse_args()
    if not math.isfinite(args.require_speedup) or args.require_speedup <= 0:
        parser.error("expected positive speedup")
    if args.traces and not args.scale:
        parser.error("--traces requires --scale")
    results = list(scale(args.scale, args.traces) if args.scale else runners_heart(args.directory))
    passed = True
    for kind, count, (baseline, xbb) in results:
        ratio = baseline / xbb
        required = kind not in ("unchanged", "noop", "first-noop")
        label = "info" if not required else ("pass" if ratio >= args.require_speedup else "miss")
        print(f"{kind:14} n={count}  xcodebuild {baseline:.3f}s  xbb {xbb:.3f}s  "
              f"{ratio:.2f}x  saved {100 * (1 - xbb / baseline):.1f}%  {label}")
        if required and ratio < args.require_speedup:
            passed = False
    return 0 if passed else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (IndexError, KeyError, OSError, TypeError, ValueError) as error:
        print(f"Invalid benchmark evidence: {error}", file=sys.stderr)
        sys.exit(2)
