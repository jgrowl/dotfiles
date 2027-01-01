#!/usr/bin/python3 -I
"""End-to-end tests for the dev-podman launcher with disposable fixtures.

Uses an isolated test configuration (DEVPOD_CONFIG_DIR/DEVPOD_STATE_DIR under
~/.cache/devpod-test/<run>) and unique test directories on both drives
(/mnt/{code,data}/.devpod-test-<run>). Real projects, the real registry and
real backups are never touched. Removes only its own artifacts unless --keep.

Usage: scripts/tests/dev-podman/e2e.py [--keep] [--only NAME[,NAME]] [--skip-nvim]
Needs the images from `dev rebuild`. The run has its own proxy container,
networks and subnet (testnet.py); the shared devpod-proxy used by running
sessions is never started, restarted or reconfigured (checked at the end).
"""

import argparse
import hashlib
import json
import os
import pwd
import secrets
import shutil
import stat
import subprocess
import sys
import threading
import time

sys.dont_write_bytecode = True  # imports the deployed launcher; leave no __pycache__ there
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import srcenv  # noqa: E402
import testnet  # noqa: E402


HOME = pwd.getpwuid(os.getuid()).pw_dir
# DEVPOD_TEST_SOURCE=1 runs this source tree instead of the deployed launcher.
DEV, CFG_SRC = srcenv.launcher("e2e")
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
SRC_B = os.path.join(T, "src-b")
CODE = f"/mnt/code/.devpod-test-{RUN}"
DATA = f"/mnt/data/.devpod-test-{RUN}"

RESULTS = []
PROXY_BEFORE = None


def env(extra=None):
    e = {"PATH": "/usr/bin:/bin", "HOME": HOME, "LANG": "C.UTF-8", "USER": pwd.getpwuid(os.getuid()).pw_name,
         "XDG_RUNTIME_DIR": os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}"),
         "DEVPOD_CONFIG_DIR": CFG, "DEVPOD_STATE_DIR": STATE, "TERM": "dumb"}
    if extra:
        e.update(extra)
    return e


def run(argv, cwd=None, input=None, check=False, timeout=1800, extra_env=None):
    p = subprocess.run(argv, cwd=cwd, input=input, env=env(extra_env), stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, timeout=timeout)
    if check and p.returncode != 0:
        raise AssertionError(f"{argv[:4]} failed ({p.returncode}): {p.stderr.decode(errors='replace')[-1500:]}")
    return p


def dev(*args, cwd=None, check=False, timeout=3600, input=b"", cfg=None):
    extra = {"DEVPOD_CONFIG_DIR": cfg} if cfg else None
    return run([DEV, *args], cwd=cwd or T, check=check, timeout=timeout, input=input, extra_env=extra)


def out(p):
    return p.stdout.decode(errors="replace") + p.stderr.decode(errors="replace")


def hgit(repo, *args, check=True):
    p = subprocess.run([GIT, "-C", repo, "-c", "protocol.file.allow=always", *args],
                       env={"PATH": "/usr/bin:/bin", "HOME": T, "GIT_CONFIG_NOSYSTEM": "1",
                            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
                            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.invalid",
                            "GIT_CONFIG_GLOBAL": "/dev/null"},
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if check and p.returncode != 0:
        raise AssertionError(f"git {args}: {p.stderr.decode()}")
    return p.stdout.decode()


def cgit(path, *args, mount=None):
    """Git inside a throwaway, network-less container (never on the host)."""
    mount = mount or "/mnt/code"
    p = subprocess.run([PODMAN, "run", "--rm", "--log-driver=none", "--network=none", "--cap-drop=ALL",
                        "--read-only", "--userns=keep-id:uid=1000,gid=1000", "--user", "1000:1000", "--passwd=false",
                        "-e", "HOME=/tmp", "-e", "GIT_CONFIG_NOSYSTEM=1", "-e", "GIT_OPTIONAL_LOCKS=0",
                        "--tmpfs", "/tmp", "-v", f"{mount}:{mount}:ro,bind", "--entrypoint", "/usr/bin/git", IMAGE,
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
            h.update(f"{os.path.relpath(p, root)}|{stat.S_IFMT(st.st_mode)}|{st.st_mode & 0o777}|".encode())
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


# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------

def setup():
    global PROXY_BEFORE
    PROXY_BEFORE = testnet.proxy_state(env())
    for d in (CFG, STATE, SRC, SRC_B, os.path.join(CFG, "network")):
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
source_roots = ["{SRC}", "{SRC_B}"]
min_backup_free_gib = 5
""" + testnet.policy_section(RUN, env()))


def make_fixture(root):
    """A repository with every state the seeding must preserve."""
    os.makedirs(root)
    hgit(root, "init", "-q", "-b", "main")
    write(f"{root}/a.txt", "alpha\n")
    write(f"{root}/del.txt", "to be deleted\n")
    write(f"{root}/staged-del.txt", "staged deletion\n")
    write(f"{root}/bin/run.sh", "#!/bin/sh\necho run\n", 0o755)
    write(f"{root}/src/lib.rs", "pub fn f() {}\n")
    write(f"{root}/.gitignore", "target\n/datasets/\n/vendor-ignored/\n*.log\n")
    os.symlink("a.txt", f"{root}/link-to-a")
    os.symlink(os.path.join(HOME, ".ssh", "devpod-test-nonexistent"), f"{root}/unsafe-link")
    hgit(root, "add", "-A")
    hgit(root, "commit", "-q", "-m", "initial")
    hgit(root, "switch", "-q", "-c", "feature")
    write(f"{root}/feature.txt", "feature work\n")
    hgit(root, "add", "feature.txt")
    hgit(root, "commit", "-q", "-m", "feature commit")
    # submodule with absorbed git dir
    sub_origin = os.path.join(T, "sub-origin")
    os.makedirs(sub_origin)
    hgit(sub_origin, "init", "-q", "-b", "main")
    write(f"{sub_origin}/s.txt", "sub\n")
    hgit(sub_origin, "add", "s.txt")
    hgit(sub_origin, "commit", "-q", "-m", "sub initial")
    hgit(root, "submodule", "add", "-q", sub_origin, "crates/sub")
    hgit(root, "commit", "-q", "-m", "add submodule")
    hgit(f"{root}/crates/sub", "checkout", "-q", "--detach")
    write(f"{root}/crates/sub/s.txt", "sub dirty\n")
    # stash
    write(f"{root}/a.txt", "stashed change\n")
    hgit(root, "stash", "push", "-q", "-m", "test stash")
    # staged + unstaged on the same file, deletions, mode change
    write(f"{root}/a.txt", "alpha staged\n")
    hgit(root, "add", "a.txt")
    write(f"{root}/a.txt", "alpha staged\nplus unstaged\n")
    os.unlink(f"{root}/del.txt")
    hgit(root, "rm", "-q", "staged-del.txt")
    os.chmod(f"{root}/src/lib.rs", 0o755)
    # untracked: kept, secret-like, too large
    write(f"{root}/notes.md", "untracked notes\n")
    write(f"{root}/.env", "SECRET=not-a-real-secret\n")
    with open(f"{root}/big.bin", "wb") as f:
        f.truncate(60 << 20)
    # nested independent repo (untracked)
    nested = f"{root}/tools/nested"
    os.makedirs(nested)
    hgit(nested, "init", "-q", "-b", "trunk")
    write(f"{nested}/n.txt", "nested\n")
    hgit(nested, "add", "n.txt")
    hgit(nested, "commit", "-q", "-m", "nested initial")
    write(f"{nested}/n.txt", "nested dirty\n")
    # nested repo inside an ignored directory (kept) and inside datasets (bulk, excluded)
    for d in (f"{root}/vendor-ignored/lib", f"{root}/datasets/bulkrepo"):
        os.makedirs(d)
        hgit(d, "init", "-q", "-b", "main")
        write(f"{d}/x.txt", "x\n")
        hgit(d, "add", "x.txt")
        hgit(d, "commit", "-q", "-m", "x")
    # datasets: a link into /mnt/data (kept), a host-only real dir (excluded)
    os.makedirs(f"{DATA}/ds")
    write(f"{DATA}/ds/hello.txt", "dataset on the data drive\n")
    os.symlink(f"{DATA}/ds", f"{root}/datasets/ds")
    write(f"{root}/datasets/homeonly/h.txt", "host-only data\n")
    # build output: a target link into the data drive (redirected to the build dir)
    os.makedirs(f"{DATA}/oldtarget")
    os.symlink(f"{DATA}/oldtarget", f"{root}/target")
    write(f"{root}/x.log", "ignored log\n")


def repo_snapshot(path, git_fn):
    keys = {}
    keys["head"] = git_fn(path, "rev-parse", "HEAD").strip()
    keys["branch"] = git_fn(path, "symbolic-ref", "-q", "HEAD").strip()
    keys["status"] = git_fn(path, "status", "--porcelain=v1", "-uall", "--ignore-submodules=none")
    keys["staged"] = git_fn(path, "diff", "--cached", "--no-ext-diff")
    keys["unstaged"] = git_fn(path, "diff", "--no-ext-diff")
    keys["refs"] = git_fn(path, "for-each-ref", "--format=%(objectname) %(refname)")
    keys["stash"] = git_fn(path, "stash", "list", "--format=%H %gs")
    return keys


def hgit_ro(path, *args):
    return hgit(path, *args, check=False)


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

def t_drives():
    bad_cfg = os.path.join(T, "config-bad")
    shutil.copytree(CFG, bad_cfg, symlinks=True)
    p = os.path.join(bad_cfg, "drives.toml")
    text = open(p).read()
    import re
    text = re.sub(r'(path = "/mnt/data"\nuuid = ")[^"]+', r"\g<1>00000000-0000-0000-0000-000000000000", text)
    open(p, "w").write(text)
    write(f"{SRC}/wrongdrive/x.txt", "x\n")
    hgit(f"{SRC}/wrongdrive", "init", "-q")
    r = dev("--yes", "init", "--root", f"{SRC}/wrongdrive", cfg=bad_cfg)
    check("wrong drive identity refused", r.returncode != 0 and "not the expected one" in out(r), out(r)[-300:])
    check("nothing created for the wrong drive", not os.path.exists(f"{CODE}/workspaces/wrongdrive"))
    r = dev("status", "--help", cfg=bad_cfg)
    sys.path.insert(0, os.path.join(HOME, ".local", "lib", "dev-podman"))
    from devpod.drives import verify_drive
    s = verify_drive("/mnt/devpod-missing-test", {})
    check("missing drive path detected", not s.ok and "does not exist" in s.problems[0])
    s = verify_drive(CODE, {})
    check("non-mount-point directory rejected", not s.ok and "not a mount point" in s.problems[0])
    r = dev("doctor", "--no-network", cfg=bad_cfg)
    check("doctor still runs with a wrong drive", "drive /mnt/data" in out(r) and "FAIL" in out(r))


def t_ambiguous(proj):
    r = dev("--yes", "init", cwd=f"{proj}/tools/nested")
    check("nested repository launch is reported as ambiguous", r.returncode != 0 and "nested" in out(r), out(r)[-300:])
    r = dev("--yes", "init", "--root", HOME)
    check("importing the home directory refused", r.returncode != 0 and "too broad" in out(r))
    r = dev("--yes", "init", "--root", "/mnt/data")
    check("importing a drive refused", r.returncode != 0)


def t_init(proj):
    before = tree_hash(proj)
    snap_orig = {p: repo_snapshot(os.path.join(proj, p), hgit_ro) for p in ("", "crates/sub", "tools/nested")}
    r = dev("--yes", "init", "--root", proj, "--alias", "tproj", timeout=1800)
    ok = check("init with fixture", r.returncode == 0, out(r)[-2000:])
    print(out(r)[-2500:])
    check("original tree byte-identical after init", tree_hash(proj) == before)
    if not ok:
        return None
    ws = f"{CODE}/workspaces/proj"
    check("workspace at mapped path", os.path.isdir(ws), ws)
    # Excluded on purpose: the credential-like and oversized untracked files.
    snap_orig[""]["status"] = "".join(l for l in snap_orig[""]["status"].splitlines(keepends=True)
                                      if l not in ("?? .env\n", "?? big.bin\n"))
    for p, snap in snap_orig.items():
        got = repo_snapshot(os.path.join(ws, p), cgit)
        for k in snap:
            check(f"seed matches original: {p or '.'} {k}", got[k] == snap[k],
                  f"\norig: {snap[k][:400]!r}\nnew:  {got[k][:400]!r}")
    check("no remotes in seeded repo", cgit(ws, "remote").strip() == "")
    check("submodule is self-contained (.git directory)", os.path.isdir(f"{ws}/crates/sub/.git"))
    check("no alternates", not os.path.exists(f"{ws}/.git/objects/info/alternates"))
    check("no hooks copied", not os.listdir(f"{ws}/.git/hooks") if os.path.isdir(f"{ws}/.git/hooks") else True)
    check("secret-like untracked file excluded", not os.path.lexists(f"{ws}/.env"))
    check("large untracked file excluded", not os.path.lexists(f"{ws}/big.bin"))
    check("untracked source kept", open(f"{ws}/notes.md").read() == "untracked notes\n")
    check("exec bit preserved", os.stat(f"{ws}/bin/run.sh").st_mode & 0o111 != 0)
    check("symlink preserved verbatim", os.readlink(f"{ws}/link-to-a") == "a.txt")
    check("unsafe symlink kept as text only", os.readlink(f"{ws}/unsafe-link").endswith("devpod-test-nonexistent"))
    check("dataset link into the data drive kept", os.readlink(f"{ws}/datasets/ds") == f"{DATA}/ds")
    check("host-only dataset dir excluded", not os.path.lexists(f"{ws}/datasets/homeonly"))
    check("bulk nested repo under datasets excluded", not os.path.lexists(f"{ws}/datasets/bulkrepo"))
    check("nested repo in ignored dir kept", os.path.isdir(f"{ws}/vendor-ignored/lib/.git"))
    tgt = os.readlink(f"{ws}/target") if os.path.islink(f"{ws}/target") else ""
    check("target link redirected to the build dir", tgt.startswith(f"{CODE}/build/") and os.path.isdir(tgt), tgt)
    check("ignored log not copied", not os.path.lexists(f"{ws}/x.log"))
    return ws


def t_relaunch(proj, ws):
    ino = os.stat(ws).st_ino
    n_before = len(os.listdir(f"{STATE}/backups/{pid_of('tproj')}/checkpoints"))
    r = dev("--yes", "init", "--root", proj)
    check("second init reuses the registered checkout", r.returncode == 0 and os.stat(ws).st_ino == ino)
    res = {}

    def launch(i):
        res[i] = dev("run", "--", "true", cwd=proj)
    th = [threading.Thread(target=launch, args=(i,)) for i in range(2)]
    [t.start() for t in th]
    [t.join() for t in th]
    check("two simultaneous launches from the same folder", all(r.returncode == 0 for r in res.values()),
          " | ".join(out(r)[-300:] for r in res.values()))
    n_after = len(os.listdir(f"{STATE}/backups/{pid_of('tproj')}/checkpoints"))
    check("unchanged source creates no duplicate checkpoints", n_after == n_before, f"{n_before} -> {n_after}")
    r = dev("run", "--", "pwd", cwd=f"{proj}/src")
    check("subdirectory launch preserves the relative directory", r.stdout.decode().strip() == f"{ws}/src", out(r)[-300:])
    r = dev("run", "--", "pwd", cwd=f"{ws}/src")
    check("launch from inside the checkout reuses it", r.stdout.decode().strip() == f"{ws}/src", out(r)[-300:])
    r = dev("run", "--", "pwd", cwd=f"{proj}/tools/nested")
    check("nested repo of a registered project resolves to the project", r.stdout.decode().strip() == f"{ws}/tools/nested")


def pid_of(alias):
    for line in dev("list").stdout.decode().splitlines():
        parts = line.split()
        if len(parts) > 1 and alias in parts[1].split(","):
            return parts[0]
    raise AssertionError(f"no project {alias}")


def t_sandbox_work(proj, ws):
    script = r"""set -e
cd "$DEVPOD_WORKSPACE"
git config user.name Sandbox; git config user.email sandbox@example.invalid
echo "sandbox line" >> feature.txt
git add feature.txt
git commit -q -m "sandbox commit"
echo new > newfile.txt
rm notes.md
ln -s /etc/passwd evil-link
(cd crates/sub && git config user.name S && git config user.email s@example.invalid && git commit -q -am "sub sandbox commit")
"""
    before = tree_hash(proj)
    r = dev("run", "tproj", "--", "bash", "-c", script)
    check("sandbox edits and commits", r.returncode == 0, out(r)[-800:])
    check("original untouched by sandbox work", tree_hash(proj) == before)
    r = dev("diff", "tproj", "--stat", "--no-checkpoint")
    o = out(r)
    for needle in ("sandbox commit", "newfile.txt", "notes.md", "evil-link", "sub sandbox commit"):
        check(f"diff shows {needle}", needle in o, o[-1200:])
    pid = pid_of("tproj")
    objs = []
    for dirpath, _, files in os.walk(f"{STATE}/backups/{pid}/objects"):
        objs += [os.path.join(dirpath, f) for f in files]
    passwd = open("/etc/passwd", "rb").read()
    check("symlink target content never copied into backups",
          not any(open(o, "rb").read() == passwd for o in objs))


def t_symlink_traversal(ws):
    write(f"{DATA}/trap/lib.rs", "DATA-CANARY-CONTENT\n")
    r = dev("run", "tproj", "--", "bash", "-c", f'cd "$DEVPOD_WORKSPACE" && mv src src.real && ln -s {DATA}/trap src')
    check("sandbox replaces a tracked directory with a symlink", r.returncode == 0, out(r)[-400:])
    pid = pid_of("tproj")
    found = False
    for dirpath, _, files in os.walk(f"{STATE}/backups/{pid}/objects"):
        for f in files:
            if open(os.path.join(dirpath, f), "rb").read() == b"DATA-CANARY-CONTENT\n":
                found = True
    check("checkpoint does not follow a symlinked parent directory", not found)
    r = dev("run", "tproj", "--", "bash", "-c", 'cd "$DEVPOD_WORKSPACE" && rm src && mv src.real src')
    check("sandbox restores the directory", r.returncode == 0)


def t_both_sides(proj, ws):
    write(f"{proj}/host-side.txt", "changed on the host\n")
    hgit(proj, "add", "host-side.txt")
    hgit(proj, "commit", "-q", "-m", "host commit after import")
    r = dev("status", "tproj")
    check("status reports divergence of the original", "changed since import" in out(r), out(r)[-600:])
    r = dev("diff", "tproj", "--original", "--stat")
    check("original review lists the host change", "host-side.txt" in out(r) and "host commit after import" in out(r),
          out(r)[-800:])
    check("host change not applied to the checkout", not os.path.lexists(f"{ws}/host-side.txt"))
    check("sandbox change not applied to the original", not os.path.lexists(f"{proj}/newfile.txt"))


def t_export(ws):
    r = dev("export", "tproj")
    o = out(r)
    ok = check("export created", r.returncode == 0, o[-600:])
    if not ok:
        return
    dest = o.strip().split("written to ")[-1].split(" (")[0]
    summ = open(os.path.join(dest, "SUMMARY.md")).read()
    check("export summary lists the sandbox commit", "sandbox commit" in summ)
    root_dir = [d for d in os.listdir(dest) if d.endswith("-root")]
    check("root repository exported", bool(root_dir))
    if root_dir:
        rd = os.path.join(dest, root_dir[0])
        check("patch series present", "sandbox commit" in open(os.path.join(rd, "patches.mbox"), errors="replace").read())
        check("new file content exported", open(os.path.join(rd, "files", "newfile.txt")).read() == "new\n")
        check("commits bundle present", os.path.getsize(os.path.join(rd, "commits.bundle")) > 0)
    links = [os.path.join(dp, f) for dp, dn, fs in os.walk(dest) for f in fs + dn if os.path.islink(os.path.join(dp, f))]
    check("export contains no symlinks", not links, str(links))


def t_restore(ws):
    dest = os.path.join(T, "restore1")
    r = dev("restore", "tproj", "--checkpoint", "latest", dest)
    check("restore latest into a fresh directory (verified)", r.returncode == 0 and "verified" in out(r), out(r)[-800:])
    tree = os.path.join(dest, "tree")
    if os.path.isdir(tree):
        check("restored content matches the checkout",
              open(f"{tree}/feature.txt").read() == open(f"{ws}/feature.txt").read()
              and open(f"{tree}/a.txt").read() == open(f"{ws}/a.txt").read())
        w = repo_snapshot(ws, cgit)
        rr = repo_snapshot(tree, lambda p, *a: cgit(p, *a, mount=dest))
        for k in w:
            check(f"restored repo matches checkout: {k}", w[k] == rr[k], f"{w[k][:200]!r} vs {rr[k][:200]!r}")
    r = dev("restore", "tproj", "--checkpoint", "latest", dest)
    check("restore refuses an existing destination", r.returncode != 0 and "already exists" in out(r))
    r = dev("backup", "tproj", "--verify")
    check("backup --verify test-restores into the build dir", r.returncode == 0, out(r)[-600:])
    r = dev("backup", "tproj", "--list")
    check("checkpoint list shows baseline and later checkpoints", "baseline" in out(r) and "session" in out(r), out(r))


def t_collisions():
    other = f"{SRC_B}/proj"
    os.makedirs(other)
    hgit(other, "init", "-q")
    write(f"{other}/o.txt", "other\n")
    hgit(other, "add", "o.txt")
    hgit(other, "commit", "-q", "-m", "o")
    r = dev("--yes", "init", "--root", other)
    o = out(r)
    check("colliding workspace path gets a distinct name", r.returncode == 0 and f"{CODE}/workspaces/proj-" in o, o[-500:])
    os.makedirs(f"{CODE}/workspaces/blocked")
    write(f"{CODE}/workspaces/blocked/keep.txt", "unknown directory\n")
    b = f"{SRC}/blocked"
    os.makedirs(b)
    hgit(b, "init", "-q")
    write(f"{b}/f.txt", "f\n")
    r = dev("--yes", "init", "--root", b)
    check("unknown existing directory is never overwritten", r.returncode != 0 and "already exists" in out(r)
          and open(f"{CODE}/workspaces/blocked/keep.txt").read() == "unknown directory\n", out(r)[-300:])


def t_plain_and_missing():
    plain = f"{SRC}/plain"
    write(f"{plain}/readme.txt", "plain project\n")
    write(f"{plain}/.env", "X=1\n")
    r = dev("--yes", "init", "--dir", plain, "--alias", "tplain")
    ws = f"{CODE}/workspaces/plain"
    check("plain directory import", r.returncode == 0 and os.path.exists(f"{ws}/readme.txt"), out(r)[-500:])
    check("plain import excludes secrets", not os.path.lexists(f"{ws}/.env"))
    os.rename(ws, ws + ".moved")
    r = dev("run", "tplain", "--", "true")
    check("missing checkout reported with recovery options", r.returncode != 0 and "disappeared" in out(r)
          and not os.path.exists(ws), out(r)[-400:])
    r = dev("restore", "tplain", "--checkpoint", "latest", ws)
    check("restore to the registered path", r.returncode == 0, out(r)[-400:])
    r = dev("run", "tplain", "--", "cat", "readme.txt")
    check("restored checkout usable again", r.returncode == 0 and "plain project" in out(r))
    shutil.rmtree(ws + ".moved")


def t_lifecycle():
    pid = pid_of("tproj")
    sdir = os.path.join(STATE, "sessions", pid)
    os.makedirs(sdir, exist_ok=True)
    write(os.path.join(sdir, "99999-dead.session"), "")
    r = dev("run", "tproj", "--", "true")
    check("crashed previous session triggers a recovery checkpoint first",
          r.returncode == 0 and "did not end cleanly" in out(r) and not os.path.exists(os.path.join(sdir, "99999-dead.session")),
          out(r)[-500:])
    # A container whose recorded drive mounts differ (as after a remount) is refused.
    subprocess.run([PODMAN, "run", "-d", "--rm", "--name", f"devpod-{pid}", "--label", "devpod.mounts=stale",
                    "--network=none", "--entrypoint", "/usr/bin/sleep", IMAGE, "300"], env=env(), check=True,
                   stdout=subprocess.DEVNULL)
    r = dev("run", "tproj", "--", "true")
    check("stale container after a remount is refused", r.returncode != 0 and "stale mounts" in out(r), out(r)[-400:])
    r = dev("stop", "tproj")
    check("dev stop stops it safely and checkpoints", r.returncode == 0 and
          subprocess.run([PODMAN, "container", "exists", f"devpod-{pid}"], env=env()).returncode != 0, out(r)[-400:])
    res = {}

    def server():
        res["r"] = dev("--port", "18091", "run", "tproj", "--", "bash", "-c",
                       "timeout 20 python3 -m http.server 18091 --bind 0.0.0.0 >/dev/null 2>&1 || true")
    th = threading.Thread(target=server)
    th.start()
    code = ""
    for _ in range(60):
        time.sleep(0.5)
        p = subprocess.run(["curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", "http://127.0.0.1:18091/"],
                           stdout=subprocess.PIPE, env=env())
        code = p.stdout.decode()
        if code == "200":
            break
    ss = subprocess.run(["ss", "-ltnH", "sport = :18091"], stdout=subprocess.PIPE, env=env()).stdout.decode()
    th.join()
    check("requested dev-server port published on loopback only", code == "200" and "127.0.0.1:18091" in ss
          and "0.0.0.0:18091" not in ss, f"{code} {ss}")


def _container(pid):
    p = subprocess.run([PODMAN, "container", "inspect", f"devpod-{pid}"], env=env(), stdout=subprocess.PIPE,
                       stderr=subprocess.DEVNULL)
    return json.loads(p.stdout)[0] if p.returncode == 0 else None


def _background(ws, args, name):
    """Start a dev session in the background that holds the container until
    .git/<name>-release exists. Returns (thread, result dict)."""
    for f in (f"{ws}/.git/{name}-ready", f"{ws}/.git/{name}-release"):
        if os.path.exists(f):
            os.unlink(f)
    res = {}
    script = f"touch .git/{name}-ready; for i in $(seq 600); do [ -e .git/{name}-release ] && exit 0; sleep 0.1; done"
    th = threading.Thread(target=lambda: res.setdefault("r", dev(*args, "run", "tproj", "--", "bash", "-c", script)))
    th.start()
    for _ in range(600):
        if os.path.exists(f"{ws}/.git/{name}-ready"):
            break
        time.sleep(0.2)
    return th, res


def t_offline(ws):
    pid = pid_of("tproj")
    dev("stop", "tproj")
    probe = ("echo net=$DEVPOD_NETWORK; echo ifaces=$(ls /sys/class/net | tr '\\n' ,); "
             "echo proxied=$(curl -sS -m 5 -o /dev/null -w '%{http_code}' https://index.crates.io/config.json 2>/dev/null); "
             "curl -sS -m 5 --noproxy '*' -o /dev/null https://1.1.1.1/ 2>/dev/null && echo DIRECT-OK; true")

    def no_net(r):
        o = r.stdout.decode(errors="replace")
        return (r.returncode == 0 and "net=offline" in o and "ifaces=lo,\n" in o and "proxied=200" not in o
                and "DIRECT-OK" not in o), o[-400:] + out(r)[-300:]

    # 1. A fresh --offline container has no network at all.
    th, res = _background(ws, ["--offline"], "off1")
    rec = _container(pid) or {}
    check("--offline container: Podman network mode none, offline label",
          rec.get("HostConfig", {}).get("NetworkMode") == "none" and
          rec.get("Config", {}).get("Labels", {}).get("devpod.network") == "offline", str(rec.get("HostConfig", {}).get("NetworkMode")))
    # 2. A later session without --offline attaches to it and stays offline.
    ok, detail = no_net(dev("run", "tproj", "--", "bash", "-c", probe))
    check("session attached to an offline container has no network", ok, detail)
    open(f"{ws}/.git/off1-release", "w").close()
    th.join()
    check("--offline background session finished", res["r"].returncode == 0, out(res["r"])[-400:])
    # 3. --offline while the container runs with network: refused, nothing runs.
    th, res = _background(ws, [], "on1")
    rec = _container(pid) or {}
    check("networked container for the refusal test", rec.get("HostConfig", {}).get("NetworkMode") not in (None, "none"))
    marker = f"{ws}/.git/offline-ran"
    for args in (["--offline", "run", "tproj", "--", "touch", ".git/offline-ran"],
                 ["--offline", "shell", "tproj"], ["--offline", "tproj"]):
        r = dev(*args)
        check(f"`dev {' '.join(args[:2])}` refused while the container has network",
              r.returncode != 0 and "--offline was requested" in out(r) and not os.path.exists(marker), out(r)[-400:])
    open(f"{ws}/.git/on1-release", "w").close()
    th.join()
    # 4. Once the networked session is gone, --offline starts offline.
    ok, detail = no_net(dev("--offline", "run", "tproj", "--", "bash", "-c", probe))
    check("--offline after the container stopped: no network", ok, detail)
    # Control: the same probe in a networked session does reach the proxy.
    r = dev("run", "tproj", "--", "bash", "-c", probe)
    check("control: networked session reaches the allowlisted origin",
          "proxied=200" in r.stdout.decode(errors="replace"), out(r)[-400:])


def t_drive_io():
    script = f"""set -e
for d in {CODE} {DATA}; do
  mkdir -p "$d/io-test"; echo hello > "$d/io-test/f.txt"; cat "$d/io-test/f.txt" >/dev/null
  mv "$d/io-test/f.txt" "$d/io-test/g.txt"
done
"""
    r = dev("run", "tproj", "--", "bash", "-c", script)
    check("create/read/rename on both drives from the container", r.returncode == 0, out(r)[-400:])
    r = dev("run", "tproj", "--", "bash", "-c", f"cat {CODE}/io-test/g.txt {DATA}/io-test/g.txt")
    check("files persist across container recreation", out(r).count("hello") == 2, out(r)[-300:])
    res = {}

    def waiter():
        res["r"] = dev("run", "tproj", "--", "bash", "-c",
                       f"for i in $(seq 100); do [ -e {DATA}/io-test/from-host ] && cat {DATA}/io-test/from-host && exit 0; sleep 0.2; done; exit 1")
    th = threading.Thread(target=waiter)
    th.start()
    time.sleep(6)
    write(f"{DATA}/io-test/from-host", "added on the host\n")
    th.join()
    check("file added on the host appears without remounting", "added on the host" in out(res["r"]), out(res["r"])[-300:])
    r = dev("run", "tproj", "--", "bash", "-c", f"rm -r {CODE}/io-test {DATA}/io-test && [ ! -e {CODE}/io-test ]")
    check("delete on both drives", r.returncode == 0 and not os.path.exists(f"{DATA}/io-test"))


def t_isolation(proj):
    canary_dir = os.path.join(T, "canary")
    write(os.path.join(canary_dir, "secret.txt"), "HOST-CANARY\n")
    pid = pid_of("tproj")
    paths = [canary_dir, os.path.join(canary_dir, "secret.txt"), proj, STATE, f"{STATE}/backups/{pid}",
             HOME, os.path.join(HOME, ".ssh"), os.path.join(HOME, ".config"), f"/run/user/{os.getuid()}",
             "/var/run/docker.sock", REAL_CFG, os.path.join(HOME, ".local", "bin", "dev")]
    script = "for p in " + " ".join(f"'{p}'" for p in paths) + '; do [ -e "$p" ] && echo "VISIBLE $p"; done; ' \
             "id -u; grep CapEff /proc/self/status; grep NoNewPrivs /proc/self/status; " \
             "env | cut -d= -f1 | sort | tr '\\n' ' '; echo; " \
             "awk '{print $5}' /proc/self/mountinfo | sort | tr '\\n' ' '; echo; touch /usr/x 2>&1 || true; " \
             "grep -E ' /mnt/(code|data) ' /proc/self/mountinfo"
    r = dev("run", "tproj", "--", "bash", "-c", script)
    o = r.stdout.decode(errors="replace") + "\n" + "\n".join(
        l for l in r.stderr.decode(errors="replace").splitlines() if not l.startswith("dev:"))
    check("host home, canaries, original, backups, launcher and sockets invisible", "VISIBLE" not in o, o[:600])
    check("runs as uid 1000 inside", "\n1000\n" in "\n" + o)
    check("no effective capabilities", "CapEff:\t0000000000000000" in o)
    check("no-new-privileges set", "NoNewPrivs:\t1" in o)
    check("read-only image root", "Read-only file system" in o)
    envline = next((l for l in o.splitlines() if " HOME " in f" {l} " and " PATH " in f" {l} "), "")
    check("environment variable list captured", bool(envline), o[:400])
    for bad in ("SSH_AUTH_SOCK", "DBUS_SESSION_BUS_ADDRESS", "WAYLAND_DISPLAY", "DISPLAY", "XDG_RUNTIME_DIR",
                "GPG_AGENT_INFO", "OPENAI_API_KEY", "GEMINI_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY"):
        check(f"environment lacks {bad}", f" {bad} " not in f" {envline} ")
    mlines = [line for line in o.splitlines() if (" /mnt/code " in line or " /mnt/data " in line) and " - " in line]
    check("both drives mounted rw, nosuid, nodev", len(mlines) == 2 and all("rw," in m and "nosuid" in m and "nodev" in m
                                                                     for m in mlines), "\n".join(mlines))
    check("drive mounts not shared with the host (private)", all("shared:" not in m for m in mlines), "\n".join(mlines))


def t_tools():
    hello = f"{CODE}/hello"
    script = f"""set -e
cargo new -q --vcs none {hello}
cd {hello}
cargo build -q --offline
./target/debug/hello
cargo metadata -q --no-deps --format-version 1 --offline | head -c 60; echo
rust-analyzer --version
rustup target list --installed
claude --version
command -v claude-agent-acp
nvim --version | head -1
trunk --version; wasm-bindgen --version; just --version
"""
    r = dev("run", "tproj", "--", "bash", "-c", script, timeout=900)
    o = out(r)
    check("tiny Rust build and run in the container", "Hello, world!" in o, o[-800:])
    check("cargo metadata", '"packages"' in o)
    check("rust-analyzer present", "rust-analyzer" in o)
    check("wasm32 target installed", "wasm32-unknown-unknown" in o)
    check("Claude Code CLI present (no prompt sent)", "Claude Code" in o)
    check("claude-agent-acp present for CodeCompanion", "claude-agent-acp" in o)


def t_nvim():
    script = r"""set -e
timeout 600 nvim --headless "+Lazy! restore" +qa >/tmp/lazy.log 2>&1 || { tail -20 /tmp/lazy.log; exit 1; }
echo "plugins=$(ls ~/.local/share/nvim/lazy | wc -l)"
timeout 600 nvim --headless -c 'lua io.stdout:write("ts=", tostring(require("nvim-treesitter").install({"rust","lua","markdown","toml"}):wait(500000)), "\n")' -c qa 2>/dev/null | grep -a ts=
timeout 600 nvim --headless -c MasonToolsInstallSync -c qa >/tmp/mason.log 2>&1 || true
echo "mason=$(ls ~/.local/share/nvim/mason/bin | tr '\n' ',')"
nvim --headless -c 'lua io.stdout:write("clip=", (vim.g.clipboard or {}).name or "none", "\n")' \
  -c 'lua io.stdout:write(vim.fn.exists(":DevpodClaude") == 2 and "cmd-ok" or "cmd-missing", "\n")' \
  -c 'lua io.stdout:write(vim.fn.maparg(" mC", "n") ~= "" and "map-ok" or "map-missing", "\n")' \
  -c 'lua require("lazy").load({plugins={"codecompanion.nvim"}})' \
  -c 'lua local a = require("codecompanion.adapters").resolve("claude_code"); io.stdout:write("acp=", a.commands.default[1], " ", vim.fn.exepath(a.commands.default[1]), "\n")' \
  -c qa 2>/dev/null
cd /mnt/code/.devpod-test-RUN/hello
timeout 300 nvim --headless src/main.rs -c 'lua vim.wait(240000, function() for _, c in ipairs(vim.lsp.get_clients()) do if c.name == "rust_analyzer" and c.initialized then return true end end end, 500)' \
  -c 'lua local n = 0; for _, c in ipairs(vim.lsp.get_clients()) do if c.name == "rust_analyzer" then n = n + 1 end end; io.stdout:write("ra-clients=", n, "\n")' -c qa 2>/dev/null
""".replace("RUN", RUN)
    r = dev("run", "tproj", "--", "bash", "-c", script, timeout=2400)
    o = r.stdout.decode(errors="replace")
    print(o[-1200:])
    check("Neovim plugins installed through the proxy (lazy restore)", r.returncode == 0 and "plugins=" in o, out(r)[-1500:])
    check("tree-sitter parsers built in the container", "ts=true" in o, o[-400:])
    check("Mason tools installed (rust-analyzer, lua-language-server)", "rust-analyzer" in o.split("mason=")[-1]
          and "lua-language-server" in o.split("mason=")[-1], o[-400:])
    check("OSC 52 clipboard active in the container", "clip=OSC 52 (dev-podman)" in o, o[-600:])
    check("Claude terminal command and <leader>mC mapping", "cmd-ok" in o and "map-ok" in o, o[-600:])
    check("CodeCompanion claude_code adapter resolves to claude-agent-acp in the container",
          "acp=claude-agent-acp /" in o, o[-600:])
    check("rust-analyzer attaches to a Rust buffer in Neovim", "ra-clients=1" in o, o[-600:])


def t_rust_analyzer():
    proj = f"{CODE}/hello"
    script = f"""cd {proj} && timeout 300 rust-analyzer analysis-stats . 2>&1 | tail -5"""
    r = dev("run", "tproj", "--", "bash", "-c", script, timeout=600)
    check("rust-analyzer analyses a project", r.returncode == 0 and "Total:" in out(r), out(r)[-600:])


def t_jpl():
    script = ("f=$(ls -S /mnt/data/datasets/horizons-spk/*.bsp 2>/dev/null | tail -1); "
              "[ -n \"$f\" ] && head -c 8 \"$f\"; echo; "
              "curl -sS -o /dev/null -w '%{http_code}\\n' -I https://ssd.jpl.nasa.gov/api/horizons.api || true")
    r = dev("run", "tproj", "--", "bash", "-c", script)
    o = out(r)
    check("JPL SPK kernel header readable (DAF/SPK)", "DAF/SPK" in o, o[-300:])
    check("approved JPL endpoint reachable through the proxy", any(c in o for c in ("200", "400", "405", "301", "302")), o[-300:])


def t_network():
    r = dev("net", "test", timeout=600)
    o = out(r)
    print(o)
    check("network policy tests (allowed, denied, private, direct)", r.returncode == 0, o[-1200:])
    # An approved name that resolves to loopback must still be refused (the
    # proxy checks the resolved address, not just the name).
    write(os.path.join(CFG, "network", "allow.local.txt"), "localtest.me\n")
    r = dev("net", "allow", "localtest.me")
    r = dev("run", "tproj", "--", "curl", "-sS", "-o", "/dev/null", "-w", "%{http_code} %{http_connect}",
            "https://localtest.me/")
    check("allowlisted name resolving to loopback is refused", "403" in out(r), out(r)[-300:])
    os.unlink(os.path.join(CFG, "network", "allow.local.txt"))
    dev("net", "reload")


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
    ok = check("shared devpod-proxy untouched by the tests", after == PROXY_BEFORE, f"{PROXY_BEFORE} -> {after}")
    if keep:
        print(f"kept test artifacts: {T} {CODE} {DATA} (proxy/networks: {testnet.names(RUN)})")
        return ok
    for d in (CODE, DATA, T):
        if os.path.isdir(d) and ".devpod-test-" in d or d == T:
            subprocess.run([PODMAN, "unshare", "rm", "-rf", "--one-file-system", d], env=env())
    return ok


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("--skip-nvim", action="store_true")
    a = ap.parse_args()
    setup()
    proj = f"{SRC}/proj"
    make_fixture(proj)
    try:
        t_drives()
        t_ambiguous(proj)
        ws = t_init(proj)
        if ws:
            t_relaunch(proj, ws)
            t_sandbox_work(proj, ws)
            t_symlink_traversal(ws)
            t_both_sides(proj, ws)
            t_export(ws)
            t_restore(ws)
            t_collisions()
            t_plain_and_missing()
            t_lifecycle()
            t_offline(ws)
            t_drive_io()
            t_isolation(proj)
            t_jpl()
            t_network()
            t_tools()
            t_rust_analyzer()
            if not a.skip_nvim:
                t_nvim()
    finally:
        cleanup(a.keep)
    fails = [r for r in RESULTS if r[0] == "FAIL"]
    print(f"\n{len(RESULTS) - len(fails)} passed, {len(fails)} failed")
    for f in fails:
        print(f"FAIL {f[1]}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
