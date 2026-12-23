#!/usr/bin/env bash
# Claude Code PreToolUse hook for the firefox-devtools MCP tools.
#
# The MCP server only attaches to an already-running Firefox (Marionette on
# 127.0.0.1:2828). If none is listening, ask on the desktop whether to start
# one (~/.local/bin/firefox-mcp-start), then let the tool call proceed.
# Without a graphical session or zenity, deny the call and tell the model to
# ask the user in chat instead.
#
# Prints nothing when Firefox is ready, so the normal permission flow applies.
set -u

cat >/dev/null # tool input is not needed

PORT=2828
START="$HOME/.local/bin/firefox-mcp-start"

listening() {
  (exec 3<>"/dev/tcp/127.0.0.1/${PORT}") 2>/dev/null
}

deny() {
  jq -n --arg reason "$1" '{hookSpecificOutput: {
    hookEventName: "PreToolUse",
    permissionDecision: "deny",
    permissionDecisionReason: $reason
  }}'
  exit 0
}

listening && exit 0

# One prompt at a time when several browser tools are called together.
exec 9>"${XDG_RUNTIME_DIR:-/tmp}/firefox-mcp-gate.lock"
flock 9
listening && exit 0

if [[ -z "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ]] || ! command -v zenity >/dev/null 2>&1; then
  deny "Firefox for the browser tools is not running (no Marionette on 127.0.0.1:${PORT}). Ask the user whether to start it; if they agree, run: firefox-mcp-start, then retry the tool."
fi

if ! zenity --question --title="Claude: browser tools" \
  --text="Claude wants to use Firefox, but the agent browser is not running.\n\nStart it now?" \
  --ok-label="Start Firefox" --cancel-label="No" --timeout=60 >/dev/null 2>&1; then
  deny "The user declined to start Firefox for the browser tools (or did not answer). Do not retry browser tools unless the user asks."
fi

if ! err="$("$START" 2>&1)"; then
  deny "Starting Firefox failed: ${err}"
fi
exit 0
