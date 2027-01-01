#!/usr/bin/env bash
# Checks for this repository that are safe to run in a dev-podman sandbox
# (profile `dotfiles`) or anywhere else without touching $HOME:
#
#   scripts/tests/sandbox-checks.sh           render + syntax checks
#   scripts/tests/sandbox-checks.sh --full    also the Neovim/Lua suites (run-all.sh)
#
# 1. Renders the whole source with chezmoi into a temporary directory, using
#    synthetic machine data (desktop, AMD GPU, no private values), so every
#    template must evaluate. Nothing is applied: --destination, --config,
#    --cache and --persistent-state all point into the temporary directory.
#    Templates can run commands (`output`); run this only on a trusted host
#    checkout or inside the sandbox.
# 2. Syntax of the rendered shell scripts (bash -n / zsh -n / sh -n),
#    ShellCheck errors (-S error), Lua syntax (luacheck, syntax errors only),
#    JSON and TOML files.
# Exit status is non-zero if anything fails. Missing tools are skipped.
set -uo pipefail

# The repository: two levels above this script, or the current directory
# when the script is read from stdin (bash -s).
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  src="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
else
  src="$PWD"
fi
[ -f "$src/.chezmoiignore" ] || { echo "sandbox-checks: $src is not the dotfiles repository" >&2; exit 2; }
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
pass=0 fail=0 skip=0
ok() { pass=$((pass + 1)); echo "PASS $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && sed 's/^/     /' <<<"$2" | head -20; }
skipped() { skip=$((skip + 1)); echo "SKIP $1"; }
has() { command -v "$1" >/dev/null 2>&1; }

cp "$src/scripts/tests/sandbox-data.toml" "$tmp/chezmoi.toml"

out="$tmp/home"
mkdir -p "$out"
if ! has chezmoi; then
  skipped "chezmoi render (chezmoi not installed)"
elif log="$(chezmoi --source "$src" --destination "$out" --config "$tmp/chezmoi.toml" \
              --cache "$tmp/cache" --persistent-state "$tmp/state.boltdb" --no-tty \
              archive --format tar 2>&1 > "$tmp/render.tar")" && tar -xf "$tmp/render.tar" -C "$out"; then
  ok "chezmoi renders every template ($(tar -tf "$tmp/render.tar" | wc -l) entries)"
else
  bad "chezmoi render" "$log"
fi

# Rendered scripts: syntax by shebang.
n=0 errs=""
while IFS= read -r -d '' f; do
  first="$(head -c 80 "$f" | head -1)"
  case "$first" in
    '#!'*zsh*) has zsh && { zsh -n "$f" 2>>"$tmp/sh.err" || errs+="$f"$'\n'; } ;;
    '#!'*bash*) bash -n "$f" 2>>"$tmp/sh.err" || errs+="$f"$'\n' ;;
    '#!'*/sh*|'#!'*dash*) sh -n "$f" 2>>"$tmp/sh.err" || errs+="$f"$'\n' ;;
    *) continue ;;
  esac
  n=$((n + 1))
done < <(find "$out" -type f -print0)
for rc in .zshrc .zshenv .bashrc .profile; do
  [ -f "$out/$rc" ] || continue
  case "$rc" in .zsh*) has zsh && { zsh -n "$out/$rc" 2>>"$tmp/sh.err" || errs+="$rc"$'\n'; } ;;
                 *) bash -n "$out/$rc" 2>>"$tmp/sh.err" || errs+="$rc"$'\n' ;; esac
  n=$((n + 1))
done
[ -z "$errs" ] && ok "shell syntax of $n rendered scripts and startup files" || bad "shell syntax" "$errs$(cat "$tmp/sh.err")"

if has shellcheck; then
  mapfile -d '' scripts < <(find "$out" "$src/scripts" -type f \( -name '*.sh' -o -perm -u+x \) -not -path '*/.git/*' \
    -exec sh -c 'head -c 64 "$1" | head -1 | grep -qE "^#!.*[/ ](ba|da)?sh( |$)"' _ {} \; -print0)
  if log="$(shellcheck -S error "${scripts[@]}" 2>&1)"; then ok "shellcheck -S error (${#scripts[@]} scripts)"
  else bad "shellcheck -S error" "$log"; fi
else
  skipped "shellcheck (not installed)"
fi

if has luacheck; then
  # Syntax errors only (codes 0xx); style warnings are not enforced here.
  if log="$(luacheck --only 0 -q "$src/dot_config/nvim" 2>&1)"; then ok "Lua syntax (luacheck)"
  else bad "Lua syntax" "$log"; fi
else
  skipped "luacheck (not installed)"
fi

errs=""
while IFS= read -r -d '' f; do
  case "$f" in
    *.json) python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$f" 2>/dev/null || errs+="$f"$'\n' ;;
    *.toml) python3 -I -c 'import tomllib,sys; tomllib.load(open(sys.argv[1],"rb"))' "$f" 2>/dev/null || errs+="$f"$'\n' ;;
  esac
done < <(find "$out" -type f \( -name '*.json' -o -name '*.toml' \) -print0)
[ -z "$errs" ] && ok "rendered JSON and TOML parse" || bad "JSON/TOML" "$errs"

if python3 -I -c 'import yaml' 2>/dev/null; then
  errs=""
  while IFS= read -r -d '' f; do
    python3 -I -c 'import yaml,sys; list(yaml.safe_load_all(open(sys.argv[1])))' "$f" 2>/dev/null || errs+="$f"$'\n'
  done < <(find "$src" -path "$src/.git" -prune -o -type f \( -name '*.yml' -o -name '*.yaml' \) -print0)
  [ -z "$errs" ] && ok "YAML parses" || bad "YAML" "$errs"
else
  skipped "YAML (python3-yaml not installed)"
fi

if [ "${1:-}" = "--full" ]; then
  if bash "$src/scripts/tests/run-all.sh"; then ok "run-all.sh"; else bad "run-all.sh"; fi
fi

echo "RESULT $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
