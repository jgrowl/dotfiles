#!/usr/bin/python3 -I
"""Tests for the tmux pane labels of `dev` (devpod/tmux.py, dot_tmux.conf).

Every check runs against a private tmux server on its own socket, loaded
with the window-naming lines of the repository's dot_tmux.conf (no plugins,
no resurrect/continuum), so the user's tmux server is never touched.

  unit         label text; a driver using devpod.tmux.PaneLabel from the
               source tree: set and cleanup, two panes in one window, two
               windows, manual names, SIGKILL, background jobs, a foreign
               TMUX_PANE, no tmux, ownership on cleanup
  integration  the deployed `dev` with e2e.py's isolated configuration and
               a fixture project: `dev shell`, `dev --offline shell`, the
               container sees no tmux variables or socket, noninteractive
               commands leave tmux alone (needs the images from `dev rebuild`)

Usage: scripts/tests/dev-podman/tmux-test.py [--unit-only] [--keep]
"""

import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True  # the source tree is imported; leave no __pycache__ in it
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
LIB = os.path.join(REPO, "dot_local", "lib", "private_dev-podman")
TMUX_CONF = os.path.join(REPO, "dot_tmux.conf")
TMUX = "/usr/bin/tmux"
ICON = ""

RESULTS = []

DRIVER = r'''
import os, sys, time
sys.path.insert(0, sys.argv[1])
from devpod.tmux import PaneLabel
label, ready, release = sys.argv[2:5]
with PaneLabel(label) as p:
    with open(ready, "w") as f:
        f.write(f"{os.getpid()} {int(p.active)}\n")
    while not os.path.exists(release):
        time.sleep(0.05)
'''


def check(name, cond, detail=""):
    RESULTS.append(("PASS" if cond else "FAIL", name, detail))
    print(f"[{'PASS' if cond else 'FAIL'}] {name}" + (f" -- {detail}" if detail and not cond else ""), flush=True)
    return cond


def naming_conf(path):
    """The window-naming part of dot_tmux.conf, as a standalone config."""
    keep = ("set -g automatic-rename", "set -g allow-rename", "set -g @devpod_", "set -g @tab_")
    lines = [l for l in open(TMUX_CONF, encoding="utf-8") if l.startswith(keep)]
    with open(path, "w", encoding="utf-8") as f:
        f.write("set -g default-shell /bin/sh\nset -g base-index 1\nsetw -g pane-base-index 1\n")
        f.writelines(lines)
    return len(lines)


class Server:
    def __init__(self, tmp, env=None):
        self.sock = os.path.join(tmp, "tmux.sock")
        self.conf = os.path.join(tmp, "tmux.conf")
        self.nlines = naming_conf(self.conf)
        self.env = {"PATH": "/usr/bin:/bin", "HOME": os.environ.get("HOME", "/tmp"), "LANG": "C.UTF-8",
                    "TERM": "xterm-256color", "XDG_RUNTIME_DIR": os.environ.get("XDG_RUNTIME_DIR", "")}
        self.env.update(env or {})
        self.t("-f", self.conf, "new-session", "-d", "-s", "t", "-x", "160", "-y", "40", "-c", tmp, "/bin/sh")

    def t(self, *args, check_rc=True):
        p = subprocess.run([TMUX, "-S", self.sock, *args], env=self.env, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=10)
        if check_rc and p.returncode != 0:
            raise AssertionError(f"tmux {args}: {p.stderr.decode()}")
        return p.stdout.decode()

    def kill(self):
        subprocess.run([TMUX, "-S", self.sock, "kill-server"], env=self.env, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL)

    def windows(self):
        """{window_id: (name, tab text)} as tmux renders them (active pane)."""
        res = {}
        for line in self.t("list-windows", "-a", "-F", "#{window_id}\t#W\t#{E:@tab_text}").splitlines():
            wid, name, tab = line.split("\t", 2)
            res[wid] = (name, tab)
        return res

    def opt(self, pane, name):
        return self.t("display-message", "-p", "-t", pane, f"#{{{name}}}").rstrip("\n")

    def command(self, pane):
        return self.t("display-message", "-p", "-t", pane, "#{pane_current_command}").strip()

    def send(self, pane, text):
        self.t("send-keys", "-t", pane, "-l", text)
        self.t("send-keys", "-t", pane, "Enter")


def wait(pred, timeout=8.0, step=0.1):
    end = time.time() + timeout
    while time.time() < end:
        try:
            v = pred()
        except (AssertionError, OSError, ValueError):
            v = None
        if v:
            return v
        time.sleep(step)
    return pred()


def window_of(srv, pane):
    return srv.t("display-message", "-p", "-t", pane, "#{window_id}").strip()


def name_is(srv, pane, want):
    return lambda: srv.windows()[window_of(srv, pane)][0] == want


# ---------------------------------------------------------------------------
# unit
# ---------------------------------------------------------------------------

def t_labels():
    sys.path.insert(0, LIB)
    from devpod.tmux import label_for
    rec = {"id": "mnemosyne_rs-f8e72d4e", "aliases": ["mnemosyne"], "source": "/home/u/Code/mnemosyne_rs"}
    for kind, off, want in (("edit", False, "mnemosyne"), ("shell", False, "mnemosyne:sh"),
                            ("claude", False, "mnemosyne:claude"), ("edit", True, "mnemosyne:offline"),
                            ("shell", True, "mnemosyne:sh:offline"), ("run", False, "mnemosyne:run")):
        got = label_for(rec, kind, off)
        check(f"label {kind}{' offline' if off else ''} -> {want}", got == want, got)
    norec = {"id": "proj-0123abcd", "aliases": [], "source": "/home/u/Code/my proj#x/"}
    got = label_for(norec, "shell")
    check("no alias: directory name, unsafe characters replaced", got == "my_proj_x:sh", got)


class Driver:
    count = 0

    def __init__(self, srv, tmp, pane, label, prefix="", suffix=""):
        Driver.count += 1
        n = Driver.count
        self.ready = os.path.join(tmp, f"ready-{n}")
        self.release = os.path.join(tmp, f"release-{n}")
        script = os.path.join(tmp, "driver.py")
        if not os.path.exists(script):
            with open(script, "w") as f:
                f.write(DRIVER)
        self.srv, self.pane = srv, pane
        srv.send(pane, f"{prefix}/usr/bin/python3 -IB {script} {LIB} {label} {self.ready} {self.release}{suffix}")
        wait(lambda: os.path.exists(self.ready) and open(self.ready).read().endswith("\n"))
        pid, active = open(self.ready).read().split()
        self.pid, self.active = int(pid), active == "1"

    def finish(self):
        open(self.release, "w").close()
        return wait(lambda: self.srv.command(self.pane) == "sh")


def t_unit(tmp):
    srv = Server(tmp)
    try:
        check("naming lines found in dot_tmux.conf", srv.nlines >= 8, str(srv.nlines))
        p1 = srv.t("display-message", "-p", "-t", "t", "#{pane_id}").strip()
        w1 = window_of(srv, p1)
        base = wait(lambda: srv.windows()[w1][0] if srv.windows()[w1][0].startswith("sh:") else None)
        check("default automatic name unchanged", bool(base), srv.windows())

        # Set, display, cleanup.
        d = Driver(srv, tmp, p1, "proj:sh")
        check("label set when running in the pane's foreground", d.active)
        check("window name is the label", wait(name_is(srv, p1, "proj:sh")), srv.windows())
        tab = srv.windows()[w1][1]
        check("tab text shows the container icon and the label", tab.strip() == f"{ICON} proj:sh", repr(tab))
        check("@devpod_cmd records the launcher's command", srv.opt(p1, "@devpod_cmd") == "python3",
              srv.opt(p1, "@devpod_cmd"))
        d.finish()
        check("options removed when the session ends",
              wait(lambda: all(srv.opt(p1, o) == "" for o in ("@devpod_label", "@devpod_cmd", "@devpod_owner"))))
        check("automatic name restored", wait(name_is(srv, p1, base)), srv.windows())

        # Two panes in one window: the active pane decides.
        p2 = srv.t("split-window", "-t", p1, "-P", "-F", "#{pane_id}", "/bin/sh").strip()
        da = Driver(srv, tmp, p1, "alpha")
        db = Driver(srv, tmp, p2, "beta:claude")
        srv.t("select-pane", "-t", p1)
        check("pane 1 active: its label", wait(name_is(srv, p1, "alpha")), srv.windows())
        srv.t("select-pane", "-t", p2)
        check("pane 2 active: its label", wait(name_is(srv, p1, "beta:claude")), srv.windows())
        db.finish()
        check("pane 2 done: its automatic name, pane 1 keeps its label",
              wait(lambda: srv.windows()[w1][0].startswith("sh:")) and srv.opt(p1, "@devpod_label") == "alpha",
              srv.windows())
        srv.t("select-pane", "-t", p1)
        check("back to pane 1: its label", wait(name_is(srv, p1, "alpha")), srv.windows())

        # A second window with its own session: independent.
        p3 = srv.t("new-window", "-t", "t", "-P", "-F", "#{pane_id}", "/bin/sh").strip()
        dc = Driver(srv, tmp, p3, "gamma:sh")
        w3 = window_of(srv, p3)
        check("concurrent sessions in two windows",
              wait(lambda: srv.windows()[w3][0] == "gamma:sh" and srv.windows()[w1][0] == "alpha"), srv.windows())
        dc.finish()
        da.finish()
        srv.t("kill-pane", "-t", p2)

        # Manually named window keeps its name.
        srv.t("rename-window", "-t", w1, "mine")
        dm = Driver(srv, tmp, p1, "proj")
        time.sleep(1.5)
        name, tab = srv.windows()[w1]
        check("manual window name kept during the session", name == "mine" and tab.strip() == "mine", (name, tab))
        dm.finish()
        check("manual window name kept after the session", srv.windows()[w1][0] == "mine")
        srv.t("set-option", "-w", "-t", w1, "automatic-rename", "on")

        # Killed launcher: label stays set but is inert at the prompt; the next run replaces it.
        dk = Driver(srv, tmp, p1, "killed")
        wait(name_is(srv, p1, "killed"))
        os.kill(dk.pid, signal.SIGKILL)
        wait(lambda: srv.command(p1) == "sh")
        check("after SIGKILL the option remains (no cleanup ran)", srv.opt(p1, "@devpod_label") == "killed")
        check("after SIGKILL the window shows its automatic name", wait(lambda: srv.windows()[w1][0].startswith("sh:")),
              srv.windows())
        check("after SIGKILL the tab shows the shell label", ICON not in srv.windows()[w1][1], srv.windows()[w1][1])
        dn = Driver(srv, tmp, p1, "next")
        check("next session replaces the stale label", wait(name_is(srv, p1, "next")), srv.windows())
        dn.finish()
        check("next session cleans up", wait(lambda: srv.opt(p1, "@devpod_label") == ""))

        # Background job: not the pane's foreground, no label.
        dbg = Driver(srv, tmp, p1, "bg", suffix=" &")
        check("background launcher does not label", not dbg.active and srv.opt(p1, "@devpod_label") == "")
        dbg.finish()

        # TMUX_PANE naming another pane (inherited from elsewhere): ignored.
        p4 = srv.t("split-window", "-t", p1, "-P", "-F", "#{pane_id}", "/bin/sh").strip()
        df = Driver(srv, tmp, p1, "foreign", prefix=f"TMUX_PANE={p4} ")
        check("foreign TMUX_PANE: nothing labelled",
              not df.active and srv.opt(p1, "@devpod_label") == "" and srv.opt(p4, "@devpod_label") == "")
        df.finish()
        srv.t("kill-pane", "-t", p4)

        # Outside tmux, or with a broken $TMUX: no-op, no error.
        for desc, prefix in (("no TMUX", "env -u TMUX "), ("bogus socket", "TMUX=/nonexistent/sock,1,0 ")):
            dx = Driver(srv, tmp, p1, "x", prefix=prefix)
            check(f"{desc}: runs normally without labels", not dx.active and srv.opt(p1, "@devpod_label") == "")
            dx.finish()

        # Cleanup removes only its own label.
        do = Driver(srv, tmp, p1, "first")
        srv.t("set-option", "-p", "-t", p1, "@devpod_owner", "999999999")
        srv.t("set-option", "-p", "-t", p1, "@devpod_label", "other")
        do.finish()
        check("cleanup leaves a label owned by another launcher", srv.opt(p1, "@devpod_label") == "other")
        for o in ("@devpod_label", "@devpod_cmd", "@devpod_owner"):
            srv.t("set-option", "-p", "-u", "-t", p1, o)
    finally:
        srv.kill()


# ---------------------------------------------------------------------------
# integration (deployed launcher)
# ---------------------------------------------------------------------------

def t_integration(tmp, keep):
    sys.path.insert(0, HERE)
    import e2e
    e2e.setup()
    proj = f"{e2e.SRC}/tmuxproj"
    os.makedirs(proj)
    e2e.hgit(proj, "init", "-q", "-b", "main")
    e2e.write(f"{proj}/README", "tmux test\n")
    e2e.hgit(proj, "add", "README")
    e2e.hgit(proj, "commit", "-q", "-m", "init")
    srv = None
    try:
        r = e2e.dev("--yes", "init", "--root", proj, "--alias", "ttmux")
        if not check("fixture project", r.returncode == 0, e2e.out(r)[-800:]):
            return
        ws = f"{e2e.CODE}/workspaces/tmuxproj"
        menv = {k: v for k, v in e2e.env().items() if k.startswith("DEVPOD_")}
        srv = Server(tmp, env=menv)
        hook_log = os.path.join(tmp, "set-option.log")
        srv.t("set-hook", "-g", "after-set-option", f"run-shell -b 'echo set >> {hook_log}'")
        p1 = srv.t("display-message", "-p", "-t", "t", "#{pane_id}").strip()
        w1 = window_of(srv, p1)
        base = wait(lambda: srv.windows()[w1][0] if srv.windows()[w1][0].startswith("sh:") else None)

        def session(args, label, probe=True):
            srv.send(p1, f"{e2e.DEV} {args}")
            ok = check(f"`dev {args}` labels the window {label}", wait(name_is(srv, p1, label), timeout=240),
                       srv.windows())
            check(f"`dev {args}` tab text", srv.windows()[w1][1].strip() == f"{ICON} {label}", srv.windows()[w1][1])
            if ok and probe:
                marker = f"{ws}/.git/tmux-probe"
                srv.send(p1, "{ env | grep -c '^TMUX' ; ls -d /tmp/tmux-* 2>/dev/null | wc -l ; } > .git/tmux-probe; exit")
                wait(lambda: os.path.exists(marker) and open(marker).read().count("\n") == 2, timeout=30)
                got = open(marker).read().split() if os.path.exists(marker) else ["?"]
                check("container sees no TMUX variables and no tmux socket", got == ["0", "0"], got)
                os.unlink(marker)
            else:
                srv.send(p1, "exit")
            check(f"`dev {args}` returns to the shell", wait(lambda: srv.command(p1) == "sh", timeout=240))
            check(f"`dev {args}` removes its label",
                  wait(lambda: srv.opt(p1, "@devpod_label") == "" and srv.windows()[w1][0] == base, timeout=20),
                  (srv.opt(p1, "@devpod_label"), srv.windows()))

        session("shell ttmux", "ttmux:sh")
        session("--offline shell ttmux", "ttmux:sh:offline", probe=False)

        if os.path.exists(hook_log):
            os.unlink(hook_log)
        for args in ("status ttmux", "diff ttmux", "backup ttmux", "doctor --no-network ttmux", "list"):
            done = os.path.join(tmp, "done")
            srv.send(p1, f"{e2e.DEV} {args} >/dev/null 2>&1; touch {done}")
            wait(lambda: os.path.exists(done), timeout=300)
            os.unlink(done)
        check("noninteractive commands set no tmux options", not os.path.exists(hook_log),
              open(hook_log).read() if os.path.exists(hook_log) else "")
        srv.send(p1, f"{e2e.DEV} shell ttmux")
        wait(name_is(srv, p1, "ttmux:sh"), timeout=240)
        check("positive control: the hook sees the launcher's options", wait(lambda: os.path.exists(hook_log)))
        srv.send(p1, "exit")
        wait(lambda: srv.command(p1) == "sh", timeout=240)
    finally:
        if srv:
            srv.kill()
        check("shared devpod-proxy untouched", e2e.cleanup(keep))


def main():
    unit_only = "--unit-only" in sys.argv
    keep = "--keep" in sys.argv
    if not os.access(TMUX, os.X_OK):
        print("tmux is not installed; nothing to test")
        return 1
    tmp = tempfile.mkdtemp(prefix="devpod-tmux-")
    try:
        t_labels()
        for sub in ("unit", "int"):
            os.mkdir(os.path.join(tmp, sub))
        t_unit(os.path.join(tmp, "unit"))
        if not unit_only:
            t_integration(os.path.join(tmp, "int"), keep)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    fails = [r for r in RESULTS if r[0] == "FAIL"]
    print(f"\n{len(RESULTS) - len(fails)} passed, {len(fails)} failed")
    for f in fails:
        print(f"FAIL {f[1]}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
