#!/usr/bin/env python3
"""Check plugins, vendor binaries and a bridging header together in the full scale fixture."""

import argparse
from collections import Counter
import json
from pathlib import Path
import plistlib
import runpy
import shutil
import subprocess

scale = runpy.run_path(str(Path(__file__).with_name("verify-scale.py")))
vendor = runpy.run_path(str(Path(__file__).with_name("verify-xcframework.py")))
LINKS = dict(zip(scale["FRAMEWORKS"][171:177], ["BaseKit"] * 4 + ["DataKit", "DevKit"]))
PLUGINS = dict(zip(LINKS, scale["HOSTS"]))


def integrate(root):
    for name, kind in vendor["KINDS"].items():
        vendor["create"](root, name, kind)
    for plugin in PLUGINS.values():
        (root / f"Sources/{plugin}/{plugin}.swift").write_text(f'''import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros
import SwiftCompilerPlugin

public struct TextMacro: ExpressionMacro {{
    public static func expansion(of node: some FreestandingMacroExpansionSyntax,
                                 in context: some MacroExpansionContext) throws -> ExprSyntax {{
        ExprSyntax(literal: "{plugin}-expansion-original")
    }}
}}
@main struct Plugin: CompilerPlugin {{
    let providingMacros: [Macro.Type] = [TextMacro.self]
}}
''')
    # The deployment-only copy entries express ordering for static dependencies.
    # Only the application embeds the dynamic slice linked by a leaf framework.
    app = scale["APP"]
    for target, name in [*LINKS.items(), (app, "DevKit")]:
        owner = scale["OWNER"][target]
        path = root / f"P{owner:03}.xcodeproj/project.pbxproj"
        project = plistlib.loads(path.read_bytes())
        objects = project["objects"]

        def uid(key):
            return scale["identifier"](owner, key)

        settings = objects[uid("config/" + target)]["buildSettings"]
        ref = uid("vendor/" + name)
        objects[ref] = dict(isa="PBXFileReference", path=name + ".xcframework", sourceTree="SOURCE_ROOT",
                            lastKnownFileType="wrapper.xcframework")
        objects[uid("main")]["children"].append(ref)
        source = root / f"Sources/{target}/{target}.swift"
        if target == app:
            entry = uid("embed/" + name)
            objects[entry] = dict(isa="PBXBuildFile", fileRef=ref,
                                  settings=dict(ATTRIBUTES=["CodeSignOnCopy", "RemoveHeadersOnCopy"]))
            objects[uid("phase/embed/" + app)]["files"].append(entry)
            settings["SWIFT_OBJC_BRIDGING_HEADER"] = f"Sources/{app}/Bridge.h"
            (source.parent / "Bridge.h").write_text('#include "Text.h"\n')
            (source.parent / "Text.h").write_text(
                'static inline const char *bridgeText(void) { return "bridge-header-original"; }\n')
            source.write_text(source.read_text().replace("let log = [", "let log = [String(cString: bridgeText()), "))
        else:
            entries = objects[uid("phase/link/" + target)]["files"]
            # Replace one SDK link per consumer to retain 140 links across 41 targets.
            objects[entries[-1]]["fileRef"] = ref
            if vendor["KINDS"][name] == "static":
                install = objects[uid("phase/install0/" + target)]
                install["name"] = "Embed Static XCFramework Dependencies"
                objects[install["files"][0]]["fileRef"] = ref
            prefix = f"import {name}\n"
            calls = f"String(cString: read{name}()), "
            if plugin := PLUGINS.get(target):
                settings["OTHER_SWIFT_FLAGS"] = ["-load-plugin-executable", f"$BUILD_DIR/{plugin}#{plugin}"]
                prefix += (f'@freestanding(expression)\n'
                           f'macro text() -> String = #externalMacro(module: "{plugin}", type: "TextMacro")\n')
                calls += "#text(), "
            source.write_text(prefix + source.read_text().replace("    [", "    [" + calls, 1))
        path.write_bytes(plistlib.dumps(project))


def verify(app, changed):
    scale["verify"](app, None, extra_frameworks=["DevKit"])
    if any(any(app.rglob(name)) for name in scale["HOSTS"]):
        raise RuntimeError("A host executable was installed in the simulator app")

    def check(binary, prefix, key):
        data = binary.read_bytes()
        for variant in ("original", "modified"):
            if ((prefix + variant).encode() in data) != ((changed == key) == (variant == "modified")):
                raise RuntimeError(f"Wrong {prefix} marker in {binary}")

    def image(name):
        return app / f"Frameworks/{name}.framework/{name}"

    for kit, plugin in PLUGINS.items():
        check(image(kit), plugin + "-expansion-", plugin)
    for kit, name in LINKS.items():
        dynamic = vendor["KINDS"][name] == "dynamic"
        check(image(name if dynamic else kit), name + "-iphonesimulator-", name)
        if dynamic and b"@rpath/DevKit.framework/DevKit" not in image(kit).read_bytes():
            raise RuntimeError("Missing transitive vendor dependency")
    check(app / scale["APP"], "bridge-header-", "bridge")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xbb", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    root, xbb = args.output.resolve(), args.xbb.resolve()
    lint = shutil.which("swiftlint")
    if not lint:
        parser.error("SwiftLint must be on PATH")
    root.mkdir(parents=True)
    workspace = scale["fixture"](root, lint)
    integrate(root)
    scale["inspect"](xbb, workspace, lint, {"developerDirectoryLink": (41, 134), "link.xcframework": (6, 6),
                                           "macroReference": (2, 2)})

    def build(label, changed=None):
        report = root / (label + ".json")
        with (root / (label + ".log")).open("wb") as log:
            subprocess.run([xbb, "build", "--workspace", workspace, "--configuration", scale["CONFIG"],
                            "--target", scale["APP"], "--build-dir", "products", "--allow-scripts", "--no-profile",
                            "--report", report], cwd=root, stdout=log, stderr=subprocess.STDOUT, check=True)
        verify(root / "products/Client.app", changed)
        counts = Counter(c["reason"] for c in json.loads(report.read_bytes())["compilation"])
        print(label, dict(counts), flush=True)
        if sum(counts.values()) != 284 or (label == "noop" and counts["unchanged"] != 284):
            raise RuntimeError("Unexpected work on the unchanged build or missing compilation evidence")
        if label.startswith("bridge-") and counts != {"unchanged": 283, "plan-change": 1}:
            raise RuntimeError("Expected to recompile only the app after a nested bridging header changed")
        if label.startswith("Host") and counts["unchanged"] < 279:
            raise RuntimeError("A macro edit invalidated unrelated targets")
        if label.split("-")[0] in vendor["KINDS"] and (
                not counts["relink"] or counts.keys() - {"unchanged", "relink"}):
            raise RuntimeError("A binary-only vendor update recompiled source files")

    build("clean")
    build("noop")
    paths = {name: root / f"Sources/{name}/{name}.swift" for name in PLUGINS.values()}
    paths["bridge"] = root / "Sources/Client/Text.h"
    for name in vendor["KINDS"]:
        container = root / (name + ".xcframework")
        slices = plistlib.loads((container / "Info.plist").read_bytes())["AvailableLibraries"]
        entry, = [s for s in slices if s.get("SupportedPlatformVariant") == "simulator"]
        paths[name] = container / entry["LibraryIdentifier"] / entry["BinaryPath"]
    for name, path in paths.items():
        original = path.read_bytes()
        try:
            if name in vendor["KINDS"]:
                modified = vendor["binary"](root, name, vendor["SIM"], "modified").read_bytes()
            else:
                modified = original.replace(b"original", b"modified")
            path.write_bytes(modified)
            build(name + "-edit", name)
        finally:
            path.write_bytes(original)
        build(name + "-restore")


if __name__ == "__main__":
    main()
