#!/usr/bin/env python3
"""Compare Xcode, one XBB worker and shared Clang workers on a Tuist framework."""
import argparse
import hashlib
import json
from pathlib import Path
import platform
import statistics
import subprocess
import time

COUNT = 128
CONSUMERS = 8
PROJECT = '''import ProjectDescription
let project = Project(name: "Parts", targets: [
    .target(name: "Parts", destinations: .iOS, product: .framework, bundleId: "org.example.Parts",
            deploymentTargets: .iOS("17.0"),
            sources: ["Sources/*.c", "Sources/*.m", "Sources/*.cpp", "Sources/*.mm"],
            headers: .headers(public: ["Sources/Parts.h"], private: ["Sources/Section.h"]),
            settings: .settings(base: ["CLANG_ENABLE_MODULES": "NO", "DEFINES_MODULE": "YES",
                "CURRENT_PROJECT_VERSION": "42.7", "COPY_PHASE_STRIP": "NO"]))
])
'''
STEPS = ("clean", "unchanged", "edit", "restore")
ENGINES = ("xcodebuild", "xbb-1", "xbb")


def fixture(root, tuist):
    (root / "Tuist.swift").write_text("import ProjectDescription\nlet tuist = Tuist()\n")
    (root / "Project.swift").write_text(PROJECT)
    src = root / "Sources"
    src.mkdir()
    (src / "Parts.h").write_text('''#ifdef __cplusplus
extern "C" {
#endif
''' + "".join(f"const char *part{i}(void);\n" for i in range(COUNT)) + '''
#ifdef __cplusplus
}
#endif
''')
    header = src / "Section.h"
    header.write_text('#define STRING "section-original"\n')
    for i in range(COUNT):
        ext = ("c", "m", "cpp", "mm")[i % 4]
        text = '#include "Parts.h"\n'
        if i < CONSUMERS:
            text += '#include "Section.h"\n'
        value = "STRING" if i < CONSUMERS else f'"fixed-part-{i}"'
        (src / f"Part{i}.{ext}").write_text(text + f"const char *part{i}(void) {{ return {value}; }}\n")
    with (root / "generate.log").open("wb") as log:
        subprocess.run([tuist, "generate", "--no-open"], cwd=root, stdout=log, stderr=log, check=True)
    return header


def cycle(root, engine, number, header, xbb, sdk):
    name = f"{number}-{engine}"
    out = root / name
    native = engine != "xcodebuild"
    if native:
        product = out / "Parts.framework"
        command = [xbb, "build", "--project", "Parts.xcodeproj", "--target", "Parts",
                   "--sdk", "iphonesimulator", "--build-dir", out, "--no-profile"]
        if engine == "xbb-1":
            command += ["--jobs", "1"]
    else:
        product = out / "Build/Products/Debug-iphonesimulator/Parts.framework"
        command = ["xcodebuild", "-workspace", "Parts.xcworkspace", "-scheme", "Parts",
                   "-configuration", "Debug", "-destination", "generic/platform=iOS Simulator",
                   "-derivedDataPath", out, f"MODULE_CACHE_DIR={root}/sdk/ModuleCache.noindex",
                   f"SDK_STAT_CACHE_DIR={root}/sdk", f"ARCHS={platform.machine()}",
                   "COMPILER_INDEX_STORE_ENABLE=NO", "ONLY_ACTIVE_ARCH=YES", "build"]
    original = header.read_bytes()
    samples = {}
    try:
        for step in STEPS:
            edit = step == "edit"
            if step in ("edit", "restore"):
                header.write_bytes(original.replace(b"original", b"modified") if edit else original)
            path = root / f"{name}-{step}.log"
            with path.open("wb") as output:
                stamp = time.time()
                start = time.perf_counter()
                result = subprocess.run(command, cwd=root, stdout=output, stderr=output)
                seconds = round(time.perf_counter() - start, 4)
            if result.returncode:
                raise RuntimeError(f"Build failed. See {path}")
            binary = product / "Parts"
            subprocess.run(["codesign", "--verify", "--strict", product], check=True)
            image = binary.read_bytes()
            if (b"section-original" in image) == edit or (b"section-modified" in image) != edit:
                raise RuntimeError(f"Stale header contents after {name}-{step}")
            symbols = set(subprocess.check_output(["nm", "-gjU", binary], text=True).splitlines())
            required = {f"_part{i}" for i in range(COUNT)} | {"_PartsVersionString", "_PartsVersionNumber"}
            if not required <= symbols or b"@(#)PROGRAM:Parts  PROJECT:Parts-42.7\n" not in image:
                raise RuntimeError(f"Missing symbols after {name}-{step}")
            if step == "clean" and number == 0:
                subprocess.run(["xcrun", "swiftc", "-typecheck", "-sdk", sdk,
                                "-target", f"{platform.machine()}-apple-ios17.0-simulator",
                                "-F", product.parent, "-"], text=True, check=True,
                               input="import Parts\nlet _ = part0()\n")
            lines = path.read_text(errors="replace")
            count = lines.count("[clang] Parts ") if native else lines.count("\nCompileC ")
            expected = {"clean": COUNT + 1, "unchanged": 0, "edit": CONSUMERS, "restore": CONSUMERS}
            if native and count != expected[step]:
                raise RuntimeError(f"Unexpected recompilation count {count}. See {path}")
            samples[step] = dict(started_at_unix=stamp, seconds=seconds, objects=count)
    finally:
        if header.read_bytes() != original:
            header.write_bytes(original)
    return samples


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("xbb", "tuist", "output"):
        parser.add_argument("--" + key, type=Path, required=True)
    parser.add_argument("--runs", type=int, default=3)
    args = parser.parse_args()
    if not 1 <= args.runs <= 30:
        parser.error("--runs must be in 1...30")
    root = args.output.resolve()
    root.mkdir(parents=True)
    header = fixture(root, args.tuist.absolute())
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True).strip()
    report = dict(sources=COUNT, header_users=CONSUMERS, runs=args.runs,
                  chip=subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
                  xcode=subprocess.check_output(["xcodebuild", "-version"], text=True).strip(),
                  xbb_sha256=hashlib.sha256(args.xbb.read_bytes()).hexdigest(), rounds=[])
    for i in range(args.runs + 1):
        order = ENGINES[i % 3:] + ENGINES[:i % 3]
        samples = {e: cycle(root, e, i, header, args.xbb.resolve(), sdk) for e in order}
        report["rounds"].append(dict(warmup=i == 0, order=order, samples=samples))
        print(i, {e: samples[e]["clean"]["seconds"] for e in order}, flush=True)
    report["median_seconds"] = {
        engine: {step: statistics.median(r["samples"][engine][step]["seconds"] for r in report["rounds"][1:])
                 for step in STEPS} for engine in ENGINES}
    (root / "results.json").write_text(json.dumps(report, indent=2) + "\n")
    print(report["median_seconds"])


if __name__ == "__main__":
    main()
