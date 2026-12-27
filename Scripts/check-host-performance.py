#!/usr/bin/env python3
"""Evaluate host benchmark evidence (eyebuild A vs xbb B0/B1/B) per architecture §6.5.

Qualification matrix (scenario-specific per architecture §6.1-§6.5):
  - S1-S4: fixtures {F1, F2, F3} x subjects {A, B0, B1}, >= 6 alternating pairs each
  - S5:    contended two-fixture pairing {F1, F2} x subjects {A, B}, >= 6 alternating pairs

Targeted core requires --targeted-core on the CLI and collection_mode=targeted_core in the data.
It requires exactly six A/B pairs on F1-F3 S1, F3 S2 and F1+F2 S5.
F2 S1 spread is diagnostic only.
A targeted PASS covers C1-C4, P1-P3 and P7. It cannot qualify the full matrix or G3.

Full-matrix exit codes:
  0  PASS (complete matrix, C1-C4 pass, no B0 vs A regressions, P1-P7 claims met)
  1  FAIL (C1-C4 correctness, including strict golden parity_fail), REGRESSION (B0 vs A),
     or TARGET_NOT_MET (P1-P7 miss)
  2  INCOMPLETE (partial matrix, skipped/busy/diagnostic golden, missing/invalid gate/ledger/
     metadata/monitor/cache/S5-reconciliation record, timed_out/interrupted sample, <6 pairs,
     non-alternating order, A S1 spread >10%, or malformed JSON)
"""

import argparse
import copy
from functools import partial
import json
import math
from pathlib import Path
import re
import statistics
import subprocess
import sys

REQUIRED_FIXTURES = ("F1", "F2", "F3")
REQUIRED_S5_FIXTURES = ("F1", "F2")
CORE_SCENARIOS = {"F1": ("S1",), "F2": ("S1",), "F3": ("S1", "S2")}
CORE_SUBJECTS = ("A", "B")
REQUIRED_SCENARIOS = ("S1", "S2", "S3", "S4")
REQUIRED_SUBJECTS_S1_S4 = ("A", "B0", "B1")
REQUIRED_SUBJECTS_S5 = ("A", "B")
MIN_PAIRS = 6
MIN_LEADS_PER_SUBJECT = 2
MIN_P1_PEAK_SAMPLES = 5
MAX_CACHE_LIMIT_GB = 1048576
DEFAULT_MAX_START_SWAP_PCT = 10.0
DEFAULT_MAX_START_LOADAVG_1M = 2.0
MAX_SWAP_GROWTH_BYTES = 256 * 1024**2
EXACT_P2_BYTES = 1073741824
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
REQUIRED_PRODUCT_STRINGS = ("signing_id", "team_id", "entitlements_sha256")
VALID_GOLDEN_FAILURE_KINDS = frozenset({
    "pass", "diag_busy_pass", "busy_host", "parity_fail", "latency_fail", "infra_error",
})
VALID_PRESSURE_LEVELS = frozenset({1, 2, 4})


class IncompleteEvidence(Exception):
    pass


def require_complete(condition, detail):
    if not condition:
        raise IncompleteEvidence(detail)


def is_exact_int(val):
    return type(val) is int


def is_exact_bool(val):
    return isinstance(val, bool)


def finite_num(val, allow_zero=False, allow_negative=False):
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        return False
    try:
        f = float(val)
    except OverflowError:
        return False
    if not math.isfinite(f):
        return False
    if allow_negative:
        return True
    return f >= 0.0 if allow_zero else f > 0.0


def is_nonempty_str(val):
    return isinstance(val, str) and len(val.strip()) > 0


def validate_idle_gate_policy(data):
    if "idle_gate_policy" not in data:
        return {"max_start_swap_pct": DEFAULT_MAX_START_SWAP_PCT,
                "max_start_loadavg_1m": DEFAULT_MAX_START_LOADAVG_1M}
    policy = data["idle_gate_policy"]
    require_complete(isinstance(policy, dict), "idle_gate_policy must be an object")
    limit = policy.get("max_start_swap_pct")
    require_complete(finite_num(limit) and DEFAULT_MAX_START_SWAP_PCT <= limit <= 75.0,
                     "idle_gate_policy.max_start_swap_pct must be finite and in [10.0, 75.0]")
    growth = policy.get("max_swap_growth_bytes", MAX_SWAP_GROWTH_BYTES)
    require_complete(is_exact_int(growth) and growth == MAX_SWAP_GROWTH_BYTES,
                     "idle_gate_policy.max_swap_growth_bytes must be integer 268435456")
    if "owner_authorized_dormant_swap_override" in policy:
        require_complete(policy["owner_authorized_dormant_swap_override"] is (limit > DEFAULT_MAX_START_SWAP_PCT),
                         "idle_gate_policy override flag disagrees with max_start_swap_pct")
    load_limit = policy.get("max_start_loadavg_1m", DEFAULT_MAX_START_LOADAVG_1M)
    require_complete(finite_num(load_limit) and DEFAULT_MAX_START_LOADAVG_1M <= load_limit <= 5.0,
                     "idle_gate_policy.max_start_loadavg_1m must be finite and in [2.0, 5.0]")
    if "load_override_authorized" in policy:
        require_complete(policy["load_override_authorized"] is (load_limit > DEFAULT_MAX_START_LOADAVG_1M),
                         "idle_gate_policy load_override_authorized disagrees with max_start_loadavg_1m")
    return {"max_start_swap_pct": float(limit), "max_start_loadavg_1m": float(load_limit)}


def validate_pressure_peaks(record, context, *, require_normal_mid_run_pressure: bool = True):
    allowed = (1,) if require_normal_mid_run_pressure else VALID_PRESSURE_LEVELS
    for field in ("max_vm_pressure_level", "vm_pressure_max"):
        if field in record:
            level = record[field]
            require_complete(is_exact_int(level) and level in allowed,
                             f"{context}: invalid {field}={level!r}, expected {sorted(allowed)}")


def validate_idle_gate(gate, context, duration_s=None, min_effective_duration_s=None,
                       *, policy_max_start_swap_pct=DEFAULT_MAX_START_SWAP_PCT,
                       policy_load_limit=DEFAULT_MAX_START_LOADAVG_1M,
                       require_normal_mid_run_pressure: bool = True, require_telemetry=False):
    """Strict §6.3 idle-gate validation for ALL scenarios including S5 (no end-pressure waiver)."""
    require_complete(isinstance(gate, dict), f"{context}: missing idle_gate record")
    required_keys = (
        "passed",
        "external_build_activity",
        "vm_pressure_start",
        "vm_pressure_end",
        "loadavg_1m",
        "thermal_state",
        "ac_power",
        "low_power_mode",
        "swap_used_pct_start",
        "swap_growth_mb",
        "free_space_gib",
        "probe_count",
        "max_probe_gap_s",
        "elapsed_s",
        "monitor_clean_shutdown",
    )
    if require_telemetry:
        required_keys += ("max_vm_pressure_level", "swap_growth_bytes")
    for k in required_keys:
        require_complete(k in gate, f"{context}: idle_gate missing field '{k}'")
    require_complete(gate["passed"] is True, f"{context}: idle_gate did not pass")
    require_complete(gate["external_build_activity"] == "noMatch",
                     f"{context}: external_build_activity={gate['external_build_activity']!r} != 'noMatch'")
    require_complete(is_exact_int(gate["vm_pressure_start"]) and gate["vm_pressure_start"] == 1,
                     f"{context}: vm_pressure_start={gate['vm_pressure_start']!r} != 1")
    require_complete(is_exact_int(gate["vm_pressure_end"]) and gate["vm_pressure_end"] == 1,
                     f"{context}: vm_pressure_end={gate['vm_pressure_end']!r} != 1")
    validate_pressure_peaks(gate, context, require_normal_mid_run_pressure=require_normal_mid_run_pressure)
    recorded_limit = gate.get("max_start_loadavg_1m", policy_load_limit)
    require_complete(finite_num(recorded_limit) and recorded_limit == policy_load_limit,
                     f"{context}: max_start_loadavg_1m disagrees with policy {policy_load_limit}")
    load = gate["loadavg_1m"]
    require_complete(finite_num(load, allow_zero=True) and load < policy_load_limit,
                     f"{context}: loadavg_1m={load} must be below {policy_load_limit}")
    if "loadavg_1m_start" in gate:
        require_complete(finite_num(gate["loadavg_1m_start"], allow_zero=True) and gate["loadavg_1m_start"] == load,
                         f"{context}: loadavg_1m_start disagrees with loadavg_1m")
    require_complete(gate["thermal_state"] == "nominal",
                     f"{context}: thermal_state={gate['thermal_state']!r} != 'nominal'")
    require_complete(gate["ac_power"] is True, f"{context}: ac_power is not True")
    require_complete(gate["low_power_mode"] is False, f"{context}: low_power_mode is not False")
    limit = gate.get("max_start_swap_pct", policy_max_start_swap_pct)
    require_complete(finite_num(limit) and limit == policy_max_start_swap_pct,
                     f"{context}: max_start_swap_pct disagrees with policy {policy_max_start_swap_pct}")
    start_pct = gate["swap_used_pct_start"]
    require_complete(finite_num(start_pct, allow_zero=True) and start_pct <= policy_max_start_swap_pct,
                     f"{context}: invalid swap_used_pct_start={start_pct}, limit {policy_max_start_swap_pct}%")
    growth_mb = gate["swap_growth_mb"]
    require_complete(finite_num(growth_mb, allow_zero=True) and growth_mb <= MAX_SWAP_GROWTH_BYTES / 1024**2,
                     f"{context}: invalid swap_growth_mb={growth_mb}, limit 256 MiB")
    if "swap_growth_bytes" in gate:
        growth_bytes = gate["swap_growth_bytes"]
        require_complete(is_exact_int(growth_bytes) and 0 <= growth_bytes <= MAX_SWAP_GROWTH_BYTES
                         and growth_bytes == growth_mb * 1024**2,
                         f"{context}: swap_growth_bytes exceeds 256 MiB or disagrees with swap_growth_mb")
    require_complete(finite_num(gate["free_space_gib"], allow_zero=True) and float(gate["free_space_gib"]) >= 40.0,
                     f"{context}: free_space_gib={gate['free_space_gib']} < 40 GiB")
    require_complete(gate["monitor_clean_shutdown"] is True,
                     f"{context}: monitor_clean_shutdown is not True")
    require_complete(is_exact_int(gate["probe_count"]) and gate["probe_count"] >= 0,
                     f"{context}: invalid probe_count={gate['probe_count']!r}")
    require_complete(finite_num(gate["max_probe_gap_s"], allow_zero=True),
                     f"{context}: invalid max_probe_gap_s={gate['max_probe_gap_s']!r}")
    require_complete(finite_num(gate["elapsed_s"], allow_zero=True),
                     f"{context}: invalid elapsed_s={gate['elapsed_s']!r}")

    elapsed_s = float(gate["elapsed_s"])
    max_gap_s = float(gate["max_probe_gap_s"])
    eff_duration = elapsed_s
    if duration_s is not None and finite_num(duration_s, allow_zero=True):
        dur_f = float(duration_s)
        require_complete(
            elapsed_s >= 0.95 * dur_f - 0.1,
            f"{context}: monitor elapsed_s={elapsed_s:.3f}s < 0.95 * duration_s={dur_f:.3f}s",
        )
        eff_duration = max(eff_duration, dur_f)
    if min_effective_duration_s is not None and finite_num(min_effective_duration_s, allow_zero=True):
        eff_duration = max(eff_duration, float(min_effective_duration_s))

    # M1/M4: Exact mathematical partition bound — (probe_count + 1) gaps partition elapsed_s.
    max_possible_span = (gate["probe_count"] + 1) * max_gap_s + 0.05
    require_complete(
        elapsed_s <= max_possible_span,
        f"{context}: impossible monitor coverage (elapsed_s={elapsed_s:.3f}s > (probe_count+1)*max_probe_gap_s+0.05={max_possible_span:.3f}s)",
    )
    if eff_duration >= 2.0:
        require_complete(gate["probe_count"] >= 1,
                         f"{context}: effective duration {eff_duration:.2f}s >= 2.0s requires probe_count >= 1")
        require_complete(max_gap_s <= 3.0,
                         f"{context}: max_probe_gap_s={max_gap_s} > 3.0s")


def validate_macho_slices(slices, context, is_f3=False):
    require_complete(isinstance(slices, dict) and len(slices) > 0,
                     f"{context}: macho_slices must be non-empty arch-indexed object")
    for arch, meta in slices.items():
        require_complete(is_nonempty_str(arch) and isinstance(meta, dict),
                         f"{context}: invalid macho_slices entry for arch {arch!r}")
        for field in ("platform", "minos", "sdk"):
            require_complete(is_nonempty_str(meta.get(field)),
                             f"{context}: macho_slices[{arch!r}] missing non-empty '{field}'")
    if is_f3:
        require_complete("arm64" in slices, f"{context}: F3 macho_slices missing required 'arm64' arch")


def validate_correctness_record(rec, context, is_s2=False, is_f3=False):
    require_complete(isinstance(rec, dict), f"{context}: missing correctness record")
    for k in ("exit_code", "errors", "warnings", "warning_codes", "product_ok", "codesign_ok"):
        require_complete(k in rec, f"{context}: correctness missing '{k}'")
    require_complete(is_exact_int(rec["exit_code"]), f"{context}: non-integer exit_code")
    require_complete(is_exact_int(rec["errors"]) and rec["errors"] >= 0, f"{context}: invalid errors count")
    require_complete(is_exact_int(rec["warnings"]) and rec["warnings"] >= 0, f"{context}: invalid warnings count")
    codes = rec["warning_codes"]
    require_complete(isinstance(codes, list) and all(isinstance(c, str) for c in codes),
                     f"{context}: warning_codes must be list of strings")
    require_complete(is_exact_bool(rec["product_ok"]), f"{context}: product_ok must be bool")
    require_complete(is_exact_bool(rec["codesign_ok"]), f"{context}: codesign_ok must be bool")
    if rec["exit_code"] == 0:
        for pk in REQUIRED_PRODUCT_STRINGS:
            require_complete(is_nonempty_str(rec.get(pk)),
                             f"{context}: correctness missing non-empty '{pk}'")
        require_complete(rec.get("team_id") != "not set",
                         f"{context}: literal team_id='not set' without explicit adhoc/unsigned classification")
        validate_macho_slices(rec.get("macho_slices"), context, is_f3=is_f3)
    if is_s2:
        require_complete(is_exact_bool(rec.get("marker_expected")),
                         f"{context}: S2 correctness missing boolean marker_expected")
        require_complete(is_exact_bool(rec.get("marker_present")),
                         f"{context}: S2 correctness missing boolean marker_present")


def validate_order(pairs, expected_subjects, context):
    require_complete(isinstance(pairs, list) and len(pairs) >= MIN_PAIRS,
                     f"{context}: need at least {MIN_PAIRS} measured pairs, got {len(pairs) if isinstance(pairs, list) else 0}")
    lead_counts = {s: 0 for s in expected_subjects}
    seen_ids = set()
    prev_lead = None
    for idx, pair in enumerate(pairs):
        require_complete(isinstance(pair, dict), f"{context}[{idx}]: pair must be object")
        pid = pair.get("pair_index")
        require_complete(is_exact_int(pid) and pid not in seen_ids,
                         f"{context}[{idx}]: missing or duplicate pair_index {pid!r}")
        seen_ids.add(pid)
        order = pair.get("order")
        require_complete(
            isinstance(order, list)
            and all(isinstance(x, str) for x in order)
            and len(order) == len(expected_subjects)
            and set(order) == set(expected_subjects),
            f"{context}[{idx}]: invalid order {order!r} for subjects {expected_subjects}",
        )
        lead = order[0]
        if prev_lead is not None:
            require_complete(lead != prev_lead,
                             f"{context}[{idx}]: non-alternating consecutive lead '{lead}'")
        prev_lead = lead
        lead_counts[lead] += 1
    for subj, cnt in lead_counts.items():
        require_complete(cnt >= MIN_LEADS_PER_SUBJECT,
                         f"{context}: subject '{subj}' led only {cnt} times (need >= {MIN_LEADS_PER_SUBJECT})")


def median_ratio(b_vals, a_vals):
    med_a = statistics.median(a_vals)
    med_b = statistics.median(b_vals)
    require_complete(med_a > 0, f"zero or negative baseline median ({med_a})")
    ratio = med_b / med_a
    return {
        "a_median": med_a,
        "a_min": min(a_vals),
        "a_max": max(a_vals),
        "b_median": med_b,
        "b_min": min(b_vals),
        "b_max": max(b_vals),
        "ratio": ratio,
        "n": len(a_vals),
    }


def validate_subjects_and_fixtures(data, cache_limit_gb, *, core):
    subjects = data.get("subjects")
    require_complete(isinstance(subjects, dict), "subjects must be object")
    if core:
        require_complete(set(subjects) == set(CORE_SUBJECTS), "targeted_core requires exactly A and B")
    for sk in (CORE_SUBJECTS if core else ("A", "B0", "B1", "B")):
        s = subjects.get(sk)
        require_complete(isinstance(s, dict), f"subjects.{sk} missing")
        digest = s.get("sha256")
        digest_after = s.get("sha256_after")
        require_complete(isinstance(digest, str) and bool(SHA256_RE.match(digest)),
                         f"subjects.{sk}.sha256 must be 64-char lowercase hex")
        require_complete(isinstance(digest_after, str) and digest_after == digest,
                         f"subjects.{sk}.sha256_after missing or mutated during benchmark")
        require_complete(isinstance(s.get("env"), dict), f"subjects.{sk}.env missing")

    b_env = subjects["B"]["env"]
    b_sha = subjects["B"]["sha256"]
    if core:
        require_complete(subjects["A"]["env"] == {"EYEBUILD_QUIET": "1"}
                         and b_env == {"EYEBUILD_QUIET": "1", "XBB_CACHE_LIMIT_GB": str(cache_limit_gb)},
                         "targeted_core requires default A and B environments")
    else:
        require_complete(subjects["B1"]["sha256"] == b_sha and subjects["B0"]["sha256"] == b_sha,
                         "B0, B1, and B must reference the identical xbb binary SHA-256")

        b0_env = subjects["B0"]["env"]
        b1_env = subjects["B1"]["env"]
        require_complete(b0_env.get("XBB_GOVERNOR") == "0" and b0_env.get("XBB_CAS") == "0",
                         "subjects.B0.env must set XBB_GOVERNOR='0' and XBB_CAS='0'")
        require_complete(b1_env.get("XBB_CAS") == "1",
                         "subjects.B1.env must set XBB_CAS='1'")
        require_complete(b1_env.get("XBB_CACHE_LIMIT_GB") == str(cache_limit_gb),
                         f"subjects.B1.env.XBB_CACHE_LIMIT_GB must match cache_limit_gb ({cache_limit_gb})")
    require_complete(b_env.get("XBB_CACHE_LIMIT_GB") == str(cache_limit_gb),
                     f"subjects.B.env.XBB_CACHE_LIMIT_GB must match cache_limit_gb ({cache_limit_gb})")
    require_complete("XBB_GOVERNOR" not in b_env and "XBB_CAS" not in b_env,
                     "subjects.B.env must keep default governor/CAS (neither XBB_GOVERNOR nor XBB_CAS overridden)")

    fixtures_meta = data.get("fixtures")
    require_complete(isinstance(fixtures_meta, dict) and set(fixtures_meta.keys()) == set(REQUIRED_FIXTURES),
                     f"fixtures metadata must contain exact keys {REQUIRED_FIXTURES}")
    for fname in REQUIRED_FIXTURES:
        fmeta = fixtures_meta[fname]
        require_complete(isinstance(fmeta, dict) and is_nonempty_str(fmeta.get("commit")),
                         f"fixtures.{fname} missing commit")

    if data.get("session_invalid") is True:
        raise IncompleteEvidence(f"session marked invalid: {data.get('session_invalid_reason', 'unspecified')}")
    require_complete(is_exact_bool(data.get("session_invalid", False)),
                     "session_invalid must be boolean")
    return subjects["A"]["sha256"], b_sha


def _diagnostic_ratios(scenarios):
    diag = {}
    if not isinstance(scenarios, dict):
        return diag
    for fixture, fdata in scenarios.items():
        if not isinstance(fdata, dict):
            continue
        diag[fixture] = {}
        for scen, sdata in fdata.items():
            if not isinstance(sdata, dict) or not isinstance(sdata.get("pairs"), list) or not sdata["pairs"]:
                continue
            pairs = [p for p in sdata["pairs"] if isinstance(p, dict) and isinstance(p.get("samples"), dict)]
            if not pairs:
                continue
            entry = {}
            for cand in ("B0", "B1"):
                a_w = [float(p["samples"]["A"]["wall_s"]) for p in pairs
                       if "A" in p["samples"] and cand in p["samples"]
                       and isinstance(p["samples"]["A"], dict) and isinstance(p["samples"][cand], dict)
                       and finite_num(p["samples"]["A"].get("wall_s")) and finite_num(p["samples"][cand].get("wall_s"))]
                b_w = [float(p["samples"][cand]["wall_s"]) for p in pairs
                       if "A" in p["samples"] and cand in p["samples"]
                       and isinstance(p["samples"]["A"], dict) and isinstance(p["samples"][cand], dict)
                       and finite_num(p["samples"]["A"].get("wall_s")) and finite_num(p["samples"][cand].get("wall_s"))]
                if a_w and b_w:
                    entry[f"{cand}_over_A_wall"] = statistics.median(b_w) / statistics.median(a_w)
            if entry:
                diag[fixture][scen] = entry
    return diag


def validate_sampler_flags(s, ctx, cpu_warnings):
    require_complete(is_exact_bool(s.get("timed_out")) and s["timed_out"] is False,
                     f"{ctx}: sample timed_out={s.get('timed_out')!r} (invalid)")
    require_complete(is_exact_bool(s.get("interrupted")) and s["interrupted"] is False,
                     f"{ctx}: sample interrupted={s.get('interrupted')!r} (invalid)")
    require_complete(is_exact_int(s.get("missed_proc_reads")) and s["missed_proc_reads"] >= 0,
                     f"{ctx}: missing/invalid missed_proc_reads")
    require_complete(is_exact_bool(s.get("cpu_accounting_consistent")),
                     f"{ctx}: missing boolean cpu_accounting_consistent")
    require_complete(is_exact_bool(s.get("low_cpu_magnitude")),
                     f"{ctx}: missing boolean low_cpu_magnitude")
    # M2: Recompute cpu_accounting_consistent and low_cpu_magnitude directly from (cpu_s, wait4_cpu_s).
    c_s = float(s["cpu_s"])
    w_s = float(s["wait4_cpu_s"])
    denom = max(c_s, w_s)
    derived_low = (c_s < 0.05 and w_s < 0.05)
    derived_rel = abs(c_s - w_s) / denom if denom > 1e-9 else 0.0
    derived_consistent = (denom <= 1e-9) or (derived_rel <= 0.10)
    require_complete(
        s["cpu_accounting_consistent"] is derived_consistent,
        f"{ctx}: stored cpu_accounting_consistent={s['cpu_accounting_consistent']} disagrees with derived={derived_consistent} "
        f"(cpu_s={c_s:.4f}s, wait4_cpu_s={w_s:.4f}s, rel_diff={derived_rel:.4f})",
    )
    require_complete(
        s["low_cpu_magnitude"] is derived_low,
        f"{ctx}: stored low_cpu_magnitude={s['low_cpu_magnitude']} disagrees with derived={derived_low} "
        f"(cpu_s={c_s:.4f}s, wait4_cpu_s={w_s:.4f}s)",
    )
    if not derived_consistent:
        tag = " (low_cpu_magnitude)" if derived_low else ""
        cpu_warnings.append(
            f"{ctx}: sampler CPU={c_s:.4f}s vs wait4={w_s:.4f}s ({derived_rel * 100:.1f}% >10% diff){tag}"
        )


def product_identity(record, key):
    value = record.get(key)
    if key == "signing_id" and record.get("team_id") == "adhoc" and isinstance(value, str):
        # The 40 hex digits encode the four-byte "UUID" tag and the 16-byte LC_UUID.
        match = re.fullmatch(r"(.+)-55554944[0-9a-fA-F]{32}", value)
        if match:
            return match.group(1)
    return value


def evaluate(data):
    require_complete(isinstance(data, dict), "top-level JSON must be an object")

    mode = data.get("collection_mode", "full_matrix")
    require_complete(mode in ("full_matrix", "targeted_core"), "unknown collection_mode")
    core = mode == "targeted_core"
    subjects = CORE_SUBJECTS if core else REQUIRED_SUBJECTS_S1_S4
    required = CORE_SCENARIOS if core else {f: REQUIRED_SCENARIOS for f in REQUIRED_FIXTURES}
    policy = validate_idle_gate_policy(data)
    if core:
        policy = {**policy, "collection_mode": mode}
    load_limit = policy["max_start_loadavg_1m"]
    check_gate = partial(validate_idle_gate, policy_max_start_swap_pct=policy["max_start_swap_pct"],
                         policy_load_limit=load_limit, require_telemetry=core)

    # Support golden_parity (v3) or golden (alias) and validate C4 strict parity failure FIRST (H5).
    golden = data.get("golden_parity", data.get("golden"))
    require_complete(isinstance(golden, dict), "missing golden_parity record")
    golden_limit = golden.get("max_loadavg_1m", load_limit)
    require_complete(finite_num(golden_limit) and golden_limit == load_limit,
                     "golden_parity.max_loadavg_1m disagrees with policy")
    if "load_override_authorized" in golden:
        require_complete(golden["load_override_authorized"] is (load_limit > DEFAULT_MAX_START_LOADAVG_1M),
                         "golden_parity.load_override_authorized disagrees with policy")
    for gk in ("ran", "strict_mode", "allow_busy_host", "busy_host", "passed", "qualifies_cutover"):
        require_complete(is_exact_bool(golden.get(gk)), f"golden_parity.{gk} must be boolean")
    require_complete(is_exact_int(golden.get("exit_code")), "golden_parity.exit_code must be integer")
    require_complete(
        isinstance(golden.get("failure_kind"), str) and golden["failure_kind"] in VALID_GOLDEN_FAILURE_KINDS,
        f"golden_parity.failure_kind={golden.get('failure_kind')!r} not in {sorted(VALID_GOLDEN_FAILURE_KINDS)}",
    )
    require_complete(isinstance(golden.get("candidate_sha256"), str)
                     and bool(SHA256_RE.match(golden["candidate_sha256"])),
                     "golden_parity.candidate_sha256 must be 64-char lowercase hex")
    require_complete(isinstance(golden.get("reference_sha256"), str)
                     and bool(SHA256_RE.match(golden["reference_sha256"])),
                     "golden_parity.reference_sha256 must be 64-char lowercase hex")

    # H5: Classify ONLY explicit strict parity/latency failures as C4 FAIL (exit 1);
    # infra_error, busy_host, diag_busy_pass remain INCOMPLETE (exit 2).
    is_strict_c4_fail = (
        golden["ran"] is True
        and golden["strict_mode"] is True
        and golden["allow_busy_host"] is False
        and golden["busy_host"] is False
        and golden["passed"] is False
        and golden["exit_code"] == 1
        and golden["failure_kind"] in ("parity_fail", "latency_fail")
    )
    if is_strict_c4_fail:
        return {
            **policy,
            "verdict": "FAIL",
            "exit_code": 1,
            "correctness": {
                "passed": False,
                "failures": [{
                    "check": "C4",
                    "detail": (f"strict host-golden.sh failed: failure_kind={golden['failure_kind']} "
                               f"exit={golden['exit_code']} passed={golden['passed']}"),
                }],
            },
            "performance": None,
            "cpu_crosscheck_warnings": [],
            "g3_cas_gate": {"passed": False, "status": "fail", "reason": "C4 strict golden failure"},
        }

    # Any non-qualifying golden (skipped, busy host, infra_error, diagnostic --allow-busy-host, exit 2) -> INCOMPLETE (exit 2)
    require_complete(
        golden["ran"] is True
        and golden["strict_mode"] is True
        and golden["allow_busy_host"] is False
        and golden["busy_host"] is False
        and golden["passed"] is True
        and golden["exit_code"] == 0
        and golden["qualifies_cutover"] is True
        and golden["failure_kind"] == "pass",
        f"golden parity did not qualify for cutover (failure_kind={golden['failure_kind']}, "
        f"qualifies_cutover={golden['qualifies_cutover']}, busy_host={golden['busy_host']}, "
        f"allow_busy_host={golden['allow_busy_host']}, exit={golden['exit_code']})",
    )

    for section in ("subjects", "fixtures", "scenarios", "micro", "contended_s5"):
        require_complete(section in data, f"missing top-level section '{section}'")

    cache_limit_gb = data.get("cache_limit_gb")
    require_complete(is_exact_int(cache_limit_gb) and 1 <= cache_limit_gb <= MAX_CACHE_LIMIT_GB,
                     f"cache_limit_gb must be integer in 1..{MAX_CACHE_LIMIT_GB}, got {cache_limit_gb!r}")

    a_sha, b_sha = validate_subjects_and_fixtures(data, cache_limit_gb, core=core)
    require_complete(golden["candidate_sha256"] == b_sha,
                     f"golden_parity.candidate_sha256 ({golden['candidate_sha256']}) != subjects B sha256 ({b_sha})")
    require_complete(golden["reference_sha256"] == a_sha,
                     f"golden_parity.reference_sha256 ({golden['reference_sha256']}) != subjects A sha256 ({a_sha})")

    scenarios = data["scenarios"]
    require_complete(isinstance(scenarios, dict) and len(scenarios) > 0, "scenarios must be non-empty object")

    # Check the selected matrix before calculating any performance metrics.
    if core:
        require_complete(set(scenarios) == set(required), "targeted_core fixture set mismatch")
    partial_reasons = []
    missing_fixtures = [f for f in REQUIRED_FIXTURES if f not in scenarios]
    if missing_fixtures:
        partial_reasons.append(f"missing required fixture(s): {', '.join(missing_fixtures)}")
    for fixture in REQUIRED_FIXTURES:
        if fixture not in scenarios:
            continue
        fdata = scenarios[fixture]
        if not isinstance(fdata, dict):
            partial_reasons.append(f"{fixture} is not an object")
            continue
        if core:
            keys = set(required[fixture]) | {"warmups"}
            if fixture == "F3":
                keys.add("warmup_verifier")
            require_complete(set(fdata) == keys, f"{fixture}: expected targeted_core scenarios and warmups")
        for scen in required[fixture]:
            if scen not in fdata or not isinstance(fdata[scen], dict):
                partial_reasons.append(f"{fixture}.{scen} missing")
                continue
            pairs = fdata[scen].get("pairs")
            if not isinstance(pairs, list) or len(pairs) < MIN_PAIRS:
                partial_reasons.append(f"{fixture}.{scen} has fewer than {MIN_PAIRS} pairs")
                continue
            for idx, pair in enumerate(pairs):
                if not isinstance(pair, dict) or not isinstance(pair.get("samples"), dict):
                    partial_reasons.append(f"{fixture}.{scen}[{idx}] malformed pair/samples")
                    break
                missing_subjs = [s for s in subjects if s not in pair["samples"]]
                if missing_subjs:
                    partial_reasons.append(f"{fixture}.{scen}[{idx}] missing subject(s): {', '.join(missing_subjs)}")
                    break

    if partial_reasons:
        return {
            **policy,
            "verdict": "INCOMPLETE",
            "exit_code": 2,
            "reason": "; ".join(partial_reasons),
            "diagnostic_ratios": _diagnostic_ratios(scenarios),
            "g3_cas_gate": {"passed": False, "status": "incomplete", "reason": "partial matrix cannot authorize G3"},
        }

    # Micro-benchmarks (P1, P2, P3)
    micro = data["micro"]
    require_complete(isinstance(micro, dict), "micro section must be object")
    for mkey in ("p1_startup", "p2_1gib_output", "p3_silent_child"):
        require_complete(isinstance(micro.get(mkey), dict), f"micro.{mkey} missing")

    p1_m = micro["p1_startup"]
    require_complete(finite_num(p1_m.get("batch_duration_s")),
                     "micro.p1_startup requires positive batch_duration_s")
    require_complete(is_nonempty_str(p1_m.get("wait_method")),
                     "micro.p1_startup requires non-empty wait_method")
    require_complete(is_nonempty_str(p1_m.get("python_version")),
                     "micro.p1_startup requires non-empty python_version")
    p1_pairs = p1_m.get("pairs")
    require_complete(isinstance(p1_pairs, list) and len(p1_pairs) >= 100,
                     "micro.p1_startup requires >= 100 retained interleaved pairs")
    p1_order = p1_m.get("interleaved_order")
    require_complete(isinstance(p1_order, list) and len(p1_order) == len(p1_pairs),
                     "micro.p1_startup requires interleaved_order matching pairs length")
    p1_leads = {"A": 0, "B": 0}
    prev_p1_lead = None
    for i, ord_pair in enumerate(p1_order):
        require_complete(ord_pair in (["A", "B"], ["B", "A"]),
                         f"micro.p1_startup.interleaved_order[{i}] invalid: {ord_pair!r}")
        if prev_p1_lead is not None:
            require_complete(ord_pair[0] != prev_p1_lead,
                             f"micro.p1_startup.interleaved_order[{i}] not alternating")
        prev_p1_lead = ord_pair[0]
        p1_leads[ord_pair[0]] += 1
    require_complete(p1_leads["A"] >= len(p1_pairs) // 2 and p1_leads["B"] >= len(p1_pairs) // 2,
                     f"micro.p1_startup.interleaved_order unbalanced: {p1_leads}")

    p1_a_vals, p1_b_vals = [], []
    for i, pr in enumerate(p1_pairs):
        require_complete(isinstance(pr, dict) and finite_num(pr.get("A_ms")) and finite_num(pr.get("B_ms")),
                         f"micro.p1_startup.pairs[{i}] invalid")
        p1_a_vals.append(float(pr["A_ms"]))
        p1_b_vals.append(float(pr["B_ms"]))
    # M1/M4: Batch duration must respect the serial lower bound of the 100 retained A+B timings,
    # and probe requirements use max(batch_duration_s, elapsed_s, serial_sum_s).
    serial_sum_s = sum((a + b) / 1000.0 for a, b in zip(p1_a_vals, p1_b_vals))
    require_complete(
        float(p1_m["batch_duration_s"]) >= 0.95 * serial_sum_s,
        f"micro.p1_startup.batch_duration_s={p1_m['batch_duration_s']:.3f}s < 0.95 * serial_sum={serial_sum_s:.3f}s",
    )
    check_gate(
        p1_m.get("idle_gate"), "micro.p1_startup",
        duration_s=p1_m["batch_duration_s"], min_effective_duration_s=serial_sum_s,
    )
    p1_a_med = statistics.median(p1_a_vals)
    p1_b_med = statistics.median(p1_b_vals)
    require_complete(finite_num(p1_m.get("A_p50_ms")) and abs(float(p1_m["A_p50_ms"]) - p1_a_med) <= 0.05,
                     "micro.p1_startup.A_p50_ms disagrees with retained pairs")
    require_complete(finite_num(p1_m.get("B_p50_ms")) and abs(float(p1_m["B_p50_ms"]) - p1_b_med) <= 0.05,
                     "micro.p1_startup.B_p50_ms disagrees with retained pairs")
    require_complete(finite_num(p1_m.get("B_wrapper_peak_mb")),
                     "micro.p1_startup requires positive B_wrapper_peak_mb")
    require_complete(is_exact_int(p1_m.get("B_wrapper_peak_sample_count"))
                     and p1_m["B_wrapper_peak_sample_count"] >= MIN_P1_PEAK_SAMPLES,
                     f"micro.p1_startup requires B_wrapper_peak_sample_count >= {MIN_P1_PEAK_SAMPLES}")
    require_complete(is_nonempty_str(p1_m.get("B_wrapper_peak_scope")),
                     "micro.p1_startup requires non-empty B_wrapper_peak_scope")
    p1_peak_samples = p1_m.get("B_wrapper_peak_samples_mb")
    require_complete(
        isinstance(p1_peak_samples, list)
        and len(p1_peak_samples) == p1_m["B_wrapper_peak_sample_count"]
        and all(finite_num(v) for v in p1_peak_samples),
        "micro.p1_startup.B_wrapper_peak_samples_mb invalid or mismatched count",
    )
    require_complete(
        abs(max(float(v) for v in p1_peak_samples) - float(p1_m["B_wrapper_peak_mb"])) <= 0.01,
        "micro.p1_startup.B_wrapper_peak_mb disagrees with max(B_wrapper_peak_samples_mb)",
    )
    if "peak_idle_gate" in p1_m:
        check_gate(p1_m["peak_idle_gate"], "micro.p1_startup.peak_idle_gate")
    p1_peak_gates = p1_m.get("peak_idle_gates")
    require_complete(isinstance(p1_peak_gates, list) and len(p1_peak_gates) == p1_m["B_wrapper_peak_sample_count"],
                     "micro.p1_startup.peak_idle_gates missing or wrong length")
    for gi, pg in enumerate(p1_peak_gates):
        check_gate(pg, f"micro.p1_startup.peak_idle_gates[{gi}]")

    p2_m = micro["p2_1gib_output"]
    require_complete(finite_num(p2_m.get("duration_s")),
                     "micro.p2_1gib_output requires positive duration_s")
    check_gate(p2_m.get("idle_gate"), "micro.p2_1gib_output", duration_s=p2_m["duration_s"])
    # M4: Require exact observed actual_payload_bytes == 1073741824 (no fallback to declared size).
    require_complete(is_exact_int(p2_m.get("actual_payload_bytes")) and p2_m["actual_payload_bytes"] == EXACT_P2_BYTES,
                     f"micro.p2_1gib_output requires exact actual_payload_bytes == {EXACT_P2_BYTES}, got {p2_m.get('actual_payload_bytes')!r}")
    require_complete(p2_m.get("capture_active") is True,
                     "micro.p2_1gib_output requires capture_active=True")
    require_complete(finite_num(p2_m.get("wrapper_peak_mb")) and is_exact_int(p2_m.get("exit_code")),
                     "micro.p2_1gib_output requires wrapper_peak_mb and integer exit_code")

    p3_m = micro["p3_silent_child"]
    require_complete(finite_num(p3_m.get("duration_s")) and float(p3_m["duration_s"]) >= 60.0,
                     "micro.p3_silent_child requires duration_s >= 60")
    check_gate(p3_m.get("idle_gate"), "micro.p3_silent_child", duration_s=p3_m["duration_s"])
    require_complete(finite_num(p3_m.get("wrapper_cpu_s"), allow_zero=True)
                     and finite_num(p3_m.get("wrapper_peak_mb"))
                     and is_exact_int(p3_m.get("exit_code")),
                     "micro.p3_silent_child requires wrapper_cpu_s, wrapper_peak_mb, and integer exit_code")

    # 1. Both modes share the single-build gate, sampler and product checks.
    cpu_crosscheck_warnings = []
    spreads = {}

    def validate_single(s, ctx, fixture, scen):
        require_complete(isinstance(s, dict), f"{ctx}: sample must be object")
        for mfield in ("wall_s", "cpu_s", "wait4_cpu_s", "tree_peak_mb", "wrapper_peak_mb", "purpose_disk_gb"):
            require_complete(finite_num(s.get(mfield)),
                             f"{ctx}: missing/non-positive {mfield}")
        check_gate(s.get("idle_gate"), ctx, duration_s=s["wall_s"])
        validate_pressure_peaks(s, ctx)
        validate_sampler_flags(s, ctx, cpu_crosscheck_warnings)
        validate_correctness_record(s.get("correctness"), ctx,
                                    is_s2=(scen == "S2"), is_f3=(fixture == "F3"))
        require_complete(is_exact_int(s.get("ledger_run_id")) and s["ledger_run_id"] > 0,
                         f"{ctx}: missing valid ledger_run_id")
        require_complete(is_exact_int(s.get("root_pid")) and s["root_pid"] > 0,
                         f"{ctx}: missing valid root_pid")
        require_complete(is_exact_int(s.get("lock_wait_ms")) and s["lock_wait_ms"] == 0,
                         f"{ctx}: expected integer lock_wait_ms == 0, got {s.get('lock_wait_ms')!r}")
        pools_used = s.get("pools_used")
        require_complete(isinstance(pools_used, list) and all(isinstance(x, str) for x in pools_used),
                         f"{ctx}: missing pools_used list")
        if core:
            require_complete("max_vm_pressure_level" in s, f"{ctx}: missing sampler pressure")
            require_complete("xcode-cas" not in pools_used, f"{ctx}: unexpected CAS activation")

    for fixture in REQUIRED_FIXTURES:
        fdata = scenarios[fixture]
        if core:
            warmups = fdata["warmups"]
            require_complete(isinstance(warmups, dict) and set(warmups) == set(subjects),
                             f"{fixture}: expected one warmup per subject")
            for sk, warmup in warmups.items():
                validate_single(warmup, f"{fixture}.warmup.{sk}", fixture, "warmup")
            if fixture == "F3":
                require_complete(is_exact_bool(fdata["warmup_verifier"]), "F3: missing warmup verifier result")
        else:
            # M5: Require retained B1 cache endpoints AND reconcile against every retained B1 sample & rebalance.
            for ck in ("cache_after_warmup_bytes", "cache_after_s4_bytes", "max_observed_cache_bytes"):
                require_complete(is_exact_int(fdata.get(ck)) and fdata[ck] >= 0,
                                 f"{fixture}.{ck} must be non-negative integer bytes")
            observed_b1_cache_bytes = [fdata["cache_after_warmup_bytes"], fdata["cache_after_s4_bytes"]]
        for scen in required[fixture]:
            s_obj = fdata[scen]
            cold_zero = s_obj.get("cold_zero_info")
            require_complete(not core or cold_zero is None,
                             f"{fixture}.{scen}: targeted_core excludes cold_zero_info")
            if scen == "S1" and cold_zero is not None:
                require_complete(isinstance(cold_zero, dict), f"{fixture}.S1.cold_zero_info must be an object")
                for subj, record in cold_zero.items():
                    ctx = f"{fixture}.S1.cold_zero_info.{subj}"
                    require_complete(isinstance(record, dict) and finite_num(record.get("wall_s")),
                                     f"{ctx}: expected a record with positive wall_s")
                    check_gate(record.get("idle_gate"), ctx, duration_s=record["wall_s"])
                    validate_pressure_peaks(record, ctx)
            pairs = s_obj["pairs"]
            validate_order(pairs, subjects, f"{fixture}.{scen}")
            if core:
                require_complete(len(pairs) == 6, f"{fixture}.{scen}: targeted_core needs exactly six pairs")
            s2_seen_per_subj = {s: set() for s in subjects}
            prev_s2_marker = None
            last_s2_marker = None
            for idx, pair in enumerate(pairs):
                samples = pair["samples"]
                require_complete(set(samples.keys()) == set(subjects),
                                 f"{fixture}.{scen}[{idx}]: subject set must be {subjects}")
                if fixture == "F3":
                    f3c = pair.get("f3_comparisons")
                    require_complete(
                        isinstance(f3c, dict)
                        and all(is_exact_bool(f3c.get(f"{sk}_vs_A")) for sk in subjects[1:]),
                        f"F3.{scen}[{idx}]: missing per-comparison boolean f3_comparisons for {subjects[1:]}",
                    )
                pair_marker_expected = None
                for subj in subjects:
                    s = samples[subj]
                    ctx = f"{fixture}.{scen}[{idx}].{subj}"
                    validate_single(s, ctx, fixture, scen)
                    if subj == "B1":
                        cb = s.get("cache_bytes")
                        require_complete(is_exact_int(cb) and cb >= 0,
                                         f"{ctx}: B1 sample missing non-negative integer cache_bytes")
                        if "cache_total_bytes" in s:
                            require_complete(is_exact_int(s["cache_total_bytes"]) and s["cache_total_bytes"] == cb,
                                             f"{ctx}: redundant cache_total_bytes disagrees with cache_bytes")
                        observed_b1_cache_bytes.append(cb)
                        if fixture in ("F2", "F3"):
                            require_complete("xcode-cas" in s["pools_used"],
                                             f"{ctx}: B1 on {fixture} must prove CAS activation ('xcode-cas' in pools_used)")
                            require_complete(cb > 0,
                                             f"{ctx}: B1 on {fixture} reported xcode-cas active but cache_bytes={cb} <= 0")
                    if scen == "S2":
                        mk = s["correctness"]["marker_expected"]
                        if pair_marker_expected is None:
                            pair_marker_expected = mk
                        else:
                            require_complete(mk == pair_marker_expected,
                                             f"{ctx}: inconsistent marker_expected within pair ({mk} != {pair_marker_expected})")
                        s2_seen_per_subj[subj].add(mk)
                if scen == "S2":
                    if idx == 0:
                        require_complete(
                            pair_marker_expected is True,
                            f"{fixture}.S2[0]: S2 sequence must start edited (marker_expected=True), got {pair_marker_expected!r}",
                        )
                    if prev_s2_marker is not None:
                        require_complete(
                            pair_marker_expected != prev_s2_marker,
                            f"{fixture}.S2[{idx}]: non-alternating marker_expected sequence ({prev_s2_marker} -> {pair_marker_expected})",
                        )
                    prev_s2_marker = pair_marker_expected
                    last_s2_marker = pair_marker_expected
            if scen == "S2":
                for subj, states in s2_seen_per_subj.items():
                    require_complete(states == {True, False},
                                     f"{fixture}.S2.{subj}: must include both edit (True) and revert (False) samples")
                # M5: Whenever the final S2 pair ends edited (marker_expected=True), require full s2_rebalance evidence!
                rebal_scalar = s_obj.get("s2_rebalance_b1_cache_bytes")
                if last_s2_marker is True:
                    rebal = s_obj.get("s2_rebalance")
                    require_complete(
                        isinstance(rebal, dict) and set(rebal.keys()) == set(subjects),
                        f"{fixture}.S2: final pair ended edited (marker_expected=True) without s2_rebalance for {subjects}",
                    )
                    for rsubj in subjects:
                        rr = rebal[rsubj]
                        rctx = f"{fixture}.S2.s2_rebalance.{rsubj}"
                        require_complete(isinstance(rr, dict), f"{rctx}: must be object")
                        require_complete(is_exact_int(rr.get("ledger_run_id")) and rr["ledger_run_id"] > 0,
                                         f"{rctx}: missing valid ledger_run_id")
                        require_complete(finite_num(rr.get("wall_s")), f"{rctx}: missing positive wall_s")
                        check_gate(rr.get("idle_gate"), rctx, duration_s=rr["wall_s"])
                        validate_pressure_peaks(rr, rctx)
                        validate_correctness_record(rr.get("correctness"), rctx, is_s2=True, is_f3=(fixture == "F3"))
                        rcorr = rr["correctness"]
                        require_complete(
                            rcorr["exit_code"] == 0
                            and rcorr["product_ok"] is True
                            and rcorr["codesign_ok"] is True
                            and rcorr["marker_expected"] is False
                            and rcorr["marker_present"] is False,
                            f"{rctx}: odd-S2 rebalance must verify clean reverted product (marker_present=False)",
                        )
                        if rsubj == "B1":
                            rcb = rr.get("cache_bytes")
                            require_complete(is_exact_int(rcb) and rcb >= 0,
                                             f"{rctx}: missing non-negative integer cache_bytes")
                            if rebal_scalar is not None:
                                require_complete(is_exact_int(rebal_scalar) and rebal_scalar == rcb,
                                                 f"{fixture}.S2: legacy s2_rebalance_b1_cache_bytes ({rebal_scalar}) != s2_rebalance.B1.cache_bytes ({rcb})")
                            observed_b1_cache_bytes.append(rcb)
                            if fixture in ("F2", "F3"):
                                rpools = rr.get("pools_used")
                                require_complete(isinstance(rpools, list) and "xcode-cas" in rpools,
                                                 f"{rctx}: B1 rebalance on {fixture} missing 'xcode-cas' in pools_used")
                                require_complete(rcb > 0,
                                                 f"{rctx}: B1 rebalance on {fixture} must have cache_bytes > 0")
                else:
                    require_complete(
                        s_obj.get("s2_rebalance") is None,
                        f"{fixture}.S2: unexpected non-null s2_rebalance when final pair is already reverted",
                    )
                    require_complete(
                        rebal_scalar is None,
                        f"{fixture}.S2: unexpected legacy s2_rebalance_b1_cache_bytes when final pair is not edited",
                    )
            if scen == "S1":
                a_walls = [float(p["samples"]["A"]["wall_s"]) for p in pairs]
                med = statistics.median(a_walls)
                spread = (max(a_walls) - min(a_walls)) / med if med > 0 else float("inf")
                spreads[fixture] = spread
                if core:
                    recorded = s_obj.get("a_s1_spread")
                    require_complete(finite_num(recorded, allow_zero=True) and abs(recorded - spread) < 1e-9,
                                     f"{fixture}.S1: recorded A spread disagrees with samples")
                if not (core and fixture == "F2"):
                    require_complete(spread <= 0.10,
                                     f"{fixture}.S1: A wall spread {(spread * 100):.2f}% exceeds 10% (session void)")
        if not core:
            require_complete(
                fdata["max_observed_cache_bytes"] >= max(observed_b1_cache_bytes),
                f"{fixture}.max_observed_cache_bytes ({fdata['max_observed_cache_bytes']}) < max observed B1 cache_bytes ({max(observed_b1_cache_bytes)})",
            )

    # Validate S5 contended (H1/H4/M3): explicit F1+F2, retained symmetric warmups, child pressure & wall reconciliation!
    s5 = data["contended_s5"]
    require_complete(isinstance(s5, dict), "contended_s5 must be object")
    s5_fixtures = s5.get("fixtures")
    require_complete(
        isinstance(s5_fixtures, list)
        and len(s5_fixtures) == 2
        and set(s5_fixtures) == set(REQUIRED_S5_FIXTURES),
        f"contended_s5.fixtures must be exact qualifying pair {list(REQUIRED_S5_FIXTURES)}, got {s5_fixtures!r}",
    )
    s5_warmups = s5.get("warmups")
    require_complete(isinstance(s5_warmups, dict) and set(s5_warmups.keys()) == set(REQUIRED_SUBJECTS_S5),
                     "contended_s5.warmups must contain A and B")
    for subj in REQUIRED_SUBJECTS_S5:
        sw = s5_warmups[subj]
        require_complete(isinstance(sw, dict) and set(sw.keys()) == set(REQUIRED_S5_FIXTURES),
                         f"contended_s5.warmups.{subj} must contain F1 and F2")
        for fname in REQUIRED_S5_FIXTURES:
            wr = sw[fname]
            wctx = f"contended_s5.warmups.{subj}.{fname}"
            require_complete(isinstance(wr, dict), f"{wctx}: must be object")
            require_complete(is_exact_int(wr.get("ledger_run_id")) and wr["ledger_run_id"] > 0,
                             f"{wctx}: missing valid ledger_run_id")
            require_complete(finite_num(wr.get("wall_s")), f"{wctx}: missing positive wall_s")
            require_complete(is_exact_int(wr.get("exit_code")) and wr["exit_code"] == 0,
                             f"{wctx}: warmup exit_code != 0")
            check_gate(wr.get("idle_gate"), wctx, duration_s=wr["wall_s"])
            validate_pressure_peaks(wr, wctx)
            validate_correctness_record(wr.get("correctness"), wctx, is_f3=(fname == "F3"))
            require_complete(wr["correctness"]["exit_code"] == 0
                             and wr["correctness"]["product_ok"] is True
                             and wr["correctness"]["codesign_ok"] is True,
                             f"{wctx}: warmup product/codesign check failed")

    s5_pairs = s5.get("pairs")
    validate_order(s5_pairs, REQUIRED_SUBJECTS_S5, "contended_s5")
    if core:
        require_complete(len(s5_pairs) == 6, "targeted_core requires six S5 pairs")
    for idx, pair in enumerate(s5_pairs):
        samples = pair["samples"]
        require_complete(isinstance(samples, dict) and set(samples.keys()) == set(REQUIRED_SUBJECTS_S5),
                         f"contended_s5[{idx}]: must contain A and B")
        for subj in REQUIRED_SUBJECTS_S5:
            s = samples[subj]
            ctx = f"contended_s5[{idx}].{subj}"
            require_complete(isinstance(s, dict), f"{ctx}: must be object")
            for mfield in ("pair_wall_s", "summed_tree_peak_mb", "wrapper_peak_mb", "overlap_s"):
                require_complete(finite_num(s.get(mfield)), f"{ctx}: invalid/non-positive {mfield}")
            check_gate(s.get("idle_gate"), ctx, duration_s=s["pair_wall_s"], require_normal_mid_run_pressure=False)
            require_complete(
                is_exact_int(s.get("monitor_vm_pressure_max")) and s["monitor_vm_pressure_max"] in VALID_PRESSURE_LEVELS,
                f"{ctx}: invalid monitor_vm_pressure_max={s.get('monitor_vm_pressure_max')!r} (must be in {{1,2,4}})",
            )
            require_complete(
                is_exact_int(s.get("max_vm_pressure_level")) and s["max_vm_pressure_level"] in VALID_PRESSURE_LEVELS,
                f"{ctx}: invalid max_vm_pressure_level={s.get('max_vm_pressure_level')!r} (must be in {{1,2,4}})",
            )
            per_fix = s.get("fixtures")
            require_complete(isinstance(per_fix, dict) and set(per_fix.keys()) == set(s5_fixtures),
                             f"{ctx}: missing per-fixture records for {s5_fixtures}")
            seats_used = set()
            ledger_ids = set()
            starts, ends, peaks, wrappers, child_pressures = [], [], [], [], []
            for fname in s5_fixtures:
                fr = per_fix[fname]
                fctx = f"{ctx}.fixtures.{fname}"
                require_complete(isinstance(fr, dict), f"{fctx}: must be object")
                require_complete(is_nonempty_str(fr.get("seat")), f"{fctx}: missing seat")
                seats_used.add(fr["seat"])
                require_complete(is_exact_int(fr.get("ledger_run_id")) and fr["ledger_run_id"] > 0,
                                 f"{fctx}: missing valid ledger_run_id")
                ledger_ids.add(fr["ledger_run_id"])
                require_complete(is_exact_int(fr.get("root_pid")) and fr["root_pid"] > 0,
                                 f"{fctx}: missing valid root_pid")
                require_complete(is_exact_int(fr.get("lock_wait_ms")) and fr["lock_wait_ms"] == 0,
                                 f"{fctx}: expected integer lock_wait_ms == 0")
                c_press = fr.get("vm_pressure_max")
                require_complete(is_exact_int(c_press) and c_press in VALID_PRESSURE_LEVELS,
                                 f"{fctx}: invalid vm_pressure_max={c_press!r} (must be in {{1,2,4}})")
                require_complete(is_exact_int(fr.get("max_vm_pressure_level")) and fr["max_vm_pressure_level"] == c_press,
                                 f"{fctx}: max_vm_pressure_level missing or disagrees with vm_pressure_max")
                for ff in ("wall_s", "cpu_s", "wait4_cpu_s", "tree_peak_mb", "wrapper_peak_mb", "purpose_disk_gb"):
                    require_complete(finite_num(fr.get(ff)), f"{fctx}: invalid {ff}")
                require_complete(
                    is_exact_int(fr.get("start_monotonic_ns"))
                    and is_exact_int(fr.get("end_monotonic_ns"))
                    and fr["end_monotonic_ns"] > fr["start_monotonic_ns"],
                    f"{fctx}: invalid start_monotonic_ns/end_monotonic_ns",
                )
                child_recomp_wall = (fr["end_monotonic_ns"] - fr["start_monotonic_ns"]) / 1e9
                require_complete(
                    abs(child_recomp_wall - float(fr["wall_s"])) <= 0.005,
                    f"{fctx}: wall_s={fr['wall_s']} disagrees with child endpoints ({child_recomp_wall:.4f}s)",
                )
                if core:
                    require_complete(isinstance(fr.get("pools_used"), list) and "xcode-cas" not in fr["pools_used"],
                                     f"{fctx}: expected default CAS-off pools")
                validate_sampler_flags(fr, fctx, cpu_crosscheck_warnings)
                validate_correctness_record(fr.get("correctness"), fctx, is_f3=(fname == "F3"))
                starts.append(fr["start_monotonic_ns"])
                ends.append(fr["end_monotonic_ns"])
                peaks.append(float(fr["tree_peak_mb"]))
                wrappers.append(float(fr["wrapper_peak_mb"]))
                child_pressures.append(c_press)

            require_complete(len(seats_used) == 2, f"{ctx}: S5 fixtures must run on two distinct seats")
            require_complete(len(ledger_ids) == 2, f"{ctx}: S5 fixtures must have distinct ledger_run_id values")
            expected_max_press = max(s["monitor_vm_pressure_max"], *child_pressures)
            require_complete(
                s["max_vm_pressure_level"] == expected_max_press,
                f"{ctx}: pair max_vm_pressure_level={s['max_vm_pressure_level']} != max(monitor={s['monitor_vm_pressure_max']}, children={child_pressures})={expected_max_press}",
            )
            for field in ("max_vm_pressure_level", "vm_pressure_max"):
                require_complete(s["idle_gate"].get(field, expected_max_press) == expected_max_press,
                                 f"{ctx}: idle_gate.{field} disagrees with pair peak")
            recomp_overlap = (min(ends) - max(starts)) / 1e9
            recomp_wall = (max(ends) - min(starts)) / 1e9
            require_complete(recomp_overlap > 0.0,
                             f"{ctx}: recomputed overlap_s={recomp_overlap:.4f} <= 0 (not concurrent)")
            require_complete(abs(recomp_overlap - float(s["overlap_s"])) <= 0.005,
                             f"{ctx}: recorded overlap_s={s['overlap_s']} disagrees with child endpoints ({recomp_overlap:.4f})")
            require_complete(abs(recomp_wall - float(s["pair_wall_s"])) <= 0.005,
                             f"{ctx}: recorded pair_wall_s={s['pair_wall_s']} disagrees with child endpoints ({recomp_wall:.4f})")
            require_complete(abs(sum(peaks) - float(s["summed_tree_peak_mb"])) <= 0.2,
                             f"{ctx}: summed_tree_peak_mb disagrees with child peaks")
            require_complete(abs(max(wrappers) - float(s["wrapper_peak_mb"])) <= 0.2,
                             f"{ctx}: wrapper_peak_mb disagrees with child wrapper peaks")

    # 2. Correctness checks C1-C4 (any failure -> FAIL, no performance verdict issued)
    correctness_failures = []
    c1_b1_failures, c2_b1_failures, c3_b1_failures = [], [], []

    def check_pair_correctness(ctx, a_c, b_c, subj_name, is_s2=False, f3_ok=None):
        local_c1, local_c2, local_c3 = [], [], []
        if a_c["exit_code"] != b_c["exit_code"] or a_c["exit_code"] != 0:
            local_c1.append(f"{ctx} ({subj_name}): exit_code A={a_c['exit_code']} {subj_name}={b_c['exit_code']}")
        if a_c["errors"] != 0 or b_c["errors"] != 0:
            local_c1.append(f"{ctx} ({subj_name}): errors A={a_c['errors']} {subj_name}={b_c['errors']}")
        if a_c["warnings"] != b_c["warnings"]:
            local_c1.append(f"{ctx} ({subj_name}): warnings A={a_c['warnings']} {subj_name}={b_c['warnings']}")
        if set(a_c["warning_codes"]) != set(b_c["warning_codes"]):
            local_c1.append(f"{ctx} ({subj_name}): warning_codes mismatch A={sorted(set(a_c['warning_codes']))} "
                            f"{subj_name}={sorted(set(b_c['warning_codes']))}")

        if not a_c["product_ok"] or not b_c["product_ok"]:
            local_c2.append(f"{ctx} ({subj_name}): product_ok A={a_c['product_ok']} {subj_name}={b_c['product_ok']}")
        if not a_c["codesign_ok"] or not b_c["codesign_ok"]:
            local_c2.append(f"{ctx} ({subj_name}): codesign_ok A={a_c['codesign_ok']} {subj_name}={b_c['codesign_ok']}")
        for parity_key in REQUIRED_PRODUCT_STRINGS:
            if product_identity(a_c, parity_key) != product_identity(b_c, parity_key):
                local_c2.append(f"{ctx} ({subj_name}): {parity_key} mismatch A={a_c.get(parity_key)!r} "
                                f"{subj_name}={b_c.get(parity_key)!r}")
        if a_c.get("macho_slices") != b_c.get("macho_slices"):
            local_c2.append(f"{ctx} ({subj_name}): macho_slices mismatch A={a_c.get('macho_slices')} "
                            f"{subj_name}={b_c.get('macho_slices')}")
        if f3_ok is not None and not f3_ok:
            local_c2.append(f"{ctx} ({subj_name}): F3 verify-runners-heart.py failed ({subj_name}_vs_A=False)")

        if is_s2:
            if a_c["marker_present"] != a_c["marker_expected"]:
                local_c3.append(f"{ctx} (A): marker_present={a_c['marker_present']} != expected={a_c['marker_expected']}")
            if b_c["marker_present"] != b_c["marker_expected"]:
                local_c3.append(f"{ctx} ({subj_name}): marker_present={b_c['marker_present']} != expected={b_c['marker_expected']}")

        for msg in local_c1:
            correctness_failures.append(("C1", msg))
        for msg in local_c2:
            correctness_failures.append(("C2", msg))
        for msg in local_c3:
            correctness_failures.append(("C3", msg))
        if subj_name == "B1":
            c1_b1_failures.extend(local_c1)
            c2_b1_failures.extend(local_c2)
            c3_b1_failures.extend(local_c3)

    for fixture in REQUIRED_FIXTURES:
        fdata = scenarios[fixture]
        for scen in required[fixture]:
            for idx, pair in enumerate(fdata[scen]["pairs"]):
                a_c = pair["samples"]["A"]["correctness"]
                for subj in subjects[1:]:
                    f3_ok = pair["f3_comparisons"][f"{subj}_vs_A"] if fixture == "F3" else None
                    check_pair_correctness(f"{fixture}.{scen}[{idx}]", a_c, pair["samples"][subj]["correctness"],
                                           subj, is_s2=(scen == "S2"), f3_ok=f3_ok)

    if core:
        for fixture, fdata in scenarios.items():
            warmups = fdata["warmups"]
            check_pair_correctness(f"{fixture}.warmup", warmups["A"]["correctness"], warmups["B"]["correctness"],
                                   "B", f3_ok=fdata.get("warmup_verifier"))
        for fname in s5_fixtures:
            check_pair_correctness(f"S5.warmup.{fname}", s5_warmups["A"][fname]["correctness"],
                                   s5_warmups["B"][fname]["correctness"], "B")

    for idx, pair in enumerate(s5_pairs):
        for fname in s5_fixtures:
            a_fc = pair["samples"]["A"]["fixtures"][fname]["correctness"]
            b_fc = pair["samples"]["B"]["fixtures"][fname]["correctness"]
            f3_ok = pair["f3_comparisons"]["B_vs_A"] if fname == "F3" else None
            check_pair_correctness(f"S5[{idx}].{fname}", a_fc, b_fc, "B", f3_ok=f3_ok)

    if correctness_failures:
        return {
            **policy,
            "verdict": "FAIL",
            "exit_code": 1,
            "correctness": {
                "passed": False,
                "failures": [{"check": c, "detail": d} for c, d in correctness_failures],
            },
            "performance": None,
            "cpu_crosscheck_warnings": cpu_crosscheck_warnings,
            "g3_cas_gate": {"passed": False, "status": "fail", "reason": "correctness failure"},
        }

    # P1-P3 apply to both collection modes.
    claims = {}

    # P1: Wrapper start overhead
    p1_ratio = p1_b_med / p1_a_med
    p1_ok = (p1_ratio <= 0.70) and (p1_b_med < 15.0)
    claims["P1"] = {
        "passed": p1_ok,
        "A_p50_ms": p1_a_med,
        "B_p50_ms": p1_b_med,
        "ratio": p1_ratio,
        "detail": f"B p50={p1_b_med:.2f}ms ({p1_ratio:.3f}x A p50={p1_a_med:.2f}ms)",
    }

    # P2: Wrapper memory bounded (< 15 MB across every B0/B1/B sample + P1/P2/P3)
    max_wrapper_mb = max(float(p1_m["B_wrapper_peak_mb"]), float(p2_m["wrapper_peak_mb"]), float(p3_m["wrapper_peak_mb"]))
    p2_breaches = []
    if float(p1_m["B_wrapper_peak_mb"]) >= 15.0:
        p2_breaches.append(f"P1 startup B_wrapper_peak_mb={p1_m['B_wrapper_peak_mb']:.2f} >= 15.0")
    if p2_m["exit_code"] != 0 or float(p2_m["wrapper_peak_mb"]) >= 15.0:
        p2_breaches.append(f"1GiB synthetic: exit={p2_m['exit_code']} peak={p2_m['wrapper_peak_mb']:.2f}MB")
    if float(p3_m["wrapper_peak_mb"]) >= 15.0:
        p2_breaches.append(f"P3 silent child wrapper_peak_mb={p3_m['wrapper_peak_mb']:.2f} >= 15.0")
    for fixture in REQUIRED_FIXTURES:
        fdata = scenarios[fixture]
        for scen in required[fixture]:
            for idx, pair in enumerate(fdata[scen]["pairs"]):
                for subj in subjects[1:]:
                    wp = float(pair["samples"][subj]["wrapper_peak_mb"])
                    max_wrapper_mb = max(max_wrapper_mb, wp)
                    if wp >= 15.0:
                        p2_breaches.append(f"{fixture}.{scen}[{idx}].{subj}: wrapper_peak_mb={wp:.2f} >= 15.0")
    if core:
        for fixture, fdata in scenarios.items():
            wp = float(fdata["warmups"]["B"]["wrapper_peak_mb"])
            max_wrapper_mb = max(max_wrapper_mb, wp)
            if wp >= 15.0:
                p2_breaches.append(f"{fixture}.warmup.B: wrapper_peak_mb={wp:.2f} >= 15.0")
    for idx, pair in enumerate(s5_pairs):
        wp = float(pair["samples"]["B"]["wrapper_peak_mb"])
        max_wrapper_mb = max(max_wrapper_mb, wp)
        if wp >= 15.0:
            p2_breaches.append(f"S5[{idx}].B: wrapper_peak_mb={wp:.2f} >= 15.0")
        for fname in s5_fixtures:
            fwp = float(pair["samples"]["B"]["fixtures"][fname]["wrapper_peak_mb"])
            max_wrapper_mb = max(max_wrapper_mb, fwp)
            if fwp >= 15.0:
                p2_breaches.append(f"S5[{idx}].B.{fname}: wrapper_peak_mb={fwp:.2f} >= 15.0")
    claims["P2"] = {
        "passed": len(p2_breaches) == 0,
        "max_wrapper_peak_mb": max_wrapper_mb,
        "breaches": p2_breaches,
    }

    # P3: Wrapper idle while child silent
    p3_ok = (p3_m["exit_code"] == 0) and (float(p3_m["wrapper_cpu_s"]) <= 0.05)
    claims["P3"] = {
        "passed": p3_ok,
        "wrapper_cpu_s": float(p3_m["wrapper_cpu_s"]),
        "wrapper_peak_mb": float(p3_m["wrapper_peak_mb"]),
        "duration_s": float(p3_m["duration_s"]),
        "exit_code": p3_m["exit_code"],
    }

    if core:
        claims["P7"] = contention_claim(s5_pairs)
        metrics = {}
        for fixture, scens in required.items():
            metrics[fixture] = {}
            for scen in scens:
                pairs = scenarios[fixture][scen]["pairs"]
                metrics[fixture][scen] = {
                    field: sample_ratio(pairs, field) for field in (
                        "wall_s", "cpu_s", "wait4_cpu_s", "tree_peak_mb", "wrapper_peak_mb", "purpose_disk_gb")
                }
        metrics["S5"] = {field: sample_ratio(s5_pairs, field) for field in (
            "pair_wall_s", "summed_tree_peak_mb", "wrapper_peak_mb", "overlap_s")}
        missed = [cid for cid, claim in claims.items() if not claim["passed"]]
        return {
            **policy,
            "verdict": "TARGET_NOT_MET" if missed else "PASS",
            "exit_code": int(bool(missed)),
            "correctness": {"passed": True, "failures": []},
            "a_s1_spreads": spreads,
            "b_vs_a": metrics,
            "claims": claims,
            "missed_claims": missed,
            "cpu_crosscheck_warnings": cpu_crosscheck_warnings,
            "g3_cas_gate": {"passed": False, "status": "not_measured", "reason": "targeted_core excludes B1"},
        }

    # Full matrix only: no-regression gates (B0 vs A, every fixture, S1-S4).
    regressions = []
    b0_vs_a = {}
    for fixture in REQUIRED_FIXTURES:
        fdata = scenarios[fixture]
        b0_vs_a[fixture] = {}
        for scen in REQUIRED_SCENARIOS:
            pairs = fdata[scen]["pairs"]
            wall = median_ratio([float(p["samples"]["B0"]["wall_s"]) for p in pairs],
                                [float(p["samples"]["A"]["wall_s"]) for p in pairs])
            cpu = median_ratio([float(p["samples"]["B0"]["cpu_s"]) for p in pairs],
                               [float(p["samples"]["A"]["cpu_s"]) for p in pairs])
            mem = median_ratio([float(p["samples"]["B0"]["tree_peak_mb"]) for p in pairs],
                               [float(p["samples"]["A"]["tree_peak_mb"]) for p in pairs])
            disk = median_ratio([float(p["samples"]["B0"]["purpose_disk_gb"]) for p in pairs],
                                [float(p["samples"]["A"]["purpose_disk_gb"]) for p in pairs])
            b0_vs_a[fixture][scen] = {"wall": wall, "cpu": cpu, "tree_peak_mb": mem, "purpose_disk_gb": disk}
            if wall["ratio"] > 1.03:
                regressions.append(f"{fixture}.{scen}: B0/A wall ratio {wall['ratio']:.4f} > 1.03")
            if cpu["ratio"] > 1.03:
                regressions.append(f"{fixture}.{scen}: B0/A CPU ratio {cpu['ratio']:.4f} > 1.03")
            if mem["ratio"] > 1.05:
                regressions.append(f"{fixture}.{scen}: B0/A tree peak memory ratio {mem['ratio']:.4f} > 1.05")
            if disk["ratio"] > 1.01:
                regressions.append(f"{fixture}.{scen}: B0/A purpose disk ratio {disk['ratio']:.4f} > 1.01")

    # P4: Shared caches make fresh worktree cheaper (B1 vs A, S4, BOTH F2 and F3)
    p4_details = {}
    p4_ok = True
    cas_ineffective = False
    for fixture in ("F2", "F3"):
        pairs = scenarios[fixture]["S4"]["pairs"]
        wall = median_ratio([float(p["samples"]["B1"]["wall_s"]) for p in pairs],
                            [float(p["samples"]["A"]["wall_s"]) for p in pairs])
        cpu = median_ratio([float(p["samples"]["B1"]["cpu_s"]) for p in pairs],
                           [float(p["samples"]["A"]["cpu_s"]) for p in pairs])
        f_ok = (wall["ratio"] <= 0.70) and (cpu["ratio"] <= 0.70)
        f_ineffective = (wall["ratio"] > 0.90) or (cpu["ratio"] > 0.90)
        if not f_ok:
            p4_ok = False
        if f_ineffective:
            cas_ineffective = True
        p4_details[fixture] = {"wall": wall, "cpu": cpu, "passed": f_ok, "ineffective": f_ineffective}
    claims["P4"] = {"passed": p4_ok, "cas_ineffective": cas_ineffective, "fixtures": p4_details}

    # P5: Caching does not cost steady-state time (B1 vs A, S2 and S3)
    p5_details = {}
    p5_ok = True
    for fixture in REQUIRED_FIXTURES:
        fdata = scenarios[fixture]
        p5_details[fixture] = {}
        for scen in ("S2", "S3"):
            pairs = fdata[scen]["pairs"]
            wall = median_ratio([float(p["samples"]["B1"]["wall_s"]) for p in pairs],
                                [float(p["samples"]["A"]["wall_s"]) for p in pairs])
            cpu = median_ratio([float(p["samples"]["B1"]["cpu_s"]) for p in pairs],
                               [float(p["samples"]["A"]["cpu_s"]) for p in pairs])
            s_ok = (wall["ratio"] <= 1.03) and (cpu["ratio"] <= 1.03)
            if not s_ok:
                p5_ok = False
            p5_details[fixture][scen] = {"wall": wall, "cpu": cpu, "passed": s_ok}
    claims["P5"] = {"passed": p5_ok, "fixtures": p5_details}

    # P6 (M5): Reconcile retained B1 after_warmup_bytes, after_s4_bytes, max_observed_cache_bytes
    p6_breaches = []
    p6_details = {}
    max_cache_total_gb = 0.0
    cache_limit_bytes = cache_limit_gb * (1024 ** 3)
    for fixture in REQUIRED_FIXTURES:
        fdata = scenarios[fixture]
        s1_pairs = fdata["S1"]["pairs"]
        purpose_gb = statistics.median(float(p["samples"]["B1"]["purpose_disk_gb"]) for p in s1_pairs)
        net_growth_gb = (fdata["cache_after_s4_bytes"] - fdata["cache_after_warmup_bytes"]) / (1024.0 ** 3)
        max_obs_bytes = fdata["max_observed_cache_bytes"]
        max_obs_gb = max_obs_bytes / (1024.0 ** 3)
        max_cache_total_gb = max(max_cache_total_gb, max_obs_gb)
        limit_for_fixture = 1.5 * purpose_gb
        f_ok = (net_growth_gb <= limit_for_fixture) and (max_obs_bytes <= cache_limit_bytes)
        if net_growth_gb > limit_for_fixture:
            p6_breaches.append(
                f"{fixture}: net .cache growth (after_warmup->after_s4)={net_growth_gb:.3f}GB > 1.5x purpose ({limit_for_fixture:.3f}GB)"
            )
        if max_obs_bytes > cache_limit_bytes:
            p6_breaches.append(f"{fixture}: max_observed_cache_gb={max_obs_gb:.3f}GB > limit {cache_limit_gb}GB")
        p6_details[fixture] = {
            "purpose_disk_gb": purpose_gb,
            "s1_to_s4_net_cache_growth_gb": net_growth_gb,
            "max_observed_cache_gb": max_obs_gb,
            "passed": f_ok,
        }
    claims["P6"] = {
        "passed": len(p6_breaches) == 0,
        "cache_limit_gb": cache_limit_gb,
        "max_cache_total_gb": max_cache_total_gb,
        "fixtures": p6_details,
        "breaches": p6_breaches,
    }

    claims["P7"] = contention_claim(s5_pairs)

    # P8: Optional functional stall tests record (M7: strict boolean)
    if "stall_tests" in data:
        st = data["stall_tests"]
        require_complete(isinstance(st, dict) and is_exact_bool(st.get("passed")),
                         "stall_tests.passed must be boolean")
        claims["P8"] = {"passed": st["passed"], "cases": st.get("cases", [])}

    g3_b1_correctness = not (c1_b1_failures or c2_b1_failures or c3_b1_failures)
    g3_passed = g3_b1_correctness and claims["P4"]["passed"] and claims["P5"]["passed"]
    g3_status = "pass" if g3_passed else ("ineffective" if cas_ineffective else "fail")

    missed_claims = [cid for cid, c in claims.items() if not c["passed"]]
    if regressions:
        verdict, exit_code = "REGRESSION", 1
    elif missed_claims:
        verdict, exit_code = "TARGET_NOT_MET", 1
    else:
        verdict, exit_code = "PASS", 0

    return {
        **policy,
        "verdict": verdict,
        "exit_code": exit_code,
        "correctness": {"passed": True, "failures": []},
        "b0_vs_a_no_regression": {"passed": len(regressions) == 0, "regressions": regressions, "metrics": b0_vs_a},
        "claims": claims,
        "missed_claims": missed_claims,
        "cpu_crosscheck_warnings": cpu_crosscheck_warnings,
        "g3_cas_gate": {"passed": g3_passed, "status": g3_status},
    }


def sample_ratio(pairs, field):
    return median_ratio([float(p["samples"]["B"][field]) for p in pairs],
                        [float(p["samples"]["A"][field]) for p in pairs])


def contention_claim(s5_pairs):
    s5_wall = sample_ratio(s5_pairs, "pair_wall_s")
    s5_mem = sample_ratio(s5_pairs, "summed_tree_peak_mb")
    b_pressures = [p["samples"]["B"]["max_vm_pressure_level"] for p in s5_pairs]
    no_critical_pressure = all(lvl < 4 for lvl in b_pressures)
    p7_ok = (s5_wall["ratio"] <= 1.00) and (s5_mem["ratio"] <= 0.85) and no_critical_pressure
    return {
        "passed": p7_ok,
        "pair_wall": s5_wall,
        "summed_tree_peak_mb": s5_mem,
        "b_max_vm_pressure_level": max(b_pressures),
        "no_critical_pressure_level_4": no_critical_pressure,
    }


def format_report(res):
    lines = [f"Verdict: {res['verdict']} (exit {res['exit_code']})"]
    if res.get("collection_mode") == "targeted_core":
        lines.append("Targeted core only. Full matrix and CAS default qualification excluded.")
    if res.get("max_start_loadavg_1m", DEFAULT_MAX_START_LOADAVG_1M) > DEFAULT_MAX_START_LOADAVG_1M:
        lines.append(f"Authorized load override max_start_loadavg_1m={res['max_start_loadavg_1m']}. "
                     "Sample starts and strict golden require load below this limit. The p50 target remains < 15 ms.")
    if res.get("max_start_swap_pct", DEFAULT_MAX_START_SWAP_PCT) > DEFAULT_MAX_START_SWAP_PCT:
        lines.append(f"Dormant swap override max_start_swap_pct={res['max_start_swap_pct']}%. "
                     "Policy requires vm_pressure == 1 at both endpoints and per-sample swap growth <= 256 MiB. "
                     "Only contended S5 permits mid-run levels 2 or 4. P7 rejects B at level 4.")
    if res["verdict"] == "INCOMPLETE":
        lines.append(f"Reason: {res.get('reason', 'incomplete evidence')}")
        if res.get("diagnostic_ratios"):
            lines.append("Diagnostic ratios (non-qualifying partial subset):")
            for fix, scens in res["diagnostic_ratios"].items():
                for sc, vals in scens.items():
                    parts = ", ".join(f"{k}={v:.3f}x" for k, v in vals.items())
                    lines.append(f"  {fix} {sc}: {parts}")
        g3 = res.get("g3_cas_gate", {})
        lines.append(f"G3 CAS Gate: {str(g3.get('status', 'incomplete')).upper()} (passed=False)")
        return "\n".join(lines)

    if not res["correctness"]["passed"]:
        lines.append("Correctness: FAIL (performance verdict suppressed)")
        for f in res["correctness"]["failures"]:
            lines.append(f"  [{f['check']}] {f['detail']}")
        return "\n".join(lines)

    lines.append("Correctness (C1-C4): PASS")
    if res.get("collection_mode") == "targeted_core":
        for fixture, spread in res["a_s1_spreads"].items():
            note = " (diagnostic only)" if fixture == "F2" else ""
            lines.append(f"  {fixture} S1 A spread={spread:.2%}{note}")
        for fixture, scenarios in res["b_vs_a"].items():
            groups = {"": scenarios} if fixture == "S5" else scenarios
            for scen, metrics in groups.items():
                lines.append(f"  {fixture} {scen}".rstrip() + " medians (B/A)")
                for field, stats in metrics.items():
                    lines.append(f"    {field} {stats['b_median']:.4f}/{stats['a_median']:.4f} "
                                 f"= {stats['ratio']:.4f}x (n={stats['n']})")
        lines.append("Claims (P1-P3, P7):")
    else:
        nr = res["b0_vs_a_no_regression"]
        lines.append(f"No-Regression (B0 vs A): {'PASS' if nr['passed'] else 'REGRESSION'}")
        for reg in nr["regressions"]:
            lines.append(f"  REGRESSION: {reg}")
        for fixture, scens in nr["metrics"].items():
            for scen, m in scens.items():
                lines.append(
                    f"  {fixture} {scen}: wall={m['wall']['ratio']:.3f}x cpu={m['cpu']['ratio']:.3f}x "
                    f"mem={m['tree_peak_mb']['ratio']:.3f}x disk={m['purpose_disk_gb']['ratio']:.3f}x (n={m['wall']['n']})"
                )

        lines.append("Claims (P1-P7):")
    for cid, c in res["claims"].items():
        status = "PASS" if c["passed"] else "TARGET_NOT_MET"
        extra = ""
        if cid == "P1":
            extra = f" ({c['detail']})"
        elif cid == "P2":
            extra = f" (max_wrapper_peak={c['max_wrapper_peak_mb']:.2f}MB)"
        elif cid == "P3":
            extra = f" (wrapper_cpu={c['wrapper_cpu_s']:.4f}s over {c['duration_s']:.1f}s)"
        elif cid == "P4":
            extra = f" (cas_ineffective={c['cas_ineffective']})"
        elif cid == "P6":
            extra = f" (max_cache_total={c['max_cache_total_gb']:.2f}GB / limit={c['cache_limit_gb']}GB)"
        elif cid == "P7":
            extra = (f" (pair_wall={c['pair_wall']['ratio']:.3f}x, "
                     f"summed_mem={c['summed_tree_peak_mb']['ratio']:.3f}x, "
                     f"B_max_pressure={c['b_max_vm_pressure_level']})")
        lines.append(f"  {cid}: {status}{extra}")

    if res.get("cpu_crosscheck_warnings"):
        lines.append(f"CPU Cross-Check Warnings ({len(res['cpu_crosscheck_warnings'])} sample(s) >10% diff vs wait4):")
        for w in res["cpu_crosscheck_warnings"][:10]:
            lines.append(f"  WARN: {w}")

    g3 = res["g3_cas_gate"]
    lines.append(f"G3 CAS Gate: {g3['status'].upper()} (passed={g3['passed']})")
    return "\n".join(lines)


# MARK: - Synthetic Self-Test Suite

def _passing_gate(elapsed_s=25.0):
    probes = max(1, int(elapsed_s)) if elapsed_s >= 1.0 else 0
    gap = 1.05 if elapsed_s >= 1.0 else elapsed_s
    return {
        "passed": True,
        "external_build_activity": "noMatch",
        "vm_pressure_start": 1,
        "vm_pressure_end": 1,
        "loadavg_1m": 0.85,
        "thermal_state": "nominal",
        "ac_power": True,
        "low_power_mode": False,
        "swap_used_pct_start": 4.2,
        "swap_growth_mb": 0.0,
        "swap_growth_bytes": 0,
        "max_vm_pressure_level": 1,
        "free_space_gib": 145.0,
        "probe_count": probes,
        "max_probe_gap_s": gap,
        "elapsed_s": elapsed_s,
        "monitor_clean_shutdown": True,
    }


def _sample(run_id, wall, cpu, mem, wrapper_mb, disk_gb, pools_used,
            marker_expected=None, marker_present=None, is_f3=False, cache_bytes=0):
    slices = (
        {"arm64": {"platform": "IOSSIMULATOR", "minos": "17.0", "sdk": "27.3"}}
        if is_f3
        else {"arm64": {"platform": "MACOS", "minos": "14.0", "sdk": "27.3"}}
    )
    corr = {
        "exit_code": 0,
        "errors": 0,
        "warnings": 2,
        "warning_codes": ["-Wunused-variable", "#DeprecatedDeclaration"],
        "product_ok": True,
        "codesign_ok": True,
        "signing_id": "com.example.App",
        "team_id": "adhoc",
        "entitlements_sha256": "none",
        "macho_slices": slices,
    }
    if marker_expected is not None:
        corr["marker_expected"] = marker_expected
        corr["marker_present"] = marker_present
    return {
        "ledger_run_id": run_id,
        "root_pid": 10000 + run_id,
        "wall_s": wall,
        "cpu_s": cpu,
        "wait4_cpu_s": cpu,
        "cpu_accounting_consistent": True,
        "low_cpu_magnitude": (cpu < 0.05),
        "missed_proc_reads": 0,
        "timed_out": False,
        "interrupted": False,
        "tree_peak_mb": mem,
        "largest_process_mb": mem * 0.5,
        "wrapper_peak_mb": wrapper_mb,
        "purpose_disk_gb": disk_gb,
        "cache_bytes": cache_bytes,
        "pools_used": list(pools_used),
        "lock_wait_ms": 0,
        "max_vm_pressure_level": 1,
        "idle_gate": _passing_gate(max(wall, 0.5)),
        "correctness": corr,
    }


def _make_passing_dataset():
    sha_a = "a" * 64
    sha_b = "b" * 64
    gib = 1024 ** 3
    orders = [
        ["A", "B0", "B1"],
        ["B0", "B1", "A"],
        ["B1", "A", "B0"],
        ["A", "B1", "B0"],
        ["B0", "A", "B1"],
        ["B1", "B0", "A"],
    ]
    run_counter = [1]

    def next_id():
        v = run_counter[0]
        run_counter[0] += 1
        return v

    def make_scen(a_w, a_c, b0_w, b0_c, b1_w, b1_c, is_s2=False, is_f3=False, has_cas=False, b1_cache_b=int(0.7 * gib)):
        pairs = []
        b1_pools = ["xcode-modules", "xcode-cas"] if has_cas else ["swiftpm"]
        base_pools = ["xcode-modules"] if has_cas else ["swiftpm"]
        for idx, order in enumerate(orders):
            jitter = 1.0 + ((idx % 3) - 1) * 0.01
            mk = (idx % 2 == 0) if is_s2 else None
            row = {
                "pair_index": idx,
                "order": list(order),
                "samples": {
                    "A": _sample(next_id(), a_w * jitter, a_c * jitter, 800.0, 4.8, 1.0, base_pools, mk, mk, is_f3, 0),
                    "B0": _sample(next_id(), b0_w * jitter, b0_c * jitter, 805.0, 5.2, 1.0, base_pools, mk, mk, is_f3, 0),
                    "B1": _sample(next_id(), b1_w * jitter, b1_c * jitter, 810.0, 5.5, 1.0, b1_pools, mk, mk, is_f3, b1_cache_b),
                },
            }
            if is_f3:
                row["f3_comparisons"] = {"B0_vs_A": True, "B1_vs_A": True}
            pairs.append(row)
        out = {"pairs": pairs}
        if is_s2:
            out["s2_rebalance_b1_cache_bytes"] = None
        return out

    def s5_warmup_rec(wall):
        return {
            "ledger_run_id": next_id(),
            "wall_s": wall,
            "exit_code": 0,
            "idle_gate": _passing_gate(wall),
            "correctness": {
                "exit_code": 0, "errors": 0, "warnings": 0, "warning_codes": [],
                "product_ok": True, "codesign_ok": True,
                "signing_id": "com.example.App", "team_id": "adhoc",
                "entitlements_sha256": "none",
                "macho_slices": {"arm64": {"platform": "MACOS", "minos": "14.0", "sdk": "27.3"}},
            },
        }

    s5_orders = [["A", "B"], ["B", "A"], ["A", "B"], ["B", "A"], ["A", "B"], ["B", "A"]]
    s5_pairs = []
    for idx, order in enumerate(s5_orders):
        def s5_fix_rec(seat, wall, mem, wrapper_mb, press=1):
            rid = next_id()
            start_ns = 100_000_000_000
            end_ns = start_ns + int(wall * 1e9)
            return {
                "seat": seat,
                "ledger_run_id": rid,
                "root_pid": 20000 + rid,
                "lock_wait_ms": 0,
                "wall_s": wall,
                "cpu_s": wall * 2.0,
                "wait4_cpu_s": wall * 2.0,
                "cpu_accounting_consistent": True,
                "low_cpu_magnitude": False,
                "missed_proc_reads": 0,
                "timed_out": False,
                "interrupted": False,
                "tree_peak_mb": mem,
                "wrapper_peak_mb": wrapper_mb,
                "purpose_disk_gb": 1.0,
                "vm_pressure_max": press,
                "max_vm_pressure_level": press,
                "start_monotonic_ns": start_ns,
                "end_monotonic_ns": end_ns,
                "pools_used": ["xcode-modules"],
                "correctness": {
                    "exit_code": 0, "errors": 0, "warnings": 1, "warning_codes": ["-Wunused-variable"],
                    "product_ok": True, "codesign_ok": True,
                    "signing_id": "com.example.App", "team_id": "adhoc",
                    "entitlements_sha256": "none",
                    "macho_slices": {"arm64": {"platform": "MACOS", "minos": "14.0", "sdk": "27.3"}},
                },
            }

        s5_pairs.append({
            "pair_index": idx,
            "order": list(order),
            "samples": {
                "A": {
                    "pair_wall_s": 24.0,
                    "overlap_s": 18.0,
                    "summed_tree_peak_mb": 2200.0,
                    "monitor_vm_pressure_max": 1,
                    "max_vm_pressure_level": 1,
                    "wrapper_peak_mb": 5.0,
                    "idle_gate": _passing_gate(),
                    "fixtures": {
                        "F1": s5_fix_rec("s5seat0", 24.0, 1200.0, 4.9, press=1),
                        "F2": s5_fix_rec("s5seat1", 18.0, 1000.0, 5.0, press=1),
                    },
                },
                "B": {
                    "pair_wall_s": 22.0,
                    "overlap_s": 17.0,
                    "summed_tree_peak_mb": 1700.0,
                    "monitor_vm_pressure_max": 1,
                    "max_vm_pressure_level": 1,
                    "wrapper_peak_mb": 5.4,
                    "idle_gate": _passing_gate(),
                    "fixtures": {
                        "F1": s5_fix_rec("s5seat0", 22.0, 950.0, 5.2, press=1),
                        "F2": s5_fix_rec("s5seat1", 17.0, 750.0, 5.4, press=1),
                    },
                },
            },
        })

    return {
        "schema_version": 3,
        "cache_limit_gb": 20,
        "session_invalid": False,
        "subjects": {
            "A": {"sha256": sha_a, "sha256_after": sha_a, "env": {"EYEBUILD_QUIET": "1"}},
            "B0": {"sha256": sha_b, "sha256_after": sha_b,
                   "env": {"EYEBUILD_QUIET": "1", "XBB_GOVERNOR": "0", "XBB_CAS": "0"}},
            "B1": {"sha256": sha_b, "sha256_after": sha_b,
                   "env": {"EYEBUILD_QUIET": "1", "XBB_CAS": "1", "XBB_CACHE_LIMIT_GB": "20"}},
            "B": {"sha256": sha_b, "sha256_after": sha_b,
                  "env": {"EYEBUILD_QUIET": "1", "XBB_CACHE_LIMIT_GB": "20"}},
        },
        "fixtures": {
            "F1": {"name": "xcode-badass-build", "commit": "cb68ad1"},
            "F2": {"name": "WeatherDesk", "commit": "cb68ad1"},
            "F3": {"name": "App3", "commit": "revision-A"},
        },
        "golden_parity": {
            "ran": True, "strict_mode": True, "allow_busy_host": False, "busy_host": False,
            "passed": True, "exit_code": 0, "qualifies_cutover": True, "failure_kind": "pass",
            "candidate_sha256": sha_b, "reference_sha256": sha_a,
        },
        "stall_tests": {"passed": True, "cases": ["T-stall-1", "T-stall-2", "T-stall-3", "T-stall-4", "T-stall-5"]},
        "micro": {
            "p1_startup": {
                "runs": 100, "interleaved": True,
                "interleaved_order": [["A", "B"] if i % 2 == 0 else ["B", "A"] for i in range(100)],
                "batch_duration_s": 2.4,
                "python_version": "3.14.0",
                "wait_method": "blocking_waitpid_timer_watchdog",
                "pairs": [{"A_ms": 14.0, "B_ms": 7.5} for _ in range(100)],
                "A_p50_ms": 14.0, "B_p50_ms": 7.5,
                "B_wrapper_peak_mb": 4.2,
                "B_wrapper_peak_samples_mb": [4.0, 4.1, 4.2, 4.0, 4.1],
                "B_wrapper_peak_sample_count": 5,
                "B_wrapper_peak_scope": "max_of_5_sampled_launches",
                "idle_gate": _passing_gate(2.4),
                "peak_idle_gate": _passing_gate(0.05),
                "peak_idle_gates": [_passing_gate(0.05) for _ in range(5)],
            },
            "p2_1gib_output": {
                "actual_payload_bytes": EXACT_P2_BYTES, "capture_active": True,
                "duration_s": 3.5, "wrapper_peak_mb": 6.8, "exit_code": 0,
                "idle_gate": _passing_gate(3.5),
            },
            "p3_silent_child": {
                "duration_s": 60.0, "wrapper_cpu_s": 0.015, "wrapper_peak_mb": 4.4,
                "exit_code": 0, "idle_gate": _passing_gate(60.0),
            },
        },
        "scenarios": {
            "F1": {
                "cache_after_warmup_bytes": int(0.4 * gib),
                "cache_after_s4_bytes": int(0.8 * gib),
                "max_observed_cache_bytes": int(0.9 * gib),
                "S1": make_scen(12.0, 50.0, 11.9, 49.5, 12.1, 50.2, b1_cache_b=int(0.5 * gib)),
                "S2": make_scen(3.0, 8.0, 3.0, 8.0, 3.02, 8.05, is_s2=True, b1_cache_b=int(0.6 * gib)),
                "S3": make_scen(0.8, 1.2, 0.78, 1.18, 0.79, 1.20, b1_cache_b=int(0.6 * gib)),
                "S4": make_scen(12.0, 50.0, 11.9, 49.5, 11.5, 48.0, b1_cache_b=int(0.8 * gib)),
            },
            "F2": {
                "cache_after_warmup_bytes": int(0.5 * gib),
                "cache_after_s4_bytes": int(1.0 * gib),
                "max_observed_cache_bytes": int(1.1 * gib),
                "S1": make_scen(8.0, 28.0, 8.0, 28.0, 8.1, 28.2, has_cas=True, b1_cache_b=int(0.6 * gib)),
                "S2": make_scen(2.2, 5.0, 2.2, 5.0, 2.22, 5.05, is_s2=True, has_cas=True, b1_cache_b=int(0.7 * gib)),
                "S3": make_scen(0.9, 1.4, 0.89, 1.38, 0.90, 1.40, has_cas=True, b1_cache_b=int(0.7 * gib)),
                "S4": make_scen(8.0, 28.0, 8.0, 28.0, 4.8, 16.0, has_cas=True, b1_cache_b=int(1.0 * gib)),
            },
            "F3": {
                "cache_after_warmup_bytes": int(0.6 * gib),
                "cache_after_s4_bytes": int(1.2 * gib),
                "max_observed_cache_bytes": int(1.3 * gib),
                "S1": make_scen(18.0, 80.0, 18.1, 80.2, 18.2, 80.5, is_f3=True, has_cas=True, b1_cache_b=int(0.7 * gib)),
                "S2": make_scen(5.5, 14.0, 5.5, 14.0, 5.55, 14.1, is_s2=True, is_f3=True, has_cas=True, b1_cache_b=int(0.8 * gib)),
                "S3": make_scen(4.2, 6.0, 4.18, 5.95, 4.22, 6.02, is_f3=True, has_cas=True, b1_cache_b=int(0.8 * gib)),
                "S4": make_scen(18.0, 80.0, 18.0, 80.0, 10.5, 45.0, is_f3=True, has_cas=True, b1_cache_b=int(1.2 * gib)),
            },
        },
        "contended_s5": {
            "fixtures": ["F1", "F2"],
            "warmups": {
                "A": {"F1": s5_warmup_rec(12.0), "F2": s5_warmup_rec(8.0)},
                "B": {"F1": s5_warmup_rec(12.0), "F2": s5_warmup_rec(8.0)},
            },
            "pairs": s5_pairs,
        },
    }


def _expect_incomplete(dataset, label, cases):
    try:
        res = evaluate(dataset)
        if res["exit_code"] == 2 and res["verdict"] == "INCOMPLETE":
            cases.append((label, f"INCOMPLETE ({res.get('reason', '')})", 2))
            return res
        raise AssertionError(f"{label}: expected exit 2 INCOMPLETE, got {res}")
    except IncompleteEvidence as exc:
        cases.append((label, f"INCOMPLETE ({exc})", 2))
        return None


def _make_core_dataset():
    data = _make_passing_dataset()
    data["collection_mode"] = "targeted_core"
    data["subjects"] = {k: data["subjects"][k] for k in CORE_SUBJECTS}
    for fixture, scens in CORE_SCENARIOS.items():
        full = data["scenarios"][fixture]
        selected = data["scenarios"][fixture] = {sc: full[sc] for sc in scens}
        for scen in scens:
            for idx, pair in enumerate(selected[scen]["pairs"]):
                pair["order"] = ["A", "B"] if idx % 2 == 0 else ["B", "A"]
                rows = pair["samples"]
                pair["samples"] = {"A": rows["A"], "B": rows["B0"]}
                if fixture == "F3":
                    pair["f3_comparisons"] = {"B_vs_A": True}
        s1 = selected["S1"]
        selected["warmups"] = copy.deepcopy(s1["pairs"][0]["samples"])
        if fixture == "F3":
            selected["warmup_verifier"] = True
        if fixture == "F2":
            slow = s1["pairs"][0]["samples"]["A"]
            slow["wall_s"] *= 1.2
            slow["idle_gate"] = _passing_gate(slow["wall_s"])
        walls = [pair["samples"]["A"]["wall_s"] for pair in s1["pairs"]]
        s1["a_s1_spread"] = (max(walls) - min(walls)) / statistics.median(walls)
    return data


def run_self_test():
    cases = []

    d_pass = _make_passing_dataset()
    res = evaluate(d_pass)
    if not (res["exit_code"] == 0 and res["verdict"] == "PASS" and res["g3_cas_gate"]["passed"] is True):
        raise AssertionError(f"pass failed: {res}")
    cases.append(("pass", res["verdict"], res["exit_code"]))

    # Regression & missed claims
    d_reg = copy.deepcopy(d_pass)
    for p in d_reg["scenarios"]["F2"]["S1"]["pairs"]:
        p["samples"]["B0"]["wall_s"] *= 1.08
        p["samples"]["B0"]["idle_gate"] = _passing_gate(p["samples"]["B0"]["wall_s"])
    res = evaluate(d_reg)
    if not (res["exit_code"] == 1 and res["verdict"] == "REGRESSION"):
        raise AssertionError(res)
    cases.append(("regression_wall", res["verdict"], res["exit_code"]))

    d_miss = copy.deepcopy(d_pass)
    for p in d_miss["scenarios"]["F2"]["S4"]["pairs"]:
        p["samples"]["B1"]["wall_s"] = p["samples"]["A"]["wall_s"] * 0.95
        p["samples"]["B1"]["idle_gate"] = _passing_gate(p["samples"]["B1"]["wall_s"])
        p["samples"]["B1"]["cpu_s"] = p["samples"]["A"]["cpu_s"] * 0.95
        p["samples"]["B1"]["wait4_cpu_s"] = p["samples"]["B1"]["cpu_s"]
    res = evaluate(d_miss)
    if not (res["exit_code"] == 1 and res["verdict"] == "TARGET_NOT_MET" and res["g3_cas_gate"]["status"] == "ineffective"):
        raise AssertionError(res)
    cases.append(("missed_claim_p4_ineffective", res["verdict"], res["exit_code"]))

    # C1, C3, H5 strict C4 parity_fail (exact producer shape -> FAIL exit 1!), H4 S5 warn fail, H3 F3 per-comparison fail
    d_c1 = copy.deepcopy(d_pass)
    d_c1["scenarios"]["F2"]["S1"]["pairs"][0]["samples"]["B1"]["correctness"]["warning_codes"] = ["-Wunused-variable"]
    res = evaluate(d_c1)
    if not (res["exit_code"] == 1 and res["verdict"] == "FAIL" and res["performance"] is None):
        raise AssertionError(res)
    cases.append(("C1_warning_mismatch_fail", res["verdict"], res["exit_code"]))

    d_c4_strict = copy.deepcopy(d_pass)
    d_c4_strict["golden_parity"].update(passed=False, exit_code=1, qualifies_cutover=False, failure_kind="parity_fail")
    res = evaluate(d_c4_strict)
    if not (res["exit_code"] == 1 and res["verdict"] == "FAIL" and res["correctness"]["failures"][0]["check"] == "C4"):
        raise AssertionError(f"H5 strict C4 parity_fail misclassified: {res}")
    cases.append(("H5_C4_strict_parity_fail", res["verdict"], res["exit_code"]))

    d_c4_busy = copy.deepcopy(d_pass)
    d_c4_busy["golden_parity"].update(passed=False, exit_code=2, busy_host=True, qualifies_cutover=False, failure_kind="busy_host")
    _expect_incomplete(d_c4_busy, "H5_C4_busy_host_incomplete", cases)

    d_c4_diag = copy.deepcopy(d_pass)
    d_c4_diag["golden_parity"].update(
        strict_mode=False, allow_busy_host=True, passed=True, exit_code=0,
        qualifies_cutover=False, failure_kind="diag_busy_pass",
    )
    _expect_incomplete(d_c4_diag, "H5_C4_diagnostic_incomplete", cases)

    d_c4_infra = copy.deepcopy(d_pass)
    d_c4_infra["golden_parity"].update(
        passed=False, exit_code=1, qualifies_cutover=False, failure_kind="infra_error",
    )
    _expect_incomplete(d_c4_infra, "H5_C4_infra_error_incomplete", cases)

    d_h7_golden_sha = copy.deepcopy(d_pass)
    d_h7_golden_sha["golden_parity"]["candidate_sha256"] = "c" * 64
    _expect_incomplete(d_h7_golden_sha, "H7_golden_candidate_sha_mismatch", cases)

    d_h7_ref_sha = copy.deepcopy(d_pass)
    d_h7_ref_sha["golden_parity"]["reference_sha256"] = "d" * 64
    _expect_incomplete(d_h7_ref_sha, "H7_golden_reference_sha_mismatch", cases)

    # H3: Producer-to-evaluator test for indented/tab/ANSI 6th warning code mismatch + 0-byte log guard
    import importlib.util, tempfile
    bh_spec = importlib.util.spec_from_file_location("bench_host_mod", Path(__file__).resolve().parent / "bench-host.py")
    bh_mod = importlib.util.module_from_spec(bh_spec)
    bh_spec.loader.exec_module(bh_mod)
    with tempfile.TemporaryDirectory() as td:
        tdp = Path(td)
        base_5 = "\n".join(f"File{i}.swift:{i}:1: warning: msg [-Wwarn-{i}]" for i in range(1, 6))
        log_a = tdp / "a.log"
        log_b = tdp / "b.log"
        log_empty = tdp / "empty.log"
        log_a.write_text(base_5 + "\n  \t\x1b[33mwarning: indented ansi [#SixthA]\x1b[0m\t \n")
        log_b.write_text(base_5 + "\n  \t\x1b[33mwarning: indented ansi [#SixthB]\x1b[0m\t \n")
        log_colon_a = tdp / "colon_a.log"
        log_colon_b = tdp / "colon_b.log"
        log_colon_a.write_text(base_5 + "\n\x1b[38:2::255:0:0mwarning: issue [#SixthA]\x1b[0m\n")
        log_colon_b.write_text(base_5 + "\n\x1b[38:2::255:0:0mwarning: issue [#SixthB]\x1b[0m\n")
        log_empty.write_text("")
        codes_a = bh_mod.extract_log_warning_codes(log_a, expected_warnings=6, expected_codes=[f"-Wwarn-{i}" for i in range(1, 6)])
        codes_b = bh_mod.extract_log_warning_codes(log_b, expected_warnings=6, expected_codes=[f"-Wwarn-{i}" for i in range(1, 6)])
        if "#SixthA" not in codes_a or "#SixthB" not in codes_b:
            raise AssertionError(f"H3 indented/tab/ANSI 6th warning missed: a={codes_a} b={codes_b}")
        colon_a = bh_mod.extract_log_warning_codes(log_colon_a, expected_warnings=6, expected_codes=[f"-Wwarn-{i}" for i in range(1, 6)])
        colon_b = bh_mod.extract_log_warning_codes(log_colon_b, expected_warnings=6, expected_codes=[f"-Wwarn-{i}" for i in range(1, 6)])
        if "#SixthA" not in colon_a or "#SixthB" not in colon_b:
            raise AssertionError(f"H3 colon-CSI 6th warning missed: a={colon_a} b={colon_b}")
        try:
            bh_mod.extract_log_warning_codes(log_empty, expected_warnings=1, expected_codes=["-Wwarn-1"])
            raise AssertionError("H3 empty log with reported warnings was not rejected")
        except bh_mod.BenchmarkIncompleteError:
            cases.append(("H3_empty_log_with_warnings_guard", "INCOMPLETE (0-byte log rejected)", 2))
        d_6th = copy.deepcopy(d_pass)
        d_6th["scenarios"]["F2"]["S1"]["pairs"][0]["samples"]["A"]["correctness"]["warnings"] = 6
        d_6th["scenarios"]["F2"]["S1"]["pairs"][0]["samples"]["B1"]["correctness"]["warnings"] = 6
        d_6th["scenarios"]["F2"]["S1"]["pairs"][0]["samples"]["A"]["correctness"]["warning_codes"] = codes_a
        d_6th["scenarios"]["F2"]["S1"]["pairs"][0]["samples"]["B0"]["correctness"]["warnings"] = 6
        d_6th["scenarios"]["F2"]["S1"]["pairs"][0]["samples"]["B0"]["correctness"]["warning_codes"] = codes_a
        d_6th["scenarios"]["F2"]["S1"]["pairs"][0]["samples"]["B1"]["correctness"]["warning_codes"] = codes_b
        res_6th = evaluate(d_6th)
        if not (res_6th["exit_code"] == 1 and res_6th["verdict"] == "FAIL" and res_6th["correctness"]["failures"][0]["check"] == "C1"):
            raise AssertionError(f"H3 6th warning mismatch not caught by C1: {res_6th}")
        cases.append(("H3_6th_indented_tab_ansi_C1_fail", res_6th["verdict"], res_6th["exit_code"]))

        d_colon = copy.deepcopy(d_pass)
        for sk, cset in (("A", colon_a), ("B0", colon_a), ("B1", colon_b)):
            d_colon["scenarios"]["F2"]["S1"]["pairs"][0]["samples"][sk]["correctness"]["warnings"] = 6
            d_colon["scenarios"]["F2"]["S1"]["pairs"][0]["samples"][sk]["correctness"]["warning_codes"] = cset
        res_colon = evaluate(d_colon)
        if not (res_colon["exit_code"] == 1 and res_colon["verdict"] == "FAIL" and res_colon["correctness"]["failures"][0]["check"] == "C1"):
            raise AssertionError(f"H3 colon-CSI 6th warning mismatch not caught by C1: {res_colon}")
        cases.append(("H3_6th_colon_csi_C1_fail", res_colon["verdict"], res_colon["exit_code"]))

    d_f3_comp = copy.deepcopy(d_pass)
    d_f3_comp["scenarios"]["F3"]["S4"]["pairs"][0]["f3_comparisons"]["B1_vs_A"] = False
    res = evaluate(d_f3_comp)
    if not (res["exit_code"] == 1 and res["verdict"] == "FAIL"):
        raise AssertionError(res)
    cases.append(("H3_F3_B1_vs_A_fail", res["verdict"], res["exit_code"]))

    # H1 partial matrix, missing xcode-cas pool proof, missing fixture meta
    d_no_f3 = copy.deepcopy(d_pass)
    del d_no_f3["scenarios"]["F3"]
    r_no_f3 = _expect_incomplete(d_no_f3, "H1_omit_F3", cases)
    if not (r_no_f3 and r_no_f3["g3_cas_gate"]["passed"] is False and "F1" in r_no_f3.get("diagnostic_ratios", {})):
        raise AssertionError(r_no_f3)

    d_no_b1 = copy.deepcopy(d_pass)
    for p in d_no_b1["scenarios"]["F1"]["S1"]["pairs"]:
        del p["samples"]["B1"]
    _expect_incomplete(d_no_b1, "H1_omit_B1_S1", cases)

    d_no_cas_pool = copy.deepcopy(d_pass)
    d_no_cas_pool["scenarios"]["F2"]["S4"]["pairs"][0]["samples"]["B1"]["pools_used"] = ["xcode-modules"]
    _expect_incomplete(d_no_cas_pool, "H1_H3_missing_xcode_cas_pool", cases)

    d_empty_fix = copy.deepcopy(d_pass)
    d_empty_fix["fixtures"] = {}
    _expect_incomplete(d_empty_fix, "H1_M7_empty_fixtures_meta", cases)

    # H3 arch-indexed slices & literal "not set" team_id
    d_bad_team = copy.deepcopy(d_pass)
    d_bad_team["scenarios"]["F2"]["S1"]["pairs"][0]["samples"]["A"]["correctness"]["team_id"] = "not set"
    _expect_incomplete(d_bad_team, "H3_team_not_set_rejected", cases)

    d_slice_swap = copy.deepcopy(d_pass)
    d_slice_swap["scenarios"]["F2"]["S1"]["pairs"][0]["samples"]["B0"]["correctness"]["macho_slices"] = {
        "x86_64": {"platform": "MACOS", "minos": "14.0", "sdk": "27.3"}
    }
    res = evaluate(d_slice_swap)
    if not (res["exit_code"] == 1 and res["verdict"] == "FAIL"):
        raise AssertionError(res)
    cases.append(("H3_arch_slice_mismatch_fail", res["verdict"], res["exit_code"]))

    # H4/M3 S5 endpoint reconciliation: non-overlapping endpoints, duplicate ledger IDs, end pressure 2
    d_s5_no_ov = copy.deepcopy(d_pass)
    d_s5_no_ov["contended_s5"]["pairs"][0]["samples"]["B"]["fixtures"]["F2"]["start_monotonic_ns"] = 200_000_000_000
    d_s5_no_ov["contended_s5"]["pairs"][0]["samples"]["B"]["fixtures"]["F2"]["end_monotonic_ns"] = 217_000_000_000
    _expect_incomplete(d_s5_no_ov, "H4_M3_s5_nonoverlapping_endpoints", cases)

    d_s5_dup_id = copy.deepcopy(d_pass)
    f1_id = d_s5_dup_id["contended_s5"]["pairs"][0]["samples"]["B"]["fixtures"]["F1"]["ledger_run_id"]
    d_s5_dup_id["contended_s5"]["pairs"][0]["samples"]["B"]["fixtures"]["F2"]["ledger_run_id"] = f1_id
    _expect_incomplete(d_s5_dup_id, "H4_M3_s5_duplicate_ledger_id", cases)

    d_s5_p2 = copy.deepcopy(d_pass)
    d_s5_p2["contended_s5"]["pairs"][0]["samples"]["A"]["idle_gate"]["vm_pressure_end"] = 2
    _expect_incomplete(d_s5_p2, "H4_s5_end_pressure_2", cases)

    d_s5_mask = copy.deepcopy(d_pass)
    d_s5_mask["contended_s5"]["pairs"][0]["samples"]["B"]["fixtures"]["F1"]["vm_pressure_max"] = 4
    d_s5_mask["contended_s5"]["pairs"][0]["samples"]["B"]["fixtures"]["F1"]["max_vm_pressure_level"] = 4
    _expect_incomplete(d_s5_mask, "H4_s5_child_pressure_4_masked", cases)

    d_s5_cwall = copy.deepcopy(d_pass)
    d_s5_cwall["contended_s5"]["pairs"][0]["samples"]["B"]["fixtures"]["F1"]["wall_s"] = 19.0
    _expect_incomplete(d_s5_cwall, "H4_M3_s5_child_wall_mismatch", cases)

    d_s5_wrong_fix = copy.deepcopy(d_pass)
    d_s5_wrong_fix["contended_s5"]["fixtures"] = ["F2", "F3"]
    _expect_incomplete(d_s5_wrong_fix, "H1_s5_wrong_fixture_pair_F2_F3", cases)

    d_s5_no_wu = copy.deepcopy(d_pass)
    del d_s5_no_wu["contended_s5"]["warmups"]
    _expect_incomplete(d_s5_no_wu, "H4_M3_s5_missing_warmups", cases)

    # M1 monitor gap > 3s & P1/P2 missing probe coverage on >= 2s duration
    d_m1_gap = copy.deepcopy(d_pass)
    d_m1_gap["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["A"]["idle_gate"]["max_probe_gap_s"] = 4.5
    _expect_incomplete(d_m1_gap, "M1_monitor_probe_gap_exceeded", cases)

    d_m1_p1_cov = copy.deepcopy(d_pass)
    d_m1_p1_cov["micro"]["p1_startup"]["idle_gate"]["probe_count"] = 0
    _expect_incomplete(d_m1_p1_cov, "M1_M4_p1_missing_probe_coverage", cases)

    d_m1_p2_cov = copy.deepcopy(d_pass)
    d_m1_p2_cov["micro"]["p2_1gib_output"]["idle_gate"]["probe_count"] = 0
    _expect_incomplete(d_m1_p2_cov, "M1_M4_p2_missing_probe_coverage", cases)

    # Pass-4 M1/M4: impossible monitor coverage & P1 serial-sum lower bound & elapsed span
    d_m1_imposs = copy.deepcopy(d_pass)
    d_m1_imposs["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["A"]["idle_gate"]["elapsed_s"] = 20.0
    d_m1_imposs["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["A"]["idle_gate"]["probe_count"] = 1
    d_m1_imposs["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["A"]["idle_gate"]["max_probe_gap_s"] = 1.0
    _expect_incomplete(d_m1_imposs, "M1_M4_impossible_monitor_coverage", cases)

    d_p1_serial = copy.deepcopy(d_pass)
    d_p1_serial["micro"]["p1_startup"]["batch_duration_s"] = 1.0
    d_p1_serial["micro"]["p1_startup"]["idle_gate"]["elapsed_s"] = 1.0
    d_p1_serial["micro"]["p1_startup"]["idle_gate"]["probe_count"] = 0
    _expect_incomplete(d_p1_serial, "M1_M4_p1_serial_sum_violation", cases)

    d_p1_span = copy.deepcopy(d_pass)
    d_p1_span["micro"]["p1_startup"]["idle_gate"]["elapsed_s"] = 1.0
    _expect_incomplete(d_p1_span, "M1_M4_p1_monitor_elapsed_too_short", cases)

    # Pass-5 exact boundary cases: 2.05s serial sum w/ 1.98s batch & 0 probes; 3.5s P2 w/ 1 probe & 1.0s gap; S2[0] False
    d_p1_205 = copy.deepcopy(d_pass)
    d_p1_205["micro"]["p1_startup"]["pairs"] = [{"A_ms": 13.0, "B_ms": 7.5} for _ in range(100)]
    d_p1_205["micro"]["p1_startup"]["A_p50_ms"] = 13.0
    d_p1_205["micro"]["p1_startup"]["B_p50_ms"] = 7.5
    d_p1_205["micro"]["p1_startup"]["batch_duration_s"] = 1.98
    d_p1_205["micro"]["p1_startup"]["idle_gate"]["elapsed_s"] = 1.98
    d_p1_205["micro"]["p1_startup"]["idle_gate"]["probe_count"] = 0
    d_p1_205["micro"]["p1_startup"]["idle_gate"]["max_probe_gap_s"] = 1.98
    _expect_incomplete(d_p1_205, "M1_M4_p1_2_05s_serial_zero_probes", cases)

    d_p2_tight = copy.deepcopy(d_pass)
    d_p2_tight["micro"]["p2_1gib_output"]["duration_s"] = 3.5
    d_p2_tight["micro"]["p2_1gib_output"]["idle_gate"]["elapsed_s"] = 3.5
    d_p2_tight["micro"]["p2_1gib_output"]["idle_gate"]["probe_count"] = 1
    d_p2_tight["micro"]["p2_1gib_output"]["idle_gate"]["max_probe_gap_s"] = 1.0
    _expect_incomplete(d_p2_tight, "M1_M4_p2_3_5s_1probe_1s_gap", cases)

    d_s2_start_false = copy.deepcopy(d_pass)
    for idx, p in enumerate(d_s2_start_false["scenarios"]["F2"]["S2"]["pairs"]):
        mk = (idx % 2 == 1)
        for sk in ("A", "B0", "B1"):
            p["samples"][sk]["correctness"]["marker_expected"] = mk
            p["samples"][sk]["correctness"]["marker_present"] = mk
    _expect_incomplete(d_s2_start_false, "M5_s2_starts_false_rejected", cases)

    # Pass-4 M5: non-alternating S2 markers & odd 7-pair S2 missing/invalid/valid rebalance
    d_s2_nonalt = copy.deepcopy(d_pass)
    for sk in ("A", "B0", "B1"):
        d_s2_nonalt["scenarios"]["F2"]["S2"]["pairs"][1]["samples"][sk]["correctness"]["marker_expected"] = True
        d_s2_nonalt["scenarios"]["F2"]["S2"]["pairs"][1]["samples"][sk]["correctness"]["marker_present"] = True
    _expect_incomplete(d_s2_nonalt, "M5_s2_non_alternating_markers", cases)

    d_s2_odd_missing = copy.deepcopy(d_pass)
    extra_p = copy.deepcopy(d_s2_odd_missing["scenarios"]["F2"]["S2"]["pairs"][0])
    extra_p["pair_index"] = 6
    extra_p["order"] = ["A", "B0", "B1"]
    d_s2_odd_missing["scenarios"]["F2"]["S2"]["pairs"].append(extra_p)
    _expect_incomplete(d_s2_odd_missing, "M5_odd_s2_missing_rebalance", cases)

    d_s2_odd_ok = copy.deepcopy(d_s2_odd_missing)
    gib_val = 1024 ** 3
    d_s2_odd_ok["scenarios"]["F2"]["S2"]["s2_rebalance"] = {
        sk: {
            "ledger_run_id": 9000 + i,
            "wall_s": 2.2,
            "cache_bytes": int(0.8 * gib_val) if sk == "B1" else 0,
            "pools_used": ["xcode-modules", "xcode-cas"] if sk == "B1" else ["xcode-modules"],
            "idle_gate": _passing_gate(2.2),
            "correctness": {
                "exit_code": 0, "errors": 0, "warnings": 0, "warning_codes": [],
                "product_ok": True, "codesign_ok": True,
                "signing_id": "com.example.App", "team_id": "adhoc",
                "entitlements_sha256": "none",
                "macho_slices": {"arm64": {"platform": "MACOS", "minos": "14.0", "sdk": "27.3"}},
                "marker_expected": False, "marker_present": False,
            },
        }
        for i, sk in enumerate(("A", "B0", "B1"))
    }
    res_odd_ok = evaluate(d_s2_odd_ok)
    if not (res_odd_ok["exit_code"] == 0 and res_odd_ok["verdict"] == "PASS"):
        raise AssertionError(f"M5 odd S2 with valid rebalance failed: {res_odd_ok}")
    cases.append(("M5_odd_s2_valid_rebalance_pass", res_odd_ok["verdict"], res_odd_ok["exit_code"]))

    d_s2_odd_spike = copy.deepcopy(d_s2_odd_ok)
    d_s2_odd_spike["scenarios"]["F2"]["S2"]["s2_rebalance"]["B1"]["cache_bytes"] = int(25 * gib_val)
    _expect_incomplete(d_s2_odd_spike, "M5_odd_s2_rebalance_exceeds_max_obs", cases)

    # Pass-6 Low 2: Reject stray non-null s2_rebalance when final S2 pair already ended reverted (False).
    d_s2_stray = copy.deepcopy(d_pass)
    d_s2_stray["scenarios"]["F2"]["S2"]["s2_rebalance"] = copy.deepcopy(d_s2_odd_ok["scenarios"]["F2"]["S2"]["s2_rebalance"])
    _expect_incomplete(d_s2_stray, "M5_stray_s2_rebalance_when_reverted", cases)

    # M2 timed_out sample rejected, derived CPU mismatch rejected if tampered, surfaced when accurate
    d_m2_to = copy.deepcopy(d_pass)
    d_m2_to["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["B0"]["timed_out"] = True
    _expect_incomplete(d_m2_to, "M2_timed_out_sample_rejected", cases)

    d_m2_tamper = copy.deepcopy(d_pass)
    d_m2_tamper["scenarios"]["F1"]["S3"]["pairs"][0]["samples"]["B0"]["cpu_s"] = 1.0
    d_m2_tamper["scenarios"]["F1"]["S3"]["pairs"][0]["samples"]["B0"]["wait4_cpu_s"] = 1.3
    d_m2_tamper["scenarios"]["F1"]["S3"]["pairs"][0]["samples"]["B0"]["cpu_accounting_consistent"] = True
    _expect_incomplete(d_m2_tamper, "M2_derived_cpu_flag_tampered", cases)

    d_m2_cpu = copy.deepcopy(d_pass)
    d_m2_cpu["scenarios"]["F1"]["S3"]["pairs"][0]["samples"]["B0"]["cpu_s"] = 0.01
    d_m2_cpu["scenarios"]["F1"]["S3"]["pairs"][0]["samples"]["B0"]["wait4_cpu_s"] = 0.04
    d_m2_cpu["scenarios"]["F1"]["S3"]["pairs"][0]["samples"]["B0"]["cpu_accounting_consistent"] = False
    d_m2_cpu["scenarios"]["F1"]["S3"]["pairs"][0]["samples"]["B0"]["low_cpu_magnitude"] = True
    res_w = evaluate(d_m2_cpu)
    if not (len(res_w["cpu_crosscheck_warnings"]) == 1 and "low_cpu_magnitude" in res_w["cpu_crosscheck_warnings"][0]):
        raise AssertionError(res_w)
    cases.append(("M2_cpu_mismatch_low_mag_surfaced", "WARN_SURFACED", res_w["exit_code"]))

    # M4 exact P2 payload size (short by 1 byte -> incomplete!)
    d_m4_short = copy.deepcopy(d_pass)
    d_m4_short["micro"]["p2_1gib_output"]["actual_payload_bytes"] = EXACT_P2_BYTES - 1
    _expect_incomplete(d_m4_short, "M4_p2_short_payload_rejected", cases)

    # M5 cache_limit_gb mismatch, out-of-range cap, sample cache_bytes > max_observed, P6 growth exceeded
    d_m5_env = copy.deepcopy(d_pass)
    d_m5_env["subjects"]["B1"]["env"]["XBB_CACHE_LIMIT_GB"] = "40"
    _expect_incomplete(d_m5_env, "M5_cache_limit_env_mismatch", cases)

    d_m5_cap = copy.deepcopy(d_pass)
    d_m5_cap["cache_limit_gb"] = MAX_CACHE_LIMIT_GB + 1
    _expect_incomplete(d_m5_cap, "M5_cache_limit_above_max_rejected", cases)

    d_m5_spike = copy.deepcopy(d_pass)
    d_m5_spike["scenarios"]["F2"]["S2"]["pairs"][0]["samples"]["B1"]["cache_bytes"] = int(25 * (1024 ** 3))
    _expect_incomplete(d_m5_spike, "M5_sample_cache_exceeds_max_obs", cases)

    d_m5_p6 = copy.deepcopy(d_pass)
    d_m5_p6["scenarios"]["F2"]["cache_after_s4_bytes"] = int(2.5 * (1024 ** 3))
    d_m5_p6["scenarios"]["F2"]["max_observed_cache_bytes"] = int(2.6 * (1024 ** 3))
    res_p6 = evaluate(d_m5_p6)
    if not (res_p6["exit_code"] == 1 and "P6" in res_p6["missed_claims"]):
        raise AssertionError(res_p6)
    cases.append(("M5_P6_cache_growth_exceeded", res_p6["verdict"], res_p6["exit_code"]))

    # M7 bool-as-int pressure, string "false" stall_tests, huge int overflow, null pair, unhashable code
    d_m7_bool = copy.deepcopy(d_pass)
    d_m7_bool["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["A"]["idle_gate"]["vm_pressure_start"] = True
    _expect_incomplete(d_m7_bool, "M7_bool_as_int_pressure", cases)

    d_m7_p8 = copy.deepcopy(d_pass)
    d_m7_p8["stall_tests"]["passed"] = "false"
    _expect_incomplete(d_m7_p8, "M7_string_stall_tests_passed", cases)

    d_m7_ovf = copy.deepcopy(d_pass)
    d_m7_ovf["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["A"]["wall_s"] = 10 ** 400
    _expect_incomplete(d_m7_ovf, "M7_huge_int_overflow", cases)

    d_m7_null = copy.deepcopy(d_pass)
    d_m7_null["scenarios"]["F1"]["S1"]["pairs"][0] = None
    _expect_incomplete(d_m7_null, "M7_null_pair_entry", cases)

    d_m7_unhash = copy.deepcopy(d_pass)
    d_m7_unhash["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["A"]["correctness"]["warning_codes"] = [{"x": 1}]
    _expect_incomplete(d_m7_unhash, "M7_unhashable_warning_codes", cases)

    # Use the producer policy and the exact growth boundary on a real scenario record.
    dormant = copy.deepcopy(d_pass)
    dormant["idle_gate_policy"] = bh_mod.idle_gate_policy(60.0)
    gate = dormant["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["A"]["idle_gate"]
    gate.update(max_start_swap_pct=60.0, swap_used_pct_start=46.63, max_vm_pressure_level=1,
                swap_growth_mb=256.0, swap_growth_bytes=MAX_SWAP_GROWTH_BYTES)
    result = evaluate(dormant)
    if (result["exit_code"] != 0 or result["verdict"] != "PASS"
            or "max_start_swap_pct=60.0%" not in format_report(result)):
        raise AssertionError(result)
    cases.append(("dormant_swap_override_60_valid_pass", result["verdict"], result["exit_code"]))

    gate.update(swap_growth_bytes=MAX_SWAP_GROWTH_BYTES + 1, swap_growth_mb=256.0 + 1 / 1024**2)
    _expect_incomplete(dormant, "dormant_swap_override_growth_breach_rejected", cases)
    gate.update(swap_growth_bytes=0, swap_growth_mb=0.0, swap_used_pct_start=62.5)
    _expect_incomplete(dormant, "dormant_swap_override_exceeds_policy_rejected", cases)
    dormant["idle_gate_policy"]["max_start_swap_pct"] = 80.0
    gate.update(max_start_swap_pct=80.0, swap_used_pct_start=46.63)
    _expect_incomplete(dormant, "dormant_swap_override_above_75_cap_rejected", cases)

    # Early results must disclose a validated override without certifying unmeasured gates.
    policy = bh_mod.idle_gate_policy(60.0)
    for early in (evaluate(dict(d_c4_strict, idle_gate_policy=policy)),
                  evaluate(dict(d_no_f3, idle_gate_policy=policy)),
                  incomplete_result("missing evidence", dict(d_c4_busy, idle_gate_policy=policy)),
                  incomplete_result("malformed input", {"idle_gate_policy": policy})):
        if early.get("max_start_swap_pct") != 60.0 or "max_start_swap_pct=60.0%" not in format_report(early):
            raise AssertionError(early)
    if "max_start_swap_pct" in incomplete_result("invalid policy", dormant):
        raise AssertionError("disclosed an invalid override")

    # Exercise the collector's real gate with synthetic host probes only.
    from unittest.mock import patch
    contended = copy.deepcopy(d_pass)
    contended["idle_gate_policy"] = policy
    samples = contended["contended_s5"]["pairs"][0]["samples"]
    start = dict(_passing_gate(), idle_gate_policy=policy, swap_used_pct_start=46.63, swap_used_bytes_start=100)
    monitor = dict(worst_activity="noMatch", clean_shutdown=True, max_pressure=2, max_swap_bytes=100,
                   probe_count=25, elapsed_s=25.0, max_probe_gap_s=1.05)
    with patch.object(bh_mod, "check_build_activity", return_value=("noMatch", [])), \
            patch.object(bh_mod, "read_vm_pressure_level", return_value=1), \
            patch.object(bh_mod, "read_swap_used_bytes", return_value=100):
        if bh_mod.finalize_idle_gate(start, monitor)["passed"]:
            raise AssertionError("strict collector accepted mid-run pressure 2")
        for sample in samples.values():
            sample["idle_gate"] = bh_mod.finalize_idle_gate(start, monitor, require_normal_mid_run_pressure=False)
            sample.update(monitor_vm_pressure_max=2, max_vm_pressure_level=2)
    samples["A"]["fixtures"]["F2"].update(vm_pressure_max=2, max_vm_pressure_level=2)
    res = evaluate(contended)
    p7 = res["claims"]["P7"]
    if (res["exit_code"] != 0 or res["verdict"] != "PASS" or not p7["passed"]
            or not p7["no_critical_pressure_level_4"] or p7["b_max_vm_pressure_level"] != 2):
        raise AssertionError(res)
    cases.append(("S5_mid_pressure_2_pass", res["verdict"], res["exit_code"]))

    # The child can observe a critical peak between the monitor's 1 Hz probes.
    b = samples["B"]
    b["fixtures"]["F1"].update(vm_pressure_max=4, max_vm_pressure_level=4)
    b["max_vm_pressure_level"] = b["idle_gate"]["max_vm_pressure_level"] = 4
    res = evaluate(contended)
    p7 = res["claims"]["P7"]
    if (res["exit_code"] != 1 or res["verdict"] != "TARGET_NOT_MET" or res["missed_claims"] != ["P7"]
            or p7["no_critical_pressure_level_4"] or p7["b_max_vm_pressure_level"] != 4):
        raise AssertionError(res)
    cases.append(("S5_B_child_pressure_4_misses_P7", res["verdict"], res["exit_code"]))

    for level in (0, 3, True, 2.0, None):
        if bh_mod.valid_mid_run_pressure(level, require_normal_mid_run_pressure=False):
            raise AssertionError(f"S5 collector accepted pressure {level!r}")
        b["idle_gate"]["max_vm_pressure_level"] = level
        try:
            evaluate(contended)
        except IncompleteEvidence as exc:
            if "invalid max_vm_pressure_level" not in str(exc):
                raise
        else:
            raise AssertionError(f"S5 evaluator accepted pressure {level!r}")
    strict = copy.deepcopy(d_pass)
    strict["micro"]["p2_1gib_output"]["idle_gate"]["max_vm_pressure_level"] = 2
    _expect_incomplete(strict, "P2_mid_pressure_2_rejected", cases)
    if "invalid max_vm_pressure_level=2" not in cases[-1][1]:
        raise AssertionError(cases[-1])

    loaded = copy.deepcopy(d_pass)
    load_policy = loaded["idle_gate_policy"] = bh_mod.idle_gate_policy(60.0, 5.0)
    loaded["golden_parity"].update(max_loadavg_1m=5.0, load_override_authorized=True)
    load_gate = loaded["micro"]["p1_startup"]["idle_gate"]
    load_gate.update(loadavg_1m=3.4, max_start_loadavg_1m=5.0)
    res = evaluate(loaded)
    if res["exit_code"] != 0 or res["verdict"] != "PASS":
        raise AssertionError(res)
    for outcome in (res, evaluate(dict(d_c4_strict, idle_gate_policy=load_policy)),
                    evaluate(dict(d_no_f3, idle_gate_policy=load_policy)),
                    incomplete_result("missing evidence", loaded)):
        if "max_start_loadavg_1m=5.0" not in format_report(outcome):
            raise AssertionError(outcome)
    cases.append(("load_override_5_pass", res["verdict"], res["exit_code"]))

    load_gate["loadavg_1m"] = 5.0
    _expect_incomplete(loaded, "load_at_limit_rejected", cases)
    load_gate["loadavg_1m"] = 3.4
    for invalid in (1.99, 5.01, True, float("nan"), float("inf")):
        load_policy["max_start_loadavg_1m"] = invalid
        _expect_incomplete(loaded, f"load_policy_{invalid}_rejected", cases)
        if "max_start_loadavg_1m" in incomplete_result("invalid policy", loaded):
            raise AssertionError("disclosed an invalid load limit")
    load_policy["max_start_loadavg_1m"] = 5.0
    load_policy["load_override_authorized"] = False
    _expect_incomplete(loaded, "load_override_flag_mismatch", cases)
    load_policy["load_override_authorized"] = True
    load_gate["max_start_loadavg_1m"] = 4.0
    _expect_incomplete(loaded, "load_sample_mismatch", cases)
    load_gate["max_start_loadavg_1m"] = 5.0
    loaded["golden_parity"]["max_loadavg_1m"] = 4.0
    _expect_incomplete(loaded, "load_golden_mismatch", cases)

    for name, team, base, suffix, expected in (
        ("adhoc_uuid_same_base", "adhoc", "xbb", "b" * 32, "PASS"),
        ("adhoc_uuid_different_base", "adhoc", "other", "b" * 32, "FAIL"),
        ("signed_uuid_difference", "TEAM1", "xbb", "b" * 32, "FAIL"),
        ("adhoc_uuid_31_hex", "adhoc", "xbb", "b" * 31, "FAIL"),
        ("adhoc_uuid_33_hex", "adhoc", "xbb", "b" * 33, "FAIL"),
        ("adhoc_uuid_40_hex", "adhoc", "xbb", "b" * 40, "FAIL"),
    ):
        signed = _make_passing_dataset()
        rows = signed["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]
        for sk, row in rows.items():
            corr = row["correctness"]
            corr.update(team_id=team, signing_id="xbb-55554944" + "A" * 32)
            if sk == "B0":
                corr["signing_id"] = base + "-55554944" + suffix
        result = evaluate(signed)
        if (result["verdict"] != expected
                or (expected == "FAIL" and result["correctness"]["failures"][0]["check"] != "C2")):
            raise AssertionError(result)
        cases.append((name, expected, result["exit_code"]))

    core = _make_core_dataset()
    core["scenarios"]["F3"]["warmups"]["A"]["correctness"]["signing_id"] = "private.app"
    core["scenarios"]["F3"]["warmups"]["B"]["correctness"]["signing_id"] = "private.app"
    public = bh_mod.redact_for_publication(core)
    result = evaluate(public)
    if (result["exit_code"] != 0 or result["a_s1_spreads"]["F2"] <= 0.1
            or result["g3_cas_gate"]["passed"] or "private.app" in json.dumps(public)
            or set(result["claims"]) != {"P1", "P2", "P3", "P7"}
            or result["b_vs_a"]["F3"]["S2"]["wall_s"]["n"] != 6
            or "diagnostic only" not in format_report(result)):
        raise AssertionError(result)
    cases.append(("targeted_core_pass_F2_spread", result["verdict"], result["exit_code"]))

    with tempfile.TemporaryDirectory() as td:
        path = Path(td) / "core.json"
        path.write_text(json.dumps(public))
        for label, flags, code, verdict in (
            ("core_cli_missing_flag", [], 2, "INCOMPLETE"),
            ("core_cli_explicit_flag", ["--targeted-core"], 0, "PASS"),
        ):
            proc = subprocess.run([sys.executable, "-B", __file__, "--json", *flags, str(path)],
                                  capture_output=True, text=True)
            output = json.loads(proc.stdout)
            if (proc.returncode != code or output["exit_code"] != code or output["verdict"] != verdict
                    or (not flags and output.get("reason") != "targeted_core evidence requires --targeted-core")):
                raise AssertionError((label, proc.returncode, output, proc.stderr))
            cases.append((label, verdict, code))

    for label, dataset, cold_zero in (
        ("full_cold_zero_non_object", _make_passing_dataset(), "bad"),
        ("full_cold_zero_bad_record", _make_passing_dataset(), {"A": None}),
        ("core_cold_zero_non_object", _make_core_dataset(), "bad"),
        ("core_cold_zero_excluded", _make_core_dataset(), {}),
    ):
        dataset["scenarios"]["F2"]["S1"]["cold_zero_info"] = cold_zero
        _expect_incomplete(dataset, label, cases)

    for fixture in ("F1", "F3"):
        invalid = _make_core_dataset()
        s1 = invalid["scenarios"][fixture]["S1"]
        a = s1["pairs"][0]["samples"]["A"]
        a["wall_s"] *= 1.2
        a["idle_gate"] = _passing_gate(a["wall_s"])
        walls = [p["samples"]["A"]["wall_s"] for p in s1["pairs"]]
        s1["a_s1_spread"] = (max(walls) - min(walls)) / statistics.median(walls)
        _expect_incomplete(invalid, f"targeted_core_{fixture}_spread", cases)

    for label, check in (("warning", "C1"), ("verifier", "C2"), ("marker", "C3"), ("critical", "P7")):
        invalid = _make_core_dataset()
        pair = invalid["scenarios"]["F3"]["S2"]["pairs"][0]
        corr = pair["samples"]["B"]["correctness"]
        if check == "C1":
            corr["warnings"] += 1
        elif check == "C2":
            pair["f3_comparisons"]["B_vs_A"] = False
        elif check == "C3":
            corr["marker_present"] = False
        else:
            sample = invalid["contended_s5"]["pairs"][0]["samples"]["B"]
            sample["fixtures"]["F1"].update(vm_pressure_max=4, max_vm_pressure_level=4)
            sample["max_vm_pressure_level"] = sample["idle_gate"]["max_vm_pressure_level"] = 4
        result = evaluate(invalid)
        failures = [f["check"] for f in result["correctness"]["failures"]] or result.get("missed_claims")
        if result["exit_code"] != 1 or failures != [check]:
            raise AssertionError(result)
        cases.append((f"targeted_core_{label}", result["verdict"], result["exit_code"]))

    invalid = _make_core_dataset()
    invalid["scenarios"]["F2"]["warmups"]["B"]["idle_gate"]["vm_pressure_end"] = 2
    _expect_incomplete(invalid, "targeted_core_warmup_pressure", cases)
    invalid = _make_core_dataset()
    del invalid["micro"]["p3_silent_child"]["idle_gate"]["max_vm_pressure_level"]
    _expect_incomplete(invalid, "targeted_core_missing_monitor_peak", cases)
    invalid = _make_core_dataset()
    invalid["scenarios"]["F2"]["S1"]["pairs"][0]["samples"]["B"]["max_vm_pressure_level"] = 2
    _expect_incomplete(invalid, "targeted_core_F2_sampler_pressure", cases)
    invalid = _make_core_dataset()
    invalid["scenarios"]["F2"]["S1"]["a_s1_spread"] = 0.0
    _expect_incomplete(invalid, "targeted_core_F2_spread_mismatch", cases)
    invalid = _make_core_dataset()
    invalid["subjects"]["B"]["env"]["XBB_CAS"] = "1"
    _expect_incomplete(invalid, "targeted_core_CAS_enabled", cases)
    invalid = _make_core_dataset()
    invalid["golden_parity"]["qualifies_cutover"] = False
    _expect_incomplete(invalid, "targeted_core_golden_required", cases)
    invalid = _make_core_dataset()
    del invalid["collection_mode"]
    _expect_incomplete(invalid, "targeted_core_cannot_pass_as_full", cases)
    _expect_incomplete(dict(d_pass, collection_mode="targeted_core"), "full_cannot_pass_as_core", cases)

    print("check-host-performance.py --self-test")
    for name, verdict, code in cases:
        print(f"  PASS {name:34s} -> exit={code} {verdict}")
    print(f"PASS: all {len(cases)} synthetic evaluation cases verified")
    return 0


def incomplete_result(reason, data=None):
    result = {"verdict": "INCOMPLETE", "exit_code": 2, "reason": reason,
              "g3_cas_gate": {"passed": False, "status": "incomplete"}}
    if isinstance(data, dict) and data.get("collection_mode") == "targeted_core":
        result["collection_mode"] = "targeted_core"
    if isinstance(data, dict) and "idle_gate_policy" in data:
        try:
            result.update(validate_idle_gate_policy(data))
        except IncompleteEvidence:
            pass  # Never disclose an unvalidated limit as the active policy.
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", nargs="?", type=Path, help="Path to benchmark raw JSON file")
    parser.add_argument("--targeted-core", action="store_true",
                        help="Evaluate targeted_core evidence (required for this subset only)")
    parser.add_argument("--json", action="store_true", help="Emit evaluation summary as JSON")
    parser.add_argument("--self-test", action="store_true", help="Run synthetic fixture self-test suite")
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()
    if not args.input:
        parser.error("provide an input JSON path or --self-test")

    data = None
    stream = sys.stdout
    try:
        data = json.loads(args.input.read_text())
        if args.targeted_core:
            require_complete(isinstance(data, dict) and data.get("collection_mode") == "targeted_core",
                             "--targeted-core requires targeted_core evidence")
        elif isinstance(data, dict) and data.get("collection_mode") == "targeted_core":
            raise IncompleteEvidence("targeted_core evidence requires --targeted-core")
        res = evaluate(data)
    except IncompleteEvidence as exc:
        res = incomplete_result(str(exc), data)
        stream = sys.stderr
    except (OSError, json.JSONDecodeError, TypeError, ValueError, KeyError, AttributeError, OverflowError) as exc:
        res = incomplete_result(f"malformed input: {exc}", data)
        stream = sys.stderr

    if args.json:
        print(json.dumps(res, indent=2))
    else:
        print(format_report(res), file=stream)
    return res["exit_code"]


if __name__ == "__main__":
    sys.exit(main())
