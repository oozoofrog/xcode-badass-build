#!/usr/bin/env python3
"""Compare host-architecture Debug macOS and iOS Simulator app builds, including process startup."""

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "Fixtures"
SDKS = {"WeatherDesk": "macosx", "Pocket": "iphonesimulator"}
POCKET_MESSAGES = ("No field note is available.", "This field note is unavailable.")
ENGINES = ("xcodebuild", "xbb")
SCENARIOS = ("clean", "edit", "noop")



def options():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fixture", choices=SDKS, default="WeatherDesk")
    parser.add_argument("--extra-files", type=int, default=0,
                        help="add this many Swift data model files to the Pocket copy")
    parser.add_argument("--mode", choices=("auto", "whole", "incremental"), default="auto")
    parser.add_argument("--runs", type=int, default=5, help="measured rounds after one warmup, minimum 5")
    parser.add_argument("--output", type=Path, help="new or empty directory for logs and results.json")
    parser.add_argument("--xbb", type=Path, default=ROOT / ".build" / "release" / "xbb")
    parser.add_argument("--xcode-modules", choices=("explicit", "implicit"), default="implicit",
                        help="baseline SDK module mode (xbb uses implicit modules)")
    args = parser.parse_args()
    if not 0 <= args.extra_files <= 500 or (args.extra_files and args.fixture != "Pocket"):
        parser.error("--extra-files accepts 0...500 for Pocket only")
    if args.runs < 5:
        parser.error("--runs must be at least 5")
    args.xbb = args.xbb.resolve()
    if not args.xbb.is_file() or not os.access(args.xbb, os.X_OK):
        parser.error(f"build the release CLI with 'swift build -c release' or provide --xbb ({args.xbb})")
    if not args.output:
        args.output = Path(tempfile.mkdtemp(prefix="xbb-results-"))
    args.output = args.output.resolve()
    if args.output.exists() and (not args.output.is_dir() or any(args.output.iterdir())):
        parser.error("--output must name a new or empty directory")
    args.output.mkdir(parents=True, exist_ok=True)
    return args


def command_output(*args, timeout=30):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, timeout=timeout)
    if result.returncode:
        raise RuntimeError(f"{args[0]} exited {result.returncode}: {result.stdout.strip()}")
    return result.stdout.strip()


def verify(app, fixture, revision, extra_files):
    pocket = fixture == "Pocket"
    contents = app if pocket else app / "Contents"
    binary = contents / fixture if pocket else contents / "MacOS" / fixture
    with (contents / "Info.plist").open("rb") as handle:
        info = plistlib.load(handle)
    bundle_id = "com.example.PocketFieldNotes" if pocket else "com.example.WeatherDesk"
    required = {"CFBundleIdentifier": bundle_id, "CFBundleExecutable": fixture, "CFBundlePackageType": "APPL"}
    if pocket:
        required.update(CFBundleSupportedPlatforms=["iPhoneSimulator"], MinimumOSVersion="17.0")
    for key, expected in required.items():
        if info.get(key) != expected:
            raise ValueError(f"{key} expected {expected!r}, got {info.get(key)!r}")
    arch = command_output("lipo", "-archs", binary)
    if arch != platform.machine():
        raise ValueError(f"expected host slice {platform.machine()}, got {arch}")
    command_output("codesign", "--verify", "--strict", app)
    signature = command_output("codesign", "-dv", "--verbose=2", app)
    if "Signature=adhoc" not in signature:
        raise ValueError(f"expected ad-hoc signature: {signature}")
    verified = {"architecture": arch, "signature": "adhoc"}
    if pocket:
        version = command_output("xcrun", "vtool", "-show-build", binary).splitlines()
        fields = [line.split() for line in version]
        if ["platform", "IOSSIMULATOR"] not in fields or ["minos", "17.0"] not in fields:
            raise ValueError(f"unexpected Pocket Mach-O deployment target: {version}")
        note = (app / "FirstNote.txt").read_bytes()
        if note != (FIXTURES / fixture / "Pocket" / "FirstNote.txt").read_bytes():
            raise ValueError("Pocket's bundled field note differs from the fixture")
        assets = json.loads(command_output("xcrun", "assetutil", "--info", app / "Assets.car"))
        colors = {item.get("Name") for item in assets if item.get("AssetType") == "Color"}
        if not {"AccentColor", "PocketInk"} <= colors:
            raise ValueError(f"missing Pocket colors in Assets.car: {colors}")
        expected = POCKET_MESSAGES[revision - 1]
        outdated = POCKET_MESSAGES[2 - revision]
        literals = command_output("xcrun", "otool", "-v", "-s", "__TEXT", "__cstring", binary)
        if expected not in literals or outdated in literals:
            raise ValueError(f"expected only revision {revision}'s field note message in {binary}")
        if extra_files:
            for i in range(extra_files):
                if f"field-note-{i:04d}-validated" not in literals:
                    raise ValueError(f"generated rule {i} missing from executable")
        return {**verified, "platform": "IOSSIMULATOR", "minos": "17.0", "message": expected,
                "field_note_sha256": hashlib.sha256(note).hexdigest(), "colors": sorted(colors)}
    probe = command_output(binary, "--probe")
    expected = f"{bundle_id} | Seoul weather station | 480 samples | sum=6080 | revision={revision}"
    if probe != expected:
        raise ValueError(f"unexpected --probe output {probe!r}, expected {expected!r}")
    return {**verified, "probe": probe}


def build_command(engine, args, project, area, cache):
    sdk = SDKS[args.fixture]
    common = ["-project", str(project), "-target", args.fixture, "-configuration", "Debug", "-sdk", sdk]
    if engine == "xbb":
        return [str(args.xbb), "build", "--project", str(project), "--target", args.fixture,
                "--configuration", "Debug", "--sdk", sdk, "--mode",args.mode,"--build-dir", str(area / "output")]
    explicit = "YES" if args.xcode_modules == "explicit" else "NO"
    return ["xcodebuild", *common, f"ARCHS={platform.machine()}", "ONLY_ACTIVE_ARCH=YES",
            "CODE_SIGN_IDENTITY=-", "DEBUG_INFORMATION_FORMAT=dwarf", "SWIFT_OPTIMIZATION_LEVEL=-Onone",
            "COMPILER_INDEX_STORE_ENABLE=NO", "ENABLE_DEBUG_DYLIB=NO",
            f"SWIFT_ENABLE_EXPLICIT_MODULES={explicit}", f"CLANG_ENABLE_EXPLICIT_MODULES={explicit}",
            f"MODULE_CACHE_DIR={cache}", f"SWIFT_EXPLICIT_MODULES_OUTPUT_PATH={cache / 'swift-explicit'}",
            f"CLANG_EXPLICIT_MODULES_OUTPUT_PATH={cache / 'clang-explicit'}",
            f"SYMROOT={area / 'products'}", f"OBJROOT={area / 'objects'}",
            f"CONFIGURATION_BUILD_DIR={area / 'output'}", "build"]


def run_build(result, args, command, project_dir, run, scenario, engine, area, revision):
    log_name = f"{run:02d}-{scenario}-{engine}.log"
    record = {"round": run, "warmup": run == 0, "scenario": scenario, "engine": engine,
              "command": command, "log": log_name, "load_average": os.getloadavg(), "ok": False}
    result["samples"].append(record)
    with (args.output / log_name).open("w") as log:
        # A blocking wait avoids Python's timeout polling delay on very short no-op builds.
        def deadline(signum, frame):
            raise TimeoutError(f"{engine} exceeded the 600s build timeout")

        previous_handler = signal.signal(signal.SIGALRM, deadline)
        signal.alarm(600)
        start = time.perf_counter_ns()
        try:
            finished = subprocess.run(command, cwd=project_dir, stdout=log, stderr=subprocess.STDOUT)
        finally:
            record["seconds"] = (time.perf_counter_ns() - start) / 1e9
            signal.alarm(0)
            signal.signal(signal.SIGALRM, previous_handler)
    record["exit_code"] = finished.returncode
    if finished.returncode:
        raise RuntimeError(f"{engine} exited {finished.returncode}, see {args.output / log_name}")
    record["verification"] = verify(area / "output" / f"{args.fixture}.app", args.fixture, revision, args.extra_files)
    record["ok"] = True
    print(f"{run:2d} {scenario:5s} {engine:10s} {record['seconds']:.4f}s", flush=True)


def write_results(args, result):
    destination = args.output / "results.json"
    temporary = destination.with_suffix(".tmp")
    temporary.write_text(json.dumps(result, indent=2) + "\n")
    temporary.replace(destination)


def add_rules(folder, count):
    """Generate referenced source files in a temporary synchronized group."""
    calls = []
    for i in range(count):
        (folder / f"Rule{i}.swift").write_text(f"""struct Rule{i} {{
    static func check(_ text: String) -> String? {{
        let limit = {50+i}
        guard !text.isEmpty, text.utf8.count < limit else {{ return nil }}
        return "field-note-{i:04d}-validated"
    }}
}}
""")
        calls.append(f"Rule{i}.check(note)")
    view = folder / "FieldNoteView.swift"
    original = view.read_text()
    updated = original.replace('Label(note, systemImage: "leaf")',
                               'Label(note, systemImage: "leaf")\n                    .accessibilityHint(validationHint(note))')
    if updated == original:
        raise ValueError("could not attach validation rules to Pocket")
    view.write_text(updated + "\nprivate func validationHint(_ note: String) -> String {\n"
                    + "    let results: [String?] = [\n        " + ",\n        ".join(calls)
                    + '\n    ]\n    return results.compactMap { $0 }.joined(separator: ", ")\n}\n')


def run_round(result, args, work, run):
    sample = work / f"round-{run:02d}"
    source = sample / args.fixture
    shutil.copytree(FIXTURES / args.fixture, source)
    if args.extra_files:
        add_rules(source / "Pocket", args.extra_files)
    cache = work / "xcode-module-cache"
    cache.mkdir(exist_ok=True)
    project = source / f"{args.fixture}.xcodeproj"
    for engine in ENGINES:
        (sample / engine).mkdir()
    revision = 1
    for scenario in SCENARIOS:
        if scenario == "edit":
            revision = 2
            if args.fixture == "Pocket":
                file = source / "Pocket" / "FieldNoteView.swift"
                original, edited = POCKET_MESSAGES
            else:
                file = source / "Sources" / "ForecastRevision.swift"
                original, edited = "static let value = 1", "static let value = 2"
            text = file.read_text()
            if text.count(original) != 1:
                raise ValueError(f"unexpected revision fixture in {file}")
            file.write_text(text.replace(original, edited))
        # Change the leading side between rounds to counter thermal/cache/order effects.
        for engine in (ENGINES if run % 2 else reversed(ENGINES)):
            area = sample / engine
            command = build_command(engine, args, project, area, cache)
            run_build(result, args, command, source, run, scenario, engine, area, revision)
            write_results(args, result)
    shutil.rmtree(sample)


def summarize(result):
    summary = {}
    for scenario in SCENARIOS:
        row = {}
        for engine in ENGINES:
            values = [s["seconds"] for s in result["samples"] if s["scenario"] == scenario
                      and s["engine"] == engine and not s["warmup"] and s["ok"]]
            row[engine] = {"median_s": statistics.median(values), "min_s": min(values),
                           "max_s": max(values), "n": len(values)}
        ratio = row["xbb"]["median_s"] / row["xcodebuild"]["median_s"]
        row["xbb_fraction_of_xcodebuild"] = ratio
        row["xcodebuild_over_xbb"] = 1 / ratio
        row["at_most_one_third"] = ratio <= 1 / 3
        summary[scenario] = row
        print(f"{scenario}: " + ", ".join(
            f"{key} {row[key]['median_s']:.4f}s [{row[key]['min_s']:.4f}, {row[key]['max_s']:.4f}]"
            for key in ENGINES) + f", ratio {ratio:.3f}")
    return summary


def main():
    args = options()
    print(f"Benchmark output: {args.output}", flush=True)
    work = Path(tempfile.mkdtemp(prefix="xbb-bench-")).resolve()
    fixture = FIXTURES / args.fixture
    result = {"fixture": args.fixture, "extra_files": args.extra_files, "mode": args.mode, "started": datetime.datetime.now(datetime.timezone.utc).isoformat(), "runs": args.runs,
              "warmup_rounds": 1, "xcode_modules": args.xcode_modules, "xbb_modules": "implicit",
              "work_directory": str(work), "cpu_count": os.cpu_count(), "load_before": os.getloadavg(),
              "architecture": platform.machine(), "xbb": str(args.xbb), "samples": [], "errors": 0}
    try:
        result["xbb_sha256"] = hashlib.sha256(args.xbb.read_bytes()).hexdigest()
        result["xcode_version"] = command_output("xcodebuild", "-version")
        result["swift_version"] = command_output("xcrun", "swiftc", "--version")
        result["sdk"] = command_output("xcrun", "--sdk", SDKS[args.fixture], "--show-sdk-path")
        result["macos"] = command_output("sw_vers")
        result["fixture_sha256"] = {str(p.relative_to(fixture)): hashlib.sha256(p.read_bytes()).hexdigest()
                                    for p in sorted(fixture.rglob("*")) if p.is_file()}
        for run in range(args.runs + 1):
            run_round(result, args, work, run)
        result["summary"] = summarize(result)
    except (Exception, KeyboardInterrupt) as exc:
        result["errors"] += 1
        result["error"] = f"{type(exc).__name__}: {exc}"
        if result["samples"] and not result["samples"][-1]["ok"]:
            result["samples"][-1]["error"] = result["error"]
        print(f"Benchmark stopped: {result['error']}. Workspace retained at {work}", file=sys.stderr)
        return 1
    finally:
        result["load_after"] = os.getloadavg()
        result["completed"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
        write_results(args, result)
    shutil.rmtree(work)
    return 0


if __name__ == "__main__":
    sys.exit(main())
