#!/usr/bin/env python3
"""Generate and exercise a public, deterministic wide PBX graph. No application code is required."""

import argparse
import collections
import hashlib
import json
from pathlib import Path
import platform
import plistlib
import resource
import shlex
import shutil
import statistics
import subprocess
import sys
import time

CONFIG = "Sandbox(Team)"
APP = "Client"
FRAMEWORKS = [f"Kit{i:03}" for i in range(271)]
BUNDLES = [f"Pack{i:02}" for i in range(38)]
EXTENSIONS = [f"Widget{i}" for i in range(6)]
LIBRARIES = [f"Local{i}" for i in range(3)]
HOSTS = ["HostOne", "HostTwo"]
WATCH = "Companion"
PROJECTS = 138
KIND = {APP: "application", WATCH: "application"}
KIND.update(dict.fromkeys(FRAMEWORKS, "framework"))
KIND.update(dict.fromkeys(BUNDLES, "bundle"))
KIND.update(dict.fromkeys(EXTENSIONS, "app-extension"))
KIND.update(dict.fromkeys(LIBRARIES, "library.static"))
KIND.update(dict.fromkeys(HOSTS, "tool.host-build"))
PRODUCT = {
    "application": (".app", "wrapper.application"),
    "app-extension": (".appex", "wrapper.app-extension"),
    "framework": (".framework", "wrapper.framework"),
    "bundle": (".bundle", "wrapper.cfbundle"),
    "library.static": (".a", "archive.ar"),
    "tool.host-build": ("", "compiled.mach-o.executable"),
}
OWNER = dict.fromkeys(KIND, 0)
OWNER.update({name: 1 + i % (PROJECTS - 1) for i, name in enumerate(FRAMEWORKS)})
OWNER.update({name: 100 + i for i, name in enumerate(BUNDLES)})
# Keep the edited product reference in the app project so Xcode tracks it
# as a signing input. Each of its 90 linking clients is still cross-project.
OWNER["Kit114"] = 0
CLANG = set(FRAMEWORKS[-59:])
SYNCED = set(FRAMEWORKS[3:128])
INTENTS = {"Kit170": (5, 4), "Widget0": (6, 5), "Widget1": (6, 4)}
CATALOGS = {"Kit190", "Kit191"}
LINKS = collections.defaultdict(list)
RESOURCES = {APP: BUNDLES}
for index, target in enumerate(EXTENSIONS + [FRAMEWORKS[0]]):
    RESOURCES[target] = [BUNDLES[(index + i) % len(BUNDLES)] for i in range(26)]


def edges():
    LINKS.clear()
    LINKS[APP] = FRAMEWORKS[:114] + LIBRARIES
    # A common base and two shared providers have high fan-in. All 157 leaves are reachable.
    for index, target in enumerate(FRAMEWORKS[:114]):
        for count, child in zip((90, 53, 23), FRAMEWORKS[114:117]):
            if index < count:
                LINKS[target].append(child)
    for i in range(230):
        child = FRAMEWORKS[117 + i % 154]
        parent = FRAMEWORKS[i % 114]
        if OWNER[child] == OWNER[parent] or child in LINKS[parent]:
            raise RuntimeError("Unexpected local or duplicate framework dependency")
        LINKS[parent].append(child)


def product(name):
    return ("lib" if name in LIBRARIES else "") + name + PRODUCT[KIND[name]][0]


def identifier(*parts):
    return hashlib.sha256("/".join(map(str, parts)).encode()).hexdigest()[:24].upper()


def intent(enum):
    return plistlib.dumps(dict(
        INIntentDefinitionModelVersion="1.2", INIntentDefinitionNamespace="Example",
        INEnums=[dict(INEnumName=enum, INEnumType="Regular", INEnumGeneratesHeader=True,
                      INEnumDisplayName=enum, INEnumDisplayNameID="title",
                      INEnumValues=[dict(INEnumValueName="unknown", INEnumValueDisplayName="Unknown",
                                         INEnumValueDisplayNameID="unknown"),
                                    dict(INEnumValueName="selected", INEnumValueDisplayName="Selected",
                                         INEnumValueDisplayNameID="selected", INEnumValueIndex=1)])]))


def source(name):
    if name in BUNDLES:
        return "txt", name + "-payload\n"
    if name in CLANG:
        return "c", f'#include "{name}.h"\nconst char *value{name}(void) {{ return "{name}-original-message"; }}\n'
    if name in HOSTS:
        return "swift", f'@main struct Tool {{ static func main() {{ print("{name}-host") }} }}\n'
    if name == WATCH:
        return "swift", '''import SwiftUI
@main struct Companion: App {
    var body: some Scene { WindowGroup { Text("Wrist companion") } }
}
'''
    if name in EXTENSIONS:
        return "swift", f'''import UserNotifications
final class Service: UNNotificationServiceExtension {{ let name = "{name}-notification-service" }}
'''
    imports = "".join(f"import {child}\n" for child in LINKS[name])
    calls = [f"String(cString: value{child}())" if child in CLANG else f"{child}.message()" for child in LINKS[name]]
    values = ", ".join([f'"{name}-original-message"'] + calls)
    if name == APP:
        return "swift", imports + f'''import UIKit
@main final class Delegate: UIResponder, UIApplicationDelegate {{
    let log = [{values}]
}}
'''
    values = values.replace(", ", ",\n        ")
    return "swift", imports + f'public func message() -> String {{\n    [\n        {values}\n    ].joined()\n}}\n'


def settings(name):
    host, watch = name in HOSTS, name == WATCH
    identifier = f"org.example.{name}" if name not in EXTENSIONS + [WATCH] else f"org.example.Client.{name}"
    settings = dict(PRODUCT_NAME=name, PRODUCT_BUNDLE_IDENTIFIER=identifier,
                    SDKROOT="macosx" if host else "watchos" if watch else "iphoneos",
                    IPHONEOS_DEPLOYMENT_TARGET="17.0", WATCHOS_DEPLOYMENT_TARGET="10.0",
                    MACOSX_DEPLOYMENT_TARGET="14.0", GENERATE_INFOPLIST_FILE="YES",
                    SWIFT_VERSION="5.0", SWIFT_OPTIMIZATION_LEVEL="-Onone", SWIFT_COMPILATION_MODE="singlefile",
                    SWIFT_INSTALL_OBJC_HEADER="YES" if name in FRAMEWORKS else "NO", CLANG_ENABLE_MODULES="YES",
                    ONLY_ACTIVE_ARCH="YES", COPY_PHASE_STRIP="NO",
                    GCC_OPTIMIZATION_LEVEL="0", DEBUG_INFORMATION_FORMAT="dwarf", ENABLE_TESTABILITY="YES",
                    ENABLE_USER_SCRIPT_SANDBOXING="NO", ENABLE_DEBUG_DYLIB="NO",
                    CURRENT_PROJECT_VERSION="1", MARKETING_VERSION="1.0")
    if not host:
        settings["TARGETED_DEVICE_FAMILY"] = "4" if watch else "1,2"
    if name in FRAMEWORKS:
        settings.update(DEFINES_MODULE="YES", MACH_O_TYPE="mh_dylib", DYLIB_INSTALL_NAME_BASE="@rpath",
                        LD_RUNPATH_SEARCH_PATHS=["@executable_path/Frameworks", "@loader_path/Frameworks"])
    if name in EXTENSIONS + [WATCH]:
        settings["INFOPLIST_FILE"] = f"Sources/{name}/Info.plist"
    if name == APP:
        settings["LD_RUNPATH_SEARCH_PATHS"] = ["@executable_path/Frameworks"]
        # A copied framework can change without a relink of the app itself.
        settings["ENABLE_ADDITIONAL_CODESIGN_INPUT_TRACKING"] = "YES"
    if name in EXTENSIONS:
        settings["APPLICATION_EXTENSION_API_ONLY"] = "YES"
    return settings


class Project:
    excluded = set(FRAMEWORKS[:128])

    def __init__(self, root, index, lint):
        self.root = root
        self.index = index
        self.lint = lint
        self.objects = {}
        self.products = []
        self.children = []
        self.targets = []
        self.remotes = {}

    def add(self, key, isa, **attrs):
        uid = identifier(self.index, key)
        value = dict(isa=isa, **attrs)
        if uid in self.objects and self.objects[uid] != value:
            raise RuntimeError(f"Multiple definitions of {key}")
        self.objects[uid] = value
        return uid

    def configurations(self, name, values):
        config = self.add("config/" + name, "XCBuildConfiguration", name=CONFIG, buildSettings=values)
        return self.add("configs/" + name, "XCConfigurationList", buildConfigurations=[config],
                        defaultConfigurationIsVisible="0", defaultConfigurationName=CONFIG)

    def reference(self, name):
        uid = self.add("product/" + name, "PBXFileReference", path=product(name), sourceTree="BUILT_PRODUCTS_DIR",
                       explicitFileType=PRODUCT[KIND[name]][1], includeInIndex="0")
        if uid not in self.products:
            self.products.append(uid)
        return uid

    def dependency(self, name, child):
        other = OWNER[child]
        key = "dependency/" + name + "/" + child
        remote = identifier(other, "target/" + child)
        if other == self.index:
            return self.add(key, "PBXTargetDependency", target=remote)
        if other not in self.remotes:
            file = self.add(f"project/{other}", "PBXFileReference", path=f"P{other:03}.xcodeproj",
                            sourceTree="SOURCE_ROOT", lastKnownFileType="wrapper.pb-project")
            group = self.add(f"remotes/{other}", "PBXGroup", name="Products", children=[], sourceTree="<group>")
            self.children.append(file)
            self.remotes[other] = {"ProjectRef": file, "ProductGroup": group}
        proxy = self.add("proxy/" + key, "PBXContainerItemProxy", proxyType="1", remoteInfo=child,
                         containerPortal=self.remotes[other]["ProjectRef"], remoteGlobalIDString=remote)
        return self.add(key, "PBXTargetDependency", name=child, targetProxy=proxy)

    def target(self, name):
        folder = self.root / "Sources" / name
        config = settings(name)
        folder.mkdir(parents=True)
        ext, content = source(name)
        filename = f"{name}.{ext}"
        (folder / filename).write_text(content)
        if name in EXTENSIONS + [WATCH]:
            info = {"WKCompanionAppBundleIdentifier": "org.example.Client"} if name == WATCH else {
                "NSExtension": {"NSExtensionPointIdentifier": "com.apple.usernotifications.service",
                                "NSExtensionPrincipalClass": "$(PRODUCT_MODULE_NAME).Service"}}
            (folder / "Info.plist").write_bytes(plistlib.dumps(info))

        def file(filename):
            kind = {"swift": "sourcecode.swift", "c": "sourcecode.c.c", "h": "sourcecode.c.h", "txt": "text",
                    "docc": "folder.documentationcatalog", "intentdefinition": "file.intentdefinition",
                    "xcassets": "folder.assetcatalog"}
            ref = self.add(f"file/{name}/{filename}", "PBXFileReference", sourceTree="SOURCE_ROOT",
                           path=f"Sources/{name}/{filename}", lastKnownFileType=kind[filename.split(".")[-1]])
            self.children.append(ref)
            return ref

        phases, synced, codegen = [], [], set()

        def phase(key, isa, files=(), attributes=(), **attrs):
            ids = []
            for index, ref in enumerate(files):
                extra = {"settings": {"ATTRIBUTES": list(attributes)}} if attributes else {}
                if key == "compile" and ref in codegen:
                    extra["settings"] = {"ATTRIBUTES": ["codegen"]}
                if key == "link" and name in FRAMEWORKS[:5] and index < (1 if name == "Kit004" else 2):
                    extra["platformFilter"] = "ios"
                ids.append(self.add(f"build/{key}/{name}/{ref}", "PBXBuildFile", fileRef=ref, **extra))
            fields = dict(buildActionMask="2147483647", runOnlyForDeploymentPostprocessing="0", files=ids)
            fields.update(attrs)
            phases.append(self.add(f"phase/{key}/{name}", "PBX" + isa + "BuildPhase", **fields))

        def script(title, command, key):
            phase(key, "ShellScript", name=title, shellPath="/bin/sh",
                  inputPaths=[f"$(SRCROOT)/Sources/{name}/{filename}"],
                  outputPaths=[f"$(DERIVED_FILE_DIR)/{key}.stamp"],
                  shellScript='set -e\n' + command + '\ntouch "$SCRIPT_OUTPUT_FILE_0"')

        if self.lint and name in FRAMEWORKS[:112]:
            script("SwiftLint", shlex.quote(self.lint) + ' lint --quiet --no-cache "$SCRIPT_INPUT_FILE_0"', "lint")
        if self.lint and name in FRAMEWORKS[:19] + EXTENSIONS:
            script("Check source", 'test -s "$SCRIPT_INPUT_FILE_0"', "check")
        if name in CLANG:
            header = name + ".h"
            (folder / header).write_text(f"const char *value{name}(void);\n")
            phase("headers", "Headers", [file(header)], ["Public"])
        if name not in BUNDLES:
            sources = []
            if name in SYNCED:
                (folder / "Outside.swift").write_text('#error("group membership exception ignored")\n')
                exception = self.add("exceptions/" + name, "PBXFileSystemSynchronizedBuildFileExceptionSet",
                                     target=identifier(self.index, "target/" + name),
                                     membershipExceptions=["Outside.swift"])
                group = self.add("files/" + name, "PBXFileSystemSynchronizedRootGroup",
                                 sourceTree="SOURCE_ROOT", path=f"Sources/{name}", exceptions=[exception],
                                 explicitFileTypes={}, explicitFolders=[])
                self.children.append(group)
                synced.append(group)
            else:
                sources.append(file(filename))
            if name in self.excluded:
                config["EXCLUDED_SOURCE_FILE_NAMES"] = "*.ignore.swift"
                (folder / "Broken.ignore.swift").write_text('#error("excluded source was compiled")\n')
                if not synced:
                    sources.append(file("Broken.ignore.swift"))
            if name in FRAMEWORKS[130:160]:
                docs = folder / (name + ".docc")
                docs.mkdir()
                (docs / (name + ".md")).write_text(f"# ``{name}``\n\nA sample framework.\n")
                sources.append(file(docs.name))
            if name in CATALOGS:
                catalog = folder / "Theme.xcassets"
                colors = catalog / "Tint.colorset"
                colors.mkdir(parents=True)
                info = dict(author="xcode", version=1)
                (catalog / "Contents.json").write_text(json.dumps(dict(info=info)))
                components = dict(red="0.1", green="0.2", blue="0.3", alpha="1.0")
                color = {"color-space": "srgb", "components": components}
                (colors / "Contents.json").write_text(json.dumps(dict(info=info, colors=[dict(idiom="universal", color=color)])))
                sources.append(file(catalog.name))
            if name in INTENTS:
                count, attributes = INTENTS[name]
                for i in range(count):
                    enum = f"{name}Choice{i}"
                    definition = folder / (enum + ".intentdefinition")
                    definition.write_bytes(intent(enum))
                    sources.append(file(definition.name))
                    if i < attributes:
                        codegen.add(sources[-1])
            phase("compile", "Sources", sources)
        links = [self.reference(child) for child in LINKS[name]]
        if name in FRAMEWORKS[170:211]:
            sdk = "Platforms/iPhoneSimulator.platform/Developer/SDKs/iPhoneSimulator.sdk/"
            paths = ["usr/lib/libz.tbd", "usr/lib/libc++.tbd", "System/Library/Frameworks/Security.framework"]
            if name in FRAMEWORKS[170:187]:
                paths.append("System/Library/Frameworks/CoreGraphics.framework")
            for path in paths:
                ref = self.add("sdk/" + path, "PBXFileReference", path=sdk + path, sourceTree="DEVELOPER_DIR",
                               lastKnownFileType="sourcecode.text-based-dylib-definition" if path.endswith(".tbd")
                               else "wrapper.framework")
                if ref not in self.children:
                    self.children.append(ref)
                links.append(ref)
        phase("link", "Frameworks", links)
        resources = [self.reference(child) for child in RESOURCES.get(name, [])]
        if name in BUNDLES:
            resources.append(file(filename))
        phase("resources", "Resources", resources)
        if name in FRAMEWORKS[:184]:
            for i in range(2 if name in FRAMEWORKS[:3] else 1):
                phase(f"install{i}", "CopyFiles", [self.reference(BUNDLES[i])], name=f"Install dependencies {i}",
                      dstPath="", dstSubfolderSpec="16", buildActionMask="8", runOnlyForDeploymentPostprocessing="1")
        else:
            phase("embed", "CopyFiles", [self.reference(child) for child in FRAMEWORKS] if name == APP else [],
                  ["CodeSignOnCopy", "RemoveHeadersOnCopy"], name="Embed Frameworks", dstPath="", dstSubfolderSpec="10")
        dependencies = list(RESOURCES.get(name, []))
        if name == APP:
            phase("extensions", "CopyFiles", [self.reference(child) for child in EXTENSIONS],
                  ["RemoveHeadersOnCopy"], name="Embed Foundation Extensions", dstPath="", dstSubfolderSpec="13")
            phase("watch", "CopyFiles", [self.reference(WATCH)], ["RemoveHeadersOnCopy"],
                  name="Embed Watch Content", dstPath="$(CONTENTS_FOLDER_PATH)/Watch", dstSubfolderSpec="16")
            dependencies += EXTENSIONS + [WATCH] + LIBRARIES + HOSTS
        deps = [self.dependency(name, child) for child in dependencies]
        self.targets.append(self.add(
            "target/" + name, "PBXNativeTarget", name=name, productName=name,
            buildConfigurationList=self.configurations(name, config), buildRules=[], buildPhases=phases,
            dependencies=deps, productReference=self.reference(name), productType="com.apple.product-type." + KIND[name],
            fileSystemSynchronizedGroups=synced))

    def write(self):
        for name in KIND:
            if OWNER[name] == self.index:
                self.target(name)
        products = self.add("products", "PBXGroup", name="Products", children=self.products, sourceTree="<group>")
        group = self.add("main", "PBXGroup", children=self.children + [products], sourceTree="<group>")
        root = self.add("project", "PBXProject", mainGroup=group, targets=self.targets, productRefGroup=products,
                        buildConfigurationList=self.configurations("", {}), projectDirPath="", projectRoot="",
                        projectReferences=list(self.remotes.values()), compatibilityVersion="Xcode 14.0",
                        attributes={"BuildIndependentTargetsInParallel": "YES"}, developmentRegion="en",
                        knownRegions=["en", "Base"], hasScannedForEncodings="0")
        directory = self.root / f"P{self.index:03}.xcodeproj"
        directory.mkdir()
        (directory / "project.pbxproj").write_bytes(plistlib.dumps(dict(
            archiveVersion="1", classes={}, objectVersion="77", rootObject=root, objects=self.objects)))


def fixture(root, lint=None, project=Project):
    edges()
    workspace = root / "Generated.xcworkspace"
    schemes = workspace / "xcshareddata/xcschemes"
    schemes.mkdir(parents=True)
    refs = "".join(f'<FileRef location="group:P{i:03}.xcodeproj"/>' for i in range(PROJECTS))
    (workspace / "contents.xcworkspacedata").write_text(f'<Workspace version="1.0">{refs}</Workspace>')
    for i in range(PROJECTS):
        project(root, i, lint).write()
    (schemes / "Client.xcscheme").write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme version="1.7">
  <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
    <BuildActionEntries>
      <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES"
                        buildForArchiving="YES" buildForAnalyzing="YES">
        <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{identifier(0, 'target/Client')}"
                            BuildableName="Client.app" BlueprintName="Client" ReferencedContainer="container:P000.xcodeproj"/>
      </BuildActionEntry>
    </BuildActionEntries>
  </BuildAction>
</Scheme>
''')
    return workspace


def inspect(xbb, workspace, lint, features=None):
    command = [xbb, "inspect", "--workspace", workspace, "--configuration", CONFIG, "--target", APP, "--summary-only"]
    data = subprocess.check_output(command)
    summary = json.loads(data)["summary"]
    if (summary["targets"] != 322 or summary["workspaceProjects"] != PROJECTS
            or summary["reachableProjects"] != PROJECTS or summary["products"] != collections.Counter(KIND.values())):
        raise RuntimeError(f"Unexpected graph: {summary}")
    expected = {"crossProject.link": (115, 510), "crossProject.explicit": (8, 220),
                "crossProject.resource": (8, 220), "header": (59, 59), "EXCLUDED_SOURCE_FILE_NAMES": (128, 128),
                "platformFilter": (5, 9), "customActionMask": (184, 187), "deploymentOnly": (184, 187),
                "synchronizedGroup": (125, 125), "developerDirectoryLink": (41, 140), "link.tbd": (41, 82),
                "source.docc": (30, 30), "source.xcassets": (2, 2), "source.intentdefinition": (3, 17),
                "fileSettings.source": (3, 13)}
    if lint:
        expected.update(script=(118, 137), swiftLintPhase=(112, 112))
    if features:
        expected.update(features)
    for key, (targets, occurrences) in expected.items():
        if summary["features"].get(key) != dict(targets=targets, occurrences=occurrences):
            raise RuntimeError(f"Unexpected {key} in {summary}")
    for key in ("settingsError", "ambiguousDependency", "unresolvedDependency", "unsupportedProduct", "unsupportedLink"):
        if key in summary["features"]:
            raise RuntimeError(f"Unexpected {key} in {summary}")
    plan = subprocess.check_output(command + ["--preflight"])
    checks = json.loads(plan)["checks"]
    if (len(checks) != 322 or any(c["status"] != "planned" or "detail" in c or "name" in c for c in checks)
            or sum(c["scripts"] for c in checks) != (137 if lint else 0)
            or collections.Counter(c["sdk"] for c in checks) != {"iphonesimulator": 319, "macosx": 2, "watchsimulator": 1}):
        raise RuntimeError("Unexpected workspace preflight or unredacted details")
    (workspace.parent / "preflight.json").write_bytes(plan)
    return summary


def check_blockers(xbb, workspace):
    """Break two generated providers that share clients. Count each blocked pair only once."""
    root = workspace.parent
    original = {}
    try:
        for name in ("Kit114", "Kit115"):
            index = OWNER[name]
            path = root / f"P{index:03}.xcodeproj/project.pbxproj"
            original[path] = path.read_bytes()
            pbx = plistlib.loads(original[path])
            if name == "Kit114":
                pbx["objects"][identifier(index, "phase/compile/" + name)]["isa"] = "PBXUnsupportedBuildPhase"
            else:
                config = pbx["objects"][identifier(index, "config/" + name)]
                config["buildSettings"]["SUPPORTED_PLATFORMS"] = "macosx"
            path.write_bytes(plistlib.dumps(pbx))
        result = subprocess.run([xbb, "inspect", "--workspace", workspace, "--configuration", CONFIG,
                                 "--target", APP, "--preflight", "--summary-only"], stdout=subprocess.PIPE)
    finally:
        for path, data in original.items():
            path.write_bytes(data)
    if result.returncode != 1 or any(word in result.stdout for word in [b"Kit114", b"PBXUnsupported", b"/Users/"]):
        raise RuntimeError("Expected anonymized, unsuccessful preflight")
    bad = root / "blocked.json"
    bad.write_bytes(result.stdout)
    checks = json.loads(result.stdout)["checks"]
    counts = collections.Counter(row["status"] for row in checks)
    if counts != {"planned": 229, "blocked": 91, "unsupported": 2}:
        raise RuntimeError(f"Unexpected blocker counts {counts}")
    review = subprocess.check_output([xbb, "review", "--report", bad], text=True)
    delta = subprocess.check_output([xbb, "review", "--report", bad, "--compare", root / "preflight.json"], text=True)
    if ("phase  blocks 91" not in review or "settings  blocks 54" not in review
            or "Planned  229/322 -> 322/322" not in delta or "Blocked  91 -> 0" not in delta):
        raise RuntimeError("Missing transitive impact or incorrect preflight comparison")


def verify(app, edited, extra_frameworks=(), static=()):
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    expected = set()
    for name in [*FRAMEWORKS, *extra_frameworks]:
        if name in static:
            continue
        expected.add(app / "Frameworks" / (name + ".framework"))
    for name in EXTENSIONS:
        expected.add(app / "PlugIns" / product(name))
    expected.add(app / "Watch" / product(WATCH))
    for name, bundles in RESOURCES.items():
        parent = app if name == APP else app / ("PlugIns" if name in EXTENSIONS else "Frameworks") / product(name)
        for bundle in bundles:
            folder = parent / product(bundle)
            expected.add(folder)
            if (folder / f"{bundle}.txt").read_text() != bundle + "-payload\n":
                raise RuntimeError(f"Stale bundle {folder}")
    actual = {p for p in app.rglob("*") if p.suffix in (".app", ".appex", ".framework", ".bundle")}
    if expected != actual:
        raise RuntimeError(f"Wrong products: {expected ^ actual}")
    for name, (count, _) in INTENTS.items():
        directory = app / ("Frameworks" if name in FRAMEWORKS else "PlugIns") / product(name)
        binary = (directory / name).read_bytes()
        for i in range(count):
            enum = f"{name}Choice{i}"
            model = plistlib.loads((directory / (enum + ".intentdefinition")).read_bytes())
            if model["INEnums"][0]["INEnumName"] != enum or enum.encode() not in binary:
                raise RuntimeError(f"Missing intent definition or generated Swift enum {enum}")
    for name in CATALOGS:
        catalog = app / "Frameworks" / product(name) / "Assets.car"
        items = json.loads(subprocess.check_output(["xcrun", "assetutil", "--info", catalog]))
        color, = [item for item in items if item.get("Name") == "Tint" and item.get("AssetType") == "Color"]
        if [round(channel, 4) for channel in color["Color components"]] != [0.1, 0.2, 0.3, 1]:
            raise RuntimeError(f"Incorrect color in {catalog}")
    if any(app.rglob("*.docc")):
        raise RuntimeError("Documentation sources leaked into the app")
    for name in [APP, "Kit000", "Kit114", "Kit270"]:
        binary = app / APP if name == APP else app / "Frameworks" / product(name) / name
        data = binary.read_bytes()
        for version in ("modified", "original"):
            if (f"{name}-{version}-message".encode() in data) != ((name == edited) == (version == "modified")):
                raise RuntimeError(f"Unexpected {version} code in {name}")
        if name == APP and any(f"{lib}-original-message".encode() not in data for lib in LIBRARIES):
            raise RuntimeError("Missing static library")
        if name == "Kit000" and b"@rpath/Kit114.framework/Kit114" not in data:
            raise RuntimeError("Missing cross-project dependency")


STEPS = ("clean", "first-noop", "noop", "edit", "restore", "shared-edit", "shared-restore")


def check_driver(root, command, products):
    # --verbose asks the driver for each actual plan even when the workspace
    # has a verified template. Compare all arguments, including their order.
    control = root / "driver-control"
    args = list(command)
    args[args.index("--build-dir") + 1] = control
    with (root / "driver.log").open("wb") as log, (root / "driver.stderr").open("wb") as errors:
        subprocess.run(args + ["--verbose"], cwd=root, stdout=log, stderr=errors, check=True)
    verify(control / product(APP), None)

    def jobs(directory):
        plans = {}
        for path in directory.rglob("swift-jobs.json"):
            plan = json.loads(path.read_text())
            module = plan["compile"][plan["compile"].index("-module-name") + 1]
            if module in plans:
                raise RuntimeError(f"Duplicate driver jobs for {module}")
            plans[module] = [[arg.replace(str(directory), "<BUILD>") for arg in plan[job]]
                             for job in ("compile", "link")]
        return plans

    actual, expected = jobs(products), jobs(control)
    if not actual or actual != expected:
        raise RuntimeError("Swift compiler or linker arguments differ from the driver control")
    print(f"Verified {len(actual)} compiler and linker plans", file=sys.stderr, flush=True)


def check_invalidation(root, command, app):
    # Outside the timed cycles, changing a dylib version must invalidate all
    # 90 links. Removing the imported API must fail without publishing a bad app.
    project = root / f"P{OWNER['Kit114']:03}.xcodeproj/project.pbxproj"
    source = root / "Sources/Kit114/Kit114.swift"
    original, code = project.read_bytes(), source.read_bytes()
    document = plistlib.loads(original)
    settings = document["objects"][identifier(OWNER["Kit114"], "config/Kit114")]["buildSettings"]
    settings["DYLIB_CURRENT_VERSION"] = "4.7.1"

    def build(step, fails=False, intent_calls=None):
        path = root / f"xbb-{step}.log"
        report = path.with_suffix(".json")
        arguments = command if intent_calls is None else [*command, "--report", report]
        with path.open("wb") as log, path.with_suffix(".stderr").open("wb") as errors:
            result = subprocess.run(arguments, cwd=root, stdout=log, stderr=errors)
        if bool(result.returncode) != fails:
            raise RuntimeError(f"Unexpected {step} result. See {path}")
        if intent_calls is not None:
            tools = json.loads(report.read_text())["tools"]
            if sum(t["tool"] == "intentbuilderc" for t in tools) != intent_calls:
                raise RuntimeError(f"Unexpected intent regeneration. See {report}")
        verify(app, None)
        return path.read_text(errors="replace") + path.with_suffix(".stderr").read_text(errors="replace")

    try:
        for name, contents in (("version", plistlib.dumps(document)), ("reset", original)):
            project.write_bytes(contents)
            log = build(name)
            if log.count("[relink] Kit") != 90:
                raise RuntimeError(f"Missing dependent links after {name}")
            for client in ("Kit000", "Kit089"):
                binary = app / "Frameworks" / product(client) / client
                linked = subprocess.check_output(["otool", "-L", binary], text=True)
                line = next(line for line in linked.splitlines() if "@rpath/Kit114.framework/Kit114 " in line)
                if ("current version 4.7.1" in line) != (name == "version"):
                    raise RuntimeError(f"Stale {client} link after {name}")
        source.write_bytes(code.replace(b"func message(", b"func removed("))
        failure = build("api-removed", fails=True)
        if "message" not in failure:
            raise RuntimeError("Missing compiler diagnostic for the removed API")
        source.write_bytes(code)
        build("api-restored")
    finally:
        project.write_bytes(original)
        source.write_bytes(code)

    definition = root / "Sources/Kit170/Kit170Choice0.intentdefinition"
    packaged = app / "Frameworks/Kit170.framework" / definition.name
    original = definition.read_bytes()
    model = plistlib.loads(original)
    model["INEnums"][0]["INEnumDisplayName"] = "Modified choice"
    try:
        definition.write_bytes(plistlib.dumps(model))
        build("intent-edit", intent_calls=2)
        if plistlib.loads(packaged.read_bytes())["INEnums"][0]["INEnumDisplayName"] != "Modified choice":
            raise RuntimeError("Stale compiled intent definition")
        # Repair a corrupt cached sibling when restoring the edited definition.
        sibling, = app.parent.glob(".xbb-state/**/intents/*/compiled/Kit170Choice1.intentdefinition")
        sibling.write_bytes(b"corrupt")
        definition.write_bytes(original)
        build("intent-restore", intent_calls=4)
        if plistlib.loads(packaged.read_bytes())["INEnums"][0]["INEnumDisplayName"] != "Kit170Choice0":
            raise RuntimeError("Stale restored intent definition")
        definition.write_bytes(intent("Kit170Choice1"))
        if "Multiple bundle inputs" not in build("intent-collision", fails=True, intent_calls=2):
            raise RuntimeError("Missing diagnostic for duplicate Swift intent output")
    finally:
        definition.write_bytes(original)
    build("intent-recover", intent_calls=2)
    # Damage the signed copies only. The next package must repair both, even
    # when the files share a codesign invocation, and retain all other copies.
    for name in ("Kit000", "Kit001"):
        signature = app / "Frameworks" / product(name) / "_CodeSignature/CodeResources"
        signature.unlink()
    if "[embed] Client reused 269/271" not in build("signature-repair"):
        raise RuntimeError("Damaged signatures were not selectively regenerated")


def xbb_events(path, step, identity, seconds):
    # Child processes write to the same log as XBB. Count target decisions
    # from the trace even if a tool interrupts or imitates a progress message.
    report = json.loads(path.read_bytes())
    decisions = report["compilation"]
    targets = {t["id"] for t in report["targets"] if t["kind"] != "bundle"}
    if (report["format"] != "xbb.build.1" or not report["success"] or report["xbbID"] != identity
            or not 0 < report["wallMs"] <= seconds * 1000 + 1 or any(t["status"] for t in report["tools"])
            or [t["id"] for t in report["targets"]] != list(range(len(KIND)))
            or sorted(row["target"] for row in report["intervals"]) != list(range(len(KIND)))
            or len(decisions) != len(KIND) - len(BUNDLES) or len(targets) != len(decisions)
            or {d["target"] for d in decisions} != targets):
        raise ValueError(f"Incomplete or mismatched XBB trace. See {path}")
    reasons = collections.Counter(d["reason"] for d in decisions)
    compiled = [d for d in decisions if d["reason"] not in {"unchanged", "relink"}]
    if step == "clean":
        expected = {"fresh": len(targets)}
    elif "noop" in step:
        expected = {"unchanged": len(targets)}
    else:
        expected = {"unchanged": len(targets) - 1, "source-edit": 1}
        kind = "framework" if step.startswith("shared-") else "app"
        if len(compiled) != 1 or report["targets"][compiled[0]["target"]]["kind"] != kind:
            raise ValueError(f"Expected one changed {kind} in {path}")
    if reasons != expected:
        raise ValueError(f"Unexpected compile decisions in {path}")
    clang = sum(d["mode"] == "clang" for d in compiled)
    return dict(swift=len(compiled) - clang, clang=clang, relink=reasons["relink"], code_hits=reasons["unchanged"],
                scripts=sum(t["tool"] == "script" for t in report["tools"]))


def cycle(root, workspace, xbb, engine, index, lint, identity):
    output = root / f"{engine}-{index}"
    if engine == "xbb":
        app = output / product(APP)
        cmd = [xbb, "build", "--workspace", workspace, "--target", APP, "--configuration", CONFIG,
               "--build-dir", output, "--no-profile"]
        if lint:
            cmd.append("--allow-scripts")
    else:
        app = output / "Build/Products" / (CONFIG + "-iphonesimulator") / product(APP)
        cmd = ["xcodebuild", "-workspace", workspace, "-scheme", APP, "-configuration", CONFIG,
               "-destination", "generic/platform=iOS Simulator", "-derivedDataPath", output,
               f"MODULE_CACHE_DIR={root}/sdk/ModuleCache.noindex", f"SDK_STAT_CACHE_DIR={root}/sdk",
               "COMPILER_INDEX_STORE_ENABLE=NO", f"ARCHS={platform.machine()}", "ONLY_ACTIVE_ARCH=YES", "build"]
    samples = {}
    probes = {name: root / f"Sources/{name}/{name}.swift" for name in (APP, "Kit114")}
    originals = {name: file.read_bytes() for name, file in probes.items()}
    try:
        for step in STEPS:
            edited = {"edit": APP, "shared-edit": "Kit114"}.get(step)
            for name, file in probes.items():
                data = originals[name]
                if name == edited:
                    data = data.replace(b"-original-message", b"-modified-message")
                if file.read_bytes() != data:
                    file.write_bytes(data)
            path = root / f"{engine}-{index}-{step}.log"
            trace = path.with_suffix(".json")
            command = [*cmd, "--report", trace] if engine == "xbb" else cmd
            with path.open("wb") as log, path.with_suffix(".stderr").open("wb") as errors:
                started_at = time.time()
                start = time.perf_counter()
                result = subprocess.run(command, cwd=root, stdout=log, stderr=errors)
                seconds = round(time.perf_counter() - start, 4)
            if result.returncode:
                raise RuntimeError(f"{engine} failed. See {path}")
            text = path.read_text(errors="replace")
            if engine == "xbb":
                events = xbb_events(trace, step, identity, seconds)
                if events["scripts"] != (137 if lint and step == "clean" else 0):
                    raise RuntimeError(f"Unexpected script count. See {trace}")
                if step == "clean" and lint and len(list(output.rglob("*.stamp"))) != 137:
                    raise RuntimeError(f"Missing script execution. See {path}")
                if step in ("edit", "restore") and "[embed] Client reused 271/271" not in text:
                    raise RuntimeError(f"Expected unchanged framework signatures. See {path}")
            else:
                events = dict(swift=text.count("\nSwiftDriver "), clang=text.count("\nCompileC "),
                              link=text.count("\nLd "), signs=text.count("\nCodeSign "),
                              scripts=text.count("\nPhaseScriptExecution "))
                if step == "clean" and ("Target dependency graph (322 targets)" not in text
                                       or (lint and events["scripts"] != 137)):
                    raise RuntimeError(f"Unexpected Xcode graph. See {path}")
            verify(app, edited)
            samples[step] = dict(started_at_unix=started_at, seconds=seconds, **events)
            print(index, engine, step, seconds, file=sys.stderr, flush=True)
        if engine == "xbb" and index == 0:
            check_driver(root, cmd, output)
            check_invalidation(root, cmd, app)
    finally:
        for name, file in probes.items():
            if file.read_bytes() != originals[name]:
                file.write_bytes(originals[name])
    return samples


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xbb", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True, help="New directory for projects, logs and products")
    parser.add_argument("--runs", type=int, default=3, help="Measured rounds after one warmup")
    parser.add_argument("--engine", choices=("both", "xbb", "xcodebuild"), default="both")
    parser.add_argument("--with-lint", action="store_true", help="Add 112 SwiftLint and 25 input-check phases")
    parser.add_argument("--generate-only", action="store_true")
    args = parser.parse_args()
    if not 1 <= args.runs <= 30:
        parser.error("--runs must be in 1...30")
    lint = shutil.which("swiftlint") if args.with_lint else None
    if args.with_lint and not lint:
        parser.error("--with-lint requires swiftlint on PATH")
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    if soft < 8192:
        resource.setrlimit(resource.RLIMIT_NOFILE, (8192 if hard == resource.RLIM_INFINITY else min(8192, hard), hard))
    root, xbb = args.output.resolve(), args.xbb.resolve()
    root.mkdir(parents=True)
    workspace = fixture(root, lint)
    summary = inspect(xbb, workspace, lint)
    check_blockers(xbb, workspace)
    if args.generate_only:
        print(json.dumps(summary, indent=2))
        return

    def output(*cmd):
        return subprocess.check_output(cmd, text=True).strip()

    report = dict(configuration=CONFIG, summary=summary, macos=platform.mac_ver()[0],
                  chip=output("sysctl", "-n", "machdep.cpu.brand_string"), arch=platform.machine(),
                  xcode=output("xcodebuild", "-version"), swift=output("xcrun", "swiftc", "--version").splitlines()[0],
                  swiftlint=output(lint, "version") if lint else None, runs=args.runs,
                  xbb_sha256=hashlib.sha256(xbb.read_bytes()).hexdigest(), rounds=[])
    engines = ["xcodebuild", "xbb"] if args.engine == "both" else [args.engine]
    for i in range(args.runs + 1):
        order = engines[::-1] if i % 2 else engines
        samples = {name: cycle(root, workspace, xbb, name, i, lint, report["xbb_sha256"]) for name in order}
        report["rounds"].append(dict(warmup=i == 0, order=order, samples=samples))
        (root / "results.json").write_text(json.dumps(report, indent=2) + "\n")
    report["median_seconds"] = {
        engine: {step: statistics.median(r["samples"][engine][step]["seconds"] for r in report["rounds"][1:])
                 for step in STEPS} for engine in engines}
    result = json.dumps(report, indent=2)
    (root / "results.json").write_text(result + "\n")
    print(result)


if __name__ == "__main__":
    main()
