#!/usr/bin/env python3
"""Measure the pinned Pocket Casts PodcastsIntents simulator extension with XBB and optionally Xcode."""

import argparse
import hashlib
import json
from pathlib import Path
import platform
import plistlib
import runpy
import statistics
import subprocess
import tempfile
import time
import xml.etree.ElementTree as ET

HERE = Path(__file__).resolve().parent
REVISION = runpy.run_path(str(HERE / "benchmark-pocket-casts.py"))["REVISION"]
checks = runpy.run_path(str(HERE / "verify-runners-heart.py"))
run, require = checks["run"], checks["require"]
TARGET = "PodcastsIntents"
BUNDLE_ID = "au.com.shiftyjelly.podcasts.PodcastsIntents"
PROBE = "PodcastsIntents/PlayMediaIntentHandler.swift"
OLD, NEW = b"Playing the top episode", b"Playing the XBB episode"
STEPS = ("clean", "noop", "edit", "restore")


def prepare_xcode(src, packages):
    project = src / "podcasts.xcodeproj"
    pinned = (src / "Modules/Package.resolved").read_bytes()
    pins = {p["identity"]: p["state"] for p in json.loads(pinned)["pins"]}
    state = json.loads((packages / "workspace-state.json").read_bytes())["object"]
    local = {d["packageRef"]["identity"]: d["state"]["checkoutState"] for d in state["dependencies"]
             if (packages / "checkouts" / d["subpath"]).is_dir()}
    require(pins == local and state["artifacts"] and all(Path(a["path"]).exists() for a in state["artifacts"]),
            "Provide an existing Xcode package cache matching the pinned checkout")
    lock = project / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    lock.parent.mkdir(parents=True, exist_ok=True)
    lock.write_bytes(pinned)
    # The shared extension scheme also builds the host. Remove it only in the disposable archive.
    scheme = project / f"xcshareddata/xcschemes/{TARGET}.xcscheme"
    tree = ET.parse(scheme)
    entries = tree.find("BuildAction/BuildActionEntries")
    names = [entry.find("BuildableReference").get("BuildableName") for entry in entries]
    require(sorted(names) == [f"{TARGET}.appex", "podcasts.app"], "Unexpected extension scheme")
    entries.remove(entries[names.index("podcasts.app")])
    # The launch and test actions also pull in the host even with only one build entry.
    standalone = ET.Element("Scheme", version="2.0")
    standalone.append(tree.find("BuildAction"))
    ET.ElementTree(standalone).write(scheme.with_name("XBBIntentsOnly.xcscheme"), encoding="utf-8",
                                      xml_declaration=True)
    return lock, pinned


def verify(bundle, edited):
    run("codesign", "--verify", "--deep", "--strict", bundle)
    signature = run("codesign", "-dv", "--verbose=2", bundle, stderr=True).decode().splitlines()
    require("Signature=adhoc" in signature and f"Identifier={BUNDLE_ID}" in signature, "Unexpected signature")
    info = plistlib.loads((bundle / "Info.plist").read_bytes())
    require(info["CFBundleIdentifier"] == BUNDLE_ID and info["CFBundleExecutable"] == TARGET
            and info["CFBundlePackageType"] == "XPC!" and info["DTPlatformName"] == "iphonesimulator"
            and info["MinimumOSVersion"] == "17.0"
            and info["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.intents-service"
            and info["NSExtension"]["NSExtensionPrincipalClass"] == "PodcastsIntents.IntentHandler",
            "Unexpected extension identity or platform")
    executable = bundle / TARGET
    values = checks["executable_metadata"](executable, "IOSSIMULATOR", info)
    require(values["__entitlements"]["application-identifier"] == "PZYM8XX95Q." + BUNDLE_ID
            and values["__entitlements"]["com.apple.security.application-groups"] == ["group.au.com.shiftyjelly.pocketcasts"]
            and values["__ents_der"], "Missing simulator capabilities")
    entitlements = run("codesign", "--display", "--xml", "--entitlements", "-", bundle)
    values["signature"] = plistlib.loads(entitlements) if entitlements else {}
    values["info"] = info
    # Xcode can put the actual extension code in a dylib loaded by a small stub.
    image = executable
    if b"@rpath/PodcastsIntents.debug.dylib " in run("xcrun", "otool", "-L", executable):
        image = bundle / "PodcastsIntents.debug.dylib"
        checks["executable_metadata"](image, "IOSSIMULATOR", info)
    data = image.read_bytes()
    require((OLD in data, NEW in data) == (not edited, edited), f"Stale code in {image.name}")
    locales = list(bundle.glob("*.lproj/Intents.strings"))
    require(len(locales) == 15, "Missing localized intent strings")
    for path in [*locales, bundle / "Base.lproj/Intents.intentdefinition", bundle / "PrivacyInfo.xcprivacy"]:
        require(path.stat().st_size > 0, f"Empty resource {path.name}")
        values[str(path.relative_to(bundle))] = checks["resource"](path)
    return values, image.name


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", required=True, type=Path, help="Local Pocket Casts checkout at the pinned revision")
    parser.add_argument("--output", required=True, type=Path, help="New directory outside the checkout")
    parser.add_argument("--reference", type=Path, help="Existing Xcode Debug PodcastsIntents.appex to compare")
    parser.add_argument("--paired-xcode", action="store_true", help="Run both engines in alternating order")
    parser.add_argument("--packages", type=Path, help="Pre-resolved Xcode SourcePackages for --paired-xcode")
    parser.add_argument("--xbb", type=Path, default=HERE.parent / ".build/release/xbb")
    parser.add_argument("--runs", type=int, default=5, help="Measured rounds after warmup")
    parser.add_argument("--mode", choices=["auto", "incremental", "whole"], default="auto")
    args = parser.parse_args()
    checkout, out, xbb = args.checkout.resolve(), args.output.resolve(), args.xbb.resolve()
    if args.runs < 1 or out.exists() or checkout in out.parents:
        parser.error("Use a positive run count and a new output directory outside the checkout")
    if args.paired_xcode != bool(args.packages):
        parser.error("Use --paired-xcode and --packages together")
    if args.packages:
        packages = args.packages.resolve()
        if checkout in packages.parents or packages == checkout or not (packages / "workspace-state.json").is_file():
            parser.error("Use a populated --packages directory outside the checkout")
    git = ["git", "--no-replace-objects", "-C", checkout]
    require(run(*git, "rev-parse", "HEAD").decode().strip() == REVISION, f"Expected checkout at {REVISION}")
    expected, reference_image = verify(args.reference.resolve(), False) if args.reference else (None, None)
    report = dict(commit=REVISION, target=TARGET, engine="xbb", mode=args.mode, configuration="Debug",
                  xbb_sha256=hashlib.sha256(xbb.read_bytes()).hexdigest(), reference_image=reference_image,
                  macos=platform.mac_ver()[0], chip=run("sysctl", "-n", "machdep.cpu.brand_string").decode().strip(),
                  swift=run("xcrun", "swiftc", "--version").decode().splitlines()[0],
                  sdk=run("xcrun", "--sdk", "iphonesimulator", "--show-sdk-version").decode().strip(),
                  probe=PROBE, runs_requested=args.runs, rounds=[])
    out.mkdir(parents=True)
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        src = Path(tmp)
        # Read only committed files. Never copy local credentials or package build directories.
        archive = src / "source.tar"
        run(*git, "archive", "--format=tar", "--output", archive, REVISION)
        run("tar", "-xf", archive, "-C", src)
        archive.unlink()
        engines = ["xbb"]
        if args.paired_xcode:
            lock, pinned = prepare_xcode(src, packages)
            engines.append("xcodebuild")
            report.update(engine="paired", arch="arm64", xcode=run("xcodebuild", "-version").decode().strip(),
                          lock_sha256=hashlib.sha256(pinned).hexdigest(), indexing=False, coverage=False)
            cache = out / "SDKCache"
            cache.mkdir()
            common = ["xcodebuild", "-project", src / "podcasts.xcodeproj", "-scheme", "XBBIntentsOnly",
                      "-configuration", "Debug", "-destination", "generic/platform=iOS Simulator",
                      "-clonedSourcePackagesDirPath", packages, "-disableAutomaticPackageResolution",
                      "-onlyUsePackageVersionsFromResolvedFile", "-skipPackageUpdates",
                      "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES", "COMPILER_INDEX_STORE_ENABLE=NO",
                      "ENABLE_CODE_COVERAGE=NO", f"MODULE_CACHE_DIR={cache}/ModuleCache.noindex",
                      f"SDK_STAT_CACHE_DIR={cache}", f"SECRETS_DIR={out}/no-secrets"]
        probe = src / PROBE
        original = probe.read_bytes()
        require(original.count(OLD) == 1 and NEW not in original, "Unexpected probe source")

        def measure(engine, index):
            nonlocal expected
            samples = {}
            with tempfile.TemporaryDirectory(dir=out) as directory:
                build = Path(directory)
                if engine == "xbb":
                    command = [xbb, "build", "--project", src / "podcasts.xcodeproj", "--target", TARGET,
                               "--sdk", "iphonesimulator", "--configuration", "Debug", "--mode", args.mode,
                               "--build-dir", build, "--state-dir", build / "profiles"]
                    products = build
                else:
                    command = common + ["-derivedDataPath", build, "build"]
                    products = build / "Build/Products/Debug-iphonesimulator"
                for step in STEPS:
                    if step == "edit":
                        probe.write_bytes(original.replace(OLD, NEW))
                    elif step == "restore":
                        probe.write_bytes(original)
                    prefix = f"{index:02d}-{engine}" if args.paired_xcode else f"{index:02d}"
                    log = out / f"{prefix}-{step}.log"
                    with log.open("wb") as output:
                        started_at = time.time()
                        start = time.monotonic()
                        proc = subprocess.run(command, cwd=src, stdout=output, stderr=subprocess.STDOUT)
                        seconds = time.monotonic() - start
                    require(proc.returncode == 0, f"Build failed, see {log}")
                    if args.paired_xcode:
                        require(lock.read_bytes() == pinned == (src / "Modules/Package.resolved").read_bytes(),
                                f"Package.resolved changed at {log.name}")
                        require(not (products / "podcasts.app").exists(), f"Unexpected host app at {log.name}")
                    values, image = verify(products / f"{TARGET}.appex", step == "edit")
                    if expected is None:
                        expected = values
                    require(values == expected, f"Metadata, entitlements or resources differ at {log.name}")
                    samples[step] = dict(started_at_unix=started_at, seconds=seconds, verified_image=image, log=log.name)
                    print(f"{prefix} {step} {seconds:.3f}s", flush=True)
            return samples

        for index in range(args.runs + 1):
            order = engines if index % 2 else engines[::-1]
            samples = {engine: measure(engine, index) for engine in order}
            row = dict(warmup=index == 0, samples=samples if args.paired_xcode else samples["xbb"])
            if args.paired_xcode:
                row["order"] = order
            report["rounds"].append(row)
            if index:
                medians = {}
                for engine in engines:
                    runs = [r["samples"][engine] if args.paired_xcode else r["samples"] for r in report["rounds"][1:]]
                    medians[engine] = {step: statistics.median(r[step]["seconds"] for r in runs) for step in STEPS}
                report["median_seconds"] = medians if args.paired_xcode else medians["xbb"]
            pending = out / "results.tmp"
            pending.write_text(json.dumps(report, indent=2) + "\n")
            pending.replace(out / "results.json")
    print(report["median_seconds"])


if __name__ == "__main__":
    main()
