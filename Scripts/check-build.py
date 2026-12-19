#!/usr/bin/env python3
"""Exercise the macOS build CLI and its published app in a temporary workspace."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "Fixtures" / "WeatherDesk"
STATION = "Seoul weather station"
EDITED_STATION = "Busan weather station"


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def run(args, *, cwd=None, expect_failure=False):
    result = subprocess.run(
        args, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, timeout=180,
    )
    output = result.stdout.strip()
    require(
        (result.returncode > 0 if expect_failure else result.returncode == 0),
        f"{args[0]} exited with status {result.returncode}\n{output}",
    )
    return output


def replace(path, old, new, *, preserve_mtime=False):
    stats = path.stat()
    source = path.read_text(encoding="utf-8")
    require(source.count(old) == 1, f"Unexpected fixture contents in {path}")
    path.write_text(source.replace(old, new), encoding="utf-8")
    if preserve_mtime:
        os.utime(path, ns=(stats.st_atime_ns, stats.st_mtime_ns))
        updated = path.stat()
        require(
            (updated.st_size, updated.st_mtime_ns) == (stats.st_size, stats.st_mtime_ns),
            f"Fixture edit changed the size or modification time of {path}",
        )


def verify_app(app, executable, station, revision):
    run(["/usr/bin/codesign", "--verify", "--strict", app])
    actual = run([executable, "--probe"])
    expected = f"com.example.WeatherDesk | {station} | 480 samples | sum=6080 | revision={revision}"
    require(actual == expected, f"Expected {expected!r}, got {actual!r}")


def verify_debug_symbols(work, executable):
    debug_map = run(["/usr/bin/xcrun", "dsymutil", "--dump-debug-map", executable])
    objects = re.findall(r"^\s*- filename:\s+'([^'\n]+\.o)'\s*$", debug_map, re.MULTILINE)
    require(bool(objects), "The published executable has no object paths in its debug map")
    for object_file in objects:
        require(Path(object_file).is_file(), f"Debug object is missing after publication: {object_file}")
    symbols = work / "WeatherDesk symbols.dSYM"
    run(["/usr/bin/xcrun", "dsymutil", executable, "-o", symbols])
    debug_info = run(["/usr/bin/xcrun", "dwarfdump", "--name", "ForecastReport", symbols])
    require('("ForecastReport")' in debug_info, "ForecastReport DWARF is missing from the dSYM")


def check_build(xbb, work):
    source = work / "WeatherDesk sources"
    shutil.copytree(FIXTURE, source)
    output = work / "Built products"
    app = output / "WeatherDesk.app"
    executable = app / "Contents" / "MacOS" / "WeatherDesk"
    resource = source / "Resources" / "Forecast.txt"
    built_resource = app / "Contents" / "Resources" / resource.name
    revision = source / "Sources" / "ForecastRevision.swift"
    command = [
        xbb, "build", "--project", source / "WeatherDesk.xcodeproj",
        "--target", "WeatherDesk", "--configuration", "Debug", "--sdk", "macosx",
        "--build-dir", output, "--mode", "incremental",
    ]

    def build(*, expect_failure=False):
        return run(command, cwd=source, expect_failure=expect_failure)

    log = build()
    require("[swift incremental]" in log, log)
    verify_app(app, executable, STATION, 1)
    print("PASS incremental macOS build and probe with spaces in both paths", flush=True)

    log = build()
    require("[reuse code]" in log and "[up to date]" in log, log)
    verify_app(app, executable, STATION, 1)
    print("PASS no-op build", flush=True)

    replace(revision, "value = 1", "value = 2", preserve_mtime=True)
    log = build()
    require("[swift incremental]" in log, log)
    verify_app(app, executable, STATION, 2)
    print("PASS same-size Swift edit with restored modification time", flush=True)

    replace(resource, STATION, EDITED_STATION)
    log = build()
    require("[reuse code]" in log and "[packaged]" in log, log)
    verify_app(app, executable, EDITED_STATION, 2)
    print("PASS resource-only edit reuses compiled code", flush=True)

    built_resource.write_text("damaged resource\n", encoding="utf-8")
    build()
    verify_app(app, executable, EDITED_STATION, 2)
    shutil.rmtree(app)
    build()
    verify_app(app, executable, EDITED_STATION, 2)
    print("PASS repair of damaged and missing published apps", flush=True)

    last_good_executable = executable.read_bytes()
    replace(revision, "value = 2", "value = missingBuildCheckRevision")
    log = build(expect_failure=True)
    require("error:" in log and "missingBuildCheckRevision" in log, log)
    require(executable.read_bytes() == last_good_executable, "A failed build changed the published executable")
    verify_app(app, executable, EDITED_STATION, 2)
    replace(revision, "value = missingBuildCheckRevision", "value = 3")
    build()
    verify_app(app, executable, EDITED_STATION, 3)
    print("PASS compile failure preserves the last good app and retry publishes the fix", flush=True)

    replace(revision, "value = 3", "value = 4")
    with ThreadPoolExecutor(max_workers=2) as pool:
        first = pool.submit(build)
        second = pool.submit(build)
        logs = [first.result(), second.result()]
    require(
        sum("[packaged]" in log for log in logs) == 1
        and sum("[up to date]" in log for log in logs) == 1,
        "\n---\n".join(logs),
    )
    verify_app(app, executable, EDITED_STATION, 4)
    print("PASS concurrent builds sharing an output", flush=True)

    debug_object = next(output.rglob("swift-0.o"))
    debug_object.unlink()
    build()
    require(debug_object.is_file(), "missing object was not restored")
    verify_app(app, executable, EDITED_STATION, 4)
    verify_debug_symbols(work, executable)
    print("PASS repaired missing object, persistent debug map and Swift DWARF", flush=True)

    command[-1] = "whole"
    command.append("--verbose")
    build()
    verify_app(app, executable, EDITED_STATION, 4)
    replace(revision, "value = 4", "value = 5")
    log = build()
    verify_app(app, executable, EDITED_STATION, 5)
    require("[swift whole]" in log, log)
    print("PASS whole-module rebuild publishes edited code", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xbb", type=Path, default=ROOT / ".build" / "release" / "xbb")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("the smoke test requires macOS and Xcode command-line tools")
    xbb = args.xbb.resolve()
    if not xbb.is_file() or not os.access(xbb, os.X_OK):
        parser.error(f"provide an executable build of xbb with --xbb ({xbb})")
    try:
        with tempfile.TemporaryDirectory(prefix="xbb smoke ") as work:
            check_build(xbb, Path(work).resolve())
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        print(f"FAIL {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
