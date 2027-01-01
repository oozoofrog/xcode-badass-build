#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -gt 1 || ( $# -eq 1 && $1 != --committed ) ]]; then
    echo 'usage: Scripts/build-tool.sh [--committed]' >&2
    exit 64
fi
usage=xbb-compiler
base=$(eyebuild dir "$usage")
eyebuild lock "$usage" -- /bin/bash -seu -o pipefail -- "$base" "$@" <<'BUILD'
base=$1
source_dir=$PWD
scratch="$base/package"
revision=
if [[ $# == 2 ]]; then
    revision=$(git rev-parse --verify HEAD)
    source_dir=$(mktemp -d "$base/source.XXXXXX")
    trap 'rm -rf -- "$source_dir"' EXIT
    git archive "$revision" -- Package.swift Sources Tests | tar -xf - -C "$source_dir"
    scratch="$base/committed"
fi
swift build -c release --product xbb --jobs "${XBB_JOBS:-1}" --package-path "$source_dir" --scratch-path "$scratch"
binary="$scratch/release/xbb"
if [[ -n "$revision" ]]; then
    actual=$("$binary" --version)
    if [[ "$actual" != "xbb commit=$revision" ]]; then
        echo "Expected $revision, got $actual" >&2
        exit 1
    fi
fi
mkdir -p .build/release
install -m 755 "$binary" .build/release/xbb
.build/release/xbb --version
BUILD
