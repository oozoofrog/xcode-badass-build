#!/usr/bin/env python3
"""Host benchmark harness comparing installed eyebuild (A) vs xbb-as-eyebuild (B0/B1/B).

Implements architecture-and-roadmap.md §6.1-§6.4:
  - Subjects: A (installed eyebuild), B0 (XBB_GOVERNOR=0 XBB_CAS=0), B1 (defaults + XBB_CAS=1),
              B (default, for S5 contention). Immutable staged binaries + isolated private
              EYEBUILD_ROOT per subject on /Volumes/InternalFast.
  - Fixtures: F1 (this repo SwiftPM debug --product xbb),
              F2 (Fixtures/WeatherDesk/WeatherDesk.xcodeproj, pinned via git archive),
              F3 (RunnersHeart disposable clone, matching Scripts/benchmark-runners-heart.py).
  - Scenarios: S1 (cold w/ warm pools + optional isolated cold-zero), S2 (1-file incremental
               edit/revert with balanced baseline before S3), S3 (no-op), S4 (fresh-worktree),
               S5 (contended two-seat barrier-launched pair), plus P1/P2/P3/C4.
  - Idle gate: enforces all 7 checks of §6.3 strictly (including S5 start/end pressure == 1
               and peak swap growth <= 256 MB); refuses to record any sample when a gate fails.
"""

import argparse
import ctypes
import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import sqlite3
import statistics
import subprocess
import sys
import tarfile
import tempfile
import threading
import time

REPO_ROOT = Path(__file__).resolve().parents[1]
SCRIPTS_DIR = REPO_ROOT / "Scripts"
DEFAULT_OUTPUT_DIR = REPO_ROOT / "Benchmarks" / "Host"
DEFAULT_BUILD_VOLUME = Path("/Volumes/InternalFast")
DEFAULT_SCRATCH_BASE = DEFAULT_BUILD_VOLUME / "build"
LIVE_PROTECTED_SUBDIRS = (
    DEFAULT_SCRATCH_BASE / ".locks",
    DEFAULT_SCRATCH_BASE / ".state",
    DEFAULT_SCRATCH_BASE / ".pools",
)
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


class SessionIncompleteError(RuntimeError):
    """Raised when idle gate failure, ledger gap, or invalidation forces exit 2."""


# MARK: - Containment & Environment Hygiene (M1)

def assert_not_live_eyebuild_path(path, label):
    """Reject any path (including via symlinks) inside live .locks/.state/.pools."""
    resolved = Path(path).expanduser().resolve()
    for protected in LIVE_PROTECTED_SUBDIRS:
        prot_res = protected.resolve()
        if resolved == prot_res or prot_res in resolved.parents:
            raise RuntimeError(f"{label} ({resolved}) must not reside inside live protected path {prot_res}")
    return resolved


def sanitized_child_env(extra_overrides):
    """Strip inherited XBB_* and EYEBUILD_* variables before applying explicit subject overrides."""
    clean = {
        k: v for k, v in os.environ.items()
        if not k.startswith("XBB_") and not k.startswith("EYEBUILD_")
    }
    clean.update(extra_overrides)
    return clean


def effective_cache_limit_gb():
    raw = os.environ.get("XBB_CACHE_LIMIT_GB", "").strip()
    if not raw:
        return 20.0
    val = float(raw)
    if val <= 0:
        raise ValueError(f"XBB_CACHE_LIMIT_GB must be positive (got {raw!r})")
    return val


# MARK: - Host & Idle Gate Probes (§6.3)

def _run_out(*args, cwd=None, timeout=30):
    res = subprocess.run(args, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                         text=True, timeout=timeout)
    if res.returncode != 0:
        raise RuntimeError(f"{args[0]} failed (exit {res.returncode}): {res.stderr.strip()}")
    return res.stdout.strip()


def check_build_activity(owner_pid=None):
    """Port of Sources/XBB/BuildActivity.swift:23-63."""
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


def read_free_space_gib(path):
    """Measure free space on the actual target filesystem (walking to nearest existing ancestor)."""
    target = Path(path).expanduser()
    while not target.exists() and target != target.parent:
        target = target.parent
    if not target.exists():
        return 0.0
    st = os.statvfs(target)
    return (st.f_bavail * st.f_frsize) / (1024.0 ** 3)


def check_idle_start(fs_path=DEFAULT_SCRATCH_BASE):
    """Evaluate §6.3 idle-gate checks 1-6 before starting a sample (unrounded loadavg_1m)."""
    activity, offenders = check_build_activity()
    pressure = read_vm_pressure_level()
    load_1m = float(os.getloadavg()[0])
    thermal, low_power = read_thermal_and_low_power()
    ac_power = read_ac_power()
    memsize = read_memsize_bytes()
    swap_used = read_swap_used_bytes()
    swap_pct = (swap_used / memsize) * 100.0 if memsize > 0 else 100.0
    free_gib = read_free_space_gib(fs_path)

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
            "value": load_1m,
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
            "filesystem": str(fs_path),
            "requirement": f">= {MIN_FREE_SPACE_GIB} GiB",
        },
    }
    all_passed = all(c["passed"] for c in checks.values())
    return {
        "passed": all_passed,
        "external_build_activity": activity,
        "vm_pressure_start": pressure,
        "loadavg_1m": load_1m,
        "thermal_state": thermal,
        "ac_power": ac_power,
        "low_power_mode": low_power,
        "swap_used_bytes_start": swap_used,
        "swap_used_pct_start": swap_pct,
        "free_space_gib": free_gib,
        "checks": checks,
    }


class SampleActivityMonitor:
    """Fail-closed 1 s monitor tracking build activity, peak VM pressure, and peak swap growth."""

    def __init__(self, owner_pid, initial_swap_bytes):
        self.owner_pid = owner_pid
        self.stop_event = threading.Event()
        self.worst_status = "noMatch"
        self.max_pressure = 1
        self.max_swap_bytes = initial_swap_bytes
        self.probes_completed = 0
        self.last_probe_monotonic = None
        self.thread = threading.Thread(target=self._loop, daemon=True)

    def start(self):
        self.thread.start()

    def stop(self):
        self.stop_event.set()
        # Wait longer than the 10s ps subprocess timeout; fail closed if still stuck.
        self.thread.join(timeout=12.0)
        clean = not self.thread.is_alive()
        status = self.worst_status if clean else "unavailable"
        return {
            "worst_activity": status,
            "max_pressure": self.max_pressure,
            "max_swap_bytes": self.max_swap_bytes,
            "probes_completed": self.probes_completed,
            "clean_shutdown": clean,
        }

    def _loop(self):
        next_tick = time.monotonic() + 1.0
        while True:
            wait_s = max(0.0, next_tick - time.monotonic())
            if self.stop_event.wait(wait_s):
                break
            status, _ = check_build_activity(self.owner_pid)
            if status == "detected":
                self.worst_status = "detected"
            elif status == "unavailable" and self.worst_status != "detected":
                self.worst_status = "unavailable"
            try:
                p = read_vm_pressure_level()
                if p > self.max_pressure:
                    self.max_pressure = p
            except Exception:
                self.worst_status = "unavailable"
            try:
                sw = read_swap_used_bytes()
                if sw > self.max_swap_bytes:
                    self.max_swap_bytes = sw
            except Exception:
                self.worst_status = "unavailable"
            self.probes_completed += 1
            self.last_probe_monotonic = time.monotonic()
            next_tick = max(next_tick + 1.0, time.monotonic() + 0.1)


def finalize_idle_gate(start_gate, monitor_res):
    """Finalize §6.3 idle gate strictly for ALL scenarios including S5 (no end-pressure waiver)."""
    end_activity, _ = check_build_activity()
    worst_activity = "noMatch"
    for st in (start_gate["external_build_activity"], monitor_res["worst_activity"], end_activity):
        if st == "detected":
            worst_activity = "detected"
            break
        if st == "unavailable":
            worst_activity = "unavailable"
    end_pressure = read_vm_pressure_level()
    end_swap = read_swap_used_bytes()
    peak_swap = max(end_swap, monitor_res["max_swap_bytes"])
    peak_swap_growth_mb = max(0.0, (peak_swap - start_gate["swap_used_bytes_start"]) / (1024.0 ** 2))
    passed = (
        start_gate["passed"]
        and monitor_res["clean_shutdown"]
        and worst_activity == "noMatch"
        and end_pressure == 1
        and peak_swap_growth_mb <= MAX_SWAP_GROWTH_MB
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
        "swap_growth_mb": peak_swap_growth_mb,
        "free_space_gib": start_gate["free_space_gib"],
        "monitor_probes_completed": monitor_res["probes_completed"],
        "monitor_clean_shutdown": monitor_res["clean_shutdown"],
    }


# MARK: - Helpers (Disk, Ledger, Log Warnings, Product Verification, Sampler)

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


def latest_ledger_run_id(eyebuild_root):
    db_path = Path(eyebuild_root) / ".state" / "eyebuild.sqlite"
    if not db_path.is_file():
        return 0
    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    try:
        row = con.execute("SELECT COALESCE(MAX(id), 0) FROM runs").fetchone()
        return int(row[0]) if row and row[0] is not None else 0
    finally:
        con.close()


def read_bound_ledger_run(eyebuild_root, prev_max_id, project, purpose, expected_exit_code):
    """H3: Bind strictly to one newly created, finished SQLite runs row; never fabricate zeros."""
    db_path = Path(eyebuild_root) / ".state" / "eyebuild.sqlite"
    if not db_path.is_file():
        raise SessionIncompleteError(f"Missing ledger database at {db_path}")
    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    try:
        row = con.execute(
            "SELECT id, exit_code, duration_ms, lock_wait_ms, warnings, errors, top_codes_json "
            "FROM runs WHERE id > ? AND project = ? AND purpose = ? ORDER BY id DESC LIMIT 1",
            (prev_max_id, project, purpose),
        ).fetchone()
        if not row:
            raise SessionIncompleteError(
                f"No new ledger row found after id={prev_max_id} for {project}/{purpose}"
            )
        run_id, exit_code, duration_ms, lock_wait_ms, warnings, errors, top_codes_json = row
        if any(v is None for v in (exit_code, duration_ms, lock_wait_ms, warnings, errors)):
            raise SessionIncompleteError(
                f"Unfinished or NULL ledger columns on run id={run_id}: {row}"
            )
        if int(exit_code) != int(expected_exit_code):
            raise SessionIncompleteError(
                f"Ledger exit_code={exit_code} disagrees with observed rc={expected_exit_code} on run id={run_id}"
            )
        try:
            parsed = json.loads(top_codes_json) if top_codes_json else []
            if not isinstance(parsed, list):
                raise ValueError("top_codes_json is not a list")
            top_codes = [item["code"] for item in parsed if isinstance(item, dict) and isinstance(item.get("code"), str)]
        except Exception as exc:
            raise SessionIncompleteError(f"Malformed top_codes_json on run id={run_id}: {exc}") from exc
        return {
            "id": int(run_id),
            "exit_code": int(exit_code),
            "duration_ms": int(duration_ms),
            "lock_wait_ms": int(lock_wait_ms),
            "warnings": int(warnings),
            "errors": int(errors),
            "warning_codes": sorted(set(top_codes)),
        }
    finally:
        con.close()


def extract_log_warning_codes(log_path):
    """Extract full warning-code set from captured build log (covers >5 codes beyond ledger top 5)."""
    p = Path(log_path)
    if not p.is_file():
        return []
    text = p.read_text(errors="replace")
    codes = set()
    for line in text.splitlines():
        if "warning:" not in line.lower():
            continue
        for m in re.finditer(r"\[(-W[A-Za-z0-9_+-]+|[A-Za-z0-9_.-]+)\]", line):
            codes.add(m.group(1))
    return sorted(codes)


def inspect_product(product_path, fixture, marker_expected=None):
    """H3: Strict product provenance — every probe must succeed; explicit 'adhoc'/'none'; all slices."""
    p = Path(product_path)
    result = {
        "product_ok": False,
        "codesign_ok": False,
        "signing_id": "",
        "team_id": "",
        "entitlements_sha256": "",
        "macho_platform": "",
        "macho_minos": "",
        "macho_slices": [],
    }
    if marker_expected is not None:
        result["marker_expected"] = marker_expected
        result["marker_present"] = False

    if not p.exists():
        return result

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

    cs = subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(p)],
                        capture_output=True, text=True)
    result["codesign_ok"] = (cs.returncode == 0)

    dv = subprocess.run(["/usr/bin/codesign", "-dv", "--verbose=2", str(p)],
                        capture_output=True, text=True)
    dv_ok = (dv.returncode == 0)
    if dv_ok:
        dv_text = dv.stdout + "\n" + dv.stderr
        m_id = re.search(r"^Identifier=(.+)$", dv_text, re.M)
        m_team = re.search(r"^TeamIdentifier=(.+)$", dv_text, re.M)
        m_sig = re.search(r"^Signature=(.+)$", dv_text, re.M)
        if m_id:
            result["signing_id"] = m_id.group(1).strip()
        if m_team:
            team_val = m_team.group(1).strip()
            if team_val == "not set" and m_sig and m_sig.group(1).strip() == "adhoc":
                result["team_id"] = "adhoc"
            else:
                result["team_id"] = team_val
        elif m_sig and m_sig.group(1).strip() == "adhoc":
            result["team_id"] = "adhoc"

    ent = subprocess.run(["/usr/bin/codesign", "-d", "--xml", "--entitlements", "-", str(p)],
                         capture_output=True)
    ent_ok = (ent.returncode == 0)
    if ent_ok:
        result["entitlements_sha256"] = (
            hashlib.sha256(ent.stdout).hexdigest() if ent.stdout else "none"
        )

    vt = subprocess.run(["/usr/bin/xcrun", "vtool", "-show-build", str(binary)],
                        capture_output=True, text=True)
    vt_ok = (vt.returncode == 0)
    if vt_ok:
        platforms = re.findall(r"^\s*platform\s+(\S+)", vt.stdout, re.M)
        minoses = re.findall(r"^\s*minos\s+(\S+)", vt.stdout, re.M)
        slices = sorted(f"{pl}:{mn}" for pl, mn in zip(platforms, minoses))
        if slices:
            result["macho_slices"] = slices
            result["macho_platform"] = ",".join(sorted(set(platforms)))
            result["macho_minos"] = ",".join(sorted(set(minoses)))

    probes_ok = (
        result["codesign_ok"]
        and dv_ok
        and ent_ok
        and vt_ok
        and bool(result["signing_id"])
        and bool(result["team_id"])
        and bool(result["entitlements_sha256"])
        and bool(result["macho_slices"])
    )

    if fixture == "F1":
        if marker_expected is not None:
            result["marker_present"] = (F1_PROBE_MARKER.encode() in binary.read_bytes())
    elif fixture == "F2":
        probe = subprocess.run([str(binary), "--probe"], capture_output=True, text=True, timeout=15)
        expected_rev = 2 if marker_expected else 1
        expected_str = f"com.example.WeatherDesk | Seoul weather station | 480 samples | sum=6080 | revision={expected_rev}"
        probe_ok = (probe.returncode == 0 and probe.stdout.strip() == expected_str)
        probes_ok = probes_ok and probe_ok
        if marker_expected is not None:
            result["marker_present"] = ("revision=2" in probe.stdout)
    elif fixture == "F3":
        if marker_expected is not None:
            result["marker_present"] = (F3_PROBE_MARKER.encode() in binary.read_bytes())

    result["product_ok"] = probes_ok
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
    """Read-only check of F3 RunnersHeart checkout matching benchmark-runners-heart.py."""
    repo = Path(rh_path).expanduser().resolve()
    available = (repo / "RunnersHeart.xcodeproj" / "project.xcproj").is_file() and (repo / ".tools").is_dir()
    info = {
        "configured_path": str(repo),
        "available": available,
        "invocation": [
            "-project", "<clone>/RunnersHeart.xcodeproj",
            "-scheme", "RunnersHeart", "-configuration", "Debug",
            "-destination", "generic/platform=iOS Simulator",
            "ENABLE_DEBUG_DYLIB=NO", "build",
        ],
        "verifier": str(RH_VERIFIER),
        "anonymized_publication_name": "App3",
    }
    if available:
        info["commit"] = _run_out("git", "-C", str(repo), "rev-parse", "HEAD")
        info["git_clean"] = (_run_out("git", "-C", str(repo), "status", "--porcelain") == "")
    return info


# MARK: - Immutable Subject Staging (H7)

def stage_subjects(session_dir, subject_a_path, xbb_path):
    """H7: Stage immutable chmod 0555 copies of A and B with pre-run SHA-256 digests."""
    staged_dir = session_dir / "staged"
    staged_a_dir = staged_dir / "bin-a"
    staged_b_dir = staged_dir / "bin-b"
    staged_a_dir.mkdir(parents=True, exist_ok=True)
    staged_b_dir.mkdir(parents=True, exist_ok=True)

    staged_a = staged_a_dir / "eyebuild"
    staged_xbb = staged_dir / "xbb"
    shutil.copy2(Path(subject_a_path).resolve(), staged_a)
    shutil.copy2(Path(xbb_path).resolve(), staged_xbb)
    os.chmod(staged_a, 0o555)
    os.chmod(staged_xbb, 0o555)

    b_symlink = staged_b_dir / "eyebuild"
    if b_symlink.exists() or b_symlink.is_symlink():
        b_symlink.unlink()
    b_symlink.symlink_to(staged_xbb)

    sha_a = sha256_file(staged_a)
    sha_b = sha256_file(staged_xbb)

    roots = {}
    for subj in ("A", "B0", "B1", "B"):
        r = session_dir / "roots" / subj
        r.mkdir(parents=True, exist_ok=True)
        roots[subj] = r

    return {
        "staged_a_path": staged_a,
        "staged_xbb_path": staged_xbb,
        "sha_a_before": sha_a,
        "sha_b_before": sha_b,
        "A": {
            "bin": str(staged_a),
            "root": roots["A"],
            "sha256": sha_a,
            "env": {"EYEBUILD_ROOT": str(roots["A"]), "EYEBUILD_QUIET": "1"},
        },
        "B0": {
            "bin": str(b_symlink),
            "root": roots["B0"],
            "sha256": sha_b,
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
            "sha256": sha_b,
            "env": {
                "EYEBUILD_ROOT": str(roots["B1"]),
                "EYEBUILD_QUIET": "1",
                "XBB_CAS": "1",
            },
        },
        "B": {
            "bin": str(b_symlink),
            "root": roots["B"],
            "sha256": sha_b,
            "env": {
                "EYEBUILD_ROOT": str(roots["B"]),
                "EYEBUILD_QUIET": "1",
            },
        },
    }


def verify_staged_digests_after(subjects):
    sha_a_after = sha256_file(subjects["staged_a_path"])
    sha_b_after = sha256_file(subjects["staged_xbb_path"])
    if sha_a_after != subjects["sha_a_before"]:
        raise SessionIncompleteError(
            f"Staged A binary digest mutated during run: {subjects['sha_a_before']} -> {sha_a_after}"
        )
    if sha_b_after != subjects["sha_b_before"]:
        raise SessionIncompleteError(
            f"Staged B binary digest mutated during run: {subjects['sha_b_before']} -> {sha_b_after}"
        )
    return sha_a_after, sha_b_after


# MARK: - Idle Gate & Sampled Execution

def wait_for_idle_or_fail(fs_path, wait_max_s):
    deadline = time.monotonic() + wait_max_s
    while True:
        gate = check_idle_start(fs_path)
        if gate["passed"]:
            return gate
        if time.monotonic() >= deadline:
            failing = [k for k, v in gate["checks"].items() if not v["passed"]]
            raise SessionIncompleteError(f"Idle gate failed after waiting {wait_max_s}s; failing checks: {failing}")
        time.sleep(5.0)


def run_sampled_once(sampler_bin, cmd, cwd, env_overrides, log_path, fs_path, idle_wait_max_s, timeout_s=1800):
    """Run one command once under strict idle gate + proctree-sampler. Never retries in place (H2)."""
    start_gate = wait_for_idle_or_fail(fs_path, idle_wait_max_s)
    monitor = SampleActivityMonitor(os.getpid(), start_gate["swap_used_bytes_start"])
    sample_json = Path(str(log_path) + ".sample.json")
    full_env = sanitized_child_env(env_overrides)

    monitor.start()
    proc = subprocess.run(
        [
            str(sampler_bin),
            "--interval-ms", "100",
            "--timeout-s", str(timeout_s),
            "--output", str(sample_json),
            "--stdout", str(log_path),
            "--stderr", str(log_path),
            "--cwd", str(cwd),
            "--",
            *cmd,
        ],
        env=full_env,
    )
    mon_res = monitor.stop()
    gate_record = finalize_idle_gate(start_gate, mon_res)
    if not gate_record["passed"]:
        sample_json.unlink(missing_ok=True)
        return None, gate_record, proc.returncode
    sampler_data = json.loads(sample_json.read_text())
    sampler_data["max_vm_pressure_level"] = max(
        sampler_data.get("maxVmPressureLevel", 1),
        mon_res["max_pressure"],
        gate_record["vm_pressure_end"],
    )
    return sampler_data, gate_record, proc.returncode


def alternating_orders(subjects, count):
    n = len(subjects)
    orders = []
    for i in range(count):
        shift = i % n
        orders.append(list(subjects[shift:] + subjects[:shift]))
    return orders


# MARK: - Micro-benchmarks (P1, P2, P3)

def run_micro_benchmarks(sampler_bin, subjects, session_dir, fs_path, idle_wait_max_s):
    micro = {}

    # P1 (M1 & M4): Interleaved 100x A vs B `run p1 -- /usr/bin/true` + B wrapper peak
    p1_gate_start = wait_for_idle_or_fail(fs_path, idle_wait_max_s)
    mon = SampleActivityMonitor(os.getpid(), p1_gate_start["swap_used_bytes_start"])
    mon.start()
    for key in ("A", "B"):
        subprocess.run(
            [subjects[key]["bin"], "-p", "MicroP1", "run", "p1", "--", "/usr/bin/true"],
            env=sanitized_child_env(subjects[key]["env"]),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True,
        )
    samples = {"A": [], "B": []}
    for i in range(100):
        pair_order = ("A", "B") if i % 2 == 0 else ("B", "A")
        for key in pair_order:
            env = sanitized_child_env(subjects[key]["env"])
            t0 = time.perf_counter_ns()
            subprocess.run(
                [subjects[key]["bin"], "-p", "MicroP1", "run", "p1", "--", "/usr/bin/true"],
                env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True,
            )
            samples[key].append((time.perf_counter_ns() - t0) / 1e6)
    p1_mon_res = mon.stop()
    p1_gate = finalize_idle_gate(p1_gate_start, p1_mon_res)
    if not p1_gate["passed"]:
        raise SessionIncompleteError(f"P1 micro-benchmark idle gate failed: {p1_gate}")

    # Sample B's wrapper peak footprint on the P1 launch command.
    p1_b_data, p1_b_gate, p1_b_rc = run_sampled_once(
        sampler_bin,
        [subjects["B"]["bin"], "-p", "MicroP1", "run", "p1", "--", "/usr/bin/true"],
        session_dir, subjects["B"]["env"], session_dir / "p1-b-peak.log", fs_path, idle_wait_max_s,
    )
    if p1_b_data is None or p1_b_rc != 0:
        raise SessionIncompleteError(f"P1 B peak sample failed (rc={p1_b_rc}, gate={p1_b_gate})")

    micro["p1_startup"] = {
        "runs": 100,
        "interleaved": True,
        "A_p50_ms": statistics.median(samples["A"]),
        "A_min_ms": min(samples["A"]),
        "A_max_ms": max(samples["A"]),
        "B_p50_ms": statistics.median(samples["B"]),
        "B_min_ms": min(samples["B"]),
        "B_max_ms": max(samples["B"]),
        "B_wrapper_peak_mb": p1_b_data["wrapperLifetimeMaxFootprintMB"],
        "idle_gate": p1_gate,
    }

    # P2 (M4): EXACT >= 1,073,741,824 B (1 GiB) synthetic output through B wrapper; verify bytes & capture log
    gen_script = session_dir / "gen_1gib.py"
    gen_script.write_text(
        "import sys\n"
        "line = b'line: synthetic build output 0123456789abcdef0123456789abcdef\\n'\n"
        "chunk = (line * ((65536 // len(line)) + 2))[:65536]\n"
        "assert len(chunk) == 65536\n"
        "total = 0\n"
        "for _ in range(16384):\n"
        "    sys.stdout.buffer.write(chunk)\n"
        "    total += len(chunk)\n"
        "sys.stdout.buffer.flush()\n"
        "assert total == 1073741824\n"
    )
    p2_log = session_dir / "p2-1gib.log"
    p2_data, p2_gate, p2_rc = run_sampled_once(
        sampler_bin,
        [subjects["B"]["bin"], "-p", "MicroP2", "run", "p2", "--", sys.executable, str(gen_script)],
        session_dir, subjects["B"]["env"], p2_log, fs_path, idle_wait_max_s,
    )
    if p2_data is None:
        p2_log.unlink(missing_ok=True)
        raise SessionIncompleteError(f"P2 micro-benchmark idle gate failed: {p2_gate}")
    actual_bytes = p2_log.stat().st_size if p2_log.is_file() else 0
    runs_dir = subjects["B"]["root"] / "MicroP2" / "p2" / ".eyebuild-runs"
    capture_logs = list(runs_dir.glob("*.log*")) if runs_dir.is_dir() else []
    capture_active = any(f.stat().st_size > 0 for f in capture_logs)
    p2_log.unlink(missing_ok=True)
    micro["p2_1gib_output"] = {
        "output_bytes": 1024 ** 3,
        "output_bytes_actual": actual_bytes,
        "capture_active": capture_active,
        "wrapper_peak_mb": p2_data["wrapperLifetimeMaxFootprintMB"],
        "exit_code": p2_rc,
        "idle_gate": p2_gate,
    }

    # P3 (M4): 60 s silent child through B wrapper — root-only wrapper CPU & wrapper peak!
    p3_log = session_dir / "p3-silent.log"
    p3_data, p3_gate, p3_rc = run_sampled_once(
        sampler_bin,
        [subjects["B"]["bin"], "-p", "MicroP3", "run", "p3", "--", "/bin/sleep", "60"],
        session_dir, subjects["B"]["env"], p3_log, fs_path, idle_wait_max_s,
    )
    if p3_data is None:
        raise SessionIncompleteError(f"P3 micro-benchmark idle gate failed: {p3_gate}")
    micro["p3_silent_child"] = {
        "duration_s": p3_data["wrapperWallSeconds"],
        "wrapper_cpu_s": p3_data["wrapperTotalCpuSeconds"],
        "tree_cpu_s": p3_data["samplerTotalCpuSeconds"],
        "wrapper_peak_mb": p3_data["wrapperLifetimeMaxFootprintMB"],
        "exit_code": p3_rc,
        "idle_gate": p3_gate,
    }
    return micro


# MARK: - Fixture Checkout, Commands, Edits & Verification

def setup_fixture_checkout(fixture, session_dir, runners_heart_path):
    """Create isolated disposable git checkout for fixture F1, F2 (git-pinned), or F3."""
    base = session_dir / "checkouts" / fixture
    base.mkdir(parents=True, exist_ok=True)
    if fixture == "F1":
        commit = _run_out("git", "-C", str(REPO_ROOT), "rev-parse", "HEAD")
        src = base / "main"
        _run_out("git", "clone", "--quiet", "--local", "--shared", str(REPO_ROOT), str(src))
        _run_out("git", "-C", str(src), "checkout", "--quiet", "--detach", commit)
        return {"source": src, "commit": commit, "name": "xcode-badass-build"}
    if fixture == "F2":
        # Low: extract WeatherDesk from git-pinned HEAD archive, never dirty working tree.
        commit = _run_out("git", "-C", str(REPO_ROOT), "rev-parse", "HEAD")
        src = base / "main"
        src.mkdir(parents=True, exist_ok=True)
        archive_tar = base / "weatherdesk.tar"
        subprocess.run(
            ["git", "-C", str(REPO_ROOT), "archive", "--format=tar", "-o", str(archive_tar), commit, "Fixtures/WeatherDesk"],
            check=True,
        )
        with tarfile.open(archive_tar, "r") as tf:
            for member in tf.getmembers():
                prefix = "Fixtures/WeatherDesk/"
                if member.name.startswith(prefix):
                    member.name = member.name[len(prefix):]
                    if member.name:
                        tf.extract(member, src)
        archive_tar.unlink(missing_ok=True)
        _run_out("git", "-C", str(src), "init", "--quiet")
        _run_out("git", "-C", str(src), "add", ".")
        _run_out("git", "-C", str(src), "-c", "user.name=Bench", "-c", "user.email=bench@local",
                 "-c", "commit.gpgSign=false", "commit", "--quiet", "--no-gpg-sign", "-m", "WeatherDesk pinned fixture")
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
        # H3: Prepare a clean temporary probe commit for S2 so verify-runners-heart.py
        # can check clean git provenance on both edited and base revisions.
        matches = _run_out("git", "-C", str(src), "grep", "-lF", F3_PROBE_LITERAL, "--", "*.swift").splitlines()
        if len(matches) != 1:
            raise RuntimeError(f"Expected 1 F3 S2 probe literal match, found {len(matches)}")
        probe_file = src / matches[0]
        orig_txt = probe_file.read_text()
        probe_file.write_text(orig_txt.replace(F3_PROBE_LITERAL, f'"{F3_PROBE_MARKER}"', 1))
        _run_out("git", "-C", str(src), "add", "--", matches[0])
        _run_out("git", "-C", str(src), "-c", "user.name=XBB Benchmark", "-c", "user.email=benchmark@localhost",
                 "-c", "commit.gpgSign=false", "commit", "--quiet", "--no-gpg-sign", "-m", "S2 build-only probe")
        probe_commit = _run_out("git", "-C", str(src), "rev-parse", "HEAD")
        _run_out("git", "-C", str(src), "checkout", "--quiet", "--detach", commit)
        return {
            "source": src,
            "commit": commit,
            "probe_commit": probe_commit,
            "repo": repo,
            "name": "App3",
        }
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
            "-destination", "generic/platform=iOS Simulator",
            "ENABLE_DEBUG_DYLIB=NO", "build",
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


def apply_s2_state(fixture, co, edited):
    checkout_dir = co["source"]
    if fixture == "F1":
        p = checkout_dir / F1_PROBE_REL
        txt = p.read_text()
        if edited:
            if F1_PROBE_ORIG not in txt or F1_PROBE_MARKER in txt:
                raise RuntimeError(f"Unexpected F1 S2 probe state in {p}")
            p.write_text(txt.replace(F1_PROBE_ORIG, F1_PROBE_MARKER, 1))
        else:
            if F1_PROBE_MARKER not in txt:
                raise RuntimeError(f"Unexpected F1 S2 revert state in {p}")
            p.write_text(txt.replace(F1_PROBE_MARKER, F1_PROBE_ORIG, 1))
        return co["commit"]
    if fixture == "F2":
        p = checkout_dir / F2_PROBE_REL
        txt = p.read_text()
        if edited:
            if F2_PROBE_ORIG not in txt:
                raise RuntimeError(f"Unexpected F2 S2 probe state in {p}")
            p.write_text(txt.replace(F2_PROBE_ORIG, F2_PROBE_EDIT, 1))
        else:
            if F2_PROBE_EDIT not in txt:
                raise RuntimeError(f"Unexpected F2 S2 revert state in {p}")
            p.write_text(txt.replace(F2_PROBE_EDIT, F2_PROBE_ORIG, 1))
        return co["commit"]
    if fixture == "F3":
        target_rev = co["probe_commit"] if edited else co["commit"]
        _run_out("git", "-C", str(checkout_dir), "checkout", "--quiet", "--detach", target_rev)
        if _run_out("git", "-C", str(checkout_dir), "status", "--porcelain"):
            raise RuntimeError("F3 checkout dirty after S2 revision switch")
        return target_rev
    raise ValueError(fixture)


def verify_f3_pair(a_product, cand_product, commit):
    vp = subprocess.run(
        [sys.executable, str(RH_VERIFIER), str(a_product), str(cand_product), "--commit", commit],
        capture_output=True, text=True,
    )
    return vp.returncode == 0


def execute_one_build(sampler_bin, fixture, subj_key, subj_cfg, purpose, checkout_dir,
                      log_path, fs_path, idle_wait_max_s, marker_expected=None):
    project_name = f"Bench{fixture}"
    cache_dir = subj_cfg["root"] / ".cache"
    pools_dir = subj_cfg["root"] / ".pools"
    before_cache_gb = du_gb(cache_dir)
    prev_run_id = latest_ledger_run_id(subj_cfg["root"])

    cmd = fixture_build_command(fixture, subj_cfg["bin"], purpose, checkout_dir)
    sdata, gate, rc = run_sampled_once(
        sampler_bin, cmd, checkout_dir, subj_cfg["env"], log_path, fs_path, idle_wait_max_s
    )
    if sdata is None:
        return None, None, gate

    after_cache_gb = du_gb(cache_dir)
    pools_total_gb = du_gb(pools_dir)
    purpose_dir = subj_cfg["root"] / project_name / purpose
    purpose_gb = du_gb(purpose_dir)

    ledger = read_bound_ledger_run(subj_cfg["root"], prev_run_id, project_name, purpose, rc)
    log_codes = extract_log_warning_codes(log_path)
    merged_codes = sorted(set(ledger["warning_codes"]) | set(log_codes))

    product_path = fixture_product_path(fixture, subj_cfg["root"], purpose)
    prod = inspect_product(product_path, fixture, marker_expected=marker_expected)
    correctness = {
        "exit_code": rc,
        "errors": ledger["errors"],
        "warnings": ledger["warnings"],
        "warning_codes": merged_codes,
        **prod,
    }
    largest = sdata.get("largestProcess") or {}
    rec = {
        "ledger_run_id": ledger["id"],
        "wall_s": sdata["wrapperWallSeconds"],
        "cpu_s": sdata["samplerTotalCpuSeconds"],
        "wait4_cpu_s": sdata["wait4TotalCpuSeconds"],
        "cpu_crosscheck_within_10pct": sdata["cpuCrossCheckWithin10Pct"],
        "tree_peak_mb": sdata["treePeakFootprintMB"],
        "largest_process_mb": largest.get("peakFootprintMB", 0.0),
        "largest_process_lifetime_max_mb": largest.get("lifetimeMaxFootprintMB", 0.0),
        "wrapper_peak_mb": sdata["wrapperLifetimeMaxFootprintMB"],
        "wrapper_cpu_s": sdata["wrapperTotalCpuSeconds"],
        "purpose_disk_gb": purpose_gb,
        "pools_total_gb": pools_total_gb,
        "cache_total_gb": after_cache_gb,
        "cache_net_growth_gb": after_cache_gb - before_cache_gb,
        "lock_wait_ms": ledger["lock_wait_ms"],
        "max_vm_pressure_level": sdata["max_vm_pressure_level"],
        "spawn_start_s": sdata["spawnStartMonotonicS"],
        "exit_observed_s": sdata["exitObservedMonotonicS"],
        "idle_gate": gate,
        "correctness": correctness,
    }
    return rec, product_path, gate


def execute_cold_with_clean_retry(sampler_bin, fixture, subj_key, subj_cfg, base_purpose,
                                  checkout_dir, log_prefix, fs_path, idle_wait_max_s, max_attempts=2):
    """H2: For cold S1 builds, any retry uses a brand-new purpose name (never mutating in place)."""
    for attempt in range(max_attempts):
        purpose = base_purpose if attempt == 0 else f"{base_purpose}-r{attempt}"
        rec, prod, gate = execute_one_build(
            sampler_bin, fixture, subj_key, subj_cfg, purpose, checkout_dir,
            Path(f"{log_prefix}-a{attempt}.log"), fs_path, idle_wait_max_s,
        )
        if rec is not None:
            return rec, prod, purpose
    raise SessionIncompleteError(f"{fixture} {subj_key} cold build discarded after {max_attempts} attempts (idle gate)")


# MARK: - S5 Contended Runner (H4, M3)

def run_contended_s5(sampler_bin, subjects, checkouts, fixtures_pair, pairs_count,
                     session_dir, fs_path, idle_wait_max_s):
    """H4 & M3: Barrier-launched two-seat S5 with strict end pressure == 1 and per-fixture records."""
    # Warm up default B identically to A before S5 (M3).
    for fix_name in fixtures_pair:
        warm_rec, _, warm_gate = execute_one_build(
            sampler_bin, fix_name, "B", subjects["B"], "warmup-s5", checkouts[fix_name]["source"],
            session_dir / f"s5-warmup-{fix_name}-B.log", fs_path, idle_wait_max_s,
        )
        if warm_rec is None or warm_rec["correctness"]["exit_code"] != 0 or not warm_rec["correctness"]["product_ok"]:
            raise SessionIncompleteError(f"S5 warmup failed for B/{fix_name}: gate={warm_gate}")

    orders = alternating_orders(["A", "B"], pairs_count)
    pairs = []
    for idx, order in enumerate(orders):
        pair_samples = {}
        pair_products = {"A": {}, "B": {}}
        for subj_key in order:
            subj_cfg = subjects[subj_key]
            start_gate = wait_for_idle_or_fail(fs_path, idle_wait_max_s)
            mon = SampleActivityMonitor(os.getpid(), start_gate["swap_used_bytes_start"])
            barrier = threading.Barrier(len(fixtures_pair))
            results_box = {}
            errors_box = {}

            def worker(seat_idx, fix_name):
                seat_name = f"s5seat{seat_idx}"
                purpose = f"s5-p{idx}-{seat_idx}"
                project_name = f"Bench{fix_name}"
                prev_id = latest_ledger_run_id(subj_cfg["root"])
                env = sanitized_child_env({**subj_cfg["env"], "EYEBUILD_SEAT": seat_name})
                log_p = session_dir / f"s5-{idx}-{subj_key}-{fix_name}.log"
                sample_json = Path(str(log_p) + ".sample.json")
                cmd = fixture_build_command(fix_name, subj_cfg["bin"], purpose, checkouts[fix_name]["source"])
                try:
                    barrier.wait(timeout=30.0)
                    p = subprocess.run(
                        [
                            str(sampler_bin), "--interval-ms", "100", "--timeout-s", "1800",
                            "--output", str(sample_json),
                            "--stdout", str(log_p), "--stderr", str(log_p),
                            "--cwd", str(checkouts[fix_name]["source"]), "--", *cmd,
                        ],
                        env=env,
                    )
                    sdata = json.loads(sample_json.read_text())
                    ledger = read_bound_ledger_run(subj_cfg["root"], prev_id, project_name, purpose, p.returncode)
                    log_codes = extract_log_warning_codes(log_p)
                    prod_path = fixture_product_path(fix_name, subj_cfg["root"], purpose)
                    prod = inspect_product(prod_path, fix_name)
                    results_box[fix_name] = {
                        "seat": seat_name,
                        "sdata": sdata,
                        "ledger": ledger,
                        "prod_path": prod_path,
                        "record": {
                            "seat": seat_name,
                            "ledger_run_id": ledger["id"],
                            "lock_wait_ms": ledger["lock_wait_ms"],
                            "wall_s": sdata["wrapperWallSeconds"],
                            "cpu_s": sdata["samplerTotalCpuSeconds"],
                            "tree_peak_mb": sdata["treePeakFootprintMB"],
                            "wrapper_peak_mb": sdata["wrapperLifetimeMaxFootprintMB"],
                            "spawn_start_s": sdata["spawnStartMonotonicS"],
                            "exit_observed_s": sdata["exitObservedMonotonicS"],
                            "correctness": {
                                "exit_code": p.returncode,
                                "errors": ledger["errors"],
                                "warnings": ledger["warnings"],
                                "warning_codes": sorted(set(ledger["warning_codes"]) | set(log_codes)),
                                **prod,
                            },
                        },
                    }
                except Exception as exc:
                    errors_box[fix_name] = str(exc)

            mon.start()
            threads = [threading.Thread(target=worker, args=(si, fn)) for si, fn in enumerate(fixtures_pair)]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
            mon_res = mon.stop()
            gate_rec = finalize_idle_gate(start_gate, mon_res)
            if errors_box or not gate_rec["passed"]:
                raise SessionIncompleteError(f"S5 {subj_key} pair {idx} invalid: errors={errors_box}, gate={gate_rec}")

            starts = [results_box[fn]["sdata"]["spawnStartMonotonicS"] for fn in fixtures_pair]
            exits = [results_box[fn]["sdata"]["exitObservedMonotonicS"] for fn in fixtures_pair]
            pair_wall_s = max(exits) - min(starts)
            overlap_s = min(exits) - max(starts)
            if overlap_s <= 0:
                raise SessionIncompleteError(f"S5 {subj_key} pair {idx} did not overlap (overlap_s={overlap_s:.4f})")

            summed_mem = sum(results_box[fn]["sdata"]["treePeakFootprintMB"] for fn in fixtures_pair)
            max_wrapper = max(results_box[fn]["sdata"]["wrapperLifetimeMaxFootprintMB"] for fn in fixtures_pair)
            max_press = max(
                mon_res["max_pressure"],
                gate_rec["vm_pressure_end"],
                *(results_box[fn]["sdata"].get("maxVmPressureLevel", 1) for fn in fixtures_pair),
            )
            for fn in fixtures_pair:
                pair_products[subj_key][fn] = results_box[fn]["prod_path"]
            pair_samples[subj_key] = {
                "pair_wall_s": pair_wall_s,
                "overlap_s": overlap_s,
                "summed_tree_peak_mb": summed_mem,
                "max_vm_pressure_level": max_press,
                "wrapper_peak_mb": max_wrapper,
                "idle_gate": gate_rec,
                "fixtures": {fn: results_box[fn]["record"] for fn in fixtures_pair},
            }

        # Run independent F3 bundle verifier if F3 participated in S5.
        if "F3" in fixtures_pair:
            f3_ok = verify_f3_pair(pair_products["A"]["F3"], pair_products["B"]["F3"], checkouts["F3"]["commit"])
            pair_samples["A"]["fixtures"]["F3"]["correctness"]["bundle_verify_ok"] = f3_ok
            pair_samples["B"]["fixtures"]["F3"]["correctness"]["bundle_verify_ok"] = f3_ok

        pairs.append({"pair_index": idx, "order": order, "samples": pair_samples})
    return {"fixtures": list(fixtures_pair), "pairs": pairs}


# MARK: - Redaction for Publication (M7)

def redact_for_publication(payload):
    """Strip local paths and anonymize F3 commit/name for committed Benchmarks/Host JSON."""
    pub = json.loads(json.dumps(payload))
    for sk, sdata in pub.get("subjects", {}).items():
        sdata.pop("path", None)
        sdata.pop("xbb_path", None)
    if "F3" in pub.get("fixtures", {}):
        pub["fixtures"]["F3"]["name"] = "App3"
        pub["fixtures"]["F3"]["commit"] = "revision-A"
    if "golden" in pub and "command" in pub["golden"]:
        pub["golden"]["command"] = "bash Scripts/host-golden.sh <staged-B-eyebuild> <staged-A-eyebuild>"
    return pub


# MARK: - CLI Modes (--check-idle, --dry-run, Full Run)

def cmd_check_idle(args):
    fs_target = args.scratch_base if args.scratch_base else args.volume
    gate = check_idle_start(fs_target)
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
    assert_not_live_eyebuild_path(args.scratch_base, "--scratch-base")
    assert_not_live_eyebuild_path(args.output, "--output")
    f2_info = validate_f2_weatherdesk()
    f3_info = validate_f3_runners_heart(args.runners_heart)
    gate = check_idle_start(args.scratch_base)
    f1_commit = _run_out("git", "-C", str(REPO_ROOT), "rev-parse", "HEAD")

    subjs_plan = ["A", "B0", "B1"]
    orders = alternating_orders(subjs_plan, args.pairs)
    s5_orders = alternating_orders(["A", "B"], args.pairs)
    full_matrix = set(args.fixtures) == {"F1", "F2", "F3"} and set(args.scenarios) == {"S1", "S2", "S3", "S4", "S5"}

    plan = {
        "mode": "dry-run",
        "repo_commit": f1_commit,
        "full_qualifying_matrix": full_matrix,
        "effective_cache_limit_gb": effective_cache_limit_gb(),
        "sampler_source": str(SAMPLER_SOURCE),
        "sampler_exists": SAMPLER_SOURCE.is_file(),
        "golden_script": str(GOLDEN_SCRIPT),
        "golden_exists": GOLDEN_SCRIPT.is_file(),
        "subjects": {
            "A": {
                "path": str(args.subject_a),
                "executable": os.access(args.subject_a, os.X_OK),
                "sha256": sha256_file(args.subject_a) if args.subject_a.is_file() else None,
                "staging": "immutable chmod 0555 copy + pre/post sha256 verify",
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
        print(f"  repo_commit: {f1_commit[:12]}  full_matrix={full_matrix}  cache_limit_gb={plan['effective_cache_limit_gb']}")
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
    started_at = datetime.datetime.now(datetime.timezone.utc).isoformat()
    scratch_base = assert_not_live_eyebuild_path(args.scratch_base, "--scratch-base")
    output_path = assert_not_live_eyebuild_path(args.output, "--output")
    if args.private_output:
        assert_not_live_eyebuild_path(args.private_output, "--private-output")

    if args.pairs < 6:
        raise RuntimeError(f"--pairs must be >= 6 per §6.4 (got {args.pairs})")
    if not os.access(args.subject_a, os.X_OK):
        raise RuntimeError(f"Subject A not executable: {args.subject_a}")
    if not os.access(args.xbb, os.X_OK):
        raise RuntimeError(f"Subject B (xbb) not executable: {args.xbb}")

    wait_for_idle_or_fail(scratch_base, args.idle_wait_max)

    scratch_base.mkdir(parents=True, exist_ok=True)
    session_dir = Path(tempfile.mkdtemp(prefix="xbb-bench-host-", dir=scratch_base))
    active_worktrees = []

    def cleanup_worktrees():
        for repo_dir, wt_path in list(active_worktrees):
            res = subprocess.run(
                ["git", "-C", str(repo_dir), "worktree", "remove", "--force", str(wt_path)],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            if res.returncode != 0 and wt_path.exists():
                print(f"WARN: failed to remove worktree {wt_path}: {res.stderr.strip()}", file=sys.stderr)
            active_worktrees.remove((repo_dir, wt_path))

    def on_term(signum, _frame):
        cleanup_worktrees()
        raise KeyboardInterrupt(f"Received signal {signum}")

    prev_sigterm = signal.signal(signal.SIGTERM, on_term)
    prev_sigint = signal.signal(signal.SIGINT, on_term)

    try:
        sampler_bin = compile_sampler(session_dir)
        subjects = stage_subjects(session_dir, args.subject_a, args.xbb)

        # H5: Strict cutover golden parity run (never --allow-busy-host)
        golden_proc = subprocess.run(
            ["/bin/bash", str(GOLDEN_SCRIPT), subjects["B"]["bin"], subjects["A"]["bin"]],
            capture_output=True, text=True,
        )
        qualifies_cutover = (
            golden_proc.returncode == 0
            and "qualifies_cutover=true" in (golden_proc.stdout + "\n" + golden_proc.stderr)
        )
        golden_rec = {
            "passed": golden_proc.returncode == 0,
            "exit_code": golden_proc.returncode,
            "qualifies_cutover": qualifies_cutover,
            "command": f"bash Scripts/host-golden.sh {subjects['B']['bin']} {subjects['A']['bin']}",
        }

        micro = run_micro_benchmarks(sampler_bin, subjects, session_dir, scratch_base, args.idle_wait_max)

        selected_fixtures = list(args.fixtures)
        checkouts = {f: setup_fixture_checkout(f, session_dir, args.runners_heart) for f in selected_fixtures}
        subjs_list = ["A", "B0", "B1"]
        orders = alternating_orders(subjs_list, args.pairs)

        scenarios_out = {}
        session_invalid = False
        session_invalid_reasons = []

        for fix in selected_fixtures:
            scenarios_out[fix] = {}
            co = checkouts[fix]
            f_dir = co["source"]

            # H2: Optional cold-zero info sample in a dedicated isolated root per fixture & subject
            cold_zero_info = None
            if args.include_cold_zero and "S1" in args.scenarios:
                cold_zero_info = {}
                for sk in subjs_list:
                    cz_root = session_dir / "cold-zero-roots" / fix / sk
                    cz_root.mkdir(parents=True, exist_ok=True)
                    cz_cfg = {**subjects[sk], "root": cz_root, "env": {**subjects[sk]["env"], "EYEBUILD_ROOT": str(cz_root)}}
                    rec, _, gate = execute_one_build(
                        sampler_bin, fix, sk, cz_cfg, "s1-cold-zero", f_dir,
                        session_dir / f"{fix}-cold-zero-{sk}.log", scratch_base, args.idle_wait_max,
                    )
                    if rec is None:
                        raise SessionIncompleteError(f"{fix} cold-zero {sk} failed idle gate: {gate}")
                    cold_zero_info[sk] = rec

            # H2 & Low (F2 U4): Verify warm-up build succeeds and produces valid product before measuring
            b1_cache_before_s1 = du_gb(subjects["B1"]["root"] / ".cache")
            for sk in subjs_list:
                w_rec, _, w_gate = execute_one_build(
                    sampler_bin, fix, sk, subjects[sk], "warmup-s1", f_dir,
                    session_dir / f"{fix}-warmup-{sk}.log", scratch_base, args.idle_wait_max,
                )
                if w_rec is None or w_rec["correctness"]["exit_code"] != 0 or not w_rec["correctness"]["product_ok"]:
                    raise SessionIncompleteError(
                        f"{fix} warmup failed for {sk}: rc={w_rec['correctness']['exit_code'] if w_rec else 'gate-fail'} gate={w_gate}"
                    )

            # S1: cold w/ warm pools
            s1_purposes = {}
            if "S1" in args.scenarios:
                s1_pairs = []
                for idx, order in enumerate(orders):
                    ps = {}
                    prods = {}
                    for sk in order:
                        rec, prod, used_purpose = execute_cold_with_clean_retry(
                            sampler_bin, fix, sk, subjects[sk], f"s1-p{idx}", f_dir,
                            session_dir / f"{fix}-s1-{idx}-{sk}", scratch_base, args.idle_wait_max,
                        )
                        ps[sk] = rec
                        prods[sk] = prod
                        s1_purposes[sk] = used_purpose
                    if fix == "F3":
                        ok_b0 = verify_f3_pair(prods["A"], prods["B0"], co["commit"])
                        ok_b1 = verify_f3_pair(prods["A"], prods["B1"], co["commit"])
                        ps["A"]["correctness"]["bundle_verify_ok"] = ok_b0 and ok_b1
                        ps["B0"]["correctness"]["bundle_verify_ok"] = ok_b0
                        ps["B1"]["correctness"]["bundle_verify_ok"] = ok_b1
                    s1_pairs.append({"pair_index": idx, "order": order, "samples": ps})
                a_walls = [p["samples"]["A"]["wall_s"] for p in s1_pairs]
                a_med = statistics.median(a_walls)
                a_spread = (max(a_walls) - min(a_walls)) / a_med if a_med > 0 else float("inf")
                if a_spread > MAX_A_S1_SPREAD:
                    session_invalid = True
                    session_invalid_reasons.append(f"{fix}.S1 A spread {a_spread * 100:.2f}% > 10%")
                scenarios_out[fix]["S1"] = {
                    "pairs": s1_pairs,
                    "a_s1_spread": a_spread,
                    "cold_zero_info": cold_zero_info,
                }

            # S2: 1-file incremental (edit and revert as separate samples; never retry in place)
            if "S2" in args.scenarios:
                s2_pairs = []
                last_edited = False
                for idx, order in enumerate(orders):
                    edited = (idx % 2 == 0)
                    active_commit = apply_s2_state(fix, co, edited)
                    last_edited = edited
                    ps = {}
                    prods = {}
                    for sk in order:
                        purpose = s1_purposes.get(sk, "warmup-s1")
                        rec, prod, gate = execute_one_build(
                            sampler_bin, fix, sk, subjects[sk], purpose, f_dir,
                            session_dir / f"{fix}-s2-{idx}-{sk}.log", scratch_base, args.idle_wait_max,
                            marker_expected=edited,
                        )
                        if rec is None:
                            raise SessionIncompleteError(f"{fix}.S2[{idx}].{sk} aborted on post-run idle gate: {gate}")
                        ps[sk] = rec
                        prods[sk] = prod
                    if fix == "F3":
                        ok_b0 = verify_f3_pair(prods["A"], prods["B0"], active_commit)
                        ok_b1 = verify_f3_pair(prods["A"], prods["B1"], active_commit)
                        ps["A"]["correctness"]["bundle_verify_ok"] = ok_b0 and ok_b1
                        ps["B0"]["correctness"]["bundle_verify_ok"] = ok_b0
                        ps["B1"]["correctness"]["bundle_verify_ok"] = ok_b1
                    s2_pairs.append({"pair_index": idx, "order": order, "samples": ps})
                # H2: If odd pair count left checkout edited, revert AND rebuild unmeasured before S3.
                if last_edited:
                    apply_s2_state(fix, co, False)
                    for sk in subjs_list:
                        purpose = s1_purposes.get(sk, "warmup-s1")
                        r_rec, _, r_gate = execute_one_build(
                            sampler_bin, fix, sk, subjects[sk], purpose, f_dir,
                            session_dir / f"{fix}-s2-rebalance-{sk}.log", scratch_base, args.idle_wait_max,
                            marker_expected=False,
                        )
                        if r_rec is None or r_rec["correctness"]["exit_code"] != 0:
                            raise SessionIncompleteError(f"{fix} S2 rebalance failed for {sk}: gate={r_gate}")
                scenarios_out[fix]["S2"] = {"pairs": s2_pairs}

            # S3: true no-op on reverted+built baseline
            if "S3" in args.scenarios:
                s3_pairs = []
                for idx, order in enumerate(orders):
                    ps = {}
                    prods = {}
                    for sk in order:
                        purpose = s1_purposes.get(sk, "warmup-s1")
                        rec, prod, gate = execute_one_build(
                            sampler_bin, fix, sk, subjects[sk], purpose, f_dir,
                            session_dir / f"{fix}-s3-{idx}-{sk}.log", scratch_base, args.idle_wait_max,
                        )
                        if rec is None:
                            raise SessionIncompleteError(f"{fix}.S3[{idx}].{sk} aborted on post-run idle gate: {gate}")
                        ps[sk] = rec
                        prods[sk] = prod
                    if fix == "F3":
                        ok_b0 = verify_f3_pair(prods["A"], prods["B0"], co["commit"])
                        ok_b1 = verify_f3_pair(prods["A"], prods["B1"], co["commit"])
                        ps["A"]["correctness"]["bundle_verify_ok"] = ok_b0 and ok_b1
                        ps["B0"]["correctness"]["bundle_verify_ok"] = ok_b0
                        ps["B1"]["correctness"]["bundle_verify_ok"] = ok_b1
                    s3_pairs.append({"pair_index": idx, "order": order, "samples": ps})
                scenarios_out[fix]["S3"] = {"pairs": s3_pairs}

            # S4: fresh worktree via git worktree add (setup inside try...finally; Low)
            if "S4" in args.scenarios:
                s4_pairs = []
                for idx, order in enumerate(orders):
                    wt_path = session_dir / "worktrees" / f"{fix}-wt-{idx}"
                    ps = {}
                    prods = {}
                    try:
                        wt_path.parent.mkdir(parents=True, exist_ok=True)
                        _run_out("git", "-C", str(f_dir), "worktree", "add", "--quiet", "--detach", str(wt_path), co["commit"])
                        active_worktrees.append((f_dir, wt_path))
                        if fix == "F3":
                            (wt_path / ".tools").symlink_to(co["repo"] / ".tools", target_is_directory=True)
                        for sk in order:
                            rec, prod, _ = execute_cold_with_clean_retry(
                                sampler_bin, fix, sk, subjects[sk], f"s4-wt{idx}", wt_path,
                                session_dir / f"{fix}-s4-{idx}-{sk}", scratch_base, args.idle_wait_max,
                            )
                            ps[sk] = rec
                            prods[sk] = prod
                        if fix == "F3":
                            ok_b0 = verify_f3_pair(prods["A"], prods["B0"], co["commit"])
                            ok_b1 = verify_f3_pair(prods["A"], prods["B1"], co["commit"])
                            ps["A"]["correctness"]["bundle_verify_ok"] = ok_b0 and ok_b1
                            ps["B0"]["correctness"]["bundle_verify_ok"] = ok_b0
                            ps["B1"]["correctness"]["bundle_verify_ok"] = ok_b1
                    finally:
                        cleanup_worktrees()
                    s4_pairs.append({"pair_index": idx, "order": order, "samples": ps})
                scenarios_out[fix]["S4"] = {"pairs": s4_pairs}

            b1_cache_after_s4 = du_gb(subjects["B1"]["root"] / ".cache")
            scenarios_out[fix]["cache_s1_s4_net_growth_gb"] = b1_cache_after_s4 - b1_cache_before_s1

        # S5: contended two-seat pair
        s5_out = {}
        if "S5" in args.scenarios and len(selected_fixtures) >= 2:
            s5_out = run_contended_s5(
                sampler_bin, subjects, checkouts, selected_fixtures[:2],
                args.pairs, session_dir, scratch_base, args.idle_wait_max,
            )

        sha_a_after, sha_b_after = verify_staged_digests_after(subjects)
        completed_at = datetime.datetime.now(datetime.timezone.utc).isoformat()

        private_payload = {
            "schema_version": 2,
            "started_at": started_at,
            "completed_at": completed_at,
            "session_invalid": session_invalid,
            "session_invalid_reason": "; ".join(session_invalid_reasons) if session_invalid_reasons else None,
            "host": {
                "architecture": platform.machine(),
                "macos": _run_out("sw_vers", "-productVersion"),
                "xcode": _run_out("xcodebuild", "-version"),
                "swift": _run_out("xcrun", "swiftc", "-version").splitlines()[0],
                "logical_cpus": int(_run_out("sysctl", "-n", "hw.logicalcpu")),
                "memory_bytes": read_memsize_bytes(),
            },
            "subjects": {
                "A": {"path": str(args.subject_a), "sha256": subjects["sha_a_before"], "sha256_after": sha_a_after},
                "B0": {"xbb_path": str(args.xbb), "sha256": subjects["sha_b_before"], "sha256_after": sha_b_after,
                       "env": {"XBB_GOVERNOR": "0", "XBB_CAS": "0"}},
                "B1": {"xbb_path": str(args.xbb), "sha256": subjects["sha_b_before"], "sha256_after": sha_b_after,
                       "env": {"XBB_CAS": "1"}},
                "B": {"xbb_path": str(args.xbb), "sha256": subjects["sha_b_before"], "sha256_after": sha_b_after,
                      "env": {}},
            },
            "fixtures": {
                f: {"name": checkouts[f]["name"], "commit": checkouts[f]["commit"]}
                for f in selected_fixtures
            },
            "cache_limit_gb": effective_cache_limit_gb(),
            "golden": golden_rec,
            "micro": micro,
            "scenarios": scenarios_out,
            "contended_s5": s5_out,
        }

        if args.private_output:
            args.private_output.parent.mkdir(parents=True, exist_ok=True)
            tmp_p = args.private_output.with_suffix(".tmp")
            tmp_p.write_text(json.dumps(private_payload, indent=2) + "\n")
            tmp_p.replace(args.private_output)

        pub_payload = redact_for_publication(private_payload)
        output_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = output_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(pub_payload, indent=2) + "\n")
        tmp.replace(output_path)
        print(f"Wrote publication benchmark results to {output_path}")
        if session_invalid:
            print(f"Session invalid: {'; '.join(session_invalid_reasons)}", file=sys.stderr)
            return 2
        return 0
    finally:
        signal.signal(signal.SIGTERM, prev_sigterm)
        signal.signal(signal.SIGINT, prev_sigint)
        cleanup_worktrees()
        if args.keep_scratch:
            print(f"Retained scratch directory: {session_dir}", file=sys.stderr)
        else:
            shutil.rmtree(session_dir, ignore_errors=True)
            if session_dir.exists():
                print(f"WARN: scratch directory not fully removed: {session_dir}", file=sys.stderr)


def parse_args():
    ts = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check-idle", action="store_true", help="Run §6.3 idle-gate checks 1-6 and exit")
    mode.add_argument("--dry-run", action="store_true", help="Validate fixtures/subjects/plan without building")
    parser.add_argument("--subject-a", type=Path, default=DEFAULT_SUBJECT_A, help="Path to reference eyebuild (A)")
    parser.add_argument("--xbb", type=Path, default=DEFAULT_XBB, help="Path to candidate xbb binary (B0/B1/B)")
    parser.add_argument("--fixtures", nargs="+", choices=("F1", "F2", "F3"), default=["F1", "F2", "F3"],
                        help="Fixtures to benchmark (default: full F1 F2 F3 qualifying matrix)")
    parser.add_argument("--scenarios", nargs="+", choices=("S1", "S2", "S3", "S4", "S5"),
                        default=["S1", "S2", "S3", "S4", "S5"])
    parser.add_argument("--pairs", type=int, default=6, help="Measured pairs per scenario (minimum 6)")
    parser.add_argument("--include-cold-zero", action="store_true", help="Record extra isolated cold-zero S1 info sample")
    parser.add_argument("--runners-heart", type=Path, default=DEFAULT_RUNNERS_HEART, help="Path to RunnersHeart repo for F3")
    parser.add_argument("--volume", type=Path, default=DEFAULT_BUILD_VOLUME, help="Legacy alias; free space checks --scratch-base")
    parser.add_argument("--scratch-base", type=Path, default=DEFAULT_SCRATCH_BASE, help="Base dir for temporary private roots")
    parser.add_argument("--idle-wait-max", type=int, default=0, help="Max seconds to wait for idle gate before refusing")
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT_DIR / f"host-bench-{ts}.json",
                        help="Output redacted publication JSON path under Benchmarks/Host/")
    parser.add_argument("--private-output", type=Path, default=None,
                        help="Optional path for unredacted reproducible JSON record")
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
    except SessionIncompleteError as exc:
        print(f"bench-host incomplete (exit 2): {exc}", file=sys.stderr)
        sys.exit(2)
    except Exception as exc:
        print(f"bench-host error: {exc}", file=sys.stderr)
        sys.exit(1)
