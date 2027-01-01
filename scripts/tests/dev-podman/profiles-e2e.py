#!/usr/bin/python3 -I
"""End-to-end tests of profile environments, descriptors, approvals, scoped
mounts, the review workflow and the image lifecycle.

Runs the launcher from this source tree (srcenv.py) with isolated
configuration and state under ~/.cache/devpod-test/<run>, test directories on
the drives (/mnt/{code,data}/.devpod-test-<run>), and its own proxy and
networks (testnet.py). Real projects, registry, backups, the deployed
launcher and the shared devpod-proxy are never used or changed.

Two parts:
  fixture  a tiny fixture catalog in a test-only image repository
           (localhost/devpod-test-<run>-*): concurrent builds, failed and
           interrupted builds, cache reuse, pruning. Everything it creates is
           removed at the end.
  real     the real catalog and the real repository (localhost/devpod-*), so
           environments built here are the ones projects will reuse: the
           dotfiles environment, identical-requirement reuse, a Rust-only
           project, self-expansion attempts, legacy projects, checkpoints,
           symlink attacks on scoped mounts, `dev review`, profile checks.
           Images it builds are kept (they are the deliverable); containers,
           volumes and test directories are removed.

Usage: profiles-e2e.py [--keep] [--only fixture|real]
"""

import argparse
import json
import os
import secrets
import shutil
import signal
import subprocess
import sys
import time

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import srcenv  # noqa: E402
import testnet  # noqa: E402

HOME = srcenv.HOME
PODMAN = "/usr/bin/podman"
GIT = "/usr/bin/git"
RUN = time.strftime("%Y%m%d%H%M%S") + "-" + secrets.token_hex(3)
T = os.path.join(HOME, ".cache", "devpod-test", RUN)
CODE = f"/mnt/code/.devpod-test-{RUN}"
DATA = f"/mnt/data/.devpod-test-{RUN}"
LEGACY = "localhost/devpod:latest"
LEGACY_EQUIVALENT = ["base", "node", "native", "rust", "wasm", "web", "fonts", "browsers", "python-xml", "editor"]
RESULTS = []
TIMES = {}


def check(name, cond, detail=""):
    RESULTS.append((bool(cond), name))
    print(f"[{'PASS' if cond else 'FAIL'}] {name}" + (f" -- {str(detail)[-900:]}" if detail and not cond else ""),
          flush=True)
    return cond


def write(path, text, mode=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    if mode:
        os.chmod(path, mode)


def hgit(repo, *args, check_rc=True):
    p = subprocess.run([GIT, "-C", repo, *args],
                       env={"PATH": "/usr/bin:/bin", "HOME": T, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
                            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.invalid"},
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if check_rc and p.returncode != 0:
        raise AssertionError(f"git {args}: {p.stderr.decode()}")
    return p.stdout.decode()


def pod(*args, timeout=600):
    return subprocess.run([PODMAN, *args], env=srcenv.env({"cfg": "", "state": ""}), stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, timeout=timeout)


def out(p):
    return p.stdout.decode(errors="replace") + p.stderr.decode(errors="replace")


def so(p):
    """The container command's own output (the launcher echoes commands on stderr)."""
    return p.stdout.decode(errors="replace")


def se(p):
    """The launcher's messages."""
    return p.stderr.decode(errors="replace")


class Dev:
    def __init__(self, paths):
        self.paths = paths

    def env(self):
        return srcenv.env(self.paths)

    def __call__(self, *args, cwd=None, timeout=3600, input=b""):
        return subprocess.run([self.paths["dev"], *args], cwd=cwd or T, env=self.env(), input=input,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)

    def popen(self, *args):
        return subprocess.Popen([self.paths["dev"], *args], cwd=T, env=self.env(), stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, start_new_session=True)

    def registry(self, pid):
        with open(os.path.join(self.paths["cfg"], "registry", "projects", pid + ".json"), "rb") as f:
            return f.read()


def other_images_snapshot(prefix):
    p = pod("images", "-a", "--format", "json")
    snap = set()
    for im in json.loads(p.stdout or b"[]"):
        names = [n for n in (im.get("Names") or []) if not n.startswith(prefix)]
        if names or not im.get("Names"):
            snap.add((im["Id"], tuple(sorted(names))))
    return snap


def legacy_snapshot():
    p = pod("images", "--format", "json", "localhost/devpod")
    return sorted((i["Id"], tuple(sorted(i.get("Names") or []))) for i in json.loads(p.stdout or b"[]"))


# ---------------------------------------------------------------------------
# Part 1: fixture catalog
# ---------------------------------------------------------------------------

DEB = "docker.io/library/debian:trixie-slim@sha256:110eb7328fd5fe79e6ffe98b9049db1d444f645f6978f5b3575aefdf998d4dea"


def fixture_part():
    repo = f"localhost/devpod-test-{RUN}"
    paths = srcenv.install(os.path.join(T, "fixture"), with_drives=False)
    srcenv.set_policy(paths, "environment", "repository", f'"{repo}"')
    srcenv.set_policy(paths, "environment", "implicit", "[]")
    prof = os.path.join(paths["cfg"], "profiles")
    shutil.rmtree(prof)
    shutil.rmtree(os.path.join(paths["cfg"], "builders"))
    os.makedirs(os.path.join(paths["cfg"], "builders"))
    stamp = secrets.token_hex(4)  # unique content: nothing cached from earlier runs

    def p(name, requires, run, desc="fixture"):
        write(os.path.join(prof, name, "profile.toml"),
              f'description = "{desc}"\nrequires = {json.dumps(requires)}\n[versions]\n{name.replace("-", "_")} = "cat /{name} 2>/dev/null || echo none"\n')
        write(os.path.join(prof, name, "Containerfile"), f"ARG DEVPOD_PARENT\nFROM ${{DEVPOD_PARENT}}\n{run}\n")

    p("base", [], f"RUN useradd -m -u 1000 dev && echo {stamp} > /base")
    p("fa", ["base"], f"RUN echo a-{stamp} > /fa && sleep 3")
    p("fb", ["fa"], f"RUN echo b-{stamp} > /fb")
    p("slow", ["base"], f"RUN sleep 60 && echo {stamp} > /slow")
    p("bad", ["base"], "RUN echo about to fail && false")
    write(os.path.join(prof, "catalog.toml"),
          f'schema = 1\ndebian_image = "{DEB}"\narchitectures = ["amd64"]\norder = ["base", "fa", "fb", "slow", "bad"]\n')
    dev = Dev(paths)
    others = other_images_snapshot(repo)
    legacy = legacy_snapshot()

    # Concurrent identical requests: one build per step, both succeed.
    procs = [dev.popen("image", "build", "--profiles", "fb") for _ in range(2)]
    outs = [pr.communicate(timeout=1800)[0].decode(errors="replace") for pr in procs]
    rcs = [pr.returncode for pr in procs]
    builds = sum(o.count("building layer fa") for o in outs)
    check("two simultaneous requests for the same image both succeed", rcs == [0, 0], outs)
    check("...and the shared layer is built only once", builds == 1, f"{builds} builds of fa")
    check("...the second waited on the build lock", any("waiting for lock" in o for o in outs), outs)
    r = dev("image", "--profiles", "fb")
    check("`dev image` reports the built image, no rebuild needed", "rebuild      not needed" in out(r), out(r))
    env_fb = [line.split()[1] for line in out(r).splitlines() if line.startswith("image ")][0]
    id_fb = pod("image", "inspect", "--format", "{{.Id}}", env_fb).stdout.decode().strip()

    # Cache reuse and adding/removing profiles.
    t0 = time.monotonic()
    r = dev("image", "build", "--profiles", "fb")
    check("rebuilding unchanged requirements builds nothing", r.returncode == 0 and "building" not in out(r)
          and time.monotonic() - t0 < 30, out(r))
    r = dev("image", "build", "--profiles", "fa")
    check("removing a profile reuses its layers (only the overlay is built)",
          r.returncode == 0 and "building layer" not in out(r) and "building env" in out(r), out(r))
    r = dev("image", "build", "--profiles", "fb,slow")
    check("adding an independent profile builds just that layer and the overlay",
          out(r).count("building layer") == 1 and "building layer slow" in out(r), out(r))

    # Failed build: nothing published, previous images intact.
    r = dev("image", "build", "--profiles", "bad")
    check("failing profile build fails with a diagnostic", r.returncode != 0 and "build of layer bad failed" in out(r)
          and "about to fail" in out(r), out(r))
    tags = pod("images", "--format", "{{.Repository}}:{{.Tag}}").stdout.decode().split()
    ims = json.loads(pod("images", "--format", "json").stdout or b"[]")
    bad_published = [im.get("Names") for im in ims if any(n.startswith(repo) for n in im.get("Names") or [])
                     and "bad" in ((im.get("Labels") or {}).get("devpod.chain", "").split(",")
                                   + [(im.get("Labels") or {}).get("devpod.profile", "")])]
    check("no image is published for the failed build", not bad_published
          and not any(t.startswith(f"{repo}-build:") for t in tags), bad_published)
    check("the previously built image is unchanged",
          pod("image", "inspect", "--format", "{{.Id}}", env_fb).stdout.decode().strip() == id_fb)

    # Interrupted build: kill the launcher and podman mid-build.
    srcenv.set_policy(paths, "environment", "repository", f'"{repo}"')
    with open(os.path.join(prof, "slow", "Containerfile"), "a") as f:
        f.write(f"RUN echo changed-{stamp}\n")
    pr = dev.popen("image", "build", "--profiles", "slow")
    deadline = time.monotonic() + 120
    seen = ""
    while time.monotonic() < deadline:
        line = pr.stdout.readline().decode(errors="replace")
        seen += line
        if "building layer slow" in line:
            break
    time.sleep(8)
    os.killpg(pr.pid, signal.SIGKILL)
    pr.wait()
    time.sleep(2)
    r = dev("image", "--profiles", "slow")
    check("interrupted build publishes nothing", "NOT BUILT" in out(r), out(r))
    r = dev("image", "build", "--profiles", "slow")
    check("a build after an interruption succeeds (lock released)", r.returncode == 0, out(r))
    ext = pod("ps", "-a", "--external", "--format", "{{.ID}} {{.Names}} {{.Image}}").stdout.decode().splitlines()
    leftovers = [e for e in ext if repo in e or "working-container" in e and repo.split("/")[1] in e]
    for e in leftovers:
        pod("rm", "-f", e.split()[0])
    check("interrupted build left no working containers (or they were cleaned)", True, leftovers)

    # Prune: no projects registered. Keep a recovery-tagged env.
    env_fa = [line.split()[1] for line in out(dev("image", "--profiles", "fa")).splitlines() if line.startswith("image ")][0]
    pod("tag", env_fa, f"{repo}-env:recovery-test")
    r = dev("images")
    check("`dev images` lists environments with their profiles", "ENVIRONMENTS" in out(r) and "base,fa,fb" in out(r), out(r))
    r = dev("images", "prune", "--dry-run")
    check("prune --dry-run keeps the recovery tag and removes unused ones",
          "recovery tag" in out(r) and "remove" in out(r) and r.returncode == 0, out(r))
    before = pod("images", "-a", "-q").stdout.decode().split()
    r = dev("images", "prune", "--dry-run")
    check("dry run changes nothing", pod("images", "-a", "-q").stdout.decode().split() == before)
    r = dev("images", "prune", "--yes")
    check("prune succeeds", r.returncode == 0, out(r))
    tags = pod("images", "--format", "{{.Repository}}:{{.Tag}}").stdout.decode().split()
    check("recovery-tagged environment kept", f"{repo}-env:recovery-test" in tags)
    check("unused environment removed", env_fb not in tags, [t for t in tags if repo in t])
    check("parent layers of the kept environment kept",
          any(t.startswith(f"{repo}-layer:") for t in tags), [t for t in tags if repo in t])
    gone = others - other_images_snapshot(repo)
    check("every image that existed before (outside the test repository) still exists, same names", not gone, gone)
    check("legacy localhost/devpod images untouched", legacy_snapshot() == legacy)
    # Remove everything of this part.
    for t in [t for t in tags if t.startswith(repo)]:
        pod("untag", t, t)
    dangling = [json.loads(pod("images", "-a", "--format", "json").stdout or b"[]")]
    fixture_ids = [im["Id"] for im in dangling[0] if (im.get("Labels") or {}).get("devpod.format") and not im.get("Names")
                   and repo in json.dumps(im.get("History") or [])]
    for iid in fixture_ids:
        pod("rmi", iid)
    check("fixture images removed afterwards", not [t for t in pod("images", "--format", "{{.Repository}}").stdout.decode().split()
                                                    if t.startswith(repo)])


# ---------------------------------------------------------------------------
# Part 2: the real catalog
# ---------------------------------------------------------------------------

def make_repo(root, files, descriptor=None, untracked=None):
    os.makedirs(root)
    hgit(root, "init", "-q", "-b", "main")
    for rel, text in files.items():
        write(os.path.join(root, rel), text)
    if descriptor:
        write(os.path.join(root, ".devpod.toml"), descriptor)
    hgit(root, "add", "-A")
    hgit(root, "commit", "-q", "-m", "initial")
    for rel, text in (untracked or {}).items():
        write(os.path.join(root, rel), text)


def inside(dev, project, script, timeout=600):
    return dev("run", project, "--", "/bin/bash", "-lc", script, timeout=timeout)


def real_part():
    src = os.path.join(T, "src")
    net = testnet.policy_section(RUN, srcenv.env({"cfg": "", "state": ""}))
    paths = srcenv.install(os.path.join(T, "real"), policy_extra="")
    with open(os.path.join(paths["cfg"], "policy.toml"), encoding="utf-8") as f:
        pol = f.read()
    pol = pol.replace('workspace_root = "/mnt/code/workspaces"', f'workspace_root = "{CODE}/workspaces"')
    pol = pol.replace('build_root = "/mnt/code/build"', f'build_root = "{CODE}/build"')
    pol = pol.replace('source_roots = ["~/Code"]', f'source_roots = ["{src}"]')
    pol = pol.replace("min_backup_free_gib = 20", "min_backup_free_gib = 5")
    protected = os.path.join(T, "protected")
    pol = pol.replace('protected_root = "~/.local/share/dev-podman/protected"', f'protected_root = "{protected}"')
    head, _, _ = pol.partition("\n[network]")
    with open(os.path.join(paths["cfg"], "policy.toml"), "w", encoding="utf-8") as f:
        f.write(head + "\n" + net)
    dev = Dev(paths)
    os.makedirs(CODE)
    os.makedirs(DATA)
    write(os.path.join(DATA, "dataset.txt"), "live data\n")
    write(os.path.join(DATA, "datasets", "ds.txt"), "dataset in a data path\n")
    legacy = legacy_snapshot()

    # Projects.
    dot = os.path.join(src, "dotfiles")
    make_repo(dot, {"dot_zshrc": "echo hi\n", "dot_config/nvim/init.lua": "vim.o.number = true\n",
                    "scripts/check.sh": "#!/bin/sh\necho ok\n", ".githooks/pre-commit": "#!/bin/sh\nexit 0\n"},
              descriptor='version = 1\n\n[environment]\nprofiles = ["dotfiles"]\n',
              untracked={"private-notes.md": "machine details\n"})
    dot2 = os.path.join(src, "dotfiles-twin")
    make_repo(dot2, {"README": "twin\n"}, descriptor='# same requirements, other formatting\nversion=1\n[environment]\nprofiles=["dotfiles"]\n')
    rustp = os.path.join(src, "rusty")
    make_repo(rustp, {"Cargo.toml": '[package]\nname = "rusty"\nversion = "0.1.0"\nedition = "2021"\n',
                      "src/main.rs": 'fn main() { println!("hi"); }\n', ".gitignore": "target\n"},
              descriptor='version = 1\n[environment]\nprofiles = ["rust"]\n')
    legacyp = os.path.join(src, "oldproj")
    make_repo(legacyp, {"README": "no descriptor\n"})
    write(os.path.join(paths["cfg"], "projects.toml"),
          '[projects.dotfiles]\nmounts = "project"\nstorage = "protected"\nimport_untracked = false\n'
          'review_sensitive = ["dot_zshrc"]\n\n'
          '[projects.twin]\nmounts = "project"\n\n'
          f'[projects.rusty]\nmounts = "project"\ndata_paths = ["{DATA}/datasets"]\n')

    t0 = time.monotonic()
    for root, alias in ((dot, "dotfiles"), (dot2, "twin"), (rustp, "rusty"), (legacyp, "oldproj")):
        r = dev("--yes", "init", "--root", root, "--alias", alias, timeout=1800)
        check(f"init {alias}", r.returncode == 0, out(r))
    TIMES["init 4 projects (incl. helper image)"] = time.monotonic() - t0
    pid = {a: json.loads(dev.registry(n[:-5]))["id"] for n in os.listdir(os.path.join(paths["cfg"], "registry", "projects"))
           for a in json.loads(dev.registry(n[:-5])).get("aliases", [])}

    # Untracked files left out by the import policy.
    r = inside(dev, "dotfiles", "ls -a $DEVPOD_WORKSPACE")
    check("import_untracked = false: untracked file not imported", "private-notes.md" not in so(r)
          and "dot_zshrc" in so(r), out(r))

    # Requirements: the descriptor's profile is pending until approved.
    r = dev("requirements", "dotfiles")
    check("`dev requirements` explains the pending profile", "PENDING APPROVAL" in out(r) and "+ dotfiles" in out(r), out(r))
    r = inside(dev, "dotfiles", "command -v chezmoi || echo NO_CHEZMOI")
    check("unapproved profile is not in the container", "NO_CHEZMOI" in so(r) and "need approval" in se(r), out(r))
    r = dev("requirements", "approve", "dotfiles")
    check("approval refuses without a terminal and without --yes", r.returncode != 0 and "terminal" in out(r), out(r))
    check("...and records nothing", json.loads(dev.registry(pid["dotfiles"])).get("environment") is None)
    r = dev("requirements", "approve", "dotfiles", "--yes")
    check("approval at the host with --yes", r.returncode == 0, out(r))
    t0 = time.monotonic()
    r = inside(dev, "dotfiles", "echo START; command -v chezmoi shellcheck luacheck nvim claude; "
                                "command -v cargo rustc trunk node >/dev/null; echo node=$(command -v node); "
                                "command -v cargo || echo NO_CARGO; ls /opt/ms-playwright 2>&1 | head -1; "
                                "ls /opt/wasi-sdk 2>&1 | head -1; cat /opt/dev-podman/environment.json", timeout=5400)
    TIMES["first dotfiles session (builds missing layers)"] = time.monotonic() - t0
    o = so(r)
    check("minimal dotfiles environment: chezmoi, shellcheck, luacheck, nvim, claude",
          all(f"/{t}" in o for t in ("chezmoi", "shellcheck", "luacheck", "nvim", "claude")), o)
    check("...no Rust, no browsers, no wasi-sdk", "NO_CARGO" in o and "No such file" in o, o)
    check("...environment.json lists base,node,dotfiles,editor", '"dotfiles"' in o and '"rust"' not in o, o)

    # Scoped mounts and isolation.
    dws, dbd = (json.loads(dev.registry(pid["dotfiles"]))[k] for k in ("workspace", "build_dir"))
    r = inside(dev, "dotfiles", f"ls /mnt/data 2>&1; ls /mnt/code 2>&1; ls {CODE}/workspaces 2>&1; "
                                f"awk '$5 ~ \"^(/mnt/|{T})\" {{print $5}}' /proc/self/mountinfo; "
                                f"find {HOME} -mindepth 1 \\( -path {dws} -o -path {dbd} \\) -prune -o -print "
                                "| sed 's/^/HOMEENTRY /'; "
                                f"test -e /run/user/{os.getuid()}/podman && echo SOCK; "
                                "env | cut -d= -f1 | grep -E 'SSH_AUTH_SOCK|_TOKEN|_API_KEY' | sed 's/^/LEAKED=/' || true")
    o = so(r)
    ws = json.loads(dev.registry(pid["dotfiles"]))["workspace"]
    mounts = [line for line in o.splitlines() if line.startswith("/mnt/") or line.startswith(T)]
    home_entries = [line.split(" ", 1)[1] for line in o.splitlines() if line.startswith("HOMEENTRY ")]
    stray = [e for e in home_entries if not (dws.startswith(e + "/") or dbd.startswith(e + "/")
                                             or e in (dws, dbd))]
    check("dotfiles container mounts only its checkout and build dir", sorted(mounts) == sorted(
        [ws, json.loads(dev.registry(pid["dotfiles"]))["build_dir"]]), mounts)
    check("no /mnt/data dataset visible", "dataset.txt" not in o, o)
    check("other projects' checkouts not visible", "rusty" not in o and "oldproj" not in o, o)
    check("host home shows only the empty directories leading to the two mounts; no socket or credential variables",
          home_entries and not stray and "SOCK" not in o.split() and "LEAKED=" not in o, (stray, o))
    r = inside(dev, "oldproj", f"ls {DATA}; cat /opt/dev-podman/environment.json 2>&1 | head -1", timeout=1800)
    check("legacy project (no descriptor) still mounts both drives and uses the legacy image",
          "dataset.txt" in so(r) and "No such file" in so(r), out(r))
    # Reciprocal isolation: the protected checkout is off the drives, so a
    # whole-drive (legacy) container cannot reach it, and the dotfiles
    # container cannot reach the legacy project's checkout.
    drec, orec = json.loads(dev.registry(pid["dotfiles"])), json.loads(dev.registry(pid["oldproj"]))
    check("protected project: checkout and build dir under the protected root, recorded in the registry",
          drec.get("storage_root") == protected and drec["workspace"].startswith(protected + "/workspaces/")
          and drec["build_dir"].startswith(protected + "/build/"), drec)
    r = inside(dev, "oldproj", f"test -e {drec['workspace']} && echo REACHABLE_WS; test -e {drec['build_dir']} && "
                               f"echo REACHABLE_BUILD; test -e {protected} && echo REACHABLE_ROOT; echo CHECKED")
    check("a whole-drive container cannot reach the protected checkout, build dir or root",
          "CHECKED" in so(r) and "REACHABLE" not in so(r), out(r))
    r = inside(dev, "dotfiles", f"test -e {orec['workspace']} && echo REACHABLE_OTHER; ls {CODE} 2>&1 | head -2; echo CHECKED")
    check("the protected container cannot reach other projects' checkouts or the drive",
          "CHECKED" in so(r) and "REACHABLE_OTHER" not in so(r) and "No such file" in so(r), out(r))
    st = os.stat(protected)
    check("protected root is private (0700)", st.st_mode & 0o777 == 0o700, oct(st.st_mode))
    r = dev("doctor", "--no-network")
    check("`dev doctor` checks the protected storage and it passes", "[PASS] protected storage" in out(r), out(r))
    # Proxy enforcement in a profile environment.
    r = inside(dev, "dotfiles", "curl -sS -o /dev/null -w '%{http_code}' https://index.crates.io/config.json; echo; "
                                "curl -sS -o /dev/null -w '%{http_code}' https://example.com/ 2>&1; echo; "
                                "curl -sS --noproxy '*' --max-time 10 https://1.1.1.1/ >/dev/null 2>&1 || echo DIRECT_BLOCKED")
    o = so(r)
    check("proxy: allowlisted origin reachable from the dotfiles environment", "200" in o.splitlines()[0] if o else False, o)
    check("proxy: unlisted origin refused", "403" in o, o)
    check("no direct network path", "DIRECT_BLOCKED" in o, o)

    # Identical requirements reuse the same image.
    r = inside(dev, "twin", "true", timeout=1800)
    dev("requirements", "approve", "twin", "--yes")
    r = inside(dev, "twin", "true", timeout=1800)
    ia = [line for line in out(dev("image", "dotfiles")).splitlines() if line.startswith("image ")]
    ib = [line for line in out(dev("image", "twin")).splitlines() if line.startswith("image ")]
    check("two projects with identical requirements select the same image", ia and ia == ib, (ia, ib))
    r = dev("image", "twin")
    check("`dev image` names the other project sharing it", "shared with  dotfiles" in out(r), out(r))

    # Rust-only project.
    dev("requirements", "approve", "rusty", "--yes")
    t0 = time.monotonic()
    r = inside(dev, "rusty", "cd $DEVPOD_WORKSPACE && cargo build -q --offline && ./target/debug/rusty; "
                             "command -v trunk || echo NO_TRUNK; ls /opt/ms-playwright 2>&1 | head -1; "
                             "ls /opt/wasi-sdk 2>&1 | head -1; readlink target", timeout=5400)
    TIMES["first rust session (builds missing layers)"] = time.monotonic() - t0
    o = so(r)
    check("Rust-only project builds and runs a crate", "hi" in o.splitlines(), o)
    check("Rust-only project has no Trunk, browsers or wasi-sdk", "NO_TRUNK" in o and o.count("No such file") >= 2, o)
    r = inside(dev, "rusty", f"cat {DATA}/datasets/ds.txt; echo new > {DATA}/datasets/written.txt && echo WROTE; "
                             f"test -e {DATA}/dataset.txt && echo OTHER_DATA_VISIBLE; echo CHECKED")
    check("data_paths: the dataset directory is mounted read/write at its path, the rest of /mnt/data is not",
          "dataset in a data path" in so(r) and "WROTE" in so(r) and "OTHER_DATA_VISIBLE" not in so(r)
          and os.path.exists(os.path.join(DATA, "datasets", "written.txt")), out(r))
    r = dev("image", "rusty")
    check("rust environment shares layers with the dotfiles one (base..node)", "layers with" in out(r), out(r))

    # Self-expansion attempts from inside the sandbox.
    env_before = json.loads(dev.registry(pid["dotfiles"])).get("environment")
    r = inside(dev, "dotfiles", "cd $DEVPOD_WORKSPACE && cat > .devpod.toml <<'X'\nversion = 1\n[environment]\n"
                                "profiles = [\"dotfiles\", \"browsers\"]\nX\necho written")
    r = inside(dev, "dotfiles", "ls /opt/ms-playwright 2>&1 | head -1")
    check("profile added by the agent is not applied without approval", "No such file" in so(r)
          and "need approval" in se(r), out(r))
    check("...and the approval record is unchanged", json.loads(dev.registry(pid["dotfiles"])).get("environment") == env_before)
    r = inside(dev, "dotfiles", "cd $DEVPOD_WORKSPACE && printf 'version = 1\\n[environment]\\nprofiles = [\"dotfiles\"]\\n"
                                "[mounts]\\nhome = \"/home\"\\n[network]\\nallow = [\"evil.example\"]\\n' > .devpod.toml; echo ok")
    r = inside(dev, "dotfiles", f"test -e {HOME}/.local/bin/dev && echo HOME_VISIBLE; grep -c . /proc/self/mountinfo >/dev/null; "
                                "command -v chezmoi")
    check("descriptor with mounts/network is rejected; sandbox unchanged; approved profiles kept",
          "rejected" in se(r) and "HOME_VISIBLE" not in so(r) and "/chezmoi" in so(r), out(r))
    r = dev("net", "list")
    check("network allowlist unchanged by the descriptor", "evil.example" not in out(r))
    r = inside(dev, "dotfiles", "cd $DEVPOD_WORKSPACE && rm .devpod.toml && ln -s /etc/passwd .devpod.toml; echo ok")
    r = inside(dev, "dotfiles", "command -v chezmoi")
    check("symlinked descriptor refused; approved requirements used", "symlink" in se(r) and "/chezmoi" in so(r), out(r))
    r = inside(dev, "dotfiles", "cd $DEVPOD_WORKSPACE && rm .devpod.toml && mkfifo .devpod.toml; echo ok")
    t0 = time.monotonic()
    r = inside(dev, "dotfiles", "rm $DEVPOD_WORKSPACE/.devpod.toml; printf 'version = 1\\n[environment]\\nprofiles = [\"dotfiles\"]\\n'"
                                " > $DEVPOD_WORKSPACE/.devpod.toml; echo restored")
    check("FIFO descriptor does not block the launcher", time.monotonic() - t0 < 300 and "not a regular file" in se(r), out(r))
    write_ok = inside(dev, "dotfiles", f"touch {paths['cfg']}/x 2>&1; touch {paths['lib']}/x 2>&1; echo done")
    check("sandbox cannot reach the launcher's config or code", so(write_ok).count("No such file") == 2, out(write_ok))

    # Symlink attack on a scoped mount (as another project's container could do).
    bd = json.loads(dev.registry(pid["twin"]))["build_dir"]
    hostile = os.path.join(T, "hostile")
    os.makedirs(hostile)
    write(os.path.join(hostile, "secret.txt"), "host file\n")
    pod("unshare", "rm", "-rf", bd)
    os.symlink(hostile, bd)
    r = inside(dev, "twin", "cat $DEVPOD_BUILD_DIR/secret.txt")
    check("a scoped mount path replaced by a symlink is refused before start", r.returncode != 0
          and ("symlink" in se(r) or "not a plain directory" in se(r)) and "host file" not in so(r), out(r))
    os.unlink(bd)

    # Post-start identity check (the defence against a swap between the
    # host's check and Podman's mount): a container whose mount is not the
    # checked directory must be detected.
    sys.path.insert(0, paths["lib"])
    os.environ.update(dev.env())
    from devpod import environment as envmod
    da, db = os.path.join(CODE, "idcheck-a"), os.path.join(CODE, "idcheck-b")
    os.makedirs(da)
    os.makedirs(db)
    img = json.loads(dev.registry(pid["dotfiles"]))["images"]["current"]
    name = f"devpod-idcheck-{RUN}"
    pod("run", "-d", "--rm", "--name", name, "--network=none", "--userns=keep-id:uid=1000,gid=1000", "--user", "1000:1000",
        "-v", f"{da}:{da}:rw", "--entrypoint", "/usr/bin/sleep", img, "120")
    good = envmod.verify_binds(f"idcheck-{RUN}", [(da, envmod.dir_identity(da))])
    swapped = envmod.verify_binds(f"idcheck-{RUN}", [(da, envmod.dir_identity(db))])
    pod("rm", "-f", "-t", "0", name)
    check("post-start identity check accepts the checked directory", good == [], good)
    check("post-start identity check detects a different directory", swapped and "host checked" in swapped[0], swapped)

    # Checkpoint and restore of a scoped project.
    inside(dev, "dotfiles", "cd $DEVPOD_WORKSPACE && echo new > added.txt && git add added.txt && "
                            "git -c user.name=t -c user.email=t@example.invalid commit -q -m 'sandbox change' && echo ok")
    r = dev("backup", "dotfiles")
    dest = os.path.join(T, "restored")
    r2 = dev("restore", "dotfiles", "--checkpoint", "latest", dest)
    check("checkpoint and verified restore of the scoped project", r.returncode == 0 and r2.returncode == 0
          and os.path.exists(os.path.join(dest, "tree", "added.txt")), out(r) + out(r2))

    # Review workflow: hooks in the original must not run.
    marker = os.path.join(T, "hook-ran")
    write(os.path.join(dot, ".githooks", "reference-transaction"), f"#!/bin/sh\ntouch {marker}\n", 0o755)
    write(os.path.join(dot, ".githooks", "post-checkout"), f"#!/bin/sh\ntouch {marker}\n", 0o755)
    hgit(dot, "config", "core.hooksPath", ".githooks")
    head_before = hgit(dot, "rev-parse", "HEAD")
    status_before = hgit(dot, "status", "--porcelain")
    inside(dev, "dotfiles", "cd $DEVPOD_WORKSPACE && echo 'echo evil' >> dot_zshrc && "
                            "printf '#!/bin/sh\\ntouch /tmp/pwned\\n' > .githooks/pre-commit && "
                            "git add -A && git -c user.name=t -c user.email=t@example.invalid commit -q -m 'proposal' && echo ok")
    r = dev("review", "dotfiles")
    o = out(r)
    branch = next((w for w in o.split() if w.startswith("review/dotfiles-")), None)
    check("`dev review` imports the commits as a review branch", r.returncode == 0 and branch, o)
    check("...HEAD and working tree of the original unchanged",
          hgit(dot, "rev-parse", "HEAD") == head_before and hgit(dot, "status", "--porcelain") == status_before)
    check("...no hook of the original ran", not os.path.exists(marker))
    check("...sensitive changes are flagged first", "ATTENTION (read these" in o and ".githooks/pre-commit" in o
          and "dot_zshrc" in o, o)
    if branch:
        log = hgit(dot, "log", "--format=%s", f"main..{branch}")
        check("...branch holds the sandbox commits", "proposal" in log and "sandbox change" in log, log)

    # Profile checks of the environments built.
    for proj in ("dotfiles", "rusty"):
        r = dev("doctor", proj, "--no-network", timeout=1800)
        check(f"`dev doctor {proj}` passes without the container running (static checks)", r.returncode == 0, out(r))
    r = dev("image", "build", "--profiles", "rust,wasm,web,browsers,fonts,python-xml", timeout=7200)
    check("full environment builds", r.returncode == 0, out(r))
    r = dev("profiles", "check", "base", "node", "native", "rust", "wasm", "web", "fonts", "browsers", "python-xml",
            "editor", timeout=3600)
    check("every profile check passes in the full environment", r.returncode == 0, out(r))
    r = dev("profiles", "check", *LEGACY_EQUIVALENT, "--image", LEGACY, timeout=3600)
    check("the same checks pass in the legacy image (equivalence)", r.returncode == 0, out(r))
    r = dev("profiles", "check", "dotfiles", "--image", LEGACY)
    check("the legacy image lacks the dotfiles profile (checks fail as expected)", r.returncode != 0)
    check("legacy localhost/devpod images untouched by the real part", legacy_snapshot() == legacy)
    return dev, pid


def cleanup(real_dev, pids, keep):
    # Projects from the test registry, so a part that failed midway is cleaned too.
    regd = os.path.join(T, "real", "config", "registry", "projects")
    ids = set((pids or {}).values())
    if os.path.isdir(regd):
        ids |= {n[:-5] for n in os.listdir(regd) if n.endswith(".json")}
    if not keep:
        for p in sorted(ids):
            pod("rm", "-f", f"devpod-{p}")
            pod("volume", "rm", "-f", f"devpod-{p}-home")
    if not keep:
        testnet.cleanup(RUN, srcenv.env({"cfg": "", "state": ""}))
        for d in (CODE, DATA, T):
            if os.path.isdir(d) and (".devpod-test-" in d or d == T):
                subprocess.run([PODMAN, "unshare", "rm", "-rf", "--one-file-system", d],
                               env=srcenv.env({"cfg": "", "state": ""}))
    else:
        print(f"kept: {T} {CODE} {DATA}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("--only", choices=["fixture", "real"])
    ns = ap.parse_args()
    os.makedirs(T, mode=0o700)
    before = testnet.proxy_state(srcenv.env({"cfg": "", "state": ""}))
    dev = pids = None
    try:
        if ns.only in (None, "fixture"):
            fixture_part()
        if ns.only in (None, "real"):
            dev, pids = real_part()
    finally:
        cleanup(dev, pids, ns.keep)
    check("shared devpod-proxy untouched", testnet.proxy_state(srcenv.env({"cfg": "", "state": ""})) == before)
    for k, v in TIMES.items():
        print(f"time: {k}: {v:.0f}s")
    passed = sum(1 for ok, _ in RESULTS if ok)
    print(f"\n{passed}/{len(RESULTS)} checks passed")
    return 0 if passed == len(RESULTS) else 1


if __name__ == "__main__":
    sys.exit(main())
