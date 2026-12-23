#!/usr/bin/env bash
# Check that Glimmer edits files correctly from numbered read_file output.
#
#   scripts/glimmer-eval/run-edit-check.sh [-n RUNS]
#
# In Glimmer chats read_file results are numbered ("12 | code"); an edit
# must not copy those prefixes. Each run creates a throwaway git project in
# /tmp (outside trusted roots, so Glimmer reads with read_file), asks for a
# rename across a small Lua file, and verifies the result: the old name is
# gone, the new one is defined and called, no line-number prefixes leaked,
# nothing else changed, and the file still parses. Only edit_file inside
# the project is approved (see bench.lua). Results go to
# $XDG_STATE_HOME/glimmer-bench/<time>-edit-<n>/.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
runs=1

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
  out=$base/$stamp-edit-$n
  proj=$(mktemp -d /tmp/glimmer-edit.XXXXXX)
  mkdir -p "$out"

  cat >"$proj/calc.lua" <<'EOF'
-- Small calculator helpers.
local M = {}

---Add two numbers.
---@param a number
---@param b number
---@return number
function M.add_numbers(a, b)
  return a + b
end

---Multiply two numbers.
function M.multiply(a, b)
  return a * b
end

---Sum of a list, using add_numbers.
function M.total(list)
  local acc = 0
  for _, v in ipairs(list) do
    acc = M.add_numbers(acc, v)
  end
  return acc
end

---Average of a list.
function M.average(list)
  if #list == 0 then
    return 0
  end
  return M.total(list) / #list
end

---Increment by one.
function M.increment(x)
  return M.add_numbers(x, 1)
end

return M
EOF
  git -C "$proj" init -q
  git -C "$proj" add calc.lua
  git -C "$proj" -c user.name=bench -c user.email=bench@localhost commit -qm init

  cat >"$out/prompt.md" <<'EOF'
In calc.lua, rename the function `add_numbers` to `sum`: change its
definition, its two call sites and the comment that mentions it. Read the
file with read_file first, then make the changes with edit_file. Change
nothing else, and do not run commands.
EOF
  echo "== edit run $n -> $out (project $proj)"

  rc=0
  (cd "$proj" && GLIMMER_BENCH_PROMPT=$out/prompt.md GLIMMER_BENCH_OUT=$out GLIMMER_BENCH_LEVEL=default \
    GLIMMER_BENCH_ALLOW_EDIT=1 timeout 900 nvim --headless -n -i NONE -c "luafile $here/bench.lua") >"$out/nvim.log" 2>&1 || rc=$?
  tail -1 "$out/run.log" 2>/dev/null || echo "   no run.log (nvim exit $rc)"

  cp "$proj/calc.lua" "$out/calc.lua"
  git -C "$proj" diff >"$out/diff.patch" || true

  # The expected file: every add_numbers replaced by sum, nothing else.
  expected=$(git -C "$proj" show HEAD:calc.lua | sed 's/add_numbers/sum/g')
  checks=()
  grep -q 'add_numbers' "$proj/calc.lua" && checks+=('old name remains')
  grep -Eq '^[[:space:]]*[0-9]+ \| ' "$proj/calc.lua" && checks+=('line-number prefix leaked')
  nvim --headless --clean -l /dev/stdin <<<"assert(loadfile('$proj/calc.lua'))" >/dev/null 2>&1 || checks+=('does not parse')
  [ "$(cat "$proj/calc.lua")" = "$expected" ] || checks+=('differs from the expected rename')

  if [ ${#checks[@]} -eq 0 ]; then
    echo "   PASS: rename correct, no prefixes, parses, nothing else changed"
  else
    printf '   FAIL: %s\n' "${checks[@]}"
    status=1
  fi
  echo "   edit_file approvals accepted: $(grep -c 'edit_file .*: accepted' "$out/run.log" || true)"
  grep -m1 '^Tools:' "$out/stats.txt" 2>/dev/null | cut -c1-200 || true

  rm -rf "$proj"
  proj=
done

exit $status
