#!/usr/bin/env python3
"""Generate a Tuist workspace and verify a standalone framework and the dependent app."""

import argparse
import json
from pathlib import Path
import subprocess
import time

CONFIG = "Sandbox(Team)"
OLD = b"workspace-framework-original"
NEW = b"workspace-framework-modified"


def fixture(root):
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
        directory = root / name
        sources = directory / "Sources"
        sources.mkdir(parents=True)
        (sources / ("Source.swift" if swift else "Info.txt")).write_text(swift or "Example")
        deps = ", ".join(f'.project(target: "{d}", path: "../{d}")' for d in dependencies)
        (directory / "Project.swift").write_text(f'''import ProjectDescription
let settings = Settings.settings(base: ["EXCLUDED_SOURCE_FILE_NAMES": "*.ignore.swift"],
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
    feature = imports(app / "Frameworks/Feature.framework/Feature")
    if "@rpath/Feature.framework/Feature" not in client or "@rpath/Core.framework/Core" not in feature:
        raise RuntimeError(f"Missing Client → Feature → Core links in {app}")
    if (app / "Assets.bundle/Info.txt").read_bytes() != resource.read_bytes():
        raise RuntimeError(f"Stale packaged resource in {app}")


def cycle(root, engine, command, products, target):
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
    if client and engine == "xbb":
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
            name = f"{target}-{engine}-{step}"
            seconds[step] = timed(root, name, command)
            subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)
            data = (core / "Core").read_bytes()
            if (OLD in data, NEW in data) != (not core_changed, core_changed):
                raise RuntimeError(f"Stale code after {name}")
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="New directory for fixture, products and logs")
    parser.add_argument("--tuist", type=Path, required=True)
    parser.add_argument("--xbb", type=Path, required=True)
    args = parser.parse_args()
    args.output.mkdir(parents=True)
    root = args.output.resolve()
    fixture(root)
    timed(root, "generate", [args.tuist.absolute(), "generate", "--no-open"])
    xbb = args.xbb.resolve()
    summary = inspect(root, xbb)
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True).strip()
    seconds = {}
    for target in ("Core", "Client"):
        suffix = "" if target == "Core" else "-client"
        derived, out = root / f"derived{suffix}", root / f"xbb{suffix}"
        products = derived / "Build/Products" / f"{CONFIG}-iphonesimulator"
        xcode = ["xcodebuild", "-workspace", "Example.xcworkspace", "-scheme", target, "-configuration", CONFIG,
                 "-destination", "generic/platform=iOS Simulator", "-derivedDataPath", derived,
                 "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES", "COMPILER_INDEX_STORE_ENABLE=NO", "build"]
        source = ["--project", "Core/Core.xcodeproj"] if target == "Core" else ["--workspace", "Example.xcworkspace"]
        build = [xbb, "build", *source, "--target", target, "--configuration", CONFIG,
                 "--sdk", "iphonesimulator", "--build-dir", out, "--no-profile"]
        seconds[target] = {"xcodebuild": cycle(root, "xcodebuild", xcode, products, target),
                           "xbb": cycle(root, "xbb", build, out, target)}
        if target == "Core":
            for tool, folder in [("xcodebuild", products), ("xbb", out)]:
                timed(root, f"{tool}-import", ["xcrun", "swiftc", "-typecheck", "-sdk", sdk, "-target",
                                              "arm64-apple-ios17.0-simulator", "-F", folder, "-module-cache-path",
                                              root / f"{tool}-modules", "Feature/Sources/Source.swift"])
    print(json.dumps({"scope": "single diagnostic cycle per target", "configuration": CONFIG,
                      "summary": summary, "seconds": seconds}, indent=2))


if __name__ == "__main__":
    main()
