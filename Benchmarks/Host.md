# Host Coordinator Benchmark (`eyebuild` vs `xbb`)

**Status: `not measured`.**

No real `A` (`~/.local/bin/eyebuild`) vs `B0`/`B1`/`B` (`xbb` invoked via an `eyebuild` symlink) benchmark session has been executed yet because:

1. This branch (`oozoofrog/xbb-m4-scripts`) contains the M4a measurement harness, sampler, evaluator, golden parity script, and cutover kit prior to integration of the M1–M3 `XBBHost` / `XBBGovernor` / `XBBCacheKit` binary.
2. The host failed the §6.3 idle gate during verification (`python3 -B Scripts/bench-host.py --check-idle`, exit `1`):

```text
Idle Gate (§6.3): FAIL
  [FAIL] 1_external_build_activity: value=detected (req: noMatch)
  [PASS] 2_vm_pressure_level: value=1 (req: == 1)
  [FAIL] 3_loadavg_1m: value=16.4541015625 (req: < 2.0)
  [PASS] 4_thermal_power: value={'thermal_state': 'nominal', 'ac_power': True, 'low_power_mode': False} (req: nominal + AC Power + low_power_mode=false)
  [FAIL] 5_swap_used_pct: value=45.74 (req: <= 10.0% of physical RAM)
  [PASS] 6_free_space_gib: value=135.47 (req: >= 40.0 GiB)
  [INFO] 7_a_s1_spread: evaluated per session (req: (max-min)/median <= 10%)
```

Per §5.5 Done 5 and §6.3, no benchmark sample is recorded while any idle gate fails, and no idle-gate threshold is weakened.

## Qualification Matrix

Per `architecture-and-roadmap.md` §6.1–§6.5, cutover qualification requires the scenario-specific matrix:
- **S1–S4:** `{F1, F2, F3}` × `{A, B0, B1}` (`>= 6` alternating pairs each).
- **S5:** `{F1, F2}` × `{A, B}` in dedicated fresh `s5_A`/`s5_B` roots (`>= 6` alternating pairs with verified concurrency overlap and start/end `vm_pressure_level == 1`).
- **Micro & C4:** P1 (100 interleaved pairs + peak gate), P2 (exact `1,073,741,824` B payload + capture active), P3 (60 s silent child root-only CPU & peak), and strict `host-golden.sh` (`qualifies_cutover: true`, matching `B` binary SHA-256).

## Reproduction Plan (Once Integrated Binary Exists and Host Is Idle)

Stage `$STAGE_QUAL/xbb` per `CUTOVER.md` Preconditions step 2 first, then use a fresh timestamped result path per attempt and chain every step with `&&` so an unset stage, idle-gate failure, or aborted run can never fall through to evaluate a stale artifact:

```bash
ATTEMPT_ID="$(date +%Y%m%d-%H%M%S)"
BENCH_OUT="Benchmarks/Host/host-bench-${ATTEMPT_ID}.json"
BENCH_PRIV="/Volumes/InternalFast/build/xbb-eyebuild/host-bench-private-${ATTEMPT_ID}.json"

mkdir -p Benchmarks/Host /Volumes/InternalFast/build/xbb-eyebuild \
  && test -n "${STAGE_QUAL:-}" && test -x "$STAGE_QUAL/xbb" \
  && python3 -B Scripts/bench-host.py --check-idle \
  && python3 -B Scripts/bench-host.py \
       --subject-a "$HOME/.local/bin/eyebuild" \
       --xbb "$STAGE_QUAL/xbb" \
       --fixtures F1 F2 F3 \
       --scenarios S1 S2 S3 S4 S5 \
       --pairs 6 \
       --output "$BENCH_OUT" \
       --private-out "$BENCH_PRIV" \
  && python3 -B Scripts/check-host-performance.py "$BENCH_OUT"
```

(`bench-host.py` also refuses pre-existing `--output` / `--private-out` paths unless `--overwrite` is explicitly passed, and `--overwrite` replaces any prior file with an `INCOMPLETE` stub before starting.)

## Pending Result Tables (`not measured`)

| Fixture | Scenario | A median (min–max) | B0 median (min–max) | B1 median (min–max) | B0/A | B1/A | Verdict |
| --- | --- | --- | --- | --- | --- | --- | --- |
| F1 (`xcode-badass-build`) | S1–S4 | `not measured` | `not measured` | `not measured` | — | — | `not measured` |
| F2 (`WeatherDesk`) | S1–S4 | `not measured` | `not measured` | `not measured` | — | — | `not measured` |
| F3 (`App3`, anonymized) | S1–S4 | `not measured` | `not measured` | `not measured` | — | — | `not measured` |
| S5 (`F1 + F2`, dedicated `s5_A`/`s5_B` roots) | S5 | `not measured` | — | `not measured` (B default) | — | — | `not measured` |

| Gate / Claim | Criterion | Verdict |
| --- | --- | --- |
| C1–C4 | Exit/warning/codesign/arch-slices/marker/F3-per-comparison/strict-golden parity | `not measured` |
| B0 vs A | Wall ≤ 1.03, CPU ≤ 1.03, tree peak ≤ 1.05, disk ≤ 1.01 | `not measured` |
| P1–P8 | Overhead, RSS, idle CPU, S4 CAS, S2/S3 cost, `.cache` disk, S5 contention, stall tests | `not measured` |
| G3 (CAS default) | Full matrix + B1 C1–C3 + `"xcode-cas"` pool proof + P4 (F2 & F3) + P5 | `not measured` |
