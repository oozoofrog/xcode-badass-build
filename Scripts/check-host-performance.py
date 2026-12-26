#!/usr/bin/env python3
"""Evaluate host benchmark evidence (eyebuild A vs xbb B0/B1/B) per architecture §6.5.

Exit codes:
  0  PASS (complete full F1+F2+F3 x S1-S5 x A/B0/B1/B matrix, C1-C4 pass, no B0 vs A
     regressions, P1-P7 claims met)
  1  FAIL (correctness), REGRESSION (B0 vs A), or TARGET_NOT_MET (P1-P7 miss)
  2  INCOMPLETE (partial matrix, missing/invalid gate/correctness/ledger/metadata record,
     <6 pairs, non-alternating order, A S1 spread >10%, non-qualifying golden run, or
     malformed JSON)
"""

import argparse
import copy
import json
import math
from pathlib import Path
import re
import statistics
import sys

REQUIRED_FIXTURES = ("F1", "F2", "F3")
REQUIRED_SCENARIOS = ("S1", "S2", "S3", "S4")
REQUIRED_SUBJECTS_S1_S4 = ("A", "B0", "B1")
REQUIRED_SUBJECTS_S5 = ("A", "B")
MIN_PAIRS = 6
MIN_LEADS_PER_SUBJECT = 2
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
REQUIRED_PRODUCT_STRINGS = ("signing_id", "team_id", "entitlements_sha256", "macho_platform", "macho_minos")


class IncompleteEvidence(Exception):
    pass


def require_complete(condition, detail):
    if not condition:
        raise IncompleteEvidence(detail)


def finite_num(val, allow_zero=False, allow_negative=False):
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        return False
    if not math.isfinite(val):
        return False
    if allow_negative:
        return True
    return val >= 0 if allow_zero else val > 0


def is_nonempty_str(val):
    return isinstance(val, str) and len(val.strip()) > 0


def validate_idle_gate(gate, context):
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
    )
    for k in required_keys:
        require_complete(k in gate, f"{context}: idle_gate missing field '{k}'")
    require_complete(gate["passed"] is True, f"{context}: idle_gate did not pass")
    require_complete(gate["external_build_activity"] == "noMatch",
                     f"{context}: external_build_activity={gate['external_build_activity']!r} != 'noMatch'")
    require_complete(gate["vm_pressure_start"] == 1,
                     f"{context}: vm_pressure_start={gate['vm_pressure_start']} != 1")
    require_complete(gate["vm_pressure_end"] == 1,
                     f"{context}: vm_pressure_end={gate['vm_pressure_end']} != 1")
    require_complete(finite_num(gate["loadavg_1m"], allow_zero=True) and gate["loadavg_1m"] < 2.0,
                     f"{context}: loadavg_1m={gate['loadavg_1m']} >= 2.0")
    require_complete(gate["thermal_state"] == "nominal",
                     f"{context}: thermal_state={gate['thermal_state']!r} != 'nominal'")
    require_complete(gate["ac_power"] is True, f"{context}: ac_power is not True")
    require_complete(gate["low_power_mode"] is False, f"{context}: low_power_mode is not False")
    require_complete(finite_num(gate["swap_used_pct_start"], allow_zero=True) and gate["swap_used_pct_start"] <= 10.0,
                     f"{context}: swap_used_pct_start={gate['swap_used_pct_start']} > 10%")
    require_complete(finite_num(gate["swap_growth_mb"], allow_zero=True) and gate["swap_growth_mb"] <= 256.0,
                     f"{context}: swap_growth_mb={gate['swap_growth_mb']} > 256 MB")
    require_complete(finite_num(gate["free_space_gib"], allow_zero=True) and gate["free_space_gib"] >= 40.0,
                     f"{context}: free_space_gib={gate['free_space_gib']} < 40 GiB")
    if "monitor_clean_shutdown" in gate:
        require_complete(gate["monitor_clean_shutdown"] is True,
                         f"{context}: idle monitor did not shut down cleanly")
    if "monitor_probes_completed" in gate:
        require_complete(isinstance(gate["monitor_probes_completed"], int) and gate["monitor_probes_completed"] >= 0,
                         f"{context}: invalid monitor_probes_completed")


def validate_correctness_record(rec, context, is_s2=False, is_f3=False):
    require_complete(isinstance(rec, dict), f"{context}: missing correctness record")
    for k in ("exit_code", "errors", "warnings", "warning_codes", "product_ok", "codesign_ok"):
        require_complete(k in rec, f"{context}: correctness missing '{k}'")
    require_complete(isinstance(rec["exit_code"], int) and not isinstance(rec["exit_code"], bool),
                     f"{context}: non-integer exit_code")
    require_complete(isinstance(rec["errors"], int) and not isinstance(rec["errors"], bool) and rec["errors"] >= 0,
                     f"{context}: invalid errors count")
    require_complete(isinstance(rec["warnings"], int) and not isinstance(rec["warnings"], bool) and rec["warnings"] >= 0,
                     f"{context}: invalid warnings count")
    codes = rec["warning_codes"]
    require_complete(isinstance(codes, list) and all(isinstance(c, str) for c in codes),
                     f"{context}: warning_codes must be list of strings")
    require_complete(isinstance(rec["product_ok"], bool), f"{context}: product_ok must be bool")
    require_complete(isinstance(rec["codesign_ok"], bool), f"{context}: codesign_ok must be bool")
    # H3: require non-empty provenance metadata so failed probes never compare equal as "".
    if rec["exit_code"] == 0:
        for pk in REQUIRED_PRODUCT_STRINGS:
            require_complete(is_nonempty_str(rec.get(pk)),
                             f"{context}: correctness missing non-empty '{pk}'")
        if "macho_slices" in rec:
            slices = rec["macho_slices"]
            require_complete(isinstance(slices, list) and len(slices) > 0 and all(is_nonempty_str(s) for s in slices),
                             f"{context}: macho_slices must be non-empty list of strings")
    if is_s2:
        require_complete(isinstance(rec.get("marker_expected"), bool),
                         f"{context}: S2 correctness missing boolean marker_expected")
        require_complete(isinstance(rec.get("marker_present"), bool),
                         f"{context}: S2 correctness missing boolean marker_present")
    if is_f3:
        require_complete(isinstance(rec.get("bundle_verify_ok"), bool),
                         f"{context}: F3 correctness missing boolean bundle_verify_ok")


def validate_order(pairs, expected_subjects, context):
    require_complete(isinstance(pairs, list) and len(pairs) >= MIN_PAIRS,
                     f"{context}: need at least {MIN_PAIRS} measured pairs, got {len(pairs) if isinstance(pairs, list) else 0}")
    lead_counts = {s: 0 for s in expected_subjects}
    seen_ids = set()
    prev_lead = None
    for idx, pair in enumerate(pairs):
        require_complete(isinstance(pair, dict), f"{context}[{idx}]: pair must be object")
        pid = pair.get("pair_index")
        require_complete(isinstance(pid, int) and not isinstance(pid, bool) and pid not in seen_ids,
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


def validate_subjects_and_fixtures(data):
    subjects = data.get("subjects")
    require_complete(isinstance(subjects, dict), "subjects must be object")
    for sk in ("A", "B0", "B1", "B"):
        s = subjects.get(sk)
        require_complete(isinstance(s, dict), f"subjects.{sk} missing")
        digest = s.get("sha256")
        require_complete(isinstance(digest, str) and bool(SHA256_RE.match(digest)),
                         f"subjects.{sk}.sha256 must be 64-char lowercase hex")
        if "sha256_after" in s:
            require_complete(s["sha256_after"] == digest,
                             f"subjects.{sk}.sha256_after mutated during benchmark")
    b_sha = subjects["B0"]["sha256"]
    require_complete(subjects["B1"]["sha256"] == b_sha and subjects["B"]["sha256"] == b_sha,
                     "B0, B1, and B must reference the identical xbb binary SHA-256")
    b0_env = subjects["B0"].get("env")
    b1_env = subjects["B1"].get("env")
    require_complete(isinstance(b0_env, dict) and b0_env.get("XBB_GOVERNOR") == "0" and b0_env.get("XBB_CAS") == "0",
                     "subjects.B0.env must set XBB_GOVERNOR='0' and XBB_CAS='0'")
    require_complete(isinstance(b1_env, dict) and b1_env.get("XBB_CAS") == "1",
                     "subjects.B1.env must set XBB_CAS='1'")

    fixtures_meta = data.get("fixtures")
    require_complete(isinstance(fixtures_meta, dict), "fixtures metadata missing")
    for fname, fmeta in fixtures_meta.items():
        require_complete(isinstance(fmeta, dict) and is_nonempty_str(fmeta.get("commit")),
                         f"fixtures.{fname} missing commit")

    if data.get("session_invalid") is True:
        raise IncompleteEvidence(f"session marked invalid: {data.get('session_invalid_reason', 'unspecified')}")


def _diagnostic_ratios(scenarios):
    """Best-effort diagnostic B0/A and B1/A ratios for partial subsets (always paired with exit 2)."""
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
                a_w = [p["samples"]["A"]["wall_s"] for p in pairs if "A" in p["samples"] and cand in p["samples"]
                       and isinstance(p["samples"]["A"], dict) and isinstance(p["samples"][cand], dict)
                       and finite_num(p["samples"]["A"].get("wall_s")) and finite_num(p["samples"][cand].get("wall_s"))]
                b_w = [p["samples"][cand]["wall_s"] for p in pairs if "A" in p["samples"] and cand in p["samples"]
                       and isinstance(p["samples"]["A"], dict) and isinstance(p["samples"][cand], dict)
                       and finite_num(p["samples"]["A"].get("wall_s")) and finite_num(p["samples"][cand].get("wall_s"))]
                if a_w and b_w:
                    entry[f"{cand}_over_A_wall"] = statistics.median(b_w) / statistics.median(a_w)
            if entry:
                diag[fixture][scen] = entry
    return diag


def evaluate(data):
    require_complete(isinstance(data, dict), "top-level JSON must be an object")
    for section in ("subjects", "fixtures", "scenarios", "golden", "micro", "contended_s5"):
        require_complete(section in data, f"missing top-level section '{section}'")

    validate_subjects_and_fixtures(data)

    cache_limit_gb = data.get("cache_limit_gb")
    require_complete(finite_num(cache_limit_gb), f"cache_limit_gb must be positive finite number, got {cache_limit_gb!r}")

    scenarios = data["scenarios"]
    require_complete(isinstance(scenarios, dict) and len(scenarios) > 0, "scenarios must be non-empty object")

    # H1: check full fixture x scenario x subject matrix completeness.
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
        for scen in REQUIRED_SCENARIOS:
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
                missing_subjs = [s for s in REQUIRED_SUBJECTS_S1_S4 if s not in pair["samples"]]
                if missing_subjs:
                    partial_reasons.append(f"{fixture}.{scen}[{idx}] missing subject(s): {', '.join(missing_subjs)}")
                    break

    if partial_reasons:
        return {
            "verdict": "INCOMPLETE",
            "exit_code": 2,
            "reason": "; ".join(partial_reasons),
            "diagnostic_ratios": _diagnostic_ratios(scenarios),
            "g3_cas_gate": {"passed": False, "status": "incomplete", "reason": "partial matrix cannot authorize G3"},
        }

    # H5: strict C4 golden qualification check.
    golden = data["golden"]
    require_complete(isinstance(golden, dict) and isinstance(golden.get("passed"), bool)
                     and isinstance(golden.get("exit_code"), int) and not isinstance(golden.get("exit_code"), bool),
                     "golden parity record incomplete")
    require_complete(golden.get("qualifies_cutover") is True,
                     f"golden parity did not qualify for cutover (qualifies_cutover={golden.get('qualifies_cutover')!r})")

    # Micro-benchmarks (P1, P2, P3)
    micro = data["micro"]
    require_complete(isinstance(micro, dict), "micro section must be object")
    for mkey in ("p1_startup", "p2_1gib_output", "p3_silent_child"):
        require_complete(isinstance(micro.get(mkey), dict), f"micro.{mkey} missing")
        validate_idle_gate(micro[mkey].get("idle_gate"), f"micro.{mkey}")

    p1_m = micro["p1_startup"]
    require_complete(isinstance(p1_m.get("runs"), int) and not isinstance(p1_m.get("runs"), bool) and p1_m["runs"] >= 100,
                     "micro.p1_startup requires runs >= 100")
    require_complete(finite_num(p1_m.get("A_p50_ms")) and finite_num(p1_m.get("B_p50_ms")),
                     "micro.p1_startup requires positive A_p50_ms and B_p50_ms")
    require_complete(finite_num(p1_m.get("B_wrapper_peak_mb")),
                     "micro.p1_startup requires positive B_wrapper_peak_mb")

    p2_m = micro["p2_1gib_output"]
    actual_bytes = p2_m.get("output_bytes_actual", p2_m.get("output_bytes"))
    require_complete(isinstance(actual_bytes, int) and not isinstance(actual_bytes, bool) and actual_bytes >= 1024 ** 3,
                     f"micro.p2_1gib_output requires >= 1 GiB actual output, got {actual_bytes!r}")
    require_complete(p2_m.get("capture_active") is True,
                     "micro.p2_1gib_output requires capture_active=True")
    require_complete(finite_num(p2_m.get("wrapper_peak_mb"))
                     and isinstance(p2_m.get("exit_code"), int) and not isinstance(p2_m.get("exit_code"), bool),
                     "micro.p2_1gib_output requires wrapper_peak_mb and exit_code")

    p3_m = micro["p3_silent_child"]
    require_complete(finite_num(p3_m.get("duration_s")) and p3_m["duration_s"] >= 60.0,
                     "micro.p3_silent_child requires duration_s >= 60")
    require_complete(finite_num(p3_m.get("wrapper_cpu_s"), allow_zero=True)
                     and finite_num(p3_m.get("wrapper_peak_mb"))
                     and isinstance(p3_m.get("exit_code"), int) and not isinstance(p3_m.get("exit_code"), bool),
                     "micro.p3_silent_child requires wrapper_cpu_s, wrapper_peak_mb, and exit_code")

    # 1. Validate completeness across full F1+F2+F3 x S1-S4 x A/B0/B1 matrix
    cpu_crosscheck_warnings = []
    for fixture in REQUIRED_FIXTURES:
        fdata = scenarios[fixture]
        for scen in REQUIRED_SCENARIOS:
            pairs = fdata[scen]["pairs"]
            validate_order(pairs, REQUIRED_SUBJECTS_S1_S4, f"{fixture}.{scen}")
            s2_seen_per_subj = {s: set() for s in REQUIRED_SUBJECTS_S1_S4}
            for idx, pair in enumerate(pairs):
                samples = pair["samples"]
                require_complete(set(samples.keys()) == set(REQUIRED_SUBJECTS_S1_S4),
                                 f"{fixture}.{scen}[{idx}]: subject set must be {REQUIRED_SUBJECTS_S1_S4}")
                pair_marker_expected = None
                for subj in REQUIRED_SUBJECTS_S1_S4:
                    s = samples[subj]
                    ctx = f"{fixture}.{scen}[{idx}].{subj}"
                    require_complete(isinstance(s, dict), f"{ctx}: sample must be object")
                    validate_idle_gate(s.get("idle_gate"), ctx)
                    validate_correctness_record(s.get("correctness"), ctx,
                                                is_s2=(scen == "S2"), is_f3=(fixture == "F3"))
                    require_complete(isinstance(s.get("ledger_run_id"), int) and not isinstance(s.get("ledger_run_id"), bool) and s["ledger_run_id"] > 0,
                                     f"{ctx}: missing valid ledger_run_id")
                    for mfield in ("wall_s", "cpu_s", "tree_peak_mb", "wrapper_peak_mb", "purpose_disk_gb"):
                        require_complete(finite_num(s.get(mfield)),
                                         f"{ctx}: missing/non-positive {mfield}")
                    require_complete(s.get("lock_wait_ms") == 0,
                                     f"{ctx}: expected lock_wait_ms == 0, got {s.get('lock_wait_ms')!r}")
                    if subj == "B1":
                        require_complete(finite_num(s.get("cache_total_gb"), allow_zero=True),
                                         f"{ctx}: missing finite cache_total_gb")
                        require_complete(finite_num(s.get("cache_net_growth_gb"), allow_negative=True),
                                         f"{ctx}: missing finite cache_net_growth_gb")
                    if "cpu_crosscheck_within_10pct" in s:
                        require_complete(isinstance(s["cpu_crosscheck_within_10pct"], bool),
                                         f"{ctx}: cpu_crosscheck_within_10pct must be bool")
                        if not s["cpu_crosscheck_within_10pct"]:
                            cpu_crosscheck_warnings.append(
                                f"{ctx}: sampler CPU={s['cpu_s']:.3f}s vs wait4={s.get('wait4_cpu_s')} (>10% mismatch)"
                            )
                    if scen == "S2":
                        mk = s["correctness"]["marker_expected"]
                        if pair_marker_expected is None:
                            pair_marker_expected = mk
                        else:
                            require_complete(mk == pair_marker_expected,
                                             f"{ctx}: inconsistent marker_expected within pair ({mk} != {pair_marker_expected})")
                        s2_seen_per_subj[subj].add(mk)
            if scen == "S2":
                for subj, states in s2_seen_per_subj.items():
                    require_complete(states == {True, False},
                                     f"{fixture}.S2.{subj}: must include both edit (True) and revert (False) samples")
            if scen == "S1":
                a_walls = [p["samples"]["A"]["wall_s"] for p in pairs]
                med = statistics.median(a_walls)
                spread = (max(a_walls) - min(a_walls)) / med if med > 0 else float("inf")
                require_complete(spread <= 0.10,
                                 f"{fixture}.S1: A wall spread {(spread * 100):.2f}% exceeds 10% (session void)")

    # Validate S5 contended (H4, M3): strict start & end pressure == 1 AND two distinct per-fixture records
    s5 = data["contended_s5"]
    require_complete(isinstance(s5, dict), "contended_s5 must be object")
    s5_fixtures = s5.get("fixtures")
    require_complete(
        isinstance(s5_fixtures, list)
        and len(s5_fixtures) == 2
        and len(set(s5_fixtures)) == 2
        and all(f in REQUIRED_FIXTURES for f in s5_fixtures),
        f"contended_s5.fixtures must list two distinct fixtures from {REQUIRED_FIXTURES}, got {s5_fixtures!r}",
    )
    s5_pairs = s5.get("pairs")
    validate_order(s5_pairs, REQUIRED_SUBJECTS_S5, "contended_s5")
    for idx, pair in enumerate(s5_pairs):
        samples = pair["samples"]
        require_complete(isinstance(samples, dict) and set(samples.keys()) == set(REQUIRED_SUBJECTS_S5),
                         f"contended_s5[{idx}]: must contain A and B")
        for subj in REQUIRED_SUBJECTS_S5:
            s = samples[subj]
            ctx = f"contended_s5[{idx}].{subj}"
            require_complete(isinstance(s, dict), f"{ctx}: must be object")
            validate_idle_gate(s.get("idle_gate"), ctx)
            for mfield in ("pair_wall_s", "summed_tree_peak_mb", "wrapper_peak_mb", "overlap_s"):
                require_complete(finite_num(s.get(mfield)), f"{ctx}: invalid/non-positive {mfield}")
            require_complete(isinstance(s.get("max_vm_pressure_level"), int)
                             and not isinstance(s.get("max_vm_pressure_level"), bool),
                             f"{ctx}: missing max_vm_pressure_level")
            per_fix = s.get("fixtures")
            require_complete(isinstance(per_fix, dict) and set(per_fix.keys()) == set(s5_fixtures),
                             f"{ctx}: missing per-fixture records for {s5_fixtures}")
            seats_used = set()
            for fname in s5_fixtures:
                fr = per_fix[fname]
                fctx = f"{ctx}.fixtures.{fname}"
                require_complete(isinstance(fr, dict), f"{fctx}: must be object")
                require_complete(is_nonempty_str(fr.get("seat")), f"{fctx}: missing seat")
                seats_used.add(fr["seat"])
                require_complete(isinstance(fr.get("ledger_run_id"), int)
                                 and not isinstance(fr.get("ledger_run_id"), bool)
                                 and fr["ledger_run_id"] > 0,
                                 f"{fctx}: missing valid ledger_run_id")
                require_complete(fr.get("lock_wait_ms") == 0, f"{fctx}: expected lock_wait_ms == 0")
                for ff in ("wall_s", "cpu_s", "tree_peak_mb", "wrapper_peak_mb"):
                    require_complete(finite_num(fr.get(ff)), f"{fctx}: invalid {ff}")
                validate_correctness_record(fr.get("correctness"), fctx, is_f3=(fname == "F3"))
            require_complete(len(seats_used) == 2, f"{ctx}: S5 fixtures must run on two distinct seats")

    # 2. Correctness checks C1-C4 (any failure -> FAIL, no performance verdict issued)
    correctness_failures = []
    c1_b1_failures, c2_b1_failures, c3_b1_failures = [], [], []

    def check_pair_correctness(ctx, a_c, b_c, subj_name, is_s2=False, is_f3=False):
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
            if a_c.get(parity_key) != b_c.get(parity_key):
                local_c2.append(f"{ctx} ({subj_name}): {parity_key} mismatch A={a_c.get(parity_key)!r} "
                                f"{subj_name}={b_c.get(parity_key)!r}")
        if "macho_slices" in a_c or "macho_slices" in b_c:
            if sorted(a_c.get("macho_slices", [])) != sorted(b_c.get("macho_slices", [])):
                local_c2.append(f"{ctx} ({subj_name}): macho_slices mismatch A={a_c.get('macho_slices')} "
                                f"{subj_name}={b_c.get('macho_slices')}")
        if is_f3 and (not a_c.get("bundle_verify_ok") or not b_c.get("bundle_verify_ok")):
            local_c2.append(f"{ctx} ({subj_name}): F3 bundle_verify_ok A={a_c.get('bundle_verify_ok')} "
                            f"{subj_name}={b_c.get('bundle_verify_ok')}")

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
        for scen in REQUIRED_SCENARIOS:
            for idx, pair in enumerate(fdata[scen]["pairs"]):
                a_c = pair["samples"]["A"]["correctness"]
                for subj in ("B0", "B1"):
                    check_pair_correctness(f"{fixture}.{scen}[{idx}]", a_c, pair["samples"][subj]["correctness"],
                                           subj, is_s2=(scen == "S2"), is_f3=(fixture == "F3"))

    for idx, pair in enumerate(s5_pairs):
        for fname in s5_fixtures:
            a_fc = pair["samples"]["A"]["fixtures"][fname]["correctness"]
            b_fc = pair["samples"]["B"]["fixtures"][fname]["correctness"]
            check_pair_correctness(f"S5[{idx}].{fname}", a_fc, b_fc, "B", is_f3=(fname == "F3"))

    if not golden["passed"] or golden["exit_code"] != 0:
        correctness_failures.append(("C4", f"host-golden.sh failed: passed={golden['passed']} exit={golden['exit_code']}"))

    if correctness_failures:
        return {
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

    # 3. No-regression gates (B0 vs A, every fixture, S1-S4)
    regressions = []
    b0_vs_a = {}
    for fixture in REQUIRED_FIXTURES:
        fdata = scenarios[fixture]
        b0_vs_a[fixture] = {}
        for scen in REQUIRED_SCENARIOS:
            pairs = fdata[scen]["pairs"]
            wall = median_ratio([p["samples"]["B0"]["wall_s"] for p in pairs],
                                [p["samples"]["A"]["wall_s"] for p in pairs])
            cpu = median_ratio([p["samples"]["B0"]["cpu_s"] for p in pairs],
                               [p["samples"]["A"]["cpu_s"] for p in pairs])
            mem = median_ratio([p["samples"]["B0"]["tree_peak_mb"] for p in pairs],
                               [p["samples"]["A"]["tree_peak_mb"] for p in pairs])
            disk = median_ratio([p["samples"]["B0"]["purpose_disk_gb"] for p in pairs],
                                [p["samples"]["A"]["purpose_disk_gb"] for p in pairs])
            b0_vs_a[fixture][scen] = {"wall": wall, "cpu": cpu, "tree_peak_mb": mem, "purpose_disk_gb": disk}
            if wall["ratio"] > 1.03:
                regressions.append(f"{fixture}.{scen}: B0/A wall ratio {wall['ratio']:.4f} > 1.03")
            if cpu["ratio"] > 1.03:
                regressions.append(f"{fixture}.{scen}: B0/A CPU ratio {cpu['ratio']:.4f} > 1.03")
            if mem["ratio"] > 1.05:
                regressions.append(f"{fixture}.{scen}: B0/A tree peak memory ratio {mem['ratio']:.4f} > 1.05")
            if disk["ratio"] > 1.01:
                regressions.append(f"{fixture}.{scen}: B0/A purpose disk ratio {disk['ratio']:.4f} > 1.01")

    # 4. Improvement claims P1-P7 (+ optional P8)
    claims = {}

    # P1: Wrapper start overhead
    p1_ratio = p1_m["B_p50_ms"] / p1_m["A_p50_ms"]
    p1_ok = (p1_ratio <= 0.70) and (p1_m["B_p50_ms"] < 15.0)
    claims["P1"] = {
        "passed": p1_ok,
        "A_p50_ms": p1_m["A_p50_ms"],
        "B_p50_ms": p1_m["B_p50_ms"],
        "ratio": p1_ratio,
        "detail": f"B p50={p1_m['B_p50_ms']:.2f}ms ({p1_ratio:.3f}x A p50={p1_m['A_p50_ms']:.2f}ms)",
    }

    # P2: Wrapper memory bounded (< 15 MB in every B0/B1/B sample AND P1/P2/P3 micro runs)
    max_wrapper_mb = max(p1_m["B_wrapper_peak_mb"], p2_m["wrapper_peak_mb"], p3_m["wrapper_peak_mb"])
    p2_breaches = []
    if p1_m["B_wrapper_peak_mb"] >= 15.0:
        p2_breaches.append(f"P1 startup B_wrapper_peak_mb={p1_m['B_wrapper_peak_mb']:.2f} >= 15.0")
    if p2_m["exit_code"] != 0 or p2_m["wrapper_peak_mb"] >= 15.0:
        p2_breaches.append(f"1GiB synthetic: exit={p2_m['exit_code']} peak={p2_m['wrapper_peak_mb']:.2f}MB")
    if p3_m["wrapper_peak_mb"] >= 15.0:
        p2_breaches.append(f"P3 silent child wrapper_peak_mb={p3_m['wrapper_peak_mb']:.2f} >= 15.0")
    for fixture in REQUIRED_FIXTURES:
        fdata = scenarios[fixture]
        for scen in REQUIRED_SCENARIOS:
            for idx, pair in enumerate(fdata[scen]["pairs"]):
                for subj in ("B0", "B1"):
                    wp = pair["samples"][subj]["wrapper_peak_mb"]
                    max_wrapper_mb = max(max_wrapper_mb, wp)
                    if wp >= 15.0:
                        p2_breaches.append(f"{fixture}.{scen}[{idx}].{subj}: wrapper_peak_mb={wp:.2f} >= 15.0")
    for idx, pair in enumerate(s5_pairs):
        wp = pair["samples"]["B"]["wrapper_peak_mb"]
        max_wrapper_mb = max(max_wrapper_mb, wp)
        if wp >= 15.0:
            p2_breaches.append(f"S5[{idx}].B: wrapper_peak_mb={wp:.2f} >= 15.0")
        for fname in s5_fixtures:
            fwp = pair["samples"]["B"]["fixtures"][fname]["wrapper_peak_mb"]
            max_wrapper_mb = max(max_wrapper_mb, fwp)
            if fwp >= 15.0:
                p2_breaches.append(f"S5[{idx}].B.{fname}: wrapper_peak_mb={fwp:.2f} >= 15.0")
    claims["P2"] = {
        "passed": len(p2_breaches) == 0,
        "max_wrapper_peak_mb": max_wrapper_mb,
        "breaches": p2_breaches,
    }

    # P3: Wrapper idle while child silent (root-only wrapper CPU <= 0.05 s over 60 s)
    p3_ok = (p3_m["exit_code"] == 0) and (p3_m["wrapper_cpu_s"] <= 0.05)
    claims["P3"] = {
        "passed": p3_ok,
        "wrapper_cpu_s": p3_m["wrapper_cpu_s"],
        "wrapper_peak_mb": p3_m["wrapper_peak_mb"],
        "duration_s": p3_m["duration_s"],
        "exit_code": p3_m["exit_code"],
    }

    # P4: Shared caches make fresh worktree cheaper (B1 vs A, S4, BOTH F2 and F3)
    p4_details = {}
    p4_ok = True
    cas_ineffective = False
    for fixture in ("F2", "F3"):
        pairs = scenarios[fixture]["S4"]["pairs"]
        wall = median_ratio([p["samples"]["B1"]["wall_s"] for p in pairs],
                            [p["samples"]["A"]["wall_s"] for p in pairs])
        cpu = median_ratio([p["samples"]["B1"]["cpu_s"] for p in pairs],
                           [p["samples"]["A"]["cpu_s"] for p in pairs])
        f_ok = (wall["ratio"] <= 0.70) and (cpu["ratio"] <= 0.70)
        f_ineffective = (wall["ratio"] > 0.90) or (cpu["ratio"] > 0.90)
        if not f_ok:
            p4_ok = False
        if f_ineffective:
            cas_ineffective = True
        p4_details[fixture] = {"wall": wall, "cpu": cpu, "passed": f_ok, "ineffective": f_ineffective}
    claims["P4"] = {
        "passed": p4_ok,
        "cas_ineffective": cas_ineffective,
        "fixtures": p4_details,
    }

    # P5: Caching does not cost steady-state time (B1 vs A, S2 and S3, every fixture)
    p5_details = {}
    p5_ok = True
    for fixture in REQUIRED_FIXTURES:
        fdata = scenarios[fixture]
        p5_details[fixture] = {}
        for scen in ("S2", "S3"):
            pairs = fdata[scen]["pairs"]
            wall = median_ratio([p["samples"]["B1"]["wall_s"] for p in pairs],
                                [p["samples"]["A"]["wall_s"] for p in pairs])
            cpu = median_ratio([p["samples"]["B1"]["cpu_s"] for p in pairs],
                               [p["samples"]["A"]["cpu_s"] for p in pairs])
            s_ok = (wall["ratio"] <= 1.03) and (cpu["ratio"] <= 1.03)
            if not s_ok:
                p5_ok = False
            p5_details[fixture][scen] = {"wall": wall, "cpu": cpu, "passed": s_ok}
    claims["P5"] = {"passed": p5_ok, "fixtures": p5_details}

    # P6: Shared cache disk cost bounded (M5: cumulative net .cache growth across S1+S4 <= 1.5x purpose; total <= cache_limit_gb)
    p6_breaches = []
    p6_details = {}
    max_cache_total_gb = 0.0
    for fixture in REQUIRED_FIXTURES:
        fdata = scenarios[fixture]
        s1_pairs = fdata["S1"]["pairs"]
        s4_pairs = fdata["S4"]["pairs"]
        purpose_gb = statistics.median(p["samples"]["B1"]["purpose_disk_gb"] for p in s1_pairs)
        if "cache_s1_s4_net_growth_gb" in fdata:
            combined_net = fdata["cache_s1_s4_net_growth_gb"]
            require_complete(finite_num(combined_net, allow_negative=True),
                             f"{fixture}.cache_s1_s4_net_growth_gb invalid")
        else:
            combined_net = (
                sum(p["samples"]["B1"]["cache_net_growth_gb"] for p in s1_pairs)
                + sum(p["samples"]["B1"]["cache_net_growth_gb"] for p in s4_pairs)
            )
        max_total = max(
            p["samples"]["B1"]["cache_total_gb"]
            for scen in REQUIRED_SCENARIOS
            for p in fdata[scen]["pairs"]
        )
        max_cache_total_gb = max(max_cache_total_gb, max_total)
        limit_for_fixture = 1.5 * purpose_gb
        f_ok = (combined_net <= limit_for_fixture) and (max_total <= cache_limit_gb)
        if combined_net > limit_for_fixture:
            p6_breaches.append(f"{fixture}: cumulative net .cache growth S1+S4={combined_net:.3f}GB > 1.5x purpose ({limit_for_fixture:.3f}GB)")
        if max_total > cache_limit_gb:
            p6_breaches.append(f"{fixture}: cache_total_gb={max_total:.3f}GB > limit {cache_limit_gb:.3f}GB")
        p6_details[fixture] = {
            "purpose_disk_gb": purpose_gb,
            "s1_plus_s4_net_cache_growth_gb": combined_net,
            "max_cache_total_gb": max_total,
            "passed": f_ok,
        }
    claims["P6"] = {
        "passed": len(p6_breaches) == 0,
        "cache_limit_gb": float(cache_limit_gb),
        "max_cache_total_gb": max_cache_total_gb,
        "fixtures": p6_details,
        "breaches": p6_breaches,
    }

    # P7: Governor helps under contention (B default vs A, S5)
    s5_wall = median_ratio([p["samples"]["B"]["pair_wall_s"] for p in s5_pairs],
                           [p["samples"]["A"]["pair_wall_s"] for p in s5_pairs])
    s5_mem = median_ratio([p["samples"]["B"]["summed_tree_peak_mb"] for p in s5_pairs],
                          [p["samples"]["A"]["summed_tree_peak_mb"] for p in s5_pairs])
    b_pressures = [p["samples"]["B"]["max_vm_pressure_level"] for p in s5_pairs]
    no_critical_pressure = all(lvl < 4 for lvl in b_pressures)
    p7_ok = (s5_wall["ratio"] <= 1.00) and (s5_mem["ratio"] <= 0.85) and no_critical_pressure
    claims["P7"] = {
        "passed": p7_ok,
        "pair_wall": s5_wall,
        "summed_tree_peak_mb": s5_mem,
        "b_max_vm_pressure_level": max(b_pressures),
        "no_critical_pressure_level_4": no_critical_pressure,
    }

    # P8: Optional functional stall tests record
    if "stall_tests" in data:
        require_complete(isinstance(data["stall_tests"], dict), "stall_tests must be object")
        claims["P8"] = {
            "passed": bool(data["stall_tests"].get("passed", False)),
            "cases": data["stall_tests"].get("cases", []),
        }

    # G3 CAS gate = full matrix + C1-C3 with XBB_CAS=1 + P4 (F2 & F3) + P5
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
        "verdict": verdict,
        "exit_code": exit_code,
        "correctness": {"passed": True, "failures": []},
        "b0_vs_a_no_regression": {"passed": len(regressions) == 0, "regressions": regressions, "metrics": b0_vs_a},
        "claims": claims,
        "missed_claims": missed_claims,
        "cpu_crosscheck_warnings": cpu_crosscheck_warnings,
        "g3_cas_gate": {"passed": g3_passed, "status": g3_status},
    }


def format_report(res):
    lines = [f"Verdict: {res['verdict']} (exit {res['exit_code']})"]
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
            extra = f" (max_cache_total={c['max_cache_total_gb']:.2f}GB / limit={c['cache_limit_gb']:.1f}GB)"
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

def _passing_gate():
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
        "free_space_gib": 145.0,
        "monitor_probes_completed": 3,
        "monitor_clean_shutdown": True,
    }


def _sample(run_id, wall, cpu, mem, wrapper_mb, disk_gb, cache_net=0.0, cache_total=0.5,
            marker_expected=None, marker_present=None, is_f3=False):
    corr = {
        "exit_code": 0,
        "errors": 0,
        "warnings": 2,
        "warning_codes": ["W-unused", "W-deprecated"],
        "product_ok": True,
        "codesign_ok": True,
        "signing_id": "com.example.App",
        "team_id": "adhoc",
        "entitlements_sha256": "none",
        "macho_platform": "MACOS",
        "macho_minos": "14.0",
        "macho_slices": ["MACOS:14.0"],
    }
    if is_f3:
        corr["bundle_verify_ok"] = True
    if marker_expected is not None:
        corr["marker_expected"] = marker_expected
        corr["marker_present"] = marker_present
    return {
        "ledger_run_id": run_id,
        "wall_s": wall,
        "cpu_s": cpu,
        "wait4_cpu_s": cpu,
        "cpu_crosscheck_within_10pct": True,
        "tree_peak_mb": mem,
        "largest_process_mb": mem * 0.5,
        "wrapper_peak_mb": wrapper_mb,
        "purpose_disk_gb": disk_gb,
        "pools_total_gb": 1.2,
        "cache_net_growth_gb": cache_net,
        "cache_total_gb": cache_total,
        "lock_wait_ms": 0,
        "max_vm_pressure_level": 1,
        "idle_gate": _passing_gate(),
        "correctness": corr,
    }


def _make_passing_dataset():
    sha_a = "a" * 64
    sha_b = "b" * 64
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

    def make_scen(a_w, a_c, b0_w, b0_c, b1_w, b1_c, is_s2=False, is_f3=False, cache_net=0.0):
        pairs = []
        for idx, order in enumerate(orders):
            jitter = 1.0 + ((idx % 3) - 1) * 0.01
            mk = (idx % 2 == 0) if is_s2 else None
            pairs.append({
                "pair_index": idx,
                "order": list(order),
                "samples": {
                    "A": _sample(next_id(), a_w * jitter, a_c * jitter, 800.0, 4.8, 1.0, 0.0, 0.0, mk, mk, is_f3),
                    "B0": _sample(next_id(), b0_w * jitter, b0_c * jitter, 805.0, 5.2, 1.0, 0.0, 0.0, mk, mk, is_f3),
                    "B1": _sample(next_id(), b1_w * jitter, b1_c * jitter, 810.0, 5.5, 1.0,
                                  cache_net if idx == 0 else 0.02, 2.5, mk, mk, is_f3),
                },
            })
        return {"pairs": pairs}

    s5_orders = [["A", "B"], ["B", "A"], ["A", "B"], ["B", "A"], ["A", "B"], ["B", "A"]]
    s5_pairs = []
    for idx, order in enumerate(s5_orders):
        def s5_fix_rec(seat, wall, mem, wrapper_mb):
            return {
                "seat": seat,
                "ledger_run_id": next_id(),
                "lock_wait_ms": 0,
                "wall_s": wall,
                "cpu_s": wall * 2.0,
                "tree_peak_mb": mem,
                "wrapper_peak_mb": wrapper_mb,
                "spawn_start_s": 100.0,
                "exit_observed_s": 100.0 + wall,
                "correctness": {
                    "exit_code": 0, "errors": 0, "warnings": 1, "warning_codes": ["W-unused"],
                    "product_ok": True, "codesign_ok": True,
                    "signing_id": "com.example.App", "team_id": "adhoc",
                    "entitlements_sha256": "none", "macho_platform": "MACOS", "macho_minos": "14.0",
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
                    "max_vm_pressure_level": 2,
                    "wrapper_peak_mb": 5.0,
                    "idle_gate": _passing_gate(),
                    "fixtures": {
                        "F1": s5_fix_rec("s5seat0", 24.0, 1200.0, 4.9),
                        "F2": s5_fix_rec("s5seat1", 18.0, 1000.0, 5.0),
                    },
                },
                "B": {
                    "pair_wall_s": 22.0,
                    "overlap_s": 17.0,
                    "summed_tree_peak_mb": 1700.0,
                    "max_vm_pressure_level": 1,
                    "wrapper_peak_mb": 5.4,
                    "idle_gate": _passing_gate(),
                    "fixtures": {
                        "F1": s5_fix_rec("s5seat0", 22.0, 950.0, 5.2),
                        "F2": s5_fix_rec("s5seat1", 17.0, 750.0, 5.4),
                    },
                },
            },
        })

    return {
        "schema_version": 2,
        "cache_limit_gb": 20.0,
        "session_invalid": False,
        "subjects": {
            "A": {"sha256": sha_a, "sha256_after": sha_a},
            "B0": {"sha256": sha_b, "sha256_after": sha_b, "env": {"XBB_GOVERNOR": "0", "XBB_CAS": "0"}},
            "B1": {"sha256": sha_b, "sha256_after": sha_b, "env": {"XBB_CAS": "1"}},
            "B": {"sha256": sha_b, "sha256_after": sha_b, "env": {}},
        },
        "fixtures": {
            "F1": {"name": "xcode-badass-build", "commit": "e396bec"},
            "F2": {"name": "WeatherDesk", "commit": "e396bec"},
            "F3": {"name": "App3", "commit": "revision-A"},
        },
        "golden": {"passed": True, "exit_code": 0, "qualifies_cutover": True},
        "stall_tests": {"passed": True, "cases": ["T-stall-1", "T-stall-2", "T-stall-3", "T-stall-4", "T-stall-5"]},
        "micro": {
            "p1_startup": {
                "runs": 100, "A_p50_ms": 14.0, "B_p50_ms": 7.5,
                "B_wrapper_peak_mb": 4.2, "idle_gate": _passing_gate(),
            },
            "p2_1gib_output": {
                "output_bytes": 1024 ** 3, "output_bytes_actual": 1024 ** 3,
                "capture_active": True, "wrapper_peak_mb": 6.8, "exit_code": 0,
                "idle_gate": _passing_gate(),
            },
            "p3_silent_child": {
                "duration_s": 60.0, "wrapper_cpu_s": 0.015, "wrapper_peak_mb": 4.4,
                "exit_code": 0, "idle_gate": _passing_gate(),
            },
        },
        "scenarios": {
            "F1": {
                "cache_s1_s4_net_growth_gb": 0.6,
                "S1": make_scen(12.0, 50.0, 11.9, 49.5, 12.1, 50.2, cache_net=0.4),
                "S2": make_scen(3.0, 8.0, 3.0, 8.0, 3.02, 8.05, is_s2=True),
                "S3": make_scen(0.8, 1.2, 0.78, 1.18, 0.79, 1.20),
                "S4": make_scen(12.0, 50.0, 11.9, 49.5, 11.5, 48.0, cache_net=0.2),
            },
            "F2": {
                "cache_s1_s4_net_growth_gb": 0.8,
                "S1": make_scen(8.0, 28.0, 8.0, 28.0, 8.1, 28.2, cache_net=0.5),
                "S2": make_scen(2.2, 5.0, 2.2, 5.0, 2.22, 5.05, is_s2=True),
                "S3": make_scen(0.9, 1.4, 0.89, 1.38, 0.90, 1.40),
                "S4": make_scen(8.0, 28.0, 8.0, 28.0, 4.8, 16.0, cache_net=0.3),
            },
            "F3": {
                "cache_s1_s4_net_growth_gb": 0.9,
                "S1": make_scen(18.0, 80.0, 18.1, 80.2, 18.2, 80.5, is_f3=True, cache_net=0.6),
                "S2": make_scen(5.5, 14.0, 5.5, 14.0, 5.55, 14.1, is_s2=True, is_f3=True),
                "S3": make_scen(4.2, 6.0, 4.18, 5.95, 4.22, 6.02, is_f3=True),
                "S4": make_scen(18.0, 80.0, 18.0, 80.0, 10.5, 45.0, is_f3=True, cache_net=0.3),
            },
        },
        "contended_s5": {"fixtures": ["F1", "F2"], "pairs": s5_pairs},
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


def run_self_test():
    cases = []

    # 1. PASS (full F1+F2+F3 x S1-S5 x A/B0/B1/B)
    d_pass = _make_passing_dataset()
    res = evaluate(d_pass)
    if not (res["exit_code"] == 0 and res["verdict"] == "PASS" and res["g3_cas_gate"]["passed"] is True):
        raise AssertionError(f"pass failed: {res}")
    cases.append(("pass", res["verdict"], res["exit_code"]))

    # 2. REGRESSION (B0 vs A wall ratio > 1.03)
    d_reg = copy.deepcopy(d_pass)
    for p in d_reg["scenarios"]["F2"]["S1"]["pairs"]:
        p["samples"]["B0"]["wall_s"] *= 1.08
    res = evaluate(d_reg)
    if not (res["exit_code"] == 1 and res["verdict"] == "REGRESSION"):
        raise AssertionError(f"regression_wall failed: {res}")
    cases.append(("regression_wall", res["verdict"], res["exit_code"]))

    # 3. MISSED CLAIM (P4 CAS ineffective)
    d_miss = copy.deepcopy(d_pass)
    for p in d_miss["scenarios"]["F2"]["S4"]["pairs"]:
        p["samples"]["B1"]["wall_s"] = p["samples"]["A"]["wall_s"] * 0.95
        p["samples"]["B1"]["cpu_s"] = p["samples"]["A"]["cpu_s"] * 0.95
    res = evaluate(d_miss)
    if not (res["exit_code"] == 1 and res["verdict"] == "TARGET_NOT_MET"
            and res["claims"]["P4"]["cas_ineffective"] is True
            and res["g3_cas_gate"]["status"] == "ineffective"):
        raise AssertionError(f"missed_claim_p4 failed: {res}")
    cases.append(("missed_claim_p4_ineffective", res["verdict"], res["exit_code"]))

    # 3b. MISSED CLAIM (P2, P3, P7)
    d_miss2 = copy.deepcopy(d_pass)
    d_miss2["micro"]["p2_1gib_output"]["wrapper_peak_mb"] = 18.5
    d_miss2["micro"]["p3_silent_child"]["wrapper_cpu_s"] = 0.12
    d_miss2["contended_s5"]["pairs"][0]["samples"]["B"]["max_vm_pressure_level"] = 4
    res = evaluate(d_miss2)
    if not (res["exit_code"] == 1 and res["verdict"] == "TARGET_NOT_MET"
            and {"P2", "P3", "P7"} <= set(res["missed_claims"])):
        raise AssertionError(f"missed_claim_p2_p3_p7 failed: {res}")
    cases.append(("missed_claim_p2_p3_p7", res["verdict"], res["exit_code"]))

    # 4. CORRECTNESS FAIL (C1, C3, C4, and H4 S5 per-fixture warning mismatch)
    d_fail_c1 = copy.deepcopy(d_pass)
    d_fail_c1["scenarios"]["F2"]["S1"]["pairs"][0]["samples"]["B1"]["correctness"]["warning_codes"] = ["W-unused"]
    res = evaluate(d_fail_c1)
    if not (res["exit_code"] == 1 and res["verdict"] == "FAIL" and res["performance"] is None):
        raise AssertionError(f"correctness_fail_c1 failed: {res}")
    cases.append(("correctness_fail_c1", res["verdict"], res["exit_code"]))

    d_fail_c3 = copy.deepcopy(d_pass)
    d_fail_c3["scenarios"]["F1"]["S2"]["pairs"][0]["samples"]["B0"]["correctness"]["marker_present"] = False
    res = evaluate(d_fail_c3)
    if not (res["exit_code"] == 1 and res["verdict"] == "FAIL"):
        raise AssertionError(f"correctness_fail_c3 failed: {res}")
    cases.append(("correctness_fail_c3", res["verdict"], res["exit_code"]))

    d_fail_c4 = copy.deepcopy(d_pass)
    d_fail_c4["golden"]["passed"] = False
    d_fail_c4["golden"]["exit_code"] = 1
    res = evaluate(d_fail_c4)
    if not (res["exit_code"] == 1 and res["verdict"] == "FAIL"):
        raise AssertionError(f"correctness_fail_c4 failed: {res}")
    cases.append(("correctness_fail_c4", res["verdict"], res["exit_code"]))

    d_fail_s5 = copy.deepcopy(d_pass)
    d_fail_s5["contended_s5"]["pairs"][0]["samples"]["B"]["fixtures"]["F2"]["correctness"]["warnings"] = 3
    res = evaluate(d_fail_s5)
    if not (res["exit_code"] == 1 and res["verdict"] == "FAIL"):
        raise AssertionError(f"H4 s5_per_fixture_fail failed: {res}")
    cases.append(("H4_s5_per_fixture_warn_fail", res["verdict"], res["exit_code"]))

    # 5. Original INCOMPLETE cases
    d_inc_gate = copy.deepcopy(d_pass)
    del d_inc_gate["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["A"]["idle_gate"]
    _expect_incomplete(d_inc_gate, "incomplete_missing_gate", cases)

    d_inc_corr = copy.deepcopy(d_pass)
    del d_inc_corr["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["B0"]["correctness"]
    _expect_incomplete(d_inc_corr, "incomplete_missing_correctness", cases)

    d_inc_pairs = copy.deepcopy(d_pass)
    d_inc_pairs["scenarios"]["F2"]["S3"]["pairs"] = d_inc_pairs["scenarios"]["F2"]["S3"]["pairs"][:4]
    _expect_incomplete(d_inc_pairs, "incomplete_too_few_pairs", cases)

    d_inc_spread = copy.deepcopy(d_pass)
    d_inc_spread["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["A"]["wall_s"] = 15.0
    _expect_incomplete(d_inc_spread, "incomplete_s1_spread_void", cases)

    # 6. Repair Pass 1 regression cases (H1, H3, H4, H5, H7, M2, M4, M5, M7)
    # H1: omit F3 -> exit 2 with diagnostic ratios and G3=false
    d_no_f3 = copy.deepcopy(d_pass)
    del d_no_f3["scenarios"]["F3"]
    r_no_f3 = _expect_incomplete(d_no_f3, "H1_omit_F3", cases)
    if not (r_no_f3 and r_no_f3["g3_cas_gate"]["passed"] is False and "F1" in r_no_f3.get("diagnostic_ratios", {})):
        raise AssertionError(f"H1_omit_F3 missing diagnostic/g3=false: {r_no_f3}")

    # H1: omit B1 in S1 -> exit 2 and G3=false
    d_no_b1 = copy.deepcopy(d_pass)
    for p in d_no_b1["scenarios"]["F1"]["S1"]["pairs"]:
        del p["samples"]["B1"]
    r_no_b1 = _expect_incomplete(d_no_b1, "H1_omit_B1_S1", cases)
    if not (r_no_b1 and r_no_b1["g3_cas_gate"]["passed"] is False):
        raise AssertionError(f"H1_omit_B1_S1 missing g3=false: {r_no_b1}")

    # H1/H7: B0 vs B1 binary sha256 mismatch -> exit 2
    d_sha = copy.deepcopy(d_pass)
    d_sha["subjects"]["B1"]["sha256"] = "c" * 64
    d_sha["subjects"]["B1"]["sha256_after"] = "c" * 64
    _expect_incomplete(d_sha, "H1_H7_B_sha_mismatch", cases)

    # H1: B1 missing XBB_CAS=1 -> exit 2
    d_cas = copy.deepcopy(d_pass)
    d_cas["subjects"]["B1"]["env"]["XBB_CAS"] = "0"
    _expect_incomplete(d_cas, "H1_B1_CAS_disabled", cases)

    # H3: empty signing_id on both sides must NOT compare equal -> exit 2
    d_empty_sig = copy.deepcopy(d_pass)
    for sk in ("A", "B0", "B1"):
        d_empty_sig["scenarios"]["F2"]["S1"]["pairs"][0]["samples"][sk]["correctness"]["signing_id"] = ""
    _expect_incomplete(d_empty_sig, "H3_empty_signing_id", cases)

    # H4: S5 end pressure == 2 -> exit 2
    d_s5_p = copy.deepcopy(d_pass)
    d_s5_p["contended_s5"]["pairs"][0]["samples"]["A"]["idle_gate"]["vm_pressure_end"] = 2
    _expect_incomplete(d_s5_p, "H4_s5_end_pressure_2", cases)

    # H5: golden qualifies_cutover=False -> exit 2
    d_gold = copy.deepcopy(d_pass)
    d_gold["golden"]["qualifies_cutover"] = False
    _expect_incomplete(d_gold, "H5_golden_busy_host", cases)

    # M2: >10% CPU cross-check mismatch surfaced visibly in output
    d_cpu_warn = copy.deepcopy(d_pass)
    d_cpu_warn["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["B0"]["cpu_crosscheck_within_10pct"] = False
    res_w = evaluate(d_cpu_warn)
    if not (len(res_w["cpu_crosscheck_warnings"]) == 1 and "CPU Cross-Check Warnings" in format_report(res_w)):
        raise AssertionError(f"M2 cpu_crosscheck_warnings not surfaced: {res_w}")
    cases.append(("M2_cpu_crosscheck_surfaced", "WARN_SURFACED", res_w["exit_code"]))

    # M4: P3 wrapper_peak_mb >= 15 fails P2
    d_p3_mem = copy.deepcopy(d_pass)
    d_p3_mem["micro"]["p3_silent_child"]["wrapper_peak_mb"] = 16.0
    res_p3m = evaluate(d_p3_mem)
    if not (res_p3m["exit_code"] == 1 and "P2" in res_p3m["missed_claims"]):
        raise AssertionError(f"M4 p3_peak_in_p2 failed: {res_p3m}")
    cases.append(("M4_p3_peak_checked_in_P2", res_p3m["verdict"], res_p3m["exit_code"]))

    # M5: missing cache_total_gb -> exit 2 (no silent zero fallback)
    d_m5 = copy.deepcopy(d_pass)
    del d_m5["scenarios"]["F2"]["S4"]["pairs"][0]["samples"]["B1"]["cache_total_gb"]
    _expect_incomplete(d_m5, "M5_missing_cache_total", cases)

    # M7: initial null in pairs, unhashable warning_codes, zero baseline disk -> all controlled exit 2
    d_null = copy.deepcopy(d_pass)
    d_null["scenarios"]["F1"]["S1"]["pairs"][0] = None
    _expect_incomplete(d_null, "M7_null_pair_entry", cases)

    d_unhash = copy.deepcopy(d_pass)
    d_unhash["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["A"]["correctness"]["warning_codes"] = [{"bad": 1}]
    _expect_incomplete(d_unhash, "M7_unhashable_warning_codes", cases)

    d_zero_disk = copy.deepcopy(d_pass)
    d_zero_disk["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["A"]["purpose_disk_gb"] = 0.0
    _expect_incomplete(d_zero_disk, "M7_zero_baseline_disk", cases)

    print("check-host-performance.py --self-test")
    for name, verdict, code in cases:
        print(f"  PASS {name:32s} -> exit={code} {verdict}")
    print(f"PASS: all {len(cases)} synthetic evaluation cases verified")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", nargs="?", type=Path, help="Path to benchmark raw JSON file")
    parser.add_argument("--json", action="store_true", help="Emit evaluation summary as JSON")
    parser.add_argument("--self-test", action="store_true", help="Run synthetic fixture self-test suite")
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()
    if not args.input:
        parser.error("provide an input JSON path or --self-test")

    try:
        data = json.loads(args.input.read_text())
        res = evaluate(data)
    except IncompleteEvidence as exc:
        payload = {"verdict": "INCOMPLETE", "exit_code": 2, "reason": str(exc),
                   "g3_cas_gate": {"passed": False, "status": "incomplete"}}
        if args.json:
            print(json.dumps(payload, indent=2))
        else:
            print(f"Verdict: INCOMPLETE (exit 2)\n  Reason: {exc}", file=sys.stderr)
        return 2
    except (OSError, json.JSONDecodeError, TypeError, ValueError, KeyError, AttributeError) as exc:
        payload = {"verdict": "INCOMPLETE", "exit_code": 2, "reason": f"malformed input: {exc}",
                   "g3_cas_gate": {"passed": False, "status": "incomplete"}}
        if args.json:
            print(json.dumps(payload, indent=2))
        else:
            print(f"Verdict: INCOMPLETE (exit 2)\n  Malformed input: {exc}", file=sys.stderr)
        return 2

    if args.json:
        print(json.dumps(res, indent=2))
    else:
        print(format_report(res))
    return res["exit_code"]


if __name__ == "__main__":
    sys.exit(main())
