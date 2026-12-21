#!/usr/bin/env python3
"""Compare synchronized PBX phase membership and resource copies against Xcode."""

import argparse
from pathlib import Path
import plistlib
import runpy
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xbb", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(parents=True)
    scale = runpy.run_path(str(Path(__file__).with_name("verify-scale.py")))
    target = "Kit115"
    config = scale["CONFIG"]
    index = scale["OWNER"][target]
    fixture = scale["Project"](root, index, None)
    fixture.write()
    project = root / f"P{index:03}.xcodeproj"
    file = project / "project.pbxproj"
    pbx = plistlib.loads(file.read_bytes())
    objects = pbx["objects"]

    def ref(key):
        return scale["identifier"](index, key + "/" + target)

    folder = root / "Sources" / target
    message = folder / "Message.txt"
    (folder / "Model.intentdefinition").write_bytes(scale["intent"]("SyncChoice"))
    objects[ref("exceptions")]["attributesByRelativePath"] = {"Model.intentdefinition": ["codegen"]}
    phases = objects[ref("target")]["buildPhases"]
    # The scale fixture's install phase has no role in a standalone framework.
    phases.remove(ref("phase/install0"))
    phases.append(ref("copy"))
    copy = dict(isa="PBXCopyFilesBuildPhase", files=[], dstSubfolderSpec="7", dstPath="Extras",
                buildActionMask="2147483647", runOnlyForDeploymentPostprocessing="0")
    objects[ref("copy")] = copy
    for phase, path in [("copy", message.name), ("phase/compile", target + ".swift"),
                        ("phase/resources", message.name)]:
        key = ref("membership/" + phase)
        objects[key] = dict(isa="PBXFileSystemSynchronizedGroupBuildPhaseMembershipExceptionSet",
                            buildPhase=ref(phase), membershipExceptions=[path])
        objects[ref("files")]["exceptions"].append(key)

    xcode = ["xcodebuild", "-project", project, "-scheme", target, "-configuration", config,
             "-destination", "generic/platform=iOS Simulator", "-derivedDataPath", root / "dd",
             "COMPILER_INDEX_STORE_ENABLE=NO", "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES", "build"]
    xbb = [args.xbb.resolve(), "build", "--project", project, "--target", target, "--configuration", config,
           "--sdk", "iphonesimulator", "--build-dir", root / "out", "--no-profile"]
    product = target + ".framework"
    built = root / "out" / product

    def run(cmd, label, error=None):
        log = root / (label + ".log")
        with log.open("wb") as handle:
            result = subprocess.run(cmd, cwd=root, stdout=handle, stderr=subprocess.STDOUT)
        text = log.read_text(errors="replace")
        if (result.returncode != 0) != bool(error) or (error and error not in text):
            raise RuntimeError(f"Unexpected build result in {log}")
        return text

    def verify(bundle):
        subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)
        copies = {str(p.relative_to(bundle)): p.read_bytes() for p in bundle.rglob(message.name)}
        if copies != {message.name: message.read_bytes(), copy["dstPath"] + "/" + message.name: message.read_bytes()}:
            raise RuntimeError(f"Wrong resource copies in {bundle}")
        if not (bundle / "Model.intentdefinition").is_file() or b"SyncChoice" not in (bundle / target).read_bytes():
            raise RuntimeError(f"No generated intent in {bundle}")

    for step in ("clean", "edit", "move"):
        if step == "move":
            copy["dstPath"] = "Moved/Folder"
        else:
            message.write_text(step + "\n")
        file.write_bytes(plistlib.dumps(pbx))
        # A destination-only move can leave an obsolete signature in Xcode 27.3.
        # Compare the incremental XBB product with a clean reference for that step.
        derived = root / ("dd-move" if step == "move" else "dd")
        xcode[xcode.index("-derivedDataPath") + 1] = derived
        run(xcode, "xcode-" + step)
        verify(derived / "Build/Products" / (config + "-iphonesimulator") / product)
        output = run(xbb, "xbb-" + step)
        verify(built)
        if step != "clean" and "[reuse code]" not in output:
            raise RuntimeError(f"Swift was unnecessarily recompiled during {step}")
    for invalid, reason in [("", "Multiple bundle inputs"), ("../escape", "membership")]:
        copy["dstPath"] = invalid
        file.write_bytes(plistlib.dumps(pbx))
        run(xbb, "xbb-" + reason, reason)
        copy["dstPath"] = "Moved/Folder"
        verify(built)
    print("Verified synchronized sources, intent generation, copy edits and failure recovery")


if __name__ == "__main__":
    main()
