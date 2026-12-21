#!/usr/bin/env python3
"""Create real dual-platform vendor binaries and verify the selected XCFramework slices."""

import argparse
import os
from pathlib import Path
import platform
import plistlib
import subprocess

KINDS = {"BaseKit": "static", "DevKit": "dynamic", "DataKit": "archive"}
SIM = "iphonesimulator"


def run(*args):
    subprocess.run(args, check=True, stdout=subprocess.DEVNULL)


def binary(directory, name, sdk, variant):
    kind = KINDS[name]
    arch = "arm64" if sdk != SIM else platform.machine()
    target = arch + "-apple-ios17.0" + ("-simulator" if sdk == SIM else "")
    source = directory / f"{name}.c"
    source.write_text(f'const char *read{name}(void) {{ return "{name}-{sdk}-{variant}"; }}\n')
    image = directory / (name if kind == "dynamic" else f"lib{name}.a")
    clang = ["xcrun", "--sdk", sdk, "clang", "-target", target, source]
    if kind == "dynamic":
        run(*clang, "-dynamiclib", f"-Wl,-install_name,@rpath/{name}.framework/{name}", "-o", image)
    else:
        obj = source.with_suffix(".o")
        run(*clang, "-c", "-o", obj)
        run("xcrun", "libtool", "-static", "-o", image, obj)
    return image


def create(root, name, kind):
    args = []
    for sdk in ["iphoneos", SIM]:
        directory = root / sdk / name
        framework = directory / (name + ".framework")
        headers = (directory if kind == "archive" else framework) / "Headers"
        headers.mkdir(parents=True)
        modules = headers if kind == "archive" else framework / "Modules"
        modules.mkdir(exist_ok=True)
        prefix = "" if kind == "archive" else "framework "
        (modules / "module.modulemap").write_text(
            prefix + f'module {name} {{ header "{name}.h" export * }}\n')
        (headers / (name + ".h")).write_text(
            f'const char *read{name}(void);\n'
            f'static inline const char *swift{name}(void) {{ return "{name}-swift-header-original"; }}\n'
            f'static inline const char *objc{name}(void) {{ return "{name}-objc-header-original"; }}\n')
        image = binary(directory, name, sdk, "original")
        if kind == "archive":
            args += ["-library", image, "-headers", headers]
        else:
            (framework / name).write_bytes(image.read_bytes())
            (framework / "Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": "org.example." + name, "CFBundlePackageType": "FMWK",
                "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1",
                "CFBundleName": name, "CFBundleExecutable": name, "MinimumOSVersion": "17.0",
                "CFBundleSupportedPlatforms": ["iPhoneSimulator" if sdk == SIM else "iPhoneOS"],
            }))
            args += ["-framework", framework]
    # Only the fixture producer uses Xcode to wrap the simulated third-party artifacts.
    run("xcodebuild", "-create-xcframework", *args, "-output", root / (name + ".xcframework"))


def fixture(root, tuist):
    for name, kind in KINDS.items():
        create(root, name, kind)
    (root / "Tuist.swift").write_text("import ProjectDescription\nlet tuist = Tuist()\n")
    (root / "Project.swift").write_text('''import ProjectDescription
let project = Project(name: "Example", targets: [
    .target(name: "Example", destinations: .iOS, product: .app, bundleId: "org.example.Host",
            deploymentTargets: .iOS("17.0"), sources: ["Host.swift", "Reader.m"],
            dependencies: [.xcframework(path: "BaseKit.xcframework"),
                           .xcframework(path: "DevKit.xcframework"),
                           .xcframework(path: "DataKit.xcframework")])
])
''')
    (root / "Reader.m").write_text("".join(
        f'@import {name};\nconst char *load{name}(void) {{ return objc{name}(); }}\n' for name in KINDS))
    (root / "Host.swift").write_text('''import UIKit
import BaseKit
import DevKit
import DataKit

@main final class Delegate: UIResponder, UIApplicationDelegate {
    let info = String(cString: readBaseKit()) + String(cString: readDevKit()) + String(cString: readDataKit())
    let headers = [swiftBaseKit(), swiftDevKit(), swiftDataKit()]
}
''')
    run(tuist, "generate", "--no-open", "--path", root)


def verify(app, changed=None, header=None):
    if [path.name for path in (app / "Frameworks").iterdir()] != ["DevKit.framework"]:
        raise RuntimeError("Incorrect framework embed")
    executable = app / "Example"
    dynamic = app / "Frameworks/DevKit.framework/DevKit"
    linked = subprocess.check_output(["xcrun", "otool", "-L", executable], text=True)
    if "@rpath/DevKit.framework/DevKit" not in linked or "BaseKit.framework" in linked:
        raise RuntimeError("Incorrect static/dynamic linkage")
    host = executable.read_bytes()
    for name, kind in KINDS.items():
        for language in ("swift", "objc"):
            for variant in ("original", "modified"):
                marker = f"{name}-{language}-header-{variant}".encode()
                if (marker in host) != ((name == header) == (variant == "modified")):
                    raise RuntimeError(f"Stale {language} header for {name}")
        data = (dynamic if kind == "dynamic" else executable).read_bytes()
        for sdk in [SIM, "iphoneos"]:
            for variant in ["original", "modified"]:
                expected = sdk == SIM and (name == changed) == (variant == "modified")
                if (f"{name}-{sdk}-{variant}".encode() in data) != expected:
                    raise RuntimeError(f"Unexpected slice or stale product for {name}")
    run("codesign", "--verify", "--deep", "--strict", app)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xbb", type=Path, required=True)
    parser.add_argument("--tuist", default="tuist")
    parser.add_argument("--output", type=Path, required=True, help="New directory")
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(parents=True)
    fixture(root, args.tuist)
    app = root / "products/Example.app"

    def build(label, expected, success=True):
        log = root / f"{label}.log"
        with log.open("wb") as stream:
            result = subprocess.run([args.xbb.resolve(), "build", "--workspace", "Example.xcworkspace",
                                     "--target", "Example", "--build-dir", "products", "--no-profile"],
                                    cwd=root, stdout=stream, stderr=subprocess.STDOUT)
        if (result.returncode == 0) != success or expected not in log.read_text():
            raise RuntimeError(f"Unexpected {label} result, see {log}")

    build("clean", "[packaged] Example")
    verify(app)
    build("noop", "[up to date] Example")
    for name in KINDS:
        container = root / (name + ".xcframework")
        info = container / "Info.plist"
        original = info.read_bytes()
        entries = plistlib.loads(original)
        for entry in entries["AvailableLibraries"]:
            sdk = SIM if entry.get("SupportedPlatformVariant") == "simulator" else "iphoneos"
            image = container / entry["LibraryIdentifier"] / entry["BinaryPath"]
            previous = image.read_bytes()
            image.write_bytes(binary(root, name, sdk, "modified").read_bytes())
            reason = "[relink]" if sdk == SIM else "[up to date]"
            build(f"{name}-{sdk}-edit", reason)
            verify(app, name if sdk == SIM else None)
            image.write_bytes(previous)
            build(f"{name}-{sdk}-restore", reason)
            verify(app)
            if sdk == SIM:
                directory = container / entry["LibraryIdentifier"]
                header, = directory.rglob(name + ".h")
                source, stamp = header.read_bytes(), header.stat().st_mtime_ns
                for step, contents in [("edit", source.replace(b"-original", b"-modified")), ("restore", source)]:
                    header.write_bytes(contents)
                    os.utime(header, ns=(stamp, stamp))
                    build(f"{name}-header-{step}", "[clang] Example Reader.m")
                    verify(app, header=name if step == "edit" else None)
                    if header.read_bytes() != contents or header.stat().st_mtime_ns != stamp:
                        raise RuntimeError("Build mutated a vendor input")
        entries["AvailableLibraries"] = [entry for entry in entries["AvailableLibraries"]
                                         if not entry.get("SupportedPlatformVariant")]
        info.write_bytes(plistlib.dumps(entries))
        build(f"{name}-missing", "Expected one iphonesimulator", success=False)
        verify(app)
        info.write_bytes(original)
    print(f"Verified slices, linkage, signing, and same-stamp header edits in Swift and Objective-C in {root}")


if __name__ == "__main__":
    main()
