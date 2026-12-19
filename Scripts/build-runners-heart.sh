#!/bin/bash
# Build a committed Debug app on the external build volume. Keep the same output
# directory across invocations so Swift can reuse its dependency graph.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
app=${1:-"$HOME/develop/apps/RunnersHeart"}
xbb=${XBB:-"$root/.build/release/xbb"}
usage=${XBB_USAGE:-xbb-runners-heart}
command=${2:-build}
case "$command" in
    build|inspect|profile|tune|export) ;;
    *) echo "Usage: $0 [checkout [build|inspect|profile|tune|export [options]]]" >&2; exit 2 ;;
esac
if [[ $# -ge 2 ]]; then shift 2; else shift "$#"; fi
[[ -x "$xbb" ]] || { echo "Build xbb first with Scripts/build-tool.sh" >&2; exit 1; }
cd "$app"
[[ -f RunnersHeart.xcodeproj/project.xcproj ]] || { echo "Missing RunnersHeart.xcodeproj" >&2; exit 1; }
head=$(git rev-parse --verify HEAD)
status=$(git --no-optional-locks status --porcelain --untracked-files=normal)
[[ -z "$status" ]] || { echo "RunnersHeart has uncommitted changes. Build a clean checkout." >&2; exit 1; }
echo "RunnersHeart Debug $head"
out=$(eyebuild dir "$usage")
eyebuild run "$usage" -- "$xbb" "$command" --project "$PWD/RunnersHeart.xcodeproj" --target RunnersHeart \
    --configuration Debug --sdk iphonesimulator --build-dir "$out/Products" --state-dir "$out/Tuning" "$@"
[[ "$command" == "build" ]] || exit 0
product="$out/Products/RunnersHeart.app"
codesign --verify --deep --strict "$product"
[[ $(plutil -extract sourceGitCommit raw "$product/InternalBuildProvenance.plist") == "$head" ]]
[[ $(plutil -extract sourceGitDirty raw "$product/InternalBuildProvenance.plist") == false ]]
[[ $(git rev-parse HEAD) == "$head" && -z "$(git --no-optional-locks status --porcelain)" ]]
