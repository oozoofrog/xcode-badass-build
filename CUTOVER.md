# `eyebuild` → `xbb` Cutover Runbook

This runbook covers the phased cutover of `~/.local/bin/eyebuild` to the unified `xbb` binary (`argv[0]` personality dispatch), matching `architecture-and-roadmap.md` §3.6–§3.7.

> **Owner actions:** Phases B and C modify `~/.local/bin/eyebuild`, `~/.agents/hooks/*`, and `~/.agents/skills/build-run/SKILL.md`. They are **never** executed automatically by agent scripts or tests.

## Qualification Matrix

The cutover benchmark qualification matrix is scenario-specific (matching `architecture-and-roadmap.md` §6.1–§6.5):
- **S1–S4 (idle single-build):** fixtures `{F1, F2, F3}` × subjects `{A, B0, B1}` (`>= 6` alternating pairs each; `B0` has `XBB_GOVERNOR=0 XBB_CAS=0`; `B1` has `XBB_CAS=1` and verified `"xcode-cas"` pool activation on F2/F3).
- **S5 (contended two-seat pair):** fixtures `{F1, F2}` × subjects `{A, B}` in fresh dedicated `s5_A`/`s5_B` roots (`>= 6` alternating pairs with verified concurrency overlap and start/end `vm_pressure_level == 1`).
- **Micro & C4:** P1 (100 interleaved pairs + peak gate), P2 (exact `1,073,741,824` B payload + capture active), P3 (60 s silent child root-only CPU & peak), and strict `host-golden.sh` (`qualifies_cutover: true`, `candidate_sha256 == B_sha256`).

## Preconditions (Before Phase B)

1. All M1–M4 unit and integration tests pass (`T-stall-1`…`T-stall-5` included).
2. Stage a fixed immutable candidate copy, record its SHA-256, and pass strict `host-golden.sh` on an **idle host** (must exit `0` and emit `qualifies_cutover: true`; `--allow-busy-host` is diagnostic-only and unconditionally emits `qualifies_cutover: false`):
   ```bash
   STAGE_QUAL="$(mktemp -d /Volumes/InternalFast/build/xbb-qualify.XXXXXX)"
   install -m 0555 "$HOME/.local/bin/xbb" "$STAGE_QUAL/xbb"
   ln -s "$STAGE_QUAL/xbb" "$STAGE_QUAL/eyebuild"
   QUALIFIED_SHA="$(shasum -a 256 "$STAGE_QUAL/xbb" | awk '{print $1}')"
   test -n "$QUALIFIED_SHA"
   (
     trap 'rm -f "$STAGE_QUAL/golden-receipt.json"' EXIT
     bash Scripts/host-golden.sh --json-receipt "$STAGE_QUAL/golden-receipt.json" \
       "$STAGE_QUAL/eyebuild" "$HOME/.local/bin/eyebuild"
   )
   ```
3. Run idle-gated host benchmarks (`Scripts/bench-host.py` + `Scripts/check-host-performance.py`) against the same `$STAGE_QUAL/xbb` binary; verify C1–C4 and `B0 vs A` no-regression gates pass (`exit 0`, or owner-approved `TARGET_NOT_MET` on non-blocking claims), with `golden_parity.candidate_sha256 == subjects.B0.sha256 == subjects.B1.sha256 == subjects.B.sha256 == "$QUALIFIED_SHA"`.
4. **CAS default decision (D2):** Flip `XBB_CAS` default from opt-in to on **only** if gate `G3` (`C1–C3` with `XBB_CAS=1` + `P4` across both F2 and F3 + `P5`) passes on the full matrix.

---

## Phase A — Side-by-Side Installation (Canary)

Installs `xbb` into `~/.local/bin/xbb` without touching `~/.local/bin/eyebuild`. Once Phase B links `eyebuild -> xbb`, updating `~/.local/bin/xbb` updates the live shim too and therefore **requires `--expected-sha256 <64-hex>`**. Self-build uses direct `swift build -c release --scratch-path /Volumes/InternalFast/build/xbb/self` and never invokes the `eyebuild` shim (§3.6 step 6).

```bash
bash Scripts/install-host.sh
```

Canary sessions opt in by prepending a temporary directory containing `eyebuild -> ~/.local/bin/xbb` to `PATH`:

```bash
mkdir -p "$HOME/.local/share/xbb-canary"
ln -sf "$HOME/.local/bin/xbb" "$HOME/.local/share/xbb-canary/eyebuild"
PATH="$HOME/.local/share/xbb-canary:$PATH" eyebuild status --json
```

**Coexistence guarantees during Phase A:**
- Lock files (`global-build.lock`, `seat-*.lock`, `purpose-*.lock`) and 4-line `.owner` files are byte-compatible in both directions.
- Shared ledger `/Volumes/InternalFast/build/.state/eyebuild.sqlite` keeps `PRAGMA user_version = 1` and only adds `xbb_*` tables; old `eyebuild` continues reading and writing the 5 v1 tables unchanged.
- `xbb host <subcommand>` exposes read-only subcommands only (`status`, `list`, `usage`, `last`, `history`, `insights`, `doctor`, `lock status`, `seat list`) until Phase C teaches the hooks about `xbb`.

---

## Phase B — Digest-Pinned Atomic Cutover (Owner Action)

Activate the **exact qualified binary copy** (`$STAGE_QUAL/xbb`) and digest (`$QUALIFIED_SHA`) verified in Preconditions 2–3. `Scripts/install-host.sh`:
- Requires a non-empty 64-hex `--expected-sha256` whenever `--install-eyebuild-shim` is passed OR whenever `~/.local/bin/eyebuild` is already a symlink to `xbb`.
- Uses same-filesystem `mktemp -d` staging, verifies/publishes the regular non-symlink backup pair `eyebuild.before-xbb` + `eyebuild.before-xbb.sha256` matching the live legacy binary (safely recovering a half-published pair if digests match, and refusing stale/corrupt/symlink backups), skips replacing `xbb` when its digest already matches, and atomically links `eyebuild -> xbb`.
- Refuses to create a shim when `~/.local/bin/eyebuild` does not exist and no verified backup pair exists unless `--allow-fresh-shim` is explicitly passed.

```bash
test -n "$QUALIFIED_SHA"
bash Scripts/install-host.sh \
  --from-binary "$STAGE_QUAL/xbb" \
  --expected-sha256 "$QUALIFIED_SHA" \
  --install-eyebuild-shim
rm -rf "$STAGE_QUAL"
```

Verify immediately after cutover:
```bash
ls -la "$HOME/.local/bin/eyebuild" "$HOME/.local/bin/eyebuild.before-xbb" "$HOME/.local/bin/eyebuild.before-xbb.sha256" "$HOME/.local/bin/xbb"
shasum -a 256 "$HOME/.local/bin/xbb" "$HOME/.local/bin/eyebuild.before-xbb"
eyebuild status
eyebuild doctor
```

**LaunchAgent note:** `/Users/oozoofrog/Library/LaunchAgents/com.oozoofrog.eyebuild.clean.plist` invokes `/Users/oozoofrog/.local/bin/eyebuild clean` and requires **no edit** in Phase B because the symlink preserves both the executable path and the `com.oozoofrog.eyebuild.clean` label.

---

## Verified Atomic Rollback

Rollback validates `eyebuild.before-xbb` (`-f && ! -L && -x`) against `eyebuild.before-xbb.sha256` (`-f && ! -L`), exits `0` idempotently if `~/.local/bin/eyebuild` is already restored with that exact digest, otherwise requires `~/.local/bin/eyebuild` to be a live symlink to `xbb` (refusing dangling, directory, or unrelated targets), stages and verifies the restore copy before `mv -f`, and re-verifies the restored executable:

```bash
bash Scripts/install-host.sh --rollback
eyebuild status
eyebuild doctor
```

(Keep `eyebuild.before-xbb` and `eyebuild.before-xbb.sha256` in place until a full weekly clean cycle has succeeded on the new binary.)

---

## Phase C — Host Hook, Skill, and LaunchAgent Checklist (Owner Action)

Perform these updates **only** when enabling build-capable subcommands directly under the `xbb` CLI name (or documenting new `XBB_*` / `session` semantics). Every line reference below is 1-based and verified against the live host files on 2026-12-26.

### 1. `/Users/oozoofrog/.agents/hooks/guard-xcode-project.py`
- `/Users/oozoofrog/.agents/hooks/guard-xcode-project.py:13-15` — module docstring describing raw `xcodebuild` denial outside `eyebuild`.
- `/Users/oozoofrog/.agents/hooks/guard-xcode-project.py:65-69` — `XCODEBUILD_REASON` message naming `eyebuild xcodebuild` and `eyebuild lock`.
- `/Users/oozoofrog/.agents/hooks/guard-xcode-project.py:127-142` — `_raw_xcodebuild(segment)`; specifically line `142`: `os.access(os.path.expanduser("~/.local/bin/eyebuild"), os.X_OK)` (add `~/.local/bin/xbb` check if retiring the `eyebuild` symlink).
- Test suite to update in lockstep: `/Users/oozoofrog/.agents/hooks/tests/test_hooks.py:299-333` (`RawXcodebuildTests`, including the fail-open assertion at line `333`).

### 2. `/Users/oozoofrog/.agents/hooks/sim-budget-gate.sh`
- `/Users/oozoofrog/.agents/hooks/sim-budget-gate.sh:9-10` — shell `case "$input"` pre-filter (`*simctl*|*xcodebuild*|*eyebuild*|...`; must add `*xbb*` before enabling build-capable `xbb` subcommands so simulator boots cannot bypass the gate).
- `/Users/oozoofrog/.agents/hooks/sim-budget-gate.sh:34-53` — `unwrap_eyebuild(seg)` unwrapping `lock`, `xcodebuild`, and `run`. Note that it currently reads `tokens[1]` as the subcommand verb, so Phase C must also handle global options (`-p`/`--project`, `--seat`) before the verb and an optional `host` token when unwrapping `xbb`.
- `/Users/oozoofrog/.agents/hooks/sim-budget-gate.sh:75-78` — `elif name == "eyebuild":` dispatch inside `command_segments` (add `"xbb"` when enabled).
- `/Users/oozoofrog/.agents/hooks/sim-budget-gate.sh:105-109` — unwrapped `xcodebuild` `test|test-without-building` simulator boot detection.

### 3. `/Users/oozoofrog/.agents/hooks/guard-storage.py`
- `/Users/oozoofrog/.agents/hooks/guard-storage.py:8-10` — module docstring listing `eyebuild` among active dev commands blocked on cold USB volumes (`/Volumes/datas`, `/Volumes/medias`).
- `/Users/oozoofrog/.agents/hooks/guard-storage.py:34-38` — `ACTIVE_DEV_CMDS` set (line `35` lists `"eyebuild"`; add `"xbb"` so direct `xbb` invocations cannot run on cold USB volumes).

### 4. `/Users/oozoofrog/.agents/skills/build-run/SKILL.md`
- `/Users/oozoofrog/.agents/skills/build-run/SKILL.md:3` — frontmatter `description` naming `eyebuild`.
- `/Users/oozoofrog/.agents/skills/build-run/SKILL.md:10` — Section 1 routing sentence naming `로컬 도구(eyebuild)`.
- `/Users/oozoofrog/.agents/skills/build-run/SKILL.md:27-34` — Section 2 Xcode workflow referencing `eyebuild xcode-check`, `eyebuild xcode-pin`, and `eyebuild lock status`.
- `/Users/oozoofrog/.agents/skills/build-run/SKILL.md:42-71` — Section 3 heading (`## 3. 로컬 도구 eyebuild`), command list, lock rules, and `EYEBUILD_NO_GLOBAL_LOCK=1` note (document new `session` run class for `test-without-building`, bounded external wait `XBB_EXTERNAL_WAIT_MAX`, governor `XBB_GOVERNOR`/`XBB_JOBS_MAX`, and opt-in `XBB_CAS=1`).
- `/Users/oozoofrog/.agents/skills/build-run/SKILL.md:75-89` — Section 4 cleanup table (`com.oozoofrog.eyebuild.clean`) and automatic cleanup thresholds (mention shared-cache GC and `XBB_CACHE_LIMIT_GB`).

### 5. `/Users/oozoofrog/Library/LaunchAgents/com.oozoofrog.eyebuild.clean.plist`
- `/Users/oozoofrog/Library/LaunchAgents/com.oozoofrog.eyebuild.clean.plist:5` — `<key>Label</key><string>com.oozoofrog.eyebuild.clean</string>`.
- `/Users/oozoofrog/Library/LaunchAgents/com.oozoofrog.eyebuild.clean.plist:6-7` — `ProgramArguments`: `/Users/oozoofrog/.local/bin/eyebuild`, `clean`.
- `/Users/oozoofrog/Library/LaunchAgents/com.oozoofrog.eyebuild.clean.plist:8-9` — `StartCalendarInterval` (04:30 daily).
- `/Users/oozoofrog/Library/LaunchAgents/com.oozoofrog.eyebuild.clean.plist:12-13` — `StandardOutPath` / `StandardErrorPath` (`/Users/oozoofrog/Library/Logs/eyebuild-clean.log`).
- **Status:** No change required in Phase B or Phase C while the `~/.local/bin/eyebuild` symlink remains in place.

### Out-of-Scope Follow-Up (Owner Decision D4)
- `/Users/oozoofrog/.agents/skills/app-store-release/scripts/build-lock.sh` uses an independent `mkdir` lock and 20 s `pgrep` poll that does not interoperate with `flock`; decide separately whether to migrate it to `eyebuild lock`.
