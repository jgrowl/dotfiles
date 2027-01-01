#!/usr/bin/python3 -I
"""Live workspaces (projects.toml workspace = "live", decision D14), isolated.

Registers a disposable Git repository as a live project in a test
configuration (base profile only, project mounts, offline sessions) and
checks:

* registration copies and checkpoints nothing; the workspace is the
  original path;
* edits inside the container appear in the original at once, the build
  directory is mounted, and nothing else of the host is;
* with live_git = "readonly" (the default) the container can read history
  but cannot commit, write hooks or config, or move .git away;
* copy-only commands (review, backup, diff, restore, reinit) refuse;
* with live_git = "readwrite" (after `dev stop`) a commit made inside lands
  in the original repository.

Test state: ~/.cache/devpod-test/<run>, /mnt/code/.devpod-test-<run>, own
proxy and networks; all removed at the end unless --keep.
"""

import json
import os
import secrets
import shutil
import subprocess
import sys
import time

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import srcenv  # noqa: E402
import testnet  # noqa: E402

HOME = srcenv.HOME
RUN = time.strftime("%Y%m%d%H%M%S") + "-" + secrets.token_hex(3)
T = os.path.join(HOME, ".cache", "devpod-test", RUN)
CODE = f"/mnt/code/.devpod-test-{RUN}"
SRC = os.path.join(T, "live-src")
RESULTS = []
GITENV = {"PATH": "/usr/bin:/bin", "HOME": T, "GIT_CONFIG_NOSYSTEM": "1", "GIT_OPTIONAL_LOCKS": "0"}

PROJECTS = """[git.identities.t]
name = "Live Test"
email = "live-test@example.invalid"

[projects.live]
profiles = []
implicit = []
mounts = "project"
workspace = "live"
git_identity = "t"
"""

INSIDE = r"""
cd "$DEVPOD_WORKSPACE" || exit 9
echo changed > tracked.txt
echo new > created.txt
git status --porcelain=v1 | sed 's/^/STATUS /'
git log -1 --format='LOG %s'
git commit -qam inside >/dev/null 2>&1 && echo COMMIT_OK || echo COMMIT_FAIL
touch .git/hooks/planted 2>/dev/null && echo HOOK_WRITTEN || echo HOOK_BLOCKED
git config core.fsmonitor 'touch /tmp/x' 2>/dev/null && echo CONFIG_WRITTEN || echo CONFIG_BLOCKED
mv .git .git-moved 2>/dev/null && echo GIT_MOVED || echo GIT_MOVE_BLOCKED
awk '{print "MNT", $5, $6}' /proc/self/mountinfo | grep -E "^MNT ($DEVPOD_WORKSPACE|$DEVPOD_BUILD_DIR|/mnt/|$HOME_PREFIX)"
"""


def check(name, cond, detail=""):
    RESULTS.append(bool(cond))
    print(f"[{'PASS' if cond else 'FAIL'}] {name}" + (f" -- {str(detail)[-1500:]}" if detail and not cond else ""),
          flush=True)


def git(*args):
    p = subprocess.run(["/usr/bin/git", "-C", SRC, "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", *args],
                       env=GITENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    return p.stdout.decode(errors="replace").strip()


def make_repo():
    os.makedirs(SRC)
    subprocess.run(["/usr/bin/git", "init", "-q", "-b", "main", SRC], env=GITENV, check=True)
    with open(os.path.join(SRC, "tracked.txt"), "w") as f:
        f.write("original\n")
    git("add", "tracked.txt")
    git("-c", "user.name=Host", "-c", "user.email=host@example.invalid", "commit", "-qm", "initial")


def main():
    keep = "--keep" in sys.argv
    env0 = srcenv.env({"cfg": "", "state": ""})
    proxy_before = testnet.proxy_state(env0)
    paths = srcenv.install(T)
    pol = open(os.path.join(paths["cfg"], "policy.toml"), encoding="utf-8").read()
    pol = pol.replace('workspace_root = "/mnt/code/workspaces"', f'workspace_root = "{CODE}/workspaces"')
    pol = pol.replace('build_root = "/mnt/code/build"', f'build_root = "{CODE}/build"')
    pol = pol.replace("min_backup_free_gib = 20", "min_backup_free_gib = 5")
    head, _, _ = pol.partition("\n[network]")
    with open(os.path.join(paths["cfg"], "policy.toml"), "w", encoding="utf-8") as f:
        f.write(head + "\n" + testnet.policy_section(RUN, env0))
    projects = os.path.join(paths["cfg"], "projects.toml")
    with open(projects, "w", encoding="utf-8") as f:
        f.write(PROJECTS)
    os.makedirs(CODE)
    make_repo()
    env = srcenv.env(paths)

    def dev(*args, timeout=3600):
        return subprocess.run([paths["dev"], *args], cwd=T, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              timeout=timeout)

    def allout(p):
        return p.stdout.decode(errors="replace") + p.stderr.decode(errors="replace")

    pid = None
    try:
        head0 = git("rev-parse", "HEAD")
        with open(os.path.join(SRC, ".git", "config"), "rb") as f:
            config0 = f.read()
        r = dev("--yes", "init", "--root", SRC, "--alias", "live")
        check("live project registered", r.returncode == 0 and "live workspace" in allout(r), allout(r))
        regd = os.path.join(paths["cfg"], "registry", "projects")
        rec = json.load(open(os.path.join(regd, os.listdir(regd)[0])))
        pid = rec["id"]
        check("record: the workspace is the original, live, no baseline",
              rec["workspace"] == SRC and rec.get("live") and "baseline" not in rec, rec)
        check("nothing was copied onto the drive", not os.path.exists(os.path.join(CODE, "workspaces")))

        r = dev("--offline", "run", "live", "--", "/bin/sh", "-c", INSIDE.replace("$HOME_PREFIX", HOME), timeout=7200)
        o = r.stdout.decode(errors="replace")
        check("session ran", r.returncode == 0, allout(r))
        with open(os.path.join(SRC, "tracked.txt")) as f:
            tracked = f.read()
        check("an edit inside is in the original at once", tracked == "changed\n", tracked)
        check("a file created inside is in the original", os.path.exists(os.path.join(SRC, "created.txt")))
        check("Git history readable inside", "LOG initial" in o and "STATUS  M tracked.txt" in o, o)
        check("read-only .git: commit refused", "COMMIT_FAIL" in o and git("rev-parse", "HEAD") == head0, o)
        check("read-only .git: hooks cannot be written",
              "HOOK_BLOCKED" in o and not os.path.exists(os.path.join(SRC, ".git", "hooks", "planted")), o)
        with open(os.path.join(SRC, ".git", "config"), "rb") as f:
            check("read-only .git: config unchanged", "CONFIG_BLOCKED" in o and f.read() == config0, o)
        check("read-only .git: .git cannot be moved away",
              "GIT_MOVE_BLOCKED" in o and os.path.isdir(os.path.join(SRC, ".git")), o)
        mnts = {}
        for line in o.splitlines():
            if line.startswith("MNT "):
                _, path, opts = line.split(" ", 2)
                mnts[path] = opts.split(",")[0]
        want = {SRC: "rw", os.path.join(SRC, ".git"): "ro", rec["build_dir"]: "rw"}
        check("mounts: the original (rw), its .git (ro) and the build dir (rw), nothing else of home or drives",
              mnts == want, mnts)
        check("no checkpoint was taken", not os.path.exists(os.path.join(paths["state"], "backups", pid, "checkpoints"))
              or not os.listdir(os.path.join(paths["state"], "backups", pid, "checkpoints")))

        for cmd in (["review", "live"], ["backup", "live"], ["diff", "live"], ["export", "live"],
                    ["restore", "live", os.path.join(T, "restored")], ["reinit", "live", "--dry-run"]):
            r = dev(*cmd)
            check(f"`dev {cmd[0]}` refuses a live project", r.returncode != 0 and "live project" in allout(r), allout(r))
        r = dev("status", "live")
        check("`dev status` reports the live mode and read-only .git",
              r.returncode == 0 and "LIVE" in allout(r) and ".git readonly" in allout(r), allout(r))

        with open(projects, "a", encoding="utf-8") as f:
            f.write('live_git = "readwrite"\n')
        dev("stop", "live")
        r = dev("--offline", "run", "live", "--", "/bin/sh", "-c",
                'cd "$DEVPOD_WORKSPACE" && git commit -qam inside && echo COMMIT_OK')
        check("read/write .git: a commit inside lands in the original",
              "COMMIT_OK" in allout(r) and git("log", "-1", "--format=%s %ae") == "inside live-test@example.invalid",
              allout(r))
    finally:
        env0 = srcenv.env({"cfg": "", "state": ""})
        if not keep:
            if pid:
                subprocess.run(["/usr/bin/podman", "rm", "-f", f"devpod-{pid}"], env=env0, capture_output=True)
                subprocess.run(["/usr/bin/podman", "volume", "rm", "-f", f"devpod-{pid}-home"], env=env0,
                               capture_output=True)
            testnet.cleanup(RUN, env0)
            for d in (T, CODE):
                if os.path.isdir(d):
                    subprocess.run(["/usr/bin/podman", "unshare", "rm", "-rf", "--one-file-system", d], env=env0)
        check("shared devpod-proxy untouched", testnet.proxy_state(env0) == proxy_before)
    print(f"\n{sum(RESULTS)}/{len(RESULTS)} checks passed")
    return 0 if all(RESULTS) else 1


if __name__ == "__main__":
    sys.exit(main())
