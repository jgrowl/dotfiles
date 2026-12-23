#!/usr/bin/env bash
# Regression test for scripts/glimmer-eval/check-citations.lua.
#
#   scripts/tests/glimmer-eval/run.sh
#
# Builds a throwaway git project and a synthetic answer covering every
# verdict, then compares the checker's report and exit status with the
# expected values. Makes no model requests; changes nothing outside a
# temporary directory.
set -uo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd -- "$here/../../.." && pwd)"
checker="$repo/scripts/glimmer-eval/check-citations.lua"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

proj="$tmp/proj"
mkdir -p "$proj/lua/config" "$proj/other/config"
{
  echo 'local M = {}'
  echo ''
  echo '---Maximum completed requests retained per chat.'
  echo 'M.MAX_PER_CHAT = 50'
  echo ''
  echo 'function M.record(chat, entry)'
  echo '  if not valid_chat(chat) then'
  echo '    return nil'
  echo '  end'
  echo 'end'
  echo ''
  echo 'return M'
} > "$proj/lua/config/stats.lua"
printf 'local x = 1\n' > "$proj/lua/config/shared.lua"
printf 'local y = 2\n' > "$proj/other/config/shared.lua"
printf 'untracked = true\n' > "$proj/lua/config/untracked.lua"
git -C "$proj" init -q
git -C "$proj" add lua/config/stats.lua lua/config/shared.lua other/config/shared.lua

cat > "$tmp/answer.md" <<'EOF'
# Findings

1. Retention is `M.MAX_PER_CHAT = 50` at lua/config/stats.lua:4.
2. Recording starts at `stats.lua:6` with `function M.record(chat, entry)`.
3. The guard is at `lua/config/stats.lua` lines 7–9: `if not valid_chat(chat) then`.
4. Wrong offset: `M.MAX_PER_CHAT = 50` is defined at lua/config/stats.lua:6.
5. Invented code: `M.MAX_RETAINED = 25` at lua/config/stats.lua:4.
6. Plain location lua/config/stats.lua#L10-L12 with no anchor.
7. Past EOF: lua/config/stats.lua:40-45 holds the cleanup.
8. Ambiguous basename shared.lua:1 and untracked lua/config/untracked.lua:1.
9. A URL https://example.com/app.js:10 is not a citation.
10. Wrong lines for elided code: `function M.record ... end` at lua/config/stats.lua:4-5.

The record function (lua/config/stats.lua:5-7):

```lua
function M.record(chat, entry)
```
EOF

cat > "$tmp/expected.txt" <<'EOF'
ok           answer:3  lua/config/stats.lua:4  anchor `M.MAX_PER_CHAT = 50`
ok           answer:4  lua/config/stats.lua:6  anchor `function M.record(chat, entry)`
ok           answer:5  lua/config/stats.lua:7-9  anchor `if not valid_chat(chat) then`
offset       answer:6  lua/config/stats.lua:6  `M.MAX_PER_CHAT = 50` is at line 4 (-2)
anchor_miss  answer:7  lua/config/stats.lua:4  `M.MAX_RETAINED = 25` not in file
in_range     answer:8  lua/config/stats.lua:10-12
out_of_range answer:9  lua/config/stats.lua:40-45  file has 12 lines
unresolved   answer:10  shared.lua:1  ambiguous
unresolved   answer:10  lua/config/untracked.lua:1  not tracked
anchor_miss  answer:12  lua/config/stats.lua:4-5  `function M.record ... end` not in file
ok           answer:14  lua/config/stats.lua:5-7  anchor `function M.record(chat, entry)`
citations=11 ok=4 in_range=1 offset=1 anchor_miss=2 out_of_range=1 unresolved=2
anchored accuracy: 4/7 (57%)
EOF

(cd "$tmp" && nvim --headless --clean -l "$checker" "$tmp/answer.md" "$proj" > "$tmp/actual.txt" 2>&1)
rc=$?
status=0

if ((rc != 1)); then
  echo "FAIL  expected exit status 1 for an answer with bad citations, got $rc"
  status=1
fi

if ! diff -u "$tmp/expected.txt" "$tmp/actual.txt"; then
  echo "FAIL  report differs from expected"
  status=1
fi

# The second line quotes code in a double-backtick span with prose
# between spans; only the code is an anchor.
printf '# Clean\nSee `M.MAX_PER_CHAT = 50` at lua/config/stats.lua:4.\n- `lua/config/stats.lua:6` — `` `function M.record(chat, entry)` `` records a request for the chat.\n- Guard across lines lua/config/stats.lua:7-9: `if not valid_chat(chat) then return nil end`.\n- Elided lua/config/stats.lua:6-9: `function M.record(chat, entry) ... end`.\n' > "$tmp/clean.md"
(cd "$tmp" && nvim --headless --clean -l "$checker" "$tmp/clean.md" "$proj" > "$tmp/clean.txt" 2>&1)
rc=$?

if ((rc != 0)) || ! grep -qx 'citations=4 ok=4 in_range=0 offset=0 anchor_miss=0 out_of_range=0 unresolved=0' "$tmp/clean.txt"; then
  echo "FAIL  clean answer: exit $rc"
  cat "$tmp/clean.txt"
  status=1
fi

(nvim --headless --clean -l "$checker" > /dev/null 2>&1)
rc=$?

if ((rc != 2)); then
  echo "FAIL  missing arguments should exit 2, got $rc"
  status=1
fi

if ((status)); then
  echo "RESULT: FAILED"
else
  echo "RESULT: all passed (report, exit statuses 1/0/2)"
fi
exit "$status"
