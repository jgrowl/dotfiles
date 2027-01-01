#!/usr/bin/env bash
# Check the desktop config as chezmoi would deploy it, without touching $HOME.
#
#   scripts/tests/desktop-config/run.sh
#
# Renders the source tree with `chezmoi archive` into a temporary directory and
# runs each program's own validator on the result: sway -C, foot -C, jq for
# waybar, systemd-analyze for user units, and bash/zsh -n for scripts. Also
# checks that every themes/dark.* and themes/light.* pair differs only in its
# colour values, and that KEYBINDINGS.md lists every sway binding. Checks for
# programs that are not installed are skipped.
# The rendered tree includes local chezmoi data, so it is deleted on exit.
set -uo pipefail

src="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf -- "$out"' EXIT
passes=0 fails=0 skips=0

pass() { passes=$((passes + 1)); echo "PASS $1"; }
fail() { fails=$((fails + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && sed 's/^/     /' <<<"$2"; }
skip() { skips=$((skips + 1)); echo "SKIP $1"; }
has() { command -v "$1" >/dev/null 2>&1; }
check() { # check LABEL COMMAND...  (pass if the command exits 0)
    local label="$1" log; shift
    if log="$("$@" 2>&1)"; then pass "$label"; else fail "$label" "$(tail -n 8 <<<"$log")"; fi
}

# Without a chezmoi config (for example in a dev-podman sandbox), render with
# the synthetic machine data instead, into the temporary directory only.
cz=()
if [ ! -e "${XDG_CONFIG_HOME:-$HOME/.config}/chezmoi/chezmoi.toml" ]; then
    cz=(--config "$src/scripts/tests/sandbox-data.toml" --cache "$out.cache" --persistent-state "$out.state")
    trap 'rm -rf -- "$out" "$out.cache" "$out.state"' EXIT
fi
if ! chezmoi "${cz[@]}" archive --source "$src" --format tar 2>/dev/null | tar -xm -C "$out"; then
    fail "render source tree with chezmoi archive"
    echo "RESULT: $passes passed, $fails failed, $skips skipped"; exit 1
fi
pass "render source tree with chezmoi archive"
cfg="$out/.config"

# sway: -C parses the config and exits. Includes of ~/.config paths read the
# deployed files, which theme-toggle owns.
if has sway && [ -f "$cfg/sway/config" ]; then
    check "sway -C" sway -C -c "$cfg/sway/config"
else skip "sway -C"; fi

if has foot && [ -f "$cfg/foot/foot.ini" ]; then
    check "foot -C" foot -C -c "$cfg/foot/foot.ini"
else skip "foot -C"; fi

if has jq && [ -f "$cfg/waybar/config" ]; then
    check "waybar config is valid JSON" jq -e . "$cfg/waybar/config"
else skip "waybar config JSON"; fi

# systemd user units. verify also fails on a missing ExecStart binary, so a
# package dropped from the install list shows up here.
if has systemd-analyze && compgen -G "$cfg/systemd/user/*.service" >/dev/null; then
    for unit in "$cfg"/systemd/user/*.service "$cfg"/systemd/user/*.target "$cfg"/systemd/user/*.socket; do
        [ -f "$unit" ] || continue
        [ "$(readlink "$unit")" = /dev/null ] && continue   # masked on purpose
        log="$(systemd-analyze --user verify "$unit" 2>&1 | grep -v 'Unit is bound to inactive unit')"
        if [ -z "$log" ]; then pass "systemd unit ${unit##*/}"; else fail "systemd unit ${unit##*/}" "$log"; fi
    done
else skip "systemd units"; fi

# Scripts: syntax-check each by its shebang.
for f in "$out"/.local/bin/* "$out"/bin/*; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue   # links point at programs
    case "$(head -n1 "$f")" in
        *zsh*) has zsh && check "zsh -n ${f#"$out"/}" zsh -n "$f" ;;
        *bash* | *'/sh'*) check "bash -n ${f#"$out"/}" bash -n "$f" ;;
    esac
done

# Theme pairs: blank out hex colours (#rrggbb, or =rrggbb as in swaylock), drop comments and blank lines; the dark
# and light files must then be identical, so neither gains a key alone.
norm() { grep -vE '^\s*(#|//|/\*|\*)' "$1" | grep -v '^\s*$' | sed -E 's/(#|=)[0-9a-fA-F]{6,8}\b/\1X/g'; }
for dark in "$src"/dot_config/*/themes/dark.*; do
    light="${dark%/dark.*}/light.${dark##*.}"
    label="theme pair ${dark#"$src"/dot_config/}"
    label="${label%/themes/*}"
    if [ ! -f "$light" ]; then fail "$label" "missing ${light#"$src"/}"; continue; fi
    d="$(diff <(norm "$dark") <(norm "$light"))" && pass "$label" || fail "$label" "$d"
done

# Cheat sheet: every sway binding must be listed in KEYBINDINGS.md.
if has python3 && [ -f "$cfg/sway/config" ]; then
    check "KEYBINDINGS.md lists sway bindings" \
        python3 -I "$src/scripts/tests/desktop-config/keybindings.py" "$cfg/sway/config" "$src/KEYBINDINGS.md"
else skip "KEYBINDINGS.md lists sway bindings"; fi

# Qt palettes: 21 colours (QPalette roles) per colour group.
for f in "$src"/dot_config/qt6ct/colors/*.conf; do
    [ -f "$f" ] || continue
    bad="$(awk -F= '/_colors=/ { n = split($2, a, ","); if (n != 21) print $1 ": " n " colours" }' "$f")"
    [ -z "$bad" ] && pass "qt palette ${f##*/}" || fail "qt palette ${f##*/}" "$bad"
done

echo "RESULT: $passes passed, $fails failed, $skips skipped"
[ "$fails" -eq 0 ]
