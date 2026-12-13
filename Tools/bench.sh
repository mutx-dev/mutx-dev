#!/bin/zsh
# Times MUTX against other disk-usage tools over the same folder and records each tool's total.
# Usage: Tools/bench.sh [root] [runs]. Needs hyperfine, dua, pdu, gdu-go and dust (Homebrew).
# Each run records the load average, so runs on a busy Mac and a quiet one sit side by side.
# The page cache stays warm for every tool. With COLD=1, MUTX's system helper (Settings → Access → Measure and
# tidy system areas) purges it before each first-scan run, so every tool starts from disk.
set -euo pipefail
cd "${0:A:h}/.."
root="${1:-$HOME}"
runs="${2:-5}"
mutx="${MUTX:-$PWD/dist/release/MUTX.app/Contents/MacOS/MUTX}"
load=$(sysctl -n vm.loadavg | awk '{printf "%d", $2}')
out="docs/benchmarks/$(date +%Y-%m-%d-%H%M)-load$load"
mkdir -p "$out"

typeset -A tools=(
  du      "du -skx '$root'"
  dua     "dua -x -f bytes aggregate '$root'"
  pdu     "pdu --max-depth=1 --bytes-format=plain '$root'"
  gdu     "gdu-go -n -p -s -x '$root'"
  dust    "dust -x -d 0 -b '$root'"
  mutx    "'$mutx' --index --rebuild --root '$root' --json"
)

{
  sw_vers | paste -sd' ' -
  sysctl -n machdep.cpu.brand_string hw.ncpu hw.memsize | paste -sd' ' -
  for tool in dua pdu gdu-go dust hyperfine; do print -- "$tool $($tool --version 2>&1 | head -1)"; done
  print -- "mutx $(defaults read "${mutx:h:h}/Info" CFBundleShortVersionString 2>/dev/null || print dev)"
  print -- "root $root"
  uptime
} > "$out/machine.txt"

# Totals first, so a fast tool that skipped half the tree can't win quietly.
for name cmd in ${(kv)tools}; do
  print -- "$name $(eval "$cmd" 2>/dev/null | tail -1)" >> "$out/totals.txt"
done

# First scan: every tool walks the whole tree, MUTX included (it rebuilds its index).
cold=()
if [[ -n ${COLD:-} ]]; then
  "$mutx" --purge-page-cache
  cold=(--prepare "'$mutx' --purge-page-cache")
  print -- "cold page cache" >> "$out/machine.txt"
fi
hyperfine -N -i --warmup 1 --runs "$runs" "${cold[@]}" --export-json "$out/first-scan.json" \
  ${(v)tools}

# Second look: the other tools have to walk again; MUTX answers from its index.
"$mutx" --index --root "$root" --json > /dev/null
hyperfine -N -i --warmup 1 --runs "$runs" --export-json "$out/second-look.json" \
  "'$mutx' --index --root '$root' --json"

# After a change: one new file, then the same question.
scratch="$root/.mutx-bench-$$"
hyperfine -N -i --runs "$runs" --export-json "$out/after-change.json" \
  --prepare "zsh -c 'mkdir -p $scratch && dd if=/dev/zero of=$scratch/f.\$RANDOM bs=1m count=8 status=none'" \
  "'$mutx' --index --root '$root' --json"
rm -rf "$scratch"

uptime >> "$out/machine.txt"
print -- "Results in $out"
