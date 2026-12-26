#!/bin/bash
# Safe self-bootstrapping release installer, digest-pinned Phase B cutover, and verified rollback
# for xbb (architecture-and-roadmap.md §3.6).
# Builds directly with `swift build -c release --scratch-path <root>/xbb/self` and NEVER invokes
# the `eyebuild` shim. Uses same-filesystem mktemp -d staging and verified eyebuild.before-xbb +
# eyebuild.before-xbb.sha256 backup/sidecar atomicity.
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
#   --allow-fresh-shim       Explicitly allow creating eyebuild -> xbb when no prior regular
#                            eyebuild binary or verified backup pair exists.
#   --rollback               Verified rollback: validate eyebuild.before-xbb + .sha256 and
#                            atomically restore eyebuild (idempotent if already restored).
#   --dry-run                Print planned actions without modifying anything.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd -P)"
DEST_DIR="${XBB_INSTALL_DIR:-$HOME/.local/bin}"
INSTALL_SHIM=0
ALLOW_FRESH_SHIM=0
ROLLBACK=0
DRY_RUN=0
FROM_BINARY=""
EXPECTED_SHA=""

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
        -h|--help)
            sed -n '2,24p' "$0"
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

is_shim_to_xbb() {
    local p="$1"
    [ -L "$p" ] || return 1
    local tgt
    tgt="$(readlink "$p")"
    if [ "$tgt" = "xbb" ] || [ "$tgt" = "$DEST" ]; then
        return 0
    fi
    return 1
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

STAGE_DIR=""
cleanup() {
    if [ -n "$STAGE_DIR" ] && [ -d "$STAGE_DIR" ]; then
        rm -rf "$STAGE_DIR"
    fi
}
trap cleanup EXIT

# --- Verified Rollback Mode (H6) ---
if [ "$ROLLBACK" -eq 1 ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "[dry-run] rollback: verify regular executable $BACKUP against $BACKUP_SHA and atomically restore -> $SHIM"
        exit 0
    fi
    validate_backup_path_types
    EXPECTED_BAK_SHA="$(verify_existing_backup_pair)" \
        || { echo "install-host.sh: rollback requires verified regular executable $BACKUP matching $BACKUP_SHA" >&2; exit 1; }

    # Idempotent no-op if <prefix>/eyebuild is already a regular executable with the exact backup digest.
    if is_regular_exec "$SHIM"; then
        CUR_SHIM_SHA="$(sha256_of "$SHIM")"
        if [ "$CUR_SHIM_SHA" = "$EXPECTED_BAK_SHA" ]; then
            echo "==> $SHIM is already restored to verified backup (sha256=$CUR_SHIM_SHA; idempotent no-op)" >&2
            exit 0
        fi
        echo "install-host.sh: refusing to overwrite unrelated regular executable at $SHIM (sha256=$CUR_SHIM_SHA)" >&2
        exit 1
    fi

    # Otherwise <prefix>/eyebuild MUST be a live (non-dangling, non-directory) symlink to xbb.
    if ! is_shim_to_xbb "$SHIM"; then
        echo "install-host.sh: rollback target $SHIM must be a symlink to xbb (refusing absent/dangling/unrelated/dir/special target)" >&2
        exit 1
    fi
    if [ -d "$SHIM" ] || [ ! -f "$SHIM" ]; then
        echo "install-host.sh: rollback target $SHIM is dangling or points to a directory; refusing" >&2
        exit 1
    fi

    STAGE_DIR="$(mktemp -d "$DEST_DIR/.xbb-stage.XXXXXX")"
    cp -p "$BACKUP" "$STAGE_DIR/eyebuild.restore.tmp.$$"
    chmod 0755 "$STAGE_DIR/eyebuild.restore.tmp.$$"
    STAGED_RESTORE_SHA="$(sha256_of "$STAGE_DIR/eyebuild.restore.tmp.$$")"
    [ "$STAGED_RESTORE_SHA" = "$EXPECTED_BAK_SHA" ] \
        || { echo "install-host.sh: staged restore digest mismatch ($STAGED_RESTORE_SHA != $EXPECTED_BAK_SHA); aborting before mv" >&2; exit 1; }
    mv -f "$STAGE_DIR/eyebuild.restore.tmp.$$" "$SHIM"
    is_regular_exec "$SHIM" \
        || { echo "install-host.sh: post-rollback $SHIM is not a regular executable" >&2; exit 1; }
    RESTORED_SHA="$(sha256_of "$SHIM")"
    [ "$RESTORED_SHA" = "$EXPECTED_BAK_SHA" ] \
        || { echo "install-host.sh: post-rollback digest mismatch ($RESTORED_SHA != $EXPECTED_BAK_SHA)" >&2; exit 1; }
    echo "==> Rolled back $SHIM from $BACKUP (sha256=$RESTORED_SHA)" >&2
    exit 0
fi

# --- H7: Mandatory --expected-sha256 for shim activation OR updating an active shim target ---
ACTIVE_SHIM=0
if is_shim_to_xbb "$SHIM"; then
    ACTIVE_SHIM=1
fi
if [ "$INSTALL_SHIM" -eq 1 ] || [ "$ACTIVE_SHIM" -eq 1 ]; then
    if [ -z "$EXPECTED_SHA" ]; then
        echo "install-host.sh: --expected-sha256 <64-hex> is required when activating or updating a live eyebuild -> xbb shim" >&2
        exit 1
    fi
fi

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
    echo "[dry-run] install: mktemp -d same-fs staging -> atomic mv into $DEST (no-op if digest matches)"
    if [ "$INSTALL_SHIM" -eq 1 ]; then
        echo "[dry-run] shim:    verify/publish $BACKUP + $BACKUP_SHA pair, atomic ln -s xbb -> $SHIM (allow_fresh=$ALLOW_FRESH_SHIM)"
    else
        echo "[dry-run] shim:    not touched (Phase A side-by-side install; active_shim=$ACTIVE_SHIM)"
    fi
    exit 0
fi

# --- Pre-flight Destination & Backup Validation BEFORE building or modifying anything (H6, H7) ---
mkdir -p "$DEST_DIR"
if [ -L "$DEST" ] || { [ -e "$DEST" ] && [ ! -f "$DEST" ]; }; then
    echo "install-host.sh: refusing to replace non-regular destination at $DEST" >&2
    exit 1
fi

SHIM_STATE="absent"
LIVE_SHA=""
if [ "$INSTALL_SHIM" -eq 1 ] || [ "$ACTIVE_SHIM" -eq 1 ]; then
    validate_backup_path_types
fi

if [ "$INSTALL_SHIM" -eq 1 ]; then
    if is_shim_to_xbb "$SHIM"; then
        SHIM_STATE="already_cutover"
        if ! verify_existing_backup_pair >/dev/null; then
            if [ "$ALLOW_FRESH_SHIM" -eq 0 ]; then
                echo "install-host.sh: $SHIM already links to xbb but verified backup pair ($BACKUP + $BACKUP_SHA) is missing or invalid" >&2
                exit 1
            fi
        fi
    elif is_regular_exec "$SHIM"; then
        SHIM_STATE="regular_legacy"
        LIVE_SHA="$(sha256_of "$SHIM")"
        if [ -e "$BACKUP" ] && [ -e "$BACKUP_SHA" ]; then
            PAIR_SHA="$(verify_existing_backup_pair)" \
                || { echo "install-host.sh: existing backup pair is corrupt; refusing cutover" >&2; exit 1; }
            if [ "$PAIR_SHA" != "$LIVE_SHA" ]; then
                echo "install-host.sh: existing backup pair ($PAIR_SHA) does not match live $SHIM ($LIVE_SHA); refusing stale backup" >&2
                exit 1
            fi
        elif [ -e "$BACKUP" ] && [ ! -e "$BACKUP_SHA" ]; then
            ACT_B="$(sha256_of "$BACKUP")"
            if [ "$ACT_B" != "$LIVE_SHA" ]; then
                echo "install-host.sh: partial backup $BACKUP ($ACT_B) does not match live $SHIM ($LIVE_SHA); refusing" >&2
                exit 1
            fi
        elif [ ! -e "$BACKUP" ] && [ -e "$BACKUP_SHA" ]; then
            SIDE_B="$(read_sidecar_sha "$BACKUP_SHA")" \
                || { echo "install-host.sh: partial sidecar $BACKUP_SHA is malformed; refusing" >&2; exit 1; }
            if [ "$SIDE_B" != "$LIVE_SHA" ]; then
                echo "install-host.sh: partial sidecar $BACKUP_SHA ($SIDE_B) does not match live $SHIM ($LIVE_SHA); refusing" >&2
                exit 1
            fi
        fi
    elif [ ! -e "$SHIM" ] && [ ! -L "$SHIM" ]; then
        SHIM_STATE="absent"
        if ! verify_existing_backup_pair >/dev/null; then
            if [ "$ALLOW_FRESH_SHIM" -eq 0 ]; then
                echo "install-host.sh: $SHIM does not exist and no verified backup pair exists (pass --allow-fresh-shim to create a fresh shim)" >&2
                exit 1
            fi
        fi
    else
        echo "install-host.sh: refusing unexpected $SHIM (non-executable, unrelated/dangling symlink, directory, or special file)" >&2
        exit 1
    fi
fi

# --- Resolve / Build Candidate Binary ---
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

# Stage candidate on destination filesystem & verify expected SHA BEFORE any swap (H7).
STAGE_DIR="$(mktemp -d "$DEST_DIR/.xbb-stage.XXXXXX")"
install -m 0755 "$BUILT" "$STAGE_DIR/xbb.tmp.$$"
STAGED_SHA="$(sha256_of "$STAGE_DIR/xbb.tmp.$$")"

if [ -n "$EXPECTED_SHA" ] && [ "$STAGED_SHA" != "$EXPECTED_SHA" ]; then
    echo "install-host.sh: candidate digest mismatch (got $STAGED_SHA, expected $EXPECTED_SHA); aborting before replacement" >&2
    exit 1
fi

# --- Atomic Backup + Sidecar Publication / Half-Published Recovery BEFORE Shim Activation (H6) ---
if [ "$INSTALL_SHIM" -eq 1 ] && [ "$SHIM_STATE" = "regular_legacy" ]; then
    if [ ! -e "$BACKUP" ] && [ ! -e "$BACKUP_SHA" ]; then
        cp -p "$SHIM" "$STAGE_DIR/eyebuild.before-xbb.tmp.$$"
        chmod 0755 "$STAGE_DIR/eyebuild.before-xbb.tmp.$$"
        [ "$(sha256_of "$STAGE_DIR/eyebuild.before-xbb.tmp.$$")" = "$LIVE_SHA" ] \
            || { echo "install-host.sh: staged backup digest check failed" >&2; exit 1; }
        printf '%s  eyebuild.before-xbb\n' "$LIVE_SHA" > "$STAGE_DIR/eyebuild.before-xbb.sha256.tmp.$$"
        mv -f "$STAGE_DIR/eyebuild.before-xbb.sha256.tmp.$$" "$BACKUP_SHA"
        mv -f "$STAGE_DIR/eyebuild.before-xbb.tmp.$$" "$BACKUP"
        echo "==> Published legacy backup pair $BACKUP + $BACKUP_SHA (sha256=$LIVE_SHA)" >&2
    elif [ -e "$BACKUP" ] && [ ! -e "$BACKUP_SHA" ]; then
        printf '%s  eyebuild.before-xbb\n' "$LIVE_SHA" > "$STAGE_DIR/eyebuild.before-xbb.sha256.tmp.$$"
        mv -f "$STAGE_DIR/eyebuild.before-xbb.sha256.tmp.$$" "$BACKUP_SHA"
        echo "==> Repaired missing backup sidecar $BACKUP_SHA (sha256=$LIVE_SHA)" >&2
    elif [ ! -e "$BACKUP" ] && [ -e "$BACKUP_SHA" ]; then
        cp -p "$SHIM" "$STAGE_DIR/eyebuild.before-xbb.tmp.$$"
        chmod 0755 "$STAGE_DIR/eyebuild.before-xbb.tmp.$$"
        [ "$(sha256_of "$STAGE_DIR/eyebuild.before-xbb.tmp.$$")" = "$LIVE_SHA" ] \
            || { echo "install-host.sh: repaired backup digest check failed" >&2; exit 1; }
        mv -f "$STAGE_DIR/eyebuild.before-xbb.tmp.$$" "$BACKUP"
        echo "==> Repaired missing backup binary $BACKUP (sha256=$LIVE_SHA)" >&2
    fi
    FINAL_PAIR_SHA="$(verify_existing_backup_pair)" \
        || { echo "install-host.sh: post-publish backup pair verification failed" >&2; exit 1; }
    [ "$FINAL_PAIR_SHA" = "$LIVE_SHA" ] \
        || { echo "install-host.sh: post-publish backup pair digest != live $SHIM" >&2; exit 1; }
fi

# --- Idempotent Atomic Install of xbb (H7) ---
if is_regular_exec "$DEST" && [ "$(sha256_of "$DEST")" = "$STAGED_SHA" ]; then
    echo "==> $DEST already matches verified digest (sha256=$STAGED_SHA; idempotent no-op)" >&2
else
    mv -f "$STAGE_DIR/xbb.tmp.$$" "$DEST"
    SIZE="$(ls -lh "$DEST" | awk '{print $5}')"
    echo "==> Installed $DEST ($SIZE, sha256=$STAGED_SHA)" >&2
fi

# --- Atomic Phase B Symlink Cutover ---
if [ "$INSTALL_SHIM" -eq 1 ]; then
    if [ "$SHIM_STATE" = "already_cutover" ]; then
        echo "==> $SHIM already links to xbb (idempotent cutover; backup untouched)" >&2
    else
        ln -s "xbb" "$STAGE_DIR/eyebuild.link.tmp.$$"
        mv -f "$STAGE_DIR/eyebuild.link.tmp.$$" "$SHIM"
        [ -L "$SHIM" ] && [ "$(readlink "$SHIM")" = "xbb" ] && [ -f "$SHIM" ] && [ -x "$SHIM" ] \
            || { echo "install-host.sh: post-cutover symlink verification failed at $SHIM" >&2; exit 1; }
        echo "==> Linked $SHIM -> xbb" >&2
    fi
fi
