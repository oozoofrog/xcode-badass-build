#!/bin/bash
# Safe self-bootstrapping release installer, digest-pinned Phase B cutover, and verified rollback
# for xbb (architecture-and-roadmap.md §3.6).
# Builds directly with `swift build -c release --scratch-path <root>/xbb/self` and NEVER invokes
# the `eyebuild` shim. Uses same-filesystem mktemp -d staging, advisory flock serialization, and
# verified eyebuild.before-xbb + eyebuild.before-xbb.sha256 backup/sidecar atomicity.
#
# Environment:
#   XBB_INSTALL_DIR   Destination bin dir (default: $HOME/.local/bin)
#   EYEBUILD_ROOT     Optional build root override (default: /Volumes/InternalFast/build)
#   XBB_ROOT          Alias for EYEBUILD_ROOT (EYEBUILD_ROOT wins if both set)
#
# Flags:
#   --from-binary <path>     Install an already-built & tested xbb binary instead of rebuilding.
#   --expected-sha256 <hex>  64-hex SHA-256 pin. MANDATORY whenever --install-eyebuild-shim is
#                            passed OR whenever <prefix>/eyebuild is currently a symlink to xbb.
#   --install-eyebuild-shim  Phase B cutover: verify/publish eyebuild.before-xbb + .sha256 pair
#                            and atomically link eyebuild -> xbb.
#   --allow-fresh-shim       Explicitly allow creating eyebuild -> xbb ONLY when <prefix>/eyebuild,
#                            eyebuild.before-xbb, and eyebuild.before-xbb.sha256 are all absent.
#   --rollback               Verified rollback: validate eyebuild.before-xbb + .sha256 and
#                            atomically restore eyebuild (idempotent if already restored).
#   --dry-run                Print planned actions without modifying anything.
set -euo pipefail

SELF_PATH="$0"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd -P)"
DEST_DIR="${XBB_INSTALL_DIR:-$HOME/.local/bin}"
INSTALL_SHIM=0
ALLOW_FRESH_SHIM=0
ROLLBACK=0
DRY_RUN=0
FROM_BINARY=""
EXPECTED_SHA=""
LOCKED_ACTION=""
LOCKED_STAGE_DIR=""
LOCKED_STAGED_SHA=""

while [ $# -gt 0 ]; do
    case "$1" in
        --install-eyebuild-shim) INSTALL_SHIM=1; shift ;;
        --allow-fresh-shim) ALLOW_FRESH_SHIM=1; shift ;;
        --rollback) ROLLBACK=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --from-binary)
            [ $# -ge 2 ] || { echo "install-host.sh: --from-binary requires a path" >&2; exit 2; }
            FROM_BINARY="$2"; shift 2 ;;
        --expected-sha256)
            [ $# -ge 2 ] || { echo "install-host.sh: --expected-sha256 requires a 64-hex digest" >&2; exit 2; }
            EXPECTED_SHA="$2"; shift 2 ;;
        --_locked-action)
            [ $# -ge 2 ] || { echo "install-host.sh: internal --_locked-action requires value" >&2; exit 2; }
            LOCKED_ACTION="$2"; shift 2 ;;
        --_stage-dir)
            [ $# -ge 2 ] || { echo "install-host.sh: internal --_stage-dir requires value" >&2; exit 2; }
            LOCKED_STAGE_DIR="$2"; shift 2 ;;
        --_staged-sha)
            [ $# -ge 2 ] || { echo "install-host.sh: internal --_staged-sha requires value" >&2; exit 2; }
            LOCKED_STAGED_SHA="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,25p' "$0"
            exit 0
            ;;
        *)
            echo "install-host.sh: unknown argument '$1'" >&2
            exit 2
            ;;
    esac
done

if [ "$ROLLBACK" -eq 1 ] && [ "$INSTALL_SHIM" -eq 1 ]; then
    echo "install-host.sh: --rollback and --install-eyebuild-shim are mutually exclusive" >&2
    exit 2
fi

if [ -n "$EXPECTED_SHA" ] && ! printf '%s' "$EXPECTED_SHA" | grep -Eq '^[0-9a-f]{64}$'; then
    echo "install-host.sh: --expected-sha256 must be 64 lowercase hex characters" >&2
    exit 1
fi

DEST="$DEST_DIR/xbb"
SHIM="$DEST_DIR/eyebuild"
BACKUP="$DEST_DIR/eyebuild.before-xbb"
BACKUP_SHA="$DEST_DIR/eyebuild.before-xbb.sha256"
LOCK_FILE="$DEST_DIR/.install-host.lock"

sha256_of() {
    shasum -a 256 "$1" | awk '{print $1}'
}

read_sidecar_sha() {
    local sidecar="$1"
    local val
    val="$(awk 'NR==1 {print $1}' "$sidecar")"
    if ! printf '%s' "$val" | grep -Eq '^[0-9a-f]{64}$'; then
        return 1
    fi
    printf '%s' "$val"
}

is_regular_exec() {
    local p="$1"
    [ -f "$p" ] && [ ! -L "$p" ] && [ -x "$p" ]
}

is_regular_file() {
    local p="$1"
    [ -f "$p" ] && [ ! -L "$p" ]
}

# H6/H7: Canonically classify <prefix>/eyebuild relative to <prefix>/xbb.
# Recognizes xbb, ./xbb, and <prefix>/xbb as active_shim when xbb is a regular file;
# flags any dangling, directory, or unrelated symlink as unexpected_symlink.
classify_shim() {
    /usr/bin/python3 -B - "$DEST_DIR" "$SHIM" "$DEST" <<'PY'
import os, stat, sys
dest_dir, shim, dest = sys.argv[1:4]
try:
    st = os.lstat(shim)
except FileNotFoundError:
    print("absent")
    sys.exit(0)
except OSError:
    print("unexpected")
    sys.exit(0)

if stat.S_ISLNK(st.st_mode):
    if not os.path.exists(shim) or os.path.isdir(shim):
        print("unexpected_symlink")
        sys.exit(0)
    try:
        dst_st = os.lstat(dest)
    except OSError:
        print("unexpected_symlink")
        sys.exit(0)
    if not stat.S_ISREG(dst_st.st_mode):
        print("unexpected_symlink")
        sys.exit(0)
    if os.path.realpath(shim) == os.path.realpath(dest):
        print("active_shim")
    else:
        print("unexpected_symlink")
    sys.exit(0)

if stat.S_ISREG(st.st_mode) and os.access(shim, os.X_OK):
    print("regular_legacy")
    sys.exit(0)

print("unexpected")
PY
}

validate_backup_path_types() {
    if [ -L "$BACKUP" ] || { [ -e "$BACKUP" ] && ! is_regular_exec "$BACKUP"; }; then
        echo "install-host.sh: backup $BACKUP must be a regular non-symlink executable" >&2
        exit 1
    fi
    if [ -L "$BACKUP_SHA" ] || { [ -e "$BACKUP_SHA" ] && ! is_regular_file "$BACKUP_SHA"; }; then
        echo "install-host.sh: sidecar $BACKUP_SHA must be a regular non-symlink file" >&2
        exit 1
    fi
}

verify_existing_backup_pair() {
    validate_backup_path_types
    is_regular_exec "$BACKUP" || return 1
    is_regular_file "$BACKUP_SHA" || return 1
    local side_sha act_sha
    side_sha="$(read_sidecar_sha "$BACKUP_SHA")" || return 1
    act_sha="$(sha256_of "$BACKUP")"
    [ "$act_sha" = "$side_sha" ] || return 1
    printf '%s' "$act_sha"
}

run_with_prefix_lock() {
    mkdir -p "$DEST_DIR"
    /usr/bin/python3 -B - "$LOCK_FILE" /bin/bash "$SELF_PATH" "$@" <<'PY'
import fcntl, os, subprocess, sys
lock_path = sys.argv[1]
cmd = sys.argv[2:]
fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o644)
try:
    fcntl.flock(fd, fcntl.LOCK_EX)
    rc = subprocess.call(cmd)
finally:
    try:
        fcntl.flock(fd, fcntl.LOCK_UN)
    finally:
        os.close(fd)
sys.exit(rc)
PY
}

# Shared preflight & locked pre-rename state validator (H6, H7).
# Sets global SHIM_STATE, ACTIVE_SHIM, LIVE_SHA.
SHIM_STATE="absent"
ACTIVE_SHIM=0
LIVE_SHA=""

validate_live_state() {
    if [ -L "$DEST" ] || { [ -e "$DEST" ] && [ ! -f "$DEST" ]; }; then
        echo "install-host.sh: refusing to replace non-regular destination at $DEST" >&2
        exit 1
    fi

    SHIM_STATE="$(classify_shim)"
    ACTIVE_SHIM=0
    LIVE_SHA=""

    case "$SHIM_STATE" in
        active_shim)
            ACTIVE_SHIM=1
            ;;
        unexpected_symlink)
            echo "install-host.sh: refusing unexpected/dangling/directory symlink at $SHIM (does not resolve to regular $DEST)" >&2
            exit 1
            ;;
        unexpected)
            echo "install-host.sh: refusing unexpected non-executable/directory/special entry at $SHIM" >&2
            exit 1
            ;;
        regular_legacy|absent)
            ;;
        *)
            echo "install-host.sh: unknown shim classification '$SHIM_STATE'" >&2
            exit 1
            ;;
    esac

    # H7: Mandatory --expected-sha256 whenever activating a shim OR updating an active shim target.
    if [ "$INSTALL_SHIM" -eq 1 ] || [ "$ACTIVE_SHIM" -eq 1 ]; then
        if [ -z "$EXPECTED_SHA" ]; then
            echo "install-host.sh: --expected-sha256 <64-hex> is required when activating or updating a live eyebuild -> xbb shim" >&2
            exit 1
        fi
        validate_backup_path_types
    fi

    # H6: Active shim ALWAYS requires a verified backup + sidecar pair, in BOTH Phase A and Phase B,
    # and --allow-fresh-shim NEVER waives a missing/half-published/corrupt backup for an active shim.
    if [ "$ACTIVE_SHIM" -eq 1 ]; then
        if ! verify_existing_backup_pair >/dev/null; then
            echo "install-host.sh: $SHIM links to xbb, so a verified backup pair ($BACKUP + $BACKUP_SHA) is required before updating xbb" >&2
            exit 1
        fi
        return 0
    fi

    if [ "$INSTALL_SHIM" -eq 1 ]; then
        if [ "$SHIM_STATE" = "regular_legacy" ]; then
            LIVE_SHA="$(sha256_of "$SHIM")"
            if [ -e "$BACKUP" ] && [ -e "$BACKUP_SHA" ]; then
                local pair_sha
                pair_sha="$(verify_existing_backup_pair)" \
                    || { echo "install-host.sh: existing backup pair is corrupt; refusing cutover" >&2; exit 1; }
                if [ "$pair_sha" != "$LIVE_SHA" ]; then
                    echo "install-host.sh: existing backup pair ($pair_sha) does not match live $SHIM ($LIVE_SHA); refusing stale backup" >&2
                    exit 1
                fi
            elif [ -e "$BACKUP" ] && [ ! -e "$BACKUP_SHA" ]; then
                local act_b
                act_b="$(sha256_of "$BACKUP")"
                if [ "$act_b" != "$LIVE_SHA" ]; then
                    echo "install-host.sh: partial backup $BACKUP ($act_b) does not match live $SHIM ($LIVE_SHA); refusing" >&2
                    exit 1
                fi
            elif [ ! -e "$BACKUP" ] && [ -e "$BACKUP_SHA" ]; then
                local side_b
                side_b="$(read_sidecar_sha "$BACKUP_SHA")" \
                    || { echo "install-host.sh: partial sidecar $BACKUP_SHA is malformed; refusing" >&2; exit 1; }
                if [ "$side_b" != "$LIVE_SHA" ]; then
                    echo "install-host.sh: partial sidecar $BACKUP_SHA ($side_b) does not match live $SHIM ($LIVE_SHA); refusing" >&2
                    exit 1
                fi
            fi
        elif [ "$SHIM_STATE" = "absent" ]; then
            if verify_existing_backup_pair >/dev/null; then
                :
            elif [ "$ALLOW_FRESH_SHIM" -eq 1 ]; then
                # Restrict --allow-fresh-shim strictly to genuinely empty initial state (no backup or sidecar).
                if [ -e "$BACKUP" ] || [ -L "$BACKUP" ] || [ -e "$BACKUP_SHA" ] || [ -L "$BACKUP_SHA" ]; then
                    echo "install-host.sh: --allow-fresh-shim is only valid when $SHIM, $BACKUP, and $BACKUP_SHA are all absent" >&2
                    exit 1
                fi
            else
                echo "install-host.sh: $SHIM does not exist and no verified backup pair exists (pass --allow-fresh-shim for an empty prefix)" >&2
                exit 1
            fi
        fi
    fi
}

STAGE_DIR=""
cleanup() {
    if [ -z "$LOCKED_ACTION" ] && [ -n "$STAGE_DIR" ] && [ -d "$STAGE_DIR" ]; then
        rm -rf "$STAGE_DIR"
    fi
}
trap cleanup EXIT

# --- Locked Rollback Execution (H6) ---
if [ "$LOCKED_ACTION" = "rollback" ]; then
    validate_backup_path_types
    EXPECTED_BAK_SHA="$(verify_existing_backup_pair)" \
        || { echo "install-host.sh: rollback requires verified regular executable $BACKUP matching $BACKUP_SHA" >&2; exit 1; }

    SHIM_STATE="$(classify_shim)"
    if [ "$SHIM_STATE" = "regular_legacy" ]; then
        CUR_SHIM_SHA="$(sha256_of "$SHIM")"
        if [ "$CUR_SHIM_SHA" = "$EXPECTED_BAK_SHA" ]; then
            echo "==> $SHIM is already restored to verified backup (sha256=$CUR_SHIM_SHA; idempotent no-op)" >&2
            exit 0
        fi
        echo "install-host.sh: refusing to overwrite unrelated regular executable at $SHIM (sha256=$CUR_SHIM_SHA)" >&2
        exit 1
    fi

    if [ "$SHIM_STATE" != "active_shim" ]; then
        echo "install-host.sh: rollback target $SHIM must be a live symlink resolving to regular $DEST (got $SHIM_STATE)" >&2
        exit 1
    fi

    RB_STAGE="$(mktemp -d "$DEST_DIR/.xbb-stage.XXXXXX")"
    trap 'rm -rf "$RB_STAGE"' EXIT
    cp -p "$BACKUP" "$RB_STAGE/eyebuild.restore.tmp.$$"
    chmod 0755 "$RB_STAGE/eyebuild.restore.tmp.$$"
    STAGED_RESTORE_SHA="$(sha256_of "$RB_STAGE/eyebuild.restore.tmp.$$")"
    [ "$STAGED_RESTORE_SHA" = "$EXPECTED_BAK_SHA" ] \
        || { echo "install-host.sh: staged restore digest mismatch ($STAGED_RESTORE_SHA != $EXPECTED_BAK_SHA); aborting before mv" >&2; exit 1; }
    mv -f "$RB_STAGE/eyebuild.restore.tmp.$$" "$SHIM"
    is_regular_exec "$SHIM" \
        || { echo "install-host.sh: post-rollback $SHIM is not a regular executable" >&2; exit 1; }
    RESTORED_SHA="$(sha256_of "$SHIM")"
    [ "$RESTORED_SHA" = "$EXPECTED_BAK_SHA" ] \
        || { echo "install-host.sh: post-rollback digest mismatch ($RESTORED_SHA != $EXPECTED_BAK_SHA)" >&2; exit 1; }
    echo "==> Rolled back $SHIM from $BACKUP (sha256=$RESTORED_SHA)" >&2
    exit 0
fi

# --- Locked Pre-Rename Recheck & Atomic Publication (H6, H7) ---
if [ "$LOCKED_ACTION" = "publish" ]; then
    # Recheck live shim state, pin digest, and backup pair immediately before ANY live mv -f.
    validate_live_state
    STAGED_BIN="$LOCKED_STAGE_DIR/xbb.tmp"
    is_regular_exec "$STAGED_BIN" \
        || { echo "install-host.sh: missing staged candidate at $STAGED_BIN" >&2; exit 1; }
    RECHECK_SHA="$(sha256_of "$STAGED_BIN")"
    [ "$RECHECK_SHA" = "$LOCKED_STAGED_SHA" ] \
        || { echo "install-host.sh: staged candidate mutated before publish ($RECHECK_SHA != $LOCKED_STAGED_SHA)" >&2; exit 1; }
    if [ -n "$EXPECTED_SHA" ] && [ "$RECHECK_SHA" != "$EXPECTED_SHA" ]; then
        echo "install-host.sh: candidate digest mismatch under lock (got $RECHECK_SHA, expected $EXPECTED_SHA)" >&2
        exit 1
    fi

    # Atomic backup + sidecar publish / half-published recovery BEFORE shim activation.
    if [ "$INSTALL_SHIM" -eq 1 ] && [ "$SHIM_STATE" = "regular_legacy" ]; then
        if [ ! -e "$BACKUP" ] && [ ! -e "$BACKUP_SHA" ]; then
            cp -p "$SHIM" "$LOCKED_STAGE_DIR/eyebuild.before-xbb.tmp.$$"
            chmod 0755 "$LOCKED_STAGE_DIR/eyebuild.before-xbb.tmp.$$"
            [ "$(sha256_of "$LOCKED_STAGE_DIR/eyebuild.before-xbb.tmp.$$")" = "$LIVE_SHA" ] \
                || { echo "install-host.sh: staged backup digest check failed" >&2; exit 1; }
            printf '%s  eyebuild.before-xbb\n' "$LIVE_SHA" > "$LOCKED_STAGE_DIR/eyebuild.before-xbb.sha256.tmp.$$"
            mv -f "$LOCKED_STAGE_DIR/eyebuild.before-xbb.sha256.tmp.$$" "$BACKUP_SHA"
            mv -f "$LOCKED_STAGE_DIR/eyebuild.before-xbb.tmp.$$" "$BACKUP"
            echo "==> Published legacy backup pair $BACKUP + $BACKUP_SHA (sha256=$LIVE_SHA)" >&2
        elif [ -e "$BACKUP" ] && [ ! -e "$BACKUP_SHA" ]; then
            printf '%s  eyebuild.before-xbb\n' "$LIVE_SHA" > "$LOCKED_STAGE_DIR/eyebuild.before-xbb.sha256.tmp.$$"
            mv -f "$LOCKED_STAGE_DIR/eyebuild.before-xbb.sha256.tmp.$$" "$BACKUP_SHA"
            echo "==> Repaired missing backup sidecar $BACKUP_SHA (sha256=$LIVE_SHA)" >&2
        elif [ ! -e "$BACKUP" ] && [ -e "$BACKUP_SHA" ]; then
            cp -p "$SHIM" "$LOCKED_STAGE_DIR/eyebuild.before-xbb.tmp.$$"
            chmod 0755 "$LOCKED_STAGE_DIR/eyebuild.before-xbb.tmp.$$"
            [ "$(sha256_of "$LOCKED_STAGE_DIR/eyebuild.before-xbb.tmp.$$")" = "$LIVE_SHA" ] \
                || { echo "install-host.sh: repaired backup digest check failed" >&2; exit 1; }
            mv -f "$LOCKED_STAGE_DIR/eyebuild.before-xbb.tmp.$$" "$BACKUP"
            echo "==> Repaired missing backup binary $BACKUP (sha256=$LIVE_SHA)" >&2
        fi
        FINAL_PAIR_SHA="$(verify_existing_backup_pair)" \
            || { echo "install-host.sh: post-publish backup pair verification failed" >&2; exit 1; }
        [ "$FINAL_PAIR_SHA" = "$LIVE_SHA" ] \
            || { echo "install-host.sh: post-publish backup pair digest != live $SHIM" >&2; exit 1; }
    fi

    # Idempotent atomic install of xbb.
    if is_regular_exec "$DEST" && [ "$(sha256_of "$DEST")" = "$RECHECK_SHA" ]; then
        echo "==> $DEST already matches verified digest (sha256=$RECHECK_SHA; idempotent no-op)" >&2
    else
        mv -f "$STAGED_BIN" "$DEST"
        SIZE="$(ls -lh "$DEST" | awk '{print $5}')"
        echo "==> Installed $DEST ($SIZE, sha256=$RECHECK_SHA)" >&2
    fi

    # Atomic Phase B symlink cutover.
    if [ "$INSTALL_SHIM" -eq 1 ]; then
        if [ "$SHIM_STATE" = "active_shim" ]; then
            echo "==> $SHIM already links to xbb (idempotent cutover; backup untouched)" >&2
        else
            ln -s "xbb" "$LOCKED_STAGE_DIR/eyebuild.link.tmp.$$"
            mv -f "$LOCKED_STAGE_DIR/eyebuild.link.tmp.$$" "$SHIM"
            [ "$(classify_shim)" = "active_shim" ] && [ -x "$SHIM" ] \
                || { echo "install-host.sh: post-cutover symlink verification failed at $SHIM" >&2; exit 1; }
            echo "==> Linked $SHIM -> xbb" >&2
        fi
    fi
    exit 0
fi

# --- Top-Level Verified Rollback Dispatch ---
if [ "$ROLLBACK" -eq 1 ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "[dry-run] rollback: acquire $LOCK_FILE, verify regular executable $BACKUP against $BACKUP_SHA and atomically restore -> $SHIM"
        exit 0
    fi
    run_with_prefix_lock --_locked-action rollback
    exit $?
fi

# --- Pre-flight Validation BEFORE building or modifying anything (H6, H7) ---
validate_live_state

# --- Build / Source Selection ---
EXPLICIT_ROOT=0
if [ -n "${EYEBUILD_ROOT:-}" ]; then
    SCRATCH_ROOT="$EYEBUILD_ROOT"
    EXPLICIT_ROOT=1
elif [ -n "${XBB_ROOT:-}" ]; then
    SCRATCH_ROOT="$XBB_ROOT"
    EXPLICIT_ROOT=1
else
    SCRATCH_ROOT="/Volumes/InternalFast/build"
fi

if [ -z "$FROM_BINARY" ] && [ "$EXPLICIT_ROOT" -eq 0 ]; then
    if [ ! -d "/Volumes/InternalFast" ]; then
        echo "install-host.sh: /Volumes/InternalFast is not mounted; refusing to build onto internal disk" >&2
        exit 1
    fi
    DEV_ROOT="$(stat -f '%d' /)"
    DEV_VOL="$(stat -f '%d' /Volumes/InternalFast)"
    if [ "$DEV_ROOT" = "$DEV_VOL" ]; then
        echo "install-host.sh: /Volumes/InternalFast is on root filesystem (not mounted); refusing to build" >&2
        exit 1
    fi
fi

SCRATCH="$SCRATCH_ROOT/xbb/self"

if [ "$DRY_RUN" -eq 1 ]; then
    echo "[dry-run] repo:    $REPO_DIR"
    if [ -n "$FROM_BINARY" ]; then
        echo "[dry-run] source:  prebuilt $FROM_BINARY"
    else
        echo "[dry-run] scratch: $SCRATCH"
        echo "[dry-run] build:   swift build -c release --package-path \"$REPO_DIR\" --scratch-path \"$SCRATCH\" --product xbb"
    fi
    [ -n "$EXPECTED_SHA" ] && echo "[dry-run] pin:     require sha256 == $EXPECTED_SHA"
    echo "[dry-run] lock:    advisory flock $LOCK_FILE with locked pre-rename recheck"
    echo "[dry-run] install: mktemp -d same-fs staging -> atomic mv into $DEST (no-op if digest matches)"
    if [ "$INSTALL_SHIM" -eq 1 ]; then
        echo "[dry-run] shim:    verify/publish $BACKUP + $BACKUP_SHA pair, atomic ln -s xbb -> $SHIM (allow_fresh=$ALLOW_FRESH_SHIM)"
    else
        echo "[dry-run] shim:    not touched (Phase A side-by-side install; active_shim=$ACTIVE_SHIM)"
    fi
    exit 0
fi

# --- Resolve / Build Candidate Binary ---
mkdir -p "$DEST_DIR"
if [ -n "$FROM_BINARY" ]; then
    is_regular_exec "$FROM_BINARY" \
        || { echo "install-host.sh: --from-binary must be an existing regular executable: $FROM_BINARY" >&2; exit 1; }
    BUILT="$FROM_BINARY"
else
    mkdir -p "$SCRATCH"
    echo "==> Building xbb (release, direct swift build, no eyebuild shim) into $SCRATCH" >&2
    swift build -c release --package-path "$REPO_DIR" --scratch-path "$SCRATCH" --product xbb
    BIN_DIR="$(swift build -c release --package-path "$REPO_DIR" --scratch-path "$SCRATCH" --show-bin-path | tail -1)"
    BUILT="$BIN_DIR/xbb"
    is_regular_exec "$BUILT" || { echo "install-host.sh: missing built binary at $BUILT" >&2; exit 1; }
fi

# Stage candidate on destination filesystem & verify expected SHA BEFORE acquiring publish lock.
STAGE_DIR="$(mktemp -d "$DEST_DIR/.xbb-stage.XXXXXX")"
install -m 0755 "$BUILT" "$STAGE_DIR/xbb.tmp"
STAGED_SHA="$(sha256_of "$STAGE_DIR/xbb.tmp")"

if [ -n "$EXPECTED_SHA" ] && [ "$STAGED_SHA" != "$EXPECTED_SHA" ]; then
    echo "install-host.sh: candidate digest mismatch (got $STAGED_SHA, expected $EXPECTED_SHA); aborting before replacement" >&2
    exit 1
fi

# Acquire advisory prefix lock, recheck live state + pin + backup pair, and publish atomically.
set -- --_locked-action publish --_stage-dir "$STAGE_DIR" --_staged-sha "$STAGED_SHA"
[ "$INSTALL_SHIM" -eq 1 ] && set -- "$@" --install-eyebuild-shim
[ "$ALLOW_FRESH_SHIM" -eq 1 ] && set -- "$@" --allow-fresh-shim
[ -n "$EXPECTED_SHA" ] && set -- "$@" --expected-sha256 "$EXPECTED_SHA"
run_with_prefix_lock "$@"
