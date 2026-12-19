#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
usage=xbb-compiler
base=$(eyebuild dir "$usage")
eyebuild run "$usage" -- swift build -c release --scratch-path "$base/package"
mkdir -p .build/release
install -m 755 "$base/package/release/xbb" .build/release/xbb
.build/release/xbb --help
