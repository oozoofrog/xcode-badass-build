#!/usr/bin/env python3
"""Build an isolated, generated PBX app and validate products across edits."""

import argparse
import json
from pathlib import Path
import plistlib
import subprocess

PROJECT = r'''import ProjectDescription
let project = Project(name: "Suite", targets: [
    .target(name: "Messages", destinations: .iOS, product: .app, bundleId: "org.example.Messages",
            deploymentTargets: .iOS("17.0"), sources: ["Host.swift"],
            scripts: [
                .pre(script: #"swiftlint lint --quiet --no-cache "$SRCROOT/Host.swift""#, name: "SwiftLint"),
                .pre(script: #"cp "$SCRIPT_INPUT_FILE_0" "$SCRIPT_OUTPUT_FILE_0""#, name: "Generate",
                     inputPaths: ["Banner.txt"], outputPaths: ["$(DERIVED_FILE_DIR)/Banner.txt"]),
                .post(script: #"""
                    set -e
                    test -f "$TARGET_BUILD_DIR/$INFOPLIST_PATH"
                    cp "$DERIVED_FILE_DIR/Banner.txt" "$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/"
                    test ! -e "$SRCROOT/Fail"
                    """#, name: "Install Banner"),
                .post(script: "exit 99", name: "Install only", runForInstallBuildsOnly: true)
            ],
            dependencies: [.target(name: "Glance"), .target(name: "Watch"), .target(name: "StaticKit"),
                           .target(name: "MixedKit")],
            settings: .settings(base: ["SWIFT_OBJC_BRIDGING_HEADER": "$(SRCROOT)/Bridge.h"])),
    .target(name: "CStuff", destinations: .iOS, product: .framework, bundleId: "org.example.CStuff",
            deploymentTargets: .iOS("17.0"), sources: ["Library.m"],
            headers: .headers(public: ["Library.h"], private: ["Private.h"])),
    .target(name: "MixedKit", destinations: .iOS, product: .framework, bundleId: "org.example.MixedKit",
            deploymentTargets: .iOS("17.0"), sources: ["Mixed.swift", "Support.c", "Callback.m"],
            headers: .headers(public: ["Support.h"]), dependencies: [.target(name: "CStuff")],
            settings: .settings(base: ["MODULEMAP_FILE": "$(SRCROOT)/Mixed.modulemap", "SWIFT_INSTALL_OBJC_HEADER": "YES"])),
    .target(name: "Glance", destinations: .iOS, product: .appExtension, bundleId: "org.example.Messages.glance",
            deploymentTargets: .iOS("17.0"),
            infoPlist: .extendingDefault(with: ["NSExtension": .dictionary([
                "NSExtensionPointIdentifier": "com.apple.usernotifications.service",
                "NSExtensionPrincipalClass": "$(PRODUCT_MODULE_NAME).Service"
            ])]), sources: ["Glance.swift"]),
    .target(name: "Watch", destinations: .watchOS, product: .app, bundleId: "org.example.Messages.watchkitapp",
            deploymentTargets: .watchOS("10.0"),
            infoPlist: .extendingDefault(with: ["WKCompanionAppBundleIdentifier": "org.example.Messages"]),
            sources: ["Watch.swift"]),
    .target(name: "StaticKit", destinations: .iOS, product: .staticLibrary, bundleId: "org.example.StaticKit",
            deploymentTargets: .iOS("17.0"), sources: ["StaticKit.swift"])
])
'''

SOURCES = {
    "Tuist.swift": "import ProjectDescription\nlet tuist = Tuist()\n",
    "Project.swift": PROJECT,
    "Banner.txt": "First banner",
    "Library.h": "const char *message(void);\n",
    "Private.h": '#include "Internal.h"\n',
    "Internal.h": '#define MESSAGE "private-header-original"\n',
    "Library.m": '''#import <CStuff/Library.h>
#import "Private.h"
const char *message(void) { return MESSAGE; }
''',
    "Support.h": 'static inline const char *token(void) { return "public-header-original"; }\nint value(void);\n',
    "Support.c": '#include "Support.h"\nint value(void) { return 4; }\n',
    "Mixed.modulemap": 'module MixedKit { header "Support.h" export * }\n',
    "Callback.m": '#import <MixedKit/MixedKit-Swift.h>\nNSString *callback(void) { return [Text get]; }\n',
    "Mixed.swift": """import Foundation
import CStuff

@objc public final class Text: NSObject {
    @objc public static func get() -> String { String(cString: message()) + String(MixedKit.value()) }
}
""",
    "Bridge.h": '#include "BridgeValue.h"\n',
    "BridgeValue.h": 'static inline const char *bridge(void) { return "bridged-value-original"; }\n',
    "Host.swift": """import UIKit
import StaticKit
import MixedKit

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    let text = greeting() + Text.get() + String(cString: token()) + String(cString: bridge())
}
""",
    "Glance.swift": """import UserNotifications

final class Service: UNNotificationServiceExtension {
    let text = "notification-extension-original"
}
""",
    "Watch.swift": """import SwiftUI

@main struct Companion: App {
    var body: some Scene { WindowGroup { Text("watch-companion-original") } }
}
""",
    "StaticKit.swift": 'public func greeting() -> String { "archive-message-original" }\n',
}


def run(root, label, *args, fails=False):
    path = root / (label + ".log")
    with path.open("wb") as output:
        status = subprocess.run(args, cwd=root, stdout=output, stderr=subprocess.STDOUT).returncode
    if bool(status) != fails:
        raise RuntimeError(f"Unexpected exit {status} in {label}, see {path}")
    return path.read_text()


def verify(root, edited=""):
    app = root / "products/Messages.app"
    for folder, binary, platform, marker in [
        (app, "Messages", "iPhoneSimulator", "archive-message"),
        (app / "PlugIns/Glance.appex", "Glance", "iPhoneSimulator", "notification-extension"),
        (app / "Watch/Watch.app", "Watch", "WatchSimulator", "watch-companion"),
        (app / "Frameworks/CStuff.framework", "CStuff", "iPhoneSimulator", "private-header"),
    ]:
        info = plistlib.loads((folder / "Info.plist").read_bytes())
        if info["CFBundleSupportedPlatforms"] != [platform] or info["CFBundleExecutable"] != binary:
            raise RuntimeError(f"Incorrect metadata in {folder}")
        data = (folder / binary).read_bytes()
        if ((marker + "-original").encode() in data, (marker + "-modified").encode() in data) != (
                edited != marker, edited == marker):
            raise RuntimeError(f"Stale executable in {folder}")
        subprocess.run(["codesign", "--verify", "--strict", folder], check=True)
        commands = subprocess.check_output(["xcrun", "vtool", "-show-build", folder / binary], text=True)
        if ("WATCHOSSIMULATOR" if platform == "WatchSimulator" else "IOSSIMULATOR") not in commands:
            raise RuntimeError(f"Incorrect simulator platform in {folder}")
    image = (app / "Messages").read_bytes()
    for name in ("public-header", "bridged-value"):
        if ((name + "-original").encode() in image, (name + "-modified").encode() in image) != (
                edited != name, edited == name):
            raise RuntimeError(f"Stale Swift import of {name}")
    for name in ("CStuff", "MixedKit"):
        if any((app / f"Frameworks/{name}.framework" / item).exists()
               for item in ("Modules", "Headers", "PrivateHeaders")):
            raise RuntimeError(f"Development headers in embedded {name}")
    subprocess.run(["codesign", "--verify", "--strict", "--deep", app], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xbb", type=Path, required=True)
    parser.add_argument("--tuist", default="tuist")
    parser.add_argument("--output", type=Path, required=True, help="New directory")
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(parents=True)
    for name, content in SOURCES.items():
        (root / name).write_text(content)
    run(root, "generate", args.tuist, "generate", "--no-open")
    command = [args.xbb.resolve(), "build", "--workspace", "Suite.xcworkspace", "--sdk", "iphonesimulator",
               "--target", "Messages", "--build-dir", "products", "--no-profile"]
    refused = run(root, "untrusted", *command, fails=True)
    if "--allow-scripts" not in refused or "[script]" in refused:
        raise RuntimeError("Expected script opt-in during preflight")
    command += ["--allow-scripts"]
    run(root, "clean", *command, "--report", "clean.json")
    verify(root)
    log = run(root, "noop", *command, "--report", "noop.json")
    if (log.count("[reuse code]") != 6 or log.count("[up to date]") != 4 or "[clang]" in log
            or "[script] Messages SwiftLint" not in log or "[reuse script] Messages Generate" not in log
            or "[embed] Messages reused 2/2" not in log):
        raise RuntimeError(f"Unexpected rebuild, see {root / 'noop.log'}")
    for name in ("clean", "noop"):
        text = (root / f"{name}.json").read_text()
        report = json.loads(text)
        if (any(value in text for value in (str(root), "Messages", "Glance", "SwiftLint", ".swift", "Info.plist"))
                or not report["success"] or len(report["intervals"]) != 6
                or {node["workspaceID"] for node in report["targets"]} != set(range(6))
                or {event["target"] for event in report["compilation"]} != set(range(6))):
            raise RuntimeError(f"Invalid or unredacted workspace report: {name}")
    review = [args.xbb.resolve(), "review", "--report", "clean.json"]
    if "inspect id" not in run(root, "review", *review):
        raise RuntimeError("Missing inventory mapping in build review")
    if "Code reuse  0 -> 6" not in run(root, "compare", *review, "--compare", "noop.json"):
        raise RuntimeError("Missing comparison between observed builds")
    (root / "products/Messages.app/Frameworks/CStuff.framework/CStuff").write_bytes(b"damaged")
    if "[embed] Messages reused 1/2" not in run(root, "repair", *command):
        raise RuntimeError("Expected a selective repair of the damaged embedded framework")
    verify(root)
    banner = root / "products/Messages.app/Banner.txt"
    (root / "Banner.txt").write_text("Updated banner")
    (root / "Fail").touch()
    failure = run(root, "failure", *command, "--report", "failure.json", fails=True)
    failed = run(root, "review-failure", args.xbb.resolve(), "review", "--report", "failure.json")
    if "Build failed" not in failed or "script exited" not in failed:
        raise RuntimeError("Missing failed script in build review")
    if "Install Banner" not in failure or banner.read_text() != "First banner":
        raise RuntimeError("Failed post-processing replaced the last signed app")
    verify(root)
    (root / "Fail").unlink()
    run(root, "recover", *command)
    if banner.read_text() != "Updated banner":
        raise RuntimeError("Stale resource after script input edit")
    for source, marker in [("Watch.swift", "watch-companion"), ("Glance.swift", "notification-extension"),
                           ("StaticKit.swift", "archive-message"), ("Internal.h", "private-header"),
                           ("Support.h", "public-header"), ("BridgeValue.h", "bridged-value")]:
        path = root / source
        original = path.read_text()
        path.write_text(original.replace("-original", "-modified"))
        log = run(root, "edit-" + source, *command)
        if source == "Internal.h" and "[relink] MixedKit" not in log:
            raise RuntimeError("Expected a link-only update of the mixed framework")
        verify(root, marker)
        path.write_text(original)
        run(root, "restore-" + source, *command)
        verify(root)
    print(f"Verified iOS, watchOS, extension, archive, scripts, C/ObjC, Swift imports and edits in {root}")


if __name__ == "__main__":
    main()
