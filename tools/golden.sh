#!/bin/sh
# Generates bindings for the given frameworks into OUTDIR/darwin and writes a
# SHA-256 manifest, so later changes can be checked for identical output:
#
#   tools/golden.sh OUTDIR Foundation AppKit          # capture
#   tools/golden.sh NEWDIR Foundation AppKit && (cd OUTDIR && shasum -c ../NEWDIR/manifest.sha256)
set -eu

out=${1:?usage: tools/golden.sh OUTDIR Framework...}
shift
[ "$#" -gt 0 ] || { echo "usage: tools/golden.sh OUTDIR Framework..." >&2; exit 2; }
repo=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$out"
out=$(cd "$out" && pwd)

args=""
for f in "$@"; do args="$args -Dframeworks=$f"; done
rm -rf "$out/darwin"
# shellcheck disable=SC2086
(cd "$repo" && zig build gen $args --prefix "$out")
(cd "$out" && find darwin -name '*.zig' | sort | xargs shasum -a 256 > manifest.sha256)
echo "$(wc -l < "$out/manifest.sha256" | tr -d ' ') files -> $out/manifest.sha256"
