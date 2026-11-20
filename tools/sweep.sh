#!/bin/sh
# Generates bindings for every framework in the SDK, one framework at a time,
# and type-checks every generated declaration for arm64 and x86_64.
#
#   tools/sweep.sh OUTDIR [JOBS]
#
# With SWEEP_VIA_FACTS=1, each framework is generated through its facts JSON
# (extract with --dump-facts, then generate with --from-facts), which must
# give the same output.
#
# Writes OUTDIR/summary.tsv with one line per framework:
#   framework  status  clang_errors  arm64_errors  x86_64_errors  skipped  sha256
# `skipped` counts declarations the generator left out (`// skipped ...`), so
# coverage regressions show up even when everything compiles. `sha256` is a
# digest of all generated files, for comparing two runs.
set -eu

out=${1:?usage: tools/sweep.sh OUTDIR [JOBS]}
jobs=${2:-6}
repo=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$out"
out=$(cd "$out" && pwd)

(cd "$repo" && zig build)
sdk=$(xcrun --sdk macosx --show-sdk-path)

# Frameworks with an umbrella header, plus those given headers in overrides/.
{
    for d in "$sdk"/System/Library/Frameworks/*.framework; do
        f=$(basename "$d" .framework)
        [ -f "$d/Headers/$f.h" ] && echo "$f"
    done
    grep -l '\.headers' "$repo"/overrides/*.zon 2>/dev/null | xargs -n1 basename | sed 's/\.zon$//'
} | sort -u > "$out/frameworks.txt"

cat > "$out/one.sh" <<'EOF'
#!/bin/sh
repo=$1; out=$2; fw=$3; via_facts=${SWEEP_VIA_FACTS:-0}
dir=$out/gen/$fw; log=$out/logs/$fw
rm -rf "$dir"; mkdir -p "$dir" "$out/logs"
gen() {
    if [ "$via_facts" = 1 ]; then
        "$repo/zig-out/bin/darwin-zig-generator" --overrides "$repo/overrides" --dump-facts "$out/logs/$fw.facts.json" --output "$dir.direct" "$fw" &&
            "$repo/zig-out/bin/darwin-zig-generator" --overrides "$repo/overrides" --from-facts "$out/logs/$fw.facts.json" --output "$dir"
        status=$?; rm -rf "$dir.direct" "$out/logs/$fw.facts.json"; return $status
    fi
    "$repo/zig-out/bin/darwin-zig-generator" --overrides "$repo/overrides" --output "$dir" "$fw"
}
if ! gen > "$log.gen" 2>&1 || [ ! -f "$dir/darwin.zig" ]; then
    printf '%s\tgen_failed\t-\t-\t-\t-\t-\n' "$fw" > "$log.tsv"; exit 0
fi
check() {
    (cd "$repo" && zig test $1 -fno-emit-bin --cache-dir "$out/cache" \
        --dep darwin -Mroot="$repo/tools/check_all.zig" \
        --dep objc -Mdarwin="$dir/darwin.zig" -Mobjc="$repo/src/objc.zig" -lc) > "$log.$2" 2>&1
    grep -c ': error:' "$log.$2" || true
}
arm=$(check "" arm64)
x86=$(check "-target x86_64-macos" x86_64)
clang=$(grep -c '^clang: ' "$log.gen" || true)
skipped=$(cat "$dir"/*.zig | grep -c '// skipped' || true)
sha=$(cd "$dir" && ls *.zig | sort | xargs cat | shasum -a 256 | cut -d' ' -f1)
status=ok; [ "$arm$x86$clang" = 000 ] || status=errors
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$fw" "$status" "$clang" "$arm" "$x86" "$skipped" "$sha" > "$log.tsv"
EOF
chmod +x "$out/one.sh"

xargs -P "$jobs" -I{} "$out/one.sh" "$repo" "$out" {} < "$out/frameworks.txt"

{
    printf 'framework\tstatus\tclang_errors\tarm64_errors\tx86_64_errors\tskipped\tsha256\n'
    while read -r f; do cat "$out/logs/$f.tsv"; done < "$out/frameworks.txt"
} > "$out/summary.tsv"

total=$(wc -l < "$out/frameworks.txt" | tr -d ' ')
ok=$(grep -c '	ok	' "$out/summary.tsv" || true)
skipped=$(awk -F'\t' 'NR > 1 && $6 ~ /^[0-9]+$/ { s += $6 } END { print s + 0 }' "$out/summary.tsv")
echo "frameworks: $total, clean: $ok, skipped declarations: $skipped"
awk -F'\t' 'NR > 1 && $2 != "ok"' "$out/summary.tsv"
