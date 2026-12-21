#!/bin/bash
# Offline CLI smoke test. Only the copied fixture and temporary profile store are modified.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
xbb=${XBB:-"$root/.build/release/xbb"}
scratch=$(mktemp -d "${EYEBUILD_DIR:-${TMPDIR:-/tmp}}/review-sentinel.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
cp -R "$root/Fixtures/WeatherDesk" "$scratch/app"
cd "$scratch"
project="$scratch/app/WeatherDesk.xcodeproj"
# Simulate an existing project explicitly requesting single-file compilation.
sed -i '' 's/PRODUCT_NAME = WeatherDesk;/PRODUCT_NAME = WeatherDesk; SWIFT_COMPILATION_MODE = singlefile;/g' "$project/project.pbxproj"
base=(--project "$project" --state-dir "$scratch/state" --build-dir "$scratch/output")
before=$(shasum -a 256 app/Sources/main.swift)
"$xbb" inspect "${base[@]}" --verbose > inspect.txt
grep -q 'S0 Sources/main.swift' inspect.txt
"$xbb" tune "${base[@]}" --target WeatherDesk --rounds 3 --candidates whole > tune.txt
tail -6 tune.txt
"$xbb" profile "${base[@]}" > profile.txt
chosen=$(awk '/^Current build schedule/ { print $NF }' profile.txt)
[[ -n "$chosen" && "$chosen" == "$(awk '/^selected =/ {print $NF}' tune.txt)" ]]
"$xbb" build "${base[@]}" > applied.txt
grep -Fq "[profile] $chosen" applied.txt
"$xbb" build "${base[@]}" --no-profile > bypass.txt
if grep -Fq '[profile]' bypass.txt; then exit 1; fi
"$xbb" export "${base[@]}" --to "$scratch/export"
[[ "$(shasum -a 256 app/Sources/main.swift)" == "$before" ]]
if grep -ER 'review-sentinel|WeatherDesk|main.swift|/Users/|/Volumes/|xbbProbe' export; then
    echo "Unexpected private field in export" >&2
    exit 1
fi
echo '// ordinary edit' >> app/Sources/main.swift
"$xbb" profile "${base[@]}" > edited.txt
grep -Fq "[profile] $chosen" edited.txt
sed -i '' 's/PRODUCT_NAME = WeatherDesk;/PRODUCT_NAME = WeatherDesk; SWIFT_ACTIVE_COMPILATION_CONDITIONS = CHANGED;/' "$project/project.pbxproj"
"$xbb" profile "${base[@]}" > stale.txt
grep -Fq '[profile] stale' stale.txt
echo 'malformed' > "$(find state -name active.json -print -quit)"
"$xbb" build "${base[@]}" > fallback.txt
grep -Fq '[profile] unreadable' fallback.txt
if "$xbb" tune "${base[@]}" --probe outside.swift --rounds 1 > failed.txt 2>&1; then exit 1; fi
"$xbb" export "${base[@]}" --to "$scratch/failure"
grep -q 'workspaceFailed' failure/report.json
grep -q 'XBB TuningGraph.swift:' failure/review.md
if grep -q 'outside.swift' failure/report.json failure/review.md; then exit 1; fi
mv app disconnected
mv state disconnected-state
cd export
"$xbb" review --report . > review-check.md
grep -q 'Evidence for the next experiment' review-check.md
"$xbb" review --report . --compare report.json > comparison.txt
grep -q '+0.00%' comparison.txt
echo 'PASS tuning, profile selection, overrides, invalidation, failed run, privacy and offline review'
