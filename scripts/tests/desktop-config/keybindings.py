#!/usr/bin/env python3
"""Report sway bindings that KEYBINDINGS.md does not mention.

    keybindings.py SWAY_CONFIG KEYBINDINGS_MD

Every top-level `bindsym` in the rendered sway config must appear in the
cheat sheet as a backticked key combination, such as `Super+Shift+q`.
Bindings the cheat sheet summarises as a group are not checked one by one:
direction keys (h/j/k/l, arrows), workspace numbers, XF86 media keys, and
bindings inside modes (resize, passthrough). Prints one line per missing
binding and exits 1 if there are any.
"""
import re
import sys

# Spellings that differ between sway and the cheat sheet, lower-cased.
ALIASES = {
    "$mod": "super", "mod4": "super", "control": "ctrl",
    "return": "enter", "minus": "-", "grave": "`",
}
MODIFIERS = {"super", "shift", "ctrl", "alt", "mod1"}
GROUPED_KEYS = re.compile(r"^(\$(left|right|up|down)|left|right|up|down|[0-9]|xf86.*)$", re.I)


def combo(text):
    """Normalise "A+B+key" to (frozenset of modifiers, key), or None."""
    parts = text.strip().split("+")
    if len(parts) > 1 and parts[-1] == "" and parts[-2] == "":
        parts = parts[:-2] + ["+"]          # a "+" key, e.g. Ctrl++
    parts = [ALIASES.get(p.lower(), p.lower()) for p in parts]
    mods, key = parts[:-1], parts[-1]
    if not key or any(m not in MODIFIERS for m in mods):
        return None
    mods = {"alt" if m == "mod1" else m for m in mods}
    return frozenset(mods), key


def sway_bindings(path):
    depth = 0
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line.startswith("#"):
                continue
            if re.match(r'^mode\s+"[^"]+"\s*\{', line):
                depth += 1
                continue
            if depth and line == "}":
                depth -= 1
                continue
            m = re.match(r"^bindsym\s+((?:--\S+\s+)*)(\S+)\s", line)
            if not m or depth:
                continue
            raw = m.group(2)
            if GROUPED_KEYS.match(raw.split("+")[-1]):
                continue
            c = combo(raw)
            if c:
                yield raw, c


def documented(path):
    with open(path, encoding="utf-8") as f:
        text = f.read()
    found = set()
    # `x` and `` x `` code spans.
    for span in re.findall(r"``\s?(.+?)\s?``|`([^`]+)`", text):
        s = span[0] or span[1]
        c = combo(s)
        if c:
            found.add(c)
    return found


def main():
    if len(sys.argv) != 3:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    have = documented(sys.argv[2])
    missing = [raw for raw, c in sway_bindings(sys.argv[1]) if c not in have]
    for raw in missing:
        print(f"not in KEYBINDINGS.md: bindsym {raw}")
    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main())
