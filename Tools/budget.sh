#!/bin/bash
# Checks that MUTX stays within its share of the MUTX and Bollard budget while nobody is looking at it.
# Builds the profile app (debug identifier, so its own data folder), opens it in the menu bar as a login launch
# would, and measures CPU and memory each minute. Then a scripted agent commits every two seconds and adds a worktree every twenty seconds
# in an isolated temporary workspace. Fails when a minute after the warm-up exceeds CPU percent or the footprint exceeds MB.
# WINDOW=1 opens the window in an app launched hidden instead, and warms up for seven minutes: the window frees its
# views after five minutes out of sight.
set -euo pipefail

cd "$(dirname "$0")/.."
cpu=${CPU:-0.5}
mb=${MB:-40}
warmup=${WARMUP:-$([[ -n ${WINDOW:-} ]] && echo 7 || echo 2)}
quiet=${QUIET:-5}
loaded=${LOADED:-3}
work=$(mktemp -d)
pid=
writer=
cleanup() {
  if [[ -n $writer ]]; then kill "$writer" 2>/dev/null || true; fi
  if [[ -n $pid ]]; then kill "$pid" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

clang -O2 -o "$work/measure" Tools/measure-usage.c
app=$(Tools/build.sh profile | tail -1)
root="$work/projects"
mkdir "$root"
# Argument-domain defaults are private to this process. Never run the benchmark on a real workspace,
# read agent sessions or quit an unrelated debug build.
options='{"groups":["codex","claude","captures","temporary","builds"],"folders":[],"usage":false,"menuBar":true,"minutes":30,"bollard":false,"alerts":false,"freeGB":20,"growthGB":5}'
hex=$(printf '%s' "$options" | xxd -p | tr -d '\n')
args=(-workspace.roots "(\"$root\")" -workspace.pins '()' -monitor.options "<$hex>" -tidy.onboarded YES)
if [[ -n ${WINDOW:-} ]]; then
  open -n -g -j "$app" --args "${args[@]}"
else
  open -n -g "$app" --args "${args[@]}" -launchInMenuBar YES
fi
for _ in {1..20}; do
  pid=$(pgrep -f "$app/Contents/MacOS/MUTX .*$root" | head -1) && break
  sleep 0.5
done
[[ -n $pid ]] || { echo "MUTX didn't start." >&2; exit 1; }

failed=0
minute() {
  local phase=$1 line percent bytes
  line=$("$work/measure" "$pid" 60)
  percent=$(sed -E 's/.*"cpu_percent":([0-9.]+).*/\1/' <<<"$line")
  bytes=$(sed -E 's/.*"footprint_bytes":([0-9]+).*/\1/' <<<"$line")
  printf '%-8s %6.2f%% CPU  %4d MB\n' "$phase" "$percent" $((bytes / 1048576))
  [[ $phase == warm-up ]] && return
  if awk -v a="$percent" -v b="$cpu" 'BEGIN { exit !(a > b) }' || ((bytes > mb * 1048576)); then failed=1; fi
}

for _ in $(seq "$warmup"); do minute warm-up; done
for _ in $(seq "$quiet"); do minute quiet; done
load="$root/agent"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
git init -q --template= -b main "$load"
(
  cd "$load"
  for ((i = 1; i <= loaded * 30; i++)); do
    echo "$i" >f
    git add f
    git -c user.name="Budget fixture" -c user.email=fixture@example.invalid commit -qm "$i"
    ((i % 10)) || git worktree add -q -b "w$i" "$load-trees/w$i"
    sleep 2
  done
) &
writer=$!
for _ in $(seq "$loaded"); do minute loaded; done
wait "$writer"
writer=
((failed == 0)) || { echo "Over budget: ${cpu}% CPU, ${mb} MB." >&2; exit 1; }
echo "Within budget: ${cpu}% CPU, ${mb} MB."
