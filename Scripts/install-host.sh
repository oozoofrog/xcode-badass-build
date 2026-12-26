#!/bin/bash
# Safe self-bootstrapping release installer for xbb (architecture-and-roadmap.md §3.6 step 6).
# Builds directly with `swift build -c release --scratch-path <root>/xbb/self` and NEVER
# invokes the `eyebuild` shim (avoids chicken-and-egg lock and binary replacement hazards).
#
# Environment:
#   XBB_INSTALL_DIR   Destination bin dir (default: $HOME/.local/bin)
#   EYEBUILD_ROOT     Optional build root override (default: /Volumes/InternalFast/build)
#   XBB_ROOT          Alias for EYEBUILD_ROOT (EYEBUILD_ROOT wins if both set)
#
# Flags:
#   --install-eyebuild-shim  Phase B cutover: back up existing eyebuild to eyebuild.v2 once
#                            and atomically symlink eyebuild -> xbb in XBB_INSTALL_DIR.
#   --dry-run                Print planned build/install steps without running them.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd -P)"
DEST_DIR="${XBB_INSTALL_DIR:-$HOME/.local/bin}"
INSTALL_SHIM=0
DRY_RUN=0

while [ $# -gt 0 ]; do
    case "$1" in
        --install-eyebuild-shim) INSTALL_SHIM=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help)
            sed -n '2,15p' "$0"
            exit 0
            ;;
        *)
            echo "install-host.sh: unknown argument '$1'" >&2
            exit 2
            ;;
    esac
done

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

if [ "$EXPLICIT_ROOT" -eq 0 ] && [ ! -d "/Volumes/InternalFast" ]; then
    echo "install-host.sh: /Volumes/InternalFast is not mounted; refusing to build onto internal disk" >&2
    exit 1
fi

SCRATCH="$SCRATCH_ROOT/xbb/self"
DEST="$DEST_DIR/xbb"
SHIM="$DEST_DIR/eyebuild"
BACKUP="$DEST_DIR/eyebuild.v2"

if [ "$DRY_RUN" -eq 1 ]; then
    echo "[dry-run] repo:    $REPO_DIR"
    echo "[dry-run] scratch: $SCRATCH"
    echo "[dry-run] build:   swift build -c release --package-path \"$REPO_DIR\" --scratch-path \"$SCRATCH\" --product xbb"
    echo "[dry-run] install: atomic install -> $DEST"
    if [ "$INSTALL_SHIM" -eq 1 ]; then
        echo "[dry-run] shim:    backup $SHIM -> $BACKUP (if regular file & not backed up), atomic ln -s xbb -> $SHIM"
    else
        echo "[dry-run] shim:    not touched (Phase A side-by-side install)"
    fi
    exit 0
fi

TMP_DEST=""
TMP_LINK=""
cleanup() {
    [ -n "$TMP_DEST" ] && rm -f "$TMP_DEST"
    [ -n "$TMP_LINK" ] && rm -f "$TMP_LINK"
}
trap cleanup EXIT

mkdir -p "$DEST_DIR" "$SCRATCH"

echo "==> Building xbb (release, direct swift build, no eyebuild shim) into $SCRATCH" >&2
swift build -c release --package-path "$REPO_DIR" --scratch-path "$SCRATCH" --product xbb
BIN_DIR="$(swift build -c release --package-path "$REPO_DIR" --scratch-path "$SCRATCH" --show-bin-path | tail -1)"
BUILT="$BIN_DIR/xbb"
[ -x "$BUILT" ] || { echo "install-host.sh: missing built binary at $BUILT" >&2; exit 1; }

# Atomic rename into destination directory so any running processes keep their open inode.
TMP_DEST="$DEST_DIR/.xbb.new.$$"
install -m 0755 "$BUILT" "$TMP_DEST"
mv -f "$TMP_DEST" "$DEST"
TMP_DEST=""

SHA="$(shasum -a 256 "$DEST" | awk '{print $1}')"
SIZE="$(ls -lh "$DEST" | awk '{print $5}')"
echo "==> Installed $DEST ($SIZE, sha256=${SHA})" >&2

if [ "$INSTALL_SHIM" -eq 1 ]; then
    # Preserve the existing regular eyebuild binary once for instant rollback.
    if [ -f "$SHIM" ] && [ ! -L "$SHIM" ] && [ ! -e "$BACKUP" ]; then
        cp -p "$SHIM" "$BACKUP"
        echo "==> Backed up previous eyebuild to $BACKUP" >&2
    fi
    TMP_LINK="$DEST_DIR/.eyebuild.link.$$"
    ln -s "xbb" "$TMP_LINK"
    mv -f "$TMP_LINK" "$SHIM"
    TMP_LINK=""
    echo "==> Linked $SHIM -> xbb" >&2
fi
