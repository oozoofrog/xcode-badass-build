#!/usr/bin/env python3
"""Generate a Tuist workspace and verify a standalone framework and the dependent app."""

import argparse
import hashlib
import json
import platform
import plistlib
import statistics
import sys
from pathlib import Path
import subprocess
import time

CONFIG = "Sandbox(Team)"
OLD = b"workspace-framework-original"
NEW = b"workspace-framework-modified"


def fixture(root, static=()):
    targets = {
        "Core": ("framework", [], f'public let greeting = "{OLD.decode()}"'),
        "Assets": ("bundle", [], ""),
        "Feature": ("framework", ["Core"], "import Core\npublic let message = greeting"),
        "Client": ("app", ["Feature", "Assets"],
                   "import UIKit\nimport Feature\n"
                   '@main class AppDelegate: UIResponder, UIApplicationDelegate { let text = Feature.message + "workspace-client-original" }'),
    }
    (root / "Tuist.swift").write_text("import ProjectDescription\nlet tuist = Tuist()\n")
    (root / "Workspace.swift").write_text(
        f'import ProjectDescription\nlet workspace = Workspace(name: "Example", projects: {json.dumps(list(targets))})\n')
    for name, (product, dependencies, swift) in targets.items():
        if name in static:
            product = "staticFramework"
        directory = root / name
        sources = directory / "Sources"
        sources.mkdir(parents=True)
        (sources / ("Source.swift" if swift else "Info.txt")).write_text(swift or "Example")
        deps = ", ".join(f'.project(target: "{d}", path: "../{d}")' for d in dependencies)
        (directory / "Project.swift").write_text(f'''import ProjectDescription
let settings = Settings.settings(base: ["EXCLUDED_SOURCE_FILE_NAMES": "*.ignore.swift",
    "SWIFT_INSTALL_OBJC_HEADER": "YES"],
    configurations: [.debug(name: "{CONFIG}"), .release(name: "Release")])
let project = Project(name: "{name}", settings: settings, targets: [
    .target(name: "{name}", destinations: .iOS, product: .{product}, bundleId: "org.example.{name}",
        deploymentTargets: .iOS("17.0"), infoPlist: .default, {"sources" if swift else "resources"}: ["Sources/**"],
        dependencies: [{deps}], settings: settings)
])
''')
    (root / "Core/Sources/Broken.ignore.swift").write_text('#error("must be excluded")\n')


def timed(root, name, command):
    log = root / f"{name}.log"
    with log.open("wb") as stream:
        start = time.monotonic()
        result = subprocess.run(command, cwd=root, stdout=stream, stderr=subprocess.STDOUT)
        seconds = time.monotonic() - start
    if result.returncode:
        raise RuntimeError(f"{name} failed, see {log}")
    return seconds


def inspect(root, xbb):
    command = [xbb, "inspect", "--workspace", "Example.xcworkspace", "--target", "Client",
               "--configuration", CONFIG]
    report = json.loads(subprocess.check_output(command, cwd=root))
    compact = json.loads(subprocess.check_output(command + ["--summary-only"], cwd=root))
    summary = report["summary"]
    if compact != {"schema": 1, "summary": summary}:
        raise RuntimeError("Workspace summary has inconsistent counts or exposes per-target details")
    if (any(summary[key] != 4 for key in ("workspaceProjects", "reachableProjects", "targets"))
            or summary["standaloneFrameworkCandidates"] != 1
            or summary["features"]["crossProject.link"] != {"targets": 2, "occurrences": 2}):
        raise RuntimeError(f"Unexpected workspace summary: {summary}")
    rows = {row["id"]: row for row in report["targets"]}
    links = {(row["target"], rows[edge["destination"]]["target"])
             for row in rows.values() for edge in row["edges"] if edge["kind"] == "link"}
    candidates = {row["target"] for row in rows.values() if "standaloneSwiftFiles" in row}
    if links != {("Client", "Feature"), ("Feature", "Core")} or candidates != {"Core"}:
        raise RuntimeError(f"Unexpected links or candidates: {links}, {candidates}")
    return summary


def imports(image):
    listing = subprocess.check_output(["xcrun", "otool", "-L", image], text=True)
    return {line.strip().split(" (", 1)[0] for line in listing.splitlines()[1:]}


def verify_app(app, resource, edited):
    image = app / "Client"
    client = imports(image)
    if "@rpath/Client.debug.dylib" in client:
        image = app / "Client.debug.dylib"
        client = imports(image)
    data = image.read_bytes()
    if (b"workspace-client-original" in data, b"workspace-client-modified" in data) != (not edited, edited):
        raise RuntimeError(f"Stale Client code in {image}")
    for name in ("Core", "Feature"):
        directory = app / f"Frameworks/{name}.framework"
        if any((directory / item).exists() for item in ("Modules", "Headers", "PrivateHeaders")):
            raise RuntimeError(f"Unstripped development files in {directory}")
    feature = imports(app / "Frameworks/Feature.framework/Feature")
    if "@rpath/Feature.framework/Feature" not in client or "@rpath/Core.framework/Core" not in feature:
        raise RuntimeError(f"Missing Client → Feature → Core links in {app}")
    subprocess.run(["codesign", "--verify", "--strict", app / "Assets.bundle"], check=True)
    if (app / "Assets.bundle/Info.txt").read_bytes() != resource.read_bytes():
        raise RuntimeError(f"Stale packaged resource in {app}")


def cycle(root, engine, command, products, target, index, starts):
    probe = root / "Core/Sources/Source.swift"
    original = probe.read_bytes()
    app_source = root / "Client/Sources/Source.swift"
    app_text = app_source.read_bytes()
    client = target == "Client"
    bundle = products / ("Client.app" if client else "Core.framework")
    core = bundle / "Frameworks/Core.framework" if client else bundle
    resource = root / "Assets/Sources/Info.txt"
    asset = resource.read_bytes()
    steps = ["clean", "noop", "edit", "restore"]
    if client and engine == "xbb" and index == 0:
        steps += ["framework-edit", "framework-restore", "resource-edit", "resource-restore"]
    seconds = {}
    try:
        for step in steps:
            if client and step in ("edit", "restore"):
                app_source.write_bytes(app_text.replace(b"workspace-client-original", b"workspace-client-modified") if step == "edit" else app_text)
            core_changed = step == ("framework-edit" if client else "edit")
            if core_changed or step == ("framework-restore" if client else "restore"):
                probe.write_bytes(original.replace(OLD, NEW) if core_changed else original)
            if step.startswith("resource-"):
                resource.write_bytes(b"Changed" if step == "resource-edit" else asset)
            name = f"{index:02}-{target}-{engine}-{step}"
            starts[step] = time.time()
            seconds[step] = timed(root, name, command)
            subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)
            data = (core / "Core").read_bytes()
            if (OLD in data, NEW in data) != (not core_changed, core_changed):
                raise RuntimeError(f"Stale code after {name}")
            if b"@(#)PROGRAM:Core  PROJECT:Core-1\n" not in data:
                raise RuntimeError(f"Missing Tuist version string after {name}")
            if not client and step == "clean":
                exports = set(subprocess.check_output(["nm", "-gjU", core / "Core"], text=True).splitlines())
                if not {"_CoreVersionNumber", "_CoreVersionString"} <= exports or not (core / "Headers/Core-Swift.h").is_file():
                    raise RuntimeError(f"Missing framework exports or Swift header after {name}")
            if client:
                verify_app(bundle, resource, step == "edit")
            if engine == "xbb" and (step == "noop" or step.startswith("resource-")):
                log = (root / f"{name}.log").read_text()
                targets = ("Core", "Feature", "Client") if client else ("Core",)
                if ("[swift " in log or any(f"[reuse code] {t}" not in log for t in targets)
                        or (not client and "[up to date] Core" not in log)):
                    raise RuntimeError(f"XBB did not reuse unchanged code for {target}")
    finally:
        for file, contents in [(probe, original), (resource, asset), (app_source, app_text)]:
            if file.read_bytes() != contents:
                file.write_bytes(contents)
    return seconds


def check_link_edits(root, command, products):
    # Feature already imports Core. A direct link changes only the link inputs.
    project = root / "Client/Client.xcodeproj/project.pbxproj"
    original = project.read_bytes()
    document = plistlib.loads(subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", project]))
    objects = document["objects"]
    ref = next(k for k, v in objects.items() if v.get("path") == "Core.framework")
    phase = next(v for v in objects.values() if v["isa"] == "PBXFrameworksBuildPhase")
    objects["XBBLink"] = {"isa": "PBXBuildFile", "fileRef": ref}
    phase["files"].append("XBBLink")
    try:
        for name, contents in [("link-add", plistlib.dumps(document)), ("link-restore", original)]:
            project.write_bytes(contents)
            timed(root, name, command)
            log = (root / f"{name}.log").read_text()
            if "[relink] Client" not in log or "[swift " in log:
                raise RuntimeError(f"Expected only a client relink in {name}")
            app = products / "Client.app"
            link = "@rpath/Core.framework/Core" in imports(app / "Client")
            if link != (name == "link-add"):
                raise RuntimeError(f"Stale direct dependency in {name}")
            subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    finally:
        project.write_bytes(original)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="New directory for fixture, products and logs")
    parser.add_argument("--tuist", type=Path, required=True)
    parser.add_argument("--xbb", type=Path, required=True)
    parser.add_argument("--runs", type=int, default=1, help="Timed pairs per target after one warmup")
    args = parser.parse_args()
    if not 1 <= args.runs <= 30:
        parser.error("--runs must be in 1...30")
    args.output.mkdir(parents=True)
    root = args.output.resolve()
    fixture(root)
    timed(root, "generate", [args.tuist.absolute(), "generate", "--no-open"])
    xbb = args.xbb.resolve()
    summary = inspect(root, xbb)
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True).strip()
    def output(*cmd):
        return subprocess.check_output(cmd, cwd=root, text=True).strip()

    report = dict(configuration=CONFIG, summary=summary, macos=platform.mac_ver()[0],
                  chip=output("sysctl", "-n", "machdep.cpu.brand_string"),
                  xcode=output("xcodebuild", "-version"), swift=output("xcrun", "swiftc", "--version").splitlines()[0],
                  tuist=output(args.tuist.absolute(), "version"), runs=args.runs,
                  xbb_sha256=hashlib.sha256(xbb.read_bytes()).hexdigest(), rounds={}, median_seconds={})
    for target in ("Core", "Client"):
        rows = report["rounds"][target] = []
        source = ["--project", "Core/Core.xcodeproj"] if target == "Core" else ["--workspace", "Example.xcworkspace"]
        for i in range(args.runs + 1):
            derived, out = root / f"derived-{target}-{i}", root / f"xbb-{target}-{i}"
            products = derived / "Build/Products" / f"{CONFIG}-iphonesimulator"
            xcode = ["xcodebuild", "-workspace", "Example.xcworkspace", "-scheme", target, "-configuration", CONFIG,
                     "-destination", "generic/platform=iOS Simulator", "-derivedDataPath", derived,
                     f"MODULE_CACHE_DIR={root}/sdk/ModuleCache.noindex", f"SDK_STAT_CACHE_DIR={root}/sdk",
                     "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES", "COMPILER_INDEX_STORE_ENABLE=NO", "build"]
            build = [xbb, "build", *source, "--target", target, "--configuration", CONFIG,
                     "--sdk", "iphonesimulator", "--build-dir", out, "--no-profile"]
            order = ["xbb", "xcodebuild"] if i % 2 else ["xcodebuild", "xbb"]
            samples, starts = {}, {}
            for engine in order:
                cmd, folder = (build, out) if engine == "xbb" else (xcode, products)
                starts[engine] = {}
                samples[engine] = cycle(root, engine, cmd, folder, target, i, starts[engine])
                if target == "Client" and i == 0 and engine == "xbb":
                    check_link_edits(root, build, out)
                if target == "Core":
                    timed(root, f"{i:02}-{engine}-import", ["xcrun", "swiftc", "-typecheck", "-sdk", sdk, "-target",
                          "arm64-apple-ios17.0-simulator", "-F", folder, "-module-cache-path",
                          root / f"{engine}-modules", "Feature/Sources/Source.swift"])
            rows.append(dict(warmup=i == 0, order=order, samples=samples, started_at_unix=starts))
            print(target, i, samples, file=sys.stderr, flush=True)
        report["median_seconds"][target] = {
            engine: {step: statistics.median(r["samples"][engine][step] for r in rows[1:])
                     for step in ("clean", "noop", "edit", "restore")} for engine in order}
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
