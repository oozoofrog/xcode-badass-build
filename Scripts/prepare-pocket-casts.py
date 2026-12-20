#!/usr/bin/env python3
"""Prepare a pinned Pocket Casts checkout and a full simulator build for xbb rebuild."""

import argparse
import os
from pathlib import Path
import runpy
import shlex
import subprocess

HERE = Path(__file__).resolve().parent
prepared = runpy.run_path(str(HERE / "benchmark-prepared-podcasts.py"))
pc = prepared["pc"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, metavar="NEW_ROOT", help="New directory outside XBB, without spaces")
    args = parser.parse_args()
    root = args.root.resolve()
    if args.root.is_symlink() or root.exists() or HERE.parent in root.parents or not root.parent.is_dir():
        parser.error("Choose a new directory outside XBB under an existing parent")
    if any(c.isspace() for c in str(root)):
        parser.error("Pocket Casts build scripts require a path without spaces")
    root.mkdir(mode=0o700)
    src, cache, log = root / "pocket-casts-ios", root / "SDKCache", root / "initial.log"
    cache.mkdir()
    os.environ.pop("CI", None)  # Run the same SwiftLint phase as a local developer.
    for key in ("GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY"):
        os.environ.pop(key, None)
    revision = pc["REVISION"]
    print(f"Preparing Pocket Casts {revision} in {src}", flush=True)
    subprocess.run(["git", "init", "-q", "-b", "trunk", src], cwd=root, check=True)

    def run(*command):
        subprocess.run(command, cwd=src, check=True)

    run("git", "fetch", "-q", "--depth=1", "--no-tags", pc["REPO"], revision)
    run("git", "-c", "core.hooksPath=/dev/null", "checkout", "-q", "--detach", revision)
    run("git", "update-ref", "refs/remotes/origin/trunk", revision)
    run("make", "external_contributor")
    pinned = (src / "Modules/Package.resolved").read_bytes()
    lock = src / prepared["LOCK"]
    lock.parent.mkdir(parents=True, exist_ok=True)
    lock.write_bytes(pinned)
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    subprocess.run(["swift", "package", "resolve", "--force-resolved-versions"], cwd=src / "BuildTools",
                   env=dict(os.environ, SDKROOT=sdk), check=True)

    print(f"Building the full Debug app. Raw Xcode log at {log}", flush=True)
    with log.open("xb") as output:
        result = subprocess.run([
            "xcodebuild", "-project", "podcasts.xcodeproj", "-scheme", "pocketcasts",
            "-configuration", "Debug", "-destination", "generic/platform=iOS Simulator",
            "-derivedDataPath", root / "initial", "-clonedSourcePackagesDirPath", root / "packages",
            "-onlyUsePackageVersionsFromResolvedFile", "-skipPackageUpdates",
            "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES", "COMPILER_INDEX_STORE_ENABLE=NO", "ENABLE_CODE_COVERAGE=NO",
            f"MODULE_CACHE_DIR={cache}/ModuleCache.noindex", f"SDK_STAT_CACHE_DIR={cache}",
            f"SECRETS_DIR={root}/no-secrets", "-showBuildTimingSummary", "build",
        ], cwd=src, stdout=output, stderr=subprocess.STDOUT)
    if result.returncode:
        raise SystemExit(f"Xcode build failed. See {log}")
    pc["require"](lock.read_bytes() == pinned, "Xcode changed Package.resolved")
    prepared["check_checkout"](src)
    pc["verify"](root / "initial/Build/Products/Debug-iphonesimulator/podcasts.app", False)
    local = HERE.parent / ".build/release/xbb"
    xbb = os.environ.get("XBB", str(local) if local.is_file() else "xbb")
    print("Verified the reference app. Run once before editing Swift sources.")
    print(shlex.join([xbb, "rebuild", "--project", str(src / "podcasts.xcodeproj"), "--target", "podcasts",
                      "--sdk", "iphonesimulator", "--build-dir", str(root / "rebuilt"), "--xcode-log", str(log)]))


if __name__ == "__main__":
    main()
