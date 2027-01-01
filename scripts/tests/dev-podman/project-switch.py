#!/usr/bin/python3 -I
"""Switch a real project's container to the current image, verified.

  project-switch.py PROJECT snapshot FILE   record the project's state
  project-switch.py PROJECT compare FILE    compare the current state with FILE
  project-switch.py PROJECT switch [FILE]   refuse if sessions are attached;
                                            snapshot, `dev backup`, `dev stop`,
                                            start on the current image, compare,
                                            then validate the environment inside

For a switch to a profile environment, set DEVPOD_SWITCH_EXPECT_IMAGE to the
tag `dev image PROJECT` names (default: the legacy localhost/devpod:latest);
the devpod.env/profiles/scope/git labels are then reported, not compared.
The launcher's read-only Git configuration mount (/run/devpod/git) is
reported separately and must be read-only when present.

For a switch that intentionally narrows the mounts to `mounts = "project"`,
set DEVPOD_SWITCH_EXPECT_SCOPE=project and DEVPOD_SWITCH_EXPECT_DATA to the
project's `data_paths` (comma-separated, may be empty). The new container's
mounts must then be exactly its home volume, checkout, build directory and
those data paths, all read/write, and its scope label "project"; the
devpod.settings label (which encodes the scope) is reported, not compared.
Every other container setting is still compared.

Containers are removed when they stop, so take a snapshot while the old
container still runs (a session open) and pass it to `switch`: its
container configuration is the reference for the new container.

State is read without trusting the checkout: Git runs in a throwaway,
network-less, read-only container (as the launcher's helper does), never on
the host. Recorded: HEAD, branch, every ref, the index and the content of
uncommitted and untracked changes (digests only), the list of ignored
paths, the stash, submodules, the `target` link, the build directory (top
level, size and file count), and the home volume's main directories (sizes
and counts only; no file contents, and credential files only as
present/absent). Dependency caches (~/.cargo, ~/.npm) and ~/.local/opt must
be unchanged; Claude and Neovim state and ~/.cache are reported only. When
the old container is running, its mounts, resource limits, isolation
settings and devpod labels must be the same on the new one, and the new one
must use the current image. Nothing is modified; no source content leaves the
machine.

Validation inside the switched container (through `dev run`): the checkout
and HEAD, the managed build root, `sh -lc`, wasi-sdk, wasm-bindgen for the
root Cargo.lock, `python3 -I` importing lxml.etree, fontconfig resolving
"Noto Sans" to fonts-noto-core, the three Playwright engines on a local
page rendering Noto Sans headless (fontprobe.py), Neovim with
CodeCompanion loaded headless (no requests), the memory limit, and
`dev doctor`; the browsers use the project's own installed playwright
package when there is one. Project-specific checks can be added in the
machine-local ~/.config/dev-podman/switch-checks/PROJECT.sh: a bash snippet
run in the checkout after the built-in checks; each `echo "V check_NAME=ok"`
line it prints becomes a check (any value not starting with "ok" fails).
"""

import hashlib
import json
import os
import pwd
import subprocess
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fontprobe  # noqa: E402

HOME = pwd.getpwuid(os.getuid()).pw_dir
DEV = os.path.join(HOME, ".local", "bin", "dev")
PODMAN = "/usr/bin/podman"
IMAGE = "localhost/devpod:latest"
ENV = {"PATH": "/usr/bin:/bin", "HOME": HOME, "LANG": "C.UTF-8",
       "XDG_RUNTIME_DIR": os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}"), "TERM": "dumb"}

GIT_STATE = r"""
set -u
g() { git -c safe.directory='*' -c core.fsmonitor=false -c core.hooksPath=/dev/null -C "$WS" "$@"; }
h() { sha256sum | cut -c1-16; }
echo "head=$(g rev-parse HEAD)"
echo "branch=$(g symbolic-ref -q --short HEAD || echo DETACHED)"
echo "refs=$(g for-each-ref --format='%(refname) %(objectname)' | h)"
echo "nrefs=$(g for-each-ref | wc -l)"
echo "index=$(g ls-files -s | h)"
echo "status=$(g status --porcelain=v1 -uall | h)"
echo "nstatus=$(g status --porcelain=v1 -uall | wc -l)"
echo "diff_head=$(g diff --binary HEAD | h)"
echo "untracked=$(g ls-files -o --exclude-standard -z | (cd "$WS" && xargs -0r sha256sum) | h)"
echo "nuntracked=$(g ls-files -o --exclude-standard | wc -l)"
echo "ignored=$(g ls-files -o -i --exclude-standard --directory | h)"
echo "stash=$(g stash list --format='%gd %H' | h)"
echo "nstash=$(g stash list | wc -l)"
echo "submodules=$(g submodule status --recursive 2>/dev/null | h)"
echo "target_link=$(readlink "$WS/target" 2>/dev/null || echo none)"
echo "build_top=$(ls -1 "$BUILD" 2>/dev/null | h)"
echo "build_size=$(du -s --apparent-size "$BUILD" 2>/dev/null | cut -f1)K $(find "$BUILD" 2>/dev/null | wc -l)"
"""

HOME_STATE = r"""
set -u
for d in .claude .cargo/registry .cargo/git .local/share/nvim .local/state/nvim .config/nvim .local/opt .npm .cache; do
  if [ -e "/h/$d" ]; then echo "home:$d=$(du -s --apparent-size "/h/$d" 2>/dev/null | cut -f1)K $(find "/h/$d" | wc -l)"; else echo "home:$d=absent"; fi
done
[ -s /h/.claude/.credentials.json ] && echo "claude_login=present" || echo "claude_login=absent"
"""

VALIDATE = r"""
set -u
cd "$DEVPOD_WORKSPACE"
echo "V ws=$PWD"
echo "V head=$(git rev-parse HEAD)"
echo "V build=$DEVPOD_BUILD_DIR"
echo "V target=$(readlink target)"
echo "V loginsh=$(sh -lc 'echo ok' 2>&1 | tail -1)"
echo "V clang=$("$WASI_SDK_PATH/bin/clang" --version | head -1)"
printf 'int f(int a){return a*2;}\n' > /tmp/v.c && "$WASI_SDK_PATH/bin/clang" --target=wasm32-unknown-unknown -O2 -c /tmp/v.c -o /tmp/v.o && echo "V wasm_c=ok"
echo "V bindgen=$(wasm-bindgen --version 2>&1 | tail -1)"
echo "V lockbindgen=$(grep -A1 '^name = "wasm-bindgen"$' Cargo.lock | sed -n 's/version = "\(.*\)"/\1/p')"
echo "V pbp=$PLAYWRIGHT_BROWSERS_PATH"
echo "V mem=$(cat /sys/fs/cgroup/memory.max)"
echo "V python=$(command -v python3)"
python3 -I -c 'from lxml import etree; etree.fromstring(b"<svg/>"); print("V lxml=ok", etree.__version__)'
f=$(fc-match -f '%{family[0]}|%{file}' 'Noto Sans'); echo "V noto_match=$f"
echo "V noto_owner=$(dpkg -S "${f#*|}" 2>/dev/null | cut -d: -f1)"
echo "V font_defaults=$(for x in monospace sans-serif serif; do fc-match -f '%{family[0]},' "$x"; done)"
"""

ENGINES = r"""
const http = require('http');
const pw = require(process.argv[2]);
const PROBE = %s;
(async () => {
  const srv = http.createServer((q, r) => { r.writeHead(200, {'content-type': 'text/html'}); r.end('<title>switch-ok</title>' + PROBE); });
  await new Promise(res => srv.listen(0, '127.0.0.1', res));
  for (const n of ['chromium', 'firefox', 'webkit']) {
    try { const b = await pw[n].launch(); const p = await b.newPage();
      await p.goto(`http://127.0.0.1:${srv.address().port}/`); console.log(`V engine_${n}=${await p.title()} ${b.version()}`);
      %s
      await b.close(); }
    catch (e) { console.log(`V engine_${n}=FAIL ${String(e).split('\n')[0]}`); }
  }
  srv.close();
})();
""" % (json.dumps(fontprobe.PAGE_SCRIPT), fontprobe.NODE_REPORT.replace("console.log(`FONT ${n} ", "console.log(`V font_${n}="))

NVIM = r"""
local ok, cc = pcall(require, 'codecompanion')
print('V nvim_cc=' .. (ok and 'loaded' or ('FAIL ' .. tostring(cc))))
local ok2, cfg = pcall(require, 'codecompanion.config')
local n = 0
if ok2 and cfg.adapters then for _, kind in pairs({'http', 'acp'}) do for _ in pairs(cfg.adapters[kind] or {}) do n = n + 1 end end end
print('V nvim_adapters=' .. n)
vim.cmd('qa!')
"""


def sh(argv, **kw):
    return subprocess.run(argv, env=ENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE, **kw)


def record(alias):
    r = sh([DEV, "list"])
    rows = [l.split() for l in r.stdout.decode().splitlines() if l.strip()]
    row = next((x for x in rows if x[0] == alias or alias in x[1].split(",")), None)
    if not row:
        sys.exit(f"no registered project {alias!r}")
    pid, ws = row[0], row[3]
    build = f"/mnt/code/build/{pid}"
    state = {"project": pid, "workspace": ws}
    p = sh([PODMAN, "run", "--rm", "--log-driver=none", "--network=none", "--cap-drop=ALL", "--read-only",
            "--security-opt=no-new-privileges", "--userns=keep-id:uid=1000,gid=1000", "--user", "1000:1000",
            "--passwd=false", "--tmpfs", "/tmp", "-e", "HOME=/tmp", "-e", "GIT_CONFIG_NOSYSTEM=1",
            "-e", "GIT_OPTIONAL_LOCKS=0", "-e", f"WS={ws}", "-e", f"BUILD={build}",
            "-v", "/mnt/code:/mnt/code:ro,bind", "--entrypoint", "/bin/sh", IMAGE, "-c", GIT_STATE], timeout=1800)
    if p.returncode != 0:
        sys.exit(f"reading Git state failed: {p.stderr.decode()[-800:]}")
    vol = f"devpod-{pid}-home"
    q = sh([PODMAN, "run", "--rm", "--log-driver=none", "--network=none", "--cap-drop=ALL", "--read-only",
            "--security-opt=no-new-privileges", "--userns=keep-id:uid=1000,gid=1000", "--user", "1000:1000",
            "--passwd=false", "-v", f"{vol}:/h:ro", "--entrypoint", "/bin/sh", IMAGE, "-c", HOME_STATE], timeout=600)
    for line in (p.stdout + q.stdout).decode().splitlines():
        k, _, v = line.partition("=")
        state[k] = v
    return state


# Home-volume entries that nothing in a switch writes: dependency caches and
# the SDK directory. The others (Claude, Neovim state, ~/.cache) are reported.
STRICT_HOME = ("home:.cargo/registry", "home:.cargo/git", "home:.npm", "home:.local/opt")


def compare(before, after):
    before = {k: v for k, v in before.items() if not k.startswith("_")}
    strict = [k for k in before if not k.startswith("home:") or k in STRICT_HOME]
    bad = [k for k in strict if before.get(k) != after.get(k)]
    for k in sorted(before):
        mark = "SAME" if before.get(k) == after.get(k) else ("DIFF" if k in strict else "info")
        print(f"  {mark:<4} {k}: {before.get(k)}" + ("" if mark == "SAME" else f" -> {after.get(k)}"))
    return bad


def container_config(pid):
    """Configuration of the project's running container that a switch must keep
    (mounts, resource limits, isolation), or None when it is not running."""
    r = sh([PODMAN, "container", "inspect", f"devpod-{pid}"])
    if r.returncode != 0:
        return None
    c = json.loads(r.stdout)[0]
    hc, lab = c["HostConfig"], dict(c["Config"].get("Labels") or {})
    # Labels a container inherits from its image (a profile environment's
    # identity metadata) describe the image, not the container's settings.
    img = sh([PODMAN, "image", "inspect", "--format", "{{json .Labels}}", c["Image"]])
    for k, v in (json.loads(img.stdout or b"null") or {}).items() if img.returncode == 0 else ():
        if lab.get(k) == v:
            del lab[k]
    # The launcher's read-only Git configuration (identity, GitHub policy;
    # devpod/gitcfg.py) is reported separately: containers started by
    # earlier launchers lack it.
    gitcfg = [m for m in c["Mounts"] if m["Destination"] == "/run/devpod/git"]
    return {"image": c["Image"][:12],
            "mounts": sorted(f"{m['Type']}:{m.get('Name') or m['Source']}->{m['Destination']}:{'rw' if m['RW'] else 'ro'}"
                             for m in c["Mounts"] if m["Destination"] != "/run/devpod/git"),
            "git_config_mount": ("rw" if gitcfg[0]["RW"] else "ro") if gitcfg else None,
            "memory": hc.get("Memory"), "memory_swap": hc.get("MemorySwap"), "pids_limit": hc.get("PidsLimit"),
            "cap_add": sorted(hc.get("CapAdd") or []), "cap_drop": sorted(hc.get("CapDrop") or []),
            "security_opt": sorted(hc.get("SecurityOpt") or []), "readonly_rootfs": hc.get("ReadonlyRootfs"),
            "privileged": hc.get("Privileged"), "devices": len(hc.get("Devices") or []),
            "networks": sorted((c["NetworkSettings"].get("Networks") or {}).keys()),
            # The environment labels change by design when a project moves to
            # a profile environment; they are reported, not compared.
            "labels": {k: v for k, v in lab.items() if k.startswith("devpod.") and k not in ENV_LABELS},
            "environment": {k: lab.get(k) for k in ENV_LABELS}}


def expected_scope(state):
    """The exact mounts an intended switch to project scope must produce, or
    None when no such switch is declared."""
    scope = os.environ.get("DEVPOD_SWITCH_EXPECT_SCOPE")
    if not scope:
        return None
    if scope != "project":
        sys.exit(f"DEVPOD_SWITCH_EXPECT_SCOPE={scope!r}: only 'project' is supported")
    pid, ws = state["project"], state["workspace"]
    data = [d for d in os.environ.get("DEVPOD_SWITCH_EXPECT_DATA", "").split(",") if d]
    return sorted([f"volume:devpod-{pid}-home->/home/dev:rw", f"bind:{ws}->{ws}:rw",
                   f"bind:/mnt/code/build/{pid}->/mnt/code/build/{pid}:rw"]
                  + [f"bind:{d}->{d}:rw" for d in data])


def running_config(alias, pid):
    """Start a short session and read the container's configuration meanwhile."""
    hold = subprocess.Popen([DEV, "run", alias, "--", "sleep", "40"], env=ENV,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    cfg = None
    for _ in range(120):
        cfg = container_config(pid)
        if cfg:
            break
        time.sleep(0.5)
    hold.wait(timeout=300)
    return cfg


def _playwright_module(ws):
    """A project's installed playwright package (shallowest), or None."""
    best = None
    for root, dirs, files in os.walk(ws):
        depth = root[len(ws):].count(os.sep)
        if os.path.basename(root) == "node_modules":
            if "playwright" in dirs and os.path.isfile(os.path.join(root, "playwright", "package.json")):
                if best is None or depth < best[0]:
                    best = (depth, os.path.join(root, "playwright"))
            dirs[:] = []
            continue
        if depth >= 5 or os.path.basename(root) in (".git", "target", "dist"):
            dirs[:] = []
    return best[1] if best else None


def validate(alias, ws):
    ok = True
    extra = os.path.join(HOME, ".config", "dev-podman", "switch-checks", f"{alias}.sh")
    script = VALIDATE + (open(extra).read() if os.path.isfile(extra) else "")
    r = sh([DEV, "run", alias, "--", "bash", "-c", script], timeout=3600)
    vals = dict(l[2:].split("=", 1) for l in r.stdout.decode().splitlines() if l.startswith("V ") and "=" in l)
    pwmod = _playwright_module(ws)
    if pwmod:
        e = sh([DEV, "run", alias, "--", "bash", "-c",
                f"cat > /tmp/engines.js <<'EOF'\n{ENGINES}\nEOF\nnode /tmp/engines.js {pwmod}"], timeout=600)
        vals.update(dict(l[2:].split("=", 1) for l in e.stdout.decode().splitlines() if l.startswith("V ")))
    n = sh([DEV, "run", alias, "--", "bash", "-c",
            f"cat > /tmp/v.lua <<'EOF'\n{NVIM}\nEOF\nnvim --headless -c 'luafile /tmp/v.lua' 2>&1 | tr '\\r' '\\n'"],
           timeout=600)
    vals.update(dict(l[2:].split("=", 1) for l in n.stdout.decode().splitlines() if l.startswith("V ") and "=" in l))
    for k, v in sorted(vals.items()):
        print(f"  {k}: {v}")
    checks = [(f"project check {k[6:]}", v.startswith("ok")) for k, v in sorted(vals.items()) if k.startswith("check_")]
    checks += [("checkout", vals.get("ws") == ws), ("login shell", vals.get("loginsh") == "ok"),
              ("wasi clang", "clang version" in vals.get("clang", "")), ("wasm C object", vals.get("wasm_c") == "ok"),
              ("build root", vals.get("build", "").startswith("/mnt/code/build/")),
              ("wasm-bindgen matches Cargo.lock", vals.get("lockbindgen", "?") in vals.get("bindgen", "")),
              ("browsers path", vals.get("pbp") == "/opt/ms-playwright"),
              ("memory limit", vals.get("mem", "max") != "max"),
              ("python3 -I imports lxml.etree", vals.get("python") == "/usr/bin/python3" and vals.get("lxml", "").startswith("ok")),
              ("fontconfig: Noto Sans", vals.get("noto_match", "").startswith("Noto Sans|")
               and vals.get("noto_owner") == "fonts-noto-core"),
              ("default font families", vals.get("font_defaults") == "DejaVu Sans Mono,Noto Sans,Noto Serif,"),
              ("CodeCompanion loads", vals.get("nvim_cc") == "loaded")]
    if pwmod:
        checks += [(f"engine {n}", vals.get(f"engine_{n}", "").startswith("switch-ok")) for n in ("chromium", "firefox", "webkit")]
        checks += [(f"headless {n} renders Noto Sans", vals.get(f"font_{n}", "").startswith("ok")) for n in ("chromium", "firefox", "webkit")]
    d = sh([DEV, "doctor", alias, "--no-network"], timeout=600)
    fails = [l for l in d.stdout.decode().splitlines() if "FAIL" in l]
    checks.append(("dev doctor", not fails))
    for name, good in checks:
        print(f"[{'PASS' if good else 'FAIL'}] {name}")
        ok &= good
    for l in fails:
        print("    " + l)
    return ok


ENV_LABELS = ("devpod.env", "devpod.profiles", "devpod.scope", "devpod.git")


def image_id():
    """The image the new container must run: DEVPOD_SWITCH_EXPECT_IMAGE (for a
    switch to a profile environment, the tag `dev image PROJECT` names), else
    the legacy image."""
    want = os.environ.get("DEVPOD_SWITCH_EXPECT_IMAGE") or IMAGE
    return sh([PODMAN, "image", "inspect", "--format", "{{.Id}}", want]).stdout.decode().strip()[:12]


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    alias, action = sys.argv[1], sys.argv[2]
    if action == "snapshot":
        state = record(alias)
        cfg = container_config(state["project"])
        if cfg:
            state["_container"] = cfg
        json.dump(state, open(sys.argv[3], "w"), indent=1)
        print(f"recorded {state['project']}" + ("" if cfg else " (container not running: no container configuration)"))
        return 0
    if action == "compare":
        bad = compare(json.load(open(sys.argv[3])), record(alias))
        print("unchanged" if not bad else f"CHANGED: {', '.join(bad)}")
        return 1 if bad else 0
    if action != "switch":
        sys.exit(__doc__)
    st = sh([DEV, "status", alias]).stdout.decode()
    if "sessions attached: 0" not in st and "not running" not in st:
        sys.exit("sessions are attached to the project's container; close them first (`dev status` shows them). "
                 "Nothing was changed.")
    before = record(alias)
    cfg_before = container_config(before["project"])
    if cfg_before is None and len(sys.argv) > 3:
        cfg_before = json.load(open(sys.argv[3])).get("_container")
        print(f"container configuration from {sys.argv[3]}" if cfg_before else "")
    print(f"recorded state of {before['project']} (HEAD {before['head'][:12]}, {before['nstatus']} status entries)")
    b = sh([DEV, "backup", alias], timeout=3600)
    print(b.stderr.decode()[-600:])
    if b.returncode != 0:
        sys.exit("checkpoint failed; nothing else was changed")
    sh([DEV, "stop", alias], timeout=600)
    r = sh([DEV, "run", alias, "--", "cat", "/opt/dev-podman/versions.txt"], timeout=900)
    print(r.stdout.decode()[-2000:] or r.stderr.decode()[-1500:])
    after = record(alias)
    bad = compare(before, after)
    print("project state unchanged across the switch" if not bad else f"CHANGED: {', '.join(bad)}")
    cfg_after = running_config(alias, before["project"])
    if cfg_before is None:
        print("container configuration: the old container was not running and no snapshot has it; not compared")
    elif cfg_after is None:
        bad.append("container configuration (the new container could not be inspected)")
    else:
        print(f"image: {cfg_before['image']} -> {cfg_after['image']} (expected {image_id()})")
        print(f"environment: {cfg_before.get('environment')} -> {cfg_after.get('environment')}")
        want = expected_scope(before)
        for k in sorted(cfg_before):
            if k in ("image", "environment"):
                continue
            if k == "git_config_mount":
                print(f"  launcher Git configuration mount: {cfg_before.get(k)} -> {cfg_after.get(k)}")
                if cfg_after.get(k) not in (None, "ro"):
                    bad.append("the launcher Git configuration is not mounted read-only")
                continue
            a, b = cfg_before[k], cfg_after.get(k)
            if want is not None and k == "mounts":
                print(f"  intended container mounts: {a} -> {b}")
                if b != want:
                    bad.append("container mounts are not exactly the project scope")
                    print(f"  DIFF expected mounts: {want}")
                continue
            if want is not None and k == "labels":
                print(f"  intended devpod.settings: {a.get('devpod.settings')} -> {(b or {}).get('devpod.settings')}")
                a = {x: y for x, y in a.items() if x != "devpod.settings"}
                b = {x: y for x, y in (b or {}).items() if x != "devpod.settings"}
            if a != b:
                bad.append(f"container {k}")
                print(f"  DIFF container {k}: {a} -> {b}")
        if want is not None and (cfg_after.get("environment") or {}).get("devpod.scope") != "project":
            bad.append("container scope label is not 'project'")
        if cfg_after["image"] != image_id():
            bad.append("container image is not the current image")
        if not any(b.startswith("container") for b in bad):
            print("container configuration unchanged (limits, isolation, labels)"
                  + ("; mounts exactly the declared project scope" if want is not None else ", mounts"))
    good = validate(alias, before["workspace"])
    return 0 if good and not bad else 1


if __name__ == "__main__":
    sys.exit(main())
