#!/usr/bin/env python3
"""Measure RunnersHeart builds after switching real Swift source changes in isolated checkouts."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("rhbench", Path(__file__).with_name("benchmark-runners-heart.py"))
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)
MARKER = "text.page.xbbProbe"
LITERAL = '"text.page"'


def git(cwd, *args):
    return bench.output("git", "--no-optional-locks", "-C", cwd, "-c", "core.hooksPath=/dev/null", *args)


def resolve(repo, ref):
    return git(repo, "rev-parse", "--verify", "--end-of-options", ref + "^{commit}")


def prepare(repo, session, from_ref, to_ref):
    start = resolve(repo, from_ref or "HEAD")
    end = resolve(repo, to_ref) if to_ref else None
    clones = {engine: session / engine / "src" for engine in bench.ENGINES}
    first = clones["xcodebuild"]
    first.parent.mkdir()
    git(repo, "clone", "--quiet", "--local", "--shared", "--no-checkout", ".", str(first))
    git(first, "checkout", "--quiet", "--detach", start)
    if end is None:
        matches = git(first, "grep", "-lzF", LITERAL, "--", "*.swift").rstrip("\0").split("\0")
        if len(matches) != 1:
            raise ValueError("Expected a unique Swift file for the literal probe")
        path = first / matches[0]
        original = path.read_bytes()
        if original.count(LITERAL.encode()) != 1 or MARKER.encode() in original:
            raise ValueError("Expected a single unmodified probe site")
        changed = f'"{MARKER}"'.encode()
        path.write_bytes(original.replace(LITERAL.encode(), changed))
        git(first, "add", "--", matches[0])
        git(first, "-c", "user.name=XBB Benchmark", "-c", "user.email=benchmark@localhost",
            "-c", "commit.gpgSign=false", "commit", "--quiet", "--no-gpg-sign", "-m", "Build-only Swift literal probe")
        end = resolve(first, "HEAD")

    paths = git(first, "diff", "--name-only", start, end, "--", "*.swift").splitlines()
    if not paths:
        raise ValueError("The revisions must change Swift source")
    second = clones["xbb"]
    second.parent.mkdir()
    git(first, "clone", "--quiet", "--local", "--shared", "--no-checkout", ".", str(second))
    for path in clones.values():
        git(path, "checkout", "--quiet", "--detach", start)
        (path / ".tools").symlink_to(repo / ".tools", target_is_directory=True)
        if git(path, "status", "--porcelain"):
            raise ValueError("SwiftLint tools must be ignored by the project")
    return start, end, paths, clones


def marker_check(app, expected):
    actual = MARKER.encode() in (app / "RunnersHeart").read_bytes()
    if actual != expected:
        raise ValueError(f"{app} expected marker presence {expected}, got {actual}")
    return actual


def signals(log):
    data = log.read_text(errors="replace")
    # The Swift driver's scheduling remarks report individual primary files.
    # The file count printed by xbb is the input count for the entire target.
    scheduled = set()
    skipped = set()
    for line in data.splitlines():
        if "Incremental compilation:" not in line:
            continue
        for kind, bucket in [("Scheduling", scheduled), ("Queuing", scheduled), ("Skipping", skipped)]:
            if kind in line:
                bucket.update(re.findall(r"([\w+.\-]+\.swift)\b", line))
    return {"reused_code_targets": re.findall(r"^\[reuse code\] (.+)$", data, re.M),
            "swift_driver_scheduled_files": sorted(scheduled), "swift_driver_skipped_files": sorted(skipped),
            "swift_target_inputs": [{"mode": mode, "target": target, "files": int(count)}
                                    for mode, target, count in re.findall(r"^\[swift (incremental|whole)\] (.+) \((\d+) files\)", data, re.M)]}


def save(path, result):
    measured = [r for r in result["rounds"] if r["phase"] == "measured" and r.get("verified")]
    if measured:
        stats = {}
        for engine in bench.ENGINES:
            times = [r["builds"][engine]["seconds"] for r in measured]
            stats[engine] = {"median_s": statistics.median(times), "min_s": min(times), "max_s": max(times)}
        stats["speedup_ratio"] = stats["xcodebuild"]["median_s"] / stats["xbb"]["median_s"]
        result["summary"] = stats
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as handle:
        json.dump(result, handle, indent=2)
        handle.write("\n")
    Path(handle.name).replace(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xbb", type=Path, required=True)
    parser.add_argument("--evidence", type=Path, required=True)
    parser.add_argument("--runs", type=int, default=6)
    parser.add_argument("--from-ref")
    parser.add_argument("--to-ref")
    args = parser.parse_args()
    args.xbb = args.xbb.resolve()
    if args.runs < 1 or not args.xbb.is_file() or not os.access(args.xbb, os.X_OK):
        parser.error("Provide an executable xbb and a positive run count")
    if bool(args.from_ref) != bool(args.to_ref):
        parser.error("Provide both --from-ref and --to-ref together")
    repo = Path.cwd()
    if (not os.getenv("EYEBUILD_DIR") or not (repo / "RunnersHeart.xcodeproj/project.xcproj").is_file()
            or not (repo / ".tools").is_dir() or git(repo, "status", "--porcelain")):
        parser.error("Run inside eyebuild run from a clean RunnersHeart repository with .tools available")
    base = Path(os.environ["EYEBUILD_DIR"]).resolve()
    session = Path(tempfile.mkdtemp(prefix="incremental-", dir=base))
    start, end, paths, clones = prepare(repo, session, args.from_ref, args.to_ref)
    xcode = bench.output("xcodebuild", "-version")
    version = xcode.split()[-1]
    pool = base.parent.parent / ".pools/xcode" / version
    cache = pool if (pool / "ModuleCache.noindex").is_dir() else base / "sdk-cache" / version
    cache.mkdir(parents=True, exist_ok=True)
    area = session / "build"
    area.mkdir()
    commands = {e: bench.commands(args.xbb, src / "RunnersHeart.xcodeproj", area, cache)[e] for e, src in clones.items()}
    apps = {"xcodebuild": area / "DerivedData/Build/Products/Debug-iphonesimulator/RunnersHeart.app",
            "xbb": area / "output/RunnersHeart.app"}
    result = {"from_commit": start, "to_commit": end, "changed_swift_files": paths, "build_only_marker": None if args.to_ref else MARKER,
              "runs_requested": args.runs, "primer_builds_per_engine": 1, "warmup_edits": 2, "log_directory": session.name,
              "xcode": xcode, "swift": bench.output("xcrun", "swiftc", "-version").splitlines()[0],
              "xbb_sha256": hashlib.sha256(args.xbb.read_bytes()).hexdigest(), "rounds": [],
              "commands": bench.commands("xbb", Path("src/RunnersHeart.xcodeproj"), Path("<round>"), Path("<module-cache>"))}
    print(f"Logs and build outputs: {session}", flush=True)
    for idx in range(args.runs + 3):
        phase = "primer" if idx == 0 else ("warmup" if idx <= 2 else "measured")
        rev = end if idx % 2 else start
        # AB BA BA AB prevents either engine from always leading one edit direction.
        measured_index = idx - 3
        order = list(reversed(bench.ENGINES)) if measured_index % 4 in (1, 2) else list(bench.ENGINES)
        row = {"index": idx, "phase": phase, "commit": rev, "order": order, "builds": {}}
        result["rounds"].append(row)
        print(f"{idx:02d} {phase} {rev[:10]}, {' then '.join(order)}", flush=True)
        try:
            for engine in order:
                src = clones[engine]
                git(src, "checkout", "--quiet", "--detach", rev)
                if git(src, "status", "--porcelain") or resolve(src, "HEAD") != rev:
                    raise ValueError(f"Dirty or incorrect checkout for {engine}")
                log = session / f"{idx:02d}-{engine}.log"
                record = bench.timed(commands[engine], src, log)
                row["builds"][engine] = record
                bench.check_build(record, log)
                if engine == "xbb":
                    record.update(signals(log))
                if not args.to_ref:
                    if (MARKER.encode() in (src / paths[0]).read_bytes()) != (rev == end):
                        raise ValueError("Unexpected marker state in Swift source")
                    record["binary_contains_marker"] = marker_check(apps[engine], rev == end)
            verify = bench.timed([sys.executable, bench.VERIFIER, *apps.values(), "--commit", rev],
                                 session, session / f"{idx:02d}-verify.log")
            row["verification"] = verify
            if verify["exit_code"]:
                raise ValueError(f"Bundle verification failed. See {session / verify['log']}")
            row["source_memberships"] = bench.check_sources(area, clones["xcodebuild"], clones["xbb"])
            row["verified"] = True
        finally:
            save(args.evidence, result)
        if phase == "measured":
            print(json.dumps(result["summary"]), flush=True)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
