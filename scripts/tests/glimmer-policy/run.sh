#!/usr/bin/env bash
# Regression tests for the Glimmer tool approval policy.
#
#   scripts/tests/glimmer-policy/run.sh            run all suites
#   scripts/tests/glimmer-policy/run.sh --keep     keep the temp workspaces
#
# 1. Upgrade tripwires: the installed CodeCompanion still has the behaviour
#    the policy relies on.
# 2. Policy suite: the module in the chezmoi source tree, in throwaway git
#    workspaces (nvim --clean).
# 3. Config suite: the deployed Neovim config with the installed CodeCompanion.
# 4. Navigation suite: the source codecompanion.lua under mocked Neovim/LSP.
#
# Makes no model requests and changes nothing outside a temp directory.
# Exit status is non-zero if anything fails.
set -uo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd -- "$here/../../.." && pwd)"
cc="${CODECOMPANION_DIR:-$HOME/.local/share/nvim/lazy/codecompanion.nvim}"
keep=0
[[ "${1:-}" == "--keep" ]] && keep=1

tmp="$(mktemp -d)"
cleanup() { ((keep)) && echo "workspaces kept in $tmp" || rm -rf "$tmp"; }
trap cleanup EXIT
status=0

echo "== CodeCompanion $(git -C "$cc" describe --tags 2>/dev/null || echo '?') at $cc"

# --- 1. Upgrade tripwires ---------------------------------------------------
tripwire() { # description, file (relative to lua/codecompanion), fixed string
  if grep -qF -- "$3" "$cc/lua/codecompanion/$2" 2>/dev/null; then
    echo "ok    $1"
  else
    echo "FAIL  $1  (expected in $2: $3)"
    status=1
  fi
}
echo "== upgrade tripwires"
tripwire "orchestrator calls a function require_approval_before per tool call" \
  interactions/chat/tools/orchestrator.lua 'type(require_approval_before) == "function"'
tripwire "approval hook receives the tool and the tools object (tools.chat)" \
  interactions/chat/tools/orchestrator.lua 'require_approval_before(self.tool, self.tools)'
tripwire "run_command executes through sh -c" utils/os.lua '"-c"'
tripwire "grep_search returns path:line only" \
  interactions/chat/tools/builtin/grep_search.lua 'fmt("%s:%d", file_path, line_number)'
tripwire "grep_search is rooted at the cwd" \
  interactions/chat/tools/builtin/grep_search.lua 'table.insert(cmd, cwd)'
tripwire "read_file line ranges are zero-based (glimmer.md says so)" \
  interactions/chat/tools/builtin/read_file.lua 'zero-based first line'
tripwire "adapter switches fire the ChatAdapter event" \
  interactions/chat/init.lua 'utils.fire("ChatAdapter", { bufnr = self.bufnr, adapter = adapters.make_safe(self.adapter) })'
tripwire "change_adapter takes a table with an adapter key" \
  interactions/chat/init.lua 'function Chat:change_adapter(args)'
tripwire "approval modes can be reset per chat" \
  interactions/chat/tools/approvals.lua 'function Approvals:reset(bufnr)'
tripwire "edits skip the diff review only when approved or diffs are disabled" \
  interactions/chat/tools/builtin/helpers/diff.lua 'if opts.approved or diff_enabled == false or opts.require_confirmation_after == false then'
tripwire "rules enabled() is called with the chat (Glimmer rule groups)" \
  interactions/shared/rules/helpers.lua 'return enabled(chat)'
tripwire "rules can be added to a chat from a group config (Glimmer rule groups)" \
  interactions/shared/rules/init.lua 'function Rules.add_to_chat_from_config(chat, args)'
tripwire "default MCP servers attach through helpers.start_mcp_servers (Glimmer skips it)" \
  interactions/chat/init.lua 'helpers.start_mcp_servers(chat, servers_to_add)'
tripwire "context management triggers scale the model context_window (Glimmer budget)" \
  interactions/chat/helpers/context.lua 'trigger = math.floor(trigger * context_window)'
tripwire "the send limit prefers max_prompt_tokens over context_window (Glimmer budget)" \
  adapters/shared.lua 'fields = { "max_prompt_tokens", "context_window" }'
tripwire "read_file results keep the header the Glimmer output limit parses" \
  interactions/chat/tools/builtin/read_file.lua '"Read file `%s` from lines %s (%d lines total):\n%s",'
tripwire "on_tool_output callbacks can adjust tool output (Glimmer read_file limit)" \
  interactions/chat/init.lua 'local content = tool_output.content'
tripwire "on_completed reports the turn status (Glimmer automatic continuation)" \
  interactions/chat/init.lua 'self:dispatch("on_completed", { status = status, error = opts.error })'
tripwire "on_before_submit fires for non-automatic submits (Glimmer automatic continuation)" \
  interactions/chat/init.lua 'if self:dispatch_cancellable("on_before_submit", { adapter = safe_adapter }) then'
tripwire "ToolFinished event carries the tool name (Glimmer tool statistics)" \
  interactions/chat/tools/orchestrator.lua 'utils.fire("ToolFinished", {'
tripwire "tool output is dispatched to on_tool_output callbacks (Glimmer output sizes)" \
  interactions/chat/init.lua 'self:dispatch("on_tool_output", tool_output)'
tripwire "/fetch stores the URL in the message context (Glimmer untrusted chats)" \
  interactions/chat/slash_commands/builtin/fetch.lua '{ context = { id = id, url = opts.url }, visible = false }'
tripwire "message context is kept on the message (Glimmer untrusted chats)" \
  interactions/chat/init.lua 'message.context = opts.context'
tripwire "MCP tool options start from the server's tool_defaults (Glimmer untrusted chats)" \
  mcp/tool_bridge.lua 'client.cfg.tool_defaults or {}'
tripwire "MCP tool names are server-prefixed (Glimmer treats unknown tools as external)" \
  mcp/tool_bridge.lua 'fmt("%s_%s", client.name, mcp_tool.name)'
tripwire "Always-accept grants live in the approvals cache that reset clears (Glimmer untrusted chats)" \
  interactions/chat/tools/approvals.lua 'approved[bufnr][args.tool_name] = true'
tripwire "tool errors set tools.status before the tool is finalized (Glimmer tool statistics)" \
  interactions/chat/tools/orchestrator.lua 'self.tools.status = self.tools.constants.STATUS_ERROR'
tripwire "default MCP servers also start globally (@{mcp:...} opt-in stays available)" \
  interactions/chat/init.lua 'require("codecompanion.mcp").start_servers()'

# --- workspaces ---------------------------------------------------------------
gitq() { git -c user.name=test -c user.email=test@example.invalid -c init.defaultBranch=main "$@"; }
echo outside > "$tmp/outside.txt"

ws="$tmp/ws" # secrets present but gitignored; symlink leaving the workspace
mkdir -p "$ws/src" "$ws/config"
printf 'fn main() {\n    println!("hi");\n}\n' > "$ws/src/main.rs"
printf '.env\nconfig/secrets.yaml\n' > "$ws/.gitignore"
printf 'TOKEN=not-a-real-token\npassword=fake\n' > "$ws/.env"
printf 'password: fake\n' > "$ws/config/secrets.yaml"
ln -s /etc "$ws/link_out"
(cd "$ws" && gitq init -q && gitq add src .gitignore && gitq commit -qm init)

tr="$tmp/tracked" # committed secrets file with an uncommitted change
mkdir -p "$tr/src" "$tr/config"
printf 'fn main() {}\n' > "$tr/src/main.rs"
printf 'password: fake\n' > "$tr/config/secrets.yaml"
(cd "$tr" && gitq init -q && gitq add . && gitq commit -qm init)
printf 'password: changed-fake\n' > "$tr/config/secrets.yaml"

hi="$tmp/history" # secret committed once, then deleted
mkdir -p "$hi/src" "$hi/config"
printf 'fn main() {}\n' > "$hi/src/main.rs"
printf 'password: fake\n' > "$hi/config/secrets.yaml"
(cd "$hi" && gitq init -q && gitq add . && gitq commit -qm init && gitq rm -q config/secrets.yaml && gitq commit -qm 'remove secret')

pr="$tmp/precise" # sensitive-named file committed once; later changes touch src only
mkdir -p "$pr/src" "$pr/hooks"
printf 'fn main() {}\n' > "$pr/src/main.rs"
printf '#!/bin/sh\nexit 0\n' > "$pr/hooks/block-secrets.sh"
(cd "$pr" && gitq init -q && gitq add . && gitq commit -qm init)
printf 'fn main() { println!("a"); }\n' > "$pr/src/main.rs"
(cd "$pr" && gitq commit -qam 'change src')
printf 'fn main() { println!("b"); }\n' > "$pr/src/main.rs"

rn="$tmp/renamed" # a sensitive file renamed to an innocuous name
mkdir -p "$rn/src" "$rn/config"
printf 'fn main() {}\n' > "$rn/src/main.rs"
printf 'password: fake\n' > "$rn/config/secrets.yaml"
(cd "$rn" && gitq init -q && gitq add . && gitq commit -qm init && gitq mv config/secrets.yaml config/settings.yaml && gitq commit -qm rename)

# --- 2. Policy suite (source module) -----------------------------------------
echo "== policy suite (source: dot_config/nvim/lua/config/glimmer_tools.lua)"
(cd "$ws" && GLIMMER_SRC_LUA="$repo/dot_config/nvim/lua" GLIMMER_TEST_DIR="$tmp" \
  nvim --headless --clean -c "luafile $here/policy_test.lua" >/dev/null 2>&1) || status=1
grep -E '^FAIL|checks, ' "$tmp/policy.txt" 2>/dev/null || { echo "FAIL  policy suite did not run"; status=1; }

# --- 4. Navigation suite (source codecompanion.lua, mocked) -----------------
# The test stubs `vim` itself, so run it under nvim --clean with the real
# `vim` global cleared first; it then dofiles the source plugin file.
# A bare `-c 'qa!'` would exit 0 even after a Lua error, so the script is
# run under pcall and any failure exits non-zero; the marker check below
# additionally requires a positive assertion-completion count, so a run
# that errors before printing the marker (or prints "0 assertions passed")
# cannot be mistaken for success.
echo "== navigation suite (source: dot_config/nvim/lua/plugins/codecompanion.lua + config/glimmer_navigation.lua)"
(cd "$ws" && nvim --headless --clean \
  -c "lua vim=nil; arg={'$repo/dot_config/nvim/lua/plugins/codecompanion.lua','$repo/dot_config/nvim/lua/config/glimmer_navigation.lua'}; local ok, err = pcall(dofile, '$here/glimmer-nav-regression.lua'); if not ok then io.stderr:write('Lua error: ' .. tostring(err) .. '\n'); os.exit(1) end" \
  -c 'qa!' > "$tmp/navigation.txt" 2>&1)
nav_status=$?
if ((nav_status != 0)); then
  echo "FAIL  navigation suite exited $nav_status"
  sed 's/^/      /' "$tmp/navigation.txt" 2>/dev/null
  status=1
fi
if ! grep -Eq '^[1-9][0-9]* assertions passed' "$tmp/navigation.txt" 2>/dev/null; then
  echo "FAIL  navigation suite did not report a positive assertion count"
  status=1
else
  grep -Eo '^[0-9]+ assertions passed' "$tmp/navigation.txt"
fi

# --- 3. Config suite (deployed config) ---------------------------------------
echo "== config suite (deployed ~/.config/nvim)"
if command -v chezmoi >/dev/null && [[ -n "$(chezmoi status ~/.config/nvim 2>/dev/null)" ]]; then
  echo "note  ~/.config/nvim differs from the chezmoi source; this tests the deployed files:"
  chezmoi status ~/.config/nvim | sed 's/^/      /'
fi
(cd "$ws" && GLIMMER_TEST_DIR="$tmp" nvim --headless -c "luafile $here/config_test.lua" >/dev/null 2>&1) || status=1
grep -E '^FAIL|failures$' "$tmp/config.txt" 2>/dev/null || { echo "FAIL  config suite did not run"; status=1; }

if ((status)); then
  echo "RESULT: FAILED (details: rerun with --keep and read policy.txt / config.txt / navigation.txt)"
else
  echo "RESULT: all passed"
fi
exit "$status"
