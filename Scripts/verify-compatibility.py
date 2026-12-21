#!/usr/bin/env python3
"""Build an isolated, generated PBX app and validate products across edits."""

import argparse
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
            dependencies: [.target(name: "Glance"), .target(name: "Watch"), .target(name: "StaticKit")]),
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
    "Host.swift": """import UIKit
import StaticKit

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    let text = greeting()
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
    run(root, "clean", *command)
    verify(root)
    log = run(root, "noop", *command)
    if (log.count("[reuse code]") != 4 or log.count("[up to date]") != 2
            or "[script] Messages SwiftLint" not in log or "[reuse script] Messages Generate" not in log):
        raise RuntimeError(f"Unexpected rebuild, see {root / 'noop.log'}")
    banner = root / "products/Messages.app/Banner.txt"
    (root / "Banner.txt").write_text("Updated banner")
    (root / "Fail").touch()
    failure = run(root, "failure", *command, fails=True)
    if "Install Banner" not in failure or banner.read_text() != "First banner":
        raise RuntimeError("Failed post-processing replaced the last signed app")
    verify(root)
    (root / "Fail").unlink()
    run(root, "recover", *command)
    if banner.read_text() != "Updated banner":
        raise RuntimeError("Stale resource after script input edit")
    for source, marker in [("Watch", "watch-companion"), ("Glance", "notification-extension"),
                           ("StaticKit", "archive-message")]:
        path = root / (source + ".swift")
        original = path.read_text()
        path.write_text(original.replace("-original", "-modified"))
        run(root, "edit-" + source, *command)
        verify(root, marker)
        path.write_text(original)
        run(root, "restore-" + source, *command)
        verify(root)
    print(f"Verified iOS, extension, watchOS, archive, scripts, signatures and edit/restore builds in {root}")


if __name__ == "__main__":
    main()
