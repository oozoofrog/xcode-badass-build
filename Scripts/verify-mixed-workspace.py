#!/usr/bin/env python3
"""Build the wide fixture with static frameworks, install ordering and two real host plugins."""

import argparse
from collections import Counter
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess

scale = runpy.run_path(str(Path(__file__).with_name("verify-scale.py")))
app = scale["APP"]
frameworks = scale["FRAMEWORKS"]
hosts = scale["HOSTS"]
shared = frameworks[159:170]
static = set(frameworks[115:120] + shared + frameworks[212:256])


class MixedProject(scale["Project"]):
    excluded = {app, *scale["EXTENSIONS"], *frameworks[72:114], *frameworks[120:159], *frameworks[170:210]}
    vendor = None

    def target(self, name):
        super().target(name)

        def entry(key):
            return self.objects[scale["identifier"](self.index, key + "/" + name)]

        settings = entry("config")["buildSettings"]
        if name in self.excluded:
            patterns = ["$(inherited)", "*.ignore.swift", "$(FEATURE_EXCLUDED_FILES_$(BUILD_FLAVOR))"]
            settings.update(EXCLUDED_SOURCE_FILE_NAMES=patterns, FEATURE_EXCLUDED_FILES_ON="Optional.framework",
                            FEATURE_EXCLUDED_FILES_OFF="", FEATURE_EXCLUDED_FILES_="")
        if name in static:
            settings["MACH_O_TYPE"] = "staticlib"
        if name in shared:
            # The original phone fixture orders an iOS-only resource bundle.
            for file in entry("phase/install0")["files"]:
                self.objects[file]["platformFilter"] = "ios"
        if name in frameworks[:72]:
            phase = entry("phase/install0")
            phase["name"] = "Dependencies"
            phase["files"].append(self.add("order/" + name, "PBXBuildFile", fileRef=self.reference("Kit115")))
        if name == "Kit211" and self.vendor:
            path, identity = self.vendor
            ref = self.add("vendor", "PBXFileReference", path=path, sourceTree="SOURCE_ROOT",
                           lastKnownFileType="wrapper.xcframework", expectedSignature=identity)
            self.children.append(ref)
            entry("phase/link")["files"].append(self.add("sdk", "PBXBuildFile", fileRef=ref))
        source = self.root / f"Sources/{name}/{name}.swift"
        if name in hosts:
            settings["SUPPORTED_PLATFORMS"] = "$(HOST_PLATFORM)"
            for child in shared:
                link = self.add(f"host/{name}/{child}", "PBXBuildFile", fileRef=self.reference(child))
                entry("phase/link")["files"].append(link)
            source.write_text(f'''import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros
import SwiftCompilerPlugin
import {shared[0]}
public struct TextMacro: ExpressionMacro {{
    public static func expansion(of node: some FreestandingMacroExpansionSyntax,
                                 in context: some MacroExpansionContext) throws -> ExprSyntax {{
        ExprSyntax(literal: "{name}-" + {shared[0]}.message())
    }}
}}
@main struct Plugin: CompilerPlugin {{ let providingMacros: [Macro.Type] = [TextMacro.self] }}
''')
        if name == app:
            embed = entry("phase/embed")
            skip = {self.reference(product) for product in static}
            embed["files"] = [i for i in embed["files"] if self.objects[i]["fileRef"] not in skip]
            declarations = "".join(f'@freestanding(expression) macro text{i}() -> String = '
                                   f'#externalMacro(module: "{host}", type: "TextMacro")\n'
                                   for i, host in enumerate(hosts))
            source.write_text(declarations + source.read_text().replace("let log = [", "let log = [#text0(), #text1(), "))


def exercise(root, xbb, workspace, lint):
    common = ["--workspace", workspace, "--configuration", scale["CONFIG"], "--target", app, "--sdk", "iphonesimulator"]
    subprocess.run([xbb, "inspect", *common, "--preflight", "--to", root / "plan"], cwd=root, check=True)
    report = json.loads((root / "plan/report.json").read_bytes())
    destinations = {(r["id"], r["sdk"]) for r in report["checks"] if r["status"] == "planned"}
    counts = Counter(sdk for _, sdk in destinations)
    if (len(report["checks"]) != 333 or len({i for i, _ in destinations}) != 322
            or counts != {"iphonesimulator": 319, "macosx": 13, "watchsimulator": 1}
            or sum(c["scripts"] for c in report["checks"]) != (137 if lint else 0)):
        raise RuntimeError("Incomplete workspace plan")
    if lint:
        common.append("--allow-scripts")
    source = root / "Sources/Kit115/Kit115.swift"
    stamp = source.stat()
    original = source.read_bytes()
    product = root / "products/Client.app"
    try:
        for step in ("clean", "noop", "edit", "restore"):
            if step in ("edit", "restore"):
                source.write_bytes(original.replace(b"original", b"modified") if step == "edit" else original)
                os.utime(source, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
            trace = root / (step + ".json")
            with (root / (step + ".log")).open("wb") as log:
                subprocess.run([xbb, "build", *common, "--build-dir", "products", "--no-profile",
                                "--report", trace], cwd=root, stdout=log, stderr=log, check=True)
            scale["verify"](product, None, static=static)
            image = (product / app).read_bytes()
            for host in hosts:
                if f"{host}-{shared[0]}-original-message".encode() not in image or list(product.rglob(host)):
                    raise RuntimeError(f"Incorrect expansion or leaked host executable for {host}")
            for name in frameworks[:53]:
                binary = (product / f"Frameworks/{name}.framework/{name}").read_bytes()
                markers = tuple(f"Kit115-{v}-message".encode() in binary for v in ("original", "modified"))
                if markers != (step != "edit", step == "edit"):
                    raise RuntimeError(f"Stale shared implementation in {name} after {step}")
            data = json.loads(trace.read_bytes())
            reasons = Counter(c["reason"] for c in data["compilation"])
            print(step, dict(reasons), flush=True)
            if (len(data["targets"]) != len(destinations)
                    or {(t["workspaceID"], t["sdk"]) for t in data["targets"]} != destinations):
                raise RuntimeError("Built destinations differ from the preflight")
            if sum(t["tool"] == "script" for t in data["tools"]) != (137 if lint and step == "clean" else 0):
                raise RuntimeError("Unexpected number of script runs")
            ids = [c["target"] for c in data["compilation"]]
            if len(set(ids)) != len(ids) or len(ids) != len(destinations) - len(scale["BUNDLES"]):
                raise RuntimeError("Missing compile decisions")
            if step == "clean" and set(reasons) != {"fresh"}:
                raise RuntimeError("The clean build expected fresh outputs")
            if step == "noop" and set(reasons) != {"unchanged"}:
                raise RuntimeError("Unchanged code rebuilt")
            if step in ("edit", "restore"):
                if reasons["source-edit"] != 1 or set(reasons) - {"unchanged", "source-edit", "relink"}:
                    raise RuntimeError("An implementation edit recompiled unrelated code")
                if reasons["relink"] not in (53, 54):
                    raise RuntimeError("Expected the 53 consumers and at most the app to relink")
    finally:
        if source.read_bytes() != original:
            source.write_bytes(original)
            os.utime(source, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xbb", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path, help="New directory")
    parser.add_argument("--swiftlint", action="store_true", help="Also generate the 137 script phases")
    parser.add_argument("--signed-xcframework", type=Path, help="Local static iOS XCFramework with a simulator slice")
    parser.add_argument("--expected-signature", help="Expected Xcode signing identity for that XCFramework")
    args = parser.parse_args()
    lint = shutil.which("swiftlint") if args.swiftlint else None
    if args.swiftlint and not lint:
        parser.error("--swiftlint requires swiftlint")
    if bool(args.signed_xcframework) != bool(args.expected_signature):
        parser.error("Supply both --signed-xcframework and --expected-signature")
    root = args.output.resolve()
    root.mkdir(parents=True)
    if args.signed_xcframework:
        name = args.signed_xcframework.name
        if args.signed_xcframework.suffix != ".xcframework" or not args.signed_xcframework.is_dir():
            parser.error("Expected an .xcframework directory")
        shutil.copytree(args.signed_xcframework, root / name, symlinks=True)
        MixedProject.vendor = (name, args.expected_signature)
    exercise(root, args.xbb.resolve(), scale["fixture"](root, lint, MixedProject), lint)


if __name__ == "__main__":
    main()
