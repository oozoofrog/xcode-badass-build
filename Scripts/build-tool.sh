#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
usage=xbb-compiler
base=$(eyebuild dir "$usage")
source_dir=$PWD
if [[ $# == 1 && $1 == --committed ]]; then
    revision=$(git rev-parse --verify HEAD)
    source_dir=$(mktemp -d "$base/source.XXXXXX")
    trap 'rm -rf -- "$source_dir"' EXIT
    git archive "$revision" -- Package.swift Sources Tests | tar -xf - -C "$source_dir"
elif [[ $# != 0 ]]; then
    echo 'usage: Scripts/build-tool.sh [--committed]' >&2
    exit 64
fi
eyebuild run "$usage" -- swift build -c release --package-path "$source_dir" --scratch-path "$base/package"
if [[ -n ${revision:-} ]]; then
    [[ $("$base/package/release/xbb" --version) == "xbb commit=$revision" ]]
fi
mkdir -p .build/release
install -m 755 "$base/package/release/xbb" .build/release/xbb
.build/release/xbb --help
