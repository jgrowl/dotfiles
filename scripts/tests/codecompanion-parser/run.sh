#!/usr/bin/env bash
# Regression suite for the CodeCompanion Markdown parser correction.
#
#   scripts/tests/codecompanion-parser/run.sh
#
# 1. Negative control: a harness with a deliberately failing assertion
#    must exit non-zero, proving failures are detected.
# 2. Real parser suite: the installed CodeCompanion (real Chat,
#    parser.messages, builder) plus the chezmoi source module, in a
#    headless Neovim with HTTP blocked. No model requests are made.
#
# Exit status is non-zero if anything fails. The Neovim exit status is
# captured immediately, before any log filtering.
set -uo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd -- "$here/../../.." && pwd)"
cc="${CODECOMPANION_DIR:-$HOME/.local/share/nvim/lazy/codecompanion.nvim}"
timeout_bin="$(command -v timeout || echo true)"

tmp="$(mktemp -d)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

status=0

echo "== negative control (harness must detect a failing assertion)"
cat > "$tmp/negative-control.lua" <<'LUA'
print("control: deliberate failure")
vim.cmd("cquit 1")
LUA
"$timeout_bin" 30 nvim --headless --clean -u NONE -l "$tmp/negative-control.lua" >"$tmp/control.log" 2>&1
control_status=$?
if ((control_status == 0)); then
  echo "FAIL  negative control exited 0; harness cannot detect failures"
  status=1
else
  echo "ok    negative control exited $control_status (expected non-zero)"
fi

echo "== parser regression (real CodeCompanion at $cc)"
cd "$repo" || exit 1
CODECOMPANION_DIR="$cc" "$timeout_bin" 120 nvim --headless --clean -u NONE \
  -l "$here/parser-regression.lua" >"$tmp/parser.log" 2>&1
parser_status=$?
cat "$tmp/parser.log"
if ((parser_status != 0)); then
  echo "FAIL  parser regression exited $parser_status"
  status=1
fi

if ((status)); then
  echo "RESULT: FAILED"
else
  echo "RESULT: all passed"
fi
exit "$status"
