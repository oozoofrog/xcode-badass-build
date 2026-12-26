#!/bin/bash
# Golden parity, contract, interlock & latency check for candidate eyebuild vs reference eyebuild.
# Implements architecture-and-roadmap.md §3.1 and §5.5 Done 2 on a temporary EYEBUILD_ROOT.
#
# Usage: bash Scripts/host-golden.sh <candidate-eyebuild> <reference-eyebuild>
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd -P)"
CAND_BIN="${1:?usage: host-golden.sh <candidate-eyebuild> <reference-eyebuild>}"
REF_BIN="${2:?usage: host-golden.sh <candidate-eyebuild> <reference-eyebuild>}"

[ -x "$CAND_BIN" ] || { echo "FAIL: candidate not executable: $CAND_BIN" >&2; exit 1; }
[ -x "$REF_BIN" ]  || { echo "FAIL: reference not executable: $REF_BIN" >&2; exit 1; }

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/xbb-host-golden.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

ROOT_CAND="$TMP_ROOT/root-cand"
ROOT_REF="$TMP_ROOT/root-ref"
ROOT_INTEROP="$TMP_ROOT/root-interop"
FAKE_BIN="$TMP_ROOT/fake-bin"
mkdir -p "$ROOT_CAND" "$ROOT_REF" "$ROOT_INTEROP" "$FAKE_BIN"

# Normalize root paths when comparing stdout/stderr across isolated roots.
norm() {
    local root="$1"
    /usr/bin/python3 -B -c '
import os, re, sys
root = sys.argv[1]
real = os.path.realpath(root)
text = sys.stdin.read()
for p in sorted({root, real}, key=len, reverse=True):
    text = text.replace(p, "<ROOT>")
text = re.sub(r"Results-\d{8}-\d{6}(?:-\d+)?\.xcresult", "Results-<TS>.xcresult", text)
sys.stdout.write(text)
' "$root"
}

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

assert_eq() {
    local label="$1" a="$2" b="$3"
    if [ "$a" != "$b" ]; then
        echo "FAIL [$label]: mismatch" >&2
        echo "  CAND: $a" >&2
        echo "  REF:  $b" >&2
        exit 1
    fi
}

# Create deterministic fake xcodebuild & swift shims for argv and xcode-check parity.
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

# Helper environment baseline (pure wrapper parity mode: governor & CAS off, skip launchctl)
run_cand() {
    EYEBUILD_ROOT="$ROOT_CAND" EYEBUILD_DOCTOR_SKIP_LAUNCHCTL=1 XBB_GOVERNOR=0 XBB_CAS=0 "$CAND_BIN" "$@"
}
run_ref() {
    EYEBUILD_ROOT="$ROOT_REF" EYEBUILD_DOCTOR_SKIP_LAUNCHCTL=1 "$REF_BIN" "$@"
}

echo "==> 1. help / -h / --help / no-args & unknown command (exit 2)"
for flag in "help" "-h" "--help"; do
    out_c="$(run_cand "$flag")"
    out_r="$(run_ref "$flag")"
    [ -n "$out_c" ] && [ -n "$out_r" ] || fail "empty usage for $flag"
done
out_c="$(run_cand)"
out_r="$(run_ref)"
[ -n "$out_c" ] && [ -n "$out_r" ] || fail "empty usage for no-args"

set +e
err_c="$(run_cand no-such-subcommand 2>&1 >/dev/null)"; rc_c=$?
err_r="$(run_ref no-such-subcommand 2>&1 >/dev/null)"; rc_r=$?
set -e
[ "$rc_c" -eq 2 ] && [ "$rc_r" -eq 2 ] || fail "unknown command exit: cand=$rc_c ref=$rc_r"
[ -n "$err_c" ] && [ -n "$err_r" ] || fail "unknown command must print usage on stderr"
echo "  PASS (help & unknown command exit=2)"

echo "==> 2. dir <purpose>, marker, reserved 'xcode', invalid name, unmarked adoption refusal"
p_c="$(run_cand -p GoldenProj dir alpha)"
p_r="$(run_ref -p GoldenProj dir alpha)"
assert_eq "dir path" "$(printf '%s' "$p_c" | norm "$ROOT_CAND")" "$(printf '%s' "$p_r" | norm "$ROOT_REF")"
[ -f "$p_c/.eyebuild" ] && [ -f "$p_r/.eyebuild" ] || fail "missing .eyebuild marker"

for bad in "xcode" "bad/name" "../escape"; do
    set +e
    run_cand -p GoldenProj dir "$bad" >/dev/null 2>&1; rc_c=$?
    run_ref -p GoldenProj dir "$bad" >/dev/null 2>&1; rc_r=$?
    set -e
    [ "$rc_c" -eq 1 ] && [ "$rc_r" -eq 1 ] || fail "invalid dir '$bad' exit: cand=$rc_c ref=$rc_r"
done

mkdir -p "$ROOT_CAND/GoldenProj/unmarked" "$ROOT_REF/GoldenProj/unmarked"
echo x > "$ROOT_CAND/GoldenProj/unmarked/file.txt"
echo x > "$ROOT_REF/GoldenProj/unmarked/file.txt"
set +e
run_cand -p GoldenProj dir unmarked >/dev/null 2>&1; rc_c=$?
run_ref -p GoldenProj dir unmarked >/dev/null 2>&1; rc_r=$?
set -e
[ "$rc_c" -eq 1 ] && [ "$rc_r" -eq 1 ] || fail "unmarked adoption exit: cand=$rc_c ref=$rc_r"
rm -rf "$ROOT_CAND/GoldenProj/unmarked" "$ROOT_REF/GoldenProj/unmarked"
echo "  PASS (dir contract & guards)"

echo "==> 3. xcodebuild <purpose> -- ... (argv injection, caller override, test resultBundle, query bypass)"
# Build invocation argv parity (with pools disabled and enabled)
for pools in 0 1; do
    xc_c="$(PATH="$FAKE_BIN:$PATH" EYEBUILD_POOLS="$pools" EYEBUILD_QUIET=1 run_cand -p GoldenProj xcodebuild xc1 -- -project App.xcodeproj -scheme App build 2>/dev/null | norm "$ROOT_CAND")"
    xc_r="$(PATH="$FAKE_BIN:$PATH" EYEBUILD_POOLS="$pools" EYEBUILD_QUIET=1 run_ref -p GoldenProj xcodebuild xc1 -- -project App.xcodeproj -scheme App build 2>/dev/null | norm "$ROOT_REF")"
    assert_eq "xcodebuild argv pools=$pools" "$xc_c" "$xc_r"
done

# Caller override wins for SYMROOT and -derivedDataPath
xo_c="$(PATH="$FAKE_BIN:$PATH" EYEBUILD_POOLS=0 EYEBUILD_QUIET=1 run_cand -p GoldenProj xcodebuild xc1 -- -derivedDataPath /custom/dd SYMROOT=/custom/sym build 2>/dev/null | norm "$ROOT_CAND")"
xo_r="$(PATH="$FAKE_BIN:$PATH" EYEBUILD_POOLS=0 EYEBUILD_QUIET=1 run_ref -p GoldenProj xcodebuild xc1 -- -derivedDataPath /custom/dd SYMROOT=/custom/sym build 2>/dev/null | norm "$ROOT_REF")"
assert_eq "xcodebuild caller override" "$xo_c" "$xo_r"

# Test action injects -resultBundlePath
xt_c="$(PATH="$FAKE_BIN:$PATH" EYEBUILD_POOLS=0 EYEBUILD_QUIET=1 run_cand -p GoldenProj xcodebuild xc1 -- -scheme App test 2>/dev/null | norm "$ROOT_CAND")"
xt_r="$(PATH="$FAKE_BIN:$PATH" EYEBUILD_POOLS=0 EYEBUILD_QUIET=1 run_ref -p GoldenProj xcodebuild xc1 -- -scheme App test 2>/dev/null | norm "$ROOT_REF")"
assert_eq "xcodebuild test resultBundlePath" "$xt_c" "$xt_r"
printf '%s\n' "$xt_c" | grep -q -- '-resultBundlePath' || fail "missing -resultBundlePath for test"

# Read-only query (-list) bypasses held global lock (run in ROOT_INTEROP to keep CAND/REF symmetric)
EYEBUILD_ROOT="$ROOT_INTEROP" EYEBUILD_QUIET=1 "$CAND_BIN" -p HoldProj run hold -- /bin/sleep 2 >/dev/null 2>&1 &
hold_pid=$!
sleep 0.25
t0="$(/usr/bin/python3 -B -c 'import time; print(int(time.time()*1000))')"
PATH="$FAKE_BIN:$PATH" EYEBUILD_ROOT="$ROOT_INTEROP" EYEBUILD_QUIET=1 "$CAND_BIN" -p GoldenProj xcodebuild xc1 -- -list -json >/dev/null 2>&1
t1="$(/usr/bin/python3 -B -c 'import time; print(int(time.time()*1000))')"
kill "$hold_pid" 2>/dev/null || true
wait "$hold_pid" 2>/dev/null || true
[ $((t1 - t0)) -lt 1000 ] || fail "xcodebuild -list blocked on global lock ($((t1 - t0))ms)"
echo "  PASS (xcodebuild argv parity, overrides, resultBundle, query bypass)"

echo "==> 4. swift <purpose> -- ... (--scratch-path injection, --version bypass, caller override)"
sw_c="$(PATH="$FAKE_BIN:$PATH" EYEBUILD_INDEX=1 EYEBUILD_QUIET=1 run_cand -p GoldenProj swift sw1 -- build -c debug 2>/dev/null | norm "$ROOT_CAND")"
sw_r="$(PATH="$FAKE_BIN:$PATH" EYEBUILD_INDEX=1 EYEBUILD_QUIET=1 run_ref -p GoldenProj swift sw1 -- build -c debug 2>/dev/null | norm "$ROOT_REF")"
assert_eq "swift build argv" "$sw_c" "$sw_r"
printf '%s\n' "$sw_c" | grep -q -- '--scratch-path' || fail "missing --scratch-path"

swv_c="$(PATH="$FAKE_BIN:$PATH" EYEBUILD_QUIET=1 run_cand -p GoldenProj swift sw1 -- --version 2>/dev/null | norm "$ROOT_CAND")"
swv_r="$(PATH="$FAKE_BIN:$PATH" EYEBUILD_QUIET=1 run_ref -p GoldenProj swift sw1 -- --version 2>/dev/null | norm "$ROOT_REF")"
assert_eq "swift --version bypass" "$swv_c" "$swv_r"
! printf '%s\n' "$swv_c" | grep -q -- '--scratch-path' || fail "--version must not inject --scratch-path"

swo_c="$(PATH="$FAKE_BIN:$PATH" EYEBUILD_INDEX=1 EYEBUILD_QUIET=1 run_cand -p GoldenProj swift sw1 -- build --scratch-path /custom/sp 2>/dev/null | norm "$ROOT_CAND")"
swo_r="$(PATH="$FAKE_BIN:$PATH" EYEBUILD_INDEX=1 EYEBUILD_QUIET=1 run_ref -p GoldenProj swift sw1 -- build --scratch-path /custom/sp 2>/dev/null | norm "$ROOT_REF")"
assert_eq "swift caller --scratch-path override" "$swo_c" "$swo_r"
echo "  PASS (swift parity)"

echo "==> 5. run <purpose> -- <cmd> (env exports, stderr banner, exit passthrough)"
env_c="$(EYEBUILD_QUIET=1 run_cand -p GoldenProj run r1 -- /bin/sh -c 'printf "DIR=%s\nCARGO=%s\nGOCACHE=%s\nHELD=%s\nTOKEN=%s\nRUNID=%s\n" "$EYEBUILD_DIR" "$CARGO_TARGET_DIR" "$GOCACHE" "$EYEBUILD_GLOBAL_LOCK_HELD" "${EYEBUILD_GLOBAL_LOCK_TOKEN:+set}" "${EYEBUILD_RUN_ID:+set}"' 2>/dev/null | norm "$ROOT_CAND")"
env_r="$(EYEBUILD_QUIET=1 run_ref -p GoldenProj run r1 -- /bin/sh -c 'printf "DIR=%s\nCARGO=%s\nGOCACHE=%s\nHELD=%s\nTOKEN=%s\nRUNID=%s\n" "$EYEBUILD_DIR" "$CARGO_TARGET_DIR" "$GOCACHE" "$EYEBUILD_GLOBAL_LOCK_HELD" "${EYEBUILD_GLOBAL_LOCK_TOKEN:+set}" "${EYEBUILD_RUN_ID:+set}"' 2>/dev/null | norm "$ROOT_REF")"
assert_eq "run env exports" "$env_c" "$env_r"

banner_c="$(run_cand -p GoldenProj run r1 -- /usr/bin/true 2>&1 >/dev/null | norm "$ROOT_CAND")"
banner_r="$(run_ref -p GoldenProj run r1 -- /usr/bin/true 2>&1 >/dev/null | norm "$ROOT_REF")"
assert_eq "run stderr banner" "$banner_c" "$banner_r"
[[ "$banner_c" == "eyebuild: <ROOT>/GoldenProj/r1" ]] || fail "unexpected banner: $banner_c"

set +e
EYEBUILD_QUIET=1 run_cand -p GoldenProj run r1 -- /bin/sh -c 'exit 42' 2>/dev/null; rc_c=$?
EYEBUILD_QUIET=1 run_ref -p GoldenProj run r1 -- /bin/sh -c 'exit 42' 2>/dev/null; rc_r=$?
set -e
[ "$rc_c" -eq 42 ] && [ "$rc_r" -eq 42 ] || fail "exit passthrough 42: cand=$rc_c ref=$rc_r"

set +e
EYEBUILD_QUIET=1 run_cand -p GoldenProj run r1 -- /nonexistent/eyebuild-golden-cmd >/dev/null 2>&1; rc_c=$?
EYEBUILD_QUIET=1 run_ref -p GoldenProj run r1 -- /nonexistent/eyebuild-golden-cmd >/dev/null 2>&1; rc_r=$?
set -e
[ "$rc_c" -eq 127 ] && [ "$rc_r" -eq 127 ] || fail "missing exec exit 127: cand=$rc_c ref=$rc_r"
echo "  PASS (run contract & exit passthrough)"

echo "==> 6. list [--all] [--json] (PhoneHub regex & JSON schema)"
dd if=/dev/zero of="$p_c/blob.bin" bs=1024 count=64 2>/dev/null
dd if=/dev/zero of="$p_r/blob.bin" bs=1024 count=64 2>/dev/null
list_c="$(run_cand -p GoldenProj list)"
list_r="$(run_ref -p GoldenProj list)"
/usr/bin/python3 -B - "$list_c" "$list_r" <<'PY'
import re, sys
pat = re.compile(r'^\s*(\d+(?:\.\d+)?)\s*([BKMGTP])?i?B?\s+\d{4}-\d{2}-\d{2}\s+\d{1,2}:\d{2}\s+([^/\s][^/]*/[^/]+?)\s*$')
for label, out in [("cand", sys.argv[1]), ("ref", sys.argv[2])]:
    lines = [ln for ln in out.splitlines() if ln.strip()]
    assert lines, f"{label} list empty"
    for ln in lines:
        assert pat.match(ln), f"{label} PhoneHub regex rejected: {ln!r}"
PY
list_jc="$(run_cand list --all --json)"
list_jr="$(run_ref list --all --json)"
/usr/bin/python3 -B - "$list_jc" "$list_jr" <<'PY'
import json, sys
c = json.loads(sys.argv[1])
r = json.loads(sys.argv[2])
req = {"project", "purpose", "key", "path", "sizeBytes", "sizeHuman", "lastUsed"}
assert len(c) == len(r) and len(c) > 0, f"count mismatch cand={len(c)} ref={len(r)}"
for row in c:
    assert req <= set(row.keys()), f"missing list json keys: {req - set(row.keys())}"
assert sorted(x["key"] for x in c) == sorted(x["key"] for x in r)
PY
echo "  PASS (list text & JSON parity)"

echo "==> 7. rm & prune [--days N] [--all]"
old_c="$(run_cand -p GoldenProj dir stale-dir)"
old_r="$(run_ref -p GoldenProj dir stale-dir)"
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
pr_c="$(run_cand -p GoldenProj prune --days 3 | norm "$ROOT_CAND")"
pr_r="$(run_ref -p GoldenProj prune --days 3 | norm "$ROOT_REF")"
assert_eq "prune output" "$pr_c" "$pr_r"
[ ! -d "$old_c" ] && [ ! -d "$old_r" ] || fail "prune did not remove stale-dir"
[ -d "$p_c" ] && [ -d "$p_r" ] || fail "prune wrongly removed fresh alpha dir"

rm_c="$(run_cand -p GoldenProj rm alpha | norm "$ROOT_CAND")"
rm_r="$(run_ref -p GoldenProj rm alpha | norm "$ROOT_REF")"
assert_eq "rm output" "$rm_c" "$rm_r"
[[ "$rm_c" == "removed <ROOT>/GoldenProj/alpha" ]] || fail "unexpected rm text: $rm_c"
echo "  PASS (rm & prune parity)"

echo "==> 8. usage [--json] & clean [--dry-run] [--background]"
usage_c="$(run_cand usage)"
usage_r="$(run_ref usage)"
printf '%s\n' "$usage_c" | grep -q 'Filesystem' || fail "usage text missing df header"
usage_jc="$(run_cand usage --json)"
usage_jr="$(run_ref usage --json)"
/usr/bin/python3 -B - "$usage_jc" "$usage_jr" <<'PY'
import json, sys
c, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
for req in ("root", "freeGB", "topDirectories"):
    assert req in c and req in r, f"usage json missing {req}"
PY

cd_c="$(run_cand clean --dry-run 2>/dev/null)"
cd_r="$(run_ref clean --dry-run 2>/dev/null)"
[[ "$cd_c" == free:* ]] && [[ "$cd_r" == free:* ]] || fail "clean --dry-run stdout: cand='$cd_c' ref='$cd_r'"

bg_c="$(run_cand clean --background)"
bg_r="$(run_ref clean --background)"
[ -z "$bg_c" ] && [ -z "$bg_r" ] || fail "clean --background printed stdout"

set +e
run_cand clean --bogus-flag >/dev/null 2>&1; rc_c=$?
run_ref clean --bogus-flag >/dev/null 2>&1; rc_r=$?
set -e
[ "$rc_c" -eq 1 ] && [ "$rc_r" -eq 1 ] || fail "clean unknown flag exit: cand=$rc_c ref=$rc_r"
echo "  PASS (usage & clean parity)"

echo "==> 9. seat [list|add|rm] [--json] & --seat flag"
sl0_c="$(run_cand seat list)"
sl0_r="$(run_ref seat list)"
assert_eq "seat list empty" "$sl0_c" "$sl0_r"

set +e
run_cand seat add global GoldenProj >/dev/null 2>&1; rc_c=$?
run_ref seat add global GoldenProj >/dev/null 2>&1; rc_r=$?
set -e
[ "$rc_c" -eq 1 ] && [ "$rc_r" -eq 1 ] || fail "seat add global must exit 1: cand=$rc_c ref=$rc_r"

sa_c="$(run_cand seat add s1 GoldenProj)"
sa_r="$(run_ref seat add s1 GoldenProj)"
assert_eq "seat add" "$sa_c" "$sa_r"

sl_jc="$(run_cand seat list --json)"
sl_jr="$(run_ref seat list --json)"
/usr/bin/python3 -B - "$sl_jc" "$sl_jr" <<'PY'
import json, sys
c, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert len(c) == len(r) == 1
assert c[0]["name"] == r[0]["name"] == "s1"
assert c[0]["projects"] == r[0]["projects"] == ["GoldenProj"]
PY

sr_c="$(run_cand seat rm --seat s1)"
sr_r="$(run_ref seat rm --seat s1)"
assert_eq "seat rm" "$sr_c" "$sr_r"
echo "  PASS (seat commands parity)"

echo "==> 10. lock status [--json] & lock <label> -- <cmd>"
ls_c="$(run_cand lock status --json)"
ls_r="$(run_ref lock status --json)"
host_external_count="$(/usr/bin/python3 -B - "$ls_c" "$ls_r" <<'PY'
import json, sys
c, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
for key in ("state", "processes", "seats"):
    assert key in c and key in r, f"lock status missing {key}"
assert c["state"] == r["state"] == "free"
print(len(r["processes"]))
PY
)"
lst_c="$(run_cand lock status)"
lst_r="$(run_ref lock status)"
printf '%s\n' "$lst_c" | grep -q '^build lock: free$' || fail "lock status text: $lst_c"
printf '%s\n' "$lst_r" | grep -q '^build lock: free$' || fail "ref lock status text: $lst_r"

set +e
run_cand lock missing-sep >/dev/null 2>&1; rc_c=$?
run_ref lock missing-sep >/dev/null 2>&1; rc_r=$?
set -e
[ "$rc_c" -eq 1 ] && [ "$rc_r" -eq 1 ] || fail "lock missing -- exit: cand=$rc_c ref=$rc_r"

if [ "$host_external_count" -eq 0 ]; then
    lk_c="$(run_cand lock golden-lk -- /bin/echo ok-lock)"
    lk_r="$(run_ref lock golden-lk -- /bin/echo ok-lock)"
    assert_eq "lock echo" "$lk_c" "$lk_r"
    echo "  PASS (lock status & live lock parity)"
else
    echo "  PASS (lock status & grammar parity; skipped unnested live lock wait because $host_external_count unrelated host build(s) active — legacy E2)"
fi

echo "==> 11. xcode-check & xcode-pin"
WD_CAND="$TMP_ROOT/wd-cand"
WD_REF="$TMP_ROOT/wd-ref"
cp -R "$REPO_DIR/Fixtures/WeatherDesk" "$WD_CAND"
cp -R "$REPO_DIR/Fixtures/WeatherDesk" "$WD_REF"

set +e
chk_fail_c="$(PATH="$FAKE_BIN:$PATH" FAKE_XCODE_CHECK_MODE=fail run_cand xcode-check "$WD_CAND/WeatherDesk.xcodeproj" WeatherDesk)"; rc_c=$?
chk_fail_r="$(PATH="$FAKE_BIN:$PATH" FAKE_XCODE_CHECK_MODE=fail run_ref xcode-check "$WD_REF/WeatherDesk.xcodeproj" WeatherDesk)"; rc_r=$?
set -e
[ "$rc_c" -eq 3 ] && [ "$rc_r" -eq 3 ] || fail "xcode-check fail exit must be 3: cand=$rc_c ref=$rc_r"
assert_eq "xcode-check fail text" "$(printf '%s' "$chk_fail_c" | norm "$ROOT_CAND")" "$(printf '%s' "$chk_fail_r" | norm "$ROOT_REF")"

chk_ok_c="$(PATH="$FAKE_BIN:$PATH" FAKE_XCODE_CHECK_MODE=ok FAKE_XCODE_OK_BASE="$ROOT_CAND/WeatherDesk" run_cand xcode-check "$WD_CAND/WeatherDesk.xcodeproj" WeatherDesk --json)"
chk_ok_r="$(PATH="$FAKE_BIN:$PATH" FAKE_XCODE_CHECK_MODE=ok FAKE_XCODE_OK_BASE="$ROOT_REF/WeatherDesk" run_ref xcode-check "$WD_REF/WeatherDesk.xcodeproj" WeatherDesk --json)"
/usr/bin/python3 -B - "$chk_ok_c" "$chk_ok_r" <<'PY'
import json, sys
c, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert c["ok"] is True and r["ok"] is True
for k in ("scheme", "symroot", "objroot", "sharedPrecompsDir", "problems", "ok"):
    assert k in c and k in r, f"xcode-check json missing {k}"
PY

pin_c="$(run_cand xcode-pin "$WD_CAND/WeatherDesk.xcodeproj" 2>/dev/null)"
pin_r="$(run_ref xcode-pin "$WD_REF/WeatherDesk.xcodeproj" 2>/dev/null)"
printf '%s\n' "$pin_c" | grep -q '^pinned ' || fail "xcode-pin output: $pin_c"
printf '%s\n' "$pin_r" | grep -q '^pinned ' || fail "ref xcode-pin output: $pin_r"
/usr/bin/python3 -B - "$WD_CAND" "$WD_REF" <<'PY'
import os, plistlib, sys
user = os.environ.get("USER") or os.getlogin()
for d in sys.argv[1:]:
    p = os.path.join(d, "WeatherDesk.xcodeproj/project.xcworkspace/xcuserdata", f"{user}.xcuserdatad/WorkspaceSettings.xcsettings")
    assert os.path.isfile(p), f"missing xcsettings at {p}"
    pl = plistlib.loads(open(p, "rb").read())
    assert pl["BuildLocationStyle"] == "CustomLocation"
    assert pl["CustomBuildLocationType"] == "Absolute"
    assert pl["DerivedDataLocationStyle"] == "AbsolutePath"
PY
echo "  PASS (xcode-check & xcode-pin parity)"

echo "==> 12. status / last / history / insights / doctor"
# Seed piped builds with warning + error lines so last/history/insights have real ledger rows.
set +e
EYEBUILD_QUIET=1 run_cand -p ObsProj run diag -- /bin/sh -c 'echo "Foo.swift:10:5: warning: unused variable [-Wunused-variable]"; echo "Foo.swift:12:1: error: cannot find foo in scope"; exit 1' >/dev/null 2>&1
EYEBUILD_QUIET=1 run_ref -p ObsProj run diag -- /bin/sh -c 'echo "Foo.swift:10:5: warning: unused variable [-Wunused-variable]"; echo "Foo.swift:12:1: error: cannot find foo in scope"; exit 1' >/dev/null 2>&1
set -e

st_jc="$(run_cand status --json)"
st_jr="$(run_ref status --json)"
/usr/bin/python3 -B - "$st_jc" "$st_jr" <<'PY'
import json, sys
c, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
req = {"root", "volumeMounted", "freeGB", "lockState", "waiters", "externalBuilds", "launchAgentLoaded", "thrashAlerts", "seats"}
assert req <= set(c.keys()), f"status json missing: {req - set(c.keys())}"
assert req <= set(r.keys())
assert c["lockState"] == r["lockState"] == "free"
PY
st_tc="$(run_cand status)"
printf '%s\n' "$st_tc" | grep -q '^build lock:' || fail "status text missing build lock line"

last_jc="$(run_cand -p ObsProj last diag --json)"
last_jr="$(run_ref -p ObsProj last diag --json)"
/usr/bin/python3 -B - "$last_jc" "$last_jr" <<'PY'
import json, sys
c, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert c["run"]["project"] == r["run"]["project"] == "ObsProj"
assert c["run"]["exitCode"] == r["run"]["exitCode"] == 1
assert c["run"]["warnings"] == r["run"]["warnings"]
assert c["run"]["errors"] == r["run"]["errors"]
PY
for mode_flag in "--errors" "--warnings" "--log 5"; do
    # shellcheck disable=SC2086
    lc="$(run_cand -p ObsProj last diag $mode_flag)"
    # shellcheck disable=SC2086
    lr="$(run_ref -p ObsProj last diag $mode_flag)"
    assert_eq "last $mode_flag" "$lc" "$lr"
done

hist_jc="$(run_cand -p ObsProj history -n 5 --json)"
hist_jr="$(run_ref -p ObsProj history -n 5 --json)"
/usr/bin/python3 -B - "$hist_jc" "$hist_jr" <<'PY'
import json, sys
c, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert len(c) == len(r) >= 1
assert c[0]["project"] == r[0]["project"] == "ObsProj"
PY
hist_tc="$(run_cand -p ObsProj history -n 5)"
[ -n "$hist_tc" ] || fail "history text empty"

ins_jc="$(run_cand -p ObsProj insights --days 14 --json)"
ins_jr="$(run_ref -p ObsProj insights --days 14 --json)"
/usr/bin/python3 -B - "$ins_jc" "$ins_jr" <<'PY'
import json, sys
c, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert isinstance(c, list) and isinstance(r, list)
PY
ins_tc="$(run_cand -p ObsProj insights --days 14)"
[ -n "$ins_tc" ] || fail "insights text empty"

set +e
doc_jc="$(run_cand doctor --json)"; rc_c=$?
doc_jr="$(run_ref doctor --json)"; rc_r=$?
set -e
[ "$rc_c" -eq "$rc_r" ] || fail "doctor exit code mismatch: cand=$rc_c ref=$rc_r"
/usr/bin/python3 -B - "$doc_jc" "$doc_jr" <<'PY'
import json, sys
c, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
req_ids = {"volume_mount", "launch_agent", "stale_hash_locks", "unmanaged_dirs", "source_build_leaks", "dead_xcode_pins", "legacy_go_caches"}
c_ids = {x["id"] for x in c["checks"]}
r_ids = {x["id"] for x in r["checks"]}
assert req_ids <= c_ids, f"candidate doctor missing checks: {req_ids - c_ids}"
assert req_ids <= r_ids
PY
echo "  PASS (status, last, history, insights, doctor parity)"

echo "==> 13. Bidirectional flock interop (global & seat) + nested-lock reuse"
check_interlock() {
    local label="$1" holder_bin="$2" waiter_bin="$3" seat_flag="$4"
    # shellcheck disable=SC2086
    EYEBUILD_ROOT="$ROOT_INTEROP" EYEBUILD_QUIET=1 "$holder_bin" $seat_flag -p InteropA run hold -- /bin/sleep 1.2 >/dev/null 2>&1 &
    local hpid=$!
    sleep 0.25
    local t0 t1 elapsed
    t0="$(/usr/bin/python3 -B -c 'import time; print(int(time.time()*1000))')"
    # shellcheck disable=SC2086
    EYEBUILD_ROOT="$ROOT_INTEROP" EYEBUILD_QUIET=1 "$waiter_bin" $seat_flag -p InteropB run wait -- /usr/bin/true >/dev/null 2>&1
    t1="$(/usr/bin/python3 -B -c 'import time; print(int(time.time()*1000))')"
    wait "$hpid" || true
    elapsed=$((t1 - t0))
    echo "  $label: waited ${elapsed}ms"
    [ "$elapsed" -ge 650 ] || fail "$label did not block on lock (${elapsed}ms)"
}

check_interlock "ref -> cand (global)" "$REF_BIN" "$CAND_BIN" ""
check_interlock "cand -> ref (global)" "$CAND_BIN" "$REF_BIN" ""
check_interlock "ref -> cand (seat interopseat)" "$REF_BIN" "$CAND_BIN" "--seat interopseat"
check_interlock "cand -> ref (seat interopseat)" "$CAND_BIN" "$REF_BIN" "--seat interopseat"

# Bidirectional nested-lock reuse (must NOT deadlock; completes quickly while outer holds lock)
t0="$(/usr/bin/python3 -B -c 'import time; print(int(time.time()*1000))')"
EYEBUILD_ROOT="$ROOT_INTEROP" EYEBUILD_QUIET=1 "$REF_BIN" -p NestOuter run outer -- \
    "$CAND_BIN" -p NestInner run inner -- /usr/bin/true >/dev/null 2>&1
t1="$(/usr/bin/python3 -B -c 'import time; print(int(time.time()*1000))')"
echo "  nested ref -> cand: $((t1 - t0))ms"

t0="$(/usr/bin/python3 -B -c 'import time; print(int(time.time()*1000))')"
EYEBUILD_ROOT="$ROOT_INTEROP" EYEBUILD_QUIET=1 "$CAND_BIN" -p NestOuter run outer -- \
    "$REF_BIN" -p NestInner run inner -- /usr/bin/true >/dev/null 2>&1
t1="$(/usr/bin/python3 -B -c 'import time; print(int(time.time()*1000))')"
echo "  nested cand -> ref: $((t1 - t0))ms"
echo "  PASS (bidirectional flock & nested-lock reuse)"

echo "==> 14. dir startup latency gate: 100x interleaved cand vs ref dir (target p50 < 15ms)"
/usr/bin/python3 -B - "$CAND_BIN" "$REF_BIN" "$ROOT_CAND" "$ROOT_REF" <<'PY'
import os, sys, time
cand_bin, ref_bin, root_cand, root_ref = sys.argv[1:5]
env_c = dict(os.environ, EYEBUILD_ROOT=root_cand)
env_r = dict(os.environ, EYEBUILD_ROOT=root_ref)
devnull = os.open(os.devnull, os.O_RDWR)
fa = [(os.POSIX_SPAWN_DUP2, devnull, 1), (os.POSIX_SPAWN_DUP2, devnull, 2)]
argv_c = [cand_bin, "-p", "LatencyProj", "dir", "bench"]
argv_r = [ref_bin, "-p", "LatencyProj", "dir", "bench"]

def run_once(binary, argv, env):
    t0 = time.perf_counter()
    pid = os.posix_spawn(binary, argv, env, file_actions=fa)
    _, st = os.waitpid(pid, 0)
    dt = (time.perf_counter() - t0) * 1000.0
    assert st == 0, f"{binary} dir failed: {st}"
    return dt

try:
    run_once(cand_bin, argv_c, env_c)
    run_once(ref_bin, argv_r, env_r)
    cand_s, ref_s = [], []
    load_start = os.getloadavg()[0]
    for i in range(100):
        if i % 2 == 0:
            cand_s.append(run_once(cand_bin, argv_c, env_c))
            ref_s.append(run_once(ref_bin, argv_r, env_r))
        else:
            ref_s.append(run_once(ref_bin, argv_r, env_r))
            cand_s.append(run_once(cand_bin, argv_c, env_c))
    load_end = os.getloadavg()[0]
finally:
    os.close(devnull)

cand_s.sort()
ref_s.sort()
c_p50, c_p95, c_p99 = cand_s[50], cand_s[95], cand_s[99]
r_p50, r_p95, r_p99 = ref_s[50], ref_s[95], ref_s[99]
load_max = max(load_start, load_end)
print(f"  cand 100 runs: p50={c_p50:.2f}ms  p95={c_p95:.2f}ms  p99={c_p99:.2f}ms")
print(f"  ref  100 runs: p50={r_p50:.2f}ms  p95={r_p95:.2f}ms  p99={r_p99:.2f}ms  (loadavg_1m={load_max:.2f})")

if load_max < 2.0:
    assert c_p50 < 15.0, f"dir p50 {c_p50:.2f}ms exceeds strict idle-host 15.0ms gate"
    print("  PASS (strict idle-host dir p50 < 15ms)")
elif c_p50 < 15.0:
    print("  PASS (dir p50 < 15ms even under load)")
else:
    limit = r_p50 * 1.15
    assert c_p50 <= limit, f"dir p50 {c_p50:.2f}ms regressed vs ref {r_p50:.2f}ms (limit {limit:.2f}ms)"
    print(f"  PASS-BUSY-HOST (loadavg_1m={load_max:.2f} >= 2.0; cand p50={c_p50:.2f}ms within 1.15x ref {r_p50:.2f}ms; re-run on idle host for strict <15ms cutover gate)")
PY

echo "==> ALL HOST GOLDEN PARITY CHECKS PASSED"
