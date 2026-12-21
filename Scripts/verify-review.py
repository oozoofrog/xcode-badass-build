#!/usr/bin/env python3
"""Exercise the offline agent workflow on a generated workspace with no private inputs."""

import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import plistlib
import runpy
import shutil
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xbb", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--rounds", type=int, choices=range(1, 31), default=3)
    args = parser.parse_args()
    scale = runpy.run_path(str(Path(__file__).with_name("verify-scale.py")))
    xbb, area = args.xbb.resolve(), args.output.resolve()
    lint = shutil.which("swiftlint")
    if not lint:
        parser.error("SwiftLint must be on PATH")
    area.mkdir(parents=True)
    root, state, products, export = (area / name for name in ("checkout", "profiles", "products", "review"))
    root.mkdir()
    workspace = scale["fixture"](root, lint)
    inventory = scale["inspect"](xbb, workspace, lint)
    scale["check_blockers"](xbb, workspace)
    selection = ["--workspace", workspace, "--configuration", scale["CONFIG"], "--target", scale["APP"]]
    shared = [*selection, "--state-dir", state]
    probe = Path("Sources/Kit114/Kit114.swift")

    def run(label, *command, expected=0):
        path = area / (label + ".log")
        with path.open("wb") as log, path.with_suffix(".stderr").open("wb") as errors:
            result = subprocess.run([xbb, *command], stdout=log, stderr=errors, cwd=root)
        if result.returncode != expected:
            raise RuntimeError(f"Exit status {result.returncode} in {label}, see {path}")
        return path.read_text(errors="replace")

    missing = area / "missing"
    run("missing", "inspect", "--workspace", "Private.xcworkspace", "--target", "Private",
        "--preflight", "--to", missing, expected=1)
    if "before target planning" not in run("review-missing", "review", "--report", missing):
        raise RuntimeError("No offline diagnostic for a missing workspace")
    # The first source in the root app has an unsupported filter. The
    # remaining dependencies must still be checked without executing scripts.
    index = scale["OWNER"][scale["APP"]]
    project = root / f"P{index:03}.xcodeproj/project.pbxproj"
    original = project.read_bytes()
    invalid = area / "invalid"
    try:
        pbx = plistlib.loads(original)
        objects = pbx["objects"]
        sources = objects[scale["identifier"](index, "phase/compile/" + scale["APP"])]
        objects[sources["files"][0]]["platformFilter"] = "PrivatePlatform"
        project.write_bytes(plistlib.dumps(pbx))
        run("filter", "inspect", *selection, "--preflight", "--to", invalid, expected=1)
    finally:
        project.write_bytes(original)
    checks = json.loads((invalid / "report.json").read_bytes())["checks"]
    if (Counter(c["status"] for c in checks) != {"planned": 321, "unsupported": 1}
            or checks[-1].get("stage") != "dependencies"):
        raise RuntimeError("Invalid filter masked the rest of the graph")
    plan = area / "plan"
    run("plan", "inspect", *selection, "--preflight", "--to", plan)
    if json.loads((plan / "inventory.json").read_bytes()) != {"schema": 1, "summary": inventory}:
        raise RuntimeError("One-step export should contain only the declared graph summary")
    if json.loads((plan / "report.json").read_bytes()) != json.loads((root / "preflight.json").read_bytes()):
        raise RuntimeError("One-step preflight differs from the anonymous JSON")
    plan_text = (plan / "review.md").read_text()
    if run("verify-plan", "review", "--report", plan) not in plan_text:
        raise RuntimeError("Preflight review did not reproduce offline")
    if any(row not in plan_text for row in ("| `framework` | 271 |", "| `crossProject.link` | 115 | 510 |",
                                            "| `EXCLUDED_SOURCE_FILE_NAMES` | 128 | 128 |")):
        raise RuntimeError("Preflight review is missing declared graph counts")
    delta = run("compare-filter", "review", "--report", invalid, "--compare", plan)
    if "Planned  321/322 -> 322/322" not in delta:
        raise RuntimeError("Preflight comparison missed the repaired platform filter")
    run("tune", "tune", *shared, "--allow-scripts", "--rounds", str(args.rounds), "--check-load",
        "--candidates", "targets-6,targets-16", "--probe", probe, "--probe-kind", "body")
    run("export", "export", *shared, "--to", export)
    shutil.copytree(plan, export / "plan")
    shutil.copyfile(missing / "report.json", export / "setup.json")
    shutil.copyfile(invalid / "report.json", export / "filter.json")
    for name in ("blocked.json", "preflight.json"):
        shutil.copyfile(root / name, export / name)
    blocked = json.loads((export / "blocked.json").read_bytes())
    if sum("origin" in row for row in blocked["checks"]) != 2:
        raise RuntimeError("Expected the XBB rejection sites of both independent failures")
    review = run("review", "review", "--report", export)
    report = json.loads((export / "report.json").read_text())
    samples = report["samples"]
    if (not report["complete"] or len(samples) != (args.rounds + 1) * 9 or report["probeKind"] != "body"
            or any(s.get("activity") not in {"detected", "unavailable", "noMatch"} or s.get("failure") for s in samples)):
        raise RuntimeError("Expected a complete body probe with load samples")
    excluded = {s["round"] for s in samples if s["round"] and s["activity"] != "noMatch"}
    kept = args.rounds - len(excluded)
    if f"Load check kept {kept}/{args.rounds}" not in review or review != (export / "review.md").read_text():
        raise RuntimeError("Offline review differs from the exported evidence")
    if kept and "source-edit 1, unchanged 283" not in review:
        raise RuntimeError("Missing dependency edit evidence")
    selected = review.split("selected = ")[1].splitlines()[0]
    original = (root / probe).read_bytes()
    try:
        for step in ("clean", "edit", "restore"):
            if step != "clean":
                data = original.replace(b"-original-message", b"-modified-message") if step == "edit" else original
                (root / probe).write_bytes(data)
            path = export / (step + ".json")
            output = run(step, "build", *shared, "--allow-scripts", "--build-dir", products, "--report", path)
            profiles = [line for line in output.splitlines() if line.startswith("[profile] ")]
            if profiles != ([f"[profile] {selected}"] if kept >= 3 else []):
                raise RuntimeError(f"Unexpected active profile during {step}")
            scale["verify"](products / "Client.app", "Kit114" if step == "edit" else None)
            expected = {"fresh": 284} if step == "clean" else {"source-edit": 1, "unchanged": 283}
            if Counter(row["reason"] for row in json.loads(path.read_bytes())["compilation"]) != expected:
                raise RuntimeError(f"Unexpected compilation counts in {path}")
    finally:
        (root / probe).write_bytes(original)
    for first, second in [("blocked", "preflight"), ("clean", "edit"), ("edit", "restore")]:
        run("compare-" + first, "review", "--report", export / (first + ".json"),
            "--compare", export / (second + ".json"))
    identity = hashlib.sha256(xbb.read_bytes()).hexdigest()
    for path in export.rglob("*"):
        if not path.is_file():
            continue
        text = path.read_text()
        if path.suffix == ".json" and path.name != "inventory.json" and json.loads(text).get("xbbID") != identity:
            raise RuntimeError(f"Wrong XBB identity in {path}")
        if any(s in text for s in (str(area), "/Users/", "/Volumes/", "Private.xcworkspace",
                                   "PrivatePlatform", "Kit114", "Client.app", "Sandbox(Team)")):
            raise RuntimeError(f"Local data in {path}")
    print(f"Verified offline diagnostics, tuning ({kept}/{args.rounds} rounds) and build reports in {export}")


if __name__ == "__main__":
    main()
