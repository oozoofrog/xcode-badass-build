#!/usr/bin/env python3
"""Measure Pocket Casts on the iOS Simulator in a disposable, pinned checkout."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import statistics
import subprocess
import tempfile
import time

REPO = "https://github.com/Automattic/pocket-casts-ios.git"
REVISION = "0e0d59bfd1eee0cc4085eb9e324a0f601aab0744"
PROBE = "podcasts/AppearanceViewController.swift"
ORIGINAL = b"system theme toggle"
EDITED = b"xbb theme id probe1"
EXTENSIONS = {"NotificationContent", "Share Extension", "WidgetExtension",
              "NotificationExtension", "PodcastsIntents", "PodcastsIntentsUI"}
STEPS = ("clean", "unchanged", "edit", "restore")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def diagnostics(log):
    """Keep aggregate task times separate from elapsed time. Tasks can overlap."""
    warning_lines = 0
    tasks = {}
    pattern = re.compile(rb"^(\w+) \((\d+) tasks?\) \| ([\d.]+) seconds$")
    with log.open("rb") as f:
        for line in f:
            warning_lines += bool(re.search(rb"\bwarning: ", line))
            match = pattern.match(line)
            if match:
                name, count, seconds = match.groups()
                tasks[name.decode()] = {"count": int(count), "total_seconds": float(seconds)}
    return dict(warning_lines=warning_lines, tasks=tasks)


def verify(app, edited, clip=None):
    extensions = list((app / "PlugIns").glob("*.appex"))
    require({p.stem for p in extensions} == EXTENSIONS, "Unexpected extension inventory")
    watch = app / "Watch/Pocket Casts Watch App.app"
    if clip is None:
        clip = app.parent / "Pocket Casts App Clip.app"
    for bundle in [app, watch, clip, *extensions]:
        info = plistlib.loads((bundle / "Info.plist").read_bytes())
        require(os.access(bundle / info["CFBundleExecutable"], os.X_OK), f"Missing executable in {bundle}")
        platform = "watchsimulator" if bundle == watch else "iphonesimulator"
        require(info["DTPlatformName"] == platform, f"Unexpected platform in {bundle}")
    for name in ("InfoPlist.strings", "Localizable.strings", "Intents.strings"):
        require(len(list(app.glob(f"*.lproj/{name}"))) == 15, f"Missing localized {name}")
    for name in ("Assets.car", "Base.lproj/Intents.intentdefinition"):
        require((app / name).stat().st_size > 0, f"Empty resource {name}")
    for bundle in [app, clip]:
        subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)
    image = app / "podcasts"
    if b"podcasts.debug.dylib" in subprocess.check_output(["xcrun", "otool", "-L", image]):
        image = app / "podcasts.debug.dylib"
    data = image.read_bytes()
    require((ORIGINAL in data, EDITED in data) == (not edited, edited), "Stale Swift code in app")
    return image.name


def measure(source, derived, common, logs, index):
    probe = source / PROBE
    original = probe.read_bytes()
    require(original.count(ORIGINAL) == 1 and EDITED not in original, "Probe site changed")
    for name in ("ThemeColor.swift", "ThemeStyle.swift", "Strings+Generated.swift"):
        (source / "podcasts" / name).unlink(missing_ok=True)
    command = common + ["-derivedDataPath", str(derived), "-showBuildTimingSummary", "build"]
    samples = {}
    try:
        for step in STEPS:
            if step == "edit":
                probe.write_bytes(original.replace(ORIGINAL, EDITED))
            elif step == "restore":
                probe.write_bytes(original)
            log = logs / f"{index:02d}-{step}.log"
            with log.open("wb") as output:
                started_at = time.time()
                start = time.monotonic()
                proc = subprocess.run(command, cwd=source, stdout=output, stderr=subprocess.STDOUT)
                seconds = time.monotonic() - start
            require(proc.returncode == 0, f"Build failed, see {log}")
            app = derived / "Build/Products/Debug-iphonesimulator/podcasts.app"
            image = verify(app, step == "edit")
            samples[step] = dict(started_at_unix=started_at, seconds=seconds, verified_image=image,
                                 log=log.name, **diagnostics(log))
            print(f"{index:02d} {step} {seconds:.3f}s, {samples[step]['warning_lines']} warning lines", flush=True)
    finally:
        if probe.read_bytes() != original:
            probe.write_bytes(original)
    return samples


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, type=Path, help="New directory for results and logs")
    parser.add_argument("--packages", type=Path, help="Dedicated Xcode SourcePackages cache")
    parser.add_argument("--runs", type=int, default=5, help="Measured rounds after one warmup")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    out = args.output.resolve()
    if any(c.isspace() for c in str(out)):
        parser.error("Pocket Casts build scripts require an output path without spaces")
    if out.exists():
        parser.error(f"Choose a new output directory. {out} already exists")
    os.environ.pop("CI", None)  # Pocket Casts skips its SwiftLint phase on CI.
    out.mkdir(parents=True)
    packages = args.packages.resolve() if args.packages else out / "packages"
    cache = out / "SDKCache"
    cache.mkdir()
    with tempfile.TemporaryDirectory(dir=out) as temp:
        src = Path(temp) / "source"
        subprocess.run(["git", "init", "-q", "-b", "trunk", src], check=True)

        def run(*command):
            subprocess.run(command, cwd=src, check=True)

        run("git", "fetch", "-q", "--depth=1", "--no-tags", REPO, REVISION)
        run("git", "-c", "core.hooksPath=/dev/null", "checkout", "-q", "--detach", REVISION)
        run("git", "update-ref", "refs/remotes/origin/trunk", REVISION)
        run("make", "external_contributor")
        run("swift", "package", "--package-path", "BuildTools", "resolve", "--force-resolved-versions")
        lock = src / "podcasts.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        lock.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src / "Modules/Package.resolved", lock)
        pinned = lock.read_bytes()
        common = ["xcodebuild", "-project", "podcasts.xcodeproj", "-scheme", "pocketcasts",
                  "-configuration", "Debug", "-destination", "generic/platform=iOS Simulator",
                  "-clonedSourcePackagesDirPath", str(packages), "-onlyUsePackageVersionsFromResolvedFile",
                  "-skipPackageUpdates", "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES",
                  "COMPILER_INDEX_STORE_ENABLE=NO", "ENABLE_CODE_COVERAGE=NO",
                  f"MODULE_CACHE_DIR={cache}/ModuleCache.noindex", f"SDK_STAT_CACHE_DIR={cache}",
                  f"SECRETS_DIR={temp}/no-secrets"]
        run(*common, "-derivedDataPath", temp + "/resolve", "-resolvePackageDependencies")
        require(lock.read_bytes() == pinned, "Xcode changed Package.resolved")
        result = dict(commit=REVISION, scheme="pocketcasts", target="podcasts", engine="xcodebuild",
                      chip=subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
                      macos=platform.mac_ver()[0], arch="arm64", configuration="Debug",
                      sdk=subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-version"],
                                                  text=True).strip(),
                      swiftlint="lint_changed", indexing=False, coverage=False,
                      xcode=subprocess.check_output(["xcodebuild", "-version"], text=True).strip(),
                      swift=subprocess.check_output(["xcrun", "swiftc", "--version"], text=True).splitlines()[0],
                      lock_sha256=hashlib.sha256(lock.read_bytes()).hexdigest(), probe=PROBE,
                      runs_requested=args.runs, rounds=[])
        for index in range(args.runs + 1):
            with tempfile.TemporaryDirectory(dir=temp) as build:
                samples = measure(src, Path(build), common, out, index)
                require(lock.read_bytes() == pinned, "Xcode changed Package.resolved")
            result["rounds"].append(dict(warmup=index == 0, samples=samples))
            measured = result["rounds"][1:]
            if measured:
                result["median_seconds"] = {
                    step: statistics.median(row["samples"][step]["seconds"] for row in measured)
                    for step in STEPS}
            tmp = out / "results.tmp"
            tmp.write_text(json.dumps(result, indent=2) + "\n")
            tmp.replace(out / "results.json")
        print(result["median_seconds"])


if __name__ == "__main__":
    main()
