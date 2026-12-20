#!/usr/bin/env python3
"""Compare the pinned WooCommerce NotificationServiceExtension in Xcode and XBB."""

import argparse
import hashlib
import json
from pathlib import Path
import platform
import plistlib
import runpy
import shlex
import statistics
import subprocess
import tempfile
import time

HERE = Path(__file__).resolve().parent
checks = runpy.run_path(str(HERE / "verify-runners-heart.py"))
run, require = checks["run"], checks["require"]
REVISION = "61f018fcf8f434128fab28f92dd6371f42fe9e77"
TARGET = "NotificationServiceExtension"
SCHEME = "XBBNotificationService"
BUNDLE_ID = f"com.automattic.woocommerce.{TARGET}"
PROBE = f"WooCommerce/{TARGET}/NotificationService.swift"
SOURCES = (PROBE, "WooCommerce/Classes/Extensions/Dictionary+Woo.swift",
           "WooCommerce/Classes/Notifications/PushNotificationRegistrationState.swift",
           "WooCommerce/Classes/Notifications/PushNotificationSharedConstants.swift")
OLD = b"com.woocommerce.delivered-notification-remover"
NEW = OLD.replace(b"delivered", b"xbb-probe")
STEPS = ("clean", "noop", "edit", "restore")
ENGINES = ("xcodebuild", "xbb")


def prepare(src, packages):
    lock = src / "Modules/Package.resolved"
    pinned = lock.read_bytes()
    pins = {p["identity"]: p["state"]["revision"] for p in json.loads(pinned)["pins"]}
    state = json.loads((packages / "workspace-state.json").read_bytes())["object"]
    local = {d["packageRef"]["identity"]: d["state"]["checkoutState"]["revision"] for d in state["dependencies"]
             if "checkoutState" in d["state"] and (packages / "checkouts" / d["subpath"]).is_dir()}
    require(local == pins and all(Path(a["path"]).exists() for a in state["artifacts"]),
            "Provide the pre-resolved Xcode package cache matching Modules/Package.resolved")
    project = src / "WooCommerce/WooCommerce.xcodeproj"
    scheme = project / f"xcshareddata/xcschemes/{SCHEME}.xcscheme"
    scheme.write_text(f"""<Scheme version="2.0">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
<BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES"
  buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="DE158D1D2F31BC8200161712"
  BuildableName="{TARGET}.appex" BlueprintName="{TARGET}" ReferencedContainer="container:WooCommerce.xcodeproj"/>
</BuildActionEntry></BuildActionEntries>
</BuildAction></Scheme>
""")
    return project, lock, pinned


def check_sources(src, build, engine):
    pattern = ("intent-metadata/sources.txt" if engine == "xbb"
               else f"{TARGET}.build/Objects-normal/arm64/{TARGET}.SwiftFileList")
    lists = list(build.rglob(pattern))
    require(len(lists) == 1, f"Expected one source list for {engine}")
    raw = lists[0].read_text()
    files = raw.splitlines() if engine == "xbb" else shlex.split(raw)
    require(sorted(files) == sorted(str(src / p) for p in SOURCES), f"Unexpected {engine} inputs: {files}")


def verify(bundle, edited):
    run("codesign", "--verify", "--deep", "--strict", bundle)
    signature = run("codesign", "-dv", "--verbose=2", bundle, stderr=True).decode().splitlines()
    require("Signature=adhoc" in signature and f"Identifier={BUNDLE_ID}" in signature, "Unexpected signature")
    info = plistlib.loads((bundle / "Info.plist").read_bytes())
    require(info["CFBundleIdentifier"] == BUNDLE_ID and info["CFBundleExecutable"] == TARGET
            and info["CFBundlePackageType"] == "XPC!" and info["DTPlatformName"] == "iphonesimulator"
            and info["MinimumOSVersion"] == "18.0"
            and info["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.usernotifications.service"
            and info["NSExtension"]["NSExtensionPrincipalClass"] == f"{TARGET}.NotificationService",
            "Unexpected service identity or platform")
    image = bundle / TARGET
    values = checks["executable_metadata"](image, "IOSSIMULATOR", info)
    caps = values["__entitlements"]
    require(caps["application-identifier"] == f"PZYM8XX95Q.{BUNDLE_ID}" and values["__ents_der"]
            and caps["com.apple.security.application-groups"] == ["group.com.automattic.woocommerce"]
            and caps["keychain-access-groups"] == ["PZYM8XX95Q.com.automattic.woocommerce"],
            "Missing simulator capabilities")
    entitlements = run("codesign", "--display", "--xml", "--entitlements", "-", bundle)
    values.update(info=info, signature=plistlib.loads(entitlements) if entitlements else {})
    if f"@rpath/{TARGET}.debug.dylib ".encode() in run("xcrun", "otool", "-L", image):
        image = bundle / f"{TARGET}.debug.dylib"
        checks["executable_metadata"](image, "IOSSIMULATOR", info)
    data = image.read_bytes()
    require((OLD in data, NEW in data) == (not edited, edited), f"Stale Swift code in {image.name}")
    return values, image.name


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", required=True, type=Path, help="WooCommerce checkout at the pinned revision")
    parser.add_argument("--packages", required=True, type=Path, help="Pre-resolved Xcode SourcePackages")
    parser.add_argument("--output", required=True, type=Path, help="New output directory outside the checkout")
    parser.add_argument("--xbb", type=Path, default=HERE.parent / ".build/release/xbb")
    parser.add_argument("--runs", type=int, default=5, help="Timed pairs after one warmup pair")
    args = parser.parse_args()
    checkout, out, packages, xbb = (p.resolve() for p in (args.checkout, args.output, args.packages, args.xbb))
    if args.runs < 1 or out.exists() or checkout in out.parents or packages in out.parents:
        parser.error("Use positive runs and a new folder outside the checkout and package cache")
    if checkout in packages.parents or not (packages / "workspace-state.json").is_file():
        parser.error("Use a populated --packages directory outside the checkout")
    git = ["git", "--no-replace-objects", "-C", checkout]
    require(run(*git, "rev-parse", "HEAD").decode().strip() == REVISION, f"Expected checkout at {REVISION}")
    out.mkdir(parents=True)
    cache, home = out / "SDKCache", out / "public-home"
    cache.mkdir()
    home.mkdir()
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        src = Path(tmp)
        archive = src / "source.tar"
        run(*git, "archive", "--format=tar", "--output", archive, REVISION)
        run("tar", "-xf", archive, "-C", src)
        archive.unlink()
        project, lock, pinned = prepare(src, packages)
        probe = src / PROBE
        original = probe.read_bytes()
        require(original.count(OLD) == 1 and NEW not in original and len(OLD) == len(NEW), "Unexpected probe")
        report = dict(commit=REVISION, target=TARGET, engine="paired", configuration="Debug", arch="arm64",
                      xbb_sha256=checks["digest"](xbb), lock_sha256=hashlib.sha256(pinned).hexdigest(),
                      macos=platform.mac_ver()[0], chip=run("sysctl", "-n", "machdep.cpu.brand_string").decode().strip(),
                      xcode=run("xcodebuild", "-version").decode().strip(),
                      swift=run("xcrun", "swiftc", "--version").decode().splitlines()[0],
                      sdk=run("xcrun", "--sdk", "iphonesimulator", "--show-sdk-version").decode().strip(),
                      indexing=False, coverage=False, sources=SOURCES, probe=PROBE, runs_requested=args.runs, rounds=[])
        expected = None
        for index in range(args.runs + 1):
            order = ENGINES if index % 2 == 0 else ENGINES[::-1]
            row = dict(warmup=index == 0, order=order, samples={})
            for engine in order:
                samples = row["samples"][engine] = {}
                with tempfile.TemporaryDirectory(dir=out) as directory:
                    build = Path(directory)
                    if engine == "xbb":
                        cmd = [xbb, "build", "--project", project, "--target", TARGET, "--sdk", "iphonesimulator",
                               "--configuration", "Debug", "--no-profile", "--build-dir", build]
                        products = build
                    else:
                        cmd = ["xcodebuild", "-workspace", src / "WooCommerce.xcworkspace", "-scheme", SCHEME,
                               "-configuration", "Debug", "-destination", "generic/platform=iOS Simulator",
                               "-clonedSourcePackagesDirPath", packages, "-onlyUsePackageVersionsFromResolvedFile",
                               "-skipPackageUpdates", "-derivedDataPath", build, "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES",
                               "COMPILER_INDEX_STORE_ENABLE=NO", "ENABLE_CODE_COVERAGE=NO", f"HOME={home}",
                               f"MODULE_CACHE_DIR={cache}/ModuleCache.noindex", f"SDK_STAT_CACHE_DIR={cache}", "build"]
                        products = build / "Build/Products/Debug-iphonesimulator"
                    for step in STEPS:
                        if step in ("edit", "restore"):
                            probe.write_bytes(original.replace(OLD, NEW) if step == "edit" else original)
                        log = out / f"{index:02d}-{engine}-{step}.log"
                        with log.open("wb") as output:
                            started_at = time.time()
                            start = time.monotonic()
                            proc = subprocess.run(cmd, cwd=src, stdout=output, stderr=subprocess.STDOUT)
                            seconds = time.monotonic() - start
                        require(proc.returncode == 0, f"Build failed, see {log}")
                        require(lock.read_bytes() == pinned and not (products / "WooCommerce.app").exists(),
                                f"Unexpected lock change or host build at {log.name}")
                        if engine == "xbb" and step == "noop":
                            text = log.read_text(errors="replace")
                            require(f"[reuse code] {TARGET}" in text and "[swift " not in text,
                                    f"Unexpected Swift recompile at {log.name}")
                        check_sources(src, build, engine)
                        values, image = verify(products / f"{TARGET}.appex", step == "edit")
                        if expected is None:
                            expected = values
                        require(values == expected, f"Metadata or entitlements differ at {log.name}")
                        samples[step] = dict(started_at_unix=started_at, seconds=seconds,
                                             verified_image=image, log=log.name)
                        print(f"{log.stem} {seconds:.3f}s", flush=True)
            report["rounds"].append(row)
            if index:
                report["median_seconds"] = {
                    e: {k: statistics.median(r["samples"][e][k]["seconds"] for r in report["rounds"][1:])
                        for k in STEPS} for e in ENGINES}
            pending = out / "results.tmp"
            pending.write_text(json.dumps(report, indent=2) + "\n")
            pending.replace(out / "results.json")
    print(report["median_seconds"])


if __name__ == "__main__":
    main()
