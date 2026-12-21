#!/usr/bin/env python3
"""Time paired clean and unchanged RunnersHeart builds inside an eyebuild run."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import statistics
import subprocess
import sys
import tempfile
import time

ENGINES = ("xcodebuild", "xbb")
SCENARIOS = ("clean", "unchanged")
VERIFIER = Path(__file__).with_name("verify-runners-heart.py").resolve()
FLAGS = [
    "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES", "SWIFT_ENABLE_EXPLICIT_MODULES=NO",
    "CLANG_ENABLE_EXPLICIT_MODULES=NO", "COMPILER_INDEX_STORE_ENABLE=NO", "ENABLE_DEBUG_DYLIB=NO",
]


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def commands(xbb, project, area, cache):
    derived = area / "DerivedData"
    products = derived / "Build/Products"
    objects = derived / "Build/Intermediates.noindex"
    return {
        "xcodebuild": ["xcodebuild", "-project", str(project), "-scheme", "RunnersHeart",
                       "-configuration", "Debug", "-destination", "generic/platform=iOS Simulator",
                       "ENABLE_CODE_COVERAGE=NO", "-derivedDataPath", str(derived), *FLAGS,
                       f"MODULE_CACHE_DIR={cache}/ModuleCache.noindex", f"SDK_STAT_CACHE_DIR={cache}",
                       f"SYMROOT={products}", f"OBJROOT={objects}", f"DSTROOT={derived}/dst",
                       f"SHARED_PRECOMPS_DIR={objects}/PrecompiledHeaders", "-showBuildTimingSummary", "build"],
        "xbb": [str(xbb), "build", "--project", str(project), "--target", "RunnersHeart",
                "--configuration", "Debug", "--sdk", "iphonesimulator", "--build-dir", str(area / "output"),
                "--no-profile", "--verbose"],
    }


def timed(command, cwd, log):
    print(f"  {log.name}", flush=True)
    # Keep driver remarks from splitting long Swift command lines mid-write.
    with log.open("wb") as sink, tempfile.TemporaryFile(dir=log.parent) as errors:
        started_at = time.time()
        start = time.perf_counter_ns()
        result = subprocess.run(command, cwd=cwd, stdout=sink, stderr=errors)
        seconds = (time.perf_counter_ns() - start) / 1e9
        errors.seek(0)
        sink.write(b"\n" + errors.read())
    record = {"started_at_unix": started_at, "seconds": seconds, "log": log.name, "exit_code": result.returncode}
    print(f"    {seconds:.3f} s, exit {result.returncode}", flush=True)
    return record


def check_build(record, log):
    data = log.read_text(errors="replace")
    record["warnings"] = len(re.findall(r"\bwarning:\s", data, re.I))
    record["errors"] = len(re.findall(r"\berror:\s", data, re.I))
    seeds = re.findall(r" -driver-batch-seed (\d+)\b", data)
    if seeds:
        record["batch_seeds"] = sorted(map(int, seeds))
    summaries = re.findall(r"Found (\d+) violations?, (\d+) serious in (\d+) files?", data)
    record["lint_files"] = [int(n) for _, _, n in summaries]
    record["lint_violations"] = [int(n) for n, _, _ in summaries]
    if (record["exit_code"] or record["warnings"] or record["errors"] or not summaries
            or any(int(n) or int(serious) or int(files) == 0 for n, serious, files in summaries)):
        raise ValueError(f"Build diagnostics or SwiftLint check failed. See {log}")


def check_sources(area, reference, candidate):
    """Compare each source membership, including generated Swift symbol files."""
    def normalize(path, root):
        try:
            return str(path.relative_to(root))
        except ValueError:
            if path.name.startswith("Generated") and path.is_relative_to(area):
                return "<generated>/" + path.name
            raise ValueError(f"Unexpected source path {path}")

    lists = list((area / "DerivedData/Build/Intermediates.noindex").rglob("*.SwiftFileList"))
    if len(lists) != 4:
        raise ValueError(f"Expected four Xcode source lists, found {len(lists)}")
    counts = {}
    for path in lists:
        target = path.stem
        key = hashlib.sha256(json.dumps(target, ensure_ascii=False).encode()).hexdigest()
        filename, = (area / "output/.xbb-state").glob(f"*/{key}/intent-metadata/sources.txt")
        expected = sorted(normalize(Path(name), reference) for name in shlex.split(path.read_text()))
        actual = sorted(normalize(Path(name), candidate) for name in filename.read_text().splitlines())
        if expected != actual:
            raise ValueError(f"Different Swift inputs for {target}: {set(expected) ^ set(actual)}")
        counts[target] = {"project": sum(not n.startswith("<generated>") for n in expected),
                          "generated": sum(n.startswith("<generated>") for n in expected)}
    return counts


def measure(result, idx, args, source, session, cache):
    area = session / f"round-{idx:02d}"
    area.mkdir()
    order = list(ENGINES if idx % 2 else reversed(ENGINES))
    row = {"number": idx, "warmup": idx == 0, "order": order, "scenarios": {}}
    result["rounds"].append(row)
    print(f"Round {idx} ({'warmup' if idx == 0 else 'measured'}), {' then '.join(order)}", flush=True)
    builds = commands(args.xbb, source / "RunnersHeart.xcodeproj", area, cache)
    for scenario in SCENARIOS:
        group = {}
        row["scenarios"][scenario] = group
        for engine in order:
            log = session / f"{idx:02d}-{scenario}-{engine}.log"
            group[engine] = timed(builds[engine], source, log)
            check_build(group[engine], log)

        log = session / f"{idx:02d}-{scenario}-verify.log"
        apps = [area / "DerivedData/Build/Products/Debug-iphonesimulator/RunnersHeart.app", area / "output/RunnersHeart.app"]
        group["verification"] = timed([sys.executable, VERIFIER, *apps, "--commit", result["commit"]], source, log)
        if group["verification"]["exit_code"]:
            raise ValueError(f"Bundle comparison failed. See {log}")
        if scenario == "clean":
            row["source_memberships"] = check_sources(area, source, source)
    row["verified"] = True


def summary(rounds):
    measured = [r["scenarios"] for r in rounds if r.get("verified") and not r["warmup"]]
    result = {}
    for scenario in SCENARIOS:
        if not measured:
            continue
        stats = {}
        for engine in ENGINES:
            samples = [r[scenario][engine]["seconds"] for r in measured]
            stats[engine] = {"median_s": statistics.median(samples), "min_s": min(samples), "max_s": max(samples)}
        stats["speedup_ratio"] = stats["xcodebuild"]["median_s"] / stats["xbb"]["median_s"]
        result[scenario] = stats
    return result


def persist(path, result):
    result["summary"] = summary(result["rounds"])
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as tmp:
        json.dump(result, tmp, indent=2)
        tmp.write("\n")
    Path(tmp.name).replace(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xbb", required=True, type=Path)
    parser.add_argument("--runs", default=5, type=int)
    parser.add_argument("--evidence", required=True, type=Path)
    parser.add_argument("--skip-warmup", action="store_true", help="use prewarmed SDK/module caches")
    args = parser.parse_args()
    args.xbb = args.xbb.resolve()
    args.evidence = args.evidence.resolve()
    if args.runs < 1 or not args.xbb.is_file() or not os.access(args.xbb, os.X_OK):
        parser.error("provide an executable xbb and a positive --runs count")
    if "EYEBUILD_DIR" not in os.environ:
        parser.error("run from RunnersHeart using eyebuild run <usage> -- python3 ...")
    repository = Path.cwd()
    if not (repository / "RunnersHeart.xcodeproj/project.xcproj").is_file() or not (repository / ".tools").is_dir():
        parser.error("run from the RunnersHeart checkout with its SwiftLint .tools installed")
    if output("git", "status", "--porcelain", "--untracked-files=normal"):
        parser.error("RunnersHeart must have a clean git status")
    commit = output("git", "rev-parse", "HEAD")
    base = Path(os.environ["EYEBUILD_DIR"]).resolve()
    session = Path(tempfile.mkdtemp(prefix="runners-heart-", dir=base))
    source = session / "src"
    subprocess.run(["git", "clone", "--quiet", "--local", "--shared", ".", source], check=True)
    subprocess.run(["git", "-C", source, "checkout", "--quiet", "--detach", commit], check=True)
    (source / ".tools").symlink_to(repository / ".tools", target_is_directory=True)
    if output("git", "-C", source, "status", "--porcelain"):
        raise ValueError("Disposable checkout must have a clean git status with .tools linked")

    xcode = output("xcodebuild", "-version")
    xcode_build = xcode.split()[-1]
    # Adopt eyebuild's already-warm version-specific pool when present. Otherwise
    # warm an equivalent SDK/module cache in this usage directory across rounds.
    pool = base.parent.parent / ".pools/xcode" / xcode_build
    cache = pool if (pool / "ModuleCache.noindex").is_dir() else base / "sdk-cache" / xcode_build
    cache.mkdir(parents=True, exist_ok=True)
    result = {
        "commit": commit, "runs_requested": args.runs, "warmup_rounds": int(not args.skip_warmup),
        "architecture": platform.machine(), "macos": output("sw_vers", "-productVersion"),
        "hardware": {"model": output("sysctl", "-n", "hw.model"), "chip": output("sysctl", "-n", "machdep.cpu.brand_string"),
                     "logical_cpus": int(output("sysctl", "-n", "hw.logicalcpu")), "memory_bytes": int(output("sysctl", "-n", "hw.memsize"))},
        "xcode": xcode, "swift": output("xcrun", "swiftc", "-version").splitlines()[0],
        "sdk_versions": {sdk: output("xcrun", "--sdk", sdk, "--show-sdk-version") for sdk in ("iphonesimulator", "watchsimulator")},
        "xbb_sha256": hashlib.sha256(args.xbb.read_bytes()).hexdigest(),
        "commands": commands("xbb", Path("src/RunnersHeart.xcodeproj"), Path("<round>"), Path("<module-cache>")),
        "timing": "Elapsed wall seconds including process startup. Verification is timed separately.",
        "caches": {"xcodebuild": "eyebuild shared SDK/module pool" if cache == pool else "shared SDK/module cache under EYEBUILD_DIR",
                   "xbb": "toolchain default SDK/module caches"},
        "speedup_ratio_definition": "median xcodebuild seconds / median xbb seconds",
        "log_directory": session.name, "rounds": [],
    }
    print(f"Logs and build products: {session}", flush=True)
    persist(args.evidence, result)
    for idx in range(int(args.skip_warmup), args.runs + 1):
        try:
            measure(result, idx, args, source, session, cache)
        finally:
            persist(args.evidence, result)
        if idx:
            print(json.dumps(result["summary"]), flush=True)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
