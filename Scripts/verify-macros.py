#!/usr/bin/env python3
"""Exercise the Swift compiler's executable plugin path with a generated Tuist workspace."""

import argparse
import json
import plistlib
from pathlib import Path
import subprocess


def fixture(root):
    (root / "Tuist.swift").write_text("import ProjectDescription\nlet tuist = Tuist()\n")
    (root / "Workspace.swift").write_text('''import ProjectDescription
let workspace = Workspace(name: "Macros", projects: ["Client", "API", "Say", "Helpers"])
''')
    for name, destination, product, version, deps in [
        ("Helpers", "macOS", "staticLibrary", "14.0", ""),
        ("Say", "macOS", "macro", "14.0", '.project(target: "Helpers", path: "../Helpers")'),
        ("API", "iOS", "framework", "17.0", '.project(target: "Say", path: "../Say")'),
        ("Client", "iOS", "app", "17.0", '.project(target: "API", path: "../API")'),
    ]:
        directory = root / name
        (directory / "Sources").mkdir(parents=True)
        (directory / "Project.swift").write_text(f'''import ProjectDescription
let project = Project(name: "{name}", targets: [
    .target(name: "{name}", destinations: .{destination}, product: .{product},
            bundleId: "org.example.{name}", deploymentTargets: .{destination}("{version}"),
            sources: ["Sources/**"], dependencies: [{deps}])
])
''')
    (root / "Helpers/Sources/Helpers.swift").write_text('public func prefix() -> String { "expression-macro-" }')
    (root / "Say/Sources/Say.swift").write_text('''import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros
import SwiftCompilerPlugin
import Helpers

public struct Greeting: ExpressionMacro {
    public static func expansion(of node: some FreestandingMacroExpansionSyntax,
                                 in context: some MacroExpansionContext) throws -> ExprSyntax {
        ExprSyntax(literal: prefix() + "original")
    }
}
public struct Greet: MemberMacro {
    public static func expansion(of node: AttributeSyntax, providingMembersOf decl: some DeclGroupSyntax,
                                 conformingTo protocols: [TypeSyntax],
                                 in context: some MacroExpansionContext) throws -> [DeclSyntax] {
        [#"static let value = "member-macro-original""#]
    }
}
@main struct SayPlugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = [Greeting.self, Greet.self]
}
''')
    (root / "API/Sources/API.swift").write_text('''@freestanding(expression)
public macro greeting() -> String = #externalMacro(module: "Say", type: "Greeting")
@attached(member, names: named(value))
public macro hello() = #externalMacro(module: "Say", type: "Greet")
public func fromFramework() -> String { #greeting() }
''')
    (root / "Client/Sources/Delegate.swift").write_text('''import API
import UIKit
@hello struct Test {}
@main final class Delegate: UIResponder, UIApplicationDelegate {
    let text = Test.value + #greeting() + fromFramework()
}
''')


def verify(root, changed):
    app = root / "products/Client.app"
    subprocess.run(["codesign", "--verify", "--strict", "--deep", app], check=True)
    if list(app.rglob("Say")):
        raise RuntimeError("Embedded a host executable in the simulator application")
    for executable, markers in [(app / "Client", ["expression", "member"]),
                                (app / "Frameworks/API.framework/API", ["expression"])]:
        data = executable.read_bytes()
        for marker in markers:
            if ((marker + "-macro-original").encode() in data,
                    (marker + "-macro-modified").encode() in data) != (not changed, changed):
                raise RuntimeError(f"Stale expansion in {executable}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xbb", type=Path, required=True)
    parser.add_argument("--tuist", default="tuist")
    parser.add_argument("--output", type=Path, required=True, help="New directory")
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(parents=True)
    fixture(root)
    subprocess.run([args.tuist, "generate", "--no-open"], cwd=root, check=True)
    common = ["--workspace", "Macros.xcworkspace", "--target", "Client"]
    xbb = args.xbb.resolve()

    def build(label, fail=False):
        log = root / (label + ".log")
        with log.open("wb") as stream:
            result = subprocess.run([xbb, "build", *common, "--build-dir", "products", "--allow-scripts",
                                     "--no-profile"], cwd=root, stdout=stream, stderr=subprocess.STDOUT)
        if bool(result.returncode) != fail:
            raise RuntimeError(f"Unexpected result, see {log}")
        return log.read_text()

    report = json.loads(subprocess.check_output([xbb, "inspect", *common], cwd=root))
    if ({row["target"] for row in report["targets"]} != {"Client", "API", "Say", "Helpers"} or
            report["summary"]["features"]["macroReference"]["targets"] != 2):
        raise RuntimeError("Unexpected workspace macro graph")
    log = build("clean")
    if log.count("[host] Say") != 1:
        raise RuntimeError("Expected a single shared plugin")
    verify(root, False)
    if build("noop").count("[reuse code]") != 4:
        raise RuntimeError("Unexpected work in the unchanged build")
    # Reproduce the other PBX spelling without requiring a different Tuist release.
    project = root / "Say/Say.xcodeproj/project.pbxproj"
    data = plistlib.loads(subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", project]))
    for obj in data["objects"].values():
        if obj.get("isa") == "PBXNativeTarget" and obj["name"] == "Say":
            obj["productType"] = "com.apple.product-type.tool.host-build"
    project.write_bytes(plistlib.dumps(data))
    source = root / "Say/Sources/Say.swift"
    original = source.read_text()
    source.write_text(original.replace("original", "modified"))
    build("edit")
    verify(root, True)
    source.write_text(original.replace('ExprSyntax(literal: prefix() + "original")',
                                       'throw MacroExpansionErrorMessage("invalid expansion")'))
    if "invalid expansion" not in build("diagnostic", fail=True):
        raise RuntimeError("Expected a macro expansion diagnostic from the client compiler")
    verify(root, True)
    source.write_text(original + '\n#error("invalid plugin")\n')
    if "invalid plugin" not in build("failure", fail=True):
        raise RuntimeError("Expected a compiler diagnostic")
    verify(root, True)
    source.write_text(original)
    build("restore")
    verify(root, False)
    helper = root / "Helpers/Sources/Helpers.swift"
    helper.write_text('public func prefix() -> String { "changed-macro-" }')
    build("helper")
    if b"changed-macro-original" not in (root / "products/Client.app/Client").read_bytes():
        raise RuntimeError("Changing the macro's linked library did not update the app")
    print(f"Verified executable Swift macros, transitive imports, edits and failure recovery in {root}")


if __name__ == "__main__":
    main()
