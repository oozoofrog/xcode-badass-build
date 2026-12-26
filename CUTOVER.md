# `eyebuild` → `xbb` Cutover Runbook

This runbook covers the phased cutover of `~/.local/bin/eyebuild` to the unified `xbb` binary (`argv[0]` personality dispatch), matching `architecture-and-roadmap.md` §3.6–§3.7.

> **Owner actions:** Phases B and C modify `~/.local/bin/eyebuild`, `~/.agents/hooks/*`, and `~/.agents/skills/build-run/SKILL.md`. They are **never** executed automatically by agent scripts or tests.

## Preconditions (Before Phase B)

1. All M1–M4 unit and integration tests pass (`T-stall-1`…`T-stall-5` included).
2. Golden parity gate passes against the currently installed `eyebuild`:
   ```bash
   CANARY_DIR="$(mktemp -d /Volumes/InternalFast/build/xbb-canary.XXXXXX)"
   ln -s "$HOME/.local/bin/xbb" "$CANARY_DIR/eyebuild"
   bash Scripts/host-golden.sh "$CANARY_DIR/eyebuild" "$HOME/.local/bin/eyebuild"
   rm -rf "$CANARY_DIR"
   ```
3. Idle-gated host benchmarks (`Scripts/bench-host.py` + `Scripts/check-host-performance.py`) pass C1–C4 and the `B0 vs A` no-regression gates (`exit 0` or owner-approved `TARGET_NOT_MET` on non-blocking claims).
4. **CAS default decision (D2):** Flip `XBB_CAS` default from opt-in to on **only** if gate `G3` (`C1–C3` with `XBB_CAS=1` + `P4` + `P5`) passes.

---

## Phase A — Side-by-Side Installation (Canary)

Installs `xbb` into `~/.local/bin/xbb` without touching `~/.local/bin/eyebuild`. Self-build uses direct `swift build -c release --scratch-path /Volumes/InternalFast/build/xbb/self` and never invokes the `eyebuild` shim (§3.6 step 6).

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

## Phase B — Atomic Cutover (Owner Action)

Back up the existing `eyebuild` binary to `eyebuild.v2` and atomically replace `~/.local/bin/eyebuild` with a symlink to `xbb`. Running processes keep their open inode.

Option 1 — via `Scripts/install-host.sh`:
```bash
bash Scripts/install-host.sh --install-eyebuild-shim
```

Option 2 — manual atomic swap (when `~/.local/bin/xbb` is already installed):
```bash
cp -p "$HOME/.local/bin/eyebuild" "$HOME/.local/bin/eyebuild.v2"
ln -s xbb "$HOME/.local/bin/.eyebuild.new.$$"
mv -f "$HOME/.local/bin/.eyebuild.new.$$" "$HOME/.local/bin/eyebuild"
```

Verify immediately after cutover:
```bash
ls -la "$HOME/.local/bin/eyebuild" "$HOME/.local/bin/eyebuild.v2" "$HOME/.local/bin/xbb"
eyebuild status
eyebuild doctor
```

**LaunchAgent note:** `/Users/oozoofrog/Library/LaunchAgents/com.oozoofrog.eyebuild.clean.plist` invokes `/Users/oozoofrog/.local/bin/eyebuild clean` and requires **no edit** in Phase B because the symlink preserves both the executable path and the `com.oozoofrog.eyebuild.clean` label.

---

## Rollback

Because the lock files, `.owner` format, and SQLite `user_version = 1` schema remain bidirectionally compatible, rollback is an atomic rename of the preserved binary:

```bash
cp -p "$HOME/.local/bin/eyebuild.v2" "$HOME/.local/bin/.eyebuild.rollback.$$"
mv -f "$HOME/.local/bin/.eyebuild.rollback.$$" "$HOME/.local/bin/eyebuild"
eyebuild status
eyebuild doctor
```

(Keep `eyebuild.v2` in place until a full weekly clean cycle has succeeded on the new binary.)

---

## Phase C — Host Hook, Skill, and LaunchAgent Checklist (Owner Action)

Perform these updates **only** when enabling build-capable subcommands directly under the `xbb` CLI name (or documenting new `XBB_*` / `session` semantics). Every line reference below is 1-based and verified against the host files on 2026-12-26.

### 1. `/Users/oozoofrog/.agents/hooks/guard-xcode-project.py`
- `/Users/oozoofrog/.agents/hooks/guard-xcode-project.py:13-15` — module docstring describing raw `xcodebuild` denial outside `eyebuild`.
- `/Users/oozoofrog/.agents/hooks/guard-xcode-project.py:65-69` — `XCODEBUILD_REASON` message naming `eyebuild xcodebuild` and `eyebuild lock`.
- `/Users/oozoofrog/.agents/hooks/guard-xcode-project.py:127-142` — `_raw_xcodebuild(segment)`; specifically line `142`: `os.access(os.path.expanduser("~/.local/bin/eyebuild"), os.X_OK)` (add `~/.local/bin/xbb` check if retiring the `eyebuild` symlink).
- Test suite to update in lockstep: `/Users/oozoofrog/.agents/hooks/tests/test_hooks.py:299-332` (`RawXcodebuildTests`).

### 2. `/Users/oozoofrog/.agents/hooks/sim-budget-gate.sh`
- `/Users/oozoofrog/.agents/hooks/sim-budget-gate.sh:10` — shell pre-filter `case "$input" in *simctl*|*xcodebuild*|*eyebuild*|...` (must add `*xbb*` before enabling build-capable `xbb host` subcommands so simulator boots cannot bypass the gate).
- `/Users/oozoofrog/.agents/hooks/sim-budget-gate.sh:34-53` — `unwrap_eyebuild(seg)` unwrapping `lock`, `xcodebuild`, and `run` (extend for `xbb` if build-capable subcommands are exposed under `xbb`).
- `/Users/oozoofrog/.agents/hooks/sim-budget-gate.sh:75-78` — `elif name == "eyebuild":` dispatch inside `command_segments` (add `"xbb"` when enabled).
- `/Users/oozoofrog/.agents/hooks/sim-budget-gate.sh:105-109` — unwrapped `xcodebuild` `test|test-without-building` simulator boot detection.

### 3. `/Users/oozoofrog/.agents/hooks/guard-storage.py`
- `/Users/oozoofrog/.agents/hooks/guard-storage.py:8` — module docstring listing `eyebuild` among active dev commands blocked on cold USB volumes (`/Volumes/datas`, `/Volumes/medias`).
- `/Users/oozoofrog/.agents/hooks/guard-storage.py:34-38` — `ACTIVE_DEV_CMDS` set (line `35` lists `"eyebuild"`; add `"xbb"` so direct `xbb` invocations cannot run on cold USB volumes).

### 4. `/Users/oozoofrog/.agents/skills/build-run/SKILL.md`
- `/Users/oozoofrog/.agents/skills/build-run/SKILL.md:3` — frontmatter `description` naming `eyebuild`.
- `/Users/oozoofrog/.agents/skills/build-run/SKILL.md:9` — Section 1 routing table intro naming `로컬 도구(eyebuild)`.
- `/Users/oozoofrog/.agents/skills/build-run/SKILL.md:27-34` — Section 2 Xcode workflow referencing `eyebuild xcode-check`, `eyebuild xcode-pin`, and `eyebuild lock status`.
- `/Users/oozoofrog/.agents/skills/build-run/SKILL.md:44-71` — Section 3 `로컬 도구 eyebuild` command list, lock rules, and `EYEBUILD_NO_GLOBAL_LOCK=1` note (document new `session` run class for `test-without-building`, bounded external wait `XBB_EXTERNAL_WAIT_MAX`, governor `XBB_GOVERNOR`/`XBB_JOBS_MAX`, and opt-in `XBB_CAS=1`).
- `/Users/oozoofrog/.agents/skills/build-run/SKILL.md:75-89` — Section 4 cleanup table (`com.oozoofrog.eyebuild.clean`) and automatic cleanup thresholds (mention shared-cache GC and `XBB_CACHE_LIMIT_GB`).

### 5. `/Users/oozoofrog/Library/LaunchAgents/com.oozoofrog.eyebuild.clean.plist`
- `/Users/oozoofrog/Library/LaunchAgents/com.oozoofrog.eyebuild.clean.plist:5` — `<key>Label</key><string>com.oozoofrog.eyebuild.clean</string>`.
- `/Users/oozoofrog/Library/LaunchAgents/com.oozoofrog.eyebuild.clean.plist:6-7` — `ProgramArguments`: `/Users/oozoofrog/.local/bin/eyebuild`, `clean`.
- `/Users/oozoofrog/Library/LaunchAgents/com.oozoofrog.eyebuild.clean.plist:8-9` — `StartCalendarInterval` (04:30 daily).
- `/Users/oozoofrog/Library/LaunchAgents/com.oozoofrog.eyebuild.clean.plist:12-13` — `StandardOutPath` / `StandardErrorPath` (`/Users/oozoofrog/Library/Logs/eyebuild-clean.log`).
- **Status:** No change required in Phase B or Phase C while the `~/.local/bin/eyebuild` symlink remains in place.

### Out-of-Scope Follow-Up (Owner Decision D4)
- `/Users/oozoofrog/.agents/skills/app-store-release/scripts/build-lock.sh` uses an independent `mkdir` lock and 20 s `pgrep` poll that does not interoperate with `flock`; decide separately whether to migrate it to `eyebuild lock`.
