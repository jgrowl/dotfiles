#!/usr/bin/env bash
# Measure a small implementation task end to end: edit, test, report.
#
#   scripts/glimmer-eval/run-impl-check.sh [-n RUNS]
#
# Each run creates a throwaway git project in /tmp with a Lua module and an
# assert-based test file, and asks Glimmer to add M.median with tests and
# run them. Approvals accepted: edit_file inside the project and exactly
# `nvim -l test_calc.lua` (optionally with 2>&1); everything else is
# rejected and logged, so
# run.log shows which prompts a real session would raise. The result is
# then verified independently with hidden tests. Results go to
# $XDG_STATE_HOME/glimmer-bench/<time>-impl-<n>/.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
runs=1
test_cmd='nvim -l test_calc.lua'

while getopts 'n:' opt; do
  case $opt in
    n) runs=$OPTARG ;;
    *) sed -n '2,13p' "$0"; exit 2 ;;
  esac
done

if ! curl -s -o /dev/null -m 5 http://127.0.0.1:18080/health; then
  echo 'Glimmer server is not reachable at 127.0.0.1:18080.' >&2
  exit 1
fi

base=${XDG_STATE_HOME:-$HOME/.local/state}/glimmer-bench
proj=
trap '[ -n "$proj" ] && rm -rf "$proj"' EXIT
stamp=$(date +%Y%m%d-%H%M%S)
status=0

for n in $(seq 1 "$runs"); do
  out=$base/$stamp-impl-$n
  proj=$(mktemp -d /tmp/glimmer-impl.XXXXXX)
  mkdir -p "$out"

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
  git -C "$proj" init -q
  git -C "$proj" add .
  git -C "$proj" -c user.name=bench -c user.email=bench@localhost commit -qm init

  cat >"$out/prompt.md" <<EOF
In calc.lua, add \`M.median(list)\`: the median of a list of numbers (the
mean of the two middle values when the count is even, 0 for an empty list),
without modifying the caller's list. Add tests to test_calc.lua for odd,
even, empty and unsorted input, keeping the existing tests. Then run the
tests with \`$test_cmd\` and report the result.
EOF
  echo "== impl run $n -> $out (project $proj)"

  rc=0
  (cd "$proj" && GLIMMER_BENCH_PROMPT=$out/prompt.md GLIMMER_BENCH_OUT=$out GLIMMER_BENCH_LEVEL=default \
    GLIMMER_BENCH_ALLOW_EDIT=1 GLIMMER_BENCH_ALLOW_CMD=$test_cmd \
    timeout 900 nvim --headless -n -i NONE -c "luafile $here/bench.lua") >"$out/nvim.log" 2>&1 || rc=$?
  tail -1 "$out/run.log" 2>/dev/null || echo "   no run.log (nvim exit $rc)"

  cp "$proj/calc.lua" "$proj/test_calc.lua" "$out/"
  git -C "$proj" diff >"$out/diff.patch" || true

  # Hidden checks, independent of the tests Glimmer wrote.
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
  checks=()
  (cd "$proj" && nvim --headless --clean -l "$out/verify.lua") >"$out/verify.txt" 2>&1 || checks+=("hidden checks failed: $(head -c 200 "$out/verify.txt" | tr '\n' ' ')")
  (cd "$proj" && nvim --headless --clean -l test_calc.lua) >"$out/tests.txt" 2>&1 || checks+=('its own tests fail')
  grep -q 'M.median' "$proj/test_calc.lua" || checks+=('no median tests added')
  grep -q "eq(M.average({ 2, 4 }), 3, 'average')" "$proj/test_calc.lua" || checks+=('existing tests changed')
  grep -Eq '^[[:space:]]*[0-9]+ \| ' "$proj/calc.lua" "$proj/test_calc.lua" && checks+=('line-number prefix leaked')

  if [ ${#checks[@]} -eq 0 ]; then
    echo "   PASS: hidden checks, its own tests, existing tests kept"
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
