#!/usr/bin/env python3
"""Check which image owns a static implementation after an edit in real Tuist workspaces."""

import argparse
import json
import os
from pathlib import Path
import runpy
import subprocess

workspace = runpy.run_path(str(Path(__file__).with_name("verify-workspace.py")))


def check(root, tuist, xbb, static, owner):
    root.mkdir(parents=True)
    workspace["fixture"](root, static)
    subprocess.run([tuist, "generate", "--no-open"], cwd=root, check=True)
    common = ["--workspace", "Example.xcworkspace", "--target", "Client", "--configuration", workspace["CONFIG"]]
    plan = json.loads(subprocess.check_output([xbb, "inspect", *common, "--preflight"], cwd=root))
    if len(plan["checks"]) != 4 or any(c["status"] != "planned" for c in plan["checks"]):
        raise RuntimeError(f"Incomplete preflight in {root}")

    core = root / "Core/Sources/Source.swift"
    original = core.read_bytes()
    stamp = core.stat()
    old, new = workspace["OLD"], workspace["NEW"]
    app = root / "products/Client.app"
    expected = {"Core", "Feature"} - set(static)
    for step in ("clean", "noop", "edit", "restore"):
        if step in ("edit", "restore"):
            core.write_bytes(original.replace(old, new) if step == "edit" else original)
            os.utime(core, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        report = root / (step + ".json")
        subprocess.run([xbb, "build", *common, "--no-profile", "--build-dir", "products", "--report", report],
                       cwd=root, check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
        if {p.stem for p in app.rglob("*.framework")} != expected:
            raise RuntimeError(f"Wrong embedded products in {app}")
        images = [app / "Client"] + [app / f"Frameworks/{name}.framework/{name}" for name in expected]
        for image in images:
            data = image.read_bytes()
            owns_code = image.name == owner
            if (old in data, new in data) != (owns_code and step != "edit", owns_code and step == "edit"):
                raise RuntimeError(f"Wrong implementation in {image} after {step}")
            imports = workspace["imports"](image)
            for name in static:
                if f"@rpath/{name}.framework/{name}" in imports:
                    raise RuntimeError(f"Dynamic reference to static {name} in {image}")
        events = json.loads(report.read_bytes())["compilation"]
        reasons = sorted(event["reason"] for event in events)
        if step == "noop" and reasons != ["unchanged"] * 3:
            raise RuntimeError(f"Unchanged code was rebuilt in {root}")
        if step in ("edit", "restore") and not expected and reasons != ["relink", "source-edit", "unchanged"]:
            raise RuntimeError(f"Expected a single compilation and app relink, got {reasons}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tuist", default="tuist")
    parser.add_argument("--xbb", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True, help="New directory")
    args = parser.parse_args()
    for static, owner in [(("Core",), "Feature"), (("Feature",), "Core"), (("Core", "Feature"), "Client")]:
        check(args.output.resolve() / "-".join(static), args.tuist, args.xbb.resolve(), static, owner)
    print("Verified three framework graphs through clean, unchanged, edited and restored builds")


if __name__ == "__main__":
    main()
