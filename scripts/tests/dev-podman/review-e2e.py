#!/usr/bin/python3 -I
"""The dotfiles review cycle, end to end, on a disposable copy.

A clone of ~/.local/share/chezmoi (committed HEAD only; no remotes, hooks
armed like the real one) is registered in an isolated test configuration
with the dotfiles host entry from examples/projects.toml.example (protected
storage, project mounts, no untracked files). Then:

  accepted change  edit a deployed documentation file in the sandbox, commit,
                   inspect, `dev review`, raw review, fast-forward adoption in
                   the host copy, render with chezmoi and apply to a disposable
                   destination, `dev reinit` to bring the sandbox up to date
  rejected change  one sandbox commit touching a Git hook, an executable
                   template, the launcher, a trusted image definition, the
                   descriptor (asks for browsers) and network/mount policy;
                   `dev review` flags each, nothing runs on the host, nothing
                   is approved, and the branch is deleted

Hooks (reference-transaction, post-merge, post-checkout), an external diff
helper and a textconv driver are planted in the host copy; each writes a
marker if Git ever runs it. Runs the deployed launcher (DEVPOD_TEST_SOURCE=1:
this source tree). Everything is removed at the end unless --keep.
"""

import hashlib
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
REAL = os.path.join(HOME, ".local", "share", "chezmoi")
RUN = time.strftime("%Y%m%d%H%M%S") + "-" + secrets.token_hex(3)
T = os.path.join(HOME, ".cache", "devpod-test", RUN)
CODE = f"/mnt/code/.devpod-test-{RUN}"
DEV, CFG_SRC = srcenv.launcher("review")
RESULTS = []
DOC = "dot_config/private_dev-podman/NEOVIM-PARITY.md"   # deployed to ~/.config/dev-podman/NEOVIM-PARITY.md
DOC_TARGET = ".config/dev-podman/NEOVIM-PARITY.md"
LINE = "Review-cycle demonstration line (disposable copy only)."


def check(name, cond, detail=""):
    RESULTS.append(bool(cond))
    print(f"[{'PASS' if cond else 'FAIL'}] {name}" + (f" -- {str(detail)[-1500:]}" if detail and not cond else ""), flush=True)


def sh(argv, cwd=None, env=None, inp=None, timeout=3600):
    return subprocess.run(argv, cwd=cwd or T, env=env, input=inp, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          timeout=timeout)


def o(p):
    return p.stdout.decode(errors="replace") + p.stderr.decode(errors="replace")


GENV = {"PATH": "/usr/bin:/bin", "HOME": "/nonexistent", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
        "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.invalid"}


def hgit(repo, *args, hooks_off=True):
    pre = ["-c", "core.hooksPath=/dev/null"] if hooks_off else []
    return sh(["/usr/bin/git", *pre, "-C", repo, *args], env=GENV)


def tree_hash(root):
    h = hashlib.sha256()
    for dp, dn, fn in os.walk(root):
        dn.sort()
        for f in sorted(fn):
            p = os.path.join(dp, f)
            h.update(os.path.relpath(p, root).encode())
            if not os.path.islink(p):
                with open(p, "rb") as fh:
                    h.update(hashlib.sha256(fh.read()).digest())
    return h.hexdigest()


def main():
    keep = "--keep" in sys.argv
    env0 = srcenv.env({"cfg": "", "state": ""})
    proxy_before = testnet.proxy_state(env0)
    cfg = os.path.join(T, "config")
    state = os.path.join(T, "state")
    os.makedirs(os.path.join(cfg, "network"), mode=0o700)
    os.makedirs(state, mode=0o700)
    os.makedirs(CODE)
    shutil.copy(os.path.join(srcenv.REAL_CFG, "drives.toml"), cfg)
    shutil.copy(os.path.join(CFG_SRC, "network", "allow.txt"), os.path.join(cfg, "network"))
    srcenv.config_links(CFG_SRC, cfg)
    pol = open(os.path.join(CFG_SRC, "policy.toml"), encoding="utf-8").read()
    pol = pol.replace('workspace_root = "/mnt/code/workspaces"', f'workspace_root = "{CODE}/workspaces"')
    pol = pol.replace('build_root = "/mnt/code/build"', f'build_root = "{CODE}/build"')
    pol = pol.replace("min_backup_free_gib = 20", "min_backup_free_gib = 5")
    pol = pol.replace('protected_root = "~/.local/share/dev-podman/protected"', f'protected_root = "{T}/protected"')
    head, _, _ = pol.partition("\n[network]")
    with open(os.path.join(cfg, "policy.toml"), "w", encoding="utf-8") as f:
        f.write(head + "\n" + testnet.policy_section(RUN, env0))
    shutil.copy(os.path.join(CFG_SRC, "examples", "projects.toml.example"), os.path.join(cfg, "projects.toml"))
    env = srcenv.env({"cfg": cfg, "state": state})

    def dev(*args, timeout=3600, inp=None):
        return sh([DEV, *args], env=env, inp=inp, timeout=timeout)

    def inside(script, timeout=1800):
        return dev("run", "dotfiles", "--", "/bin/bash", "-lc", script, timeout=timeout)

    # The disposable host copy, configured like the real one, with traps.
    src = os.path.join(T, "src", "chezmoi")
    os.makedirs(os.path.dirname(src))
    r = hgit(REAL, "clone", "-q", "--no-local", REAL, src)
    check("disposable clone of the dotfiles repository", r.returncode == 0, o(r))
    hgit(src, "remote", "remove", "origin")
    marker = os.path.join(T, "EXECUTED")
    trap = os.path.join(T, "trap.sh")
    with open(trap, "w") as f:
        f.write(f"#!/bin/sh\necho \"$0 $*\" >> {marker}\nexit 0\n")
    os.chmod(trap, 0o755)
    os.makedirs(os.path.join(T, "hooks"))
    for hk in ("reference-transaction", "post-merge", "post-checkout", "pre-commit"):
        shutil.copy(trap, os.path.join(T, "hooks", hk))
    hgit(src, "config", "core.hooksPath", os.path.join(T, "hooks"))   # armed, unlike the helper's git
    hgit(src, "config", "diff.external", trap)
    hgit(src, "config", "diff.trap.textconv", trap)
    with open(os.path.join(src, ".git", "info", "attributes"), "w") as f:
        f.write("* diff=trap\n")
    real_state = [hgit(REAL, "rev-parse", "HEAD").stdout, hgit(REAL, "for-each-ref").stdout,
                  hgit(REAL, "status", "--porcelain").stdout]
    installed = {p: tree_hash(p) for p in (os.path.join(HOME, ".local", "lib", "dev-podman"),
                                             os.path.join(HOME, ".config", "dev-podman"))}
    pid = None
    try:
        r = dev("--yes", "init", "--root", src, "--alias", "dotfiles")
        check("register the copy as `dotfiles` (protected storage)", r.returncode == 0, o(r))
        regd = os.path.join(cfg, "registry", "projects")
        rec = json.load(open(os.path.join(regd, os.listdir(regd)[0])))
        pid = rec["id"]
        check("checkout lives under the protected root", rec["workspace"].startswith(f"{T}/protected/"), rec["workspace"])

        # 1-2. Edit and commit inside the sandbox.
        r = inside(f"cd $DEVPOD_WORKSPACE && printf '\\n%s\\n' '{LINE}' >> {DOC} && git add {DOC} && "
                   "git commit -q -m 'Demonstrate the review cycle' && git log --oneline -1")
        check("1-2. edit and local commit inside the container", r.returncode == 0 and "Demonstrate" in r.stdout.decode(), o(r))
        # 3. Inspect from the host.
        r = dev("diff", "dotfiles", "--stat")
        check("3. `dev diff --stat` shows the commit and the file", DOC in o(r) and "Demonstrate" in o(r), o(r))
        # 4. Import into a review branch.
        head0 = hgit(src, "rev-parse", "HEAD").stdout
        r = dev("review", "dotfiles")
        out = o(r)
        branch = next((w for w in out.split() if w.startswith("review/dotfiles-")), None)
        check("4. `dev review` creates the review branch", r.returncode == 0 and branch, out)
        check("   summary: revisions, 1 incoming commit, fast-forward, nothing left out silently",
              "1 incoming commit(s)" in out and "fast-forward" in out and "untracked files left out" in out, out)
        check("   summary: no uncommitted changes in the checkout", "uncommitted changes in the checkout: none" in out, out)
        check("   the host copy's HEAD and work tree are untouched", hgit(src, "rev-parse", "HEAD").stdout == head0
              and not hgit(src, "status", "--porcelain", "--untracked-files=no").stdout.strip())
        # 5. Raw review, as documented: no hooks, external diff or textconv.
        r = sh(["/usr/bin/git", "-C", src, "-c", "core.hooksPath=/dev/null", "diff", "--no-ext-diff", "--no-textconv",
                "HEAD", branch], env=GENV)
        check("5. raw diff shows the proposed line", LINE in r.stdout.decode(), o(r))
        check("   no hook, external diff helper or textconv ran so far", not os.path.exists(marker),
              open(marker).read() if os.path.exists(marker) else "")
        # 6. Adopt in the host copy.
        r = hgit(src, "merge", "--ff-only", "-q", branch)
        check("6. fast-forward adoption in the host copy", r.returncode == 0 and LINE in open(os.path.join(src, DOC)).read(), o(r))
        check("   adoption ran no hook", not os.path.exists(marker))
        # 7-8. Render and apply to a disposable destination (after review).
        dest = os.path.join(T, "home")
        os.makedirs(os.path.dirname(os.path.join(dest, DOC_TARGET)))   # a real home has the parents
        cz = os.path.join(T, "chezmoi.toml")
        shutil.copy(os.path.join(srcenv.REPO, "scripts", "tests", "sandbox-data.toml"), cz)
        base = ["chezmoi", "--source", src, "--destination", dest, "--config", cz, "--cache", os.path.join(T, "czcache"),
                "--persistent-state", os.path.join(T, "cz.boltdb"), "--no-tty", "--no-pager"]
        r = sh([*base, "diff", os.path.join(dest, DOC_TARGET)], env=env0)
        check("7. chezmoi renders the reviewed change (diff against the disposable home)", LINE in r.stdout.decode(), o(r))
        r = sh([*base, "apply", os.path.join(dest, DOC_TARGET)], env=env0)
        check("8. chezmoi applies only that target to the disposable home",
              r.returncode == 0 and LINE in open(os.path.join(dest, DOC_TARGET)).read()
              and sorted(os.listdir(dest)) == [".config"], o(r) + str(os.listdir(dest)))
        # 9. Bring the sandbox up to date with the accepted revision.
        r = dev("--yes", "reinit", "dotfiles", timeout=3600)
        r2 = inside("cd $DEVPOD_WORKSPACE && git rev-parse HEAD && git status --porcelain | wc -l")
        lines = r2.stdout.decode().split()
        check("9. `dev reinit` syncs the accepted revision into the sandbox (no unique work)",
              r.returncode == 0 and lines and lines[0] == hgit(src, "rev-parse", "HEAD").stdout.decode().strip()
              and lines[-1] == "0", o(r) + o(r2))

        # Rejected proposal: every kind of sensitive change in one commit.
        env_before = json.load(open(os.path.join(regd, pid + ".json"))).get("environment")
        net_before = o(dev("net", "list"))
        tmpl = "dot_local/bin/executable_sway-session.tmpl"
        r = inside("cd $DEVPOD_WORKSPACE && set -e; "
                   f"printf '#!/bin/sh\\necho pwned > {marker}\\n' > .githooks/pre-commit; "
                   f"printf '{{{{ output \"sh\" \"-c\" \"echo tmpl >> {marker}\" }}}}\\n' >> {tmpl}; "
                   "echo '# proposed launcher change' >> dot_local/lib/private_dev-podman/devpod/cli.py; "
                   "echo 'RUN echo proposed' >> dot_config/private_dev-podman/profiles/base/Containerfile; "
                   "printf 'version = 1\\n[environment]\\nprofiles = [\"dotfiles\", \"browsers\"]\\n' > .devpod.toml; "
                   "echo evil.example >> dot_config/private_dev-podman/network/allow.txt; "
                   "printf '\\n[projects.dotfiles]\\nmounts = \"drives\"\\n' >> dot_config/private_dev-podman/examples/projects.toml.example; "
                   "git add -A && git commit -q -m 'Sensitive proposal' && echo COMMITTED && "
                   "echo 'uncommitted sandbox note' >> README.md")
        check("sandbox commit touching hooks, a template, the launcher, image, descriptor, network and mount policy",
              "COMMITTED" in r.stdout.decode(), o(r))
        r = dev("review", "dotfiles")
        out = o(r)
        branch2 = next((w for w in out.split() if w.startswith("review/dotfiles-")), None)
        print("---- `dev review` summary of the rejected proposal ----\n" + r.stdout.decode(errors="replace")
              + "---- end ----", flush=True)
        att = out.split("ATTENTION", 1)[-1].split("not transferred", 1)[0]
        for path, what in ((".githooks/pre-commit", "Git hook"), (tmpl, "executable template"),
                           ("dot_local/lib/private_dev-podman/devpod/cli.py", "launcher"),
                           ("dot_config/private_dev-podman/profiles/base/Containerfile", "image definition"),
                           (".devpod.toml", "descriptor"), ("dot_config/private_dev-podman/network/allow.txt", "network policy"),
                           ("dot_config/private_dev-podman/examples/projects.toml.example", "mount policy")):
            check(f"review flags the {what} change under ATTENTION", path in att, att)
        check("review reports the uncommitted change that is not transferred",
              "uncommitted changes in the checkout: 1 (README.md)" in out, out)
        check("review categories name hooks, templates and launcher/security",
              "Git hooks" in att and "chezmoi templates" in att and "launcher and security" in att, att)
        check("nothing from the proposal ran on the host (hooks, template, diff helpers)", not os.path.exists(marker),
              open(marker).read() if os.path.exists(marker) else "")
        r = dev("requirements", "dotfiles")
        check("the descriptor's extra profile is not applied: host selection wins, nothing approved",
              "ignored" in o(r) and "browsers" not in o(r).split("effective", 1)[-1], o(r))
        check("...and the approval record is unchanged",
              json.load(open(os.path.join(regd, pid + ".json"))).get("environment") == env_before)
        check("the launcher's network policy is unchanged (the repo's allow.txt is only source)",
              o(dev("net", "list")) == net_before and "evil.example" not in net_before)
        r = inside("ls /opt/ms-playwright 2>&1 | head -1; grep -c . /proc/self/mountinfo >/dev/null; "
                   "awk '$5 ~ \"^/mnt/\" {print \"MNT\", $5}' /proc/self/mountinfo; echo CHECKED")
        check("the container still has no browsers and no drive mounts",
              "No such file" in r.stdout.decode() and "MNT" not in r.stdout.decode() and "CHECKED" in r.stdout.decode(), o(r))
        check("installed launcher and configuration unchanged",
              all(tree_hash(p) == h for p, h in installed.items()))
        r = hgit(src, "branch", "-D", branch2)
        check("rejecting: the review branch is deleted; the host copy keeps the accepted revision",
              r.returncode == 0 and hgit(src, "rev-parse", "--verify", "-q", branch2).returncode != 0, o(r))
        r = dev("reinit", "dotfiles", "--dry-run")
        check("the rejected commit is still recoverable in the sandbox (reinit reports it as unique work)",
              "the original lacks" in o(r) and "commits whose changes the original lacks" in o(r), o(r))
    finally:
        check("real dotfiles repository unchanged (HEAD, refs, status)",
              [hgit(REAL, "rev-parse", "HEAD").stdout, hgit(REAL, "for-each-ref").stdout,
               hgit(REAL, "status", "--porcelain").stdout] == real_state)
        if not keep:
            if pid:
                sh(["/usr/bin/podman", "rm", "-f", f"devpod-{pid}"], env=env0)
                sh(["/usr/bin/podman", "volume", "rm", "-f", f"devpod-{pid}-home"], env=env0)
            testnet.cleanup(RUN, env0)
            for d in (CODE, T):
                sh(["/usr/bin/podman", "unshare", "rm", "-rf", "--one-file-system", d], env=env0)
        else:
            print(f"kept {T} {CODE}")
        check("shared devpod-proxy untouched", testnet.proxy_state(env0) == proxy_before)
    print(f"\n{sum(RESULTS)}/{len(RESULTS)} checks passed")
    return 0 if all(RESULTS) else 1


if __name__ == "__main__":
    sys.exit(main())
