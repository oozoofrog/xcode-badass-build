#!/bin/bash
# Safe self-bootstrapping release installer, digest-pinned Phase B cutover, and verified rollback
# for xbb (architecture-and-roadmap.md §3.6).
# Builds directly with `swift build -c release --scratch-path <root>/xbb/self` and NEVER invokes
# the `eyebuild` shim. Uses same-filesystem mktemp -d staging and .sha256 backup verification.
#
# Environment:
#   XBB_INSTALL_DIR   Destination bin dir (default: $HOME/.local/bin)
#   EYEBUILD_ROOT     Optional build root override (default: /Volumes/InternalFast/build)
#   XBB_ROOT          Alias for EYEBUILD_ROOT (EYEBUILD_ROOT wins if both set)
#
# Flags:
#   --from-binary <path>     Install an already-built & tested xbb binary instead of rebuilding.
#   --expected-sha256 <hex>  Require the binary being installed to match this 64-hex SHA-256
#                            before touching XBB_INSTALL_DIR.
#   --install-eyebuild-shim  Phase B cutover: back up regular executable eyebuild once to
#                            eyebuild.v2 (+ eyebuild.v2.sha256) and atomically link eyebuild -> xbb.
#                            Idempotent if eyebuild already links to xbb. Refuses unexpected types.
#   --rollback               Verified rollback: validate eyebuild.v2 + eyebuild.v2.sha256 and
#                            atomically restore eyebuild via same-filesystem staging.
#   --dry-run                Print planned actions without modifying anything.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd -P)"
DEST_DIR="${XBB_INSTALL_DIR:-$HOME/.local/bin}"
INSTALL_SHIM=0
ROLLBACK=0
DRY_RUN=0
FROM_BINARY=""
EXPECTED_SHA=""

while [ $# -gt 0 ]; do
    case "$1" in
        --install-eyebuild-shim) INSTALL_SHIM=1; shift ;;
        --rollback) ROLLBACK=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --from-binary)
            [ $# -ge 2 ] || { echo "install-host.sh: --from-binary requires a path" >&2; exit 2; }
            FROM_BINARY="$2"; shift 2 ;;
        --expected-sha256)
            [ $# -ge 2 ] || { echo "install-host.sh: --expected-sha256 requires a 64-hex digest" >&2; exit 2; }
            EXPECTED_SHA="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,21p' "$0"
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
    exit 2
fi

DEST="$DEST_DIR/xbb"
SHIM="$DEST_DIR/eyebuild"
BACKUP="$DEST_DIR/eyebuild.v2"
BACKUP_SHA="$DEST_DIR/eyebuild.v2.sha256"

sha256_of() {
    shasum -a 256 "$1" | awk '{print $1}'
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
    [ -f "$BACKUP" ] && [ ! -L "$BACKUP" ] && [ -x "$BACKUP" ] \
        || { echo "install-host.sh: rollback backup missing or not a regular executable file: $BACKUP" >&2; exit 1; }
    [ -f "$BACKUP_SHA" ] && [ ! -L "$BACKUP_SHA" ] \
        || { echo "install-host.sh: rollback digest sidecar missing: $BACKUP_SHA" >&2; exit 1; }
    EXPECTED_BAK_SHA="$(awk '{print $1}' "$BACKUP_SHA")"
    ACTUAL_BAK_SHA="$(sha256_of "$BACKUP")"
    [ "$ACTUAL_BAK_SHA" = "$EXPECTED_BAK_SHA" ] \
        || { echo "install-host.sh: backup digest mismatch ($ACTUAL_BAK_SHA != $EXPECTED_BAK_SHA)" >&2; exit 1; }
    if [ -e "$SHIM" ] && [ ! -L "$SHIM" ] && [ ! -f "$SHIM" ]; then
        echo "install-host.sh: refusing to overwrite non-file destination: $SHIM" >&2
        exit 1
    fi
    STAGE_DIR="$(mktemp -d "$DEST_DIR/.xbb-stage.XXXXXX")"
    cp -p "$BACKUP" "$STAGE_DIR/eyebuild"
    chmod 0755 "$STAGE_DIR/eyebuild"
    mv -f "$STAGE_DIR/eyebuild" "$SHIM"
    RESTORED_SHA="$(sha256_of "$SHIM")"
    [ "$RESTORED_SHA" = "$EXPECTED_BAK_SHA" ] \
        || { echo "install-host.sh: post-rollback digest mismatch ($RESTORED_SHA != $EXPECTED_BAK_SHA)" >&2; exit 1; }
    echo "==> Rolled back $SHIM from $BACKUP (sha256=$RESTORED_SHA)" >&2
    exit 0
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
    # Verify /Volumes/InternalFast is actually a mounted volume (different device from /), not a stale dir.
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
    echo "[dry-run] install: mktemp -d same-fs staging -> atomic mv into $DEST"
    if [ "$INSTALL_SHIM" -eq 1 ]; then
        echo "[dry-run] shim:    validate $SHIM, preserve regular executable -> $BACKUP (+ .sha256) once, atomic ln -s xbb -> $SHIM"
    else
        echo "[dry-run] shim:    not touched (Phase A side-by-side install)"
    fi
    exit 0
fi

# --- Pre-flight Destination Validation BEFORE modifying anything (H6, H7) ---
mkdir -p "$DEST_DIR"
if [ -L "$DEST" ] || ([ -e "$DEST" ] && [ ! -f "$DEST" ]); then
    echo "install-host.sh: refusing to replace non-regular destination at $DEST" >&2
    exit 1
fi

SHIM_STATE="absent"
if [ "$INSTALL_SHIM" -eq 1 ]; then
    if [ -L "$SHIM" ]; then
        LINK_TARGET="$(readlink "$SHIM")"
        if [ "$LINK_TARGET" = "xbb" ] || [ "$LINK_TARGET" = "$DEST" ]; then
            SHIM_STATE="already_cutover"
        else
            echo "install-host.sh: refusing to overwrite unexpected symlink $SHIM -> $LINK_TARGET" >&2
            exit 1
        fi
    elif [ -f "$SHIM" ]; then
        [ -x "$SHIM" ] || { echo "install-host.sh: existing $SHIM is not executable; refusing cutover" >&2; exit 1; }
        SHIM_STATE="regular_legacy"
    elif [ -e "$SHIM" ]; then
        echo "install-host.sh: refusing to overwrite directory or special file at $SHIM" >&2
        exit 1
    fi

    # Validate any pre-existing backup before touching anything.
    if [ -L "$BACKUP" ] || ([ -e "$BACKUP" ] && [ ! -f "$BACKUP" ]); then
        echo "install-host.sh: existing backup $BACKUP is not a regular file; refusing cutover" >&2
        exit 1
    fi
    if [ -f "$BACKUP" ]; then
        [ -x "$BACKUP" ] || { echo "install-host.sh: existing backup $BACKUP is not executable; refusing cutover" >&2; exit 1; }
        if [ -f "$BACKUP_SHA" ] && [ ! -L "$BACKUP_SHA" ]; then
            EXP_B="$(awk '{print $1}' "$BACKUP_SHA")"
            ACT_B="$(sha256_of "$BACKUP")"
            [ "$ACT_B" = "$EXP_B" ] || { echo "install-host.sh: existing backup $BACKUP fails digest check ($ACT_B != $EXP_B)" >&2; exit 1; }
        fi
    fi
fi

# --- Resolve / Build Candidate Binary ---
if [ -n "$FROM_BINARY" ]; then
    [ -f "$FROM_BINARY" ] && [ -x "$FROM_BINARY" ] \
        || { echo "install-host.sh: --from-binary is missing or not executable: $FROM_BINARY" >&2; exit 1; }
    BUILT="$FROM_BINARY"
else
    mkdir -p "$SCRATCH"
    echo "==> Building xbb (release, direct swift build, no eyebuild shim) into $SCRATCH" >&2
    swift build -c release --package-path "$REPO_DIR" --scratch-path "$SCRATCH" --product xbb
    BIN_DIR="$(swift build -c release --package-path "$REPO_DIR" --scratch-path "$SCRATCH" --show-bin-path | tail -1)"
    BUILT="$BIN_DIR/xbb"
    [ -f "$BUILT" ] && [ -x "$BUILT" ] || { echo "install-host.sh: missing built binary at $BUILT" >&2; exit 1; }
fi

# Stage candidate binary inside DEST_DIR on the same filesystem, THEN verify digest BEFORE any swap (H7).
STAGE_DIR="$(mktemp -d "$DEST_DIR/.xbb-stage.XXXXXX")"
install -m 0755 "$BUILT" "$STAGE_DIR/xbb"
STAGED_SHA="$(sha256_of "$STAGE_DIR/xbb")"

if [ -n "$EXPECTED_SHA" ] && [ "$STAGED_SHA" != "$EXPECTED_SHA" ]; then
    echo "install-host.sh: candidate digest mismatch (got $STAGED_SHA, expected $EXPECTED_SHA); aborting before replacement" >&2
    exit 1
fi

# If Phase B and regular legacy eyebuild exists without backup, stage & publish backup FIRST (H6).
if [ "$INSTALL_SHIM" -eq 1 ] && [ "$SHIM_STATE" = "regular_legacy" ] && [ ! -e "$BACKUP" ]; then
    LEGACY_SHA="$(sha256_of "$SHIM")"
    cp -p "$SHIM" "$STAGE_DIR/eyebuild.v2"
    [ "$(sha256_of "$STAGE_DIR/eyebuild.v2")" = "$LEGACY_SHA" ] \
        || { echo "install-host.sh: staged backup verification failed" >&2; exit 1; }
    printf '%s  eyebuild.v2\n' "$LEGACY_SHA" > "$STAGE_DIR/eyebuild.v2.sha256"
    mv -n "$STAGE_DIR/eyebuild.v2" "$BACKUP"
    mv -f "$STAGE_DIR/eyebuild.v2.sha256" "$BACKUP_SHA"
    [ -f "$BACKUP" ] && [ "$(sha256_of "$BACKUP")" = "$LEGACY_SHA" ] \
        || { echo "install-host.sh: published backup verification failed at $BACKUP" >&2; exit 1; }
    echo "==> Backed up legacy eyebuild to $BACKUP (sha256=$LEGACY_SHA)" >&2
fi

# Atomic install of xbb.
mv -f "$STAGE_DIR/xbb" "$DEST"
SIZE="$(ls -lh "$DEST" | awk '{print $5}')"
echo "==> Installed $DEST ($SIZE, sha256=$STAGED_SHA)" >&2

# Atomic Phase B symlink cutover.
if [ "$INSTALL_SHIM" -eq 1 ]; then
    if [ "$SHIM_STATE" = "already_cutover" ]; then
        echo "==> $SHIM already links to xbb (idempotent cutover; backup untouched)" >&2
    else
        ln -s "xbb" "$STAGE_DIR/eyebuild"
        mv -f "$STAGE_DIR/eyebuild" "$SHIM"
        [ -L "$SHIM" ] && [ "$(readlink "$SHIM")" = "xbb" ] && [ -x "$SHIM" ] \
            || { echo "install-host.sh: post-cutover symlink verification failed at $SHIM" >&2; exit 1; }
        echo "==> Linked $SHIM -> xbb" >&2
    fi
fi
