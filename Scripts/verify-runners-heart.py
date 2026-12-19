#!/usr/bin/env python3
"""Compare two packaged Debug RunnersHeart simulator apps without launching them."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import struct
import subprocess
import sys
from datetime import datetime
from uuid import UUID


WATCH = Path("Watch/RunnersHeartBeat Watch App.app")
BUNDLES = {
    Path("."): ("IOSSIMULATOR", ""),
    Path("PlugIns/RunnersWidgetExtension.appex"): ("IOSSIMULATOR", ".RunnersWidget"),
    WATCH: ("WATCHOSSIMULATOR", ".watchkitapp"),
    WATCH / "PlugIns/RunnersWatchWidgetExtension.appex": ("WATCHOSSIMULATOR", ".watchkitapp.GoalWidget"),
}
APP_ID = "com.oozoofrog.app.RunnersHeart.debug"
BUILD_KEYS = {"BuildMachineOSBuild", "DTCompiler", "DTPlatformBuild", "DTSDKBuild", "DTXcode", "DTXcodeBuild"}


def run(*args, stderr=False):
    result = subprocess.run(args, capture_output=True)
    if result.returncode:
        raise ValueError(result.stderr.decode().strip() or f"{args[0]} exited {result.returncode}")
    return result.stderr if stderr else result.stdout


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def executable_metadata(executable, platform, info):
    require(os.access(executable, os.X_OK), f"{executable.name} is not executable")
    arch = run("xcrun", "lipo", "-archs", executable).decode().split()
    require(arch == ["arm64"], f"unexpected architecture {arch}")
    loads = run("xcrun", "otool", "-l", executable).decode()
    build = run("xcrun", "vtool", "-show-build", executable).decode()
    version = dict(re.findall(r"^\s*(platform|minos|sdk)\s+(\S+)", build, re.M))
    require(version.get("platform") == platform, f"unexpected Mach-O platform {version}")
    require(version.get("minos") == info.get("MinimumOSVersion") and version.get("sdk"),
            f"invalid Mach-O deployment or SDK version {version}")

    # Simulator capabilities live in the executable even when the signature has none.
    sections = {}
    with executable.open("rb") as binary:
        for name, size, offset in re.findall(
            r"sectname (__entitlements|__ents_der)\s+segname __TEXT\s+addr \w+\s+size (\w+)\s+offset (\d+)", loads
        ):
            binary.seek(int(offset))
            data = binary.read(int(size, 16))
            sections[name] = plistlib.loads(data) if name == "__entitlements" else data
    return {"Mach-O build version": version, **sections}


def resource(path):
    if path.name == "root.ssu.yaml" and path.parent.name == "Metadata.appintents":
        # The training tool enumerates locales in a different order on each
        # invocation. Sort only complete locale records within the same section.
        lines = path.read_text().splitlines(keepends=True)
        result = []
        i = 0
        while i < len(lines):
            match = re.fullmatch(r"( +)- locale: [\w-]+\n", lines[i])
            if not match:
                result.append(lines[i])
                i += 1
                continue
            prefix = match[1]
            records = []
            while i < len(lines) and lines[i].startswith(prefix + "- locale: "):
                start = i
                i += 1
                while i < len(lines) and lines[i].startswith(prefix + " "):
                    i += 1
                records.append("".join(lines[start:i]))
            result.extend(sorted(records))
        return "".join(result)
    if path.name == "nlu.lzfse" and path.parent.name == "nlu.appintents":
        payload = run("compression_tool", "-decode", "-a", "lzfse", "-i", path)
        # SSU v1 stores the training time in the metadata table of the FlatBuffer.
        # Guard both table layouts before normalizing that single 64-bit field.
        def table(pointer, layout):
            offset = pointer + struct.unpack_from("<I", payload, pointer)[0]
            vtable = offset - struct.unpack_from("<i", payload, offset)[0]
            require(vtable >= 0 and payload[vtable:vtable + len(layout)] == layout,
                    f"unrecognized NLU table in {path}")
            return offset

        try:
            root = table(0, bytes.fromhex("0c00140012000c0008000400"))
            metadata = table(root + 12, bytes.fromhex("0c00180014000c0008000400"))
            seconds = struct.unpack_from("<Q", payload, metadata + 12)[0]
            require(946684800 <= seconds < 4102444800, f"invalid NLU training timestamp in {path}")
        except struct.error as error:
            raise ValueError(f"invalid NLU payload in {path}") from error
        return payload[:metadata + 12] + bytes(8) + payload[metadata + 20:]
    if path.suffix in {".strings", ".stringsdict", ".xcprivacy"}:
        return plistlib.loads(run("plutil", "-convert", "xml1", "-o", "-", path))
    if path.suffix in {".json", ".actionsdata"}:
        return json.loads(path.read_bytes())
    if path.name == "Assets.car":
        renditions = json.loads(run("xcrun", "assetutil", "--info", path))
        for entry in renditions:
            entry.pop("Timestamp", None)
        return sorted(json.dumps(entry, sort_keys=True) for entry in renditions)
    return digest(path)


def inspect(bundle, relative, commit):
    platform, suffix = BUNDLES[relative]
    info = plistlib.loads((bundle / "Info.plist").read_bytes())
    identifier = APP_ID + suffix
    require(info["CFBundleIdentifier"] == identifier, f"expected bundle ID {identifier}")
    if relative == WATCH:
        require(info.get("WKCompanionAppBundleIdentifier") == APP_ID and info.get("WKApplication") is True,
                "invalid Watch companion link")
    if relative.suffix == ".appex":
        require(info.get("NSExtension", {}).get("NSExtensionPointIdentifier") == "com.apple.widgetkit-extension",
                "invalid widget extension point")
    executable = bundle / info["CFBundleExecutable"]
    run("codesign", "--verify", "--strict", bundle)
    signature = run("codesign", "--display", "--verbose=2", bundle, stderr=True).decode().splitlines()
    require("Signature=adhoc" in signature and f"Identifier={identifier}" in signature,
            "invalid ad hoc signature or signing identifier")
    raw_entitlements = run("codesign", "--display", "--xml", "--entitlements", "-", bundle)
    values = executable_metadata(executable, platform, info)
    values["signature entitlements"] = plistlib.loads(raw_entitlements) if raw_entitlements else {}
    build_only = {}
    for key, value in info.items():
        target = build_only if key in BUILD_KEYS else values
        target[f"Info.plist/{key}"] = value

    for directory, subdirs, files in os.walk(bundle):
        subdirs[:] = [name for name in subdirs if Path(name).suffix not in {".app", ".appex"} and name != "_CodeSignature"]
        for name in files:
            path = Path(directory) / name
            relative_file = path.relative_to(bundle).as_posix()
            if path == executable or relative_file == "Info.plist":
                continue
            if relative_file == "InternalBuildProvenance.plist":
                provenance = plistlib.loads(path.read_bytes())
                require(provenance["sourceGitCommit"] == commit and provenance["sourceGitDirty"] is False,
                        f"expected clean {commit}, got {provenance['sourceGitCommit']} dirty={provenance['sourceGitDirty']}")
                UUID(provenance["buildID"])
                datetime.strptime(provenance["builtAtUTC"], "%Y-%m-%dT%H:%M:%SZ")
                for key in ("buildID", "builtAtUTC"):
                    build_only[f"provenance/{key}"] = provenance.pop(key)
                values[relative_file] = provenance
            else:
                values[relative_file] = resource(path)
    if relative.suffix != ".appex":
        for required in ("InternalBuildProvenance.plist", "MateClips.pack", "Assets.car"):
            require(required in values and (bundle / required).stat().st_size > 0, f"missing {required}")
    for language in ("en", "ja", "ko"):
        require(values.get(f"{language}.lproj/Localizable.strings"), f"missing {language} translations")
    return values, build_only, digest(executable)


def differences(expected, actual):
    for key in sorted(expected.keys() | actual.keys()):
        if key not in actual:
            yield f"missing {key}"
        elif key not in expected:
            yield f"extra {key}"
        elif expected[key] != actual[key]:
            yield f"changed {key}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--commit", required=True)
    args = parser.parse_args()
    if not re.fullmatch("[0-9a-f]{40}", args.commit):
        parser.error("--commit requires a full lowercase Git commit ID")

    failed = False
    for root in (args.reference.resolve(), args.candidate.resolve()):
        actual = {path.relative_to(root) for path in root.rglob("*")
                  if path.is_dir() and path.suffix in {".app", ".appex"}}
        if actual != BUNDLES.keys() - {Path(".")}:
            print(f"FAIL {root}: unexpected embedded bundle inventory {sorted(map(str, actual))}")
            failed = True

    for relative in BUNDLES:
        try:
            reference = inspect(args.reference.resolve() / relative, relative, args.commit)
            candidate = inspect(args.candidate.resolve() / relative, relative, args.commit)
            mismatches = list(differences(reference[0], candidate[0]))
            for difference in mismatches:
                print(f"FAIL {relative}: {difference}")
            failed |= bool(mismatches)
            for difference in differences(reference[1], candidate[1]):
                print(f"BUILD METADATA {relative}: {difference}")
            if reference[2] != candidate[2]:
                print(f"NOTE {relative}: executable bytes differ")
            if not mismatches:
                print(f"PASS {relative}: {candidate[0]['Info.plist/CFBundleIdentifier']} "
                      f"{candidate[0]['Info.plist/CFBundleShortVersionString']} ({candidate[0]['Info.plist/CFBundleVersion']})")
        except (ValueError, OSError, KeyError, plistlib.InvalidFileException) as error:
            print(f"FAIL {relative}: {error}", file=sys.stderr)
            failed = True
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
