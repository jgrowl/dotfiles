#!/usr/bin/env bash
# Run a Glimmer benchmark unattended in headless Neovim.
#
#   scripts/glimmer-eval/run-benchmark.sh [-n RUNS] [-p PROMPT] [LEVEL ...]
#
# LEVEL is a reasoning effort (low, medium, high, xhigh) or "default"
# (the configured default, DEFAULT_REASONING_EFFORT in config/glimmer).
# xhigh is also the chat template's own default. Each level is run RUNS
# times (default 1) with the prompt (default benchmarks/stats-trace.md),
# from the repository root, using the deployed Neovim config. Results go
# to $XDG_STATE_HOME/glimmer-bench/<time>-<level>-<n>/, outside the
# repository so later runs cannot search them. Each run directory holds
# answer.md, transcript.md, stats.txt, run.log and citations.txt.
#
# Contacts the Glimmer server only. Approval prompts are rejected, never
# accepted (see bench.lua). Requires the Glimmer server to be reachable.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$here" rev-parse --show-toplevel)
runs=1
prompt=$here/benchmarks/stats-trace.md

while getopts 'n:p:' opt; do
  case $opt in
    n) runs=$OPTARG ;;
    p) prompt=$(realpath "$OPTARG") ;;
    *) sed -n '2,15p' "$0"; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
[ $# -gt 0 ] || set -- default

if ! curl -s -o /dev/null -m 5 http://127.0.0.1:18080/health; then
  echo 'Glimmer server is not reachable at 127.0.0.1:18080.' >&2
  exit 1
fi

base=${XDG_STATE_HOME:-$HOME/.local/state}/glimmer-bench
stamp=$(date +%Y%m%d-%H%M%S)
rev=$(git -C "$repo" rev-parse --short HEAD)
dirty=$(git -C "$repo" status --porcelain | wc -l)
status=0

for level in "$@"; do
  for n in $(seq 1 "$runs"); do
    out=$base/$stamp-$level-$n
    mkdir -p "$out"
    printf 'revision=%s uncommitted_files=%s level=%s run=%s prompt=%s\n' "$rev" "$dirty" "$level" "$n" "${prompt#"$repo"/}" >"$out/meta.txt"
    echo "== $level run $n -> $out"

    rc=0
    (cd "$repo" && GLIMMER_BENCH_PROMPT=$prompt GLIMMER_BENCH_OUT=$out GLIMMER_BENCH_LEVEL=$level \
      timeout 1500 nvim --headless -n -i NONE -c "luafile $here/bench.lua") >"$out/nvim.log" 2>&1 || rc=$?
    tail -1 "$out/run.log" 2>/dev/null || echo "   no run.log (nvim exit $rc)"

    if [ -s "$out/answer.md" ]; then
      (cd "$repo" && nvim -l "$here/check-citations.lua" "$out/answer.md") >"$out/citations.txt" 2>&1 || true
      grep -E '^(citations=|anchored accuracy)' "$out/citations.txt" || tail -1 "$out/citations.txt"
    fi
    grep -m1 '^Totals:' "$out/stats.txt" 2>/dev/null || true
    [ "$rc" -eq 0 ] || status=1
  done
done

exit $status
