#!/usr/bin/env bash
# Conditional rule groups for Glimmer chats, in real Neovim.
#
#   scripts/tests/glimmer-rules/run.sh
#
# Copies the deployed ~/.config/nvim to a temporary XDG_CONFIG_HOME and
# overlays the chezmoi source Lua modules, so the source plugin spec is
# tested with the installed CodeCompanion without deploying anything.
# (lazy.nvim loads specs with its own loader, so package.preload cannot
# substitute plugins/codecompanion.lua.) Fixture projects are temporary.
# Makes no model requests. Exit status is non-zero on any failure.
set -uo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd -- "$here/../../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/config" "$tmp/cargo/src" "$tmp/leptos/app/src"
cp -a "$HOME/.config/nvim" "$tmp/config/nvim"
for f in plugins/codecompanion.lua config/glimmer_navigation.lua config/glimmer_stats.lua \
  config/glimmer_instrumentation.lua config/glimmer_tools.lua config/codecompanion_parser.lua; do
  cp "$repo/dot_config/nvim/lua/$f" "$tmp/config/nvim/lua/$f"
done

printf '[package]\nname = "demo"\nversion = "0.1.0"\nedition = "2021"\n' > "$tmp/cargo/Cargo.toml"
printf 'fn main() {}\n' > "$tmp/cargo/src/main.rs"

# Workspace whose root manifest does not mention leptos; only the lockfile does.
printf '[workspace]\nmembers = ["app"]\n' > "$tmp/leptos/Cargo.toml"
printf '[[package]]\nname = "app"\nversion = "0.1.0"\n\n[[package]]\nname = "leptos"\nversion = "0.8.0"\n' > "$tmp/leptos/Cargo.lock"
printf '# Fixture project rules\n' > "$tmp/leptos/CLAUDE.md"
printf '[package]\nname = "app"\nversion = "0.1.0"\n' > "$tmp/leptos/app/Cargo.toml"

out="$tmp/result.txt"
XDG_CONFIG_HOME="$tmp/config" GLIMMER_REPO="$repo" GLIMMER_CARGO="$tmp/cargo" GLIMMER_LEPTOS="$tmp/leptos" \
  GLIMMER_OUT="$out" timeout 120 nvim --headless -c "luafile $here/rules_test.lua" -c 'cquit 3' > "$tmp/nvim.log" 2>&1
status=$?

if [[ -f "$out" ]]; then
  cat "$out"
else
  echo "FAIL  no result file"
  tail -30 "$tmp/nvim.log"
  status=1
fi

if ((status == 0)) && ! grep -qx 'GLIMMER-RULES-SUITE-COMPLETE' "$out"; then
  echo "FAIL  completion marker missing"
  status=1
fi

echo "RESULT: $( ((status)) && echo FAILED || echo 'all passed')"
exit "$status"
