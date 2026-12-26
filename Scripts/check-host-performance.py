#!/usr/bin/env python3
"""Evaluate host benchmark evidence (eyebuild A vs xbb B0/B1/B) per architecture §6.5.

Exit codes:
  0  PASS (complete, C1-C4 pass, no B0 vs A regressions, P1-P7 claims met)
  1  FAIL (correctness), REGRESSION (B0 vs A), or TARGET_NOT_MET (P1-P7 miss)
  2  INCOMPLETE (missing gate/correctness record, <6 pairs, bad order, or A S1 spread >10%)
"""

import argparse
import copy
import json
import math
from pathlib import Path
import statistics
import sys

REQUIRED_SCENARIOS = ("S1", "S2", "S3", "S4")
MIN_PAIRS = 6
MIN_LEADS_PER_SUBJECT = 2


class IncompleteEvidence(Exception):
    pass


def require_complete(condition, detail):
    if not condition:
        raise IncompleteEvidence(detail)


def finite_pos(val, allow_zero=False):
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        return False
    if not math.isfinite(val):
        return False
    return val >= 0 if allow_zero else val > 0


def validate_idle_gate(gate, context, allow_contended_end_pressure=False):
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
    if not allow_contended_end_pressure:
        require_complete(gate["vm_pressure_end"] == 1,
                         f"{context}: vm_pressure_end={gate['vm_pressure_end']} != 1")
    require_complete(finite_pos(gate["loadavg_1m"], allow_zero=True) and gate["loadavg_1m"] < 2.0,
                     f"{context}: loadavg_1m={gate['loadavg_1m']} >= 2.0")
    require_complete(gate["thermal_state"] == "nominal",
                     f"{context}: thermal_state={gate['thermal_state']!r} != 'nominal'")
    require_complete(gate["ac_power"] is True, f"{context}: ac_power is not True")
    require_complete(gate["low_power_mode"] is False, f"{context}: low_power_mode is not False")
    require_complete(finite_pos(gate["swap_used_pct_start"], allow_zero=True) and gate["swap_used_pct_start"] <= 10.0,
                     f"{context}: swap_used_pct_start={gate['swap_used_pct_start']} > 10%")
    require_complete(finite_pos(gate["swap_growth_mb"], allow_zero=True) and gate["swap_growth_mb"] <= 256.0,
                     f"{context}: swap_growth_mb={gate['swap_growth_mb']} > 256 MB")
    require_complete(finite_pos(gate["free_space_gib"], allow_zero=True) and gate["free_space_gib"] >= 40.0,
                     f"{context}: free_space_gib={gate['free_space_gib']} < 40 GiB")


def validate_correctness_record(rec, context, is_s2=False, is_f3=False):
    require_complete(isinstance(rec, dict), f"{context}: missing correctness record")
    for k in ("exit_code", "errors", "warnings", "warning_codes", "product_ok", "codesign_ok"):
        require_complete(k in rec, f"{context}: correctness missing '{k}'")
    require_complete(isinstance(rec["exit_code"], int), f"{context}: non-integer exit_code")
    require_complete(isinstance(rec["errors"], int) and rec["errors"] >= 0, f"{context}: invalid errors count")
    require_complete(isinstance(rec["warnings"], int) and rec["warnings"] >= 0, f"{context}: invalid warnings count")
    require_complete(isinstance(rec["warning_codes"], list), f"{context}: warning_codes must be list")
    require_complete(isinstance(rec["product_ok"], bool), f"{context}: product_ok must be bool")
    require_complete(isinstance(rec["codesign_ok"], bool), f"{context}: codesign_ok must be bool")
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
    for idx, pair in enumerate(pairs):
        require_complete(isinstance(pair, dict), f"{context}[{idx}]: pair must be object")
        order = pair.get("order")
        require_complete(isinstance(order, list) and set(order) == set(expected_subjects) and len(order) == len(expected_subjects),
                         f"{context}[{idx}]: invalid order {order!r} for subjects {expected_subjects}")
        lead_counts[order[0]] += 1
    for subj, cnt in lead_counts.items():
        require_complete(cnt >= MIN_LEADS_PER_SUBJECT,
                         f"{context}: subject '{subj}' led only {cnt} times (need >= {MIN_LEADS_PER_SUBJECT})")


def median_ratio(b_vals, a_vals):
    med_a = statistics.median(a_vals)
    med_b = statistics.median(b_vals)
    ratio = med_b / med_a if med_a > 0 else float("inf")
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


def evaluate(data):
    require_complete(isinstance(data, dict), "top-level JSON must be an object")
    for section in ("subjects", "scenarios", "golden", "micro", "contended_s5"):
        require_complete(section in data, f"missing top-level section '{section}'")

    scenarios = data["scenarios"]
    require_complete(isinstance(scenarios, dict) and len(scenarios) > 0, "scenarios must be non-empty object")

    golden = data["golden"]
    require_complete(isinstance(golden, dict) and isinstance(golden.get("passed"), bool)
                     and isinstance(golden.get("exit_code"), int),
                     "golden parity record incomplete")

    micro = data["micro"]
    require_complete(isinstance(micro, dict), "micro section must be object")
    for mkey in ("p1_startup", "p2_1gib_output", "p3_silent_child"):
        require_complete(isinstance(micro.get(mkey), dict), f"micro.{mkey} missing")
        validate_idle_gate(micro[mkey].get("idle_gate"), f"micro.{mkey}")

    p1_m = micro["p1_startup"]
    require_complete(isinstance(p1_m.get("runs"), int) and p1_m["runs"] >= 100,
                     "micro.p1_startup requires runs >= 100")
    require_complete(finite_pos(p1_m.get("A_p50_ms")) and finite_pos(p1_m.get("B_p50_ms")),
                     "micro.p1_startup requires positive A_p50_ms and B_p50_ms")

    p2_m = micro["p2_1gib_output"]
    require_complete(isinstance(p2_m.get("output_bytes"), int) and p2_m["output_bytes"] >= 1024 ** 3,
                     "micro.p2_1gib_output requires output_bytes >= 1 GiB")
    require_complete(finite_pos(p2_m.get("wrapper_peak_mb")) and isinstance(p2_m.get("exit_code"), int),
                     "micro.p2_1gib_output requires wrapper_peak_mb and exit_code")

    p3_m = micro["p3_silent_child"]
    require_complete(finite_pos(p3_m.get("duration_s")) and p3_m["duration_s"] >= 60.0,
                     "micro.p3_silent_child requires duration_s >= 60")
    require_complete(finite_pos(p3_m.get("wrapper_cpu_s"), allow_zero=True) and isinstance(p3_m.get("exit_code"), int),
                     "micro.p3_silent_child requires wrapper_cpu_s and exit_code")

    # 1. Validate completeness across all fixtures and scenarios (S1-S4) and S5.
    fixture_subjects = {}
    for fixture, fdata in scenarios.items():
        require_complete(isinstance(fdata, dict), f"{fixture}: must be object")
        for scen in REQUIRED_SCENARIOS:
            require_complete(scen in fdata and isinstance(fdata[scen], dict), f"{fixture}.{scen}: missing")
            pairs = fdata[scen].get("pairs")
            require_complete(isinstance(pairs, list) and len(pairs) >= MIN_PAIRS,
                             f"{fixture}.{scen}: need >= {MIN_PAIRS} pairs")
            first_samples = pairs[0].get("samples")
            require_complete(isinstance(first_samples, dict) and "A" in first_samples and "B0" in first_samples,
                             f"{fixture}.{scen}: pairs must contain A and B0")
            subjs = sorted(first_samples.keys())
            if scen == "S1":
                fixture_subjects[fixture] = subjs
            validate_order(pairs, subjs, f"{fixture}.{scen}")
            s2_seen_expected = set()
            for idx, pair in enumerate(pairs):
                samples = pair.get("samples")
                require_complete(isinstance(samples, dict) and set(samples.keys()) == set(subjs),
                                 f"{fixture}.{scen}[{idx}]: inconsistent subject set")
                for subj in subjs:
                    s = samples[subj]
                    ctx = f"{fixture}.{scen}[{idx}].{subj}"
                    require_complete(isinstance(s, dict), f"{ctx}: sample must be object")
                    validate_idle_gate(s.get("idle_gate"), ctx)
                    validate_correctness_record(s.get("correctness"), ctx,
                                                is_s2=(scen == "S2"), is_f3=(fixture == "F3"))
                    for mfield, allow_zero in (
                        ("wall_s", False),
                        ("cpu_s", False),
                        ("tree_peak_mb", False),
                        ("wrapper_peak_mb", False),
                        ("purpose_disk_gb", True),
                    ):
                        require_complete(finite_pos(s.get(mfield), allow_zero=allow_zero),
                                         f"{ctx}: missing/invalid {mfield}")
                    require_complete(s.get("lock_wait_ms") == 0,
                                     f"{ctx}: expected lock_wait_ms == 0, got {s.get('lock_wait_ms')!r}")
                    if scen == "S2":
                        s2_seen_expected.add(s["correctness"]["marker_expected"])
            if scen == "S2":
                require_complete(s2_seen_expected == {True, False},
                                 f"{fixture}.S2: must include both edit (True) and revert (False) marker samples")
            if scen == "S1":
                a_walls = [p["samples"]["A"]["wall_s"] for p in pairs]
                med = statistics.median(a_walls)
                spread = (max(a_walls) - min(a_walls)) / med if med > 0 else float("inf")
                require_complete(spread <= 0.10,
                                 f"{fixture}.S1: A wall spread {(spread * 100):.2f}% exceeds 10% (session void)")

    # Validate S5 contended
    s5 = data["contended_s5"]
    require_complete(isinstance(s5, dict), "contended_s5 must be object")
    s5_pairs = s5.get("pairs")
    validate_order(s5_pairs, ["A", "B"], "contended_s5")
    for idx, pair in enumerate(s5_pairs):
        samples = pair.get("samples")
        require_complete(isinstance(samples, dict) and set(samples.keys()) == {"A", "B"},
                         f"contended_s5[{idx}]: must contain A and B")
        for subj in ("A", "B"):
            s = samples[subj]
            ctx = f"contended_s5[{idx}].{subj}"
            require_complete(isinstance(s, dict), f"{ctx}: must be object")
            validate_idle_gate(s.get("idle_gate"), ctx, allow_contended_end_pressure=True)
            validate_correctness_record(s.get("correctness"), ctx)
            for mfield in ("pair_wall_s", "summed_tree_peak_mb", "wrapper_peak_mb"):
                require_complete(finite_pos(s.get(mfield)), f"{ctx}: invalid {mfield}")
            require_complete(isinstance(s.get("max_vm_pressure_level"), int),
                             f"{ctx}: missing max_vm_pressure_level")

    # 2. Correctness checks C1-C4 (any failure -> FAIL, no performance verdict issued)
    correctness_failures = []
    c1_b1_failures = []
    c2_b1_failures = []
    c3_b1_failures = []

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
        for parity_key in ("signing_id", "team_id", "entitlements_sha256", "macho_platform", "macho_minos"):
            if parity_key in a_c or parity_key in b_c:
                if a_c.get(parity_key) != b_c.get(parity_key):
                    local_c2.append(f"{ctx} ({subj_name}): {parity_key} mismatch A={a_c.get(parity_key)!r} "
                                    f"{subj_name}={b_c.get(parity_key)!r}")
        if is_f3 and (not a_c.get("bundle_verify_ok") or not b_c.get("bundle_verify_ok")):
            local_c2.append(f"{ctx} ({subj_name}): F3 bundle_verify_ok failed")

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

    for fixture, fdata in scenarios.items():
        for scen in REQUIRED_SCENARIOS:
            for idx, pair in enumerate(fdata[scen]["pairs"]):
                a_c = pair["samples"]["A"]["correctness"]
                for subj, sample in pair["samples"].items():
                    if subj == "A":
                        continue
                    check_pair_correctness(f"{fixture}.{scen}[{idx}]", a_c, sample["correctness"], subj,
                                           is_s2=(scen == "S2"), is_f3=(fixture == "F3"))

    for idx, pair in enumerate(s5_pairs):
        check_pair_correctness(f"S5[{idx}]", pair["samples"]["A"]["correctness"],
                               pair["samples"]["B"]["correctness"], "B")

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
            "g3_cas_gate": {"passed": False, "reason": "correctness failure"},
        }

    # 3. No-regression gates (B0 vs A, every fixture, S1-S4)
    regressions = []
    b0_vs_a = {}
    for fixture, fdata in scenarios.items():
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

    # P2: Wrapper memory bounded (< 15 MB in every B sample and 1 GiB synthetic run)
    max_wrapper_mb = p2_m["wrapper_peak_mb"]
    p2_breaches = []
    if p2_m["exit_code"] != 0 or p2_m["wrapper_peak_mb"] >= 15.0:
        p2_breaches.append(f"1GiB synthetic: exit={p2_m['exit_code']} peak={p2_m['wrapper_peak_mb']:.2f}MB")
    for fixture, fdata in scenarios.items():
        for scen in REQUIRED_SCENARIOS:
            for idx, pair in enumerate(fdata[scen]["pairs"]):
                for subj in ("B0", "B1"):
                    if subj in pair["samples"]:
                        wp = pair["samples"][subj]["wrapper_peak_mb"]
                        max_wrapper_mb = max(max_wrapper_mb, wp)
                        if wp >= 15.0:
                            p2_breaches.append(f"{fixture}.{scen}[{idx}].{subj}: wrapper_peak_mb={wp:.2f} >= 15.0")
    for idx, pair in enumerate(s5_pairs):
        wp = pair["samples"]["B"]["wrapper_peak_mb"]
        max_wrapper_mb = max(max_wrapper_mb, wp)
        if wp >= 15.0:
            p2_breaches.append(f"S5[{idx}].B: wrapper_peak_mb={wp:.2f} >= 15.0")
    claims["P2"] = {
        "passed": len(p2_breaches) == 0,
        "max_wrapper_peak_mb": max_wrapper_mb,
        "breaches": p2_breaches,
    }

    # P3: Wrapper idle while child silent (<= 0.05 s over 60 s)
    p3_ok = (p3_m["exit_code"] == 0) and (p3_m["wrapper_cpu_s"] <= 0.05)
    claims["P3"] = {
        "passed": p3_ok,
        "wrapper_cpu_s": p3_m["wrapper_cpu_s"],
        "duration_s": p3_m["duration_s"],
        "exit_code": p3_m["exit_code"],
    }

    # P4: Shared caches make fresh worktree cheaper (B1 vs A, S4, F2 and F3)
    p4_targets = [f for f in ("F2", "F3") if f in scenarios]
    require_complete(len(p4_targets) > 0, "P4 requires at least one of F2 or F3 in scenarios")
    p4_details = {}
    p4_ok = True
    cas_ineffective = False
    for fixture in p4_targets:
        pairs = scenarios[fixture]["S4"]["pairs"]
        require_complete(all("B1" in p["samples"] for p in pairs), f"{fixture}.S4 missing B1 samples for P4")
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

    # P5: Caching does not cost steady-state time (B1 vs A, S2 and S3)
    p5_details = {}
    p5_ok = True
    for fixture, fdata in scenarios.items():
        p5_details[fixture] = {}
        for scen in ("S2", "S3"):
            pairs = fdata[scen]["pairs"]
            if not all("B1" in p["samples"] for p in pairs):
                require_complete(False, f"{fixture}.{scen} missing B1 samples for P5")
            wall = median_ratio([p["samples"]["B1"]["wall_s"] for p in pairs],
                                [p["samples"]["A"]["wall_s"] for p in pairs])
            cpu = median_ratio([p["samples"]["B1"]["cpu_s"] for p in pairs],
                               [p["samples"]["A"]["cpu_s"] for p in pairs])
            s_ok = (wall["ratio"] <= 1.03) and (cpu["ratio"] <= 1.03)
            if not s_ok:
                p5_ok = False
            p5_details[fixture][scen] = {"wall": wall, "cpu": cpu, "passed": s_ok}
    claims["P5"] = {"passed": p5_ok, "fixtures": p5_details}

    # P6: Shared cache disk cost bounded (growth after S1+S4 <= 1.5x purpose size; total <= cache_limit_gb)
    cache_limit_gb = float(data.get("cache_limit_gb", 20.0))
    p6_breaches = []
    p6_details = {}
    max_cache_total_gb = 0.0
    for fixture, fdata in scenarios.items():
        s1_pairs = fdata["S1"]["pairs"]
        s4_pairs = fdata["S4"]["pairs"]
        if not all("B1" in p["samples"] for p in s1_pairs + s4_pairs):
            continue
        purpose_gb = statistics.median(p["samples"]["B1"]["purpose_disk_gb"] for p in s1_pairs)
        s1_growth = statistics.median(p["samples"]["B1"].get("cache_growth_gb", 0.0) for p in s1_pairs)
        s4_growth = statistics.median(p["samples"]["B1"].get("cache_growth_gb", 0.0) for p in s4_pairs)
        combined_growth = s1_growth + s4_growth
        max_total = max(
            (p["samples"]["B1"].get("cache_total_gb", 0.0) for scen in REQUIRED_SCENARIOS for p in fdata[scen]["pairs"] if "B1" in p["samples"]),
            default=0.0,
        )
        max_cache_total_gb = max(max_cache_total_gb, max_total)
        limit_for_fixture = 1.5 * purpose_gb
        f_ok = (combined_growth <= limit_for_fixture) and (max_total <= cache_limit_gb)
        if combined_growth > limit_for_fixture:
            p6_breaches.append(f"{fixture}: cache growth S1+S4={combined_growth:.3f}GB > 1.5x purpose ({limit_for_fixture:.3f}GB)")
        if max_total > cache_limit_gb:
            p6_breaches.append(f"{fixture}: cache_total_gb={max_total:.3f}GB > limit {cache_limit_gb:.3f}GB")
        p6_details[fixture] = {
            "purpose_disk_gb": purpose_gb,
            "s1_plus_s4_cache_growth_gb": combined_growth,
            "max_cache_total_gb": max_total,
            "passed": f_ok,
        }
    claims["P6"] = {
        "passed": len(p6_breaches) == 0,
        "cache_limit_gb": cache_limit_gb,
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
    if "stall_tests" in data and isinstance(data["stall_tests"], dict):
        claims["P8"] = {"passed": bool(data["stall_tests"].get("passed", False)),
                        "cases": data["stall_tests"].get("cases", [])}

    # G3 CAS gate = C1-C3 with XBB_CAS=1 (already passed above) + P4 + P5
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
        "g3_cas_gate": {"passed": g3_passed, "status": g3_status},
    }


def format_report(res):
    lines = [f"Verdict: {res['verdict']} (exit {res['exit_code']})"]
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
    }


def _sample(wall, cpu, mem, wrapper_mb, disk_gb, cache_growth=0.0, cache_total=0.5,
            marker_expected=None, marker_present=None, is_f3=False):
    corr = {
        "exit_code": 0,
        "errors": 0,
        "warnings": 2,
        "warning_codes": ["W-unused", "W-deprecated"],
        "product_ok": True,
        "codesign_ok": True,
        "signing_id": "com.example.App",
        "team_id": "",
        "entitlements_sha256": "abc123",
        "macho_platform": "MACOS",
        "macho_minos": "14.0",
    }
    if is_f3:
        corr["bundle_verify_ok"] = True
    if marker_expected is not None:
        corr["marker_expected"] = marker_expected
        corr["marker_present"] = marker_present
    return {
        "wall_s": wall,
        "cpu_s": cpu,
        "wait4_cpu_s": cpu,
        "cpu_crosscheck_within_10pct": True,
        "tree_peak_mb": mem,
        "largest_process_mb": mem * 0.5,
        "wrapper_peak_mb": wrapper_mb,
        "purpose_disk_gb": disk_gb,
        "cache_growth_gb": cache_growth,
        "cache_total_gb": cache_total,
        "lock_wait_ms": 0,
        "max_vm_pressure_level": 1,
        "idle_gate": _passing_gate(),
        "correctness": corr,
    }


def _make_passing_dataset():
    orders = [
        ["A", "B0", "B1"],
        ["B0", "B1", "A"],
        ["B1", "A", "B0"],
        ["A", "B1", "B0"],
        ["B0", "A", "B1"],
        ["B1", "B0", "A"],
    ]

    def make_scen(a_w, a_c, b0_w, b0_c, b1_w, b1_c, is_s2=False, is_f3=False, cache_growth=0.0):
        pairs = []
        for idx, order in enumerate(orders):
            jitter = 1.0 + ((idx % 3) - 1) * 0.01  # +/- 1%, well within 10% spread
            mk = (idx % 2 == 0) if is_s2 else None
            pairs.append({
                "pair_index": idx,
                "order": list(order),
                "samples": {
                    "A": _sample(a_w * jitter, a_c * jitter, 800.0, 4.8, 1.0, 0.0, 0.0, mk, mk, is_f3),
                    "B0": _sample(b0_w * jitter, b0_c * jitter, 805.0, 5.2, 1.0, 0.0, 0.0, mk, mk, is_f3),
                    "B1": _sample(b1_w * jitter, b1_c * jitter, 810.0, 5.5, 1.0, cache_growth, 2.5, mk, mk, is_f3),
                },
            })
        return {"pairs": pairs}

    s5_orders = [["A", "B"], ["B", "A"], ["A", "B"], ["B", "A"], ["A", "B"], ["B", "A"]]
    s5_pairs = []
    for idx, order in enumerate(s5_orders):
        s5_pairs.append({
            "pair_index": idx,
            "order": list(order),
            "samples": {
                "A": {
                    "pair_wall_s": 24.0,
                    "summed_tree_peak_mb": 2200.0,
                    "max_vm_pressure_level": 2,
                    "wrapper_peak_mb": 5.0,
                    "idle_gate": {**_passing_gate(), "vm_pressure_end": 2},
                    "correctness": {
                        "exit_code": 0, "errors": 0, "warnings": 0, "warning_codes": [],
                        "product_ok": True, "codesign_ok": True,
                    },
                },
                "B": {
                    "pair_wall_s": 22.0,
                    "summed_tree_peak_mb": 1700.0,
                    "max_vm_pressure_level": 1,
                    "wrapper_peak_mb": 5.4,
                    "idle_gate": _passing_gate(),
                    "correctness": {
                        "exit_code": 0, "errors": 0, "warnings": 0, "warning_codes": [],
                        "product_ok": True, "codesign_ok": True,
                    },
                },
            },
        })

    return {
        "schema_version": 1,
        "cache_limit_gb": 20.0,
        "subjects": {"A": {"sha256": "aaa"}, "B0": {"sha256": "bbb"}, "B1": {"sha256": "bbb"}},
        "golden": {"passed": True, "exit_code": 0},
        "stall_tests": {"passed": True, "cases": ["T-stall-1", "T-stall-2", "T-stall-3", "T-stall-4", "T-stall-5"]},
        "micro": {
            "p1_startup": {"runs": 100, "A_p50_ms": 14.0, "B_p50_ms": 7.5, "idle_gate": _passing_gate()},
            "p2_1gib_output": {"output_bytes": 1024 ** 3, "wrapper_peak_mb": 6.8, "exit_code": 0, "idle_gate": _passing_gate()},
            "p3_silent_child": {"duration_s": 60.0, "wrapper_cpu_s": 0.015, "exit_code": 0, "idle_gate": _passing_gate()},
        },
        "scenarios": {
            "F1": {
                "S1": make_scen(12.0, 50.0, 11.9, 49.5, 12.1, 50.2, cache_growth=0.4),
                "S2": make_scen(3.0, 8.0, 3.0, 8.0, 3.02, 8.05, is_s2=True),
                "S3": make_scen(0.8, 1.2, 0.78, 1.18, 0.79, 1.20),
                "S4": make_scen(12.0, 50.0, 11.9, 49.5, 11.5, 48.0, cache_growth=0.2),
            },
            "F2": {
                "S1": make_scen(8.0, 28.0, 8.0, 28.0, 8.1, 28.2, cache_growth=0.5),
                "S2": make_scen(2.2, 5.0, 2.2, 5.0, 2.22, 5.05, is_s2=True),
                "S3": make_scen(0.9, 1.4, 0.89, 1.38, 0.90, 1.40),
                "S4": make_scen(8.0, 28.0, 8.0, 28.0, 4.8, 16.0, cache_growth=0.3),
            },
            "F3": {
                "S1": make_scen(18.0, 80.0, 18.1, 80.2, 18.2, 80.5, is_f3=True, cache_growth=0.6),
                "S2": make_scen(5.5, 14.0, 5.5, 14.0, 5.55, 14.1, is_s2=True, is_f3=True),
                "S3": make_scen(4.2, 6.0, 4.18, 5.95, 4.22, 6.02, is_f3=True),
                "S4": make_scen(18.0, 80.0, 18.0, 80.0, 10.5, 45.0, is_f3=True, cache_growth=0.3),
            },
        },
        "contended_s5": {"fixtures": ["F1", "F2"], "pairs": s5_pairs},
    }


def run_self_test():
    cases = []

    # 1. PASS
    d_pass = _make_passing_dataset()
    res = evaluate(d_pass)
    assert res["exit_code"] == 0 and res["verdict"] == "PASS" and res["g3_cas_gate"]["passed"] is True, res
    cases.append(("pass", res["verdict"], res["exit_code"]))

    # 2. REGRESSION (B0 vs A wall ratio > 1.03)
    d_reg = copy.deepcopy(d_pass)
    for p in d_reg["scenarios"]["F2"]["S1"]["pairs"]:
        p["samples"]["B0"]["wall_s"] *= 1.08
    res = evaluate(d_reg)
    assert res["exit_code"] == 1 and res["verdict"] == "REGRESSION", res
    cases.append(("regression_wall", res["verdict"], res["exit_code"]))

    # 3. MISSED CLAIM (P4 CAS ineffective: B1 S4 ratio = 0.95 > 0.70 & > 0.90)
    d_miss = copy.deepcopy(d_pass)
    for p in d_miss["scenarios"]["F2"]["S4"]["pairs"]:
        p["samples"]["B1"]["wall_s"] = p["samples"]["A"]["wall_s"] * 0.95
        p["samples"]["B1"]["cpu_s"] = p["samples"]["A"]["cpu_s"] * 0.95
    res = evaluate(d_miss)
    assert res["exit_code"] == 1 and res["verdict"] == "TARGET_NOT_MET", res
    assert res["claims"]["P4"]["cas_ineffective"] is True and res["g3_cas_gate"]["status"] == "ineffective", res
    cases.append(("missed_claim_p4_ineffective", res["verdict"], res["exit_code"]))

    # 3b. MISSED CLAIM (P2 wrapper >= 15 MB, P3 > 0.05s, P7 pressure level 4)
    d_miss2 = copy.deepcopy(d_pass)
    d_miss2["micro"]["p2_1gib_output"]["wrapper_peak_mb"] = 18.5
    d_miss2["micro"]["p3_silent_child"]["wrapper_cpu_s"] = 0.12
    d_miss2["contended_s5"]["pairs"][0]["samples"]["B"]["max_vm_pressure_level"] = 4
    res = evaluate(d_miss2)
    assert res["exit_code"] == 1 and res["verdict"] == "TARGET_NOT_MET", res
    assert set(res["missed_claims"]) >= {"P2", "P3", "P7"}, res
    cases.append(("missed_claim_p2_p3_p7", res["verdict"], res["exit_code"]))

    # 4. CORRECTNESS FAIL (C1 warning mismatch with B1, C2 codesign fail, C3 marker mismatch, C4 golden fail)
    d_fail_c1 = copy.deepcopy(d_pass)
    d_fail_c1["scenarios"]["F2"]["S1"]["pairs"][0]["samples"]["B1"]["correctness"]["warning_codes"] = ["W-unused"]
    res = evaluate(d_fail_c1)
    assert res["exit_code"] == 1 and res["verdict"] == "FAIL" and res["performance"] is None, res
    cases.append(("correctness_fail_c1", res["verdict"], res["exit_code"]))

    d_fail_c3 = copy.deepcopy(d_pass)
    d_fail_c3["scenarios"]["F1"]["S2"]["pairs"][0]["samples"]["B0"]["correctness"]["marker_present"] = False
    res = evaluate(d_fail_c3)
    assert res["exit_code"] == 1 and res["verdict"] == "FAIL", res
    cases.append(("correctness_fail_c3", res["verdict"], res["exit_code"]))

    d_fail_c4 = copy.deepcopy(d_pass)
    d_fail_c4["golden"]["passed"] = False
    d_fail_c4["golden"]["exit_code"] = 1
    res = evaluate(d_fail_c4)
    assert res["exit_code"] == 1 and res["verdict"] == "FAIL", res
    cases.append(("correctness_fail_c4", res["verdict"], res["exit_code"]))

    # 5. INCOMPLETE (exit 2): missing gate, missing correctness, < 6 pairs, A S1 spread > 10%
    d_inc_gate = copy.deepcopy(d_pass)
    del d_inc_gate["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["A"]["idle_gate"]
    try:
        evaluate(d_inc_gate)
        raise AssertionError("expected IncompleteEvidence for missing idle_gate")
    except IncompleteEvidence as exc:
        cases.append(("incomplete_missing_gate", f"INCOMPLETE ({exc})", 2))

    d_inc_corr = copy.deepcopy(d_pass)
    del d_inc_corr["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["B0"]["correctness"]
    try:
        evaluate(d_inc_corr)
        raise AssertionError("expected IncompleteEvidence for missing correctness")
    except IncompleteEvidence as exc:
        cases.append(("incomplete_missing_correctness", f"INCOMPLETE ({exc})", 2))

    d_inc_pairs = copy.deepcopy(d_pass)
    d_inc_pairs["scenarios"]["F2"]["S3"]["pairs"] = d_inc_pairs["scenarios"]["F2"]["S3"]["pairs"][:4]
    try:
        evaluate(d_inc_pairs)
        raise AssertionError("expected IncompleteEvidence for < 6 pairs")
    except IncompleteEvidence as exc:
        cases.append(("incomplete_too_few_pairs", f"INCOMPLETE ({exc})", 2))

    d_inc_spread = copy.deepcopy(d_pass)
    d_inc_spread["scenarios"]["F1"]["S1"]["pairs"][0]["samples"]["A"]["wall_s"] = 15.0
    try:
        evaluate(d_inc_spread)
        raise AssertionError("expected IncompleteEvidence for A S1 spread > 10%")
    except IncompleteEvidence as exc:
        cases.append(("incomplete_s1_spread_void", f"INCOMPLETE ({exc})", 2))

    print("check-host-performance.py --self-test")
    for name, verdict, code in cases:
        print(f"  PASS {name:30s} -> exit={code} {verdict}")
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
        if args.json:
            print(json.dumps({"verdict": "INCOMPLETE", "exit_code": 2, "reason": str(exc)}, indent=2))
        else:
            print(f"Verdict: INCOMPLETE (exit 2)\n  Reason: {exc}", file=sys.stderr)
        return 2
    except (OSError, json.JSONDecodeError) as exc:
        print(f"Verdict: INCOMPLETE (exit 2)\n  Failed to read input: {exc}", file=sys.stderr)
        return 2

    if args.json:
        print(json.dumps(res, indent=2))
    else:
        print(format_report(res))
    return res["exit_code"]


if __name__ == "__main__":
    sys.exit(main())
