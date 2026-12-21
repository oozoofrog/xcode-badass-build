#!/usr/bin/env python3
"""Exercise the Swift compiler's executable plugin path with a generated Tuist workspace."""

import argparse
import json
from pathlib import Path
import shutil
import subprocess

SYNTAX_IMPORTS = ("SwiftCompilerPlugin", "SwiftSyntaxBuilder", "SwiftSyntaxMacros")


def syntax_project(root, checkout):
    """Map the local targets used by a SwiftSyntax 604.0.0 macro to Tuist products."""
    manifest = json.loads(subprocess.check_output([
        "swift", "package", "--package-path", checkout, "--scratch-path", root / "scratch", "dump-package"]))
    modules = {t["name"]: t for t in manifest["targets"]}
    project = root / "Syntax"
    project.mkdir()
    targets = {}

    def include(name):
        if name in targets:
            return
        module = modules[name]
        children = [dep["byName"][0] for dep in module["dependencies"]]
        for child in children:
            include(child)
        shutil.copytree(checkout / (module.get("path") or f"Sources/{name}"), project / name)
        shim = name == "_SwiftSyntaxCShims"
        product = "staticLibrary" if shim else "staticFramework"
        sources = f'"{name}/**/*.{"c" if shim else "swift"}"'
        headers = ', headers: .headers(public: ["_SwiftSyntaxCShims/include/*.h"])' if shim else ""
        settings = {"SUPPORTED_PLATFORMS": "$(HOST_PLATFORM)", "SWIFT_VERSION": "5.0",
                    "SWIFT_OPTIMIZATION_LEVEL": "-Onone", "GCC_GENERATE_DEBUGGING_SYMBOLS": "NO"}
        if shim:
            settings.update(MODULEMAP_FILE="$(SRCROOT)/_SwiftSyntaxCShims/include/module.modulemap", DEFINES_MODULE="YES")
        else:
            settings["OTHER_SWIFT_FLAGS"] = "$(inherited) -package-name swift_syntax"
        base = ", ".join(f'"{k}": "{v}"' for k, v in settings.items())
        links = ", ".join(f'.target(name: "{child}")' for child in children)
        targets[name] = f'''.target(name: "{name}", destinations: .macOS, product: .{product},
    bundleId: "org.example.{name.strip('_')}", deploymentTargets: .macOS("14.0"),
    sources: [{sources}]{headers}, dependencies: [{links}], settings: .settings(base: [{base}]))'''

    for name in SYNTAX_IMPORTS:
        include(name)
    (project / "Project.swift").write_text('import ProjectDescription\nlet project = Project(name: "Syntax", targets: [\n'
                                          + ",\n".join(targets.values()) + "\n])\n")
    return set(targets)


def fixture(root, helper="staticLibrary", syntax=None):
    modules = syntax_project(root, syntax) if syntax else set()
    projects = ["Client", "API", "Say", "Helpers"]
    dependencies = ['.project(target: "Helpers", path: "../Helpers")']
    if modules:
        projects.append("Syntax")
        dependencies.extend(f'.project(target: "{name}", path: "../Syntax")' for name in SYNTAX_IMPORTS)
    (root / "Tuist.swift").write_text("import ProjectDescription\nlet tuist = Tuist()\n")
    (root / "Workspace.swift").write_text(f'''import ProjectDescription
let workspace = Workspace(name: "Macros", projects: {json.dumps(projects)})
''')
    # Tuist disallows dynamic libraries for .macro. An explicit executable
    # plugin exercises that graph using the same compiler entry point.
    dynamic = helper == "framework"
    for name, destination, product, version, deps in [
        ("Helpers", "macOS", helper, "14.0", ""),
        ("Say", "macOS", "commandLineTool" if dynamic else "macro", "14.0", ", ".join(dependencies)),
        ("API", "iOS", "framework", "17.0", "" if dynamic else '.project(target: "Say", path: "../Say")'),
        ("Client", "iOS", "app", "17.0", '.project(target: "API", path: "../API")'),
    ]:
        directory = root / name
        (directory / "Sources").mkdir(parents=True)
        settings = ""
        if destination == "macOS":
            settings = ', settings: .settings(base: ["SUPPORTED_PLATFORMS": "$(HOST_PLATFORM)"])'
        elif dynamic:
            flags = "$(inherited) -load-plugin-executable $(BUILD_DIR)/Debug/Say#Say"
            settings = f', settings: .settings(base: ["OTHER_SWIFT_FLAGS": "{flags}"])'
        (directory / "Project.swift").write_text(f'''import ProjectDescription
let project = Project(name: "{name}", targets: [
    .target(name: "{name}", destinations: .{destination}, product: .{product},
            bundleId: "org.example.{name}", deploymentTargets: .{destination}("{version}"),
            sources: ["Sources/**"], dependencies: [{deps}]{settings})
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
    return modules


def verify(root, changed, helper_changed=False):
    app = root / "products/Client.app"
    subprocess.run(["codesign", "--verify", "--strict", "--deep", app], check=True)
    if list(app.rglob("Say")) or {p.stem for p in app.rglob("*.framework")} != {"API"}:
        raise RuntimeError("Wrong host or framework products in the simulator application")
    for executable, markers in [(app / "Client", ["expression", "member"]),
                                (app / "Frameworks/API.framework/API", ["expression"])]:
        data = executable.read_bytes()
        if (b"changed-macro-original" in data) != helper_changed:
            raise RuntimeError(f"Stale helper expansion in {executable}")
        for marker in markers:
            actual = tuple(f"{marker}-macro-{suffix}".encode() in data for suffix in ("original", "modified"))
            expected = (False, False) if helper_changed and marker == "expression" else (not changed, changed)
            if actual != expected:
                raise RuntimeError(f"Stale expansion in {executable}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xbb", type=Path, required=True)
    parser.add_argument("--tuist", default="tuist")
    parser.add_argument("--helper", choices=["staticLibrary", "staticFramework", "framework"], default="staticLibrary")
    parser.add_argument("--swift-syntax", type=Path, help="Trusted local swift-syntax 604.0.0 checkout")
    parser.add_argument("--output", type=Path, required=True, help="New directory")
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(parents=True)
    modules = fixture(root, args.helper, args.swift_syntax)
    subprocess.run([args.tuist, "generate", "--no-open"], cwd=root, check=True)
    common = ["--workspace", "Macros.xcworkspace", "--target", "Client"]
    xbb = args.xbb.resolve()

    def build(label, fail=False):
        log = root / (label + ".log")
        with log.open("wb") as stream:
            result = subprocess.run([xbb, "build", *common, "--build-dir", "products", "--allow-scripts",
                                     "--no-profile", "--report", label + ".json"],
                                    cwd=root, stdout=stream, stderr=subprocess.STDOUT)
        if bool(result.returncode) != fail:
            raise RuntimeError(f"Unexpected result, see {log}")
        return log.read_text()

    report = json.loads(subprocess.check_output([xbb, "inspect", *common], cwd=root))
    hosts = modules | {"Say", "Helpers"}
    clients = {"Client", "API"}
    if ({row["target"] for row in report["targets"]} != hosts | clients or
            report["summary"]["features"]["macroReference"]["targets"] != 2):
        raise RuntimeError("Unexpected workspace macro graph")
    plan = json.loads(subprocess.check_output([xbb, "inspect", *common, "--preflight"], cwd=root))
    expected = {(n, "macosx") for n in hosts} | {(n, "iphonesimulator") for n in clients}
    if {(row["name"], row["sdk"]) for row in plan["checks"]} != expected:
        raise RuntimeError("Incorrect host or simulator destination")
    log = build("clean")
    if log.count("[host] Say") != 1:
        raise RuntimeError("Expected a single shared plugin")
    if modules:
        host, = (root / "products").rglob("Say")
        if b"libSwiftSyntax" in subprocess.check_output(["otool", "-L", host]):
            raise RuntimeError("The plugin also linked a toolchain copy of SwiftSyntax")
    verify(root, False)
    if build("noop").count("[reuse code]") != len(expected):
        raise RuntimeError("Unexpected work in the unchanged build")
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
    original = helper.read_text()
    helper.write_text('public func prefix() -> String { "changed-macro-" }')
    if build("helper").count("[reuse code]") != len(modules):
        raise RuntimeError("A helper edit rebuilt unrelated modules or missed a macro consumer")
    verify(root, False, helper_changed=True)
    helper.write_text(original)
    build("helper-restore")
    verify(root, False)
    if build("restored").count("[reuse code]") != len(expected):
        raise RuntimeError("Unexpected work after restoring the helper")
    print(f"Verified executable Swift macros, transitive imports, edits and failure recovery in {root}")


if __name__ == "__main__":
    main()
