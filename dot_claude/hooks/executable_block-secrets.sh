#!/usr/bin/env bash
# Claude Code PreToolUse hook for Bash: refuse shell commands that reference
# secret stores or run the 1Password CLI.
#
# This is a tripwire against accidental access, not a security boundary: a
# deliberately obfuscated command can evade string matching. Permission deny
# rules in ~/.claude/settings.json cover the Read/Edit/Grep tools.
#
# Exit 2 blocks the tool call and shows stderr to the model.
set -u

input="$(cat)"
cmd="$(jq -r '.tool_input.command // empty' <<<"$input")" || exit 0
[[ -z "$cmd" ]] && exit 0
cwd="$(jq -r '.cwd // empty' <<<"$input")" || cwd=
[[ -n "$cwd" ]] || cwd="$PWD"

# Paths whose contents must never reach an LLM.
path_re='(\.ssh/|\.gnupg|\.config/op([/"'\''[:space:]]|$)|\.op/|\.config/1Password|\.local/share/keyrings|\.password-store|\.netrc|\.git-credentials|\.docker/config\.json|\.cargo/credentials|\.claude/\.credentials|\.config/gh/hosts|\.aws/credentials|\.kube/config|\.mozilla/|\.config/(chromium|google-chrome)/|_history([[:space:]"'\'';|&)]|$)|id_(rsa|ed25519|ecdsa|dsa)([^.]|$)|\.pem([[:space:]"'\'';|&)]|$))'

# Running, at command position, the 1Password CLI (`op`) or the user's wrappers
# that inject 1Password secrets into a child process's environment.
exec_re='(^|[;&|({`"'\''[:space:]]|\$\()[[:space:]]*((command|exec|env|sudo|xargs)[[:space:]]+)*([^[:space:];&|]*/)?(op|run-with-llm-keys|run-with-avante|gp-nvim)([[:space:];&|)]|$)'

if [[ "$cmd" =~ $path_re ]]; then
  echo "Blocked by ~/.claude/hooks/block-secrets.sh: command references a protected secret path (${BASH_REMATCH[0]}). Do not read, list, copy, or transmit secret material. Ask the user to run it themselves if genuinely needed." >&2
  exit 2
fi
# A `.key` name is a secret only when it could be a file: a path, a
# wildcard, or one that exists in the session directory or in a directory the
# command changes into. Code such as `moment.key)` is none of these.
dirs=("$cwd")
while IFS= read -r dir; do
  dir="${dir/#\~/$HOME}"
  [[ "$dir" == /* ]] || dir="$cwd/$dir"
  dirs+=("$dir")
done < <(grep -oE "(^|[;&|({[:space:]])(cd|pushd)[[:space:]]+('[^']*'|\"[^\"]*\"|[^[:space:];&|)]+)" <<<"$cmd" \
          | sed -E "s/^.*(cd|pushd)[[:space:]]+//; s/^[\"']//; s/[\"']\$//")
key_exists() {
  local d
  for d in "${dirs[@]}"; do [[ -e "$d/$1" ]] && return 0; done
  return 1
}
while IFS= read -r token; do
  [[ -z "$token" ]] && continue
  if [[ "$token" == */* || "$token" == *[*?]* ]] || key_exists "$token"; then
    echo "Blocked by ~/.claude/hooks/block-secrets.sh: command references a key file ($token). Do not read, list, copy, or transmit secret material. Ask the user to run it themselves if genuinely needed." >&2
    exit 2
  fi
done < <(grep -oE "[^[:space:]\"'();|&<>=,]+\.key([[:space:]\"';|&)]|\$)" <<<"$cmd" \
          | sed -E "s/[[:space:]\"';|&)]\$//")
if [[ "$cmd" =~ $exec_re ]]; then
  echo "Blocked by ~/.claude/hooks/block-secrets.sh: running the 1Password CLI or a secret-injecting wrapper (${BASH_REMATCH[0]}) is not allowed for an assistant." >&2
  exit 2
fi
exit 0
