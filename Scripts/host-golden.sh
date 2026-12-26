#!/bin/bash
# Golden parity, contract, interlock & latency check for candidate eyebuild vs reference eyebuild.
# Implements architecture-and-roadmap.md §3.1 and §5.5 Done 2 on a temporary EYEBUILD_ROOT.
#
# Usage:
#   bash Scripts/host-golden.sh [--allow-busy-host] [--max-loadavg-1m LIMIT] [--json-receipt PATH] <candidate-xbb-or-eyebuild> <reference-eyebuild>
#   LIMIT defaults to 2.0 and accepts finite values from 2.0 to 5.0 inclusive.
#
# Exit codes:
#   0  All checks passed (`failure_kind=pass` and `qualifies_cutover: true` in strict idle mode;
#      `--allow-busy-host` ALWAYS emits `qualifies_cutover: false` with `failure_kind=diag_busy_pass`).
#   1  Candidate parity, contract, interlock, or latency failure
#      (`failure_kind=parity_fail|latency_fail`).
#   2  Incomplete / busy host (`failure_kind=busy_host`) OR reference/infrastructure/receipt error
#      (`failure_kind=infra_error`).
# Note: The EXIT receipt finalizer applies after CLI argument and path/alias validation succeed;
#       unsafe paths (symlinks, protected live dirs, input aliases) are rejected unwritten.
set -euo pipefail

ALLOW_BUSY_HOST=0
MAX_LOADAVG_1M=2.0
JSON_RECEIPT=""
JSON_RECEIPT_RAW=""
JSON_RECEIPT_REQUESTED=0
POS_1=""
POS_2=""
POS_COUNT=0

while [ $# -gt 0 ]; do
    case "$1" in
        --allow-busy-host) ALLOW_BUSY_HOST=1; shift ;;
        --max-loadavg-1m)
            [ $# -ge 2 ] || { echo "FAIL: --max-loadavg-1m requires a number" >&2; exit 2; }
            MAX_LOADAVG_1M="$2"
            shift 2 ;;
        --json-receipt)
            JSON_RECEIPT_REQUESTED=1
            [ $# -ge 2 ] || { echo "FAIL: --json-receipt requires a path" >&2; exit 2; }
            [ -n "$2" ] || { echo "FAIL: --json-receipt path must not be empty" >&2; exit 2; }
            JSON_RECEIPT="$2"
            JSON_RECEIPT_RAW="$2"
            shift 2 ;;
        -h|--help)
            sed -n '2,17p' "$0"
            exit 0
            ;;
        --) shift; break ;;
        -*) echo "FAIL: unknown option '$1'" >&2; exit 2 ;;
        *)
            POS_COUNT=$((POS_COUNT + 1))
            if [ "$POS_COUNT" -eq 1 ]; then POS_1="$1"
            elif [ "$POS_COUNT" -eq 2 ]; then POS_2="$1"
            else echo "FAIL: unexpected extra argument '$1'" >&2; exit 2
            fi
            shift ;;
    esac
done
while [ $# -gt 0 ]; do
    POS_COUNT=$((POS_COUNT + 1))
    if [ "$POS_COUNT" -eq 1 ]; then POS_1="$1"
    elif [ "$POS_COUNT" -eq 2 ]; then POS_2="$1"
    else echo "FAIL: unexpected extra argument '$1'" >&2; exit 2
    fi
    shift
done

[ "$POS_COUNT" -eq 2 ] || { echo "usage: host-golden.sh [--allow-busy-host] [--max-loadavg-1m LIMIT] [--json-receipt PATH] <candidate-xbb-or-eyebuild> <reference-eyebuild>" >&2; exit 2; }
CAND_BIN="$POS_1"
REF_BIN="$POS_2"

# H5/M1: Validate ALL paths BEFORE installing the EXIT trap or writing any receipt!
# Single canonical invoked_path resolver for CAND & REF (expands leading '~' once, resolves bare
# PATH names and explicit paths via a component-by-component directory and symlink-hop containment
# walk with zero lexical normpath collapse while preserving symlink leaf basenames for argv[0]),
# plus lossless receipt/temp validation and APFS case+inode containment & alias checks.
if [ -n "${XBB_GOLDEN_TMP_PARENT:-}" ]; then
    BASE_TMP="$XBB_GOLDEN_TMP_PARENT"
elif [ -n "${TMPDIR:-}" ]; then
    BASE_TMP="$TMPDIR"
elif [ -d "/Volumes/InternalFast/build" ] && [ -w "/Volumes/InternalFast/build" ]; then
    BASE_TMP="/Volumes/InternalFast/build"
else
    BASE_TMP="/tmp"
fi

RESOLVED_PATHS="$(XBB_RAW_TMP="$BASE_TMP" XBB_RAW_CAND="$CAND_BIN" XBB_RAW_REF="$REF_BIN" \
    XBB_RAW_RECEIPT="$JSON_RECEIPT_RAW" XBB_RECEIPT_REQ="$JSON_RECEIPT_REQUESTED" \
    /usr/bin/python3 -B - "$MAX_LOADAVG_1M" <<'PY'
import math, os, stat, sys

try:
    load_limit = float(sys.argv[1])
except ValueError:
    load_limit = math.nan
if not math.isfinite(load_limit) or not 2.0 <= load_limit <= 5.0:
    print("FAIL: --max-loadavg-1m must be finite and in [2.0, 5.0]", file=sys.stderr)
    sys.exit(2)

base_tmp = os.environ.get("XBB_RAW_TMP", "")
cand_raw = os.environ.get("XBB_RAW_CAND", "")
ref_raw = os.environ.get("XBB_RAW_REF", "")
receipt_raw = os.environ.get("XBB_RAW_RECEIPT", "")
receipt_req = os.environ.get("XBB_RECEIPT_REQ", "0") == "1"

def has_ctrl(s):
    return any(ord(ch) < 0x20 or ord(ch) == 0x7f for ch in s)

for label, raw in (("TMPDIR/XBB_GOLDEN_TMP_PARENT", base_tmp), ("candidate", cand_raw), ("reference", ref_raw)):
    if not raw or has_ctrl(raw):
        print(f"FAIL: {label} ({raw!r}) is empty or contains illegal control characters", file=sys.stderr)
        sys.exit(2)

if receipt_req:
    if not receipt_raw or has_ctrl(receipt_raw):
        print(f"FAIL: --json-receipt ({receipt_raw!r}) is empty or contains illegal control characters", file=sys.stderr)
        sys.exit(2)

live_protected = [
    os.path.join("/Volumes/InternalFast/build", sub)
    for sub in (".locks", ".state", ".pools")
]
env_root = os.environ.get("EYEBUILD_ROOT", "").strip()
if env_root and not has_ctrl(env_root):
    for sub in (".locks", ".state", ".pools"):
        live_protected.append(os.path.join(os.path.expanduser(env_root), sub))

host_protected = [
    os.path.expanduser("~/.local/bin"),
    os.path.expanduser("~/.agents"),
    os.path.expanduser("~/Library/LaunchAgents"),
    "/Users/oozoofrog/develop/tools/eyebuild",
]

def ancestor_inodes(p):
    ids = set()
    cur = os.path.realpath(p)
    while cur:
        try:
            st = os.stat(cur)
            ids.add((st.st_dev, st.st_ino))
        except OSError:
            pass
        par = os.path.dirname(cur)
        if par == cur:
            break
        cur = par
    return ids

def check_not_protected(target_path, label, include_host=False):
    t_real = os.path.realpath(target_path)
    t_cf = t_real.casefold()
    anc_ids = ancestor_inodes(t_real)
    prot_list = live_protected + (host_protected if include_host else [])
    for p_raw in prot_list:
        p_real = os.path.realpath(p_raw)
        p_cf = p_real.casefold()
        if t_cf == p_cf or t_cf.startswith(p_cf + os.sep):
            print(f"FAIL: {label} ({t_real}) must not reside inside protected path {p_real}", file=sys.stderr)
            sys.exit(2)
        try:
            pst = os.stat(p_real)
            if (pst.st_dev, pst.st_ino) in anc_ids:
                print(f"FAIL: {label} ({t_real}) resolves inside protected path {p_real} (inode match)", file=sys.stderr)
                sys.exit(2)
        except OSError:
            pass

def stat_ids(path_str):
    ids = set()
    for fn in (os.lstat, os.stat):
        try:
            st = fn(path_str)
            ids.add((st.st_dev, st.st_ino))
        except OSError:
            pass
    return ids

def walk_components(path_str, label, expect_dir=False, fail_on_missing=True, _base_cur=None):
    if has_ctrl(path_str):
        print(f"FAIL: {label} ({path_str!r}) contains illegal control characters", file=sys.stderr)
        sys.exit(2)
    if path_str.startswith("/"):
        cur = "/"
    elif _base_cur is not None:
        cur = _base_cur
    else:
        cwd = os.getcwd()
        if not cwd.startswith("/"):
            print(f"FAIL: {label} current working directory is not absolute: {cwd!r}", file=sys.stderr)
            sys.exit(2)
        cur = walk_components(cwd, f"{label} cwd", expect_dir=True, fail_on_missing=True, _base_cur="/")
    parts = [c for c in path_str.split("/") if c]
    if path_str.endswith("/") and path_str != "/":
        parts.append(".")
    hops = 0
    while parts:
        # Validate physical containing directory BEFORE looking up the next component.
        check_not_protected(cur, f"{label} directory", include_host=False)
        comp = parts.pop(0)
        if comp == ".":
            continue
        if comp == "..":
            cur = os.path.dirname(cur)
            continue
        entry = "/" + comp if cur == "/" else cur + "/" + comp
        try:
            st = os.lstat(entry)
        except OSError as exc:
            if fail_on_missing:
                print(f"FAIL: {label} path component not accessible ({entry}): {exc}", file=sys.stderr)
                sys.exit(2)
            return None
        if stat.S_ISLNK(st.st_mode):
            hops += 1
            if hops > 40:
                if fail_on_missing:
                    print(f"FAIL: {label} too many symlink levels ({path_str})", file=sys.stderr)
                    sys.exit(2)
                return None
            try:
                target = os.readlink(entry)
            except OSError as exc:
                if fail_on_missing:
                    print(f"FAIL: {label} cannot read symlink ({entry}): {exc}", file=sys.stderr)
                    sys.exit(2)
                return None
            if not target or has_ctrl(target):
                print(f"FAIL: {label} symlink ({entry}) has empty or control-character target", file=sys.stderr)
                sys.exit(2)
            t_parts = [c for c in target.split("/") if c]
            if target.endswith("/") and target != "/":
                t_parts.append(".")
            if target.startswith("/"):
                cur = "/"
            parts = t_parts + parts
            continue
        if parts:
            if not stat.S_ISDIR(st.st_mode):
                if fail_on_missing:
                    print(f"FAIL: {label} intermediate component is not a directory ({entry})", file=sys.stderr)
                    sys.exit(2)
                return None
            cur = entry
            continue
        if expect_dir:
            if not stat.S_ISDIR(st.st_mode):
                if fail_on_missing:
                    print(f"FAIL: {label} is not a directory ({entry})", file=sys.stderr)
                    sys.exit(2)
                return None
            check_not_protected(entry, f"{label} directory", include_host=False)
            return entry
        check_not_protected(entry, f"{label} target", include_host=False)
        if not stat.S_ISREG(st.st_mode) or not os.access(entry, os.X_OK):
            if fail_on_missing:
                print(f"FAIL: {label} is not an executable regular file ({entry})", file=sys.stderr)
                sys.exit(2)
            return None
        return entry
    check_not_protected(cur, f"{label} directory", include_host=False)
    if expect_dir:
        try:
            st = os.lstat(cur)
        except OSError as exc:
            if fail_on_missing:
                print(f"FAIL: {label} directory not accessible ({cur}): {exc}", file=sys.stderr)
                sys.exit(2)
            return None
        if not stat.S_ISDIR(st.st_mode):
            if fail_on_missing:
                print(f"FAIL: {label} is not a directory ({cur})", file=sys.stderr)
                sys.exit(2)
            return None
        return cur
    if fail_on_missing:
        print(f"FAIL: {label} resolved to a directory instead of an executable ({cur})", file=sys.stderr)
        sys.exit(2)
    return None

def resolve_input_exec(raw, label):
    expanded = os.path.expanduser(raw)
    if (not expanded or expanded.endswith("/") or expanded in (".", "..")
            or expanded.endswith("/.") or expanded.endswith("/..")):
        print(f"FAIL: {label} ({raw!r}) has invalid executable path spelling", file=sys.stderr)
        sys.exit(2)
    if "/" not in expanded:
        # Walk PATH explicitly component-by-component BEFORE probing any candidate leaf.
        path_val = os.environ.get("PATH", "")
        if not path_val:
            print(f"FAIL: {label} command not found on empty PATH: {raw!r}", file=sys.stderr)
            sys.exit(2)
        for entry in path_val.split(os.pathsep):
            d = entry if entry else "."
            canon_dir = walk_components(d, f"{label} PATH", expect_dir=True, fail_on_missing=False)
            if canon_dir is None:
                continue
            cand = "/" + expanded if canon_dir == "/" else canon_dir + "/" + expanded
            if has_ctrl(cand):
                print(f"FAIL: resolved {label} ({cand!r}) contains illegal control characters", file=sys.stderr)
                sys.exit(2)
            try:
                os.lstat(cand)
            except FileNotFoundError:
                continue
            except OSError:
                continue
            resolved = walk_components(cand, label, expect_dir=False, fail_on_missing=False)
            if resolved is not None:
                return cand
        print(f"FAIL: {label} command not found on PATH: {raw!r}", file=sys.stderr)
        sys.exit(2)
    raw_parent, leaf = os.path.split(expanded)
    if leaf in ("", ".", ".."):
        print(f"FAIL: {label} ({raw!r}) has invalid leaf {leaf!r}", file=sys.stderr)
        sys.exit(2)
    if not raw_parent:
        raw_parent = "."
    # 1. Resolve and validate containing parent component-by-component BEFORE probing leaf.
    canon_parent = walk_components(raw_parent, f"{label} parent", expect_dir=True, fail_on_missing=True)
    invoked = "/" + leaf if canon_parent == "/" else canon_parent + "/" + leaf
    if has_ctrl(invoked):
        print(f"FAIL: resolved {label} ({invoked!r}) contains illegal control characters", file=sys.stderr)
        sys.exit(2)
    # 2. Walk invoked entry and all symlink hops component-by-component, preserving invoked leaf basename.
    walk_components(invoked, label, expect_dir=False, fail_on_missing=True)
    return invoked

exp_tmp = os.path.expanduser(base_tmp)
if not os.path.isdir(exp_tmp):
    print(f"FAIL: TMPDIR/XBB_GOLDEN_TMP_PARENT is not an existing directory: {exp_tmp}", file=sys.stderr)
    sys.exit(2)
canon_tmp = os.path.realpath(exp_tmp)
if has_ctrl(canon_tmp):
    print(f"FAIL: resolved temp parent contains control characters", file=sys.stderr)
    sys.exit(2)
check_not_protected(canon_tmp, "TMPDIR/XBB_GOLDEN_TMP_PARENT", include_host=True)

invoked_cand = resolve_input_exec(cand_raw, "candidate")
invoked_ref = resolve_input_exec(ref_raw, "reference")

effective_receipt = ""
if receipt_req:
    exp_rec = os.path.expanduser(receipt_raw)
    if (not exp_rec or exp_rec.endswith("/") or exp_rec in (".", "..")
            or exp_rec.endswith("/.") or exp_rec.endswith("/..")):
        print(f"FAIL: --json-receipt ({receipt_raw!r}) must be a file path without trailing '/' or '.'/'..' leaf", file=sys.stderr)
        sys.exit(2)
    raw_parent, leaf = os.path.split(exp_rec)
    if leaf in ("", ".", ".."):
        print(f"FAIL: --json-receipt ({receipt_raw!r}) has invalid leaf {leaf!r}", file=sys.stderr)
        sys.exit(2)
    if not raw_parent:
        raw_parent = "."
    if not os.path.isdir(raw_parent):
        print(f"FAIL: --json-receipt parent directory does not exist or is not a directory: {raw_parent}", file=sys.stderr)
        sys.exit(2)
    canon_parent = os.path.realpath(raw_parent)
    effective_receipt = os.path.join(canon_parent, leaf)
    check_not_protected(canon_parent, "--json-receipt parent", include_host=True)
    check_not_protected(effective_receipt, "--json-receipt", include_host=True)

    if os.path.islink(effective_receipt):
        print(f"FAIL: --json-receipt ({effective_receipt}) must not be a symlink", file=sys.stderr)
        sys.exit(2)
    if os.path.exists(effective_receipt) and not os.path.isfile(effective_receipt):
        print(f"FAIL: --json-receipt ({effective_receipt}) must not be a directory or special file", file=sys.stderr)
        sys.exit(2)

    rec_ids = stat_ids(effective_receipt)
    for label, inv in (("candidate", invoked_cand), ("reference", invoked_ref)):
        inv_real = os.path.realpath(inv)
        in_ids = stat_ids(inv) | stat_ids(inv_real)
        for cand_str in (inv, inv_real):
            if (effective_receipt == cand_str
                    or os.path.normcase(effective_receipt) == os.path.normcase(cand_str)
                    or effective_receipt.casefold() == cand_str.casefold()):
                print(f"FAIL: --json-receipt ({effective_receipt}) aliases {label} binary ({inv}); refusing", file=sys.stderr)
                sys.exit(2)
        if rec_ids and in_ids and (rec_ids & in_ids):
            print(f"FAIL: --json-receipt ({effective_receipt}) aliases {label} binary ({inv}) by inode; refusing", file=sys.stderr)
            sys.exit(2)

sys.stdout.write(f"{canon_tmp}\n{invoked_cand}\n{invoked_ref}\n{effective_receipt}")
PY
)" || exit $?

# Split 4 guaranteed control-char-free canonical lines into BASE_TMP, CAND_BIN, REF_BIN, JSON_RECEIPT.
BASE_TMP="$(printf '%s\n' "$RESOLVED_PATHS" | sed -n '1p')"
CAND_BIN="$(printf '%s\n' "$RESOLVED_PATHS" | sed -n '2p')"
REF_BIN="$(printf '%s\n' "$RESOLVED_PATHS" | sed -n '3p')"
RESOLVED_RECEIPT="$(printf '%s\n' "$RESOLVED_PATHS" | sed -n '4p')"

[ -n "$BASE_TMP" ] && [ -n "$CAND_BIN" ] && [ -n "$REF_BIN" ] || { echo "FAIL: path resolution returned empty values" >&2; exit 2; }
if [ "$JSON_RECEIPT_REQUESTED" -eq 1 ]; then
    [ -n "$RESOLVED_RECEIPT" ] || { echo "FAIL: resolved --json-receipt is empty" >&2; exit 2; }
    JSON_RECEIPT="$RESOLVED_RECEIPT"
fi

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd -P)"
CAND_INPUT="$CAND_BIN"
CAND_SHA="$(shasum -a 256 "$CAND_INPUT" | awk '{print $1}')"
REF_SHA="$(shasum -a 256 "$REF_BIN" | awk '{print $1}')"

# H5: Single unified EXIT trap finalizer installed ONLY AFTER argument & path/alias validation succeed.
CURRENT_STEP="init"
FAILED_STEP=""
STRICT_MODE="true"
ALLOW_BUSY_BOOL="false"
QUALIFIES_CUTOVER="true"
BUSY_HOST="false"
FAILURE_KIND="infra_error"
TMP_ROOT=""
ACTIVE_PGIDS_DIR=""
SUPERVISOR_INFRA_FILE=""
ACTIVE_SUPERVISOR_PID=""
RECEIPT_WRITTEN=0

if [ "$ALLOW_BUSY_HOST" -eq 1 ]; then
    STRICT_MODE="false"
    ALLOW_BUSY_BOOL="true"
    QUALIFIES_CUTOVER="false"
fi

write_receipt() {
    local passed_bool="$1" exit_code="$2" fkind="$3" fstep="$4"
    if [ "$JSON_RECEIPT_REQUESTED" -eq 1 ]; then
        if ! XBB_RAW_RECEIPT="$JSON_RECEIPT_RAW" XBB_RESOLVED_RECEIPT="$JSON_RECEIPT" \
             XBB_RAW_CAND="$CAND_INPUT" XBB_RAW_REF="$REF_BIN" \
             /usr/bin/python3 -B - "$STRICT_MODE" "$ALLOW_BUSY_BOOL" "$BUSY_HOST" "$passed_bool" "$exit_code" "$QUALIFIES_CUTOVER" "$fkind" "$fstep" "$CAND_SHA" "$REF_SHA" "$MAX_LOADAVG_1M" <<'PY'
import json, os, stat, sys, tempfile

sm, ab, bh, passed, rc, qc, fk, fstep, csha, rsha = sys.argv[1:11]
load_limit = float(sys.argv[11])
raw_receipt = os.environ.get("XBB_RAW_RECEIPT", "")
effective_path = os.environ.get("XBB_RESOLVED_RECEIPT", "")
cand_raw = os.environ.get("XBB_RAW_CAND", "")
ref_raw = os.environ.get("XBB_RAW_REF", "")

def b(v): return v == "true"
def has_ctrl(s): return any(ord(ch) < 0x20 or ord(ch) == 0x7f for ch in s)
def stat_ids(p):
    ids = set()
    for fn in (os.lstat, os.stat):
        try:
            st = fn(p)
            ids.add((st.st_dev, st.st_ino))
        except OSError:
            pass
    return ids

# Re-verify lossless byte equality between raw receipt and resolved effective_path!
if not raw_receipt or not effective_path or has_ctrl(raw_receipt) or has_ctrl(effective_path):
    print("FAIL: invalid or control-character receipt path at publication time", file=sys.stderr)
    sys.exit(1)
exp_raw = os.path.expanduser(raw_receipt)
raw_parent, leaf = os.path.split(exp_raw)
if not raw_parent:
    raw_parent = "."
recomputed = os.path.join(os.path.realpath(raw_parent), leaf)
if recomputed != effective_path:
    print(f"FAIL: receipt path changed between validation and write ({recomputed!r} != {effective_path!r})", file=sys.stderr)
    sys.exit(1)

# Repeat leaf lstat & binary-alias checks right before staging and os.replace!
try:
    lst = os.lstat(effective_path)
    if stat.S_ISLNK(lst.st_mode):
        print(f"FAIL: refusing to write receipt over symlink {effective_path}", file=sys.stderr)
        sys.exit(1)
    if not stat.S_ISREG(lst.st_mode):
        print(f"FAIL: refusing to write receipt over non-regular file {effective_path}", file=sys.stderr)
        sys.exit(1)
except FileNotFoundError:
    pass

rec_ids = stat_ids(effective_path)
for label, inv in (("candidate", cand_raw), ("reference", ref_raw)):
    inv_real = os.path.realpath(inv)
    in_ids = stat_ids(inv) | stat_ids(inv_real)
    for cand_str in (inv, inv_real):
        if (effective_path == cand_str
                or os.path.normcase(effective_path) == os.path.normcase(cand_str)
                or effective_path.casefold() == cand_str.casefold()):
            print(f"FAIL: publication-time check rejected receipt ({effective_path}) aliasing {label} ({inv})", file=sys.stderr)
            sys.exit(1)
    if rec_ids and in_ids and (rec_ids & in_ids):
        print(f"FAIL: publication-time check rejected receipt ({effective_path}) aliasing {label} ({inv}) by inode", file=sys.stderr)
        sys.exit(1)

parent = os.path.dirname(effective_path)
if not os.path.isdir(parent):
    print(f"FAIL: receipt parent directory missing: {parent}", file=sys.stderr)
    sys.exit(1)

payload = {
    "ran": True,
    "strict_mode": b(sm),
    "allow_busy_host": b(ab),
    "busy_host": b(bh),
    "max_loadavg_1m": load_limit,
    "load_override_authorized": load_limit > 2.0,
    "passed": b(passed),
    "exit_code": int(rc),
    "qualifies_cutover": b(qc),
    "failed_step": fstep if fstep else None,
    "failure_kind": fk,
    "candidate_sha256": csha,
    "reference_sha256": rsha,
}
fd, tmp = tempfile.mkstemp(prefix=".golden-receipt.", dir=parent)
try:
    with os.fdopen(fd, "w") as f:
        json.dump(payload, f, indent=2)
        f.write("\n")
    if os.path.islink(effective_path):
        raise RuntimeError(f"symlink appeared at {effective_path}")
    os.replace(tmp, effective_path)
except Exception:
    try: os.unlink(tmp)
    except OSError: pass
    raise
PY
        then
            echo "FAIL: unable to publish requested --json-receipt at $JSON_RECEIPT" >&2
            return 1
        fi
    fi
    RECEIPT_WRITTEN=1
    [ -n "$CAND_SHA" ] && echo "candidate_sha256=$CAND_SHA"
    [ -n "$REF_SHA" ] && echo "reference_sha256=$REF_SHA"
    echo "qualifies_cutover: $QUALIFIES_CUTOVER"
    return 0
}

cleanup_bg_helpers() {
    if [ -n "$ACTIVE_SUPERVISOR_PID" ]; then
        kill -TERM "$ACTIVE_SUPERVISOR_PID" 2>/dev/null || true
    fi
    if [ -n "$ACTIVE_PGIDS_DIR" ] && [ -d "$ACTIVE_PGIDS_DIR" ]; then
        /usr/bin/python3 -B - "$ACTIVE_PGIDS_DIR" <<'PY' || true
import os, signal, sys, time
reg_dir = sys.argv[1]
entries = []
try:
    for name in os.listdir(reg_dir):
        if name.isdigit():
            pg = int(name)
            if pg > 1:
                entries.append((pg, os.path.join(reg_dir, name)))
except OSError:
    sys.exit(0)

def alive(pg):
    try:
        os.killpg(pg, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True

def retire(marker):
    try: os.unlink(marker)
    except OSError: pass

still = []
for pg, marker in entries:
    if alive(pg):
        still.append((pg, marker))
    else:
        retire(marker)

if not still:
    sys.exit(0)
for pg, _ in still:
    try: os.killpg(pg, signal.SIGTERM)
    except OSError: pass
deadline = time.monotonic() + 1.0
while time.monotonic() < deadline:
    nxt = []
    for pg, marker in still:
        if alive(pg):
            nxt.append((pg, marker))
        else:
            retire(marker)
    still = nxt
    if not still:
        sys.exit(0)
    time.sleep(0.025)
for pg, _ in still:
    try: os.killpg(pg, signal.SIGKILL)
    except OSError: pass
kill_end = time.monotonic() + 0.3
while time.monotonic() < kill_end:
    nxt = []
    for pg, marker in still:
        if alive(pg):
            nxt.append((pg, marker))
        else:
            retire(marker)
    still = nxt
    if not still:
        break
    time.sleep(0.02)
PY
    fi
}

finalize_on_exit() {
    local rc=$?
    trap - EXIT INT TERM
    cleanup_bg_helpers
    # H5/M6: Out-of-band supervisor/registration infra sentinel ALWAYS wins over parity_fail (even from subshells).
    if [ -n "$SUPERVISOR_INFRA_FILE" ] && [ -f "$SUPERVISOR_INFRA_FILE" ]; then
        FAILURE_KIND="infra_error"
        QUALIFIES_CUTOVER="false"
        [ -z "$FAILED_STEP" ] && FAILED_STEP="$CURRENT_STEP"
        rc=2
    fi
    if [ "$RECEIPT_WRITTEN" -eq 0 ]; then
        if [ "$rc" -eq 0 ]; then
            if [ "$QUALIFIES_CUTOVER" = "true" ]; then
                FAILURE_KIND="pass"
            else
                FAILURE_KIND="diag_busy_pass"
            fi
            FAILED_STEP=""
            write_receipt "true" 0 "$FAILURE_KIND" "" || true
        else
            QUALIFIES_CUTOVER="false"
            [ -z "$FAILED_STEP" ] && FAILED_STEP="$CURRENT_STEP"
            case "$FAILURE_KIND" in
                parity_fail|latency_fail|busy_host|infra_error) ;;
                *) FAILURE_KIND="infra_error" ;;
            esac
            write_receipt "false" "$rc" "$FAILURE_KIND" "$FAILED_STEP" || true
        fi
    fi
    # H5/M6: Unconditionally exit 2 whenever --json-receipt was requested and not published!
    if [ "$JSON_RECEIPT_REQUESTED" -eq 1 ] && [ "$RECEIPT_WRITTEN" -ne 1 ]; then
        rc=2
    fi
    if [ -n "$TMP_ROOT" ] && [ -d "$TMP_ROOT" ]; then
        rm -rf "$TMP_ROOT" || true
    fi
    exit "$rc"
}
trap 'exit 130' INT
trap 'exit 143' TERM
trap finalize_on_exit EXIT

TMP_ROOT="$(mktemp -d "${BASE_TMP%/}/xbb-host-golden.XXXXXX")" || { echo "FAIL: mktemp failed" >&2; exit 2; }
ACTIVE_PGIDS_DIR="$TMP_ROOT/active_pgids"
SUPERVISOR_INFRA_FILE="$TMP_ROOT/supervisor_infra_error.txt"
mkdir -p "$ACTIVE_PGIDS_DIR" || { echo "FAIL: mkdir active_pgids failed" >&2; exit 2; }

ROOT_CAND="$TMP_ROOT/root-cand"
ROOT_REF="$TMP_ROOT/root-ref"
ROOT_INTEROP="$TMP_ROOT/root-interop"
FAKE_BIN="$TMP_ROOT/fake-bin"
CHILD_TMP="$TMP_ROOT/child-tmp"
CAP_DIR="$TMP_ROOT/captures"
mkdir -p "$ROOT_CAND" "$ROOT_REF" "$ROOT_INTEROP" "$FAKE_BIN" "$CHILD_TMP" "$CAP_DIR" \
    || { echo "FAIL: mkdir temp subdirs failed" >&2; exit 2; }

# xbb selects the host CLI by argv[0]. Point a private shim at the validated
# input, keeping that original path for digest and receipt alias checks.
if [ "${CAND_INPUT##*/}" = xbb ]; then
    CAND_BIN="$TMP_ROOT/eyebuild"
    ln -s "$CAND_INPUT" "$CAND_BIN" || { echo "FAIL: cannot stage candidate shim" >&2; exit 2; }
fi

# Scrub ALL EYEBUILD_* and XBB_* variables, pin isolated TMPDIR, atomically register/retire PGID
# in ACTIVE_PGIDS_DIR with deferred signal flag, write SUPERVISOR_INFRA_FILE + exit 125 on supervisor/registration
# OSError while transporting genuine child exit statuses (including 4 and 125) via per-call XBB_CHILD_RC_FILE,
# route child stdout/stderr inside Python so redirection OSErrors become infra_error, and ALWAYS execute in
# the parent shell (never inside $(...) or a pipeline) so fail_infra directly sets FAILURE_KIND and exits 2 (M1, M6).
run_clean() {
    local target_root="$1" target_bin="$2" extra_env="$3" stdout_spec="$4" stderr_spec="$5"
    shift 5
    local child_rc_file=""
    child_rc_file="$(mktemp "$TMP_ROOT/child_rc.XXXXXX" 2>/dev/null)" || fail_infra "mktemp child_rc_file failed"
    XBB_CHILD_RC_FILE="$child_rc_file" /usr/bin/python3 -B - \
        "$target_root" "$target_bin" "$CHILD_TMP" "$ACTIVE_PGIDS_DIR" "$SUPERVISOR_INFRA_FILE" \
        "$extra_env" "$stdout_spec" "$stderr_spec" "$@" <<'PY' &
import os, signal, subprocess, sys, time
root, binary, child_tmp, active_dir, infra_sentinel, extra_kv, stdout_spec, stderr_spec = sys.argv[1:9]
child_rc_path = os.environ.get("XBB_CHILD_RC_FILE", "")
args = sys.argv[9:]
env = {k: v for k, v in os.environ.items() if not k.startswith("EYEBUILD_") and not k.startswith("XBB_")}
env["EYEBUILD_ROOT"] = root
env["EYEBUILD_DOCTOR_SKIP_LAUNCHCTL"] = "1"
env["TMPDIR"] = child_tmp
if extra_kv:
    for pair in extra_kv.split("\x1f"):
        if "=" in pair:
            k, v = pair.split("=", 1)
            env[k] = v

# Signal-safe deferred flag: never raises asynchronously between Popen() and atomic PGID registration!
stop_sig = [0]
def _on_sig(signum, _frame):
    if stop_sig[0] == 0:
        stop_sig[0] = signum
signal.signal(signal.SIGTERM, _on_sig)
signal.signal(signal.SIGINT, _on_sig)

def record_infra_error(msg):
    print(f"INCOMPLETE [supervisor]: {msg}", file=sys.stderr)
    try:
        tmp_s = f"{infra_sentinel}.tmp.{os.getpid()}"
        fd = os.open(tmp_s, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as sf:
            sf.write(msg + "\n")
        os.replace(tmp_s, infra_sentinel)
    except OSError:
        try:
            with open(infra_sentinel, "w") as sf:
                sf.write(msg + "\n")
        except OSError:
            pass

def record_child_rc(val):
    if not child_rc_path:
        raise OSError("missing XBB_CHILD_RC_FILE")
    with open(child_rc_path, "w") as cf:
        cf.write(f"{val}\n")
        cf.flush()

def pgid_alive(pg):
    try:
        os.killpg(pg, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True

def kill_group_thoroughly(proc, term_wait=1.0):
    pg = proc.pid
    if proc.poll() is None or pgid_alive(pg):
        try: os.killpg(pg, signal.SIGTERM)
        except OSError: pass
        end = time.monotonic() + term_wait
        while time.monotonic() < end and (proc.poll() is None or pgid_alive(pg)):
            time.sleep(0.025)
        if proc.poll() is None or pgid_alive(pg):
            try: os.killpg(pg, signal.SIGKILL)
            except OSError: pass
            kend = time.monotonic() + 0.5
            while time.monotonic() < kend and (proc.poll() is None or pgid_alive(pg)):
                time.sleep(0.02)
    try: proc.wait(timeout=1)
    except Exception: pass

def register_pgid(pg):
    marker = os.path.join(active_dir, str(pg))
    tmp_m = os.path.join(active_dir, f".tmp.{pg}.{os.getpid()}")
    fd = os.open(tmp_m, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "w") as mf:
            mf.write(f"{pg}\n")
        os.replace(tmp_m, marker)
    except Exception:
        try: os.unlink(tmp_m)
        except OSError: pass
        raise
    return marker

proc = None
marker_path = None
out_fh = None
err_fh = None
try:
    if stdout_spec == "/dev/null" or stdout_spec == "":
        out_target = subprocess.DEVNULL
    else:
        out_fh = open(stdout_spec, "wb")
        out_target = out_fh
    if stderr_spec == "/dev/null" or stderr_spec == "":
        err_target = subprocess.DEVNULL
    elif stderr_spec == "inherit":
        err_target = None
    else:
        err_fh = open(stderr_spec, "wb")
        err_target = err_fh
    proc = subprocess.Popen([binary, *args], env=env, stdout=out_target, stderr=err_target, start_new_session=True)
    marker_path = register_pgid(proc.pid)
    if stop_sig[0] != 0:
        kill_group_thoroughly(proc, term_wait=0.5)
        sys.exit(128 + stop_sig[0])
    deadline = time.monotonic() + 30.0
    while True:
        rc = proc.poll()
        if rc is not None:
            if pgid_alive(proc.pid):
                kill_group_thoroughly(proc, term_wait=0.5)
            record_child_rc(rc)
            sys.exit(rc)
        if stop_sig[0] != 0:
            kill_group_thoroughly(proc, term_wait=0.5)
            sys.exit(128 + stop_sig[0])
        if time.monotonic() >= deadline:
            kill_group_thoroughly(proc, term_wait=1.0)
            print(f"FAIL: golden invocation timed out (>30s): {binary} {args}", file=sys.stderr)
            record_child_rc(124)
            sys.exit(124)
        time.sleep(0.02)
except OSError as exc:
    record_infra_error(f"PGID registration, capture, or spawn failed for {binary}: {exc}")
    sys.exit(125)
finally:
    if proc is not None:
        if proc.poll() is None or pgid_alive(proc.pid) or stop_sig[0] != 0:
            kill_group_thoroughly(proc, term_wait=0.5)
        if marker_path and not pgid_alive(proc.pid):
            try: os.unlink(marker_path)
            except OSError: pass
    for fh in (out_fh, err_fh):
        if fh is not None:
            try: fh.close()
            except OSError: pass
PY
    ACTIVE_SUPERVISOR_PID=$!
    local rc=0
    wait "$ACTIVE_SUPERVISOR_PID" || rc=$?
    ACTIVE_SUPERVISOR_PID=""
    local has_child_rc=0 recorded_rc=""
    if [ -s "$child_rc_file" ]; then
        recorded_rc="$(cat "$child_rc_file" 2>/dev/null || true)"
        has_child_rc=1
    fi
    rm -f "$child_rc_file" 2>/dev/null || true
    if [ -f "$SUPERVISOR_INFRA_FILE" ]; then
        fail_infra "supervisor/PGID registration infrastructure error (rc=$rc)"
    fi
    if [ "$has_child_rc" -eq 1 ] && [ "$recorded_rc" = "$rc" ]; then
        return "$rc"
    fi
    if [ "$rc" -ne 0 ]; then
        printf 'supervisor failed without recording child exit (rc=%s)\n' "$rc" > "$SUPERVISOR_INFRA_FILE" 2>/dev/null || true
        fail_infra "supervisor/PGID registration infrastructure error (rc=$rc)"
    fi
    return "$rc"
}

# Parent-shell capture helpers: run_clean NEVER executes inside $(...) or a pipeline.
run_to_file() {
    local out_file="$1" stream="$2" do_norm="$3" target_root="$4" target_bin="$5" extra_env="$6"
    shift 6
    local raw_file=""
    raw_file="$(mktemp "$TMP_ROOT/cap.XXXXXX" 2>/dev/null)" || fail_infra "failed to allocate capture file"
    local stdout_spec="/dev/null" stderr_spec="/dev/null"
    if [ "$stream" = "stderr" ]; then
        stderr_spec="$raw_file"
    else
        stdout_spec="$raw_file"
    fi
    local rc=0
    run_clean "$target_root" "$target_bin" "$extra_env" "$stdout_spec" "$stderr_spec" "$@" || rc=$?
    if [ "$do_norm" -eq 1 ]; then
        if ! norm "$target_root" < "$raw_file" > "$out_file"; then
            rm -f "$raw_file" 2>/dev/null || true
            fail_infra "failed to write normalized capture output ($out_file)"
        fi
        rm -f "$raw_file" 2>/dev/null || true
    else
        if ! mv -f "$raw_file" "$out_file"; then
            rm -f "$raw_file" 2>/dev/null || true
            fail_infra "failed to publish capture output ($out_file)"
        fi
    fi
    return "$rc"
}

capture_var() {
    local var_name="$1" stream="$2" do_norm="$3" target_root="$4" target_bin="$5" extra_env="$6"
    shift 6
    local cap_out=""
    cap_out="$(mktemp "$TMP_ROOT/varcap.XXXXXX" 2>/dev/null)" || fail_infra "failed to allocate variable capture file"
    local rc=0
    run_to_file "$cap_out" "$stream" "$do_norm" "$target_root" "$target_bin" "$extra_env" "$@" || rc=$?
    local val=""
    if [ ! -r "$cap_out" ]; then
        rm -f "$cap_out" 2>/dev/null || true
        fail_infra "captured output file unreadable ($cap_out)"
    fi
    if ! val="$(cat "$cap_out")"; then
        rm -f "$cap_out" 2>/dev/null || true
        fail_infra "failed to read captured output ($cap_out)"
    fi
    rm -f "$cap_out" 2>/dev/null || true
    printf -v "$var_name" '%s' "$val"
    return "$rc"
}

CAND_BASE_ENV="XBB_GOVERNOR=0"$'\x1f'"XBB_CAS=0"

run_cand_to_file()     { local f="$1"; shift; run_to_file "$f" stdout 0 "$ROOT_CAND" "$CAND_BIN" "$CAND_BASE_ENV" "$@"; }
run_ref_to_file()      { local f="$1"; shift; run_to_file "$f" stdout 0 "$ROOT_REF"  "$REF_BIN"  "" "$@"; }
run_cand_err_to_file() { local f="$1"; shift; run_to_file "$f" stderr 0 "$ROOT_CAND" "$CAND_BIN" "$CAND_BASE_ENV" "$@"; }
run_ref_err_to_file()  { local f="$1"; shift; run_to_file "$f" stderr 0 "$ROOT_REF"  "$REF_BIN"  "" "$@"; }
run_cand_quiet()       { run_clean "$ROOT_CAND" "$CAND_BIN" "$CAND_BASE_ENV" "/dev/null" "/dev/null" "$@"; }
run_ref_quiet()        { run_clean "$ROOT_REF"  "$REF_BIN"  ""               "/dev/null" "/dev/null" "$@"; }
run_cand_env_quiet()   { local e="$1"; shift; run_clean "$ROOT_CAND" "$CAND_BIN" "$CAND_BASE_ENV"$'\x1f'"$e" "/dev/null" "/dev/null" "$@"; }
run_ref_env_quiet()    { local e="$1"; shift; run_clean "$ROOT_REF"  "$REF_BIN"  "$e"                        "/dev/null" "/dev/null" "$@"; }

capture_cand()          { local v="$1"; shift; capture_var "$v" stdout 0 "$ROOT_CAND" "$CAND_BIN" "$CAND_BASE_ENV" "$@"; }
capture_ref()           { local v="$1"; shift; capture_var "$v" stdout 0 "$ROOT_REF"  "$REF_BIN"  "" "$@"; }
capture_cand_norm()     { local v="$1"; shift; capture_var "$v" stdout 1 "$ROOT_CAND" "$CAND_BIN" "$CAND_BASE_ENV" "$@"; }
capture_ref_norm()      { local v="$1"; shift; capture_var "$v" stdout 1 "$ROOT_REF"  "$REF_BIN"  "" "$@"; }
capture_cand_err()      { local v="$1"; shift; capture_var "$v" stderr 0 "$ROOT_CAND" "$CAND_BIN" "$CAND_BASE_ENV" "$@"; }
capture_ref_err()       { local v="$1"; shift; capture_var "$v" stderr 0 "$ROOT_REF"  "$REF_BIN"  "" "$@"; }
capture_cand_err_norm() { local v="$1"; shift; capture_var "$v" stderr 1 "$ROOT_CAND" "$CAND_BIN" "$CAND_BASE_ENV" "$@"; }
capture_ref_err_norm()  { local v="$1"; shift; capture_var "$v" stderr 1 "$ROOT_REF"  "$REF_BIN"  "" "$@"; }
capture_cand_env()      { local v="$1" e="$2"; shift 2; capture_var "$v" stdout 0 "$ROOT_CAND" "$CAND_BIN" "$CAND_BASE_ENV"$'\x1f'"$e" "$@"; }
capture_ref_env()       { local v="$1" e="$2"; shift 2; capture_var "$v" stdout 0 "$ROOT_REF"  "$REF_BIN"  "$e" "$@"; }
capture_cand_env_norm() { local v="$1" e="$2"; shift 2; capture_var "$v" stdout 1 "$ROOT_CAND" "$CAND_BIN" "$CAND_BASE_ENV"$'\x1f'"$e" "$@"; }
capture_ref_env_norm()  { local v="$1" e="$2"; shift 2; capture_var "$v" stdout 1 "$ROOT_REF"  "$REF_BIN"  "$e" "$@"; }

norm() {
    local root="$1"
    /usr/bin/python3 -B -c '
import os, re, sys
root = sys.argv[1]
real = os.path.realpath(root)
variants = {root, real}
for p in list(variants):
    if p.startswith("/private/tmp/") or p == "/private/tmp" or p.startswith("/private/var/") or p == "/private/var":
        variants.add(p[len("/private"):])
    elif p.startswith("/tmp/") or p == "/tmp" or p.startswith("/var/") or p == "/var":
        variants.add("/private" + p)
text = sys.stdin.read()
for p in sorted(variants, key=len, reverse=True):
    text = text.replace(p, "<ROOT>")
text = re.sub(r"Results-\d{8}-\d{6}(?:-\d+)?\.xcresult", "Results-<TS>.xcresult", text)
text = re.sub(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z", "<ISO8601>", text)
text = re.sub(r"\d{4}-\d{2}-\d{2}\s+\d{1,2}:\d{2}(?::\d{2})?", "<DATE>", text)
text = re.sub(r"\b\d+ms\b", "<MS>", text)
sys.stdout.write(text)
' "$root"
}

fail_parity() {
    # H5/M6: Never misclassify a supervisor/PGID infrastructure failure as parity_fail.
    if [ -n "$SUPERVISOR_INFRA_FILE" ] && [ -f "$SUPERVISOR_INFRA_FILE" ]; then
        fail_infra "supervisor/PGID infrastructure error detected during $CURRENT_STEP"
    fi
    QUALIFIES_CUTOVER="false"
    FAILURE_KIND="parity_fail"
    FAILED_STEP="$CURRENT_STEP"
    echo "FAIL [$CURRENT_STEP]: $*" >&2
    exit 1
}

fail_busy_host() {
    BUSY_HOST="true"
    QUALIFIES_CUTOVER="false"
    FAILURE_KIND="busy_host"
    FAILED_STEP="$CURRENT_STEP"
    echo "INCOMPLETE [$CURRENT_STEP]: $*" >&2
    exit 2
}

fail_infra() {
    QUALIFIES_CUTOVER="false"
    FAILURE_KIND="infra_error"
    FAILED_STEP="$CURRENT_STEP"
    echo "INCOMPLETE [$CURRENT_STEP]: $*" >&2
    exit 2
}

assert_eq() {
    local label="$1" a="$2" b="$3"
    if [ "$a" != "$b" ]; then
        echo "FAIL [$label]: mismatch" >&2
        echo "  CAND: $a" >&2
        echo "  REF:  $b" >&2
        fail_parity "$label mismatch"
    fi
}

assert_files_eq() {
    local label="$1" f_cand="$2" f_ref="$3"
    if ! cmp -s "$f_cand" "$f_ref"; then
        echo "FAIL [$label]: byte mismatch between $f_cand and $f_ref" >&2
        diff -u "$f_ref" "$f_cand" >&2 || true
        fail_parity "$label byte mismatch"
    fi
}

cat > "$FAKE_BIN/xcodebuild" <<'SH'
#!/bin/sh
if [ "$1" = "-list" ] && [ "$2" = "-json" ]; then
    printf '{"project":{"name":"WeatherDesk","schemes":["WeatherDesk"],"targets":["WeatherDesk"]}}\n'
    exit 0
fi
if [ "$1" = "-showBuildSettings" ] && [ "$2" = "-json" ]; then
    if [ "${FAKE_XCODE_CHECK_MODE:-fail}" = "ok" ]; then
        base="${FAKE_XCODE_OK_BASE:?}"
        printf '[{"action":"build","target":"WeatherDesk","buildSettings":{"SYMROOT":"%s/Products","OBJROOT":"%s/Intermediates","SHARED_PRECOMPS_DIR":"%s/Intermediates/PrecompiledHeaders"}}]\n' "$base" "$base" "$base"
    else
        printf '[{"action":"build","target":"WeatherDesk","buildSettings":{"SYMROOT":"/tmp/outside-root/Products","OBJROOT":"/tmp/outside-root/Intermediates","SHARED_PRECOMPS_DIR":"/tmp/outside-root/PrecompiledHeaders"}}]\n'
    fi
    exit 0
fi
for arg in "$@"; do
    printf '%s\n' "$arg"
done
SH
chmod +x "$FAKE_BIN/xcodebuild"

cat > "$FAKE_BIN/swift" <<'SH'
#!/bin/sh
for arg in "$@"; do
    printf '%s\n' "$arg"
done
SH
chmod +x "$FAKE_BIN/swift"

CURRENT_STEP="step1_help_and_unknown"
echo "==> 1. help / -h / --help / no-args & unknown command (byte-exact files & exit 2)"
for flag in "help" "-h" "--help"; do
    run_ref_to_file "$CAP_DIR/help-r.out" "$flag"  || fail_infra "reference $flag failed or timed out"
    run_cand_to_file "$CAP_DIR/help-c.out" "$flag" || fail_parity "candidate $flag exited non-zero"
    [ -s "$CAP_DIR/help-r.out" ] || fail_infra "reference empty usage for $flag"
    [ -s "$CAP_DIR/help-c.out" ] || fail_parity "empty usage for $flag"
    assert_files_eq "usage $flag bytes" "$CAP_DIR/help-c.out" "$CAP_DIR/help-r.out"
done
run_ref_to_file "$CAP_DIR/noarg-r.out"  || fail_infra "reference no-args failed or timed out"
run_cand_to_file "$CAP_DIR/noarg-c.out" || fail_parity "candidate no-args exited non-zero"
assert_files_eq "usage no-args bytes" "$CAP_DIR/noarg-c.out" "$CAP_DIR/noarg-r.out"

set +e
run_ref_err_to_file "$CAP_DIR/unk-r.err" no-such-subcommand; rc_r=$?
run_cand_err_to_file "$CAP_DIR/unk-c.err" no-such-subcommand; rc_c=$?
set -e
[ "$rc_r" -eq 2 ] || fail_infra "reference unknown command unexpected exit=$rc_r"
[ "$rc_c" -eq 2 ] || fail_parity "unknown command exit: cand=$rc_c ref=$rc_r"
assert_files_eq "unknown command stderr bytes" "$CAP_DIR/unk-c.err" "$CAP_DIR/unk-r.err"
echo "  PASS (byte-exact help & unknown command exit=2)"

CURRENT_STEP="step2_dir_and_marker"
echo "==> 2. dir <purpose>, exact marker bytes (timestamp-only norm), reserved 'xcode', guards"
capture_ref p_r -p GoldenProj dir alpha  || fail_infra "reference dir alpha failed"
capture_cand p_c -p GoldenProj dir alpha || fail_parity "candidate dir alpha failed"
assert_eq "dir path" "$(printf '%s' "$p_c" | norm "$ROOT_CAND")" "$(printf '%s' "$p_r" | norm "$ROOT_REF")"
[ -f "$p_r/.eyebuild" ] || fail_infra "reference missing .eyebuild marker"
[ -f "$p_c/.eyebuild" ] || fail_parity "missing .eyebuild marker"

# M6: Normalize ONLY the created=<ISO8601> timestamp; compare exact bytes including trailing newline.
/usr/bin/python3 -B - "$p_c/.eyebuild" "$p_r/.eyebuild" <<'PY' || fail_parity "marker byte mismatch"
import re, sys
ts_re = re.compile(rb"^created=\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\n", re.M)
raw_c = open(sys.argv[1], "rb").read()
raw_r = open(sys.argv[2], "rb").read()
if not ts_re.search(raw_c) or not ts_re.search(raw_r):
    print(f"FAIL: marker missing ISO8601 created= line: cand={raw_c!r} ref={raw_r!r}", file=sys.stderr)
    sys.exit(1)
norm_c = ts_re.sub(b"created=<ISO8601>\n", raw_c, count=1)
norm_r = ts_re.sub(b"created=<ISO8601>\n", raw_r, count=1)
if norm_c != norm_r or b"source=" not in norm_c or not norm_c.endswith(b"\n"):
    print(f"FAIL: marker byte mismatch cand={norm_c!r} ref={norm_r!r}", file=sys.stderr)
    sys.exit(1)
PY

for bad in "xcode" "bad/name" "../escape"; do
    set +e
    run_ref_quiet -p GoldenProj dir "$bad"; rc_r=$?
    run_cand_quiet -p GoldenProj dir "$bad"; rc_c=$?
    set -e
    [ "$rc_r" -eq 1 ] || fail_infra "reference invalid dir '$bad' unexpected exit=$rc_r"
    [ "$rc_c" -eq 1 ] || fail_parity "invalid dir '$bad' exit: cand=$rc_c ref=$rc_r"
done

mkdir -p "$ROOT_CAND/GoldenProj/unmarked" "$ROOT_REF/GoldenProj/unmarked"
echo x > "$ROOT_CAND/GoldenProj/unmarked/file.txt"
echo x > "$ROOT_REF/GoldenProj/unmarked/file.txt"
set +e
run_ref_quiet -p GoldenProj dir unmarked; rc_r=$?
run_cand_quiet -p GoldenProj dir unmarked; rc_c=$?
set -e
[ "$rc_r" -eq 1 ] || fail_infra "reference unmarked adoption unexpected exit=$rc_r"
[ "$rc_c" -eq 1 ] || fail_parity "unmarked adoption exit: cand=$rc_c ref=$rc_r"
rm -rf "$ROOT_CAND/GoldenProj/unmarked" "$ROOT_REF/GoldenProj/unmarked"
echo "  PASS (dir contract, byte-exact marker & guards)"

CURRENT_STEP="step3_xcodebuild"
echo "==> 3. xcodebuild <purpose> -- ... (argv injection, caller override, test resultBundle, query bypass)"
for pools in 0 1; do
    capture_ref_env_norm xc_r "PATH=$FAKE_BIN:$PATH"$'\x1f'"EYEBUILD_POOLS=$pools"$'\x1f'"EYEBUILD_QUIET=1" -p GoldenProj xcodebuild xc1 -- -project App.xcodeproj -scheme App build || fail_infra "reference xcodebuild pools=$pools failed"
    capture_cand_env_norm xc_c "PATH=$FAKE_BIN:$PATH"$'\x1f'"EYEBUILD_POOLS=$pools"$'\x1f'"EYEBUILD_QUIET=1" -p GoldenProj xcodebuild xc1 -- -project App.xcodeproj -scheme App build || fail_parity "candidate xcodebuild pools=$pools failed"
    assert_eq "xcodebuild argv pools=$pools" "$xc_c" "$xc_r"
done

capture_ref_env_norm xo_r "PATH=$FAKE_BIN:$PATH"$'\x1f'"EYEBUILD_POOLS=0"$'\x1f'"EYEBUILD_QUIET=1" -p GoldenProj xcodebuild xc1 -- -derivedDataPath /custom/dd SYMROOT=/custom/sym build || fail_infra "reference xcodebuild override failed"
capture_cand_env_norm xo_c "PATH=$FAKE_BIN:$PATH"$'\x1f'"EYEBUILD_POOLS=0"$'\x1f'"EYEBUILD_QUIET=1" -p GoldenProj xcodebuild xc1 -- -derivedDataPath /custom/dd SYMROOT=/custom/sym build || fail_parity "candidate xcodebuild override failed"
assert_eq "xcodebuild caller override" "$xo_c" "$xo_r"

capture_ref_env_norm xt_r "PATH=$FAKE_BIN:$PATH"$'\x1f'"EYEBUILD_POOLS=0"$'\x1f'"EYEBUILD_QUIET=1" -p GoldenProj xcodebuild xc1 -- -scheme App test || fail_infra "reference xcodebuild test failed"
capture_cand_env_norm xt_c "PATH=$FAKE_BIN:$PATH"$'\x1f'"EYEBUILD_POOLS=0"$'\x1f'"EYEBUILD_QUIET=1" -p GoldenProj xcodebuild xc1 -- -scheme App test || fail_parity "candidate xcodebuild test failed"
assert_eq "xcodebuild test resultBundlePath" "$xt_c" "$xt_r"
printf '%s\n' "$xt_c" | grep -q -- '-resultBundlePath' || fail_parity "missing -resultBundlePath for test"

# Bounded read-only query bypass check with scrubbed env + atomic active_pgids registration/retirement
set +e
/usr/bin/python3 -B - "$CAND_BIN" "$ROOT_INTEROP" "$FAKE_BIN" "$CHILD_TMP" "$ACTIVE_PGIDS_DIR" "$SUPERVISOR_INFRA_FILE" <<'PY' &
import os, signal, subprocess, sys, time
cbin, root, fbin, ctmp, active_dir, infra_sentinel = sys.argv[1:7]
stop_sig = [0]
def _on_sig(signum, _frame):
    if stop_sig[0] == 0:
        stop_sig[0] = signum
signal.signal(signal.SIGTERM, _on_sig)
signal.signal(signal.SIGINT, _on_sig)

def record_infra(msg):
    print(f"INCOMPLETE [query-bypass]: {msg}", file=sys.stderr)
    try:
        with open(infra_sentinel, "w") as sf:
            sf.write(msg + "\n")
    except OSError:
        pass

base_env = {k: v for k, v in os.environ.items() if not k.startswith("EYEBUILD_") and not k.startswith("XBB_")}
base_env.update(EYEBUILD_ROOT=root, EYEBUILD_QUIET="1", TMPDIR=ctmp, XBB_GOVERNOR="0", XBB_CAS="0")
owner = os.path.join(root, ".locks", "global-build.lock.owner")
if os.path.exists(owner): os.unlink(owner)

def pg_alive(pg):
    try: os.killpg(pg, 0); return True
    except ProcessLookupError: return False
    except PermissionError: return True

def register_pgid(pg):
    marker = os.path.join(active_dir, str(pg))
    tmp_m = os.path.join(active_dir, f".tmp.{pg}.{os.getpid()}")
    fd = os.open(tmp_m, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "w") as mf:
            mf.write(f"{pg}\n")
        os.replace(tmp_m, marker)
    except Exception:
        try: os.unlink(tmp_m)
        except OSError: pass
        raise
    return marker

holder = None
marker_path = None
try:
    holder = subprocess.Popen([cbin, "-p", "HoldProj", "run", "hold", "--", "/bin/sleep", "3"],
                              env=base_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    marker_path = register_pgid(holder.pid)
    if stop_sig[0] != 0:
        sys.exit(128 + stop_sig[0])
    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline and not os.path.isfile(owner):
        if stop_sig[0] != 0:
            sys.exit(128 + stop_sig[0])
        if holder.poll() is not None:
            print("FAIL: query-bypass holder exited prematurely", file=sys.stderr)
            sys.exit(1)
        time.sleep(0.02)
    if not os.path.isfile(owner):
        print("FAIL: query-bypass owner file did not appear", file=sys.stderr)
        sys.exit(1)
    qenv = dict(base_env, PATH=f"{fbin}:{base_env.get('PATH', '/usr/bin:/bin')}")
    t0 = time.monotonic()
    qp = subprocess.Popen([cbin, "-p", "GoldenProj", "xcodebuild", "xc1", "--", "-list", "-json"],
                          env=qenv, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    qend = time.monotonic() + 5.0
    while qp.poll() is None:
        if stop_sig[0] != 0:
            try: qp.kill()
            except OSError: pass
            sys.exit(128 + stop_sig[0])
        if time.monotonic() >= qend:
            try: qp.kill()
            except OSError: pass
            print("FAIL: xcodebuild -list timed out (>5s)", file=sys.stderr)
            sys.exit(1)
        time.sleep(0.02)
    dt_ms = int((time.monotonic() - t0) * 1000)
    if qp.returncode != 0 or dt_ms >= 1000:
        print(f"FAIL: xcodebuild -list rc={qp.returncode} elapsed={dt_ms}ms", file=sys.stderr)
        sys.exit(1)
except OSError as exc:
    record_infra(f"query-bypass registration/spawn failed: {exc}")
    sys.exit(125)
finally:
    if holder is not None:
        try: os.killpg(holder.pid, signal.SIGTERM)
        except OSError: pass
        end = time.monotonic() + 1.0
        while time.monotonic() < end and (holder.poll() is None or pg_alive(holder.pid)):
            time.sleep(0.025)
        if holder.poll() is None or pg_alive(holder.pid):
            try: os.killpg(holder.pid, signal.SIGKILL)
            except OSError: pass
        try: holder.wait(timeout=2)
        except Exception: pass
        if marker_path and not pg_alive(holder.pid):
            try: os.unlink(marker_path)
            except OSError: pass
PY
ACTIVE_SUPERVISOR_PID=$!
qb_rc=0
wait "$ACTIVE_SUPERVISOR_PID" || qb_rc=$?
ACTIVE_SUPERVISOR_PID=""
set -e
if [ -f "$SUPERVISOR_INFRA_FILE" ] || [ "$qb_rc" -eq 125 ]; then
    fail_infra "query-bypass PGID registration failed (rc=$qb_rc)"
fi
[ "$qb_rc" -eq 0 ] || fail_parity "xcodebuild -list query bypass failed (rc=$qb_rc)"
echo "  PASS (xcodebuild argv parity, overrides, resultBundle, query bypass)"

CURRENT_STEP="step4_swift"
echo "==> 4. swift <purpose> -- ... (--scratch-path injection, --version bypass, caller override)"
capture_ref_env_norm sw_r "PATH=$FAKE_BIN:$PATH"$'\x1f'"EYEBUILD_INDEX=1"$'\x1f'"EYEBUILD_QUIET=1" -p GoldenProj swift sw1 -- build -c debug || fail_infra "reference swift build failed"
capture_cand_env_norm sw_c "PATH=$FAKE_BIN:$PATH"$'\x1f'"EYEBUILD_INDEX=1"$'\x1f'"EYEBUILD_QUIET=1" -p GoldenProj swift sw1 -- build -c debug || fail_parity "candidate swift build failed"
assert_eq "swift build argv" "$sw_c" "$sw_r"
printf '%s\n' "$sw_c" | grep -q -- '--scratch-path' || fail_parity "missing --scratch-path"

capture_ref_env_norm swv_r "PATH=$FAKE_BIN:$PATH"$'\x1f'"EYEBUILD_QUIET=1" -p GoldenProj swift sw1 -- --version || fail_infra "reference swift --version failed"
capture_cand_env_norm swv_c "PATH=$FAKE_BIN:$PATH"$'\x1f'"EYEBUILD_QUIET=1" -p GoldenProj swift sw1 -- --version || fail_parity "candidate swift --version failed"
assert_eq "swift --version bypass" "$swv_c" "$swv_r"
! printf '%s\n' "$swv_c" | grep -q -- '--scratch-path' || fail_parity "--version must not inject --scratch-path"

capture_ref_env_norm swo_r "PATH=$FAKE_BIN:$PATH"$'\x1f'"EYEBUILD_INDEX=1"$'\x1f'"EYEBUILD_QUIET=1" -p GoldenProj swift sw1 -- build --scratch-path /custom/sp || fail_infra "reference swift override failed"
capture_cand_env_norm swo_c "PATH=$FAKE_BIN:$PATH"$'\x1f'"EYEBUILD_INDEX=1"$'\x1f'"EYEBUILD_QUIET=1" -p GoldenProj swift sw1 -- build --scratch-path /custom/sp || fail_parity "candidate swift override failed"
assert_eq "swift caller --scratch-path override" "$swo_c" "$swo_r"
echo "  PASS (swift parity)"

CURRENT_STEP="step5_run"
echo "==> 5. run <purpose> -- <cmd> (env exports, stderr banner, exit 42/126/127 & signal 128+15)"
capture_ref_env_norm env_r "EYEBUILD_QUIET=1" -p GoldenProj run r1 -- /bin/sh -c 'printf "DIR=%s\nCARGO=%s\nGOCACHE=%s\nHELD=%s\nTOKEN=%s\nRUNID=%s\n" "$EYEBUILD_DIR" "$CARGO_TARGET_DIR" "$GOCACHE" "$EYEBUILD_GLOBAL_LOCK_HELD" "${EYEBUILD_GLOBAL_LOCK_TOKEN:+set}" "${EYEBUILD_RUN_ID:+set}"' || fail_infra "reference run env failed"
capture_cand_env_norm env_c "EYEBUILD_QUIET=1" -p GoldenProj run r1 -- /bin/sh -c 'printf "DIR=%s\nCARGO=%s\nGOCACHE=%s\nHELD=%s\nTOKEN=%s\nRUNID=%s\n" "$EYEBUILD_DIR" "$CARGO_TARGET_DIR" "$GOCACHE" "$EYEBUILD_GLOBAL_LOCK_HELD" "${EYEBUILD_GLOBAL_LOCK_TOKEN:+set}" "${EYEBUILD_RUN_ID:+set}"' || fail_parity "candidate run env failed"
assert_eq "run env exports" "$env_c" "$env_r"

capture_ref_err_norm banner_r -p GoldenProj run r1 -- /usr/bin/true || fail_infra "reference run banner failed"
capture_cand_err_norm banner_c -p GoldenProj run r1 -- /usr/bin/true || fail_parity "candidate run banner failed"
assert_eq "run stderr banner" "$banner_c" "$banner_r"
[ "$banner_c" = "eyebuild: <ROOT>/GoldenProj/r1" ] || fail_parity "unexpected banner: $banner_c"

set +e
run_ref_env_quiet "EYEBUILD_QUIET=1" -p GoldenProj run r1 -- /bin/sh -c 'exit 42'; rc_r=$?
run_cand_env_quiet "EYEBUILD_QUIET=1" -p GoldenProj run r1 -- /bin/sh -c 'exit 42'; rc_c=$?
set -e
[ "$rc_r" -eq 42 ] || fail_infra "reference exit passthrough 42 failed: ref=$rc_r"
[ "$rc_c" -eq 42 ] || fail_parity "exit passthrough 42: cand=$rc_c ref=$rc_r"

NON_EXEC="$TMP_ROOT/not-executable.sh"
printf '#!/bin/sh\necho hi\n' > "$NON_EXEC"
chmod 0644 "$NON_EXEC"
set +e
run_ref_env_quiet "EYEBUILD_QUIET=1" -p GoldenProj run r1 -- "$NON_EXEC"; rc_r=$?
run_cand_env_quiet "EYEBUILD_QUIET=1" -p GoldenProj run r1 -- "$NON_EXEC"; rc_c=$?
set -e
[ "$rc_r" -eq 126 ] || fail_infra "reference non-executable exit 126 failed: ref=$rc_r"
[ "$rc_c" -eq 126 ] || fail_parity "non-executable exit 126: cand=$rc_c ref=$rc_r"

set +e
run_ref_env_quiet "EYEBUILD_QUIET=1" -p GoldenProj run r1 -- /nonexistent/eyebuild-golden-cmd; rc_r=$?
run_cand_env_quiet "EYEBUILD_QUIET=1" -p GoldenProj run r1 -- /nonexistent/eyebuild-golden-cmd; rc_c=$?
set -e
[ "$rc_r" -eq 127 ] || fail_infra "reference missing exec exit 127 failed: ref=$rc_r"
[ "$rc_c" -eq 127 ] || fail_parity "missing exec exit 127: cand=$rc_c ref=$rc_r"

set +e
run_ref_env_quiet "EYEBUILD_QUIET=1" -p GoldenProj run r1 -- /bin/sh -c 'kill -TERM $$'; rc_r=$?
run_cand_env_quiet "EYEBUILD_QUIET=1" -p GoldenProj run r1 -- /bin/sh -c 'kill -TERM $$'; rc_c=$?
set -e
[ "$rc_r" -eq 143 ] || fail_infra "reference signal SIGTERM exit 143 failed: ref=$rc_r"
[ "$rc_c" -eq 143 ] || fail_parity "signal SIGTERM exit 143: cand=$rc_c ref=$rc_r"
echo "  PASS (run contract, exit 42/126/127 & signal 143 passthrough)"

CURRENT_STEP="step6_list"
echo "==> 6. list [--all] [--json] (PhoneHub regex, row/size/order byte parity & JSON schema)"
dd if=/dev/zero of="$p_c/blob.bin" bs=1024 count=64 2>/dev/null
dd if=/dev/zero of="$p_r/blob.bin" bs=1024 count=64 2>/dev/null
run_ref_to_file "$CAP_DIR/list-r.out" -p GoldenProj list  || fail_infra "reference list failed"
run_cand_to_file "$CAP_DIR/list-c.out" -p GoldenProj list || fail_parity "candidate list failed"
/usr/bin/python3 -B - "$CAP_DIR/list-c.out" "$CAP_DIR/list-r.out" <<'PY' || fail_parity "list text/row/order mismatch"
import re, sys
pat = re.compile(r'^\s*(\d+(?:\.\d+)?)\s*([BKMGTP])?i?B?\s+\d{4}-\d{2}-\d{2}\s+\d{1,2}:\d{2}\s+([^/\s][^/]*/[^/]+?)\s*$')
date_re = re.compile(rb"\d{4}-\d{2}-\d{2}\s+\d{1,2}:\d{2}")
raw_c = open(sys.argv[1], "rb").read()
raw_r = open(sys.argv[2], "rb").read()
for label, raw in [("cand", raw_c), ("ref", raw_r)]:
    lines = [ln for ln in raw.decode("utf-8").splitlines() if ln.strip()]
    if not lines:
        print(f"FAIL: {label} list empty", file=sys.stderr)
        sys.exit(1)
    for ln in lines:
        if not pat.match(ln):
            print(f"FAIL: {label} PhoneHub regex rejected: {ln!r}", file=sys.stderr)
            sys.exit(1)
norm_c = date_re.sub(b"<DATE>", raw_c)
norm_r = date_re.sub(b"<DATE>", raw_r)
if norm_c != norm_r:
    print(f"FAIL: list text row/size/order mismatch:\nCAND: {norm_c!r}\nREF:  {norm_r!r}", file=sys.stderr)
    sys.exit(1)
PY
capture_ref list_jr list --all --json  || fail_infra "reference list --json failed"
capture_cand list_jc list --all --json || fail_parity "candidate list --json failed"
/usr/bin/python3 -B - "$list_jc" "$list_jr" <<'PY' || fail_parity "list json schema/order mismatch"
import json, sys
c = json.loads(sys.argv[1])
r = json.loads(sys.argv[2])
req = {"project", "purpose", "key", "path", "sizeBytes", "sizeHuman", "lastUsed"}
if len(c) != len(r) or len(c) == 0:
    print(f"FAIL: list json count mismatch cand={len(c)} ref={len(r)}", file=sys.stderr)
    sys.exit(1)
for row in c:
    missing = req - set(row.keys())
    if missing:
        print(f"FAIL: missing list json keys: {missing}", file=sys.stderr)
        sys.exit(1)
if [x["key"] for x in c] != [x["key"] for x in r]:
    print("FAIL: list json key order differs", file=sys.stderr)
    sys.exit(1)
PY
echo "  PASS (list row/size/order & JSON parity)"

CURRENT_STEP="step7_rm_prune"
echo "==> 7. rm & prune [--days N] [--all]"
capture_ref old_r -p GoldenProj dir stale-dir  || fail_infra "reference dir stale-dir failed"
capture_cand old_c -p GoldenProj dir stale-dir || fail_parity "candidate dir stale-dir failed"
touch -t 202001010000 "$old_c/.eyebuild" "$old_r/.eyebuild"
/usr/bin/python3 -B - "$ROOT_CAND" "$ROOT_REF" <<'PY'
import os, sqlite3, sys
for root in sys.argv[1:]:
    db = os.path.join(root, ".state", "eyebuild.sqlite")
    if os.path.isfile(db):
        con = sqlite3.connect(db)
        con.execute("UPDATE purposes SET last_used=1577836800 WHERE project='GoldenProj' AND purpose='stale-dir'")
        con.commit()
        con.close()
PY
capture_ref_norm pr_r -p GoldenProj prune --days 3  || fail_infra "reference prune failed"
capture_cand_norm pr_c -p GoldenProj prune --days 3 || fail_parity "candidate prune failed"
assert_eq "prune output" "$pr_c" "$pr_r"
[ ! -d "$old_r" ] || fail_infra "reference prune did not remove stale-dir"
[ ! -d "$old_c" ] || fail_parity "prune did not remove stale-dir"
[ -d "$p_c" ] && [ -d "$p_r" ] || fail_parity "prune wrongly removed fresh alpha dir"

capture_ref_norm rm_r -p GoldenProj rm alpha  || fail_infra "reference rm failed"
capture_cand_norm rm_c -p GoldenProj rm alpha || fail_parity "candidate rm failed"
assert_eq "rm output" "$rm_c" "$rm_r"
[ "$rm_c" = "removed <ROOT>/GoldenProj/alpha" ] || fail_parity "unexpected rm text: $rm_c"
echo "  PASS (rm & prune parity)"

CURRENT_STEP="step8_usage_clean"
echo "==> 8. usage [--json] & clean [--dry-run] [--background]"
capture_ref usage_r usage  || fail_infra "reference usage failed"
capture_cand usage_c usage || fail_parity "candidate usage failed"
printf '%s\n' "$usage_c" | grep -q 'Filesystem' || fail_parity "usage text missing df header"
capture_ref usage_jr usage --json  || fail_infra "reference usage --json failed"
capture_cand usage_jc usage --json || fail_parity "candidate usage --json failed"
/usr/bin/python3 -B - "$usage_jc" "$usage_jr" <<'PY' || fail_parity "usage json schema mismatch"
import json, sys
c, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
for req in ("root", "freeGB", "topDirectories"):
    if req not in c or req not in r:
        print(f"FAIL: usage json missing {req}", file=sys.stderr)
        sys.exit(1)
PY

capture_ref cd_r clean --dry-run  || fail_infra "reference clean --dry-run failed"
capture_cand cd_c clean --dry-run || fail_parity "candidate clean --dry-run failed"
case "$cd_r" in free:*) ;; *) fail_infra "reference clean --dry-run stdout: ref='$cd_r'" ;; esac
case "$cd_c" in free:*) ;; *) fail_parity "clean --dry-run stdout: cand='$cd_c'" ;; esac

capture_ref bg_r clean --background  || fail_infra "reference clean --background failed"
capture_cand bg_c clean --background || fail_parity "candidate clean --background failed"
[ -z "$bg_r" ] || fail_infra "reference clean --background printed stdout"
[ -z "$bg_c" ] || fail_parity "clean --background printed stdout"

set +e
run_ref_quiet clean --bogus-flag; rc_r=$?
run_cand_quiet clean --bogus-flag; rc_c=$?
set -e
[ "$rc_r" -eq 1 ] || fail_infra "reference clean unknown flag unexpected exit=$rc_r"
[ "$rc_c" -eq 1 ] || fail_parity "clean unknown flag exit: cand=$rc_c ref=$rc_r"
echo "  PASS (usage & clean parity)"

CURRENT_STEP="step9_seat"
echo "==> 9. seat [list|add|rm] [--json] & --seat flag"
capture_ref sl0_r seat list  || fail_infra "reference seat list failed"
capture_cand sl0_c seat list || fail_parity "candidate seat list failed"
assert_eq "seat list empty" "$sl0_c" "$sl0_r"

set +e
run_ref_quiet seat add global GoldenProj; rc_r=$?
run_cand_quiet seat add global GoldenProj; rc_c=$?
set -e
[ "$rc_r" -eq 1 ] || fail_infra "reference seat add global unexpected exit=$rc_r"
[ "$rc_c" -eq 1 ] || fail_parity "seat add global must exit 1: cand=$rc_c ref=$rc_r"

capture_ref sa_r seat add s1 GoldenProj  || fail_infra "reference seat add failed"
capture_cand sa_c seat add s1 GoldenProj || fail_parity "candidate seat add failed"
assert_eq "seat add" "$sa_c" "$sa_r"

capture_ref sl_jr seat list --json  || fail_infra "reference seat list --json failed"
capture_cand sl_jc seat list --json || fail_parity "candidate seat list --json failed"
/usr/bin/python3 -B - "$sl_jc" "$sl_jr" <<'PY' || fail_parity "seat list json mismatch"
import json, sys
c, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
if not (len(c) == len(r) == 1 and c[0]["name"] == r[0]["name"] == "s1" and c[0]["projects"] == r[0]["projects"] == ["GoldenProj"]):
    print(f"FAIL: seat list json mismatch cand={c} ref={r}", file=sys.stderr)
    sys.exit(1)
PY

capture_ref sr_r seat rm --seat s1  || fail_infra "reference seat rm failed"
capture_cand sr_c seat rm --seat s1 || fail_parity "candidate seat rm failed"
assert_eq "seat rm" "$sr_c" "$sr_r"
echo "  PASS (seat commands parity)"

CURRENT_STEP="step10_lock"
echo "==> 10. lock status [--json] & lock <label> -- <cmd>"
# Low: Validate REF exit status AND complete JSON schema BEFORE executing CAND, so simultaneous
# REF malformed JSON (exit 0) + CAND nonzero exit deterministically reports infra_error (exit 2).
capture_ref ls_r lock status --json || fail_infra "reference lock status --json failed"
set +e
ref_ext_count="$(/usr/bin/python3 -B - "$ls_r" <<'PY'
import json, sys
try:
    obj = json.loads(sys.argv[1])
except Exception as exc:
    print(f"FAIL [REF]: lock status --json malformed: {exc}", file=sys.stderr)
    sys.exit(4)
if not isinstance(obj, dict) or not all(k in obj for k in ("state", "processes", "seats")):
    print(f"FAIL [REF]: lock status --json missing required keys: {obj!r}", file=sys.stderr)
    sys.exit(4)
if obj["state"] != "free":
    print(f"FAIL [REF]: lock status not free: {obj['state']!r}", file=sys.stderr)
    sys.exit(4)
if not (isinstance(obj["processes"], list) and all(isinstance(x, dict) for x in obj["processes"])):
    print(f"FAIL [REF]: lock status 'processes' must be array of objects: {obj['processes']!r}", file=sys.stderr)
    sys.exit(4)
if not (isinstance(obj["seats"], list) and all(isinstance(x, dict) for x in obj["seats"])):
    print(f"FAIL [REF]: lock status 'seats' must be array of objects: {obj['seats']!r}", file=sys.stderr)
    sys.exit(4)
print(len(obj["processes"]))
PY
)"
ls_r_rc=$?
set -e
[ "$ls_r_rc" -eq 0 ] || fail_infra "reference lock status --json schema invalid (rc=$ls_r_rc)"

capture_cand ls_c lock status --json || fail_parity "candidate lock status --json failed"
set +e
cand_ext_count="$(/usr/bin/python3 -B - "$ls_c" <<'PY'
import json, sys
try:
    obj = json.loads(sys.argv[1])
except Exception as exc:
    print(f"FAIL [CAND]: lock status --json malformed: {exc}", file=sys.stderr)
    sys.exit(1)
if not isinstance(obj, dict) or not all(k in obj for k in ("state", "processes", "seats")):
    print(f"FAIL [CAND]: lock status --json missing required keys: {obj!r}", file=sys.stderr)
    sys.exit(1)
if obj["state"] != "free":
    print(f"FAIL [CAND]: lock status not free: {obj['state']!r}", file=sys.stderr)
    sys.exit(1)
if not (isinstance(obj["processes"], list) and all(isinstance(x, dict) for x in obj["processes"])):
    print(f"FAIL [CAND]: lock status 'processes' must be array of objects: {obj['processes']!r}", file=sys.stderr)
    sys.exit(1)
if not (isinstance(obj["seats"], list) and all(isinstance(x, dict) for x in obj["seats"])):
    print(f"FAIL [CAND]: lock status 'seats' must be array of objects: {obj['seats']!r}", file=sys.stderr)
    sys.exit(1)
print(len(obj["processes"]))
PY
)"
ls_c_rc=$?
set -e
[ "$ls_c_rc" -eq 0 ] || fail_parity "candidate lock status --json validation failed (rc=$ls_c_rc)"
if [ "$cand_ext_count" -gt "$ref_ext_count" ]; then
    host_external_count="$cand_ext_count"
else
    host_external_count="$ref_ext_count"
fi

capture_ref lst_r lock status  || fail_infra "reference lock status failed"
capture_cand lst_c lock status || fail_parity "candidate lock status failed"
printf '%s\n' "$lst_r" | grep -q '^build lock: free$' || fail_infra "ref lock status text: $lst_r"
printf '%s\n' "$lst_c" | grep -q '^build lock: free$' || fail_parity "lock status text: $lst_c"

set +e
run_ref_quiet lock missing-sep; rc_r=$?
run_cand_quiet lock missing-sep; rc_c=$?
set -e
[ "$rc_r" -eq 1 ] || fail_infra "reference lock missing -- unexpected exit=$rc_r"
[ "$rc_c" -eq 1 ] || fail_parity "lock missing -- exit: cand=$rc_c ref=$rc_r"

if [ "$host_external_count" -eq 0 ]; then
    set +e
    /usr/bin/python3 -B - "$CAND_BIN" "$REF_BIN" "$ROOT_CAND" "$ROOT_REF" "$CHILD_TMP" <<'PY'
import os, subprocess, sys
cbin, rbin, rcand, rref, ctmp = sys.argv[1:6]
def mk_env(root, is_cand):
    e = {k: v for k, v in os.environ.items() if not k.startswith("EYEBUILD_") and not k.startswith("XBB_")}
    e.update(EYEBUILD_ROOT=root, EYEBUILD_DOCTOR_SKIP_LAUNCHCTL="1", TMPDIR=ctmp)
    if is_cand:
        e.update(XBB_GOVERNOR="0", XBB_CAS="0")
    return e
try:
    pr = subprocess.run([rbin, "lock", "golden-lk", "--", "/bin/echo", "ok-lock"], env=mk_env(rref, False),
                        capture_output=True, text=True, timeout=15)
    pr42 = subprocess.run([rbin, "lock", "golden-lk-42", "--", "/bin/sh", "-c", "exit 42"], env=mk_env(rref, False),
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
except subprocess.TimeoutExpired:
    print("INCOMPLETE: reference live lock timed out", file=sys.stderr)
    sys.exit(4)
if pr.returncode != 0 or pr42.returncode != 42:
    print(f"INCOMPLETE: reference live lock failed rc=({pr.returncode},{pr42.returncode})", file=sys.stderr)
    sys.exit(4)
pc = subprocess.run([cbin, "lock", "golden-lk", "--", "/bin/echo", "ok-lock"], env=mk_env(rcand, True),
                    capture_output=True, text=True, timeout=15)
if pc.returncode != 0 or pc.stdout != pr.stdout:
    print(f"FAIL: lock echo mismatch cand=({pc.returncode},{pc.stdout!r}) ref=({pr.returncode},{pr.stdout!r})", file=sys.stderr)
    sys.exit(1)
pc42 = subprocess.run([cbin, "lock", "golden-lk-42", "--", "/bin/sh", "-c", "exit 42"], env=mk_env(rcand, True),
                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
if pc42.returncode != 42:
    print(f"FAIL: lock exit 42 mismatch cand={pc42.returncode} ref={pr42.returncode}", file=sys.stderr)
    sys.exit(1)
PY
    lk_rc=$?
    set -e
    [ "$lk_rc" -eq 4 ] && fail_infra "reference binary failed/timed out in live lock parity"
    [ "$lk_rc" -eq 0 ] || fail_parity "live lock parity failed (rc=$lk_rc)"
    echo "  PASS (lock status & bounded live unnested lock parity)"
else
    if [ "$ALLOW_BUSY_HOST" -eq 0 ]; then
        fail_busy_host "$host_external_count external host build process(es) active; cannot run strict live lock parity test (pass --allow-busy-host for non-qualifying diagnostic run)"
    fi
    BUSY_HOST="true"
    QUALIFIES_CUTOVER="false"
    echo "  DIAG-BUSY-HOST: skipped unnested live lock wait ($host_external_count active host build(s); qualifies_cutover: false)"
fi

CURRENT_STEP="step11_xcode_check_pin"
echo "==> 11. xcode-check & xcode-pin"
WD_CAND="$TMP_ROOT/wd-cand"
WD_REF="$TMP_ROOT/wd-ref"
# The fake tool changes its answer through an environment variable that is
# not an Xcode input. Give each settings scenario its own project cache key.
for checkout in "$WD_CAND" "$WD_REF" "$WD_CAND-fail" "$WD_REF-fail"; do
    cp -R "$REPO_DIR/Fixtures/WeatherDesk" "$checkout"
done

set +e
capture_ref_env chk_fail_r "PATH=$FAKE_BIN:$PATH"$'\x1f'"FAKE_XCODE_CHECK_MODE=fail" xcode-check "$WD_REF-fail/WeatherDesk.xcodeproj" WeatherDesk; rc_r=$?
capture_cand_env chk_fail_c "PATH=$FAKE_BIN:$PATH"$'\x1f'"FAKE_XCODE_CHECK_MODE=fail" xcode-check "$WD_CAND-fail/WeatherDesk.xcodeproj" WeatherDesk; rc_c=$?
set -e
[ "$rc_r" -eq 3 ] || fail_infra "reference xcode-check fail unexpected exit=$rc_r"
[ "$rc_c" -eq 3 ] || fail_parity "xcode-check fail exit must be 3: cand=$rc_c ref=$rc_r"
assert_eq "xcode-check fail text" "$(printf '%s' "$chk_fail_c" | norm "$ROOT_CAND")" "$(printf '%s' "$chk_fail_r" | norm "$ROOT_REF")"

capture_ref_env chk_ok_r "PATH=$FAKE_BIN:$PATH"$'\x1f'"FAKE_XCODE_CHECK_MODE=ok"$'\x1f'"FAKE_XCODE_OK_BASE=$ROOT_REF/WeatherDesk" xcode-check "$WD_REF/WeatherDesk.xcodeproj" WeatherDesk --json || fail_infra "reference xcode-check ok failed"
capture_cand_env chk_ok_c "PATH=$FAKE_BIN:$PATH"$'\x1f'"FAKE_XCODE_CHECK_MODE=ok"$'\x1f'"FAKE_XCODE_OK_BASE=$ROOT_CAND/WeatherDesk" xcode-check "$WD_CAND/WeatherDesk.xcodeproj" WeatherDesk --json || fail_parity "candidate xcode-check ok failed"
/usr/bin/python3 -B - "$chk_ok_c" "$chk_ok_r" <<'PY' || fail_parity "xcode-check ok json mismatch"
import json, sys
c, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
if not (c.get("ok") is True and r.get("ok") is True):
    print(f"FAIL: xcode-check ok mismatch cand={c} ref={r}", file=sys.stderr)
    sys.exit(1)
for k in ("scheme", "symroot", "objroot", "sharedPrecompsDir", "problems", "ok"):
    if k not in c or k not in r:
        print(f"FAIL: xcode-check json missing {k}", file=sys.stderr)
        sys.exit(1)
PY

capture_ref pin_r xcode-pin "$WD_REF/WeatherDesk.xcodeproj"  || fail_infra "reference xcode-pin failed"
capture_cand pin_c xcode-pin "$WD_CAND/WeatherDesk.xcodeproj" || fail_parity "candidate xcode-pin failed"
printf '%s\n' "$pin_r" | grep -q '^pinned ' || fail_infra "ref xcode-pin output: $pin_r"
printf '%s\n' "$pin_c" | grep -q '^pinned ' || fail_parity "xcode-pin output: $pin_c"
/usr/bin/python3 -B - "$WD_CAND" "$WD_REF" <<'PY' || fail_parity "xcode-pin xcsettings mismatch"
import os, plistlib, sys
user = os.environ.get("USER") or os.getlogin()
for d in sys.argv[1:]:
    p = os.path.join(d, "WeatherDesk.xcodeproj/project.xcworkspace/xcuserdata", f"{user}.xcuserdatad/WorkspaceSettings.xcsettings")
    if not os.path.isfile(p):
        print(f"FAIL: missing xcsettings at {p}", file=sys.stderr)
        sys.exit(1)
    pl = plistlib.loads(open(p, "rb").read())
    if pl.get("BuildLocationStyle") != "CustomLocation" or pl.get("CustomBuildLocationType") != "Absolute" or pl.get("DerivedDataLocationStyle") != "AbsolutePath":
        print(f"FAIL: unexpected xcsettings keys in {p}: {pl}", file=sys.stderr)
        sys.exit(1)
PY
echo "  PASS (xcode-check & xcode-pin parity)"

CURRENT_STEP="step12_observability_doctor"
echo "==> 12. status / last / history / insights / thrash hint / doctor --fix"
thrash_err_c=""
thrash_err_r=""
for n in 1 2 3; do
    set +e
    capture_ref_err thrash_err_r -p ObsProj run diag -- /bin/sh -c 'echo "Foo.swift:10:5: warning: unused variable [-Wunused-variable]"; echo "Foo.swift:12:1: error: cannot find foo in scope"; exit 1'; rc_r=$?
    capture_cand_err thrash_err_c -p ObsProj run diag -- /bin/sh -c 'echo "Foo.swift:10:5: warning: unused variable [-Wunused-variable]"; echo "Foo.swift:12:1: error: cannot find foo in scope"; exit 1'; rc_c=$?
    set -e
    [ "$rc_r" -eq 1 ] || fail_infra "reference thrash run $n exited $rc_r (expected 1)"
    [ "$rc_c" -eq 1 ] || fail_parity "candidate thrash run $n exited $rc_c (expected 1, ref=$rc_r)"
done
printf '%s\n' "$thrash_err_r" | grep -q 'eyebuild: same failure 3x in ' || fail_infra "reference missing thrash hint: $thrash_err_r"
printf '%s\n' "$thrash_err_c" | grep -q 'eyebuild: same failure 3x in ' || fail_parity "candidate missing thrash hint: $thrash_err_c"
assert_eq "thrash hint stderr" "$(printf '%s' "$thrash_err_c" | norm "$ROOT_CAND")" "$(printf '%s' "$thrash_err_r" | norm "$ROOT_REF")"

capture_ref st_jr status --json  || fail_infra "reference status --json failed"
capture_cand st_jc status --json || fail_parity "candidate status --json failed"
/usr/bin/python3 -B - "$st_jc" "$st_jr" <<'PY' || fail_parity "status json schema mismatch"
import json, sys
c, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
req = {"root", "volumeMounted", "freeGB", "lockState", "waiters", "externalBuilds", "launchAgentLoaded", "thrashAlerts", "seats"}
if not (req <= set(c.keys()) and req <= set(r.keys())):
    print(f"FAIL: status json missing keys: cand={req - set(c.keys())}", file=sys.stderr)
    sys.exit(1)
if not (c["lockState"] == r["lockState"] == "free"):
    print(f"FAIL: status lockState mismatch cand={c['lockState']} ref={r['lockState']}", file=sys.stderr)
    sys.exit(1)
PY
capture_cand st_tc status || fail_parity "candidate status text failed"
printf '%s\n' "$st_tc" | grep -q '^build lock:' || fail_parity "status text missing build lock line"

capture_ref last_jr -p ObsProj last diag --json  || fail_infra "reference last --json failed"
capture_cand last_jc -p ObsProj last diag --json || fail_parity "candidate last --json failed"
/usr/bin/python3 -B - "$last_jc" "$last_jr" <<'PY' || fail_parity "last json mismatch"
import json, sys
c, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
if not (c["run"]["project"] == r["run"]["project"] == "ObsProj"
        and c["run"]["exitCode"] == r["run"]["exitCode"] == 1
        and c["run"]["warnings"] == r["run"]["warnings"]
        and c["run"]["errors"] == r["run"]["errors"]):
    print(f"FAIL: last json mismatch cand={c['run']} ref={r['run']}", file=sys.stderr)
    sys.exit(1)
PY
for mode_flag in "--errors" "--warnings" "--log 5"; do
    # shellcheck disable=SC2086
    capture_ref lr -p ObsProj last diag $mode_flag  || fail_infra "reference last $mode_flag failed"
    # shellcheck disable=SC2086
    capture_cand lc -p ObsProj last diag $mode_flag || fail_parity "candidate last $mode_flag failed"
    assert_eq "last $mode_flag" "$lc" "$lr"
done

capture_ref_norm hist_tr -p ObsProj history -n 5  || fail_infra "reference history failed"
capture_cand_norm hist_tc -p ObsProj history -n 5 || fail_parity "candidate history failed"
assert_eq "history text" "$hist_tc" "$hist_tr"

capture_ref_norm ins_tr -p ObsProj insights --days 14  || fail_infra "reference insights failed"
capture_cand_norm ins_tc -p ObsProj insights --days 14 || fail_parity "candidate insights failed"
assert_eq "insights text" "$ins_tc" "$ins_tr"

mkdir -p "$ROOT_CAND/.locks" "$ROOT_REF/.locks"
: > "$ROOT_CAND/.locks/xcodebuild-deadbeef00000000.lock"
: > "$ROOT_REF/.locks/xcodebuild-deadbeef00000000.lock"
set +e
capture_ref doc_jr doctor --fix --json; rc_r=$?
capture_cand doc_jc doctor --fix --json; rc_c=$?
set -e
[ "$rc_r" -eq 124 ] && fail_infra "reference doctor --fix timed out"
[ "$rc_c" -eq "$rc_r" ] || fail_parity "doctor --fix exit code mismatch: cand=$rc_c ref=$rc_r"
[ ! -e "$ROOT_REF/.locks/xcodebuild-deadbeef00000000.lock" ] || fail_infra "reference doctor --fix did not remove stale hash lock"
[ ! -e "$ROOT_CAND/.locks/xcodebuild-deadbeef00000000.lock" ] || fail_parity "candidate doctor --fix did not remove stale hash lock"
/usr/bin/python3 -B - "$doc_jc" "$doc_jr" <<'PY' || fail_parity "doctor --fix json mismatch"
import json, sys
c, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
req_ids = {"volume_mount", "launch_agent", "stale_hash_locks", "unmanaged_dirs", "source_build_leaks", "dead_xcode_pins", "legacy_go_caches"}
c_ids = {x["id"] for x in c["checks"]}
r_ids = {x["id"] for x in r["checks"]}
if not (req_ids <= c_ids and req_ids <= r_ids):
    print(f"FAIL: doctor checks missing: {req_ids - c_ids}", file=sys.stderr)
    sys.exit(1)
c_stale = next(x for x in c["checks"] if x["id"] == "stale_hash_locks")
if not c_stale.get("fixed"):
    print(f"FAIL: doctor --fix stale_hash_locks not marked fixed: {c_stale}", file=sys.stderr)
    sys.exit(1)
PY
echo "  PASS (status, last, history, insights, thrash hint, doctor --fix parity)"

CURRENT_STEP="step13_bidirectional_interlock"
echo "==> 13. Bidirectional flock interop (strict wait-line, readiness, bounded outer deadlines) + nested reuse"
# H5/M6: Run Step 13 asynchronously with 50ms interruptible waits + background stderr drain threads
# so outer SIGTERM/SIGINT interrupts blocked waits within <=50ms and cleans up BOTH helper groups!
set +e
/usr/bin/python3 -B - "$CAND_BIN" "$REF_BIN" "$ROOT_INTEROP" "$CHILD_TMP" "$ACTIVE_PGIDS_DIR" "$SUPERVISOR_INFRA_FILE" <<'PY' &
import os, re, signal, subprocess, sys, threading, time
cand_bin, ref_bin, root, ctmp, active_dir, infra_sentinel = sys.argv[1:7]
stop_sig = [0]
def _on_sig(signum, _frame):
    if stop_sig[0] == 0:
        stop_sig[0] = signum
signal.signal(signal.SIGTERM, _on_sig)
signal.signal(signal.SIGINT, _on_sig)
wait_re = re.compile(r"^eyebuild: waiting for lock .+ held by [0-9]+ \| .+ \| [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}$")

class InterruptedBySignal(Exception):
    def __init__(self, sig):
        self.sig = sig

def record_infra(msg):
    print(f"INCOMPLETE [step13]: {msg}", file=sys.stderr)
    try:
        with open(infra_sentinel, "w") as sf:
            sf.write(msg + "\n")
    except OSError:
        pass

def clean_env(is_cand):
    e = {k: v for k, v in os.environ.items() if not k.startswith("EYEBUILD_") and not k.startswith("XBB_")}
    e.update(EYEBUILD_ROOT=root, EYEBUILD_QUIET="1", TMPDIR=ctmp)
    if is_cand:
        e.update(XBB_GOVERNOR="0", XBB_CAS="0")
    return e

def norm_wait(line):
    line = re.sub(r"held by [0-9]+ \|", "held by <PID> |", line)
    line = re.sub(r"\| [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}$", "| <DATE>", line)
    return line

def pg_alive(pg):
    try: os.killpg(pg, 0); return True
    except ProcessLookupError: return False
    except PermissionError: return True

def register_pgid(pg):
    marker = os.path.join(active_dir, str(pg))
    tmp_m = os.path.join(active_dir, f".tmp.{pg}.{os.getpid()}")
    fd = os.open(tmp_m, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "w") as mf:
            mf.write(f"{pg}\n")
        os.replace(tmp_m, marker)
    except Exception:
        try: os.unlink(tmp_m)
        except OSError: pass
        raise
    return marker

def cleanup_pg(proc, marker_path=None):
    if proc is None:
        return
    pg = proc.pid
    if proc.poll() is None or pg_alive(pg):
        try: os.killpg(pg, signal.SIGTERM)
        except OSError: pass
        end = time.monotonic() + 1.0
        while time.monotonic() < end and (proc.poll() is None or pg_alive(pg)):
            time.sleep(0.025)
        if proc.poll() is None or pg_alive(pg):
            try: os.killpg(pg, signal.SIGKILL)
            except OSError: pass
            kend = time.monotonic() + 0.3
            while time.monotonic() < kend and (proc.poll() is None or pg_alive(pg)):
                time.sleep(0.02)
    try: proc.wait(timeout=2)
    except Exception: pass
    if marker_path and not pg_alive(pg):
        try: os.unlink(marker_path)
        except OSError: pass

def start_drain(stream):
    chunks = []
    def _reader():
        try:
            data = stream.read()
            if data:
                chunks.append(data)
        except Exception:
            pass
    t = threading.Thread(target=_reader, daemon=True)
    t.start()
    return t, chunks

def join_interruptible(thread, timeout_s):
    end = time.monotonic() + timeout_s
    while thread.is_alive():
        if stop_sig[0] != 0:
            raise InterruptedBySignal(stop_sig[0])
        rem = end - time.monotonic()
        if rem <= 0:
            return False
        thread.join(timeout=min(0.05, rem))
    return True

def wait_interruptible(proc, timeout_s):
    state = {"rc": None, "done_ns": None}
    def _wait_observer():
        rc_val = proc.wait()
        state["done_ns"] = time.monotonic_ns()
        state["rc"] = rc_val
    wt = threading.Thread(target=_wait_observer, daemon=True)
    wt.start()
    if not join_interruptible(wt, timeout_s):
        raise subprocess.TimeoutExpired(proc.args, timeout_s)
    return state["rc"], state["done_ns"]

def run_interlock(label, hbin, h_is_cand, wbin, w_is_cand, seat_args, owner_name):
    h_err = 1 if h_is_cand else 4
    w_err = 1 if w_is_cand else 4
    owner_path = os.path.join(root, ".locks", owner_name)
    if os.path.exists(owner_path):
        os.unlink(owner_path)
    holder = None
    h_marker = None
    waiter_proc = None
    w_marker = None
    w_thread = None
    w_chunks = []
    try:
        holder = subprocess.Popen(
            [hbin, *seat_args, "-p", "InteropA", "run", "hold", "--", "/bin/sleep", "1.2"],
            env=clean_env(h_is_cand), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        h_marker = register_pgid(holder.pid)
        if stop_sig[0] != 0:
            raise InterruptedBySignal(stop_sig[0])
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline and not os.path.isfile(owner_path):
            if stop_sig[0] != 0:
                raise InterruptedBySignal(stop_sig[0])
            if holder.poll() is not None:
                print(f"FAIL [{label}]: holder exited prematurely ({holder.returncode})", file=sys.stderr)
                sys.exit(h_err)
            time.sleep(0.02)
        if not os.path.isfile(owner_path):
            print(f"FAIL [{label}]: holder never wrote {owner_path}", file=sys.stderr)
            sys.exit(h_err)
        t0_ns = time.monotonic_ns()
        waiter_proc = subprocess.Popen(
            [wbin, *seat_args, "-p", "InteropB", "run", "wait", "--", "/usr/bin/true"],
            env=clean_env(w_is_cand), stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
            start_new_session=True,
        )
        w_marker = register_pgid(waiter_proc.pid)
        w_thread, w_chunks = start_drain(waiter_proc.stderr)
        if stop_sig[0] != 0:
            raise InterruptedBySignal(stop_sig[0])
        try:
            w_rc, w_done_ns = wait_interruptible(waiter_proc, 15.0)
        except subprocess.TimeoutExpired:
            # H5/M6: Do NOT blame CAND waiter when REF holder is stuck after readiness!
            try:
                h_rc_chk, _ = wait_interruptible(holder, 5.0)
            except subprocess.TimeoutExpired:
                h_rc_chk = None
            if h_rc_chk is None or h_rc_chk != 0:
                print(f"FAIL [{label}]: waiter timed out because holder remained stuck/failed (holder_rc={h_rc_chk})", file=sys.stderr)
                sys.exit(h_err)
            print(f"FAIL [{label}]: waiter timed out (>15s) after holder released lock cleanly (holder_rc=0)", file=sys.stderr)
            sys.exit(w_err)
        elapsed_ms = int((w_done_ns - t0_ns) / 1_000_000)
        if w_thread is not None:
            join_interruptible(w_thread, 2.0)
        w_stderr = "".join(w_chunks)
        if w_rc != 0:
            print(f"FAIL [{label}]: waiter exited {w_rc}: {w_stderr}", file=sys.stderr)
            sys.exit(w_err)
        try:
            h_rc, _ = wait_interruptible(holder, 15.0)
        except subprocess.TimeoutExpired:
            print(f"FAIL [{label}]: holder timed out (>15s) at holder.wait", file=sys.stderr)
            sys.exit(h_err)
        if h_rc != 0:
            print(f"FAIL [{label}]: holder exited {h_rc}", file=sys.stderr)
            sys.exit(h_err)
        print(f"  {label}: waited {elapsed_ms}ms")
        if elapsed_ms < 650:
            print(f"FAIL [{label}]: waiter did not block ({elapsed_ms}ms)", file=sys.stderr)
            sys.exit(1)
        wlines = [ln.strip() for ln in w_stderr.splitlines() if "waiting for lock" in ln]
        if not wlines or not wait_re.match(wlines[0]):
            print(f"FAIL [{label}]: invalid wait line stderr={w_stderr!r}", file=sys.stderr)
            sys.exit(w_err)
        return norm_wait(wlines[0])
    except InterruptedBySignal as exc:
        sys.exit(128 + exc.sig)
    except OSError as exc:
        record_infra(f"{label} PGID registration/spawn failed: {exc}")
        sys.exit(125)
    finally:
        cleanup_pg(waiter_proc, w_marker)
        cleanup_pg(holder, h_marker)
        if waiter_proc is not None and waiter_proc.stderr is not None:
            try: waiter_proc.stderr.close()
            except OSError: pass

w_rc = run_interlock("ref -> cand (global)", ref_bin, False, cand_bin, True, [], "global-build.lock.owner")
w_cr = run_interlock("cand -> ref (global)", cand_bin, True, ref_bin, False, [], "global-build.lock.owner")
if w_rc != w_cr:
    print(f"FAIL: normalized global wait-line mismatch:\n  cand={w_rc}\n  ref ={w_cr}", file=sys.stderr)
    sys.exit(1)

ws_rc = run_interlock("ref -> cand (seat interopseat)", ref_bin, False, cand_bin, True, ["--seat", "interopseat"], "seat-interopseat.lock.owner")
ws_cr = run_interlock("cand -> ref (seat interopseat)", cand_bin, True, ref_bin, False, ["--seat", "interopseat"], "seat-interopseat.lock.owner")
if ws_rc != ws_cr:
    print(f"FAIL: normalized seat wait-line mismatch:\n  cand={ws_rc}\n  ref ={ws_cr}", file=sys.stderr)
    sys.exit(1)

for label, outer, o_cand, inner in [
    ("nested ref -> cand", ref_bin, False, cand_bin),
    ("nested cand -> ref", cand_bin, True, ref_bin),
]:
    t0_ns = time.monotonic_ns()
    n_proc = None
    n_marker = None
    try:
        n_proc = subprocess.Popen(
            [outer, "-p", "NestOuter", "run", "outer", "--", inner, "-p", "NestInner", "run", "inner", "--", "/usr/bin/true"],
            env=clean_env(o_cand), stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
            start_new_session=True,
        )
        n_marker = register_pgid(n_proc.pid)
        nt, n_chunks = start_drain(n_proc.stderr)
        rc, n_done_ns = wait_interruptible(n_proc, 10.0)
        join_interruptible(nt, 2.0)
        dt = int((n_done_ns - t0_ns) / 1_000_000)
        if rc != 0:
            print(f"FAIL: {label} exited {rc}: {''.join(n_chunks)}", file=sys.stderr)
            sys.exit(1)
        print(f"  {label}: {dt}ms")
    except InterruptedBySignal as exc:
        sys.exit(128 + exc.sig)
    except subprocess.TimeoutExpired:
        print(f"FAIL: {label} timed out (>10s)", file=sys.stderr)
        sys.exit(1)
    except OSError as exc:
        record_infra(f"{label} PGID registration/spawn failed: {exc}")
        sys.exit(125)
    finally:
        cleanup_pg(n_proc, n_marker)
        if n_proc is not None and n_proc.stderr is not None:
            try: n_proc.stderr.close()
            except OSError: pass
PY
ACTIVE_SUPERVISOR_PID=$!
interop_rc=0
wait "$ACTIVE_SUPERVISOR_PID" || interop_rc=$?
ACTIVE_SUPERVISOR_PID=""
set -e
if [ -f "$SUPERVISOR_INFRA_FILE" ] || [ "$interop_rc" -eq 125 ] || [ "$interop_rc" -eq 4 ]; then
    fail_infra "reference or supervisor infrastructure failure during bidirectional flock interop (rc=$interop_rc)"
fi
[ "$interop_rc" -eq 0 ] || fail_parity "bidirectional flock interop failed (rc=$interop_rc)"
echo "  PASS (bidirectional flock, normalized wait-line & bounded nested-lock reuse)"

CURRENT_STEP="step14_dir_latency"
echo "==> 14. dir startup latency gate: 100x interleaved cand vs ref dir (strict cutover target p50 < 15ms)"
set +e
/usr/bin/python3 -B - "$CAND_BIN" "$REF_BIN" "$ROOT_CAND" "$ROOT_REF" "$ALLOW_BUSY_HOST" "$CHILD_TMP" "$MAX_LOADAVG_1M" <<'PY'
import os, signal, statistics, sys, time
max_loadavg_1m = float(sys.argv[7])
cand_bin, ref_bin, root_cand, root_ref, allow_busy, ctmp = (
    sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5] == "1", sys.argv[6]
)
base = {k: v for k, v in os.environ.items() if not k.startswith("EYEBUILD_") and not k.startswith("XBB_")}
env_c = dict(base, EYEBUILD_ROOT=root_cand, TMPDIR=ctmp, XBB_GOVERNOR="0", XBB_CAS="0")
env_r = dict(base, EYEBUILD_ROOT=root_ref, TMPDIR=ctmp)
devnull = os.open(os.devnull, os.O_RDWR)
fa = [(os.POSIX_SPAWN_DUP2, devnull, 1), (os.POSIX_SPAWN_DUP2, devnull, 2)]
argv_c = [cand_bin, "-p", "LatencyProj", "dir", "bench"]
argv_r = [ref_bin, "-p", "LatencyProj", "dir", "bench"]

def bounded_reap_after_kill(pid, limit_s=2.0):
    end = time.monotonic() + limit_s
    while time.monotonic() < end:
        try:
            wpid, _ = os.waitpid(pid, os.WNOHANG)
            if wpid == pid:
                return
        except ChildProcessError:
            return
        time.sleep(0.01)

def run_once(role, binary, argv, env):
    # Exit 4 for reference failures/timeouts (infra_error), exit 1 for candidate failures/timeouts (latency_fail).
    err_rc = 4 if role == "ref" else 1
    t0 = time.perf_counter()
    try:
        pid = os.posix_spawn(binary, argv, env, file_actions=fa)
    except OSError as exc:
        print(f"FAIL: {role} spawn failed ({binary}): {exc}", file=sys.stderr)
        sys.exit(err_rc)
    deadline = time.monotonic() + 15.0
    while True:
        wpid, st = os.waitpid(pid, os.WNOHANG)
        if wpid == pid:
            break
        if time.monotonic() >= deadline:
            try: os.kill(pid, signal.SIGKILL)
            except OSError: pass
            bounded_reap_after_kill(pid, 2.0)
            print(f"FAIL: {role} ({binary}) dir timed out (>15s)", file=sys.stderr)
            sys.exit(err_rc)
        time.sleep(0.0002)
    dt = (time.perf_counter() - t0) * 1000.0
    if st != 0:
        print(f"FAIL: {role} ({binary}) dir failed with wait status {st}", file=sys.stderr)
        sys.exit(err_rc)
    return dt

try:
    run_once("ref", ref_bin, argv_r, env_r)
    run_once("cand", cand_bin, argv_c, env_c)
    cand_s, ref_s = [], []
    load_start = os.getloadavg()[0]
    for i in range(100):
        if i % 2 == 0:
            cand_s.append(run_once("cand", cand_bin, argv_c, env_c))
            ref_s.append(run_once("ref", ref_bin, argv_r, env_r))
        else:
            ref_s.append(run_once("ref", ref_bin, argv_r, env_r))
            cand_s.append(run_once("cand", cand_bin, argv_c, env_c))
    load_end = os.getloadavg()[0]
finally:
    os.close(devnull)

cand_s.sort()
ref_s.sort()
c_p50, c_p95, c_p99 = statistics.median(cand_s), cand_s[95], cand_s[99]
r_p50, r_p95, r_p99 = statistics.median(ref_s), ref_s[95], ref_s[99]
load_max = max(load_start, load_end)
print(f"  cand 100 runs: p50={c_p50:.2f}ms  p95={c_p95:.2f}ms  p99={c_p99:.2f}ms")
print(f"  ref  100 runs: p50={r_p50:.2f}ms  p95={r_p95:.2f}ms  p99={r_p99:.2f}ms  (loadavg_1m={load_max:.2f})")

if load_max < max_loadavg_1m:
    if c_p50 >= 15.0:
        print(f"FAIL: dir p50 {c_p50:.2f}ms >= strict 15.0ms gate", file=sys.stderr)
        sys.exit(1)
    print("  PASS (idle-host dir p50 < 15ms)")
    sys.exit(0)

if not allow_busy:
    print(f"INCOMPLETE: host busy (loadavg_1m={load_max:.2f} >= {max_loadavg_1m}); strict <15ms cutover gate requires idle host (pass --allow-busy-host for diagnostic run)", file=sys.stderr)
    sys.exit(2)

limit = max(15.0, r_p50 * 1.15)
if c_p50 > limit:
    print(f"FAIL: dir p50 {c_p50:.2f}ms regressed vs ref {r_p50:.2f}ms (limit {limit:.2f}ms)", file=sys.stderr)
    sys.exit(1)
print(f"  DIAG-BUSY-HOST (loadavg_1m={load_max:.2f} >= {max_loadavg_1m}; cand p50={c_p50:.2f}ms within 1.15x ref {r_p50:.2f}ms; qualifies_cutover: false)")
sys.exit(3)
PY
lat_rc=$?
set -e

if [ "$lat_rc" -eq 0 ]; then
    :
elif [ "$lat_rc" -eq 2 ]; then
    fail_busy_host "host loadavg_1m >= $MAX_LOADAVG_1M during dir latency gate"
elif [ "$lat_rc" -eq 3 ] && [ "$ALLOW_BUSY_HOST" -eq 1 ]; then
    BUSY_HOST="true"
    QUALIFIES_CUTOVER="false"
elif [ "$lat_rc" -eq 4 ]; then
    fail_infra "reference binary failed or timed out during latency probe"
elif [ "$lat_rc" -eq 1 ]; then
    QUALIFIES_CUTOVER="false"
    FAILURE_KIND="latency_fail"
    FAILED_STEP="$CURRENT_STEP"
    echo "FAIL: latency gate failed (rc=1)" >&2
    exit 1
else
    fail_infra "latency probe exited unexpectedly with rc=$lat_rc"
fi

# H5/M6: Publish receipt explicitly BEFORE printing the final PASSED banner (exit 2 on publication error).
if [ "$QUALIFIES_CUTOVER" = "true" ]; then
    write_receipt "true" 0 "pass" "" || exit 2
    echo "==> ALL HOST GOLDEN PARITY CHECKS PASSED (QUALIFIES FOR CUTOVER)"
else
    write_receipt "true" 0 "diag_busy_pass" "" || exit 2
    echo "==> DIAGNOSTIC HOST GOLDEN CHECKS PASSED (NON-QUALIFYING)"
fi
exit 0
