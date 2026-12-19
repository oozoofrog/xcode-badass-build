#!/usr/bin/env python3
"""Recalculate build medians from verified samples and enforce the requested speedup."""
import argparse
import json
import math
from pathlib import Path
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--directory", type=Path, default=Path(__file__).resolve().parents[1] / "Benchmarks")
    parser.add_argument("--require-speedup", type=float, default=3.0)
    args = parser.parse_args()
    if not math.isfinite(args.require_speedup) or args.require_speedup <= 0:
        parser.error("expected positive speedup")
    clean = json.loads((args.directory / "RunnersHeart.json").read_text())
    edit = json.loads((args.directory / "RunnersHeart-Incremental.json").read_text())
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
    passed = True
    for kind, rows in [("clean", full), ("incremental", changes), ("unchanged", full)]:
        baseline, xbb = samples(rows, kind)
        ratio = baseline / xbb
        required = kind != "unchanged"
        label = "info" if not required else ("pass" if ratio >= args.require_speedup else "miss")
        print(f"{kind:12} n={len(rows)}  xcodebuild {baseline:.3f}s  xbb {xbb:.3f}s  "
              f"{ratio:.2f}x  saved {100 * (1 - xbb / baseline):.1f}%  {label}")
        if required and ratio < args.require_speedup:
            passed = False
    return 0 if passed else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (KeyError, OSError, ValueError) as error:
        print(f"Invalid benchmark evidence: {error}", file=sys.stderr)
        sys.exit(2)
