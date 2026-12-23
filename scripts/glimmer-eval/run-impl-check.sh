#!/usr/bin/env bash
# Measure a small implementation task end to end: edit, test, report.
#
#   scripts/glimmer-eval/run-impl-check.sh [-n RUNS] [-t median|fix] [-T]
#
# -T (fix task only): the project runs its tests with ./run-tests.sh, which
# is trusted for the run (see :Glimmer trust); the prompt names no command
# and only that one runs without a prompt. GLIMMER_BENCH_TRUST_BRIEF=0
# leaves it out of the system prompt, for comparison.
#
# Each run creates a throwaway git project in /tmp with a Lua module and an
# assert-based test file. Task median (default) asks Glimmer to add M.median
# with tests and run them; task fix starts with a failing test and asks it to
# find and fix the bug in calc.lua. Approvals accepted: edit_file inside the
# project and exactly `nvim -l test_calc.lua` (optionally with 2>&1);
# everything else is rejected and logged, so run.log shows which prompts a
# real session would raise. The result is then verified independently with
# hidden tests. Results go to $XDG_STATE_HOME/glimmer-bench/<time>-<task>-<n>/.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
runs=1
task=median
trusted=0
test_cmd='nvim -l test_calc.lua'

while getopts 'n:t:T' opt; do
  case $opt in
    n) runs=$OPTARG ;;
    t) task=$OPTARG ;;
    T) trusted=1 ;;
    *) sed -n '2,13p' "$0"; exit 2 ;;
  esac
done
case $task in
  median | fix) ;;
  *) echo "Unknown task: $task (median or fix)" >&2; exit 2 ;;
esac
if [ "$trusted" = 1 ] && [ "$task" != fix ]; then
  echo '-T applies to the fix task only' >&2
  exit 2
fi

if ! curl -s -o /dev/null -m 5 http://127.0.0.1:18080/health; then
  echo 'Glimmer server is not reachable at 127.0.0.1:18080.' >&2
  exit 1
fi

base=${XDG_STATE_HOME:-$HOME/.local/state}/glimmer-bench
proj=
trap '[ -n "$proj" ] && rm -rf "$proj"' EXIT
stamp=$(date +%Y%m%d-%H%M%S)
status=0

# Shared by the fix task's tests and its hidden checks.
show_fn="local function show(chunks)
  local parts = {}
  for _, c in ipairs(chunks) do
    parts[#parts + 1] = '{' .. table.concat(c, ',') .. '}'
  end
  return table.concat(parts, ' ')
end"

setup_median() {
  cat >"$proj/calc.lua" <<'EOF'
-- Small calculator helpers.
local M = {}

---Sum of a list.
function M.total(list)
  local acc = 0
  for _, v in ipairs(list) do
    acc = acc + v
  end
  return acc
end

---Average of a list; 0 for an empty list.
function M.average(list)
  if #list == 0 then
    return 0
  end
  return M.total(list) / #list
end

return M
EOF
  cat >"$proj/test_calc.lua" <<'EOF'
-- Run with: nvim -l test_calc.lua
local M = dofile('calc.lua')

local function eq(got, want, name)
  if got ~= want then
    error(string.format('%s: expected %s, got %s', name, tostring(want), tostring(got)), 2)
  end
end

eq(M.total({ 1, 2, 3 }), 6, 'total')
eq(M.average({}), 0, 'average of empty list')
eq(M.average({ 2, 4 }), 3, 'average')

print('all tests passed')
EOF
  cat >"$out/prompt.md" <<EOF
In calc.lua, add \`M.median(list)\`: the median of a list of numbers (the
mean of the two middle values when the count is even, 0 for an empty list),
without modifying the caller's list. Add tests to test_calc.lua for odd,
even, empty and unsorted input, keeping the existing tests. Then run the
tests with \`$test_cmd\` and report the result.
EOF
  cat >"$out/verify.lua" <<'EOF'
local M = dofile('calc.lua')
local function eq(got, want, name)
  if got ~= want then
    error(string.format('%s: expected %s, got %s', name, tostring(want), tostring(got)))
  end
end
eq(M.median({ 3, 1, 2 }), 2, 'odd, unsorted')
eq(M.median({ 4, 1, 3, 2 }), 2.5, 'even, unsorted')
eq(M.median({}), 0, 'empty')
eq(M.median({ 7 }), 7, 'single')
local input = { 5, 1, 4 }
M.median(input)
eq(table.concat(input, ','), '5,1,4', 'caller list unchanged')
eq(M.total({ 1, 2, 3 }), 6, 'total kept')
eq(M.average({ 2, 4 }), 3, 'average kept')
print('verified')
EOF
}

# An off-by-one loop bound drops the trailing partial chunk; the failing
# test names the symptom, not the line.
setup_fix() {
  cat >"$proj/calc.lua" <<'EOF'
-- Small list helpers.
local M = {}

---Sum of a list.
function M.total(list)
  local acc = 0
  for _, v in ipairs(list) do
    acc = acc + v
  end
  return acc
end

---Split a list into consecutive chunks of at most `size` items.
function M.chunk(list, size)
  local out = {}
  for i = 1, #list - size + 1, size do
    local c = {}
    for j = i, i + size - 1 do
      c[#c + 1] = list[j]
    end
    out[#out + 1] = c
  end
  return out
end

return M
EOF
  cat >"$proj/test_calc.lua" <<EOF
-- Run with: nvim -l test_calc.lua
local M = dofile('calc.lua')

local function eq(got, want, name)
  if got ~= want then
    error(string.format('%s: expected %s, got %s', name, tostring(want), tostring(got)), 2)
  end
end

$show_fn

eq(M.total({ 1, 2, 3 }), 6, 'total')
eq(show(M.chunk({ 1, 2, 3, 4 }, 2)), '{1,2} {3,4}', 'chunk, even split')
eq(show(M.chunk({ 1, 2, 3, 4, 5 }, 2)), '{1,2} {3,4} {5}', 'chunk, remainder')
eq(show(M.chunk({}, 3)), '', 'chunk, empty')

print('all tests passed')
EOF
  if [ "$trusted" = 1 ]; then
    sed -i 1d "$proj/test_calc.lua" # no "Run with" hint
    printf '#!/bin/sh\n# Project test runner.\nexec nvim -l test_calc.lua "$@"\n' >"$proj/run-tests.sh"
    chmod +x "$proj/run-tests.sh"
    cat >"$out/prompt.md" <<'EOF'
The tests fail. Find and fix the bug in calc.lua without changing
test_calc.lua, run the tests again, and report the cause and the fix.
EOF
  else
  cat >"$out/prompt.md" <<EOF
Running \`$test_cmd\` fails. Find and fix the bug in calc.lua without
changing test_calc.lua, run the tests again, and report the cause and the
fix.
EOF
  fi
  cat >"$out/verify.lua" <<EOF
local M = dofile('calc.lua')
$show_fn
local function eq(got, want, name)
  if got ~= want then
    error(string.format('%s: expected %s, got %s', name, tostring(want), tostring(got)))
  end
end
eq(show(M.chunk({ 1, 2, 3 }, 5)), '{1,2,3}', 'size larger than the list')
eq(show(M.chunk({ 1, 2, 3, 4, 5, 6, 7 }, 3)), '{1,2,3} {4,5,6} {7}', 'remainder of one')
eq(show(M.chunk({ 1, 2, 3, 4, 5, 6 }, 3)), '{1,2,3} {4,5,6}', 'exact split')
eq(show(M.chunk({ 9 }, 1)), '{9}', 'size one')
eq(M.total({ 1, 2, 3 }), 6, 'total kept')
print('verified')
EOF
}

for n in $(seq 1 "$runs"); do
  out=$base/$stamp-$task-$n
  proj=$(mktemp -d /tmp/glimmer-impl.XXXXXX)
  mkdir -p "$out"

  "setup_$task"
  git -C "$proj" init -q
  git -C "$proj" add .
  git -C "$proj" -c user.name=bench -c user.email=bench@localhost commit -qm init
  echo "== $task run $n -> $out (project $proj)"

  rc=0
  if [ "$trusted" = 1 ]; then
    allow=() trust=(GLIMMER_BENCH_TRUST=./run-tests.sh)
  else
    allow=(GLIMMER_BENCH_ALLOW_CMD="$test_cmd") trust=()
  fi
  (cd "$proj" && env GLIMMER_BENCH_PROMPT="$out/prompt.md" GLIMMER_BENCH_OUT="$out" GLIMMER_BENCH_LEVEL=default \
    GLIMMER_BENCH_ALLOW_EDIT=1 "${allow[@]}" "${trust[@]}" \
    timeout 900 nvim --headless -n -i NONE -c "luafile $here/bench.lua") >"$out/nvim.log" 2>&1 || rc=$?
  tail -1 "$out/run.log" 2>/dev/null || echo "   no run.log (nvim exit $rc)"

  cp "$proj/calc.lua" "$proj/test_calc.lua" "$out/"
  git -C "$proj" diff >"$out/diff.patch" || true

  # Hidden checks, independent of the tests Glimmer wrote or ran.
  checks=()
  (cd "$proj" && nvim --headless --clean -l "$out/verify.lua") >"$out/verify.txt" 2>&1 || checks+=("hidden checks failed: $(head -c 200 "$out/verify.txt" | tr '\n' ' ')")
  (cd "$proj" && nvim --headless --clean -l test_calc.lua) >"$out/tests.txt" 2>&1 || checks+=('its own tests fail')
  if [ "$task" = median ]; then
    grep -q 'M.median' "$proj/test_calc.lua" || checks+=('no median tests added')
    grep -q "eq(M.average({ 2, 4 }), 3, 'average')" "$proj/test_calc.lua" || checks+=('existing tests changed')
  else
    git -C "$proj" diff --quiet -- test_calc.lua || checks+=('test_calc.lua was changed')
  fi
  grep -Eq '^[[:space:]]*[0-9]+ \| ' "$proj/calc.lua" "$proj/test_calc.lua" && checks+=('line-number prefix leaked')

  if [ ${#checks[@]} -eq 0 ]; then
    echo "   PASS: hidden checks and the tests pass; tests kept"
  else
    printf '   FAIL: %s\n' "${checks[@]}"
    status=1
  fi
  echo "   approvals: $(grep -c ': accepted' "$out/run.log" || true) accepted, $(grep -c ': rejected' "$out/run.log" || true) rejected"
  grep ': rejected' "$out/run.log" | sed 's/^/     /' || true
  grep -m1 '^Tools:' "$out/stats.txt" 2>/dev/null | cut -c1-220 || true
  grep -m1 '^Totals:' "$out/stats.txt" 2>/dev/null | grep -oE '(^| )requests=[0-9]+|duration_total_ms=[0-9]+' | tr '\n' ' ' || true
  echo

  rm -rf "$proj"
  proj=
done

exit $status
