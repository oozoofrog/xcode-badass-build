#!/usr/bin/env python3
"""Measure main-target Swift rebuilds in a trusted, prepared Pocket Casts checkout.

The source probe is modified in place and restored. Do not use the checkout concurrently.
The reference build supplies dependencies, resources, extensions and the standalone App Clip.
"""

import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import runpy
import signal
import statistics
import subprocess
import time

HERE = Path(__file__).resolve().parent
pc = runpy.run_path(str(HERE / "benchmark-pocket-casts.py"))
require, verify = pc["require"], pc["verify"]
LOCK = "podcasts.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
STEPS = ("noop", "edit", "restore")


def check_checkout(source):
    git = ["git", "--no-optional-locks", "--no-replace-objects", "-C", source]
    head = subprocess.check_output([*git, "rev-parse", "HEAD"], text=True).strip()
    require(head == pc["REVISION"], f"Expected checkout at {pc['REVISION']}")
    status = subprocess.check_output([*git, "status", "--porcelain=v1", "-z", "--untracked-files=all"])
    require(status in (b"", f"?? {LOCK}\0".encode()), "Expected a clean checkout except for the copied Xcode lock")
    lock = source / LOCK
    if lock.exists() or status:
        require(lock.read_bytes() == (source / "Modules/Package.resolved").read_bytes(), "Package lock changed")
    return subprocess.check_output([*git, "show", f"HEAD:{pc['PROBE']}"])


def objects(build):
    stamps = {}
    for folder, dirs, files in os.walk(build):
        dirs[:] = [d for d in dirs if "modulecache" not in d.lower() and not d.endswith(".app")]
        for name in files:
            if name.endswith(".o"):
                path = Path(folder) / name
                stamps[path] = path.stat().st_mtime_ns
    return stamps


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True, help="Original pinned checkout used for the Xcode build")
    parser.add_argument("--reference", type=Path, required=True, help="Prepared Xcode podcasts.app")
    parser.add_argument("--xcode-log", type=Path, required=True, help="Trusted build log from that same checkout")
    parser.add_argument("--xbb", type=Path, default=HERE.parent / ".build/release/xbb")
    parser.add_argument("--output", type=Path, required=True, help="New directory outside the source tree")
    parser.add_argument("--runs", type=int, default=5, help="No-op, edit, restore cycles after one fresh Swift build")
    args = parser.parse_args()
    source, ref, out = args.checkout.resolve(), args.reference.resolve(), args.output.resolve()
    xbb, recipe = args.xbb.resolve(), args.xcode_log.resolve()
    if args.runs < 1 or out.exists() or source in out.parents or ref in out.parents:
        parser.error("Use a positive run count and a new external output directory")
    require(recipe.is_file() and ref.name == "podcasts.app", "Expected the prepared app and its Xcode build log")
    probe = source / pc["PROBE"]
    require(probe.resolve() == probe, "Refusing to edit a symlink")
    original = check_checkout(source)
    require(original.count(pc["ORIGINAL"]) == 1 and pc["EDITED"] not in original, "Probe site changed")
    edited = original.replace(pc["ORIGINAL"], pc["EDITED"])
    require(len(original) == len(edited), "Expected a fixed-size probe edit")
    clip = ref.parent / "Pocket Casts App Clip.app"
    verify(ref, False, clip)
    report = dict(engine="xbb rebuild", scope="prepared main-target Swift", commit=pc["REVISION"],
                  target="podcasts", configuration="Debug", probe=pc["PROBE"], runs_requested=args.runs,
                  macos=platform.mac_ver()[0], arch=platform.machine(),
                  chip=subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
                  swift=subprocess.check_output(["xcrun", "swiftc", "--version"], text=True).splitlines()[0],
                  sdk=subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-version"],
                                              text=True).strip(),
                  xbb_sha256=hashlib.sha256(xbb.read_bytes()).hexdigest(),
                  log_sha256=hashlib.sha256(recipe.read_bytes()).hexdigest(), rounds=[])
    out.mkdir(parents=True)
    build = out / "rebuilt"
    command = [xbb, "rebuild", "--project", source / "podcasts.xcodeproj", "--target", "podcasts",
               "--sdk", "iphonesimulator", "--build-dir", build, "--xcode-log", recipe]

    def measure(index, step):
        before = objects(build)
        log = out / f"{index:02d}-{step}.log"
        with log.open("wb") as output:
            started_at = time.time()
            start = time.monotonic()
            result = subprocess.run(command, cwd=source, stdout=output, stderr=subprocess.STDOUT)
            seconds = time.monotonic() - start
        require(result.returncode == 0, f"Build failed, see {log}")
        after = objects(build)
        require(after and (not before or before.keys() == after.keys()), "Unexpected Swift object inventory")
        rewritten = sum(before.get(p) != t for p, t in after.items())
        app = build / "podcasts.app"
        image = verify(app, step == "edit", clip)
        require((app / "Metadata.appintents/extract.actionsdata").read_bytes() ==
                (ref / "Metadata.appintents/extract.actionsdata").read_bytes(), "App Intents actions changed")
        require({p.parent.name for p in app.glob("*.lproj/nlu.appintents")} ==
                {p.parent.name for p in ref.glob("*.lproj/nlu.appintents")}, "App Intents locales changed")
        print(f"{index:02d} {step} {seconds:.3f}s, {rewritten}/{len(after)} objects written", flush=True)
        return dict(started_at_unix=started_at, seconds=seconds, objects=len(after), rewritten=rewritten,
                    verified_image=image, log=log.name)

    def save():
        temp = out / "results.tmp"
        temp.write_text(json.dumps(report, indent=2) + "\n")
        temp.replace(out / "results.json")

    def interrupt(signum, frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, interrupt)
    with probe.open("r+b") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        require(handle.read() == original, "Probe source differs from the pinned commit")
        offset = original.index(pc["ORIGINAL"])
        try:
            report["fresh_swift"] = measure(0, "fresh-swift")
            save()
            for index in range(1, args.runs + 1):
                require(probe.read_bytes() == original, "Probe was modified externally")
                samples = {"noop": measure(index, "noop")}
                for step, expected, value in [("edit", original, pc["EDITED"]), ("restore", edited, pc["ORIGINAL"])]:
                    require(probe.read_bytes() == expected, "Probe was modified externally")
                    os.pwrite(handle.fileno(), value, offset)
                    samples[step] = measure(index, step)
                report["rounds"].append(samples)
                report["median_seconds"] = {
                    step: statistics.median(row[step]["seconds"] for row in report["rounds"]) for step in STEPS}
                save()
        finally:
            if probe.read_bytes() == edited:
                os.pwrite(handle.fileno(), pc["ORIGINAL"], offset)
            require(probe.read_bytes() == original, "Concurrent edit detected. Check the source before continuing")
    check_checkout(source)
    print(report["median_seconds"])


if __name__ == "__main__":
    main()
