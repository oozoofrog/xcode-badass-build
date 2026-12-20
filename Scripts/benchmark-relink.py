#!/usr/bin/env python3
"""Compare two XBB binaries on a library implementation edit in a WeatherDesk copy."""

import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import statistics
import subprocess
import tempfile
import time

from benchmark import FIXTURES, verify


def prepare(root):
    shutil.copytree(FIXTURES / "WeatherDesk", root)
    project = root / "WeatherDesk.xcodeproj"
    file = project / "project.pbxproj"
    data = plistlib.loads(subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", file]))
    objects = data["objects"]
    owner = objects[data["rootObject"]]
    app = objects[owner["targets"][0]]
    sources = next(objects[i] for i in app["buildPhases"] if objects[i]["isa"] == "PBXSourcesBuildPhase")
    revision = next(i for i in sources["files"] if objects[objects[i]["fileRef"]]["path"] == "ForecastRevision.swift")
    sources["files"].remove(revision)
    objects["kit"] = dict(isa="PBXNativeTarget", name="ForecastKit", productType="com.apple.product-type.library.static",
                          buildConfigurationList="configs", buildPhases=["librarySources"])
    objects["configs"] = dict(isa="XCConfigurationList", buildConfigurations=["debug"])
    objects["debug"] = dict(isa="XCBuildConfiguration", name="Debug", buildSettings={"PRODUCT_NAME": "ForecastKit"})
    objects["librarySources"] = dict(isa="PBXSourcesBuildPhase", files=[revision])
    objects["dependency"] = dict(isa="PBXTargetDependency", target="kit")
    owner["targets"].append("kit")
    app["dependencies"].append("dependency")
    file.write_bytes(plistlib.dumps(data))
    report = root / "Sources/ForecastReport.swift"
    report.write_text("import ForecastKit\n" + report.read_text())
    return project


def sample(tool, project, out, mode):
    command = [tool, "build", "--project", project, "--target", "WeatherDesk", "--build-dir", out, "--mode", mode]
    source = project.parent / "Sources/ForecastRevision.swift"
    result = {}
    previous = {}
    for step, revision in [("clean", 1), ("noop", 1), ("edit", 2), ("restore", 1)]:
        if step != "noop":
            source.write_text(f"public enum ForecastRevision {{ public static var value: Int {{ {revision} }} }}\n")
        start = time.monotonic()
        process = subprocess.run(command, check=True, stdout=subprocess.PIPE, text=True)
        seconds = time.monotonic() - start
        verify(out / "WeatherDesk.app", "WeatherDesk", revision, 0)
        module = next(out.rglob("WeatherDesk.swiftmodule"))
        objects = {p.name: p.stat().st_mtime_ns for p in module.parent.glob("*.o")}
        if not objects:
            raise RuntimeError("No caller objects to verify")
        relink = "[relink] WeatherDesk" in process.stdout.splitlines()
        if (relink or step == "noop") and objects != previous:
            raise RuntimeError(f"Unexpected caller compilation at {step}")
        result[step] = dict(seconds=seconds, revision=revision, relink=relink,
                            caller_objects=len(objects), rewritten=sum(t != previous.get(p) for p, t in objects.items()))
        previous = objects
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--before", required=True, type=Path)
    parser.add_argument("--after", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--mode", choices=["whole", "incremental"], default="incremental")
    parser.add_argument("--runs", type=int, default=5)
    args = parser.parse_args()
    if args.runs < 1 or args.output.exists():
        parser.error("Use a new output directory and positive run count")
    tools = {"before": args.before.resolve(), "after": args.after.resolve()}
    report = dict(mode=args.mode, binaries={name: hashlib.sha256(tool.read_bytes()).hexdigest()
                                          for name, tool in tools.items()}, samples=[])
    args.output.mkdir(parents=True)
    with tempfile.TemporaryDirectory(dir=args.output.resolve()) as tmp:
        project = prepare(Path(tmp) / "WeatherDesk")
        for i in range(args.runs + 1):
            for name in (list(tools) if i % 2 else list(reversed(tools))):
                with tempfile.TemporaryDirectory(dir=tmp) as output:
                    times = sample(tools[name], project, Path(output), args.mode)
                report["samples"].append(dict(round=i, warmup=i == 0, tool=name, steps=times))
                print(i, name, {k: round(v["seconds"], 3) for k, v in times.items()}, flush=True)
    report["median_seconds"] = {
        name: {k: statistics.median(row["steps"][k]["seconds"] for row in report["samples"]
                                     if row["tool"] == name and not row["warmup"]) for k in times}
        for name in tools}
    (args.output / "results.json").write_text(json.dumps(report, indent=2) + "\n")
    print(report["median_seconds"])


if __name__ == "__main__":
    main()
