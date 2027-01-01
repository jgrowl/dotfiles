#!/usr/bin/python3 -I
"""End-to-end tests for `dev reinit` with disposable fixtures.

Like e2e.py: an isolated test configuration and state under
~/.cache/devpod-test/<run>, unique test directories on both drives
(/mnt/{code,data}/.devpod-test-<run>), its own projects, containers and home
volumes. Real projects, the real registry and real backups are never
touched. Removes only its own artifacts unless --keep.

Covers: dry run; confirmation (non-interactive flags, typed words on a
terminal); unique-work detection (commits, side branches, uncommitted and
untracked files, ignored files, links, editor snapshot refs not counted);
commits integrated with `git am` recognized by patch-id; refusal while a
session is attached; the replacement itself (HEADs, refs, index, files of
every repository equal the original's; the original byte-identical; the
home volume, build outputs, exports and unrelated drive files kept; the
pre-reinit checkpoint restorable); three interrupted states resumed; full
reset of the home volume.

Usage: scripts/tests/dev-podman/reinit-e2e.py [--keep]
Needs the images from `dev rebuild`.
"""

import argparse
import hashlib
import json
import os
import pty
import pwd
import secrets
import shutil
import stat
import subprocess
import sys
import threading
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import srcenv  # noqa: E402
import testnet  # noqa: E402

HOME = pwd.getpwuid(os.getuid()).pw_dir
# DEVPOD_TEST_SOURCE=1 runs this source tree instead of the deployed launcher.
DEV, CFG_SRC = srcenv.launcher("reinit")
LIB_DIR = os.path.join(os.path.dirname(os.path.dirname(DEV)), "lib", "dev-podman") \
    if os.environ.get("DEVPOD_TEST_SOURCE") == "1" else os.path.join(HOME, ".local", "lib", "dev-podman")
REAL_CFG = os.path.join(HOME, ".config", "dev-podman")
IMAGE = "localhost/devpod:latest"
GIT = "/usr/bin/git"
PODMAN = "/usr/bin/podman"

RUN = time.strftime("%Y%m%d%H%M%S") + "-" + secrets.token_hex(3)
T = os.path.join(HOME, ".cache", "devpod-test", RUN)
CFG = os.path.join(T, "config")
STATE = os.path.join(T, "state")
SRC = os.path.join(T, "src")
CODE = f"/mnt/code/.devpod-test-{RUN}"
DATA = f"/mnt/data/.devpod-test-{RUN}"
PROJ = os.path.join(SRC, "proj")
WS = f"{CODE}/workspaces/proj"
ALIAS = "rproj"
IDENT = ["-c", "user.name=Test", "-c", "user.email=test@example.invalid"]

RESULTS = []


def env(extra=None):
    e = {"PATH": "/usr/bin:/bin", "HOME": HOME, "LANG": "C.UTF-8", "USER": pwd.getpwuid(os.getuid()).pw_name,
         "XDG_RUNTIME_DIR": os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}"),
         "DEVPOD_CONFIG_DIR": CFG, "DEVPOD_STATE_DIR": STATE, "TERM": "dumb"}
    if extra:
        e.update(extra)
    return e


def dev(*args, cwd=None, timeout=3600, stdin=None):
    return subprocess.run([DEV, *args], cwd=cwd or T, env=env(), stdin=stdin if stdin is not None else subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)


def dev_tty(args, answers, timeout=1800):
    """Run dev with a terminal on stdin, typing answers (one per line)."""
    master, slave = pty.openpty()
    p = subprocess.Popen([DEV, *args], cwd=T, env=env(), stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    os.close(slave)
    os.write(master, "".join(a + "\n" for a in answers).encode())
    try:
        o, e = p.communicate(timeout=timeout)
    finally:
        os.close(master)
    return subprocess.CompletedProcess(p.args, p.returncode, o, e)


def out(p):
    return p.stdout.decode(errors="replace") + p.stderr.decode(errors="replace")


def sandbox(script, timeout=600):
    """Run a shell script inside the project's container (never Git on the host)."""
    return dev("run", ALIAS, "--", "bash", "-c", "set -e; cd " + WS + "; " + script, timeout=timeout)


def hgit(repo, *args, check=True):
    p = subprocess.run([GIT, "-C", repo, "-c", "protocol.file.allow=always", *args],
                       env={"PATH": "/usr/bin:/bin", "HOME": T, "GIT_CONFIG_NOSYSTEM": "1",
                            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
                            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.invalid",
                            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_OPTIONAL_LOCKS": "0"},
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if check and p.returncode != 0:
        raise AssertionError(f"git {args}: {p.stderr.decode()}")
    return p.stdout.decode()


def cgit(path, *args):
    """Read-only Git inside a throwaway, network-less container."""
    p = subprocess.run([PODMAN, "run", "--rm", "--log-driver=none", "--network=none", "--cap-drop=ALL",
                        "--read-only", "--userns=keep-id:uid=1000,gid=1000", "--user", "1000:1000", "--passwd=false",
                        "-e", "HOME=/tmp", "-e", "GIT_CONFIG_NOSYSTEM=1", "-e", "GIT_OPTIONAL_LOCKS=0",
                        "--tmpfs", "/tmp", "-v", "/mnt/code:/mnt/code:ro,bind", "--entrypoint", "/usr/bin/git", IMAGE,
                        "-c", "safe.directory=*", "-c", "core.fsmonitor=false", "-C", path, *args],
                       env=env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=300)
    return p.stdout.decode()


def tree_hash(root):
    h = hashlib.sha256()
    for dirpath, dirnames, files in os.walk(root):
        dirnames.sort()
        for name in sorted(dirnames + files):
            p = os.path.join(dirpath, name)
            st = os.lstat(p)
            h.update(f"{os.path.relpath(p, root)}|{stat.S_IFMT(st.st_mode)}|{st.st_mode & 0o777}|{st.st_mtime_ns}|".encode())
            if stat.S_ISLNK(st.st_mode):
                h.update(os.readlink(p).encode())
            elif stat.S_ISREG(st.st_mode):
                with open(p, "rb") as f:
                    h.update(hashlib.sha256(f.read()).digest())
    return h.hexdigest()


def check(name, cond, detail=""):
    RESULTS.append(("PASS" if cond else "FAIL", name, detail))
    print(f"[{'PASS' if cond else 'FAIL'}] {name}" + (f" -- {detail}" if detail and not cond else ""), flush=True)
    return cond


def write(path, text, mode=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    if mode:
        os.chmod(path, mode)


def snapshot(path, git_fn):
    return {k: git_fn(path, *a) for k, a in {
        "head": ("rev-parse", "HEAD"), "branch": ("symbolic-ref", "-q", "HEAD"),
        "status": ("status", "--porcelain=v1", "-uall", "--ignore-submodules=none"),
        "staged": ("diff", "--cached", "--no-ext-diff"), "unstaged": ("diff", "--no-ext-diff"),
        "refs": ("for-each-ref", "--format=%(objectname) %(refname)"), "stash": ("stash", "list", "--format=%H %gs"),
    }.items()}


def hgit_ro(path, *args):
    return hgit(path, *args, check=False)


def pid_of(alias):
    for line in dev("list").stdout.decode().splitlines():
        parts = line.split()
        if len(parts) > 1 and alias in parts[1].split(","):
            return parts[0]
    raise AssertionError(f"no project {alias}")


def registry(pid):
    return os.path.join(CFG, "registry", "projects", f"{pid}.json")


def checkpoints(pid):
    return sorted(os.listdir(os.path.join(STATE, "backups", pid, "checkpoints")))


def volume_exists(pid):
    return subprocess.run([PODMAN, "volume", "exists", f"devpod-{pid}-home"], env=env()).returncode == 0


# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------

PROXY_BEFORE = None


def setup():
    global PROXY_BEFORE
    PROXY_BEFORE = testnet.proxy_state(env())
    for d in (CFG, STATE, SRC, os.path.join(CFG, "network")):
        os.makedirs(d, mode=0o700, exist_ok=True)
    os.makedirs(CODE)
    os.makedirs(DATA)
    shutil.copy(os.path.join(REAL_CFG, "drives.toml"), os.path.join(CFG, "drives.toml"))
    shutil.copy(os.path.join(REAL_CFG, "network", "allow.txt"), os.path.join(CFG, "network", "allow.txt"))
    srcenv.config_links(CFG_SRC, CFG)
    write(os.path.join(CFG, "policy.toml"), f"""
[storage]
workspace_root = "{CODE}/workspaces"
build_root = "{CODE}/build"
source_roots = ["{SRC}"]
min_backup_free_gib = 5
""" + testnet.policy_section(RUN, env()))
    # Unrelated files on both drives, including names a reinit uses itself.
    for rel in ("workspaces/unrelated/keep.txt", "workspaces/.devpod-staging-ffffffffffffffff/keep.txt",
                "workspaces/.devpod-retired-other-20200101T000000-abcdef/keep.txt", "build/other/keep.txt"):
        write(f"{CODE}/{rel}", "unrelated\n")
    write(f"{DATA}/keep.txt", "unrelated\n")


def make_fixture(root):
    os.makedirs(root)
    hgit(root, "init", "-q", "-b", "main")
    write(f"{root}/a.txt", "alpha\n")
    write(f"{root}/b.txt", "beta\n")
    write(f"{root}/bin/run.sh", "#!/bin/sh\necho run\n", 0o755)
    write(f"{root}/.gitignore", "target\n/datasets/\n*.log\n")
    os.symlink("a.txt", f"{root}/link-to-a")
    hgit(root, "add", "-A")
    hgit(root, "commit", "-q", "-m", "initial")
    sub_origin = os.path.join(T, "sub-origin")
    os.makedirs(sub_origin)
    hgit(sub_origin, "init", "-q", "-b", "main")
    write(f"{sub_origin}/s.txt", "sub\n")
    hgit(sub_origin, "add", "s.txt")
    hgit(sub_origin, "commit", "-q", "-m", "sub initial")
    hgit(root, "submodule", "add", "-q", sub_origin, "crates/sub")
    hgit(root, "commit", "-q", "-m", "add submodule")
    nested = f"{root}/tools/nested"
    os.makedirs(nested)
    hgit(nested, "init", "-q", "-b", "trunk")
    write(f"{nested}/n.txt", "nested\n")
    hgit(nested, "add", "n.txt")
    hgit(nested, "commit", "-q", "-m", "nested initial")
    write(f"{root}/notes.md", "untracked notes\n")
    write(f"{root}/x.log", "ignored log\n")
    os.makedirs(f"{DATA}/ds")
    write(f"{DATA}/ds/hello.txt", "dataset\n")
    os.makedirs(f"{root}/datasets")
    os.symlink(f"{DATA}/ds", f"{root}/datasets/ds")
    os.makedirs(f"{DATA}/oldtarget")
    os.symlink(f"{DATA}/oldtarget", f"{root}/target")


def matches_original(label):
    for p in ("", "crates/sub", "tools/nested"):
        a, b = snapshot(os.path.join(PROJ, p), hgit_ro), snapshot(os.path.join(WS, p), cgit)
        for k in a:
            check(f"{label}: {p or '.'} {k} equals the original", a[k] == b[k], f"\norig: {a[k][:300]!r}\nnew:  {b[k][:300]!r}")


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

def t_init():
    r = dev("--yes", "init", "--root", PROJ, "--alias", ALIAS, timeout=1800)
    return check("init the fixture", r.returncode == 0 and os.path.isdir(WS), out(r)[-1500:])


def t_clean_dry_run(pid):
    ino, n = os.stat(WS).st_ino, len(checkpoints(pid))
    r = dev("reinit", ALIAS, "--dry-run")
    o = out(r)
    check("dry run of a clean checkout succeeds", r.returncode == 0, o[-1500:])
    check("dry run shows what is replaced and kept", all(s in o for s in ("Replaced", "Kept", WS, "build outputs",
                                                                          "container home", "checkpoints")), o[-1500:])
    check("dry run finds no unique work", "none: everything in the checkout is in the original" in o, o[-1500:])
    check("dry run changes nothing", os.stat(WS).st_ino == ino and len(checkpoints(pid)) == n
          and json.load(open(registry(pid)))["state"] == "ready")
    r = dev("reinit", ALIAS)
    check("without a terminal, reinit needs --yes", r.returncode != 0 and "--yes" in out(r) and os.stat(WS).st_ino == ino,
          out(r)[-600:])
    r = dev_tty(["reinit", ALIAS], ["no"])
    check("on a terminal, a wrong confirmation word cancels", r.returncode != 0 and "cancelled" in out(r)
          and os.stat(WS).st_ino == ino, out(r)[-600:])
    vol = volume_exists(pid)
    r = dev_tty(["reinit", ALIAS, "--full"], [ALIAS, "no"])
    check("full reset asks a second confirmation, and cancels on a wrong word",
          r.returncode != 0 and "reset home" in out(r) and os.stat(WS).st_ino == ino and volume_exists(pid) == vol,
          out(r)[-600:])


def t_unique_detected():
    r = sandbox(
        "g() { git " + " ".join(IDENT) + " \"$@\"; }; "
        "echo sandbox >> b.txt; g commit -qam 'sandbox commit on main'; "
        "g switch -qc side; echo side > side.txt; g add side.txt; g commit -qm 'sandbox side branch'; g switch -q main; "
        "echo edited >> a.txt; echo new > new.txt; echo log > made.log; "
        f"ln -s {DATA}/ds datasets/sbx; "
        "t=$(git write-tree); c=$(echo snap | g commit-tree $t); git update-ref refs/worktree/codecompanion/baseline $c")
    check("sandbox work made inside the container", r.returncode == 0, out(r)[-800:])
    r = dev("reinit", ALIAS, "--yes")
    o = out(r)
    check("unique work refuses --yes without --discard-unique", r.returncode != 0 and "--discard-unique" in o, o[-1500:])
    check("unique commit on HEAD reported", "sandbox commit on main" in o, o[-2000:])
    check("unique commit on another branch reported", "sandbox side branch" in o, o[-2000:])
    check("uncommitted and untracked files reported", "a.txt" in o and "new.txt" in o, o[-2000:])
    check("ignored file (in no checkpoint) reported", "made.log" in o, o[-2000:])
    check("symlink made in the checkout reported", "datasets/sbx" in o, o[-2000:])
    check("editor snapshot ref reported but not counted", "not counted: 1 editor snapshot refs" in o, o[-2000:])
    check("checkout untouched after refusal", os.path.isfile(f"{WS}/new.txt"))


def t_integrated_not_unique(pid):
    r = dev("export", ALIAS)
    exp = os.path.join(STATE, "exports", pid)
    mbox = [os.path.join(dp, f) for dp, _, fs in os.walk(exp) for f in fs if f == "patches.mbox"]
    check("export written with patches", r.returncode == 0 and mbox, out(r)[-600:])
    if not mbox:
        return
    # Integrate on the host original deliberately: git am rewrites the commit
    # (new committer time), so only its patch-id matches the sandbox's.
    time.sleep(1.1)
    hgit(PROJ, "am", "-q", mbox[0])
    r = sandbox("git checkout -- a.txt; rm -f new.txt made.log datasets/sbx; git branch -qD side")
    check("sandbox-only work removed", r.returncode == 0, out(r)[-600:])
    r = dev("reinit", ALIAS, "--dry-run")
    o = out(r)
    check("a commit integrated with git am is not unique (patch-id)", r.returncode == 0
          and "none: everything in the checkout is in the original" in o and "HEAD differs" in o, o[-2000:])


def t_session_refused():
    res = {}
    th = threading.Thread(target=lambda: res.setdefault("r", dev("run", ALIAS, "--", "sleep", "25")))
    th.start()
    pid = pid_of(ALIAS)
    sdir = os.path.join(STATE, "sessions", pid)
    for _ in range(100):
        time.sleep(0.2)
        if os.path.isdir(sdir) and any(n.endswith(".session") for n in os.listdir(sdir)):
            break
    time.sleep(1)
    r = dev("reinit", ALIAS, "--yes")
    check("reinit refused while a session is attached", r.returncode != 0 and "attached" in out(r)
          and json.load(open(registry(pid)))["state"] == "ready", out(r)[-600:])
    th.join()


def t_replace(pid):
    r = sandbox("echo precious >> notes.md; touch /home/dev/reinit-marker")
    check("uncommitted sandbox work and a home marker", r.returncode == 0, out(r)[-400:])
    write(f"{CODE}/build/{pid}/kept-build-output.txt", "build output\n")
    exports_before = sorted(os.listdir(os.path.join(STATE, "exports", pid)))
    orig = tree_hash(PROJ)
    cps_before = checkpoints(pid)
    r = dev("reinit", ALIAS, "--yes")
    check("uncommitted work blocks plain --yes", r.returncode != 0 and "notes.md" in out(r), out(r)[-1200:])
    r = dev("reinit", ALIAS, "--yes", "--discard-unique", timeout=3600)
    o = out(r)
    check("reinit with --yes --discard-unique succeeds", r.returncode == 0, o[-2500:])
    print(o[-2500:])
    rec = json.load(open(registry(pid)))
    check("registry ready, new baseline, journal cleared", rec["state"] == "ready" and "reinit" not in rec
          and rec["baseline"] != cps_before[0] and rec["baseline"].endswith("-baseline"), json.dumps(rec)[:600])
    matches_original("after reinit")
    check("the precious edit is gone from the checkout", "precious" not in open(f"{WS}/notes.md").read())
    check("the original is byte-identical", tree_hash(PROJ) == orig)
    check("all earlier checkpoints kept", set(cps_before) <= set(checkpoints(pid)))
    check("exports kept", set(exports_before) <= set(os.listdir(os.path.join(STATE, "exports", pid))))
    check("build outputs kept", os.path.isfile(f"{CODE}/build/{pid}/kept-build-output.txt"))
    tgt = os.readlink(f"{WS}/target") if os.path.islink(f"{WS}/target") else ""
    check("target link points into the build dir", tgt.startswith(f"{CODE}/build/{pid}"), tgt)
    check("dataset link recreated", os.readlink(f"{WS}/datasets/ds") == f"{DATA}/ds")
    check("ignored file of the original not copied", not os.path.lexists(f"{WS}/x.log"))
    parent = os.listdir(f"{CODE}/workspaces")
    check("no retired or staging leftovers of this run", not [n for n in parent if n.startswith(".devpod-")
                                                              and "ffffffff" not in n and "-other-" not in n], parent)
    r = dev("run", ALIAS, "--", "test", "-e", "/home/dev/reinit-marker")
    check("container home kept by default", r.returncode == 0, out(r)[-300:])
    pre = rec["reinits"][-1]["pre_checkpoint"]
    dest = os.path.join(T, "restored-pre")
    r = dev("restore", ALIAS, "--checkpoint", pre, dest)
    check("pre-reinit checkpoint restores (verified)", r.returncode == 0, out(r)[-600:])
    check("restored tree holds the discarded edit", "precious" in open(f"{dest}/tree/notes.md").read())
    r = dev("status", ALIAS)
    check("status reports the reinit and its checkpoint", "previous checkout in checkpoint" in out(r), out(r)[-600:])
    r = dev("diff", ALIAS, "--stat")
    check("dev diff: nothing differs from the new baseline", "(0 files differ" in out(r), out(r)[-600:])


def _journal(pid, stage, marker=None, initial=True):
    rec = json.load(open(registry(pid)))
    token = secrets.token_hex(6)
    j = {"started": "test", "full": False, "token": token, "old_baseline": rec["baseline"],
         "new_baseline": rec["baseline"], "pre_checkpoint": checkpoints(pid)[-1],
         "retired": f".devpod-test-{RUN}/workspaces/.devpod-retired-proj-20261230T000000-{token[:6]}",
         "staging": f".devpod-staging-{token}", "marker": marker or f"{pid} reinit-{token}", "unique": 0, "stage": stage}
    if not initial:
        j["initial"] = None
    rec["state"], rec["reinit"] = "reinitializing", j
    with open(registry(pid), "w") as f:
        json.dump(rec, f)
    return j


def t_interrupted(pid):
    orig = tree_hash(PROJ)
    # 1. Interrupted after the old checkout was moved aside, with a partial copy.
    j = _journal(pid, "retired")
    retired = f"/mnt/code/{j['retired']}"
    os.rename(WS, retired)
    write(f"{CODE}/workspaces/{j['staging']}/partial.txt", "partial\n")
    r = dev("run", ALIAS, "--", "true")
    check("sessions refused during an unfinished reinit", r.returncode != 0 and "reinit" in out(r), out(r)[-400:])
    r = dev("status", ALIAS)
    check("status shows the unfinished reinit", "UNFINISHED" in out(r), out(r)[-400:])
    r = dev("reinit", ALIAS, "--yes", timeout=3600)
    check("interrupted after retire: resumed and finished", r.returncode == 0 and os.path.isdir(WS), out(r)[-1500:])
    check("retired copy and partial staging removed", not os.path.lexists(retired)
          and not os.path.lexists(f"{CODE}/workspaces/{j['staging']}"))
    matches_original("after resume (retired)")
    # 2. Interrupted after the new checkout was published.
    marker = open(f"{WS}/.git/devpod-project").read().strip()
    j = _journal(pid, "published", marker=marker)
    write(f"/mnt/code/{j['retired']}/old.txt", "old checkout\n")
    ino = os.stat(WS).st_ino
    n = len(checkpoints(pid))
    r = dev("reinit", ALIAS, "--yes")
    check("interrupted after publish: finished without reseeding", r.returncode == 0 and os.stat(WS).st_ino == ino
          and not os.path.lexists(f"/mnt/code/{j['retired']}") and len(checkpoints(pid)) == n + 1, out(r)[-1200:])
    # 3. Interrupted before the checkout was touched.
    j = _journal(pid, "confirmed")
    ino = os.stat(WS).st_ino
    r = dev("reinit", ALIAS, "--yes")
    rec = json.load(open(registry(pid)))
    check("interrupted before any change: journal dropped, checkout unchanged", r.returncode == 0
          and os.stat(WS).st_ino == ino and rec["state"] == "ready" and "reinit" not in rec, out(r)[-800:])
    check("the original is byte-identical after the resumes", tree_hash(PROJ) == orig)


def t_full(pid):
    r = dev("reinit", ALIAS, "--yes", "--full")
    check("full reset needs --yes-full", r.returncode != 0 and "--yes-full" in out(r) and volume_exists(pid), out(r)[-600:])
    r = dev("reinit", ALIAS, "--yes", "--full", "--yes-full", timeout=3600)
    check("full reset succeeds", r.returncode == 0, out(r)[-1500:])
    check("home volume removed", not volume_exists(pid))
    r = dev("run", ALIAS, "--", "bash", "-c", "test ! -e /home/dev/reinit-marker && test -d /home/dev")
    check("next session starts with a fresh home", r.returncode == 0 and volume_exists(pid), out(r)[-400:])
    rec = json.load(open(registry(pid)))
    check("full reset recorded", rec.get("reinits", [{}])[-1].get("full") is True)
    matches_original("after full reset")


def t_unrelated():
    for rel in ("workspaces/unrelated/keep.txt", "workspaces/.devpod-staging-ffffffffffffffff/keep.txt",
                "workspaces/.devpod-retired-other-20200101T000000-abcdef/keep.txt", "build/other/keep.txt"):
        check(f"unrelated {rel} untouched", open(f"{CODE}/{rel}").read() == "unrelated\n")
    check("unrelated data-drive file untouched", open(f"{DATA}/keep.txt").read() == "unrelated\n")


def cleanup(keep):
    for line in dev("list").stdout.decode().splitlines():
        pid = line.split()[0] if line.strip() else None
        if pid and not keep:
            subprocess.run([PODMAN, "rm", "-f", f"devpod-{pid}"], env=env(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            subprocess.run([PODMAN, "volume", "rm", "-f", f"devpod-{pid}-home"], env=env(), stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL)
    if not keep:
        testnet.cleanup(RUN, env())
    after = testnet.proxy_state(env())
    check("shared devpod-proxy untouched by the tests", after == PROXY_BEFORE, f"{PROXY_BEFORE} -> {after}")
    if keep:
        print(f"kept test artifacts: {T} {CODE} {DATA}")
        return
    for d in (CODE, DATA, T):
        if ".devpod-test-" in d or d == T:
            subprocess.run([PODMAN, "unshare", "rm", "-rf", "--one-file-system", d], env=env())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep", action="store_true")
    a = ap.parse_args()
    setup()
    make_fixture(PROJ)
    try:
        if t_init():
            pid = pid_of(ALIAS)
            t_clean_dry_run(pid)
            t_unique_detected()
            t_integrated_not_unique(pid)
            t_session_refused()
            t_replace(pid)
            t_interrupted(pid)
            t_full(pid)
            t_unrelated()
    finally:
        cleanup(a.keep)
    fails = [r for r in RESULTS if r[0] == "FAIL"]
    print(f"\n{len(RESULTS) - len(fails)} passed, {len(fails)} failed")
    for f in fails:
        print(f"FAIL {f[1]}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
