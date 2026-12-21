#!/usr/bin/env python3
"""Build an isolated, generated PBX app and validate products across edits."""

import argparse
import json
import os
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
            settings: .settings(base: ["SWIFT_OBJC_BRIDGING_HEADER": "$(SRCROOT)/Bridge.h",
                                      "CODE_SIGN_ENTITLEMENTS": "$(SRCROOT)/Messages.entitlements",
                                      "DEVELOPMENT_TEAM": "EXAMPLE001"])),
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
            ])]), sources: ["Glance.swift"], dependencies: [.target(name: "StaticKit")]),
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
    "Messages.entitlements": plistlib.dumps({"keychain-access-groups": ["$(AppIdentifierPrefix)shared"]}).decode(),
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
import StaticKit

final class Service: UNNotificationServiceExtension {
    let text = "notification-extension-original" + greeting()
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
    if not all(key in image for key in (b"__entitlements", b"__ents_der", b"EXAMPLE001.org.example.Messages",
                                        b"EXAMPLE001.shared")):
        raise RuntimeError("Missing simulator entitlements")
    service = (app / "PlugIns/Glance.appex/Glance").read_bytes()
    if b"_NSExtensionMain" not in service:
        raise RuntimeError("Missing extension entry point")
    if (b"archive-message-original" in service, b"archive-message-modified" in service) != (
            edited != "archive-message", edited == "archive-message"):
        raise RuntimeError("Stale static library in the extension")
    for name in ("public-header", "bridged-value"):
        if ((name + "-original").encode() in image, (name + "-modified").encode() in image) != (
                edited != name, edited == name):
            raise RuntimeError(f"Stale Swift import of {name}")
    for name in ("CStuff", "MixedKit"):
        if any((app / f"Frameworks/{name}.framework" / item).exists()
               for item in ("Modules", "Headers", "PrivateHeaders")):
            raise RuntimeError(f"Development headers in embedded {name}")
    subprocess.run(["codesign", "--verify", "--strict", "--deep", app], check=True)


def check_intents(root, command):
    host = root / "Host.swift"
    original = host.read_text()
    definition = """
import AppIntents

struct Inbox: AppIntent {
    static var title: LocalizedStringResource = "Visit Inbox"
    func perform() async throws -> some IntentResult {
        print("first")
        return .result()
    }
}
"""
    actions = root / "products/Messages.app/Metadata.appintents/extract.actionsdata"
    for step, body, title in [("new", "first", "Visit Inbox"), ("body", "second", "Visit Inbox"),
                              ("title", "second", "Visit Outbox")]:
        host.write_text(original + definition.replace("first", body).replace("Visit Inbox", title))
        log = run(root, "intent-" + step, *command, "--verbose")
        if title.encode() not in actions.read_bytes() or "/appintentsmetadataprocessor " not in log:
            raise RuntimeError("Expected fresh App Intents metadata for " + step)
        if ("/appintentsnltrainingprocessor " in log) != (step != "body"):
            raise RuntimeError("Unexpected App Intents training decision for " + step)
        verify(root)
    archive = root / "StaticKit.swift"
    text = archive.read_text()
    for step, source, marker in [("edit", text.replace("-original", "-modified"), "archive-message"),
                                 ("restore", text, "")]:
        archive.write_text(source)
        log = run(root, "intent-relink-" + step, *command, "--verbose")
        if ("[relink] Messages" not in log or "[relink] Glance" not in log
                or "/appintentsmetadataprocessor " not in log or b"Visit Outbox" not in actions.read_bytes()):
            raise RuntimeError("Expected link-only updates with App Intents metadata")
        verify(root, marker)
    host.write_text(original)
    run(root, "intent-restore", *command)
    if actions.exists():
        raise RuntimeError("Restoring sources left stale intent metadata")
    verify(root)


def tune(root, tool):
    state = root.parent / "state"
    common = ["--workspace", "Suite.xcworkspace", "--target", "Messages", "--state-dir", state]
    before = {name: ((root / name).read_bytes(), (root / name).stat().st_mtime_ns) for name in SOURCES}
    if "--allow-scripts" not in run(root, "tune-untrusted", tool, "tune", *common, fails=True):
        raise RuntimeError("Expected explicit trust before running tuning scripts")
    run(root, "tune", tool, "tune", *common, "--allow-scripts", "--probe", "Host.swift",
        "--rounds", "3", "--candidates", "targets-2,T5:batch-1")
    for name, stamp in before.items():
        path = root / name
        if stamp != (path.read_bytes(), path.stat().st_mtime_ns):
            raise RuntimeError(f"Tuning changed the original {name}")
    folder = root.parent / "export"
    run(root, "export", tool, "export", *common, "--to", folder)
    text = (folder / "report.json").read_text()
    report = json.loads(text)
    if (any(value in text for value in (str(root), "Messages", "Host.swift", "Glance", "SwiftLint"))
            or not report["complete"] or len(report["samples"]) != 36 or len(report["targets"]) != 6):
        raise RuntimeError("Missing or unredacted tuning evidence")
    for sample in report["samples"]:
        if sample.get("failure") or sample["markerPresent"] != (sample["step"] == "edit"):
            raise RuntimeError("Failed workspace tuning probe")
        if "targetBatch" in sample["schedule"]:
            root_job = next(event for event in sample["compilation"] if event["target"] == 5)
            if root_job["mode"] != "incremental" or root_job.get("batches") != 1:
                raise RuntimeError("Expected targeted batching on T5")
    review = run(root, "review-tuning", tool, "review", "--report", folder)
    chosen = review.split("selected = ")[1].splitlines()[0]
    profile = run(root, "profile", tool, "profile", *common, "--verbose", "--allow-scripts")
    if "T5 Messages" not in profile or "Current build schedule = " + chosen not in profile:
        raise RuntimeError("Missing local target mapping or selected profile")
    applied = run(root, "profiled-build", tool, "build", *common, "--allow-scripts",
                  "--build-dir", root.parent / "profiled")
    if "[profile] " + chosen not in applied:
        raise RuntimeError("A verified workspace profile was not applied")
    bypass = run(root, "bypass", tool, "build", *common, "--allow-scripts", "--no-profile",
                 "--build-dir", root.parent / "profiled")
    if "[profile]" in bypass:
        raise RuntimeError("Expected explicit profile bypass")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", root.parent / "profiled/Messages.app"], check=True)

    # Select a file inside the signed app, not just a root executable edit.
    for source, kind in [("Mixed.swift", "framework"), ("Glance.swift", "extension"), ("Watch.swift", "app")]:
        label = "probe-" + kind
        edit = "body" if kind == "framework" else "declaration"
        state = root.parent / label
        trial = [*common[:-1], state]
        run(root, label, tool, "tune", *trial, "--allow-scripts", "--probe", source,
            "--probe-kind", edit, "--rounds", "1", "--candidates", "targets-2")
        target = root.parent / ("export-" + kind)
        run(root, "export-" + label, tool, "export", *trial, "--to", target)
        evidence = json.loads((target / "report.json").read_text())
        owner = evidence["probeTarget"]
        if (owner == len(evidence["targets"]) - 1 or evidence["targets"][owner]["kind"] != kind
                or evidence["probeKind"] != edit or len(evidence["samples"]) != 12 or not evidence["complete"]):
            raise RuntimeError("Wrong probe target or incomplete experiment")
        for sample in evidence["samples"]:
            event, = [item for item in sample["compilation"] if item["target"] == owner]
            if (sample.get("failure") or sample["markerPresent"] != (sample["step"] == "edit")
                    or evidence["probeIndex"] not in event["rewrittenObjects"]):
                raise RuntimeError("Missing probe compilation or marker transition")
        if "probe" not in run(root, "compare-" + label, tool, "review", "--report", folder,
                              "--compare", target, fails=True):
            raise RuntimeError("Compared reports with different probes")
    run(root, "probe-archive", tool, "tune", *common, "--allow-scripts", "--probe", "StaticKit.swift",
        "--rounds", "1", "--candidates", "targets-2", fails=True)
    if any(before[name] != ((root / name).read_bytes(), (root / name).stat().st_mtime_ns) for name in SOURCES):
        raise RuntimeError("Dependency probe touched the original workspace")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xbb", type=Path, required=True)
    parser.add_argument("--tuist", default="tuist")
    parser.add_argument("--output", type=Path, required=True, help="New directory")
    parser.add_argument("--check-tuning", action="store_true", help="Also validate isolated full-workspace tuning")
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(parents=True)
    if args.check_tuning:
        root = root / "checkout"
        root.mkdir()
    for name, content in SOURCES.items():
        (root / name).write_text(content)
    run(root, "generate", args.tuist, "generate", "--no-open")
    if args.check_tuning:
        tune(root, args.xbb.resolve())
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
    if "Build failed" not in failed or "script exited" not in failed or "XBB ScriptPhase.swift:" not in failed:
        raise RuntimeError("Missing failed script in build review")
    if "Install Banner" not in failure or banner.read_text() != "First banner":
        raise RuntimeError("Failed post-processing replaced the last signed app")
    verify(root)
    (root / "Fail").unlink()
    run(root, "recover", *command)
    if banner.read_text() != "Updated banner":
        raise RuntimeError("Stale resource after script input edit")
    # A changed framework can be copied and signed while the app compiles.
    # Neither those copies nor a partial host may replace the old application.
    header, host = root / "Internal.h", root / "Host.swift"
    header_text, host_text = header.read_text(), host.read_text()
    try:
        header.write_text(header_text.replace("-original", "-modified"))
        host.write_text(host_text + '\n#error("intentional host failure")\n')
        if "intentional host failure" not in run(root, "failed-host", *command, fails=True):
            raise RuntimeError("Expected host compilation failure")
        verify(root)
        if any((root / "products/.xbb-state").rglob("stage/Frameworks")):
            raise RuntimeError("Unpublished framework copies survived a failed build")
        host.write_text(host_text)
        run(root, "recovered-host", *command)
        verify(root, "private-header")
    finally:
        header.write_text(header_text)
        host.write_text(host_text)
    run(root, "restored-header", *command)
    verify(root)
    for source, marker in [("Watch.swift", "watch-companion"), ("Glance.swift", "notification-extension"),
                           ("StaticKit.swift", "archive-message"), ("Internal.h", "private-header"),
                           ("Support.h", "public-header"), ("BridgeValue.h", "bridged-value")]:
        path = root / source
        original = path.read_text()
        stamp = path.stat().st_mtime_ns
        path.write_text(original.replace("-original", "-modified"))
        if source.endswith(".h"):
            os.utime(path, ns=(stamp, stamp))
        log = run(root, "edit-" + source, *command)
        if source == "Internal.h" and "[relink] MixedKit" not in log:
            raise RuntimeError("Expected a link-only update of the mixed framework")
        if source == "StaticKit.swift" and ("[relink] Messages" not in log or "[relink] Glance" not in log):
            raise RuntimeError("Expected link-only updates of the app and its extension")
        verify(root, marker)
        path.write_text(original)
        if source.endswith(".h"):
            os.utime(path, ns=(stamp, stamp))
        run(root, "restore-" + source, *command)
        verify(root)
    check_intents(root, command)
    print(f"Verified iOS, watchOS, extension, archive, scripts, C/ObjC, Swift imports and App Intents in {root}")


if __name__ == "__main__":
    main()
