#!/bin/zsh
# Times MUTX's disk index against du, dua, pdu, gdu and dust over the same folder, and records what each tool counts.
# Usage: Tools/bench.sh [folder] [runs]. Needs hyperfine, dua, pdu, gdu-go and dust (Homebrew).
# MUTX=<path to the MUTX executable> picks the build; it must be a debug-identity bundle (dev.mutx.desktop.debug),
# because the script deletes that bundle's index file for the folder between cold runs.
# Each run records the load average, so runs on a busy Mac and a quiet one sit side by side. The page cache stays
# warm for every tool. With COLD=1, MUTX's system helper (Settings → Access → Measure and tidy system areas) purges
# it before each first-scan run, so every tool starts from disk.
set -euo pipefail
cd "${0:A:h}/.."
root="${1:-$HOME/Developer}"
runs="${2:-5}"
mutx="${MUTX:-$PWD/dist/bench/MUTX.app/Contents/MacOS/MUTX}"
identity=$(plutil -extract CFBundleIdentifier raw "${mutx:h:h}/Info.plist")
[[ $identity == *.debug ]] || { print -u2 "Use a debug-identity build; $identity would touch the installed app's data."; exit 2; }
load=$(sysctl -n vm.loadavg | awk '{printf "%d", $2}')
out="docs/benchmarks/$(date +%Y-%m-%d-%H%M)-load$load"
mkdir -p "$out"

index="$("$mutx" --index --scope "$root" --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["file"])')"
[[ $index == */dev.mutx.desktop.debug/disk-index-*.bin ]] || { print -u2 "Unexpected index file $index"; exit 2; }

{
  print -- "date $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  print -- "macos $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
  print -- "cpu $(sysctl -n machdep.cpu.brand_string), $(sysctl -n hw.ncpu) cores, $(($(sysctl -n hw.memsize) / 1073741824)) GB"
  for tool in dua pdu gdu-go dust hyperfine; do print -- "$tool $($tool --version 2>&1 | head -1)"; done
  print -- "mutx $(git rev-parse --short HEAD)"
  print -- "root ${root/#$HOME/~}"
  print -- "load-start $(sysctl -n vm.loadavg)"
} > "$out/machine.txt"

# What each tool counts, so a fast tool that skipped part of the tree can't win quietly.
{
  print -- "du $(( $(du -skx "$root" 2>/dev/null | cut -f1) * 1024 ))"
  print -- "dua $(dua -x -f bytes aggregate "$root" 2>/dev/null | tail -1 | awk '{print $1}')"
  print -- "pdu $(pdu --max-depth=1 --bytes-format=plain "$root" 2>/dev/null | tail -1 | awk '{print $1}')"
  print -- "gdu $(gdu-go -n -p -s -x "$root" 2>/dev/null | tail -1)"
  print -- "dust $(dust -x -d 0 -b "$root" 2>/dev/null | tail -1)"
  print -- "mutx $("$mutx" --index --scope "$root" --json | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["bytes"], d["directories"], "folders")')"
} > "$out/totals.txt"

# First scan: every tool walks the whole tree. MUTX starts from no index each time.
purge=/usr/bin/true
if [[ -n ${COLD:-} ]]; then
  "$mutx" --purge-page-cache
  purge="$mutx --purge-page-cache"
  print -- "cold page cache" >> "$out/machine.txt"
fi
# The index path holds a space ("Application Support"), so MUTX's reset runs from a script, not a quoted string.
print -r -- "$purge; rm -f ${(q)index}" > "$out/no-index.sh"
hyperfine -N -i --warmup 1 --runs "$runs" --export-json "$out/first-scan.json" \
  --prepare "$purge" -n du "du -skx $root" \
  --prepare "$purge" -n dua "dua -x -f bytes aggregate $root" \
  --prepare "$purge" -n pdu "pdu --max-depth=1 --bytes-format=plain $root" \
  --prepare "$purge" -n gdu "gdu-go -n -p -s -x $root" \
  --prepare "$purge" -n dust "dust -x -d 0 -b $root" \
  --prepare "zsh $out/no-index.sh" -n mutx "$mutx --index --scope $root --json"

# Second look: the other tools can only walk again; MUTX replays what changed since its last look.
"$mutx" --index --scope "$root" --json > /dev/null
hyperfine -N -i --warmup 1 --runs "$runs" --export-json "$out/second-look.json" \
  -n mutx "$mutx --index --scope $root --json"

# After a change: an 8 MB file appears, then the same question.
scratch="$root/.mutx-bench-$$"
mkdir -p "$scratch"
hyperfine -N -i --runs "$runs" --export-json "$out/after-change.json" \
  --prepare "dd if=/dev/zero of=$scratch/file bs=1m count=8 status=none" \
  -n mutx "$mutx --index --scope $root --json"
rm -rf "$scratch"

# In memory: lookups and change latency in the resident indexer's shared snapshot, when one is running.
"$mutx" --index --bench --json > "$out/resident.json" 2>/dev/null || rm -f "$out/resident.json"

print -- "load-end $(sysctl -n vm.loadavg)" >> "$out/machine.txt"
print -- "Results in $out"
rm -f "$out/no-index.sh"
sed -i "" "s|$HOME|~|g" "$out"/*.json
