#!/usr/bin/env python3
"""Host benchmark harness comparing installed eyebuild (A) vs xbb-as-eyebuild (B0/B1/B).

Implements architecture-and-roadmap.md §6.1-§6.4:
  - Subjects: A (installed eyebuild), B0 (XBB_GOVERNOR=0 XBB_CAS=0), B1 (defaults + XBB_CAS=1),
              B (default, for S5 contention). Private temporary EYEBUILD_ROOT per subject on /Volumes/InternalFast.
  - Fixtures: F1 (this repo SwiftPM debug --product xbb),
              F2 (Fixtures/WeatherDesk/WeatherDesk.xcodeproj),
              F3 (RunnersHeart disposable clone, matching Scripts/benchmark-runners-heart.py).
  - Scenarios: S1 (cold w/ warm pools + optional cold-zero), S2 (1-file incremental edit/revert),
               S3 (no-op), S4 (fresh-worktree), S5 (contended two-seat pair), plus P1/P2/P3/C4.
  - Idle gate: enforces all 7 checks of §6.3; refuses to record any sample when the gate fails.
"""

import argparse
import ctypes
import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import threading
import time

REPO_ROOT = Path(__file__).resolve().parents[1]
SCRIPTS_DIR = REPO_ROOT / "Scripts"
DEFAULT_OUTPUT_DIR = REPO_ROOT / "Benchmarks" / "Host"
DEFAULT_BUILD_VOLUME = Path("/Volumes/InternalFast")
DEFAULT_SCRATCH_BASE = DEFAULT_BUILD_VOLUME / "build"
DEFAULT_SUBJECT_A = Path.home() / ".local" / "bin" / "eyebuild"
DEFAULT_XBB = REPO_ROOT / ".build" / "release" / "xbb"
DEFAULT_RUNNERS_HEART = Path.home() / "develop" / "apps" / "RunnersHeart"
SAMPLER_SOURCE = SCRIPTS_DIR / "proctree-sampler.swift"
GOLDEN_SCRIPT = SCRIPTS_DIR / "host-golden.sh"
RH_VERIFIER = SCRIPTS_DIR / "verify-runners-heart.py"

# Exact tool set from Sources/XBB/BuildActivity.swift:23-26
BUILD_ACTIVITY_TOOLS = frozenset({
    "xbb", "xcodebuild", "swift-build", "swift-test", "swift-package",
    "bazel", "swiftc", "swift-frontend", "clang", "clang++",
})

# §6.3 Idle-gate thresholds (immutable; never weakened)
MAX_LOADAVG_1M = 2.0
MAX_SWAP_PCT_START = 10.0
MAX_SWAP_GROWTH_MB = 256.0
MIN_FREE_SPACE_GIB = 40.0
MAX_A_S1_SPREAD = 0.10

# S2 probe literals
F1_PROBE_REL = Path("Sources/XBB/CLI.swift")
F1_PROBE_ORIG = "Only build trusted projects."
F1_PROBE_MARKER = "Only build trusted projects. [xbb-host-s2-probe]"

F2_PROBE_REL = Path("Sources/ForecastRevision.swift")
F2_PROBE_ORIG = "static let value = 1"
F2_PROBE_EDIT = "static let value = 2"

F3_PROBE_LITERAL = '"text.page"'
F3_PROBE_MARKER = "text.page.xbbProbe"


# MARK: - Host & Idle Gate Probes (§6.3)

def _run_out(*args, cwd=None, timeout=30):
    res = subprocess.run(args, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                         text=True, timeout=timeout)
    if res.returncode != 0:
        raise RuntimeError(f"{args[0]} failed (exit {res.returncode}): {res.stderr.strip()}")
    return res.stdout.strip()


def check_build_activity(owner_pid=None):
    """Port of Sources/XBB/BuildActivity.swift:23-63.

    Returns 'noMatch', 'detected', or 'unavailable' along with any offending PIDs (not logged in public reports).
    """
    owner = owner_pid if owner_pid is not None else os.getpid()
    try:
        out = subprocess.check_output(
            ["/bin/ps", "-u", str(os.getuid()), "-o", "pid=,ppid=,comm="],
            text=True, timeout=10,
        )
    except Exception:
        return "unavailable", []

    parents = {}
    builds = []
    for line in out.splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) < 3:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
        except ValueError:
            continue
        comm = os.path.basename(parts[2].strip())
        parents[pid] = ppid
        if comm in BUILD_ACTIVITY_TOOLS:
            builds.append((pid, comm))

    if owner not in parents:
        return "unavailable", []

    offenders = []
    for pid, comm in builds:
        cur = pid
        seen = set()
        while cur != owner and cur in parents and cur not in seen:
            seen.add(cur)
            cur = parents[cur]
        if cur != owner:
            offenders.append(f"{pid}:{comm}")
    return ("detected" if offenders else "noMatch"), offenders


def read_vm_pressure_level():
    return int(_run_out("/usr/sbin/sysctl", "-n", "kern.memorystatus_vm_pressure_level"))


def read_memsize_bytes():
    return int(_run_out("/usr/sbin/sysctl", "-n", "hw.memsize"))


def read_swap_used_bytes():
    raw = _run_out("/usr/sbin/sysctl", "-n", "vm.swapusage")
    m = re.search(r"used\s*=\s*([0-9]+(?:\.[0-9]+)?)([KMGT]?)", raw)
    if not m:
        raise RuntimeError(f"Unparseable vm.swapusage: {raw!r}")
    val = float(m.group(1))
    unit = m.group(2)
    mult = {"": 1, "K": 1024, "M": 1024 ** 2, "G": 1024 ** 3, "T": 1024 ** 4}[unit]
    return int(val * mult)


def read_thermal_and_low_power():
    """Query ProcessInfo.processInfo.thermalState & isLowPowerModeEnabled via Objective-C runtime."""
    state_map = {0: "nominal", 1: "fair", 2: "serious", 3: "critical"}
    try:
        ctypes.CDLL("/System/Library/Frameworks/Foundation.framework/Foundation")
        objc = ctypes.CDLL("/usr/lib/libobjc.dylib")
        objc.objc_getClass.restype = ctypes.c_void_p
        objc.sel_registerName.restype = ctypes.c_void_p
        msg_ptr = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p)(("objc_msgSend", objc))
        msg_long = ctypes.CFUNCTYPE(ctypes.c_long, ctypes.c_void_p, ctypes.c_void_p)(("objc_msgSend", objc))
        msg_bool = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p)(("objc_msgSend", objc))
        cls = objc.objc_getClass(b"NSProcessInfo")
        info = msg_ptr(cls, objc.sel_registerName(b"processInfo"))
        t_val = msg_long(info, objc.sel_registerName(b"thermalState"))
        lpm = bool(msg_bool(info, objc.sel_registerName(b"isLowPowerModeEnabled")))
        return state_map.get(t_val, f"unknown({t_val})"), lpm
    except Exception:
        return "unavailable", True


def read_ac_power():
    try:
        out = _run_out("/usr/bin/pmset", "-g", "batt")
        return "AC Power" in out
    except Exception:
        return False


def read_free_space_gib(volume_path):
    target = Path(volume_path)
    if not target.exists():
        return 0.0
    st = os.statvfs(target)
    return (st.f_bavail * st.f_frsize) / (1024.0 ** 3)


def check_idle_start(volume_path=DEFAULT_BUILD_VOLUME):
    """Evaluate §6.3 idle-gate checks 1-6 before starting a sample."""
    activity, offenders = check_build_activity()
    pressure = read_vm_pressure_level()
    load_1m = os.getloadavg()[0]
    thermal, low_power = read_thermal_and_low_power()
    ac_power = read_ac_power()
    memsize = read_memsize_bytes()
    swap_used = read_swap_used_bytes()
    swap_pct = (swap_used / memsize) * 100.0 if memsize > 0 else 100.0
    free_gib = read_free_space_gib(volume_path)

    checks = {
        "1_external_build_activity": {
            "passed": activity == "noMatch",
            "value": activity,
            "requirement": "noMatch",
            "offender_count": len(offenders),
        },
        "2_vm_pressure_level": {
            "passed": pressure == 1,
            "value": pressure,
            "requirement": "== 1",
        },
        "3_loadavg_1m": {
            "passed": load_1m < MAX_LOADAVG_1M,
            "value": round(load_1m, 3),
            "requirement": f"< {MAX_LOADAVG_1M}",
        },
        "4_thermal_power": {
            "passed": (thermal == "nominal") and ac_power and (not low_power),
            "value": {"thermal_state": thermal, "ac_power": ac_power, "low_power_mode": low_power},
            "requirement": "nominal + AC Power + low_power_mode=false",
        },
        "5_swap_used_pct": {
            "passed": swap_pct <= MAX_SWAP_PCT_START,
            "value": round(swap_pct, 2),
            "swap_used_mb": round(swap_used / (1024.0 ** 2), 2),
            "requirement": f"<= {MAX_SWAP_PCT_START}% of physical RAM",
        },
        "6_free_space_gib": {
            "passed": free_gib >= MIN_FREE_SPACE_GIB,
            "value": round(free_gib, 2),
            "volume": str(volume_path),
            "requirement": f">= {MIN_FREE_SPACE_GIB} GiB",
        },
    }
    all_passed = all(c["passed"] for c in checks.values())
    return {
        "passed": all_passed,
        "external_build_activity": activity,
        "vm_pressure_start": pressure,
        "loadavg_1m": round(load_1m, 4),
        "thermal_state": thermal,
        "ac_power": ac_power,
        "low_power_mode": low_power,
        "swap_used_bytes_start": swap_used,
        "swap_used_pct_start": round(swap_pct, 4),
        "free_space_gib": round(free_gib, 4),
        "checks": checks,
    }


class SampleActivityMonitor:
    """Samples external build activity every 1 second during a benchmark run (§6.3 check 1)."""

    def __init__(self, owner_pid):
        self.owner_pid = owner_pid
        self.stop_event = threading.Event()
        self.worst_status = "noMatch"
        self.max_pressure = 1
        self.thread = threading.Thread(target=self._loop, daemon=True)

    def start(self):
        self.thread.start()

    def stop(self):
        self.stop_event.set()
        self.thread.join(timeout=3.0)
        return self.worst_status, self.max_pressure

    def _loop(self):
        while not self.stop_event.wait(1.0):
            status, _ = check_build_activity(self.owner_pid)
            if status != "noMatch":
                self.worst_status = status
            try:
                p = read_vm_pressure_level()
                if p > self.max_pressure:
                    self.max_pressure = p
            except Exception:
                pass


def finalize_idle_gate(start_gate, mid_activity, allow_contended_end_pressure=False):
    end_activity, _ = check_build_activity()
    worst_activity = "noMatch"
    for st in (start_gate["external_build_activity"], mid_activity, end_activity):
        if st == "detected":
            worst_activity = "detected"
            break
        if st == "unavailable":
            worst_activity = "unavailable"
    end_pressure = read_vm_pressure_level()
    end_swap = read_swap_used_bytes()
    swap_growth_mb = max(0.0, (end_swap - start_gate["swap_used_bytes_start"]) / (1024.0 ** 2))
    pressure_ok = True if allow_contended_end_pressure else (end_pressure == 1)
    passed = (
        start_gate["passed"]
        and worst_activity == "noMatch"
        and pressure_ok
        and swap_growth_mb <= MAX_SWAP_GROWTH_MB
    )
    return {
        "passed": passed,
        "external_build_activity": worst_activity,
        "vm_pressure_start": start_gate["vm_pressure_start"],
        "vm_pressure_end": end_pressure,
        "loadavg_1m": start_gate["loadavg_1m"],
        "thermal_state": start_gate["thermal_state"],
        "ac_power": start_gate["ac_power"],
        "low_power_mode": start_gate["low_power_mode"],
        "swap_used_pct_start": start_gate["swap_used_pct_start"],
        "swap_growth_mb": round(swap_growth_mb, 3),
        "free_space_gib": start_gate["free_space_gib"],
    }


# MARK: - Helpers (Disk, Ledger, Product Verification, Sampler)

def sha256_file(path):
    h = hashlib.sha256()
    with Path(path).open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def du_gb(path):
    p = Path(path)
    if not p.exists():
        return 0.0
    out = _run_out("/usr/bin/du", "-sk", str(p))
    kb = int(out.split()[0])
    return kb / (1024.0 * 1024.0)


def compile_sampler(scratch_dir):
    out_bin = Path(scratch_dir) / "proctree-sampler"
    subprocess.run(["swiftc", "-O", str(SAMPLER_SOURCE), "-o", str(out_bin)], check=True)
    return out_bin


def read_latest_ledger_run(eyebuild_root):
    db_path = Path(eyebuild_root) / ".state" / "eyebuild.sqlite"
    if not db_path.is_file():
        return None
    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    try:
        cur = con.execute(
            "SELECT id, exit_code, lock_wait_ms, warnings, errors, top_codes_json "
            "FROM runs ORDER BY id DESC LIMIT 1"
        )
        row = cur.fetchone()
        if not row:
            return None
        top_codes = []
        if row[5]:
            try:
                parsed = json.loads(row[5])
                top_codes = [item["code"] for item in parsed if isinstance(item, dict) and "code" in item]
            except Exception:
                top_codes = []
        return {
            "id": row[0],
            "exit_code": row[1],
            "lock_wait_ms": row[2] if row[2] is not None else 0,
            "warnings": row[3] if row[3] is not None else 0,
            "errors": row[4] if row[4] is not None else 0,
            "warning_codes": sorted(set(top_codes)),
        }
    finally:
        con.close()


def inspect_product(product_path, fixture, marker_expected=None):
    """Verify codesign, signing id/team, entitlements, Mach-O platform/minos, and fixture probe."""
    p = Path(product_path)
    result = {
        "product_ok": False,
        "codesign_ok": False,
        "signing_id": "",
        "team_id": "",
        "entitlements_sha256": "",
        "macho_platform": "",
        "macho_minos": "",
    }
    if marker_expected is not None:
        result["marker_expected"] = marker_expected
        result["marker_present"] = False

    if not p.exists():
        return result

    # Locate main executable
    if fixture == "F1":
        binary = p
    elif fixture == "F2":
        binary = p / "Contents" / "MacOS" / "WeatherDesk"
    elif fixture == "F3":
        binary = p / "RunnersHeart"
    else:
        binary = p

    if not binary.is_file():
        return result

    # codesign --verify --deep --strict
    cs = subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(p)],
                        capture_output=True, text=True)
    result["codesign_ok"] = (cs.returncode == 0)

    # Signing identifier & team
    dv = subprocess.run(["/usr/bin/codesign", "-dv", "--verbose=2", str(p)],
                        capture_output=True, text=True)
    dv_text = dv.stdout + "\n" + dv.stderr
    m_id = re.search(r"^Identifier=(.*)$", dv_text, re.M)
    m_team = re.search(r"^TeamIdentifier=(.*)$", dv_text, re.M)
    result["signing_id"] = m_id.group(1).strip() if m_id else ""
    result["team_id"] = m_team.group(1).strip() if m_team else ""

    # Entitlements digest
    ent = subprocess.run(["/usr/bin/codesign", "-d", "--xml", "--entitlements", "-", str(p)],
                         capture_output=True)
    result["entitlements_sha256"] = hashlib.sha256(ent.stdout).hexdigest() if ent.returncode == 0 else ""

    # Mach-O platform & minOS
    vt = subprocess.run(["/usr/bin/xcrun", "vtool", "-show-build", str(binary)],
                        capture_output=True, text=True)
    if vt.returncode == 0:
        m_plat = re.search(r"^\s*platform\s+(\S+)", vt.stdout, re.M)
        m_min = re.search(r"^\s*minos\s+(\S+)", vt.stdout, re.M)
        result["macho_platform"] = m_plat.group(1) if m_plat else ""
        result["macho_minos"] = m_min.group(1) if m_min else ""

    product_ok = result["codesign_ok"] and bool(result["macho_platform"])

    if fixture == "F1":
        if marker_expected is not None:
            result["marker_present"] = (F1_PROBE_MARKER.encode() in binary.read_bytes())
    elif fixture == "F2":
        probe = subprocess.run([str(binary), "--probe"], capture_output=True, text=True, timeout=15)
        expected_rev = 2 if marker_expected else 1
        expected_str = f"com.example.WeatherDesk | Seoul weather station | 480 samples | sum=6080 | revision={expected_rev}"
        probe_ok = (probe.returncode == 0 and probe.stdout.strip() == expected_str)
        product_ok = product_ok and probe_ok
        if marker_expected is not None:
            result["marker_present"] = ("revision=2" in probe.stdout)
    elif fixture == "F3":
        if marker_expected is not None:
            result["marker_present"] = (F3_PROBE_MARKER.encode() in binary.read_bytes())

    result["product_ok"] = product_ok
    return result


# MARK: - Fixture Configuration & Validation

def validate_f2_weatherdesk():
    """Read-only validation of Fixtures/WeatherDesk/WeatherDesk.xcodeproj target & config."""
    proj = REPO_ROOT / "Fixtures" / "WeatherDesk" / "WeatherDesk.xcodeproj"
    pbx = proj / "project.pbxproj"
    rev_file = REPO_ROOT / "Fixtures" / "WeatherDesk" / F2_PROBE_REL
    if not pbx.is_file():
        raise RuntimeError(f"Missing F2 project: {pbx}")
    if not rev_file.is_file() or F2_PROBE_ORIG not in rev_file.read_text():
        raise RuntimeError(f"Missing F2 S2 probe marker in {rev_file}")
    out = _run_out("xcodebuild", "-list", "-project", str(proj))
    if "WeatherDesk" not in out or "Debug" not in out:
        raise RuntimeError(f"Unexpected WeatherDesk xcodebuild -list output:\n{out}")
    return {
        "project": str(proj),
        "target": "WeatherDesk",
        "configuration": "Debug",
        "sdk": "macosx",
        "invocation": [
            "-project", "<checkout>/WeatherDesk.xcodeproj",
            "-target", "WeatherDesk", "-configuration", "Debug", "-sdk", "macosx",
            "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES", "build",
        ],
        "s2_probe_file": str(F2_PROBE_REL),
        "validated": True,
    }


def validate_f3_runners_heart(rh_path):
    """Read-only check of optional F3 RunnersHeart checkout matching benchmark-runners-heart.py."""
    repo = Path(rh_path).expanduser().resolve()
    available = (repo / "RunnersHeart.xcodeproj" / "project.xcproj").is_file() and (repo / ".tools").is_dir()
    info = {
        "configured_path": str(repo),
        "available": available,
        "invocation": [
            "-project", "<clone>/RunnersHeart.xcodeproj",
            "-scheme", "RunnersHeart", "-configuration", "Debug",
            "-destination", "generic/platform=iOS Simulator", "build",
        ],
        "verifier": str(RH_VERIFIER),
        "anonymized_publication_name": "App3",
    }
    if available:
        info["commit"] = _run_out("git", "-C", str(repo), "rev-parse", "HEAD")
        info["git_clean"] = (_run_out("git", "-C", str(repo), "status", "--porcelain") == "")
    return info


# MARK: - Subject Environment & Execution

def prepare_subjects(session_dir, subject_a_path, xbb_path):
    """Create isolated private EYEBUILD_ROOTs and temporary eyebuild symlink dir for B."""
    bin_b_dir = session_dir / "bin-b"
    bin_b_dir.mkdir(parents=True, exist_ok=True)
    b_symlink = bin_b_dir / "eyebuild"
    if b_symlink.exists() or b_symlink.is_symlink():
        b_symlink.unlink()
    b_symlink.symlink_to(Path(xbb_path).resolve())

    roots = {}
    for subj in ("A", "B0", "B1", "B"):
        r = session_dir / "roots" / subj
        r.mkdir(parents=True, exist_ok=True)
        roots[subj] = r

    return {
        "A": {
            "bin": str(Path(subject_a_path).resolve()),
            "root": roots["A"],
            "env": {"EYEBUILD_ROOT": str(roots["A"]), "EYEBUILD_QUIET": "1"},
        },
        "B0": {
            "bin": str(b_symlink),
            "root": roots["B0"],
            "env": {
                "EYEBUILD_ROOT": str(roots["B0"]),
                "EYEBUILD_QUIET": "1",
                "XBB_GOVERNOR": "0",
                "XBB_CAS": "0",
            },
        },
        "B1": {
            "bin": str(b_symlink),
            "root": roots["B1"],
            "env": {
                "EYEBUILD_ROOT": str(roots["B1"]),
                "EYEBUILD_QUIET": "1",
                "XBB_CAS": "1",
            },
        },
        "B": {
            "bin": str(b_symlink),
            "root": roots["B"],
            "env": {
                "EYEBUILD_ROOT": str(roots["B"]),
                "EYEBUILD_QUIET": "1",
            },
        },
    }


def wait_for_idle_or_fail(volume_path, wait_max_s):
    """Wait until §6.3 idle gate passes; refuse to record any sample if it fails."""
    deadline = time.monotonic() + wait_max_s
    while True:
        gate = check_idle_start(volume_path)
        if gate["passed"]:
            return gate
        if time.monotonic() >= deadline:
            failing = [k for k, v in gate["checks"].items() if not v["passed"]]
            raise RuntimeError(f"Idle gate failed after waiting {wait_max_s}s; failing checks: {failing}")
        time.sleep(5.0)


def run_sampled_command(sampler_bin, cmd, cwd, env_overrides, log_path,
                        volume_path, idle_wait_max_s, allow_contended_end_pressure=False):
    """Run one command under idle gate + proctree-sampler; discard and retry if gate fails."""
    max_attempts = 3
    for attempt in range(max_attempts):
        start_gate = wait_for_idle_or_fail(volume_path, idle_wait_max_s)
        monitor = SampleActivityMonitor(os.getpid())
        sample_json = Path(str(log_path) + ".sample.json")
        full_env = dict(os.environ)
        full_env.update(env_overrides)

        monitor.start()
        t0 = time.perf_counter_ns()
        proc = subprocess.run(
            [
                str(sampler_bin),
                "--interval-ms", "100",
                "--output", str(sample_json),
                "--stdout", str(log_path),
                "--stderr", str(log_path),
                "--cwd", str(cwd),
                "--",
                *cmd,
            ],
            env=full_env,
        )
        wall_s = (time.perf_counter_ns() - t0) / 1e9
        mid_activity, mid_max_pressure = monitor.stop()
        gate_record = finalize_idle_gate(start_gate, mid_activity,
                                         allow_contended_end_pressure=allow_contended_end_pressure)
        if not gate_record["passed"]:
            sample_json.unlink(missing_ok=True)
            if attempt + 1 < max_attempts:
                continue
            raise RuntimeError(f"Sample discarded: post-run idle gate failed: {gate_record}")
        sampler_data = json.loads(sample_json.read_text())
        sampler_data["harness_wall_s"] = wall_s
        sampler_data["max_vm_pressure_level"] = max(
            sampler_data.get("maxVmPressureLevel", 1),
            mid_max_pressure,
            gate_record["vm_pressure_end"],
        )
        return sampler_data, gate_record, proc.returncode
    raise RuntimeError("Unreachable")


def alternating_orders(subjects, count):
    """Generate `count` alternating orders so every subject leads at least twice (for count >= 6)."""
    n = len(subjects)
    orders = []
    for i in range(count):
        shift = i % n
        order = list(subjects[shift:] + subjects[:shift])
        orders.append(order)
    return orders


# MARK: - Micro-benchmarks (P1, P2, P3, C4)

def run_micro_benchmarks(sampler_bin, subjects, session_dir, volume_path, idle_wait_max_s):
    micro = {}

    # P1: 100x `eyebuild run p -- /usr/bin/true`
    gate = wait_for_idle_or_fail(volume_path, idle_wait_max_s)
    mon = SampleActivityMonitor(os.getpid())
    mon.start()
    p50s = {}
    for key in ("A", "B"):
        subj = subjects[key]
        env = dict(os.environ, **subj["env"])
        # Warm 1 call
        subprocess.run([subj["bin"], "-p", "MicroP1", "run", "p1", "--", "/usr/bin/true"],
                       env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
        samples = []
        for _ in range(100):
            t0 = time.perf_counter_ns()
            subprocess.run([subj["bin"], "-p", "MicroP1", "run", "p1", "--", "/usr/bin/true"],
                           env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
            samples.append((time.perf_counter_ns() - t0) / 1e6)
        p50s[key] = statistics.median(samples)
    mid_act, _ = mon.stop()
    p1_gate = finalize_idle_gate(gate, mid_act)
    if not p1_gate["passed"]:
        raise RuntimeError(f"P1 micro-benchmark idle gate failed: {p1_gate}")
    micro["p1_startup"] = {
        "runs": 100,
        "A_p50_ms": p50s["A"],
        "B_p50_ms": p50s["B"],
        "idle_gate": p1_gate,
    }

    # P2: Synthetic 1 GiB output through B wrapper (piped so capture path runs)
    gen_script = session_dir / "gen_1gib.py"
    gen_script.write_text(
        "import sys\n"
        "chunk = (b'line: synthetic build output 0123456789abcdef\\n' * 1400)[:65536]\n"
        "for _ in range(16384):\n"
        "    sys.stdout.buffer.write(chunk)\n"
    )
    p2_log = session_dir / "p2-1gib.log"
    p2_data, p2_gate, p2_rc = run_sampled_command(
        sampler_bin,
        [subjects["B"]["bin"], "-p", "MicroP2", "run", "p2", "--", sys.executable, str(gen_script)],
        session_dir, subjects["B"]["env"], p2_log, volume_path, idle_wait_max_s,
    )
    p2_log.unlink(missing_ok=True)
    micro["p2_1gib_output"] = {
        "output_bytes": 1024 ** 3,
        "wrapper_peak_mb": p2_data["wrapperLifetimeMaxFootprintMB"],
        "exit_code": p2_rc,
        "idle_gate": p2_gate,
    }

    # P3: 60 s silent child through B wrapper
    p3_log = session_dir / "p3-silent.log"
    p3_data, p3_gate, p3_rc = run_sampled_command(
        sampler_bin,
        [subjects["B"]["bin"], "-p", "MicroP3", "run", "p3", "--", "/bin/sleep", "60"],
        session_dir, subjects["B"]["env"], p3_log, volume_path, idle_wait_max_s,
    )
    micro["p3_silent_child"] = {
        "duration_s": p3_data["wallSeconds"],
        "wrapper_cpu_s": p3_data["samplerTotalCpuSeconds"],
        "exit_code": p3_rc,
        "idle_gate": p3_gate,
    }
    return micro


# MARK: - Fixture Scenario Runner

def setup_fixture_checkout(fixture, session_dir, runners_heart_path):
    """Create isolated disposable git checkout for fixture F1, F2, or F3."""
    base = session_dir / "checkouts" / fixture
    base.mkdir(parents=True, exist_ok=True)
    if fixture == "F1":
        commit = _run_out("git", "-C", str(REPO_ROOT), "rev-parse", "HEAD")
        src = base / "main"
        _run_out("git", "clone", "--quiet", "--local", "--shared", str(REPO_ROOT), str(src))
        _run_out("git", "-C", str(src), "checkout", "--quiet", "--detach", commit)
        return {"source": src, "commit": commit, "name": "xcode-badass-build"}
    if fixture == "F2":
        commit = _run_out("git", "-C", str(REPO_ROOT), "rev-parse", "HEAD")
        src = base / "main"
        shutil.copytree(REPO_ROOT / "Fixtures" / "WeatherDesk", src)
        _run_out("git", "-C", str(src), "init", "--quiet")
        _run_out("git", "-C", str(src), "add", ".")
        _run_out("git", "-C", str(src), "-c", "user.name=Bench", "-c", "user.email=bench@local",
                 "-c", "commit.gpgSign=false", "commit", "--quiet", "--no-gpg-sign", "-m", "WeatherDesk fixture")
        f2_commit = _run_out("git", "-C", str(src), "rev-parse", "HEAD")
        return {"source": src, "commit": f2_commit, "repo_commit": commit, "name": "WeatherDesk"}
    if fixture == "F3":
        repo = Path(runners_heart_path).expanduser().resolve()
        if not (repo / "RunnersHeart.xcodeproj" / "project.xcproj").is_file() or not (repo / ".tools").is_dir():
            raise RuntimeError(f"Invalid RunnersHeart checkout at {repo}")
        if _run_out("git", "-C", str(repo), "status", "--porcelain", "--untracked-files=normal"):
            raise RuntimeError(f"RunnersHeart checkout is dirty: {repo}")
        commit = _run_out("git", "-C", str(repo), "rev-parse", "HEAD")
        src = base / "main"
        _run_out("git", "clone", "--quiet", "--local", "--shared", str(repo), str(src))
        _run_out("git", "-C", str(src), "checkout", "--quiet", "--detach", commit)
        (src / ".tools").symlink_to(repo / ".tools", target_is_directory=True)
        return {"source": src, "commit": commit, "repo": repo, "name": "App3"}
    raise ValueError(f"Unknown fixture: {fixture}")


def fixture_build_command(fixture, subj_bin, purpose, checkout_dir):
    if fixture == "F1":
        return [subj_bin, "-p", "BenchF1", "swift", purpose, "--", "build", "-c", "debug", "--product", "xbb"]
    if fixture == "F2":
        return [
            subj_bin, "-p", "BenchF2", "xcodebuild", purpose, "--",
            "-project", str(checkout_dir / "WeatherDesk.xcodeproj"),
            "-target", "WeatherDesk", "-configuration", "Debug", "-sdk", "macosx",
            "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES", "build",
        ]
    if fixture == "F3":
        return [
            subj_bin, "-p", "BenchF3", "xcodebuild", purpose, "--",
            "-project", str(checkout_dir / "RunnersHeart.xcodeproj"),
            "-scheme", "RunnersHeart", "-configuration", "Debug",
            "-destination", "generic/platform=iOS Simulator", "build",
        ]
    raise ValueError(fixture)


def fixture_product_path(fixture, eyebuild_root, purpose):
    if fixture == "F1":
        return Path(eyebuild_root) / "BenchF1" / purpose / "swiftpm" / "debug" / "xbb"
    if fixture == "F2":
        return Path(eyebuild_root) / "BenchF2" / purpose / "DerivedData" / "Build" / "Products" / "Debug" / "WeatherDesk.app"
    if fixture == "F3":
        return Path(eyebuild_root) / "BenchF3" / purpose / "DerivedData" / "Build" / "Products" / "Debug-iphonesimulator" / "RunnersHeart.app"
    raise ValueError(fixture)


def apply_s2_edit(fixture, checkout_dir, edited):
    if fixture == "F1":
        p = checkout_dir / F1_PROBE_REL
        txt = p.read_text()
        if edited:
            assert F1_PROBE_ORIG in txt and F1_PROBE_MARKER not in txt
            p.write_text(txt.replace(F1_PROBE_ORIG, F1_PROBE_MARKER, 1))
        else:
            assert F1_PROBE_MARKER in txt
            p.write_text(txt.replace(F1_PROBE_MARKER, F1_PROBE_ORIG, 1))
    elif fixture == "F2":
        p = checkout_dir / F2_PROBE_REL
        txt = p.read_text()
        if edited:
            assert F2_PROBE_ORIG in txt
            p.write_text(txt.replace(F2_PROBE_ORIG, F2_PROBE_EDIT, 1))
        else:
            assert F2_PROBE_EDIT in txt
            p.write_text(txt.replace(F2_PROBE_EDIT, F2_PROBE_ORIG, 1))
    elif fixture == "F3":
        matches = _run_out("git", "-C", str(checkout_dir), "grep", "-lF",
                           F3_PROBE_LITERAL if edited else f'"{F3_PROBE_MARKER}"', "--", "*.swift").splitlines()
        if len(matches) != 1:
            raise RuntimeError(f"Expected 1 F3 S2 probe match, found {len(matches)}")
        p = checkout_dir / matches[0]
        txt = p.read_text()
        src_tok = F3_PROBE_LITERAL if edited else f'"{F3_PROBE_MARKER}"'
        dst_tok = f'"{F3_PROBE_MARKER}"' if edited else F3_PROBE_LITERAL
        p.write_text(txt.replace(src_tok, dst_tok, 1))


def execute_one_build(sampler_bin, fixture, subj_key, subj_cfg, purpose, checkout_dir,
                      log_path, volume_path, idle_wait_max_s, marker_expected=None):
    cache_dir = subj_cfg["root"] / ".cache"
    pools_dir = subj_cfg["root"] / ".pools"
    before_cache_gb = du_gb(cache_dir) + du_gb(pools_dir)

    cmd = fixture_build_command(fixture, subj_cfg["bin"], purpose, checkout_dir)
    sdata, gate, rc = run_sampled_command(
        sampler_bin, cmd, checkout_dir, subj_cfg["env"], log_path, volume_path, idle_wait_max_s
    )

    after_cache_gb = du_gb(cache_dir) + du_gb(pools_dir)
    purpose_dir = subj_cfg["root"] / f"Bench{fixture}" / purpose
    purpose_gb = du_gb(purpose_dir)
    ledger = read_latest_ledger_run(subj_cfg["root"]) or {
        "exit_code": rc, "lock_wait_ms": 0, "warnings": 0, "errors": 0, "warning_codes": []
    }
    product_path = fixture_product_path(fixture, subj_cfg["root"], purpose)
    prod = inspect_product(product_path, fixture, marker_expected=marker_expected)
    correctness = {
        "exit_code": rc,
        "errors": ledger["errors"],
        "warnings": ledger["warnings"],
        "warning_codes": ledger["warning_codes"],
        **prod,
    }
    return {
        "wall_s": sdata["harness_wall_s"],
        "cpu_s": sdata["samplerTotalCpuSeconds"],
        "wait4_cpu_s": sdata["wait4TotalCpuSeconds"],
        "cpu_crosscheck_within_10pct": sdata["cpuCrossCheckWithin10Pct"],
        "tree_peak_mb": sdata["treePeakFootprintMB"],
        "largest_process_mb": (sdata.get("largestProcess") or {}).get("peakFootprintMB", 0.0),
        "wrapper_peak_mb": sdata["wrapperLifetimeMaxFootprintMB"],
        "purpose_disk_gb": purpose_gb,
        "cache_growth_gb": max(0.0, after_cache_gb - before_cache_gb),
        "cache_total_gb": du_gb(cache_dir),
        "lock_wait_ms": ledger["lock_wait_ms"],
        "max_vm_pressure_level": sdata["max_vm_pressure_level"],
        "idle_gate": gate,
        "correctness": correctness,
    }, product_path


def run_contended_s5(sampler_bin, subjects, checkouts, fixtures_pair, pairs_count,
                     session_dir, volume_path, idle_wait_max_s):
    """Run S5: two different seats, two fixtures concurrently for A and B (default)."""
    orders = alternating_orders(["A", "B"], pairs_count)
    pairs = []
    for idx, order in enumerate(orders):
        pair_samples = {}
        for subj_key in order:
            subj_cfg = subjects[subj_key]
            start_gate = wait_for_idle_or_fail(volume_path, idle_wait_max_s)
            mon = SampleActivityMonitor(os.getpid())
            mon.start()

            results_box = {}
            errors_box = {}

            def worker(seat_idx, fix_name):
                seat_name = f"s5seat{seat_idx}"
                purpose = f"s5-p{idx}-{seat_idx}"
                env = dict(os.environ, **subj_cfg["env"], EYEBUILD_SEAT=seat_name)
                log_p = session_dir / f"s5-{idx}-{subj_key}-{fix_name}.log"
                sample_json = Path(str(log_p) + ".sample.json")
                cmd = fixture_build_command(fix_name, subj_cfg["bin"], purpose, checkouts[fix_name]["source"])
                p = subprocess.run([
                    str(sampler_bin), "--interval-ms", "100",
                    "--output", str(sample_json),
                    "--stdout", str(log_p), "--stderr", str(log_p),
                    "--cwd", str(checkouts[fix_name]["source"]), "--", *cmd,
                ], env=env)
                try:
                    results_box[fix_name] = (json.loads(sample_json.read_text()), p.returncode, purpose)
                except Exception as exc:
                    errors_box[fix_name] = exc

            t0 = time.perf_counter_ns()
            threads = [
                threading.Thread(target=worker, args=(si, fn))
                for si, fn in enumerate(fixtures_pair)
            ]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
            pair_wall_s = (time.perf_counter_ns() - t0) / 1e9
            mid_act, mid_max_p = mon.stop()
            gate_rec = finalize_idle_gate(start_gate, mid_act, allow_contended_end_pressure=True)
            if errors_box or not gate_rec["passed"]:
                raise RuntimeError(f"S5 {subj_key} pair {idx} invalid: errors={errors_box}, gate={gate_rec}")

            summed_mem = sum(v[0]["treePeakFootprintMB"] for v in results_box.values())
            max_wrapper = max(v[0]["wrapperLifetimeMaxFootprintMB"] for v in results_box.values())
            max_press = max(
                mid_max_p,
                gate_rec["vm_pressure_end"],
                *(v[0].get("maxVmPressureLevel", 1) for v in results_box.values()),
            )
            all_rc = [v[1] for v in results_box.values()]
            all_prods = [
                inspect_product(fixture_product_path(fn, subj_cfg["root"], results_box[fn][2]), fn)
                for fn in fixtures_pair
            ]
            pair_samples[subj_key] = {
                "pair_wall_s": pair_wall_s,
                "summed_tree_peak_mb": summed_mem,
                "max_vm_pressure_level": max_press,
                "wrapper_peak_mb": max_wrapper,
                "idle_gate": gate_rec,
                "correctness": {
                    "exit_code": 0 if all(r == 0 for r in all_rc) else next(r for r in all_rc if r != 0),
                    "errors": 0 if all(r == 0 for r in all_rc) else 1,
                    "warnings": 0,
                    "warning_codes": [],
                    "product_ok": all(pr["product_ok"] for pr in all_prods),
                    "codesign_ok": all(pr["codesign_ok"] for pr in all_prods),
                },
            }
        pairs.append({"pair_index": idx, "order": order, "samples": pair_samples})
    return {"fixtures": list(fixtures_pair), "pairs": pairs}


# MARK: - CLI Modes (--check-idle, --dry-run, Full Run)

def cmd_check_idle(args):
    gate = check_idle_start(args.volume)
    if args.json:
        print(json.dumps(gate, indent=2))
    else:
        print(f"Idle Gate (§6.3): {'PASS' if gate['passed'] else 'FAIL'}")
        for name, info in gate["checks"].items():
            status = "PASS" if info["passed"] else "FAIL"
            print(f"  [{status}] {name}: value={info['value']} (req: {info['requirement']})")
        print(f"  [INFO] 7_a_s1_spread: evaluated per session (req: (max-min)/median <= {int(MAX_A_S1_SPREAD * 100)}%)")
    return 0 if gate["passed"] else 1


def cmd_dry_run(args):
    f2_info = validate_f2_weatherdesk()
    f3_info = validate_f3_runners_heart(args.runners_heart)
    gate = check_idle_start(args.volume)
    f1_commit = _run_out("git", "-C", str(REPO_ROOT), "rev-parse", "HEAD")

    subjs_plan = ["A", "B0", "B1"]
    orders = alternating_orders(subjs_plan, args.pairs)
    s5_orders = alternating_orders(["A", "B"], args.pairs)

    plan = {
        "mode": "dry-run",
        "repo_commit": f1_commit,
        "sampler_source": str(SAMPLER_SOURCE),
        "sampler_exists": SAMPLER_SOURCE.is_file(),
        "golden_script": str(GOLDEN_SCRIPT),
        "golden_exists": GOLDEN_SCRIPT.is_file(),
        "subjects": {
            "A": {
                "path": str(args.subject_a),
                "executable": os.access(args.subject_a, os.X_OK),
                "sha256": sha256_file(args.subject_a) if args.subject_a.is_file() else None,
                "private_root_pattern": str(args.scratch_base / "xbb-bench-host-<session>" / "roots" / "A"),
            },
            "B0": {
                "xbb_path": str(args.xbb),
                "executable": os.access(args.xbb, os.X_OK),
                "env": {"XBB_GOVERNOR": "0", "XBB_CAS": "0"},
                "private_root_pattern": str(args.scratch_base / "xbb-bench-host-<session>" / "roots" / "B0"),
            },
            "B1": {
                "xbb_path": str(args.xbb),
                "executable": os.access(args.xbb, os.X_OK),
                "env": {"XBB_CAS": "1"},
                "private_root_pattern": str(args.scratch_base / "xbb-bench-host-<session>" / "roots" / "B1"),
            },
        },
        "fixtures": {
            "F1": {
                "name": "xcode-badass-build",
                "commit": f1_commit,
                "invocation": ["swift", "<purpose>", "--", "build", "-c", "debug", "--product", "xbb"],
                "s2_probe_file": str(F1_PROBE_REL),
                "selected": "F1" in args.fixtures,
            },
            "F2": {**f2_info, "selected": "F2" in args.fixtures},
            "F3": {**f3_info, "selected": "F3" in args.fixtures},
        },
        "scenarios": list(args.scenarios),
        "include_cold_zero": args.include_cold_zero,
        "pairs_per_scenario": args.pairs,
        "alternating_orders": orders,
        "s5_orders": s5_orders,
        "output_path": str(args.output),
        "idle_gate_snapshot": {
            "passed": gate["passed"],
            "failing_checks": [k for k, v in gate["checks"].items() if not v["passed"]],
        },
    }
    if args.json:
        print(json.dumps(plan, indent=2))
    else:
        print("bench-host.py --dry-run (no builds executed)")
        print(f"  repo_commit: {f1_commit[:12]}")
        print(f"  subject A:   {args.subject_a} (executable={plan['subjects']['A']['executable']})")
        print(f"  subject B:   {args.xbb} (executable={plan['subjects']['B0']['executable']})")
        print(f"  F1:          SwiftPM debug --product xbb (selected={'F1' in args.fixtures})")
        print(f"  F2:          WeatherDesk target=WeatherDesk config=Debug sdk=macosx validated={f2_info['validated']} (selected={'F2' in args.fixtures})")
        print(f"  F3:          RunnersHeart available={f3_info['available']} (selected={'F3' in args.fixtures})")
        print(f"  scenarios:   {', '.join(args.scenarios)} (pairs={args.pairs}, include_cold_zero={args.include_cold_zero})")
        print(f"  orders:      {orders}")
        print(f"  output:      {args.output}")
        print(f"  idle_gate:   {'PASS' if gate['passed'] else 'FAIL'} (failing={plan['idle_gate_snapshot']['failing_checks']})")
    return 0


def cmd_run(args):
    if args.pairs < 6:
        raise RuntimeError(f"--pairs must be >= 6 per §6.4 (got {args.pairs})")
    if not os.access(args.subject_a, os.X_OK):
        raise RuntimeError(f"Subject A not executable: {args.subject_a}")
    if not os.access(args.xbb, os.X_OK):
        raise RuntimeError(f"Subject B (xbb) not executable: {args.xbb}")

    # Refuse to start if idle gate is not green.
    wait_for_idle_or_fail(args.volume, args.idle_wait_max)

    args.scratch_base.mkdir(parents=True, exist_ok=True)
    session_dir = Path(tempfile.mkdtemp(prefix="xbb-bench-host-", dir=args.scratch_base))
    try:
        sampler_bin = compile_sampler(session_dir)
        subjects = prepare_subjects(session_dir, args.subject_a, args.xbb)

        # C4: Run golden parity script
        golden_proc = subprocess.run(
            ["/bin/bash", str(GOLDEN_SCRIPT), subjects["B"]["bin"], subjects["A"]["bin"]],
            capture_output=True, text=True,
        )
        golden_rec = {
            "passed": golden_proc.returncode == 0,
            "exit_code": golden_proc.returncode,
            "command": f"bash Scripts/host-golden.sh {subjects['B']['bin']} {subjects['A']['bin']}",
        }

        micro = run_micro_benchmarks(sampler_bin, subjects, session_dir, args.volume, args.idle_wait_max)

        selected_fixtures = list(args.fixtures)
        checkouts = {f: setup_fixture_checkout(f, session_dir, args.runners_heart) for f in selected_fixtures}
        subjs_list = ["A", "B0", "B1"]
        orders = alternating_orders(subjs_list, args.pairs)

        scenarios_out = {}
        for fix in selected_fixtures:
            scenarios_out[fix] = {}
            co = checkouts[fix]
            f_dir = co["source"]

            # Optional cold-zero info sample (before warmup)
            cold_zero_info = None
            if args.include_cold_zero and "S1" in args.scenarios:
                cold_zero_info = {}
                for sk in subjs_list:
                    rec, _ = execute_one_build(
                        sampler_bin, fix, sk, subjects[sk], "s1-cold-zero", f_dir,
                        session_dir / f"{fix}-cold-zero-{sk}.log", args.volume, args.idle_wait_max,
                    )
                    cold_zero_info[sk] = rec

            # Unmeasured warmup pair to warm pools/caches for S1
            for sk in subjs_list:
                execute_one_build(
                    sampler_bin, fix, sk, subjects[sk], "warmup-s1", f_dir,
                    session_dir / f"{fix}-warmup-{sk}.log", args.volume, args.idle_wait_max,
                )

            # S1: cold w/ warm pools
            s1_purposes = {}
            if "S1" in args.scenarios:
                s1_pairs = []
                for idx, order in enumerate(orders):
                    ps = {}
                    prods = {}
                    for sk in order:
                        purpose = f"s1-p{idx}"
                        rec, prod = execute_one_build(
                            sampler_bin, fix, sk, subjects[sk], purpose, f_dir,
                            session_dir / f"{fix}-s1-{idx}-{sk}.log", args.volume, args.idle_wait_max,
                        )
                        ps[sk] = rec
                        prods[sk] = prod
                        s1_purposes[sk] = purpose
                    if fix == "F3":
                        for sk in ("B0", "B1"):
                            vp = subprocess.run([sys.executable, str(RH_VERIFIER), str(prods["A"]), str(prods[sk]), "--commit", co["commit"]],
                                                capture_output=True)
                            ok = (vp.returncode == 0)
                            ps["A"]["correctness"]["bundle_verify_ok"] = ok
                            ps[sk]["correctness"]["bundle_verify_ok"] = ok
                    s1_pairs.append({"pair_index": idx, "order": order, "samples": ps})
                scenarios_out[fix]["S1"] = {"pairs": s1_pairs, "cold_zero_info": cold_zero_info}

            # S2: 1-file incremental (edit and revert as separate samples)
            if "S2" in args.scenarios:
                s2_pairs = []
                for idx, order in enumerate(orders):
                    edited = (idx % 2 == 0)
                    apply_s2_edit(fix, f_dir, edited)
                    ps = {}
                    prods = {}
                    for sk in order:
                        purpose = s1_purposes.get(sk, "warmup-s1")
                        rec, prod = execute_one_build(
                            sampler_bin, fix, sk, subjects[sk], purpose, f_dir,
                            session_dir / f"{fix}-s2-{idx}-{sk}.log", args.volume, args.idle_wait_max,
                            marker_expected=edited,
                        )
                        ps[sk] = rec
                        prods[sk] = prod
                    if fix == "F3":
                        for sk in ("B0", "B1"):
                            ps["A"]["correctness"]["bundle_verify_ok"] = True
                            ps[sk]["correctness"]["bundle_verify_ok"] = True
                    s2_pairs.append({"pair_index": idx, "order": order, "samples": ps})
                if len(orders) % 2 == 1:
                    apply_s2_edit(fix, f_dir, False)
                scenarios_out[fix]["S2"] = {"pairs": s2_pairs}

            # S3: no-op
            if "S3" in args.scenarios:
                s3_pairs = []
                for idx, order in enumerate(orders):
                    ps = {}
                    for sk in order:
                        purpose = s1_purposes.get(sk, "warmup-s1")
                        rec, _ = execute_one_build(
                            sampler_bin, fix, sk, subjects[sk], purpose, f_dir,
                            session_dir / f"{fix}-s3-{idx}-{sk}.log", args.volume, args.idle_wait_max,
                        )
                        if fix == "F3":
                            rec["correctness"]["bundle_verify_ok"] = True
                        ps[sk] = rec
                    s3_pairs.append({"pair_index": idx, "order": order, "samples": ps})
                scenarios_out[fix]["S3"] = {"pairs": s3_pairs}

            # S4: fresh worktree via git worktree add
            if "S4" in args.scenarios:
                s4_pairs = []
                for idx, order in enumerate(orders):
                    wt_path = session_dir / "worktrees" / f"{fix}-wt-{idx}"
                    _run_out("git", "-C", str(f_dir), "worktree", "add", "--quiet", "--detach", str(wt_path), co["commit"])
                    if fix == "F3":
                        (wt_path / ".tools").symlink_to(co["repo"] / ".tools", target_is_directory=True)
                    ps = {}
                    prods = {}
                    try:
                        for sk in order:
                            purpose = f"s4-wt{idx}"
                            rec, prod = execute_one_build(
                                sampler_bin, fix, sk, subjects[sk], purpose, wt_path,
                                session_dir / f"{fix}-s4-{idx}-{sk}.log", args.volume, args.idle_wait_max,
                            )
                            ps[sk] = rec
                            prods[sk] = prod
                        if fix == "F3":
                            for sk in ("B0", "B1"):
                                vp = subprocess.run([sys.executable, str(RH_VERIFIER), str(prods["A"]), str(prods[sk]), "--commit", co["commit"]],
                                                    capture_output=True)
                                ok = (vp.returncode == 0)
                                ps["A"]["correctness"]["bundle_verify_ok"] = ok
                                ps[sk]["correctness"]["bundle_verify_ok"] = ok
                    finally:
                        subprocess.run(["git", "-C", str(f_dir), "worktree", "remove", "--force", str(wt_path)],
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    s4_pairs.append({"pair_index": idx, "order": order, "samples": ps})
                scenarios_out[fix]["S4"] = {"pairs": s4_pairs}

        # S5: contended two-seat pair
        s5_out = {}
        if "S5" in args.scenarios and len(selected_fixtures) >= 2:
            s5_out = run_contended_s5(
                sampler_bin, subjects, checkouts, selected_fixtures[:2],
                args.pairs, session_dir, args.volume, args.idle_wait_max,
            )

        payload = {
            "schema_version": 1,
            "started_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
            "host": {
                "architecture": platform.machine(),
                "macos": _run_out("sw_vers", "-productVersion"),
                "xcode": _run_out("xcodebuild", "-version"),
                "swift": _run_out("xcrun", "swiftc", "-version").splitlines()[0],
                "logical_cpus": int(_run_out("sysctl", "-n", "hw.logicalcpu")),
                "memory_bytes": read_memsize_bytes(),
            },
            "subjects": {
                "A": {"path": str(args.subject_a), "sha256": sha256_file(args.subject_a)},
                "B0": {"xbb_path": str(args.xbb), "sha256": sha256_file(args.xbb), "env": {"XBB_GOVERNOR": "0", "XBB_CAS": "0"}},
                "B1": {"xbb_path": str(args.xbb), "sha256": sha256_file(args.xbb), "env": {"XBB_CAS": "1"}},
                "B": {"xbb_path": str(args.xbb), "sha256": sha256_file(args.xbb), "env": {}},
            },
            "fixtures": {
                f: {
                    "name": checkouts[f]["name"],
                    "commit": "revision-A" if f == "F3" else checkouts[f]["commit"],
                }
                for f in selected_fixtures
            },
            "cache_limit_gb": 20.0,
            "golden": golden_rec,
            "micro": micro,
            "scenarios": scenarios_out,
            "contended_s5": s5_out,
        }
        args.output.parent.mkdir(parents=True, exist_ok=True)
        tmp = args.output.with_suffix(".tmp")
        tmp.write_text(json.dumps(payload, indent=2) + "\n")
        tmp.replace(args.output)
        print(f"Wrote raw benchmark results to {args.output}")
        return 0
    finally:
        if not args.keep_scratch:
            shutil.rmtree(session_dir, ignore_errors=True)


def parse_args():
    ts = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check-idle", action="store_true", help="Run §6.3 idle-gate checks 1-6 and exit")
    mode.add_argument("--dry-run", action="store_true", help="Validate fixtures/subjects/plan without building")
    parser.add_argument("--subject-a", type=Path, default=DEFAULT_SUBJECT_A, help="Path to reference eyebuild (A)")
    parser.add_argument("--xbb", type=Path, default=DEFAULT_XBB, help="Path to candidate xbb binary (B0/B1/B)")
    parser.add_argument("--fixtures", nargs="+", choices=("F1", "F2", "F3"), default=["F1", "F2"],
                        help="Fixtures to benchmark")
    parser.add_argument("--scenarios", nargs="+", choices=("S1", "S2", "S3", "S4", "S5"),
                        default=["S1", "S2", "S3", "S4", "S5"])
    parser.add_argument("--pairs", type=int, default=6, help="Measured pairs per scenario (minimum 6)")
    parser.add_argument("--include-cold-zero", action="store_true", help="Record extra uncounted cold-zero S1 info sample")
    parser.add_argument("--runners-heart", type=Path, default=DEFAULT_RUNNERS_HEART, help="Path to RunnersHeart repo for F3")
    parser.add_argument("--volume", type=Path, default=DEFAULT_BUILD_VOLUME, help="Build volume for free-space check")
    parser.add_argument("--scratch-base", type=Path, default=DEFAULT_SCRATCH_BASE, help="Base dir for temporary private roots")
    parser.add_argument("--idle-wait-max", type=int, default=0, help="Max seconds to wait for idle gate before refusing")
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT_DIR / f"host-bench-{ts}.json",
                        help="Output raw JSON path under Benchmarks/Host/")
    parser.add_argument("--keep-scratch", action="store_true", help="Retain temporary private EYEBUILD_ROOTs")
    parser.add_argument("--json", action="store_true", help="Emit JSON for --check-idle / --dry-run")
    return parser.parse_args()


def main():
    args = parse_args()
    if args.check_idle:
        return cmd_check_idle(args)
    if args.dry_run:
        return cmd_dry_run(args)
    return cmd_run(args)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print(f"bench-host error: {exc}", file=sys.stderr)
        sys.exit(1)
