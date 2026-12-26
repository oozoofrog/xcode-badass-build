#!/usr/bin/env python3
"""Host benchmark harness comparing installed eyebuild (A) vs xbb-as-eyebuild (B0/B1/B).

Qualification matrix (scenario-specific per architecture-and-roadmap.md §6.1-§6.5):
  - S1-S4: fixtures {F1, F2, F3} x subjects {A, B0, B1} (>= 6 alternating pairs each)
  - S5:    contended two-fixture pairing {F1, F2} x subjects {A, B} in fresh dedicated S5 roots
  - Micro: P1 (100 interleaved pairs + peak gate), P2 (exact 1,073,741,824 B payload + capture),
           P3 (60 s silent child root-only CPU & peak), C4 (strict host-golden.sh receipt).
Targeted core uses A/B for F1-F3 S1, F3 S2 and F1+F2 S5. It retains micro and C4,
reports F2 S1 spread without invalidating the session, and cannot qualify G3.
"""

import argparse
import ctypes
import datetime
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import sqlite3
import stat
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
HOST_PROTECTED_OUTPUT_DIRS = (
    Path.home() / ".local" / "bin",
    Path.home() / ".agents",
    Path.home() / "Library" / "LaunchAgents",
    Path("/Users/oozoofrog/develop/tools/eyebuild"),
)
DEFAULT_SUBJECT_A = Path.home() / ".local" / "bin" / "eyebuild"
DEFAULT_XBB = REPO_ROOT / ".build" / "release" / "xbb"
DEFAULT_RUNNERS_HEART = Path.home() / "develop" / "apps" / "RunnersHeart"
SAMPLER_SOURCE = SCRIPTS_DIR / "proctree-sampler.swift"
GOLDEN_SCRIPT = SCRIPTS_DIR / "host-golden.sh"
RH_VERIFIER = SCRIPTS_DIR / "verify-runners-heart.py"

BUILD_ACTIVITY_TOOLS = frozenset({
    "xbb", "xcodebuild", "swift-build", "swift-test", "swift-package",
    "bazel", "swiftc", "swift-frontend", "clang", "clang++",
})

# §6.3 thresholds. Only starting swap occupancy has a bounded owner override.
DEFAULT_MAX_START_LOADAVG_1M = 2.0
DEFAULT_MAX_START_SWAP_PCT = 10.0
MAX_SWAP_GROWTH_BYTES = 256 * 1024**2
MIN_FREE_SPACE_GIB = 40.0
MAX_A_S1_SPREAD = 0.10
MAX_MONITOR_GAP_S = 3.0
EXACT_P2_BYTES = 1073741824
MAX_CACHE_LIMIT_GB = 1048576
P1_PEAK_SAMPLE_COUNT = 5

ANSI_RE = re.compile(r"\x1b\[[\x30-\x3f]*[\x20-\x2f]*[\x40-\x7e]")

F1_PROBE_REL = Path("Sources/XBB/CLI.swift")
F1_PROBE_ORIG = "Only build trusted projects."
F1_PROBE_MARKER = "Only build trusted projects. [xbb-host-s2-probe]"

F2_PROBE_REL = Path("Sources/ForecastRevision.swift")
F2_PROBE_ORIG = "static let value = 1"
F2_PROBE_EDIT = "static let value = 2"

F3_PROBE_LITERAL = '"text.page"'
F3_PROBE_MARKER = "text.page.xbbProbe"


class BenchmarkIncompleteError(RuntimeError):
    """Raised when idle gate failure, ledger gap, cancellation, or invalidation forces exit 2."""

    def __init__(self, message, error_code="benchmark_incomplete"):
        super().__init__(message)
        self.error_code = error_code


# MARK: - Containment, Atomic Write & Environment Hygiene (M1, M5, M7)

def _has_control_chars(raw_str):
    return any(ord(ch) < 0x20 or ord(ch) == 0x7f for ch in raw_str)


def _resolve_output_parent_canon(raw_path, label, require_existing_parent=True):
    """H5/H7/M1: Validate raw string (no control chars, trailing /, or ./. leaves), split BEFORE lexical collapse."""
    if not isinstance(raw_path, str):
        raw_path = str(raw_path)
    if not raw_path or _has_control_chars(raw_path):
        raise RuntimeError(f"{label} ({raw_path!r}) must be a non-empty path without control characters")
    expanded = os.path.expanduser(raw_path)
    if (not expanded or expanded.endswith("/") or expanded in (".", "..")
            or expanded.endswith("/.") or expanded.endswith("/..")):
        raise RuntimeError(f"{label} ({raw_path!r}) must be a file path without trailing '/' or '.'/'..' leaf")
    raw_parent, leaf = os.path.split(expanded)
    if leaf in ("", ".", ".."):
        raise RuntimeError(f"{label} ({raw_path!r}) has invalid filename leaf {leaf!r}")
    if not raw_parent:
        raw_parent = "."

    if os.path.isdir(raw_parent):
        # Kernel resolves every component including symlinks and '..' in exact filesystem order.
        canon_parent = Path(os.path.realpath(raw_parent))
    elif os.path.exists(raw_parent) or os.path.islink(raw_parent):
        raise RuntimeError(f"{label} parent ({raw_parent}) exists but is not a directory")
    elif require_existing_parent:
        raise RuntimeError(f"{label} parent directory does not exist: {raw_parent}")
    else:
        # Read-only mode (--dry-run / --check-idle) with a not-yet-created output directory:
        # walk component-by-component left-to-right and reject '..' after any missing component.
        cur = Path("/") if raw_parent.startswith("/") else Path(os.path.realpath("."))
        missing_started = False
        for part in raw_parent.split("/"):
            if part in ("", "."):
                continue
            if part == "..":
                if missing_started:
                    raise RuntimeError(f"{label} parent ({raw_parent}) contains '..' after non-existent directory")
                cur = Path(os.path.realpath(str(cur / "..")))
                continue
            nxt = cur / part
            if not missing_started and (nxt.exists() or nxt.is_symlink()):
                if not nxt.is_dir():
                    raise RuntimeError(f"{label} parent component ({nxt}) is not a directory")
                cur = Path(os.path.realpath(str(nxt)))
            else:
                missing_started = True
                cur = nxt
        canon_parent = cur

    return canon_parent, leaf, canon_parent / leaf


def _effective_protected_roots(include_host_dirs=False):
    roots = list(LIVE_PROTECTED_SUBDIRS)
    env_root = os.environ.get("EYEBUILD_ROOT", "").strip()
    if env_root and not _has_control_chars(env_root):
        base = Path(os.path.expanduser(env_root))
        for sub in (".locks", ".state", ".pools"):
            roots.append(base / sub)
    if include_host_dirs:
        roots.extend(HOST_PROTECTED_OUTPUT_DIRS)
    return roots


def _ancestor_inodes(path_obj):
    ids = set()
    cur = os.path.realpath(str(path_obj))
    while cur:
        try:
            st = os.stat(cur)
            ids.add((st.st_dev, st.st_ino))
        except OSError:
            pass
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return ids


def _assert_not_protected_resolved(resolved, label, include_host_dirs=False):
    """H5/H7/M1: Case-insensitive (APFS) AND inode-ancestry protected-root containment check."""
    res_str = str(resolved)
    res_cf = res_str.casefold()
    anc_ids = _ancestor_inodes(resolved)
    for protected in _effective_protected_roots(include_host_dirs=include_host_dirs):
        prot_real = os.path.realpath(os.path.expanduser(str(protected)))
        prot_cf = prot_real.casefold()
        if res_cf == prot_cf or res_cf.startswith(prot_cf + os.sep):
            raise RuntimeError(f"{label} ({resolved}) must not reside inside protected path {prot_real}")
        try:
            pst = os.stat(prot_real)
            if (pst.st_dev, pst.st_ino) in anc_ids:
                raise RuntimeError(f"{label} ({resolved}) resolves inside protected path {prot_real} (inode match)")
        except OSError:
            pass
    return resolved


def assert_not_live_eyebuild_path(path, label, include_host_dirs=False):
    """Reject any path (including via symlinks/case/inodes) inside protected roots."""
    raw_str = str(path)
    if _has_control_chars(raw_str):
        raise RuntimeError(f"{label} ({raw_str!r}) contains illegal control characters")
    resolved = Path(raw_str).expanduser().resolve()
    return _assert_not_protected_resolved(resolved, label, include_host_dirs=include_host_dirs)


def _stat_identities(path_obj):
    """Return set of (st_dev, st_ino) for lstat and (if symlink) stat target."""
    ids = set()
    p = str(path_obj)
    for fn in (os.lstat, os.stat):
        try:
            st = fn(p)
            ids.add((st.st_dev, st.st_ino))
        except OSError:
            pass
    return ids


def validate_output_destination(raw_path, label, require_existing_parent=True):
    """H5/H7/M1: Resolve canonical parent via kernel realpath, refuse leaf symlinks/special files, return effective_path."""
    canon_parent, leaf, effective_path = _resolve_output_parent_canon(
        raw_path, label, require_existing_parent=require_existing_parent
    )
    _assert_not_protected_resolved(canon_parent, f"{label} parent", include_host_dirs=True)
    _assert_not_protected_resolved(effective_path, label, include_host_dirs=True)
    if effective_path.is_symlink():
        raise RuntimeError(f"{label} ({effective_path}) must not be a symlink")
    if effective_path.exists() and not effective_path.is_file():
        raise RuntimeError(f"{label} ({effective_path}) must not be a directory or special file")
    return effective_path, canon_parent


def write_json_atomic(dest_path, payload, mode=None):
    dest = Path(dest_path)
    if dest.is_symlink():
        raise RuntimeError(f"Refusing to write JSON over symlink {dest}")
    if dest.exists() and not dest.is_file():
        raise RuntimeError(f"Refusing to write JSON over non-regular file {dest}")
    if not dest.parent.is_dir():
        raise RuntimeError(f"Refusing to write JSON into missing parent directory {dest.parent}")
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile("w", dir=dest.parent, prefix=f".{dest.name}.", delete=False) as tf:
            tmp_path = Path(tf.name)
            if mode is not None:
                os.chmod(tmp_path, mode)
            json.dump(payload, tf, indent=2)
            tf.write("\n")
        if dest.is_symlink():
            raise RuntimeError(f"Refusing to replace symlink created concurrently at {dest}")
        os.replace(tmp_path, dest)
        if mode is not None:
            os.chmod(dest, mode)
    except Exception:
        if tmp_path is not None:
            tmp_path.unlink(missing_ok=True)
        raise


def reserve_fresh_output_atomic(dest_path, label, payload, mode=0o644):
    """H5/H7: Atomically reserve a fresh validated effective_path with O_CREAT|O_EXCL|O_NOFOLLOW."""
    dest = Path(dest_path)
    if not dest.parent.is_dir():
        raise RuntimeError(f"{label} parent directory does not exist: {dest.parent}")
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    try:
        fd = os.open(str(dest), flags, mode)
    except FileExistsError as exc:
        raise RuntimeError(
            f"Refusing to overwrite existing {label} path {dest} (use a fresh filename or pass --overwrite)"
        ) from exc
    with os.fdopen(fd, "w") as f:
        json.dump(payload, f, indent=2)
        f.write("\n")
    os.chmod(dest, mode)


def sanitized_child_env(extra_overrides, isolated_tmpdir=None):
    clean = {
        k: v for k, v in os.environ.items()
        if not k.startswith("XBB_") and not k.startswith("EYEBUILD_")
    }
    if isolated_tmpdir is not None:
        clean["TMPDIR"] = str(isolated_tmpdir)
    clean.update(extra_overrides)
    return clean


def resolve_input_executable(raw_path, label, require_executable=True):
    """H5/H7/M1: Resolve input executable ONCE to a canonical absolute invoked_path (preserving symlink leaf basename).

    - Rejects empty strings, ASCII control chars, trailing '/', and '.'/'..' leaves.
    - Expands leading '~' once up front.
    - Resolves bare command names (no '/') via shutil.which() before any output/overwrite write.
    - Resolves parent via kernel realpath so symlinked parent + '..' resolves accurately while
      keeping the leaf basename intact (e.g. 'eyebuild' symlink for argv[0] dispatch).
    """
    if not isinstance(raw_path, str):
        raw_path = str(raw_path)
    if not raw_path or _has_control_chars(raw_path):
        raise RuntimeError(f"{label} ({raw_path!r}) must be a non-empty path without control characters")
    expanded = os.path.expanduser(raw_path)
    if (not expanded or expanded.endswith("/") or expanded in (".", "..")
            or expanded.endswith("/.") or expanded.endswith("/..")):
        raise RuntimeError(f"{label} ({raw_path!r}) has invalid executable path spelling")

    if "/" not in expanded:
        found = shutil.which(expanded)
        if found is None:
            if require_executable:
                raise RuntimeError(f"{label} command not found on PATH: {raw_path!r}")
            return None
        expanded = found

    raw_parent, leaf = os.path.split(expanded)
    if leaf in ("", ".", ".."):
        raise RuntimeError(f"{label} ({raw_path!r}) has invalid filename leaf {leaf!r}")
    if not raw_parent:
        raw_parent = "."

    if os.path.isdir(raw_parent):
        canon_parent = Path(os.path.realpath(raw_parent))
    elif os.path.exists(raw_parent) or os.path.islink(raw_parent):
        raise RuntimeError(f"{label} parent ({raw_parent}) exists but is not a directory")
    elif require_executable:
        raise RuntimeError(f"{label} parent directory does not exist: {raw_parent}")
    else:
        cur = Path("/") if raw_parent.startswith("/") else Path(os.path.realpath("."))
        missing_started = False
        for part in raw_parent.split("/"):
            if part in ("", "."):
                continue
            if part == "..":
                if missing_started:
                    raise RuntimeError(f"{label} parent ({raw_parent}) contains '..' after non-existent directory")
                cur = Path(os.path.realpath(str(cur / "..")))
                continue
            nxt = cur / part
            if not missing_started and (nxt.exists() or nxt.is_symlink()):
                if not nxt.is_dir():
                    raise RuntimeError(f"{label} parent component ({nxt}) is not a directory")
                cur = Path(os.path.realpath(str(nxt)))
            else:
                missing_started = True
                cur = nxt
        canon_parent = cur

    invoked_path = canon_parent / leaf
    _assert_not_protected_resolved(invoked_path, label, include_host_dirs=False)
    real_target = Path(os.path.realpath(str(invoked_path)))
    _assert_not_protected_resolved(real_target, f"{label} target", include_host_dirs=False)

    if require_executable:
        try:
            st = os.stat(str(invoked_path))
        except OSError as exc:
            raise RuntimeError(f"{label} not found: {invoked_path}") from exc
        if not stat.S_ISREG(st.st_mode) or not os.access(str(invoked_path), os.X_OK):
            raise RuntimeError(f"{label} is not an executable regular file: {invoked_path}")
    return invoked_path


def _paths_alias(eff_a, eff_b, extra_b_raw=None):
    """Check canonical path, resolved target, case-folded APFS path, and (st_dev, st_ino) filesystem inode identity."""
    if eff_b is None:
        return False
    b_candidates = [eff_b, Path(os.path.realpath(str(eff_b)))]
    sa = str(eff_a)
    for cand_b in b_candidates:
        sb = str(cand_b)
        if sa == sb or os.path.normcase(sa) == os.path.normcase(sb) or sa.casefold() == sb.casefold():
            return True
    ids_a = _stat_identities(eff_a)
    ids_b = set()
    for cand_b in b_candidates:
        ids_b |= _stat_identities(cand_b)
    if extra_b_raw is not None:
        ids_b |= _stat_identities(Path(os.path.expanduser(str(extra_b_raw))))
    if ids_a and ids_b and (ids_a & ids_b):
        return True
    return False


def validate_all_cli_paths(args, require_existing_parent=True):
    """H5/H7/M1: Enforce single canonical invoked_path for inputs, canonical parent realpath, leaf-symlink refusal, and inode/case alias checks."""
    scratch = assert_not_live_eyebuild_path(args.scratch_base, "--scratch-base", include_host_dirs=True)
    sub_a_invoked = resolve_input_executable(args.subject_a, "--subject-a", require_executable=False)
    xbb_invoked = resolve_input_executable(args.xbb, "--xbb", require_executable=False)
    assert_not_live_eyebuild_path(args.runners_heart, "--runners-heart", include_host_dirs=False)

    out_eff, _ = validate_output_destination(
        args.output, "--output", require_existing_parent=require_existing_parent
    )
    priv_eff = None
    if getattr(args, "private_out", None) is not None:
        priv_eff, _ = validate_output_destination(
            args.private_out, "--private-out", require_existing_parent=require_existing_parent
        )
        if _paths_alias(out_eff, priv_eff):
            raise RuntimeError(f"--private-out ({priv_eff}) aliases --output ({out_eff}); must be distinct")

    outputs_to_check = [("--output", out_eff)]
    if priv_eff is not None:
        outputs_to_check.append(("--private-out", priv_eff))

    binaries_to_check = [
        ("--subject-a", sub_a_invoked),
        ("--xbb", xbb_invoked),
    ]
    for olabel, oeff in outputs_to_check:
        for blabel, binvoked in binaries_to_check:
            if _paths_alias(oeff, binvoked):
                raise RuntimeError(f"{olabel} ({oeff}) aliases {blabel} ({binvoked}); refusing to overwrite input binary")

    return scratch, out_eff, priv_eff, sub_a_invoked, xbb_invoked


def effective_cache_limit_gb(cli_override=None):
    """Normalized integer GiB cap bounded to 1..1048576 matching CacheLayout.swift (default 20)."""
    if cli_override is not None:
        val = cli_override
    else:
        raw = os.environ.get("XBB_CACHE_LIMIT_GB", "").strip()
        if not raw:
            return 20
        try:
            val = int(raw)
        except ValueError as exc:
            raise ValueError(f"XBB_CACHE_LIMIT_GB must be a positive integer GiB (got {raw!r})") from exc
    if isinstance(val, bool) or not isinstance(val, int) or val < 1 or val > MAX_CACHE_LIMIT_GB:
        raise ValueError(f"cache_limit_gb must be an integer in 1..{MAX_CACHE_LIMIT_GB} (got {val!r})")
    return val


# MARK: - Host & Idle Gate Probes (§6.3, M1)

def _run_out(*args, cwd=None, timeout=30):
    res = subprocess.run(args, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                         text=True, timeout=timeout)
    if res.returncode != 0:
        raise RuntimeError(f"{args[0]} failed (exit {res.returncode}): {res.stderr.strip()}")
    return res.stdout.strip()


def check_build_activity(owner_pid=None):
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
    target = Path(path).expanduser()
    while not target.exists() and target != target.parent:
        target = target.parent
    if not target.exists():
        return 0.0
    st = os.statvfs(target)
    return (st.f_bavail * st.f_frsize) / (1024.0 ** 3)


def idle_gate_policy(max_start_swap_pct, max_start_loadavg_1m=DEFAULT_MAX_START_LOADAVG_1M):
    if (type(max_start_loadavg_1m) not in (int, float)
            or not DEFAULT_MAX_START_LOADAVG_1M <= max_start_loadavg_1m <= 5.0
            or not math.isfinite(max_start_loadavg_1m)):
        raise ValueError("--max-start-loadavg must be finite and in [2.0, 5.0]")
    if (type(max_start_swap_pct) not in (int, float)
            or not DEFAULT_MAX_START_SWAP_PCT <= max_start_swap_pct <= 75.0
            or not math.isfinite(max_start_swap_pct)):
        raise ValueError("--max-start-swap-pct must be finite and between 10.0 and 75.0 inclusive")
    return {
        "max_start_swap_pct": float(max_start_swap_pct),
        "max_start_loadavg_1m": float(max_start_loadavg_1m),
        "load_override_authorized": max_start_loadavg_1m > DEFAULT_MAX_START_LOADAVG_1M,
        "max_swap_growth_bytes": MAX_SWAP_GROWTH_BYTES,
        "owner_authorized_dormant_swap_override": max_start_swap_pct > DEFAULT_MAX_START_SWAP_PCT,
    }


def cli_idle_policy(args):
    # Defer conversion until cmd_run has invalidated any previous --overwrite result.
    try:
        load_limit = float(args.max_start_loadavg)
    except ValueError:
        raise ValueError("--max-start-loadavg must be numeric") from None
    return idle_gate_policy(args.max_start_swap_pct, load_limit)


def check_idle_start(fs_path, policy):
    max_start_swap_pct = policy["max_start_swap_pct"]
    load_limit = policy["max_start_loadavg_1m"]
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
            "passed": type(pressure) is int and pressure == 1,
            "value": pressure,
            "requirement": "== 1",
        },
        "3_loadavg_1m": {
            "passed": load_1m < load_limit,
            "value": load_1m,
            "requirement": f"< {load_limit}",
        },
        "4_thermal_power": {
            "passed": (thermal == "nominal") and ac_power and (not low_power),
            "value": {"thermal_state": thermal, "ac_power": ac_power, "low_power_mode": low_power},
            "requirement": "nominal + AC Power + low_power_mode=false",
        },
        "5_swap_used_pct": {
            "passed": swap_pct <= max_start_swap_pct,
            "value": round(swap_pct, 2),
            "swap_used_mb": round(swap_used / (1024.0 ** 2), 2),
            "requirement": f"<= {max_start_swap_pct}% of physical RAM",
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
        "idle_gate_policy": policy,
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


def valid_mid_run_pressure(level, *, require_normal_mid_run_pressure: bool = True):
    return type(level) is int and level in ((1,) if require_normal_mid_run_pressure else (1, 2, 4))


class SampleActivityMonitor:
    """Fail-closed 1 Hz monitor tracking build activity, peak pressure, peak swap, and probe gaps (M1)."""

    def __init__(self, owner_pid, initial_swap_bytes):
        self.owner_pid = owner_pid
        self.stop_event = threading.Event()
        self.worst_status = "noMatch"
        self.max_pressure = 1
        self.max_swap_bytes = initial_swap_bytes
        self.probe_count = 0
        self.start_monotonic = time.monotonic()
        self.last_probe_monotonic = self.start_monotonic
        self.max_probe_gap_s = 0.0
        self.thread = threading.Thread(target=self._loop, daemon=True)

    def start(self):
        self.start_monotonic = time.monotonic()
        self.last_probe_monotonic = self.start_monotonic
        self.thread.start()

    def stop(self):
        self.stop_event.set()
        self.thread.join(timeout=12.0)
        clean = not self.thread.is_alive()
        now = time.monotonic()
        self.max_probe_gap_s = max(self.max_probe_gap_s, now - self.last_probe_monotonic)
        status = self.worst_status if clean else "unavailable"
        return {
            "worst_activity": status,
            "max_pressure": self.max_pressure,
            "max_swap_bytes": self.max_swap_bytes,
            "probe_count": self.probe_count,
            "max_probe_gap_s": self.max_probe_gap_s,
            "elapsed_s": now - self.start_monotonic,
            "clean_shutdown": clean,
        }

    def _loop(self):
        next_tick = self.start_monotonic + 1.0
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
                if type(p) is not int or p not in (1, 2, 4):
                    self.worst_status = "unavailable"
                elif p > self.max_pressure:
                    self.max_pressure = p
            except Exception:
                self.worst_status = "unavailable"
            try:
                sw = read_swap_used_bytes()
                if sw > self.max_swap_bytes:
                    self.max_swap_bytes = sw
            except Exception:
                self.worst_status = "unavailable"
            now = time.monotonic()
            self.max_probe_gap_s = max(self.max_probe_gap_s, now - self.last_probe_monotonic)
            self.last_probe_monotonic = now
            self.probe_count += 1
            next_tick = max(next_tick + 1.0, now + 0.1)


def finalize_idle_gate(start_gate, monitor_res, *, require_normal_mid_run_pressure: bool = True):
    """Only contended S5 pairs may record non-normal pressure between normal endpoints."""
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
    swap_growth_bytes = max(0, peak_swap - start_gate["swap_used_bytes_start"])
    coverage_ok = True
    if monitor_res["elapsed_s"] >= 2.0:
        coverage_ok = (monitor_res["probe_count"] >= 1) and (monitor_res["max_probe_gap_s"] <= MAX_MONITOR_GAP_S)
    passed = (
        start_gate["passed"]
        and monitor_res["clean_shutdown"]
        and coverage_ok
        and worst_activity == "noMatch"
        and type(start_gate["vm_pressure_start"]) is int and start_gate["vm_pressure_start"] == 1
        and type(end_pressure) is int and end_pressure == 1
        and valid_mid_run_pressure(monitor_res["max_pressure"],
                                   require_normal_mid_run_pressure=require_normal_mid_run_pressure)
        and swap_growth_bytes <= MAX_SWAP_GROWTH_BYTES
    )
    return {
        "passed": passed,
        "external_build_activity": worst_activity,
        "vm_pressure_start": start_gate["vm_pressure_start"],
        "vm_pressure_end": end_pressure,
        "loadavg_1m": start_gate["loadavg_1m"],
        "max_start_loadavg_1m": start_gate["idle_gate_policy"]["max_start_loadavg_1m"],
        "thermal_state": start_gate["thermal_state"],
        "ac_power": start_gate["ac_power"],
        "low_power_mode": start_gate["low_power_mode"],
        "swap_used_pct_start": start_gate["swap_used_pct_start"],
        "max_start_swap_pct": start_gate["idle_gate_policy"]["max_start_swap_pct"],
        "max_vm_pressure_level": monitor_res["max_pressure"],
        "swap_growth_bytes": swap_growth_bytes,
        "swap_growth_mb": swap_growth_bytes / 1024**2,
        "free_space_gib": start_gate["free_space_gib"],
        "probe_count": monitor_res["probe_count"],
        "max_probe_gap_s": monitor_res["max_probe_gap_s"],
        "elapsed_s": monitor_res["elapsed_s"],
        "monitor_clean_shutdown": monitor_res["clean_shutdown"],
    }


# MARK: - Helpers (Disk, Strict Ledger Binding, Scanner-Aligned Warnings, Arch-Indexed Product)

def sha256_file(path):
    h = hashlib.sha256()
    with Path(path).open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def du_bytes(path):
    p = Path(path)
    if not p.exists():
        return 0
    out = _run_out("/usr/bin/du", "-sk", str(p))
    return int(out.split()[0]) * 1024


def du_gb(path):
    return du_bytes(path) / (1024.0 ** 3)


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


def read_bound_ledger_run(eyebuild_root, prev_max_id, project, purpose, expected_pid, expected_exit_code):
    """H3: Query LIMIT 2, require len==1, match root_pid, exact int types, top_codes & pools_json."""
    db_path = Path(eyebuild_root) / ".state" / "eyebuild.sqlite"
    if not db_path.is_file():
        raise BenchmarkIncompleteError(f"Missing ledger database at {db_path}")
    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    try:
        rows = con.execute(
            "SELECT id, pid, exit_code, duration_ms, lock_wait_ms, warnings, errors, top_codes_json, pools_json "
            "FROM runs WHERE id > ? AND project = ? AND purpose = ? ORDER BY id DESC LIMIT 2",
            (prev_max_id, project, purpose),
        ).fetchall()
        if len(rows) != 1:
            raise BenchmarkIncompleteError(
                f"Expected exactly 1 new ledger row after id={prev_max_id} for {project}/{purpose}, got {len(rows)}"
            )
        run_id, pid, exit_code, duration_ms, lock_wait_ms, warnings, errors, top_codes_json, pools_json = rows[0]
        for col_name, val in (
            ("id", run_id), ("pid", pid), ("exit_code", exit_code),
            ("duration_ms", duration_ms), ("lock_wait_ms", lock_wait_ms),
            ("warnings", warnings), ("errors", errors),
        ):
            if type(val) is not int:
                raise BenchmarkIncompleteError(
                    f"Ledger column {col_name} on run {run_id} is not exact int: {val!r}"
                )
        if pid != expected_pid:
            raise BenchmarkIncompleteError(
                f"Ledger pid={pid} != sampler root_pid={expected_pid} on run {run_id}"
            )
        if exit_code != expected_exit_code:
            raise BenchmarkIncompleteError(
                f"Ledger exit_code={exit_code} != observed rc={expected_exit_code} on run {run_id}"
            )
        if duration_ms < 0 or lock_wait_ms < 0 or warnings < 0 or errors < 0:
            raise BenchmarkIncompleteError(f"Negative ledger metric on run {run_id}")

        if not isinstance(top_codes_json, str) or not top_codes_json.strip():
            raise BenchmarkIncompleteError(f"Missing top_codes_json on run {run_id}")
        try:
            parsed_codes = json.loads(top_codes_json)
        except Exception as exc:
            raise BenchmarkIncompleteError(f"Malformed top_codes_json on run {run_id}: {exc}") from exc
        if not isinstance(parsed_codes, list):
            raise BenchmarkIncompleteError(f"top_codes_json is not a JSON list on run {run_id}")
        codes = []
        for item in parsed_codes:
            if not (isinstance(item, dict) and isinstance(item.get("code"), str) and item["code"]
                    and type(item.get("count")) is int and item["count"] > 0):
                raise BenchmarkIncompleteError(f"Invalid top_codes_json entry {item!r} on run {run_id}")
            codes.append(item["code"])

        if not isinstance(pools_json, str) or not pools_json.strip():
            raise BenchmarkIncompleteError(f"Missing pools_json on run {run_id}")
        try:
            parsed_pools = json.loads(pools_json)
        except Exception as exc:
            raise BenchmarkIncompleteError(f"Malformed pools_json on run {run_id}: {exc}") from exc
        if not (isinstance(parsed_pools, list) and all(isinstance(p, str) for p in parsed_pools)):
            raise BenchmarkIncompleteError(f"pools_json is not a list of strings on run {run_id}")

        return {
            "id": run_id,
            "pid": pid,
            "exit_code": exit_code,
            "duration_ms": duration_ms,
            "lock_wait_ms": lock_wait_ms,
            "warnings": warnings,
            "errors": errors,
            "warning_codes": sorted(set(codes)),
            "pools_used": list(parsed_pools),
        }
    finally:
        con.close()


def extract_log_warning_codes(log_path, expected_warnings=0, expected_codes=None):
    """H3: Require captured log file, guard 0-byte log vs non-zero ledger warnings, and match Scanner.swift ANSI+whitespace grammar."""
    p = Path(log_path)
    if not p.is_file():
        raise BenchmarkIncompleteError(f"Missing captured build log at {p}")
    size = p.stat().st_size
    if size == 0 and (expected_warnings > 0 or (expected_codes and len(expected_codes) > 0)):
        raise BenchmarkIncompleteError(
            f"Captured log {p} is 0 bytes while ledger reported warnings={expected_warnings}, warning_codes={expected_codes}"
        )
    codes = set()
    for raw_line in p.read_text(errors="replace").splitlines():
        # Mirror Scanner.swift:120-129,174-186,231-253,280-292: strip ANSI CSI and whitespace/tabs on BOTH ends.
        line = ANSI_RE.sub("", raw_line).strip(" \t\r\n")
        if not line:
            continue
        best_off = None
        best_lvl = None
        for needle, lvl in ((": fatal error: ", "error"), (": error: ", "error"), (": warning: ", "warning")):
            pos = line.find(needle)
            if pos != -1 and (best_off is None or pos < best_off):
                best_off = pos
                best_lvl = lvl
        if best_lvl is None:
            if line.startswith("error:") or line.startswith("fatal error:") or line.startswith("ld: "):
                best_lvl = "error"
            elif line.startswith("warning:"):
                best_lvl = "warning"
        if best_lvl != "warning":
            continue
        if not line.endswith("]"):
            continue
        open_idx = line.rfind("[")
        if open_idx == -1:
            continue
        inner = line[open_idx + 1:-1]
        if not (inner.startswith("-W") or inner.startswith("#")):
            continue
        first = inner.split(",", 1)[0].strip(" \t")
        if first:
            codes.add(first)
    return sorted(codes)


def inspect_product(product_path, fixture, marker_expected=None):
    """H3: Strict arch-indexed Mach-O slices, verified codesign/team/entitlements, fixture probe."""
    p = Path(product_path)
    result = {
        "product_ok": False,
        "codesign_ok": False,
        "signing_id": "",
        "team_id": "",
        "entitlements_sha256": "",
        "macho_slices": {},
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
        sig_val = m_sig.group(1).strip() if m_sig else ""
        team_val = m_team.group(1).strip() if m_team else ""
        if team_val == "not set":
            if sig_val == "adhoc":
                result["team_id"] = "adhoc"
            else:
                result["team_id"] = ""  # Reject literal "not set" without adhoc signature!
        elif team_val:
            result["team_id"] = team_val
        elif sig_val == "adhoc":
            result["team_id"] = "adhoc"

    ent = subprocess.run(["/usr/bin/codesign", "-d", "--xml", "--entitlements", "-", str(p)],
                         capture_output=True)
    ent_ok = (ent.returncode == 0)
    if ent_ok:
        result["entitlements_sha256"] = (
            hashlib.sha256(ent.stdout).hexdigest() if ent.stdout else "none"
        )

    # H3: Architecture-indexed Mach-O slices via `lipo -archs` + `vtool -arch <arch> -show-build`
    lipo = subprocess.run(["/usr/bin/xcrun", "lipo", "-archs", str(binary)],
                          capture_output=True, text=True)
    slices_ok = False
    if lipo.returncode == 0:
        archs = lipo.stdout.strip().split()
        slices = {}
        all_arch_ok = len(archs) > 0
        for arch in archs:
            vt = subprocess.run(["/usr/bin/xcrun", "vtool", "-arch", arch, "-show-build", str(binary)],
                                capture_output=True, text=True)
            if vt.returncode != 0:
                all_arch_ok = False
                break
            m_plat = re.search(r"^\s*platform\s+(\S+)", vt.stdout, re.M)
            m_min = re.search(r"^\s*minos\s+(\S+)", vt.stdout, re.M)
            m_sdk = re.search(r"^\s*sdk\s+(\S+)", vt.stdout, re.M)
            if not (m_plat and m_min and m_sdk):
                all_arch_ok = False
                break
            slices[arch] = {
                "platform": m_plat.group(1),
                "minos": m_min.group(1),
                "sdk": m_sdk.group(1),
            }
        if all_arch_ok:
            result["macho_slices"] = slices
            slices_ok = True
            if fixture == "F3" and "arm64" not in slices:
                slices_ok = False

    probes_ok = (
        result["codesign_ok"]
        and dv_ok
        and ent_ok
        and slices_ok
        and bool(result["signing_id"])
        and bool(result["team_id"])
        and bool(result["entitlements_sha256"])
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
    proj = REPO_ROOT / "Fixtures" / "WeatherDesk" / "WeatherDesk.xcodeproj"
    pbx = proj / "project.pbxproj"
    rev_file = REPO_ROOT / "Fixtures" / "WeatherDesk" / F2_PROBE_REL
    if not pbx.is_file():
        raise RuntimeError(f"Missing F2 project: {pbx}")
    if not rev_file.is_file() or F2_PROBE_ORIG not in rev_file.read_text():
        raise RuntimeError(f"Missing F2 S2 probe marker in {rev_file}")
    scheme = proj / "xcshareddata" / "xcschemes" / "WeatherDesk.xcscheme"
    if not scheme.is_file():
        raise RuntimeError(f"Missing F2 shared scheme: {scheme}")
    out = _run_out("xcodebuild", "-list", "-json", "-project", str(proj))
    project = json.loads(out)["project"]
    if "WeatherDesk" not in project["schemes"] or "Debug" not in project["configurations"]:
        raise RuntimeError(f"Unexpected WeatherDesk xcodebuild -list output:\n{out}")
    return {
        "project": str(proj),
        "scheme": "WeatherDesk",
        "configuration": "Debug",
        "sdk": "macosx",
        "invocation": weatherdesk_build_args(Path("<checkout>")),
        "s2_probe_file": str(F2_PROBE_REL),
        "validated": True,
    }


def validate_f3_runners_heart(rh_path):
    repo = Path(rh_path).expanduser().resolve()
    available = (repo / "RunnersHeart.xcodeproj" / "project.xcproj").is_file() and (repo / ".tools").is_dir()
    info = {
        "configured_path": str(repo),
        "available": available,
        "invocation": [
            "-project", "<clone>/RunnersHeart.xcodeproj",
            "-scheme", "RunnersHeart", "-configuration", "Debug",
            "-destination", "generic/platform=iOS Simulator",
            "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES", "ENABLE_DEBUG_DYLIB=NO", "build",
        ],
        "verifier": str(RH_VERIFIER),
        "anonymized_publication_name": "App3",
    }
    if available:
        info["commit"] = _run_out("git", "-C", str(repo), "rev-parse", "HEAD")
        info["git_clean"] = (_run_out("git", "-C", str(repo), "status", "--porcelain") == "")
    return info


# MARK: - Immutable Subject Staging & Dedicated S5 Roots (H4, H7, M5)

def stage_subjects(session_dir, subject_a_path, xbb_path, cache_limit_gb):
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
    cap_str = str(cache_limit_gb)

    roots = {}
    for subj in ("A", "B0", "B1", "s5_A", "s5_B", "micro_A", "micro_B"):
        r = session_dir / "roots" / subj
        r.mkdir(parents=True, exist_ok=True)
        roots[subj] = r

    return {
        "staged_a_path": staged_a,
        "staged_xbb_path": staged_xbb,
        "staged_b_symlink": b_symlink,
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
                "XBB_CACHE_LIMIT_GB": cap_str,
            },
        },
        "s5_A": {
            "bin": str(staged_a),
            "root": roots["s5_A"],
            "sha256": sha_a,
            "env": {"EYEBUILD_ROOT": str(roots["s5_A"]), "EYEBUILD_QUIET": "1"},
        },
        "s5_B": {
            "bin": str(b_symlink),
            "root": roots["s5_B"],
            "sha256": sha_b,
            "env": {
                "EYEBUILD_ROOT": str(roots["s5_B"]),
                "EYEBUILD_QUIET": "1",
                "XBB_CACHE_LIMIT_GB": cap_str,
            },
        },
        "micro_A": {
            "bin": str(staged_a),
            "root": roots["micro_A"],
            "sha256": sha_a,
            "env": {"EYEBUILD_ROOT": str(roots["micro_A"]), "EYEBUILD_QUIET": "1"},
        },
        "micro_B": {
            "bin": str(b_symlink),
            "root": roots["micro_B"],
            "sha256": sha_b,
            "env": {
                "EYEBUILD_ROOT": str(roots["micro_B"]),
                "EYEBUILD_QUIET": "1",
                "XBB_CACHE_LIMIT_GB": cap_str,
            },
        },
    }


def verify_staged_digests_after(subjects):
    if not subjects["staged_b_symlink"].is_symlink() or subjects["staged_b_symlink"].resolve() != subjects["staged_xbb_path"].resolve():
        raise BenchmarkIncompleteError("Staged B symlink target mutated during benchmark")
    sha_a_after = sha256_file(subjects["staged_a_path"])
    sha_b_after = sha256_file(subjects["staged_xbb_path"])
    if sha_a_after != subjects["sha_a_before"]:
        raise BenchmarkIncompleteError(
            f"Staged A binary digest mutated during run: {subjects['sha_a_before']} -> {sha_a_after}"
        )
    if sha_b_after != subjects["sha_b_before"]:
        raise BenchmarkIncompleteError(
            f"Staged B binary digest mutated during run: {subjects['sha_b_before']} -> {sha_b_after}"
        )
    return sha_a_after, sha_b_after


# MARK: - Idle Gate & Sampled Execution

def wait_for_idle_or_fail(fs_path, wait_max_s, policy):
    deadline = time.monotonic() + wait_max_s
    while True:
        gate = check_idle_start(fs_path, policy)
        if gate["passed"]:
            return gate
        if time.monotonic() >= deadline:
            failing = [k for k, v in gate["checks"].items() if not v["passed"]]
            raise BenchmarkIncompleteError(
                f"Idle gate failed after waiting {wait_max_s}s; failing checks: {failing}",
                error_code="idle_gate_failed",
            )
        time.sleep(5.0)


def run_sampled_once(sampler_bin, cmd, cwd, env_overrides, stdout_path, stderr_path,
                     wait_for_idle, child_tmp, timeout_s=1800, *, require_normal_mid_run_pressure: bool = True):
    """Run one command once under strict idle gate + proctree-sampler. Never retries in place (H2)."""
    start_gate = wait_for_idle()
    monitor = SampleActivityMonitor(os.getpid(), start_gate["swap_used_bytes_start"])
    sample_json = Path(str(stdout_path) + ".sample.json")
    full_env = sanitized_child_env(env_overrides, isolated_tmpdir=child_tmp)

    monitor.start()
    try:
        proc = subprocess.run(
            [
                str(sampler_bin),
                "--interval-ms", "100",
                "--timeout-s", str(timeout_s),
                "--output", str(sample_json),
                "--stdout", str(stdout_path),
                "--stderr", str(stderr_path),
                "--cwd", str(cwd),
                "--",
                *cmd,
            ],
            env=full_env,
            timeout=timeout_s + 30,
        )
    except subprocess.TimeoutExpired as exc:
        monitor.stop()
        sample_json.unlink(missing_ok=True)
        raise BenchmarkIncompleteError(
            f"proctree-sampler exceeded outer timeout ({timeout_s + 30}s): {exc}",
            error_code="sampler_incomplete",
        ) from exc
    mon_res = monitor.stop()
    gate_record = finalize_idle_gate(start_gate, mon_res,
                                     require_normal_mid_run_pressure=require_normal_mid_run_pressure)
    if not gate_record["passed"]:
        sample_json.unlink(missing_ok=True)
        raise BenchmarkIncompleteError(
            f"Post-run idle gate failed (aborting to avoid primed retry): {gate_record}",
            error_code="post_build_gate_discarded",
        )
    if not sample_json.is_file():
        raise BenchmarkIncompleteError(
            f"Sampler failed to produce output JSON at {sample_json} (rc={proc.returncode})",
            error_code="sampler_incomplete",
        )
    sampler_data = json.loads(sample_json.read_text())
    if sampler_data.get("timed_out") or sampler_data.get("interrupted"):
        raise BenchmarkIncompleteError(
            f"Sample aborted by sampler (timed_out={sampler_data.get('timed_out')}, interrupted={sampler_data.get('interrupted')})",
            error_code="sampler_incomplete",
        )
    pressure = sampler_data.get("max_vm_pressure_level")
    if not valid_mid_run_pressure(pressure, require_normal_mid_run_pressure=require_normal_mid_run_pressure):
        raise BenchmarkIncompleteError(f"Sampler VM pressure failed gate: {pressure!r}", error_code="post_build_gate_discarded")
    return sampler_data, gate_record, proc.returncode


def alternating_orders(subjects, count):
    n = len(subjects)
    orders = []
    for i in range(count):
        shift = i % n
        orders.append(list(subjects[shift:] + subjects[:shift]))
    return orders


# MARK: - Micro-benchmarks (P1, P2, P3)

def _run_blocking_waitpid_with_watchdog(cmd, env, timeout_s=30.0):
    """M1/M4: Blocking waitpid with external Timer watchdog started/cancelled OUTSIDE the timed window."""
    timed_out = [False]
    proc_ref = [None]
    lock = threading.Lock()

    def _kill():
        with lock:
            timed_out[0] = True
            p = proc_ref[0]
        if p is not None:
            try:
                p.kill()
            except OSError:
                pass

    timer = threading.Timer(timeout_s, _kill)
    timer.daemon = True
    timer.start()
    try:
        t0 = time.monotonic_ns()
        proc = subprocess.Popen(cmd, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        with lock:
            proc_ref[0] = proc
            already_timed_out = timed_out[0]
        if already_timed_out:
            try:
                proc.kill()
            except OSError:
                pass
        rc = proc.wait()
        t1 = time.monotonic_ns()
    finally:
        timer.cancel()
    elapsed_ms = (t1 - t0) / 1e6
    if timed_out[0]:
        raise BenchmarkIncompleteError(
            f"P1 command timed out (>{timeout_s}s): {cmd}", error_code="sampler_incomplete"
        )
    if rc != 0:
        raise BenchmarkIncompleteError(
            f"P1 command exited {rc}: {cmd}", error_code="sampler_incomplete"
        )
    return elapsed_ms


def run_micro_benchmarks(sampler_bin, subjects, session_dir, wait_for_idle, child_tmp):
    """Run P1/P2/P3 in dedicated micro_A / micro_B roots (never polluting S1-S4 or s5_B roots)."""
    micro = {}

    # P1 (M1/M4): Interleaved 100 pairs with blocking waitpid timing + external timer watchdog + 5 sampled B peak runs
    for key in ("micro_A", "micro_B"):
        _run_blocking_waitpid_with_watchdog(
            [subjects[key]["bin"], "-p", "MicroP1", "run", "p1", "--", "/usr/bin/true"],
            sanitized_child_env(subjects[key]["env"], isolated_tmpdir=child_tmp),
            timeout_s=30.0,
        )
    p1_gate_start = wait_for_idle()
    mon = SampleActivityMonitor(os.getpid(), p1_gate_start["swap_used_bytes_start"])
    mon.start()
    batch_t0 = time.monotonic()
    retained_pairs = []
    interleaved_order = []
    for i in range(100):
        row = {}
        order = (("A", "micro_A"), ("B", "micro_B")) if i % 2 == 0 else (("B", "micro_B"), ("A", "micro_A"))
        interleaved_order.append([order[0][0], order[1][0]])
        for label, sk in order:
            env = sanitized_child_env(subjects[sk]["env"], isolated_tmpdir=child_tmp)
            row[f"{label}_ms"] = _run_blocking_waitpid_with_watchdog(
                [subjects[sk]["bin"], "-p", "MicroP1", "run", "p1", "--", "/usr/bin/true"],
                env,
                timeout_s=30.0,
            )
        retained_pairs.append(row)
    batch_duration_s = time.monotonic() - batch_t0
    p1_mon_res = mon.stop()
    p1_gate = finalize_idle_gate(p1_gate_start, p1_mon_res)
    if not p1_gate["passed"]:
        raise BenchmarkIncompleteError(
            f"P1 micro-benchmark idle gate failed: {p1_gate}",
            error_code="post_build_gate_discarded",
        )

    p1_peak_samples = []
    p1_peak_gates = []
    for k in range(P1_PEAK_SAMPLE_COUNT):
        p1_log = session_dir / f"p1-b-peak-{k}.log"
        p1_b_data, p1_b_gate, p1_b_rc = run_sampled_once(
            sampler_bin,
            [subjects["micro_B"]["bin"], "-p", "MicroP1", "run", "p1", "--", "/usr/bin/true"],
            session_dir, subjects["micro_B"]["env"], p1_log, p1_log, wait_for_idle, child_tmp,
        )
        if p1_b_rc != 0:
            raise BenchmarkIncompleteError(
                f"P1 B peak sample {k} exited {p1_b_rc}",
                error_code="sampler_incomplete",
            )
        p1_peak_samples.append(p1_b_data["wrapper_lifetime_max_footprint_mb"])
        p1_peak_gates.append(p1_b_gate)

    a_vals = [r["A_ms"] for r in retained_pairs]
    b_vals = [r["B_ms"] for r in retained_pairs]
    micro["p1_startup"] = {
        "runs": len(retained_pairs),
        "interleaved": True,
        "interleaved_order": interleaved_order,
        "batch_duration_s": batch_duration_s,
        "python_version": platform.python_version(),
        "wait_method": "blocking_waitpid_timer_watchdog",
        "pairs": retained_pairs,
        "A_p50_ms": statistics.median(a_vals),
        "A_min_ms": min(a_vals),
        "A_max_ms": max(a_vals),
        "B_p50_ms": statistics.median(b_vals),
        "B_min_ms": min(b_vals),
        "B_max_ms": max(b_vals),
        "B_wrapper_peak_mb": max(p1_peak_samples),
        "B_wrapper_peak_samples_mb": p1_peak_samples,
        "B_wrapper_peak_sample_count": P1_PEAK_SAMPLE_COUNT,
        "B_wrapper_peak_scope": f"max_of_{P1_PEAK_SAMPLE_COUNT}_sampled_launches",
        "idle_gate": p1_gate,
        "peak_idle_gate": p1_peak_gates[0],
        "peak_idle_gates": p1_peak_gates,
    }

    # P2 (M4): Separate stdout & stderr files in micro_B root so actual_payload_bytes == 1,073,741,824 is exact!
    gen_script = session_dir / "gen_1gib.py"
    gen_script.write_text(
        "import sys\n"
        "line = b'line: synthetic build output 0123456789abcdef0123456789abcdef\\n'\n"
        "chunk = (line * ((65536 // len(line)) + 2))[:65536]\n"
        "if len(chunk) != 65536:\n"
        "    sys.exit(2)\n"
        "total = 0\n"
        "for _ in range(16384):\n"
        "    sys.stdout.buffer.write(chunk)\n"
        "    total += len(chunk)\n"
        "sys.stdout.buffer.flush()\n"
        "if total != 1073741824:\n"
        "    sys.exit(3)\n"
    )
    p2_stdout = session_dir / "p2-1gib.stdout"
    p2_stderr = session_dir / "p2-1gib.stderr"
    try:
        p2_data, p2_gate, p2_rc = run_sampled_once(
            sampler_bin,
            [subjects["micro_B"]["bin"], "-p", "MicroP2", "run", "p2", "--", sys.executable, str(gen_script)],
            session_dir, subjects["micro_B"]["env"], p2_stdout, p2_stderr, wait_for_idle, child_tmp,
        )
        actual_payload_bytes = p2_stdout.stat().st_size if p2_stdout.is_file() else 0
    finally:
        p2_stdout.unlink(missing_ok=True)
    runs_dir = subjects["micro_B"]["root"] / "MicroP2" / "p2" / ".eyebuild-runs"
    capture_logs = list(runs_dir.glob("*.log*")) if runs_dir.is_dir() else []
    capture_active = any(f.stat().st_size > 0 for f in capture_logs)
    micro["p2_1gib_output"] = {
        "actual_payload_bytes": actual_payload_bytes,
        "capture_active": capture_active,
        "duration_s": p2_data["wrapper_wall_seconds"],
        "wrapper_peak_mb": p2_data["wrapper_lifetime_max_footprint_mb"],
        "exit_code": p2_rc,
        "idle_gate": p2_gate,
    }

    # P3 (M4): 60 s silent child in micro_B root — root-only wrapper CPU & wrapper peak!
    p3_log = session_dir / "p3-silent.log"
    p3_data, p3_gate, p3_rc = run_sampled_once(
        sampler_bin,
        [subjects["micro_B"]["bin"], "-p", "MicroP3", "run", "p3", "--", "/bin/sleep", "60"],
        session_dir, subjects["micro_B"]["env"], p3_log, p3_log, wait_for_idle, child_tmp,
    )
    micro["p3_silent_child"] = {
        "duration_s": p3_data["wrapper_wall_seconds"],
        "wrapper_cpu_s": p3_data["wrapper_total_cpu_seconds"],
        "tree_cpu_s": p3_data["sampler_total_cpu_seconds"],
        "wrapper_peak_mb": p3_data["wrapper_lifetime_max_footprint_mb"],
        "exit_code": p3_rc,
        "idle_gate": p3_gate,
    }
    return micro


# MARK: - Fixture Checkout, Commands, Edits & Verification

def setup_fixture_checkout(fixture, session_dir, runners_heart_path):
    base = session_dir / "checkouts" / fixture
    base.mkdir(parents=True, exist_ok=True)
    if fixture == "F1":
        commit = _run_out("git", "-C", str(REPO_ROOT), "rev-parse", "HEAD")
        src = base / "main"
        _run_out("git", "clone", "--quiet", "--local", "--shared", str(REPO_ROOT), str(src))
        _run_out("git", "-C", str(src), "checkout", "--quiet", "--detach", commit)
        return {"source": src, "commit": commit, "name": "xcode-badass-build"}
    if fixture == "F2":
        repo_commit = _run_out("git", "-C", str(REPO_ROOT), "rev-parse", "HEAD")
        src = base / "main"
        src.mkdir(parents=True, exist_ok=True)
        archive_tar = base / "weatherdesk.tar"
        subprocess.run(
            ["git", "-C", str(REPO_ROOT), "archive", "--format=tar", "-o", str(archive_tar), repo_commit, "Fixtures/WeatherDesk"],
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
        return {"source": src, "commit": f2_commit, "repo_commit": repo_commit, "name": "WeatherDesk"}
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


def weatherdesk_build_args(checkout_dir):
    # Both wrappers supply -derivedDataPath, which requires a scheme.
    return [
        "-project", str(checkout_dir / "WeatherDesk.xcodeproj"),
        "-scheme", "WeatherDesk", "-configuration", "Debug", "-sdk", "macosx",
        "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES", "build",
    ]


def fixture_build_command(fixture, subj_bin, purpose, checkout_dir):
    if fixture == "F1":
        return [subj_bin, "-p", "BenchF1", "swift", purpose, "--", "build", "-c", "debug", "--product", "xbb"]
    if fixture == "F2":
        return [
            subj_bin, "-p", "BenchF2", "xcodebuild", purpose, "--",
            *weatherdesk_build_args(checkout_dir),
        ]
    if fixture == "F3":
        return [
            subj_bin, "-p", "BenchF3", "xcodebuild", purpose, "--",
            "-project", str(checkout_dir / "RunnersHeart.xcodeproj"),
            "-scheme", "RunnersHeart", "-configuration", "Debug",
            "-destination", "generic/platform=iOS Simulator",
            "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES", "ENABLE_DEBUG_DYLIB=NO", "build",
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


def f3_comparisons(products, commit, subjects):
    return {f"{sk}_vs_A": verify_f3_pair(products["A"], products[sk], commit) for sk in subjects[1:]}


def execute_one_build(sampler_bin, fixture, subj_key, subj_cfg, purpose, checkout_dir,
                      log_path, wait_for_idle, child_tmp, marker_expected=None):
    project_name = f"Bench{fixture}"
    cache_dir = subj_cfg["root"] / ".cache"
    pools_dir = subj_cfg["root"] / ".pools"
    prev_run_id = latest_ledger_run_id(subj_cfg["root"])

    cmd = fixture_build_command(fixture, subj_cfg["bin"], purpose, checkout_dir)
    sdata, gate, rc = run_sampled_once(
        sampler_bin, cmd, checkout_dir, subj_cfg["env"], log_path, log_path,
        wait_for_idle, child_tmp,
    )

    after_cache_bytes = du_bytes(cache_dir)
    pools_bytes = du_bytes(pools_dir)
    purpose_dir = subj_cfg["root"] / project_name / purpose
    purpose_gb = du_gb(purpose_dir)

    ledger = read_bound_ledger_run(
        subj_cfg["root"], prev_run_id, project_name, purpose, sdata["root_pid"], rc
    )
    if subj_key == "B1" and fixture in ("F2", "F3") and "xcode-cas" in ledger["pools_used"] and after_cache_bytes <= 0:
        raise BenchmarkIncompleteError(
            f"{fixture} {purpose} B1 reported xcode-cas active but .cache size is 0 bytes"
        )
    log_codes = extract_log_warning_codes(
        log_path, expected_warnings=ledger["warnings"], expected_codes=ledger["warning_codes"]
    )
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
    largest = sdata.get("largest_process") or {}
    rec = {
        "ledger_run_id": ledger["id"],
        "root_pid": sdata["root_pid"],
        "wall_s": sdata["wrapper_wall_seconds"],
        "cpu_s": sdata["sampler_total_cpu_seconds"],
        "wait4_cpu_s": sdata["wait4_total_cpu_seconds"],
        "cpu_accounting_consistent": sdata["cpu_accounting_consistent"],
        "low_cpu_magnitude": sdata["low_cpu_magnitude"],
        "missed_proc_reads": sdata["missed_proc_reads"],
        "timed_out": sdata["timed_out"],
        "interrupted": sdata["interrupted"],
        "tree_peak_mb": sdata["tree_peak_footprint_mb"],
        "largest_process_mb": largest.get("peak_footprint_mb", 0.0),
        "largest_process_lifetime_max_mb": largest.get("lifetime_max_footprint_mb", 0.0),
        "wrapper_peak_mb": sdata["wrapper_lifetime_max_footprint_mb"],
        "wrapper_cpu_s": sdata["wrapper_total_cpu_seconds"],
        "purpose_disk_gb": purpose_gb,
        "pools_total_bytes": pools_bytes,
        "cache_bytes": after_cache_bytes,
        "pools_used": ledger["pools_used"],
        "lock_wait_ms": ledger["lock_wait_ms"],
        "max_vm_pressure_level": sdata["max_vm_pressure_level"],
        "start_monotonic_ns": sdata["spawn_start_monotonic_ns"],
        "end_monotonic_ns": sdata["exit_observed_monotonic_ns"],
        "idle_gate": gate,
        "correctness": correctness,
    }
    return rec, product_path


# MARK: - S5 Contended Runner in Fresh Dedicated Roots (H4, M3)

def run_contended_s5(sampler_bin, subjects, checkouts, fixtures_pair, pairs_count,
                     session_dir, wait_for_idle, child_tmp):
    """H4 & M3: Fresh dedicated s5_A/s5_B roots with retained symmetric F1+F2 warmups & barrier launch."""
    s5_map = {"A": subjects["s5_A"], "B": subjects["s5_B"]}
    s5_warmups = {"A": {}, "B": {}}
    for subj_key, subj_cfg in s5_map.items():
        for fix_name in fixtures_pair:
            w_rec, _ = execute_one_build(
                sampler_bin, fix_name, subj_key, subj_cfg, "warmup-s5", checkouts[fix_name]["source"],
                session_dir / f"s5-warmup-{fix_name}-{subj_key}.log", wait_for_idle, child_tmp,
            )
            if w_rec["correctness"]["exit_code"] != 0 or not w_rec["correctness"]["product_ok"]:
                raise BenchmarkIncompleteError(f"S5 warmup failed for {subj_key}/{fix_name}")
            s5_warmups[subj_key][fix_name] = {
                "ledger_run_id": w_rec["ledger_run_id"],
                "wall_s": w_rec["wall_s"],
                "exit_code": w_rec["correctness"]["exit_code"],
                "idle_gate": w_rec["idle_gate"],
                "correctness": w_rec["correctness"],
            }

    orders = alternating_orders(["A", "B"], pairs_count)
    pairs = []
    for idx, order in enumerate(orders):
        pair_samples = {}
        pair_products = {"A": {}, "B": {}}
        for subj_key in order:
            subj_cfg = s5_map[subj_key]
            start_gate = wait_for_idle()
            mon = SampleActivityMonitor(os.getpid(), start_gate["swap_used_bytes_start"])
            barrier = threading.Barrier(len(fixtures_pair))
            results_box = {}
            errors_box = {}

            def worker(seat_idx, fix_name):
                seat_name = f"s5seat{seat_idx}"
                purpose = f"s5-p{idx}-{seat_idx}"
                project_name = f"Bench{fix_name}"
                prev_id = latest_ledger_run_id(subj_cfg["root"])
                env = sanitized_child_env({**subj_cfg["env"], "EYEBUILD_SEAT": seat_name}, isolated_tmpdir=child_tmp)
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
                        timeout=1830,
                    )
                    sdata = json.loads(sample_json.read_text())
                    if sdata.get("timed_out") or sdata.get("interrupted"):
                        raise BenchmarkIncompleteError("S5 child timed out or interrupted")
                    ledger = read_bound_ledger_run(
                        subj_cfg["root"], prev_id, project_name, purpose, sdata["root_pid"], p.returncode
                    )
                    log_codes = extract_log_warning_codes(
                        log_p, expected_warnings=ledger["warnings"], expected_codes=ledger["warning_codes"]
                    )
                    prod_path = fixture_product_path(fix_name, subj_cfg["root"], purpose)
                    prod = inspect_product(prod_path, fix_name)
                    purpose_gb = du_gb(subj_cfg["root"] / project_name / purpose)
                    child_press = sdata.get("max_vm_pressure_level")
                    if not valid_mid_run_pressure(child_press, require_normal_mid_run_pressure=False):
                        raise BenchmarkIncompleteError(f"S5 {fix_name} invalid sampler VM pressure: {child_press!r}")
                    results_box[fix_name] = {
                        "sdata": sdata,
                        "prod_path": prod_path,
                        "record": {
                            "seat": seat_name,
                            "ledger_run_id": ledger["id"],
                            "root_pid": sdata["root_pid"],
                            "lock_wait_ms": ledger["lock_wait_ms"],
                            "wall_s": sdata["wrapper_wall_seconds"],
                            "cpu_s": sdata["sampler_total_cpu_seconds"],
                            "wait4_cpu_s": sdata["wait4_total_cpu_seconds"],
                            "cpu_accounting_consistent": sdata["cpu_accounting_consistent"],
                            "low_cpu_magnitude": sdata["low_cpu_magnitude"],
                            "missed_proc_reads": sdata["missed_proc_reads"],
                            "timed_out": sdata["timed_out"],
                            "interrupted": sdata["interrupted"],
                            "tree_peak_mb": sdata["tree_peak_footprint_mb"],
                            "wrapper_peak_mb": sdata["wrapper_lifetime_max_footprint_mb"],
                            "purpose_disk_gb": purpose_gb,
                            "vm_pressure_max": child_press,
                            "max_vm_pressure_level": child_press,
                            "start_monotonic_ns": sdata["spawn_start_monotonic_ns"],
                            "end_monotonic_ns": sdata["exit_observed_monotonic_ns"],
                            "pools_used": ledger["pools_used"],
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
                t.join(timeout=1860.0)
            if any(t.is_alive() for t in threads):
                mon.stop()
                raise BenchmarkIncompleteError(f"S5 {subj_key} pair {idx} worker thread exceeded join deadline")
            mon_res = mon.stop()
            gate_rec = finalize_idle_gate(start_gate, mon_res, require_normal_mid_run_pressure=False)
            if errors_box or not gate_rec["passed"]:
                raise BenchmarkIncompleteError(f"S5 {subj_key} pair {idx} invalid: errors={errors_box}, gate={gate_rec}")

            starts = [results_box[fn]["sdata"]["spawn_start_monotonic_ns"] for fn in fixtures_pair]
            exits = [results_box[fn]["sdata"]["exit_observed_monotonic_ns"] for fn in fixtures_pair]
            pair_wall_s = (max(exits) - min(starts)) / 1e9
            overlap_s = (min(exits) - max(starts)) / 1e9
            if overlap_s <= 0.0:
                raise BenchmarkIncompleteError(f"S5 {subj_key} pair {idx} did not overlap (overlap_s={overlap_s:.4f})")

            summed_mem = sum(results_box[fn]["sdata"]["tree_peak_footprint_mb"] for fn in fixtures_pair)
            max_wrapper = max(results_box[fn]["sdata"]["wrapper_lifetime_max_footprint_mb"] for fn in fixtures_pair)
            monitor_press_max = gate_rec["max_vm_pressure_level"]
            max_press = max(
                monitor_press_max,
                *(results_box[fn]["record"]["vm_pressure_max"] for fn in fixtures_pair),
            )
            gate_rec["max_vm_pressure_level"] = max_press
            for fn in fixtures_pair:
                pair_products[subj_key][fn] = results_box[fn]["prod_path"]
            pair_samples[subj_key] = {
                "pair_wall_s": pair_wall_s,
                "overlap_s": overlap_s,
                "summed_tree_peak_mb": summed_mem,
                "monitor_vm_pressure_max": monitor_press_max,
                "max_vm_pressure_level": max_press,
                "wrapper_peak_mb": max_wrapper,
                "idle_gate": gate_rec,
                "fixtures": {fn: results_box[fn]["record"] for fn in fixtures_pair},
            }

        row = {"pair_index": idx, "order": order, "samples": pair_samples}
        if "F3" in fixtures_pair:
            row["f3_comparisons"] = {
                "B_vs_A": verify_f3_pair(pair_products["A"]["F3"], pair_products["B"]["F3"], checkouts["F3"]["commit"])
            }
        pairs.append(row)
    return {"fixtures": list(fixtures_pair), "warmups": s5_warmups, "pairs": pairs}


# MARK: - Redaction for Publication (M7)

def _alias_f3_correctness(corr):
    if not isinstance(corr, dict):
        return
    sid = corr.get("signing_id")
    if isinstance(sid, str) and sid.strip():
        corr["signing_id"] = "com.anonymized.app3." + hashlib.sha256(sid.encode("utf-8")).hexdigest()[:12]
    tid = corr.get("team_id")
    if isinstance(tid, str) and tid.strip() and tid != "adhoc":
        corr["team_id"] = "TEAM-" + hashlib.sha256(tid.encode("utf-8")).hexdigest()[:8]


def redact_for_publication(payload):
    pub = json.loads(json.dumps(payload))
    pub.pop("private_provenance", None)
    for sk, sdata in pub.get("subjects", {}).items():
        sdata.pop("path", None)
        sdata.pop("xbb_path", None)
    if "F3" in pub.get("fixtures", {}):
        pub["fixtures"]["F3"]["name"] = "App3"
        pub["fixtures"]["F3"]["commit"] = "revision-A"
        pub["fixtures"]["F3"].pop("probe_commit", None)
    if "golden_parity" in pub and "command" in pub["golden_parity"]:
        pub["golden_parity"]["command"] = "bash Scripts/host-golden.sh <staged-B-eyebuild> <staged-A-eyebuild>"

    # M7: Deterministically alias F3 (App3) signing_id and team_id across all F3 records (preserving equality checks).
    f3_scens = pub.get("scenarios", {}).get("F3")
    if isinstance(f3_scens, dict):
        for record in f3_scens.get("warmups", {}).values():
            _alias_f3_correctness(record.get("correctness"))
        for scen_name, scen_obj in f3_scens.items():
            if not isinstance(scen_obj, dict):
                continue
            for pair in scen_obj.get("pairs", []):
                if isinstance(pair, dict) and isinstance(pair.get("samples"), dict):
                    for srec in pair["samples"].values():
                        if isinstance(srec, dict):
                            _alias_f3_correctness(srec.get("correctness"))
            cz = scen_obj.get("cold_zero_info")
            if isinstance(cz, dict):
                for srec in cz.values():
                    if isinstance(srec, dict):
                        _alias_f3_correctness(srec.get("correctness"))
            rebal = scen_obj.get("s2_rebalance")
            if isinstance(rebal, dict):
                for srec in rebal.values():
                    if isinstance(srec, dict):
                        _alias_f3_correctness(srec.get("correctness"))
    s5 = pub.get("contended_s5")
    if isinstance(s5, dict):
        warmups = s5.get("warmups")
        if isinstance(warmups, dict):
            for subj_w in warmups.values():
                if isinstance(subj_w, dict) and isinstance(subj_w.get("F3"), dict):
                    _alias_f3_correctness(subj_w["F3"].get("correctness"))
        for pair in s5.get("pairs", []):
            if isinstance(pair, dict) and isinstance(pair.get("samples"), dict):
                for srec in pair["samples"].values():
                    if isinstance(srec, dict) and isinstance(srec.get("fixtures"), dict):
                        f3_rec = srec["fixtures"].get("F3")
                        if isinstance(f3_rec, dict):
                            _alias_f3_correctness(f3_rec.get("correctness"))
    return pub


# MARK: - CLI Modes (--check-idle, --dry-run, Full Run)

def cmd_check_idle(args):
    # M1/M7: Run full protected-path & alias containment checks in --check-idle too.
    fs_target, _, _, _, _ = validate_all_cli_paths(args, require_existing_parent=False)
    gate = check_idle_start(fs_target, cli_idle_policy(args))
    if args.json:
        print(json.dumps(gate, indent=2))
    else:
        print(f"Idle Gate (§6.3): {'PASS' if gate['passed'] else 'FAIL'}")
        for name, info in gate["checks"].items():
            status = "PASS" if info["passed"] else "FAIL"
            print(f"  [{status}] {name}: value={info['value']} (req: {info['requirement']})")
        print(f"  [INFO] 7_a_s1_spread: evaluated per session (req: (max-min)/median <= {int(MAX_A_S1_SPREAD * 100)}%)")
    return 0 if gate["passed"] else 1


def _is_regular_executable(p):
    if p is None:
        return False
    try:
        st = os.stat(str(p))
    except OSError:
        return False
    return stat.S_ISREG(st.st_mode) and os.access(str(p), os.X_OK)


CORE_SCENARIOS = {"F1": ["S1"], "F2": ["S1"], "F3": ["S1", "S2"]}


def single_build_plan(args):
    if not args.targeted_core:
        return ["A", "B0", "B1"], {f: args.scenarios for f in args.fixtures}
    if (args.fixtures != list(CORE_SCENARIOS) or args.scenarios != ["S1", "S2", "S3", "S4", "S5"]
            or args.pairs != 6 or args.include_cold_zero):
        raise ValueError("--targeted-core requires the default selection, six pairs and no cold-zero")
    return ["A", "B"], CORE_SCENARIOS


def cmd_dry_run(args):
    policy = cli_idle_policy(args)
    scratch_base, output_path, private_out, sub_a_invoked, xbb_invoked = validate_all_cli_paths(
        args, require_existing_parent=False
    )
    cache_limit_gb = effective_cache_limit_gb(args.cache_limit_gb)
    f2_info = validate_f2_weatherdesk()
    f3_info = validate_f3_runners_heart(args.runners_heart)
    gate = check_idle_start(scratch_base, policy)
    f1_commit = _run_out("git", "-C", str(REPO_ROOT), "rev-parse", "HEAD")

    subjs_plan, plan_by_fixture = single_build_plan(args)
    orders = alternating_orders(subjs_plan, args.pairs)
    s5_orders = alternating_orders(["A", "B"], args.pairs)
    full_matrix = (not args.targeted_core and set(args.fixtures) == {"F1", "F2", "F3"}
                   and set(args.scenarios) == {"S1", "S2", "S3", "S4", "S5"})

    sub_a_exec = _is_regular_executable(sub_a_invoked)
    xbb_exec = _is_regular_executable(xbb_invoked)

    plan = {
        "mode": "dry-run",
        "idle_gate_policy": policy,
        "repo_commit": f1_commit,
        "full_qualifying_matrix": full_matrix,
        "qualification_matrix": {
            "S1_to_S4": {"fixtures": ["F1", "F2", "F3"], "subjects": ["A", "B0", "B1"]},
            "S5": {"fixtures": ["F1", "F2"], "subjects": ["A", "B"], "dedicated_roots": ["s5_A", "s5_B"]},
            "micro": {"dedicated_roots": ["micro_A", "micro_B"], "p1_peak_samples": P1_PEAK_SAMPLE_COUNT},
        },
        "effective_cache_limit_gb": cache_limit_gb,
        "sampler_source": str(SAMPLER_SOURCE),
        "sampler_exists": SAMPLER_SOURCE.is_file(),
        "golden_script": str(GOLDEN_SCRIPT),
        "golden_exists": GOLDEN_SCRIPT.is_file(),
        "subjects": {
            "A": {
                "path": str(sub_a_invoked) if sub_a_invoked else None,
                "executable": sub_a_exec,
                "sha256": sha256_file(sub_a_invoked) if sub_a_exec else None,
                "staging": "immutable chmod 0555 copy + pre/post sha256 verify",
            },
            "B0": {"xbb_path": str(xbb_invoked) if xbb_invoked else None, "executable": xbb_exec,
                   "env": {"XBB_GOVERNOR": "0", "XBB_CAS": "0"}},
            "B1": {"xbb_path": str(xbb_invoked) if xbb_invoked else None, "executable": xbb_exec,
                   "env": {"XBB_CAS": "1", "XBB_CACHE_LIMIT_GB": str(cache_limit_gb)}},
        },
        "fixtures": {
            "F1": {"name": "xcode-badass-build", "commit": f1_commit, "selected": "F1" in args.fixtures},
            "F2": {**f2_info, "selected": "F2" in args.fixtures},
            "F3": {**f3_info, "selected": "F3" in args.fixtures},
        },
        "scenarios": list(args.scenarios),
        "include_cold_zero": args.include_cold_zero,
        "pairs_per_scenario": args.pairs,
        "alternating_orders": orders,
        "s5_orders": s5_orders,
        "output_path": str(output_path),
        "private_out": str(private_out) if private_out else None,
        "overwrite": args.overwrite,
        "idle_gate_snapshot": {
            "passed": gate["passed"],
            "failing_checks": [k for k, v in gate["checks"].items() if not v["passed"]],
        },
    }
    if args.targeted_core:
        plan["collection_mode"] = "targeted_core"
        plan["scenarios"] = ["S1", "S2", "S5"]
        plan["qualification_matrix"]["S1_to_S4"] = {
            "scenarios_by_fixture": plan_by_fixture, "subjects": subjs_plan, "warmups_per_subject": 1,
        }
        plan["subjects"] = {
            "A": plan["subjects"]["A"],
            "B": {"xbb_path": str(xbb_invoked) if xbb_invoked else None, "executable": xbb_exec,
                  "env": {"EYEBUILD_QUIET": "1", "XBB_CACHE_LIMIT_GB": str(cache_limit_gb)}},
        }
    if args.json:
        print(json.dumps(plan, indent=2))
    else:
        print("bench-host.py --dry-run (no builds executed)")
        print(f"  repo_commit: {f1_commit[:12]}  full_matrix={full_matrix}  cache_limit_gb={plan['effective_cache_limit_gb']}")
        print(f"  subject A:   {sub_a_invoked} (executable={sub_a_exec})")
        print(f"  subject B:   {xbb_invoked} (executable={xbb_exec})")
        print(f"  F1:          SwiftPM debug --product xbb (selected={'F1' in args.fixtures})")
        print(f"  F2:          WeatherDesk scheme=WeatherDesk config=Debug sdk=macosx validated={f2_info['validated']} (selected={'F2' in args.fixtures})")
        print(f"  F3:          RunnersHeart available={f3_info['available']} (selected={'F3' in args.fixtures})")
        if args.targeted_core:
            print(f"  targeted_core: A vs B (default governor on, CAS off), one warmup each, {plan_by_fixture}, S5 F1+F2")
            print("  F2 S1 spread is diagnostic only. F1 and F3 require <=10%. G3 is unavailable.")
        print(f"  scenarios:   {', '.join(plan['scenarios'])} (pairs={args.pairs}, include_cold_zero={args.include_cold_zero})")
        print(f"  orders:      {orders}")
        print(f"  output:      {output_path} (overwrite={args.overwrite})")
        print(f"  idle_gate_policy: {json.dumps(policy)}")
        print(f"  idle_gate:   {'PASS' if gate['passed'] else 'FAIL'} (failing={plan['idle_gate_snapshot']['failing_checks']})")
    return 0


def _build_incomplete_stubs(started_at, error_code, private_detail=None, *, targeted_core=False):
    """M1/M7: Public incomplete JSON carries ONLY a fixed error_code (never raw paths or F3 identifiers)."""
    now_iso = datetime.datetime.now(datetime.timezone.utc).isoformat()
    public_stub = {
        "schema_version": 3,
        "started_at": started_at,
        "completed_at": now_iso,
        "status": "incomplete",
        "session_invalid": True,
        "error_code": error_code,
        "session_invalid_reason": error_code,
    }
    if targeted_core:
        public_stub["collection_mode"] = "targeted_core"
    private_stub = dict(public_stub)
    if private_detail is not None:
        private_stub["private_detail"] = private_detail
    return public_stub, private_stub


def _write_incomplete_stub(output_path, private_out, started_at, error_code, private_detail=None, *,
                           policy=None, targeted_core=False):
    public_stub, private_stub = _build_incomplete_stubs(
        started_at, error_code, private_detail=private_detail, targeted_core=targeted_core)
    if policy is not None:
        public_stub["idle_gate_policy"] = private_stub["idle_gate_policy"] = policy
    write_json_atomic(output_path, public_stub)
    if private_out is not None:
        write_json_atomic(private_out, private_stub, mode=0o600)


def _terminate_pgid(pgid, term_wait_s=1.0):
    """H5/M6: Terminate an arbitrary process group ID (SIGTERM -> poll -> SIGKILL until ProcessLookupError)."""
    if not isinstance(pgid, int) or pgid <= 1:
        return

    def _alive():
        try:
            os.killpg(pgid, 0)
            return True
        except ProcessLookupError:
            return False
        except PermissionError:
            return True

    if not _alive():
        return
    try:
        os.killpg(pgid, signal.SIGTERM)
    except OSError:
        pass
    deadline = time.monotonic() + term_wait_s
    while time.monotonic() < deadline and _alive():
        time.sleep(0.025)
    if _alive():
        try:
            os.killpg(pgid, signal.SIGKILL)
        except OSError:
            pass
        kill_end = time.monotonic() + 0.5
        while time.monotonic() < kill_end and _alive():
            time.sleep(0.02)


def _sweep_active_pgids(root_dir):
    """H5/M6: Outer sweep of any surviving active_pgids/* helper groups BEFORE deleting scratch."""
    base = Path(root_dir)
    if not base.is_dir():
        return
    for marker in list(base.rglob("active_pgids/*")):
        if not marker.is_file() or not marker.name.isdigit():
            continue
        pg = int(marker.name)
        _terminate_pgid(pg, term_wait_s=1.0)
        try:
            os.killpg(pg, 0)
        except ProcessLookupError:
            marker.unlink(missing_ok=True)
        except OSError:
            pass


def _terminate_process_group(proc, term_wait_s=2.0):
    """H5/M6: Terminate and reap an entire process group, escalating SIGKILL if ANY group member survives."""
    if proc is None:
        return
    _terminate_pgid(proc.pid, term_wait_s=term_wait_s)
    try:
        proc.communicate(timeout=2)
    except Exception:
        try:
            proc.wait(timeout=1)
        except Exception:
            pass


def cmd_run(args):
    started_at = datetime.datetime.now(datetime.timezone.utc).isoformat()
    # H5/H7/M1: Validate output destinations (requiring existing parent dir), leaf symlinks, protected parents,
    # single canonical invoked_path for inputs, and inode/case aliases FIRST!
    scratch_base, output_path, private_out, sub_a_invoked, xbb_invoked = validate_all_cli_paths(
        args, require_existing_parent=True
    )

    # H5/H7: Immediately reserve fresh paths with O_CREAT|O_EXCL (or invalidate pre-existing outputs under
    # --overwrite) BEFORE checking --cache-limit-gb, --pairs, executables, or idle gates so any later
    # preflight error can NEVER leave a stale PASS artifact behind and concurrent runs cannot race!
    init_pub, init_priv = _build_incomplete_stubs(
        started_at, "benchmark_incomplete", private_detail="run initialized; did not complete",
        targeted_core=args.targeted_core,
    )
    if args.overwrite:
        write_json_atomic(output_path, init_pub)
        if private_out is not None:
            write_json_atomic(private_out, init_priv, mode=0o600)
    else:
        reserve_fresh_output_atomic(output_path, "--output", init_pub, mode=0o644)
        if private_out is not None:
            try:
                reserve_fresh_output_atomic(private_out, "--private-out", init_priv, mode=0o600)
            except Exception:
                output_path.unlink(missing_ok=True)
                raise

    try:
        policy = cli_idle_policy(args)
        cache_limit_gb = effective_cache_limit_gb(args.cache_limit_gb)
        subjs_list, plan_by_fixture = single_build_plan(args)
        if args.pairs < 6:
            raise RuntimeError(f"--pairs must be >= 6 per §6.4 (got {args.pairs})")
        if not _is_regular_executable(sub_a_invoked):
            raise RuntimeError(f"Subject A not an executable regular file: {sub_a_invoked or args.subject_a}")
        if not _is_regular_executable(xbb_invoked):
            raise RuntimeError(f"Subject B (xbb) not an executable regular file: {xbb_invoked or args.xbb}")
    except Exception as exc:
        _write_incomplete_stub(output_path, private_out, started_at, "invalid_arguments",
                               private_detail=str(exc), targeted_core=args.targeted_core)
        raise

    def wait_for_idle():
        return wait_for_idle_or_fail(scratch_base, args.idle_wait_max, policy)

    try:
        wait_for_idle()
    except BenchmarkIncompleteError as exc:
        _write_incomplete_stub(output_path, private_out, started_at, exc.error_code, private_detail=str(exc),
                               policy=policy, targeted_core=args.targeted_core)
        raise

    scratch_base.mkdir(parents=True, exist_ok=True)
    session_dir = Path(tempfile.mkdtemp(prefix="xbb-bench-host-", dir=scratch_base))
    child_tmp = session_dir / "child-tmp"
    child_tmp.mkdir(parents=True, exist_ok=True)
    golden_tmp_parent = session_dir / "golden-tmp"
    golden_tmp_parent.mkdir(parents=True, exist_ok=True)
    active_worktrees = []

    def cleanup_worktrees():
        remaining = []
        for repo_dir, wt_path in list(active_worktrees):
            res = subprocess.run(
                ["git", "-C", str(repo_dir), "worktree", "remove", "--force", str(wt_path)],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            if wt_path.exists():
                shutil.rmtree(wt_path, ignore_errors=True)
            subprocess.run(["git", "-C", str(repo_dir), "worktree", "prune"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if res.returncode != 0 and wt_path.exists():
                print(f"WARN: failed to remove worktree {wt_path}: {res.stderr.strip()}", file=sys.stderr)
                remaining.append((repo_dir, wt_path))
        active_worktrees[:] = remaining

    def on_term(signum, _frame):
        cleanup_worktrees()
        raise KeyboardInterrupt(f"Received signal {signum}")

    prev_sigterm = signal.signal(signal.SIGTERM, on_term)
    prev_sigint = signal.signal(signal.SIGINT, on_term)

    try:
        sampler_bin = compile_sampler(session_dir)
        subjects = stage_subjects(session_dir, sub_a_invoked, xbb_invoked, cache_limit_gb)

        # H5/H7/M6: Strict cutover golden parity run in its own session with XBB_GOLDEN_TMP_PARENT inside
        # session_dir + guaranteed finally PGID cleanup & active_pgids sweep BEFORE scratch removal.
        receipt_path = session_dir / "golden-receipt.json"
        golden_proc = subprocess.Popen(
            ["/bin/bash", str(GOLDEN_SCRIPT), "--json-receipt", str(receipt_path),
             "--max-loadavg-1m", str(policy["max_start_loadavg_1m"]),
             subjects["micro_B"]["bin"], subjects["micro_A"]["bin"]],
            env=sanitized_child_env(
                {"XBB_GOLDEN_TMP_PARENT": str(golden_tmp_parent)},
                isolated_tmpdir=child_tmp,
            ),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            start_new_session=True,
        )
        try:
            golden_proc.communicate(timeout=300)
        except subprocess.TimeoutExpired as exc:
            _terminate_process_group(golden_proc, term_wait_s=2.0)
            _sweep_active_pgids(golden_tmp_parent)
            raise BenchmarkIncompleteError(
                f"host-golden.sh timed out (>300s): {exc}", error_code="golden_incomplete"
            ) from exc
        finally:
            _terminate_process_group(golden_proc, term_wait_s=2.0)
            _sweep_active_pgids(golden_tmp_parent)

        if not receipt_path.is_file():
            raise BenchmarkIncompleteError(
                f"host-golden.sh (rc={golden_proc.returncode}) exited without writing structured receipt at {receipt_path}",
                error_code="golden_incomplete",
            )
        try:
            golden_rec = json.loads(receipt_path.read_text())
        except Exception as exc:
            raise BenchmarkIncompleteError(
                f"Malformed host-golden.sh receipt JSON: {exc}", error_code="golden_incomplete"
            ) from exc

        if type(golden_rec.get("exit_code")) is not int or golden_rec["exit_code"] != golden_proc.returncode:
            raise BenchmarkIncompleteError(
                f"host-golden.sh receipt exit_code={golden_rec.get('exit_code')!r} != subprocess rc={golden_proc.returncode}",
                error_code="golden_incomplete",
            )
        if golden_rec.get("candidate_sha256") != subjects["sha_b_before"]:
            raise BenchmarkIncompleteError(
                f"host-golden.sh receipt candidate_sha256 ({golden_rec.get('candidate_sha256')}) != staged B ({subjects['sha_b_before']})",
                error_code="golden_incomplete",
            )
        if golden_rec.get("reference_sha256") != subjects["sha_a_before"]:
            raise BenchmarkIncompleteError(
                f"host-golden.sh receipt reference_sha256 ({golden_rec.get('reference_sha256')}) != staged A ({subjects['sha_a_before']})",
                error_code="golden_incomplete",
            )
        golden_rec["command"] = (f"bash Scripts/host-golden.sh --max-loadavg-1m {policy['max_start_loadavg_1m']} "
                                 f"{subjects['micro_B']['bin']} {subjects['micro_A']['bin']}")

        # H5: Stop early with exit 1 ONLY on explicit strict parity/latency failure; treat infra_error/busy_host as exit 2.
        is_strict_c4_fail = (
            golden_rec.get("strict_mode") is True
            and golden_rec.get("allow_busy_host") is False
            and golden_rec.get("busy_host") is False
            and golden_rec.get("exit_code") == 1
            and golden_rec.get("passed") is False
            and golden_rec.get("failure_kind") in ("parity_fail", "latency_fail")
        )
        if is_strict_c4_fail:
            fail_payload = {
                **({"collection_mode": "targeted_core"} if args.targeted_core else {}),
                "idle_gate_policy": policy,
                "schema_version": 3,
                "started_at": started_at,
                "completed_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                "golden_parity": golden_rec,
            }
            if private_out is not None:
                write_json_atomic(private_out, fail_payload, mode=0o600)
            write_json_atomic(output_path, redact_for_publication(fail_payload))
            print(f"Strict host-golden.sh failed ({golden_rec['failure_kind']}); stopped early -> {output_path}", file=sys.stderr)
            return 1
        if not golden_rec.get("qualifies_cutover") or golden_rec.get("failure_kind") != "pass":
            raise BenchmarkIncompleteError(
                f"host-golden.sh did not qualify for cutover: {golden_rec}",
                error_code="golden_incomplete",
            )

        micro = run_micro_benchmarks(sampler_bin, subjects, session_dir, wait_for_idle, child_tmp)

        selected_fixtures = list(args.fixtures)
        checkouts = {f: setup_fixture_checkout(f, session_dir, args.runners_heart) for f in selected_fixtures}
        if args.targeted_core:
            # Same sanitized defaults as S5 B, with a separate root for single builds.
            default_b = subjects["s5_B"]
            root = session_dir / "roots" / "B"
            root.mkdir()
            subjects["B"] = {**default_b, "root": root,
                             "env": {**default_b["env"], "EYEBUILD_ROOT": str(root)}}
        orders = alternating_orders(subjs_list, args.pairs)

        scenarios_out = {}
        session_invalid = False
        session_invalid_reasons = []

        for fix in selected_fixtures:
            scenarios_out[fix] = {}
            selected_scenarios = plan_by_fixture[fix]
            co = checkouts[fix]
            f_dir = co["source"]

            # H2: Optional isolated cold-zero per fixture & subject
            cold_zero_info = None
            if args.include_cold_zero and "S1" in selected_scenarios:
                cold_zero_info = {}
                for sk in subjs_list:
                    cz_root = session_dir / "cold-zero-roots" / fix / sk
                    cz_root.mkdir(parents=True, exist_ok=True)
                    cz_cfg = {**subjects[sk], "root": cz_root, "env": {**subjects[sk]["env"], "EYEBUILD_ROOT": str(cz_root)}}
                    rec, _ = execute_one_build(
                        sampler_bin, fix, sk, cz_cfg, "s1-cold-zero", f_dir,
                        session_dir / f"{fix}-cold-zero-{sk}.log", wait_for_idle, child_tmp,
                    )
                    cold_zero_info[sk] = rec

            # Checked warm-up per subject; capture B1 after_warmup_bytes right after warm-up (M5)
            warmups, warmup_products = {}, {}
            b1_warmup_cache_bytes = 0
            for sk in subjs_list:
                w_rec, product = execute_one_build(
                    sampler_bin, fix, sk, subjects[sk], "warmup-s1", f_dir,
                    session_dir / f"{fix}-warmup-{sk}.log", wait_for_idle, child_tmp,
                )
                if w_rec["correctness"]["exit_code"] != 0 or not w_rec["correctness"]["product_ok"]:
                    raise BenchmarkIncompleteError(f"{fix} warmup failed for {sk}")
                if args.targeted_core:
                    warmups[sk] = w_rec
                    warmup_products[sk] = product
                if sk == "B1":
                    b1_warmup_cache_bytes = w_rec["cache_bytes"]

            if args.targeted_core:
                scenarios_out[fix]["warmups"] = warmups
                if fix == "F3":
                    scenarios_out[fix]["warmup_verifier"] = verify_f3_pair(
                        warmup_products["A"], warmup_products["B"], co["commit"])
            else:
                b1_cache_after_warmup = du_bytes(subjects["B1"]["root"] / ".cache")
                b1_max_cache_bytes = max(b1_cache_after_warmup, b1_warmup_cache_bytes)

            # S1: cold w/ warm pools (H2: never retry on post-build discard -> exit 2)
            s1_purposes = {}
            if "S1" in selected_scenarios:
                s1_pairs = []
                for idx, order in enumerate(orders):
                    ps = {}
                    prods = {}
                    for sk in order:
                        purpose = f"s1-p{idx}"
                        rec, prod = execute_one_build(
                            sampler_bin, fix, sk, subjects[sk], purpose, f_dir,
                            session_dir / f"{fix}-s1-{idx}-{sk}.log", wait_for_idle, child_tmp,
                        )
                        if sk == "B1":
                            b1_max_cache_bytes = max(b1_max_cache_bytes, rec["cache_bytes"])
                        ps[sk] = rec
                        prods[sk] = prod
                        s1_purposes[sk] = purpose
                    row = {"pair_index": idx, "order": order, "samples": ps}
                    if fix == "F3":
                        row["f3_comparisons"] = f3_comparisons(prods, co["commit"], subjs_list)
                    s1_pairs.append(row)
                a_walls = [p["samples"]["A"]["wall_s"] for p in s1_pairs]
                a_med = statistics.median(a_walls)
                a_spread = (max(a_walls) - min(a_walls)) / a_med if a_med > 0 else float("inf")
                if a_spread > MAX_A_S1_SPREAD and not (args.targeted_core and fix == "F2"):
                    session_invalid = True
                    session_invalid_reasons.append(f"{fix}.S1 A spread {a_spread * 100:.2f}% > 10%")
                scenarios_out[fix]["S1"] = {"pairs": s1_pairs, "a_s1_spread": a_spread, "cold_zero_info": cold_zero_info}

            # S2: 1-file incremental + verified odd-S2 revert rebuild before S3 (H2, M5)
            if "S2" in selected_scenarios:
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
                        rec, prod = execute_one_build(
                            sampler_bin, fix, sk, subjects[sk], purpose, f_dir,
                            session_dir / f"{fix}-s2-{idx}-{sk}.log", wait_for_idle, child_tmp,
                            marker_expected=edited,
                        )
                        if sk == "B1":
                            b1_max_cache_bytes = max(b1_max_cache_bytes, rec["cache_bytes"])
                        ps[sk] = rec
                        prods[sk] = prod
                    row = {"pair_index": idx, "order": order, "samples": ps}
                    if fix == "F3":
                        row["f3_comparisons"] = f3_comparisons(prods, active_commit, subjs_list)
                    s2_pairs.append(row)
                if last_edited:
                    apply_s2_state(fix, co, False)
                    s2_rebalance = {}
                    for sk in subjs_list:
                        purpose = s1_purposes.get(sk, "warmup-s1")
                        r_rec, _ = execute_one_build(
                            sampler_bin, fix, sk, subjects[sk], purpose, f_dir,
                            session_dir / f"{fix}-s2-rebalance-{sk}.log", wait_for_idle, child_tmp,
                            marker_expected=False,
                        )
                        if sk == "B1":
                            b1_max_cache_bytes = max(b1_max_cache_bytes, r_rec["cache_bytes"])
                        c = r_rec["correctness"]
                        if c["exit_code"] != 0 or not c["product_ok"] or c.get("marker_present") is not False:
                            raise BenchmarkIncompleteError(
                                f"{fix} odd-S2 revert verification failed for {sk}: {c}",
                                error_code="rebalance_failed",
                            )
                        s2_rebalance[sk] = {
                            "ledger_run_id": r_rec["ledger_run_id"],
                            "wall_s": r_rec["wall_s"],
                            "cache_bytes": r_rec["cache_bytes"],
                            "pools_used": r_rec["pools_used"],
                            "idle_gate": r_rec["idle_gate"],
                            "correctness": c,
                        }
                else:
                    s2_rebalance = None
                scenarios_out[fix]["S2"] = {
                    "pairs": s2_pairs,
                    "s2_rebalance": s2_rebalance,
                }

            # S3: true no-op on verified reverted+built baseline
            if "S3" in selected_scenarios:
                s3_pairs = []
                for idx, order in enumerate(orders):
                    ps = {}
                    prods = {}
                    for sk in order:
                        purpose = s1_purposes.get(sk, "warmup-s1")
                        rec, prod = execute_one_build(
                            sampler_bin, fix, sk, subjects[sk], purpose, f_dir,
                            session_dir / f"{fix}-s3-{idx}-{sk}.log", wait_for_idle, child_tmp,
                        )
                        if sk == "B1":
                            b1_max_cache_bytes = max(b1_max_cache_bytes, rec["cache_bytes"])
                        ps[sk] = rec
                        prods[sk] = prod
                    row = {"pair_index": idx, "order": order, "samples": ps}
                    if fix == "F3":
                        row["f3_comparisons"] = f3_comparisons(prods, co["commit"], subjs_list)
                    s3_pairs.append(row)
                scenarios_out[fix]["S3"] = {"pairs": s3_pairs}

            # S4: fresh worktree registered BEFORE git worktree add (Low); abort on post-build discard (H2)
            if "S4" in selected_scenarios:
                s4_pairs = []
                for idx, order in enumerate(orders):
                    wt_path = session_dir / "worktrees" / f"{fix}-wt-{idx}"
                    ps = {}
                    prods = {}
                    wt_path.parent.mkdir(parents=True, exist_ok=True)
                    active_worktrees.append((f_dir, wt_path))
                    try:
                        _run_out("git", "-C", str(f_dir), "worktree", "add", "--quiet", "--detach", str(wt_path), co["commit"])
                        if fix == "F3":
                            (wt_path / ".tools").symlink_to(co["repo"] / ".tools", target_is_directory=True)
                        for sk in order:
                            rec, prod = execute_one_build(
                                sampler_bin, fix, sk, subjects[sk], f"s4-wt{idx}", wt_path,
                                session_dir / f"{fix}-s4-{idx}-{sk}.log", wait_for_idle, child_tmp,
                            )
                            if sk == "B1":
                                b1_max_cache_bytes = max(b1_max_cache_bytes, rec["cache_bytes"])
                            ps[sk] = rec
                            prods[sk] = prod
                        row = {"pair_index": idx, "order": order, "samples": ps}
                        if fix == "F3":
                            row["f3_comparisons"] = f3_comparisons(prods, co["commit"], subjs_list)
                        s4_pairs.append(row)
                    finally:
                        cleanup_worktrees()
                scenarios_out[fix]["S4"] = {"pairs": s4_pairs}

            if args.targeted_core:
                continue  # No B1 cache qualification in the A/B subset.
            b1_cache_after_s4 = du_bytes(subjects["B1"]["root"] / ".cache")
            b1_max_cache_bytes = max(b1_max_cache_bytes, b1_cache_after_s4)
            scenarios_out[fix]["cache_after_warmup_bytes"] = b1_cache_after_warmup
            scenarios_out[fix]["cache_after_s4_bytes"] = b1_cache_after_s4
            scenarios_out[fix]["max_observed_cache_bytes"] = b1_max_cache_bytes

        # H1/H4: Always select specifically ("F1", "F2") for S5 regardless of --fixtures CLI order.
        s5_out = {}
        if "S5" in args.scenarios and len(selected_fixtures) >= 2:
            if "F1" in selected_fixtures and "F2" in selected_fixtures:
                s5_fixtures_pair = ["F1", "F2"]
            else:
                s5_fixtures_pair = selected_fixtures[:2]
            s5_out = run_contended_s5(
                sampler_bin, subjects, checkouts, s5_fixtures_pair,
                args.pairs, session_dir, wait_for_idle, child_tmp,
            )

        sha_a_after, sha_b_after = verify_staged_digests_after(subjects)
        completed_at = datetime.datetime.now(datetime.timezone.utc).isoformat()
        cap_str = str(cache_limit_gb)

        private_payload = {
            "idle_gate_policy": policy,
            "schema_version": 3,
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
                "A": {"path": str(sub_a_invoked), "sha256": subjects["sha_a_before"], "sha256_after": sha_a_after,
                      "env": {"EYEBUILD_QUIET": "1"}},
                "B0": {"xbb_path": str(xbb_invoked), "sha256": subjects["sha_b_before"], "sha256_after": sha_b_after,
                       "env": {"EYEBUILD_QUIET": "1", "XBB_GOVERNOR": "0", "XBB_CAS": "0"}},
                "B1": {"xbb_path": str(xbb_invoked), "sha256": subjects["sha_b_before"], "sha256_after": sha_b_after,
                       "env": {"EYEBUILD_QUIET": "1", "XBB_CAS": "1", "XBB_CACHE_LIMIT_GB": cap_str}},
                "B": {"xbb_path": str(xbb_invoked), "sha256": subjects["sha_b_before"], "sha256_after": sha_b_after,
                      "env": {"EYEBUILD_QUIET": "1", "XBB_CACHE_LIMIT_GB": cap_str}},
            },
            "fixtures": {
                f: {
                    "name": checkouts[f]["name"],
                    "commit": checkouts[f]["commit"],
                    **({"probe_commit": checkouts[f]["probe_commit"]} if "probe_commit" in checkouts[f] else {}),
                    **({"repo_commit": checkouts[f]["repo_commit"]} if "repo_commit" in checkouts[f] else {}),
                }
                for f in selected_fixtures
            },
            "private_provenance": {
                "session_dir": str(session_dir),
                "runners_heart_repo": str(args.runners_heart),
            },
            "cache_limit_gb": cache_limit_gb,
            "golden_parity": golden_rec,
            "micro": micro,
            "scenarios": scenarios_out,
            "contended_s5": s5_out,
        }

        if args.targeted_core:
            private_payload["collection_mode"] = "targeted_core"
            private_payload["subjects"] = {sk: private_payload["subjects"][sk] for sk in subjs_list}
        if private_out is not None:
            write_json_atomic(private_out, private_payload, mode=0o600)
            print(f"Wrote private reproducible record (0600) to {private_out}")

        write_json_atomic(output_path, redact_for_publication(private_payload))
        print(f"Wrote publication benchmark results to {output_path}")
        if session_invalid:
            print(f"Session invalid: {'; '.join(session_invalid_reasons)}", file=sys.stderr)
            return 2
        return 0
    except BenchmarkIncompleteError as exc:
        _write_incomplete_stub(output_path, private_out, started_at, exc.error_code, private_detail=str(exc),
                               policy=policy, targeted_core=args.targeted_core)
        raise
    except Exception as exc:
        _write_incomplete_stub(output_path, private_out, started_at, "benchmark_incomplete", private_detail=str(exc),
                               policy=policy, targeted_core=args.targeted_core)
        raise
    finally:
        signal.signal(signal.SIGTERM, prev_sigterm)
        signal.signal(signal.SIGINT, prev_sigint)
        _sweep_active_pgids(golden_tmp_parent)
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
    parser.add_argument("--targeted-core", action="store_true",
                        help="Default B vs A, six pairs of F1/F2/F3 S1, F3 S2 and F1+F2 S5, plus strict golden and micro. No G3.")
    parser.add_argument("--subject-a", type=str, default=str(DEFAULT_SUBJECT_A), help="Path to reference eyebuild (A)")
    parser.add_argument("--xbb", type=str, default=str(DEFAULT_XBB), help="Path to candidate xbb binary (B0/B1/B)")
    parser.add_argument("--fixtures", nargs="+", choices=("F1", "F2", "F3"), default=["F1", "F2", "F3"],
                        help="Fixtures to benchmark (default: full F1 F2 F3 qualifying matrix)")
    parser.add_argument("--scenarios", nargs="+", choices=("S1", "S2", "S3", "S4", "S5"),
                        default=["S1", "S2", "S3", "S4", "S5"])
    parser.add_argument("--pairs", type=int, default=6, help="Measured pairs per scenario (minimum 6)")
    parser.add_argument("--cache-limit-gb", type=int, default=None,
                        help=f"Optional integer GiB cap (1..{MAX_CACHE_LIMIT_GB}, overrides XBB_CACHE_LIMIT_GB)")
    parser.add_argument("--include-cold-zero", action="store_true", help="Record extra isolated cold-zero S1 info sample")
    parser.add_argument("--runners-heart", type=Path, default=DEFAULT_RUNNERS_HEART, help="Path to RunnersHeart repo for F3")
    parser.add_argument("--volume", type=Path, default=DEFAULT_BUILD_VOLUME, help="Legacy alias; free space checks --scratch-base")
    parser.add_argument("--scratch-base", type=Path, default=DEFAULT_SCRATCH_BASE, help="Base dir for temporary private roots")
    parser.add_argument("--max-start-loadavg", default=DEFAULT_MAX_START_LOADAVG_1M, metavar="LIMIT",
                        help="Require one-minute load below LIMIT at sample start and golden (2.0–5.0, default 2.0)")
    parser.add_argument("--max-start-swap-pct", type=float, default=DEFAULT_MAX_START_SWAP_PCT,
                        help="Maximum starting swap as a percentage of RAM (10.0–75.0, default 10.0). "
                             "Higher limits record an owner-authorized override. Growth stays capped at 256 MiB.")
    parser.add_argument("--idle-wait-max", type=int, default=0, help="Max seconds to wait for idle gate before refusing")
    parser.add_argument("--output", "--out", dest="output", type=str,
                        default=str(DEFAULT_OUTPUT_DIR / f"host-bench-{ts}.json"),
                        help="Output redacted publication JSON path under Benchmarks/Host/")
    parser.add_argument("--private-out", "--private-output", dest="private_out", type=str, default=None,
                        help="Optional distinct path for 0600 unredacted reproducible JSON record")
    parser.add_argument("--overwrite", action="store_true",
                        help="Allow overwriting pre-existing --output/--private-out (writes an INCOMPLETE stub before running)")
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
    except BenchmarkIncompleteError as exc:
        print(f"bench-host incomplete (exit 2): {exc}", file=sys.stderr)
        sys.exit(2)
    except Exception as exc:
        print(f"bench-host error: {exc}", file=sys.stderr)
        sys.exit(1)
