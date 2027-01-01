#!/usr/bin/python3 -I
"""Tests for the development image's toolchain and the launcher's per-project
settings, with e2e.py's isolated configuration and a fixture project.

  shell     `sh -lc` (dash) login shells, a real Trunk `sh -lc` hook,
            interactive Bash (prompt, aliases, completion), the DEVPOD_*
            variables in every kind of shell
  wasi      wasi-sdk clang and wasm-ld from /opt/wasi-sdk, the environment
            variables, no use of a home-volume SDK
  bindgen   wasm-bindgen selected by the nearest Cargo.lock; a missing
            version fails with a hint
  python    lxml.etree imports with the interpreter project recipes use
            (`python3 -I` from sh -c and sh -lc) and parses SVG
  fonts     fontconfig resolves "Noto Sans" to the fonts-noto-core file
  browsers  Chromium, Firefox and WebKit from the image launch as the
            normal user, load a local page and exit (playwright from npm,
            at the version baked into the image); headless pages render
            "Noto Sans", with weight 600 distinct from Bold (fontprobe.py)
  limits    projects.toml memory limit (no extra swap; an allocation above
            it is killed inside the container, the container survives),
            read-only data mounts and refused configurations
  isolation `dev doctor` for the project passes

Usage: scripts/tests/dev-podman/image-e2e.py [--keep]
"""

import json
import os
import subprocess
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import e2e  # noqa: E402
import fontprobe  # noqa: E402
from e2e import CFG, CODE, T, check, dev, out, write  # noqa: E402

ALIAS = "timg"
PLAYWRIGHT = os.environ.get("DEVPOD_TEST_PLAYWRIGHT", "1.66.1")

ENGINES_JS = r"""
const http = require('http');
const pw = require('playwright');
const PROBE = %s;
(async () => {
  const srv = http.createServer((q, r) => {
    r.writeHead(200, {'content-type': 'text/html'});
    r.end('<!doctype html><title>devpod-page</title><p id="x">local-ok</p>' + PROBE);
  });
  await new Promise(res => srv.listen(0, '127.0.0.1', res));
  const url = `http://127.0.0.1:${srv.address().port}/`;
  for (const name of ['chromium', 'firefox', 'webkit']) {
    try {
      const b = await pw[name].launch();
      const p = await b.newPage();
      await p.goto(url);
      console.log(`ENGINE ${name} ${await p.title()} ${await p.textContent('#x')} ${b.version()}`);
      const n = name;
      %s
      await b.close();
      console.log(`CLOSED ${name}`);
    } catch (e) {
      console.log(`ENGINEFAIL ${name} ${String(e).split('\n').slice(0, 3).join(' | ')}`);
    }
  }
  srv.close();
})();
""" % (json.dumps(fontprobe.PAGE_SCRIPT), fontprobe.NODE_REPORT)


def run(script, *args, timeout=1800):
    return dev(*args, "run", ALIAS, "--", "bash", "-c", script, timeout=timeout)


def so(r):
    return r.stdout.decode(errors="replace")


def t_shell(ws):
    r = dev("run", ALIAS, "--", "sh", "-lc", "echo login-shell-ok; readlink -f /bin/sh")
    check("sh -lc (dash login shell) works", r.returncode == 0 and "login-shell-ok" in so(r) and "dash" in so(r),
          out(r)[-600:])
    tools = "for t in node npm cargo rustc trunk wasm-bindgen just; do command -v $t >/dev/null || echo MISSING-$t; done; echo \"$PATH\""
    for shell in ("sh", "bash"):
        r = dev("run", ALIAS, "--", shell, "-lc", tools)
        check(f"{shell} -lc: image tools and the cargo bin dir on PATH",
              "MISSING" not in so(r) and "/home/dev/.cargo/bin" in so(r) and "/opt/node/bin" in so(r), so(r))
    r = run("bash -lc 'echo bash-login-ok'")
    check("bash -lc works", "bash-login-ok" in so(r), out(r)[-400:])
    r = run("bash -ic 'echo \"P=${PS1@P}\"; alias ls; complete -p -D >/dev/null 2>&1 && declare -F _comp_load >/dev/null && echo COMPLETION-OK' 2>/dev/null")
    o = so(r)
    check("interactive bash: devpod prompt, aliases and completion", f"(devpod:{ALIAS})" in o and "ls --color" in o
          and "COMPLETION-OK" in o, o[-600:])
    probe = "for v in DEVPOD_BUILD_DIR DEVPOD_WORKSPACE DEVPOD_PROJECT_ID; do printf '%s=%s\\n' $v \"$(printenv $v)\"; done"
    for desc, argv in (("sh -c", ["sh", "-c", probe]), ("sh -lc", ["sh", "-lc", probe]), ("bash -lc", ["bash", "-lc", probe])):
        r = dev("run", ALIAS, "--", *argv)
        o = so(r)
        check(f"DEVPOD_* variables set in {desc}", f"DEVPOD_WORKSPACE={ws}\n" in o and "DEVPOD_BUILD_DIR=/mnt/code/" in o
              and f"DEVPOD_PROJECT_ID={e2e.pid_of(ALIAS)}" in o, o)
    # A real Trunk hook (Trunk runs `sh -lc`), on a static site: no Rust build.
    write(f"{ws}/trunk-hook/index.html", "<!doctype html><html><head><title>t</title></head><body>x</body></html>\n")
    write(f"{ws}/trunk-hook/Trunk.toml", """[build]
target = "index.html"
dist = "dist"

[[hooks]]
stage = "pre_build"
command = "sh"
command_arguments = ["-lc", "echo HOOK-OK > \\"$TRUNK_STAGING_DIR/hook.txt\\"; command -v cargo"]
""")
    r = run("cd trunk-hook && trunk build --offline 2>&1 | tail -15; cat dist/hook.txt", timeout=600)
    check("Trunk sh -lc hook succeeds", "HOOK-OK" in so(r) and "bad status" not in so(r), so(r)[-1200:])


def t_wasi(ws):
    write(f"{ws}/wasi/hello.c", '#include <stdio.h>\n#include <string.h>\n'
          'int add(int a, int b) { return a + b; }\n'
          'int main(void) { printf("hi %zu\\n", strlen("wasi")); return 0; }\n')
    script = r"""cd wasi
echo "SDK=$WASI_SDK_PATH SYSROOT=$WASI_SYSROOT"
"$WASI_SDK_PATH/bin/clang" --version | head -1
ls -d "$HOME/.local/opt/wasi-sdk"* 2>/dev/null | sed 's/^/HOMESDK /'
"$WASI_SDK_PATH/bin/clang" --target=wasm32-wasip1 --sysroot="$WASI_SYSROOT" -O2 hello.c -o hello.wasm && echo LINKED
head -c 4 hello.wasm | od -An -c | tr -d ' \n'; echo
"$WASI_SDK_PATH/bin/clang" --target=wasm32-unknown-unknown -O2 -isystem "$WASI_SYSROOT/include/wasm32-wasip1" -c hello.c -o unk.o && echo OBJ-UNKNOWN
"$WASI_SDK_PATH/bin/wasm-ld" --version
"$WASI_SDK_PATH/bin/llvm-ar" rcs libhello.a unk.o && echo AR-OK
"""
    r = run(script)
    o = so(r)
    check("WASI_SDK_PATH and WASI_SYSROOT set", "SDK=/opt/wasi-sdk SYSROOT=/opt/wasi-sdk/share/wasi-sysroot" in o, o[-800:])
    check("wasi-sdk clang 22.1", "clang version 22.1" in o, o[-800:])
    check("wasm32-wasip1 program compiled and linked with the sysroot", "LINKED" in o and "\\0asm" in o, o[-800:])
    check("C object for wasm32-unknown-unknown with the sysroot headers, llvm-ar", "OBJ-UNKNOWN" in o and "AR-OK" in o, o[-800:])
    check("wasm-ld usable", "LLD" in o, o[-800:])
    check("no wasi-sdk in the fixture's home volume (the image's copy is used)", "HOMESDK" not in o, o[-400:])


def t_bindgen(ws):
    lock = '# generated\nversion = 4\n\n[[package]]\nname = "wasm-bindgen"\nversion = "{v}"\nsource = "x"\n'
    for d, v in (("bg-a", "0.2.130"), ("bg-b", "0.2.131"), ("bg-c", "0.2.122")):
        write(f"{ws}/{d}/Cargo.lock", lock.format(v=v))
        write(f"{ws}/{d}/src/sub/.keep", "")
    r = run("for d in bg-a bg-b bg-a/src/sub bg-c; do (cd $d && printf '%s: ' $d && wasm-bindgen --version 2>&1 | tail -2 "
            "| tr '\\n' ' '; echo \" rc=${PIPESTATUS[0]}\"); done; devpod-wasm-bindgen list; "
            "DEVPOD_WASM_BINDGEN_VERSION=0.2.129 wasm-bindgen --version; wasm-bindgen-test-runner --version 2>&1 | head -1")
    o = so(r)
    check("wasm-bindgen follows the nearest Cargo.lock (0.2.130)", "bg-a: wasm-bindgen 0.2.130" in o, o)
    check("wasm-bindgen follows the nearest Cargo.lock (0.2.131)", "bg-b: wasm-bindgen 0.2.131" in o, o)
    check("lookup walks up from subdirectories", "bg-a/src/sub: wasm-bindgen 0.2.130" in o, o)
    check("missing version: hint and status 127", "bg-c:" in o and "devpod-wasm-bindgen install 0.2.122" in o
          and "rc=127" in o.split("bg-c:", 1)[1].split("\n", 1)[0], o)
    check("DEVPOD_WASM_BINDGEN_VERSION override", "wasm-bindgen 0.2.129" in o, o)
    check("wasm-bindgen-test-runner dispatched too", "wasm-bindgen-test-runner" in o.lower() or "0.2." in o, o)


def t_python_fonts(ws):
    write(f"{ws}/py/check.py", "from lxml import etree\n"
          "t = etree.fromstring(b'<svg xmlns=\"http://www.w3.org/2000/svg\"><path d=\"M0 0\"/></svg>')\n"
          "print('LXML', etree.LXML_VERSION, etree.__file__, len(t.findall('{http://www.w3.org/2000/svg}path')))\n")
    for desc, argv in (("sh -c", ["sh", "-c"]), ("sh -lc", ["sh", "-lc"])):
        r = dev("run", ALIAS, "--", *argv, "command -v python3; python3 -I py/check.py")
        o = so(r)
        check(f"python3 -I imports lxml.etree and parses SVG ({desc})",
              o.startswith("/usr/bin/python3\n") and "LXML (" in o and "/usr/lib/python3/dist-packages/lxml/" in o
              and o.rstrip().endswith(" 1"), out(r)[-600:])
    r = run("f=$(fc-match -f '%{family[0]}|%{style[0]}|%{file}' 'Noto Sans'); echo \"MATCH $f\"; "
            "dpkg -S \"${f##*|}\" | sed 's/^/OWNER /'; fc-list ':family=Noto Sans' family style | grep -c . | sed 's/^/STYLES /'")
    o = so(r)
    check("fontconfig resolves Noto Sans to the installed Noto Sans font",
          "MATCH Noto Sans|Regular|/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf" in o
          and "OWNER fonts-noto-core:" in o, o[-600:])
    styles = int(o.split("STYLES ", 1)[1].split()[0]) if "STYLES " in o else 0
    check("Noto Sans has more than one face (bold, italic, ...)", styles > 1, o[-300:])
    r = run("fc-list ':family=Noto Sans' style | tr ',' '\\n' | sort -u | sed 's/^/FACE /'")
    o = so(r)
    check("Noto Sans intermediate weights (Medium, SemiBold) installed",
          "FACE :style=Medium" in o and "FACE :style=SemiBold" in o, o[-800:])
    r = run("for f in monospace sans-serif serif 'DejaVu Sans'; do printf 'DEFAULT %s=%s\\n' \"$f\" \"$(fc-match -f '%{family[0]}' \"$f\")\"; done")
    o = so(r)
    # As on a Debian desktop with Noto and DejaVu installed (fontconfig's own
    # order): Noto for sans-serif and serif, DejaVu Sans Mono for monospace.
    check("default families as on a desktop host; DejaVu kept",
          all(x in o for x in ("DEFAULT monospace=DejaVu Sans Mono", "DEFAULT sans-serif=Noto Sans",
                               "DEFAULT serif=Noto Serif", "DEFAULT DejaVu Sans=DejaVu Sans")), o[-600:])


def t_browsers(ws):
    write(f"{ws}/pw/package.json", '{"name": "pw-check", "private": true}\n')
    write(f"{ws}/pw/engines.js", ENGINES_JS)
    script = (f"cd pw && echo PBP=$PLAYWRIGHT_BROWSERS_PATH && npm install --no-audit --no-fund --silent playwright@{PLAYWRIGHT} "
              "&& id -u && timeout 600 node engines.js; echo NODE-RC=$?; "
              "pgrep -fa 'ms-playwright' | grep -v pgrep | sed 's/^/LEFTOVER /'; "
              "touch /opt/ms-playwright/x 2>/dev/null && echo BROWSERS-WRITABLE; ls /opt/ms-playwright")
    r = run(script, timeout=1800)
    o = so(r)
    print(o[-1500:])
    check("PLAYWRIGHT_BROWSERS_PATH is the image directory", "PBP=/opt/ms-playwright" in o, o[-300:])
    for name in ("chromium", "firefox", "webkit"):
        check(f"{name} launches, loads a local page and closes",
              f"ENGINE {name} devpod-page local-ok" in o and f"CLOSED {name}" in o, o[-1500:] + out(r)[-500:])
    for name in ("chromium", "firefox", "webkit"):
        check(f"{name} headless page renders Noto Sans", f"FONT {name} ok " in o,
              "\n".join(l for l in o.splitlines() if l.startswith(("FONT", "ENGINEFAIL"))) or o[-800:])
    check("node exits cleanly, no browser processes left", "NODE-RC=0" in o and "LEFTOVER" not in o, o[-800:])
    check("browsers directory is read-only for the user", "BROWSERS-WRITABLE" not in o, o[-300:])


def t_limits(ws):
    pid = e2e.pid_of(ALIAS)
    src = os.path.join(T, "ro-data")
    write(f"{src}/table.txt", "ro-data-ok\n")
    write(f"{src}/run.sh", "#!/bin/sh\necho executed\n", 0o755)
    settings = os.path.join(CFG, "projects.toml")
    hold0 = _bg(ws, [], "hold0")  # the container keeps running while the settings change
    write(settings, f'[projects.{ALIAS}]\nmemory = "3g"\nreadonly_mounts = [{{ source = "{src}", target = "/mnt/ro/data" }}]\n')
    r = run("cat /sys/fs/cgroup/memory.max")
    check("settings change on a running container: warned, not applied",
          "apply after `dev stop`" in out(r) and so(r).strip() != str(3 << 30), out(r)[-500:])
    open(f"{ws}/.git/hold0-release", "w").close()
    hold0[0].join()
    dev("stop", ALIAS)
    r = run("echo MAX=$(cat /sys/fs/cgroup/memory.max) SWAP=$(cat /sys/fs/cgroup/memory.swap.max); "
            "cat /mnt/ro/data/table.txt; touch /mnt/ro/data/new 2>&1 | tail -1; /mnt/ro/data/run.sh 2>&1 | tail -1")
    o = so(r)
    check("memory limit applied (3g, no extra swap)", f"MAX={3 << 30} SWAP=0" in o, o)
    check("read-only mount readable", "ro-data-ok" in o, o)
    check("read-only mount not writable, not executable", "Read-only file system" in o and "Permission denied" in o
          and "executed" not in o, o)
    st = dev("status", ALIAS)
    check("dev status shows the limit and the mount", "memory      3.0 GiB" in out(st) and "/mnt/ro/data <-" in out(st),
          out(st)[-800:])
    # A runaway allocation is killed inside the container; the container survives.
    hold = _bg(ws, [], "hold")  # keeps the container running
    r = run("python3 -c \"b = bytearray(4 << 30); b[::4096] = b'x' * (len(b) // 4096); print('ALLOCATED')\"; echo RC=$?")
    o = so(r)
    check("allocation above the limit is killed (OOM, 137)", "ALLOCATED" not in o and "RC=137" in o, o + out(r)[-300:])
    insp = subprocess.run([e2e.PODMAN, "container", "inspect", "-f", "{{.State.Running}}", f"devpod-{pid}"],
                          env=e2e.env(), stdout=subprocess.PIPE).stdout.decode().strip()
    check("container still running after the OOM kill", insp == "true", insp)
    open(f"{ws}/.git/hold-release", "w").close()
    hold[0].join()
    # Refused configurations: nothing starts.
    home = e2e.HOME
    for desc, entry in (("home directory", f'source = "{home}", target = "/mnt/ro/h"'),
                        ("~/.ssh", 'source = "~/.ssh", target = "/mnt/ro/s"'),
                        ("~/.config", 'source = "~/.config", target = "/mnt/ro/c"'),
                        ("launcher state", 'source = "~/.local/state/dev-podman", target = "/mnt/ro/st"'),
                        ("a drive", 'source = "/mnt/data", target = "/mnt/ro/d"'),
                        ("target outside /mnt/ro", f'source = "{src}", target = "/home/dev/x"'),
                        ("runtime sockets", f'source = "/run/user/{os.getuid()}", target = "/mnt/ro/r"')):
        write(settings, f'[projects.{ALIAS}]\nreadonly_mounts = [{{ {entry} }}]\n')
        r = dev("run", ALIAS, "--", "true")
        check(f"read-only mount of {desc} refused", r.returncode != 0 and "readonly_mounts" in out(r), out(r)[-400:])
    write(settings, f'[projects.{ALIAS}]\nmemory = "1g"\n')
    r = dev("run", ALIAS, "--", "true")
    check("memory below the minimum refused", r.returncode != 0 and "minimum" in out(r), out(r)[-300:])
    os.unlink(settings)
    r = run("cat /sys/fs/cgroup/memory.max")
    check("default policy memory is auto (half the host's RAM)",
          so(r).strip().isdigit() and abs(int(so(r)) - (host_mem() // 2 >> 30 << 30)) < (1 << 30), so(r))


def host_mem():
    with open("/proc/meminfo") as f:
        return int(next(l for l in f if l.startswith("MemTotal:")).split()[1]) * 1024


def t_doctor():
    hold = _bg(os.path.join(CODE, "workspaces", "imgproj"), [], "doc")
    r = dev("doctor", ALIAS, "--no-network", timeout=600)
    o = out(r)
    fails = [l for l in o.splitlines() if l.startswith("FAIL") or "[FAIL]" in l]
    check("dev doctor: no failures (isolation, login shell, wasi, browsers)", not fails, "\n".join(fails) or o[-1500:])
    for item in ("POSIX login shell", "wasi-sdk clang", "Chromium, Firefox and WebKit have all their libraries",
                 "container memory limit"):
        check(f"doctor reports: {item}", item in o, o[-800:])
    open(os.path.join(CODE, "workspaces", "imgproj", ".git", "doc-release"), "w").close()
    hold[0].join()


def main():
    keep = "--keep" in sys.argv
    e2e.setup()
    proj = f"{e2e.SRC}/imgproj"
    os.makedirs(proj)
    e2e.hgit(proj, "init", "-q", "-b", "main")
    write(f"{proj}/README", "image test\n")
    e2e.hgit(proj, "add", "README")
    e2e.hgit(proj, "commit", "-q", "-m", "init")
    try:
        r = dev("--yes", "init", "--root", proj, "--alias", ALIAS)
        if check("fixture project", r.returncode == 0, out(r)[-800:]):
            ws = f"{CODE}/workspaces/imgproj"
            for t in (lambda: t_shell(ws), lambda: t_wasi(ws), lambda: t_bindgen(ws),
                      lambda: t_python_fonts(ws), lambda: t_browsers(ws),
                      lambda: t_limits(ws), t_doctor):
                t()
    finally:
        e2e.cleanup(keep)
    fails = [x for x in e2e.RESULTS if x[0] == "FAIL"]
    print(f"\n{len(e2e.RESULTS) - len(fails)} passed, {len(fails)} failed")
    for f in fails:
        print(f"FAIL {f[1]}")
    return 1 if fails else 0


def _bg(ws, args, name):
    import threading
    for f in (f"{ws}/.git/{name}-ready", f"{ws}/.git/{name}-release"):
        if os.path.exists(f):
            os.unlink(f)
    res = {}
    script = f"touch .git/{name}-ready; for i in $(seq 1200); do [ -e .git/{name}-release ] && exit 0; sleep 0.1; done"
    th = threading.Thread(target=lambda: res.setdefault("r", dev(*args, "run", ALIAS, "--", "bash", "-c", script)))
    th.start()
    for _ in range(600):
        if os.path.exists(f"{ws}/.git/{name}-ready"):
            break
        time.sleep(0.2)
    return th, res


if __name__ == "__main__":
    sys.exit(main())
