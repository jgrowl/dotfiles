#!/usr/bin/env bash
# Glimmer navigation tools (read_numbered, grep_numbered) in real Neovim.
#
#   scripts/tests/glimmer-nav-live/run.sh
#
# Copies the deployed ~/.config/nvim to a temporary XDG_CONFIG_HOME and
# overlays the chezmoi source Lua modules, then drives the configured tools
# through the installed CodeCompanion orchestrator. Fixture projects are
# temporary and contain only fake values. Makes no model requests.
# Exit status is non-zero on any failure.
set -uo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd -- "$here/../../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/config"
cp -a "$HOME/.config/nvim" "$tmp/config/nvim"
for f in plugins/codecompanion.lua config/glimmer_navigation.lua config/glimmer_stats.lua \
  config/glimmer_instrumentation.lua config/glimmer_tools.lua config/codecompanion_parser.lua; do
  cp "$repo/dot_config/nvim/lua/$f" "$tmp/config/nvim/lua/$f"
done

proj="$tmp/proj"
mkdir -p "$proj/src" "$proj/config" "$proj/.hidden" "$proj/gen"
printf 'fn main() {\n    println!("hi");\n}\n' > "$proj/src/main.rs"
printf 'pub fn alpha() {}\n// --version flag\npub fn beta() {}\n  \tindented alpha\n' > "$proj/src/lib.rs"
printf 'FAKE=1\n' > "$proj/.env"
printf 'FAKE: 1\n' > "$proj/config/secrets.yaml"
printf 'FAKE hidden\n' > "$proj/.hidden/x.rs"
printf 'FAKE outside\n' > "$tmp/outside.txt"
ln -s /etc "$proj/link_out"
{
  echo one
  head -c 20000 /dev/zero | tr '\0' 'y'; echo
  echo three
  head -c 9000 /dev/zero | tr '\0' 'z'; echo
  echo five
} > "$proj/src/big.txt"
for i in $(seq -w 1 40); do
  for j in $(seq 1 25); do echo "needle $i.$j"; done > "$proj/gen/file$i.txt"
done
git -C "$proj" init -q

out="$tmp/result.txt"
XDG_CONFIG_HOME="$tmp/config" GLIMMER_REPO="$repo" GLIMMER_PROJ="$proj" GLIMMER_OUT="$out" \
  timeout 180 nvim --headless -c "luafile $here/nav_live_test.lua" -c 'cquit 3' > "$tmp/nvim.log" 2>&1
status=$?

if [[ -f "$out" ]]; then
  cat "$out"
else
  echo "FAIL  no result file"
  tail -30 "$tmp/nvim.log"
  status=1
fi

if ((status == 0)) && ! grep -qx 'GLIMMER-NAV-LIVE-COMPLETE' "$out"; then
  echo "FAIL  completion marker missing"
  status=1
fi

echo "RESULT: $( ((status)) && echo FAILED || echo 'all passed')"
exit "$status"
