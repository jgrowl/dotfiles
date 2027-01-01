#!/usr/bin/python3 -I
"""The real chezmoi source in a minimal dotfiles sandbox, isolated.

Imports ~/.local/share/chezmoi (read-only, through the isolated helper) into
a test configuration with the host policy from examples/projects.toml.example
(profile dotfiles, project-only mounts, no untracked files), then checks in
the sandbox: the repository's own sandbox checks, the trusted Neovim
configuration with its plugins, an isolated test of the checkout's Neovim
configuration, and that edits in the checkout change nothing trusted. The
original repository, ~/.config/nvim and the deployed launcher are compared
before and after. No review branch is created in the original.

Test state: ~/.cache/devpod-test/<run>, /mnt/code/.devpod-test-<run>, own
proxy and networks; all removed at the end unless --keep.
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
SOURCE = os.path.join(HOME, ".local", "share", "chezmoi")
RUN = time.strftime("%Y%m%d%H%M%S") + "-" + secrets.token_hex(3)
T = os.path.join(HOME, ".cache", "devpod-test", RUN)
CODE = f"/mnt/code/.devpod-test-{RUN}"
RESULTS, TIMES = [], {}


def check(name, cond, detail=""):
    RESULTS.append(bool(cond))
    print(f"[{'PASS' if cond else 'FAIL'}] {name}" + (f" -- {str(detail)[-1200:]}" if detail and not cond else ""), flush=True)


def git(*args):
    p = subprocess.run(["/usr/bin/git", "-C", SOURCE, "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", *args],
                       env={"PATH": "/usr/bin:/bin", "HOME": HOME, "GIT_OPTIONAL_LOCKS": "0"},
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    return p.stdout.decode(errors="replace")


def tree_hash(root):
    h = hashlib.sha256()
    for dp, dn, fn in os.walk(root):
        dn.sort()
        for f in sorted(fn):
            p = os.path.join(dp, f)
            h.update(os.path.relpath(p, root).encode())
            if os.path.islink(p):
                h.update(os.readlink(p).encode())
            else:
                with open(p, "rb") as fh:
                    h.update(hashlib.sha256(fh.read()).digest())
    return h.hexdigest()


def original_state():
    return (git("rev-parse", "HEAD"), git("for-each-ref", "--format=%(refname) %(objectname)"),
            git("status", "--porcelain=v1", "--untracked-files=all"), git("stash", "list"))


def main():
    keep = "--keep" in sys.argv
    env0 = srcenv.env({"cfg": "", "state": ""})
    proxy_before = testnet.proxy_state(env0)
    paths = srcenv.install(T)
    pol = open(os.path.join(paths["cfg"], "policy.toml"), encoding="utf-8").read()
    pol = pol.replace('workspace_root = "/mnt/code/workspaces"', f'workspace_root = "{CODE}/workspaces"')
    pol = pol.replace('build_root = "/mnt/code/build"', f'build_root = "{CODE}/build"')
    pol = pol.replace("min_backup_free_gib = 20", "min_backup_free_gib = 5")
    pol = pol.replace('protected_root = "~/.local/share/dev-podman/protected"',
                      f'protected_root = "{os.path.join(T, "protected")}"')
    head, _, _ = pol.partition("\n[network]")
    with open(os.path.join(paths["cfg"], "policy.toml"), "w", encoding="utf-8") as f:
        f.write(head + "\n" + testnet.policy_section(RUN, env0))
    shutil.copy(os.path.join(paths["cfg"], "examples", "projects.toml.example"), os.path.join(paths["cfg"], "projects.toml"))
    os.makedirs(CODE)
    env = srcenv.env(paths)

    def dev(*args, timeout=3600, inp=None):
        return subprocess.run([paths["dev"], *args], cwd=T, env=env, input=inp, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, timeout=timeout)

    def so(p):
        return p.stdout.decode(errors="replace")

    def allout(p):
        return so(p) + p.stderr.decode(errors="replace")

    before = original_state()
    untracked = [u for u in git("ls-files", "-o", "--exclude-standard").splitlines() if u]
    nvim_before = tree_hash(os.path.join(HOME, ".config", "nvim"))
    launcher_before = tree_hash(os.path.join(HOME, ".local", "lib", "dev-podman"))
    pid = None
    try:
        t0 = time.monotonic()
        r = dev("--yes", "init", "--root", SOURCE, "--alias", "dotfiles", timeout=3600)
        TIMES["import of the real repository"] = time.monotonic() - t0
        check("real chezmoi source imported", r.returncode == 0, allout(r))
        regd = os.path.join(paths["cfg"], "registry", "projects")
        rec = json.load(open(os.path.join(regd, os.listdir(regd)[0])))
        pid = rec["id"]
        r = dev("requirements", "dotfiles")
        check("host selection: dotfiles profile, nothing pending", "pending" not in allout(r).lower()
              and "effective    base, node, dotfiles, editor" in allout(r), allout(r))
        t0 = time.monotonic()
        r = dev("run", "dotfiles", "--", "/bin/bash", "-lc",
                "cd $DEVPOD_WORKSPACE; git status --porcelain --untracked-files=all | head; echo UNTRACKED_END; "
                f"awk '$5 ~ \"^(/mnt/|{T})\" {{print \"MOUNT \" $5}}' /proc/self/mountinfo; "
                "command -v cargo || echo NO_CARGO",
                timeout=5400)
        TIMES["first session (environment present)"] = time.monotonic() - t0
        o = so(r)
        leaked = [u for u in untracked if u in o]
        check("untracked files of the original are not in the sandbox", not leaked and r.returncode == 0,
              f"{leaked} {allout(r)}")
        mounts = [line.split()[1] for line in o.splitlines() if line.startswith("MOUNT ")]
        check("only the checkout and build dir are mounted", sorted(mounts) == sorted([rec["workspace"], rec["build_dir"]]),
              mounts)
        check("no Rust in the dotfiles environment", "NO_CARGO" in o, o)
        with open(os.path.join(srcenv.REPO, "scripts", "tests", "sandbox-checks.sh"), "rb") as f:
            script = f.read()
        r = dev("run", "dotfiles", "--", "/bin/bash", "-c", "cd $DEVPOD_WORKSPACE && bash -s", inp=script, timeout=1800)
        check("repository sandbox checks pass on the real source (chezmoi render, syntax, shellcheck, luacheck)",
              r.returncode == 0 and "RESULT" in so(r), allout(r))
        print(so(r))
        t0 = time.monotonic()
        r = dev("run", "dotfiles", "--", "/bin/bash", "-lc",
                "nvim --headless '+Lazy! sync' +qa >/tmp/lazy.log 2>&1; echo LAZY=$?; "
                "ls ~/.local/share/nvim/lazy | grep -c . ; test -d ~/.local/share/nvim/lazy/codecompanion.nvim && echo CC_OK; "
                "nvim --headless +qa 2>&1 | head -5; echo START=$?", timeout=3600)
        TIMES["trusted Neovim: plugin install + start"] = time.monotonic() - t0
        check("trusted Neovim config installs its plugins (incl. CodeCompanion) and starts", "LAZY=0" in so(r)
              and "CC_OK" in so(r), allout(r))
        r = dev("run", "dotfiles", "--", "/bin/bash", "-lc",
                "nvim --headless -c 'lua require(\"nvim-treesitter\").install({\"bash\", \"lua\", \"python\", \"toml\", "
                "\"yaml\"}):wait(600000)' +qa >/tmp/ts.log 2>&1; echo TS=$?; "
                "echo PARSERS=$(ls ~/.local/share/nvim/site/parser/*.so 2>/dev/null | wc -l)", timeout=1800)
        n = [line.split("=", 1)[1] for line in so(r).splitlines() if line.startswith("PARSERS=")]
        check("tree-sitter parsers compiled with the editor's C compiler", n and int(n[0]) >= 5 and "TS=0" in so(r),
              allout(r))
        r = dev("run", "dotfiles", "--", "/bin/bash", "-lc",
                "h0=$(cd ~/.config/nvim && find . -type f | sort | xargs sha256sum | sha256sum); "
                "cd $DEVPOD_WORKSPACE && printf '\\n-- sandbox edit\\nvim.g.devpod_sandbox_edit = 1\\n' >> dot_config/nvim/init.lua; "
                "timeout 600 devpod-nvim-test dot_config/nvim --headless "
                "-c 'lua io.write(\"EDIT=\" .. tostring(vim.g.devpod_sandbox_edit))' +qa 2>/tmp/nt.log; echo; "
                "tail -3 /tmp/nt.log; "
                "nvim --headless -c 'lua io.write(\"TRUSTED=\" .. tostring(vim.g.devpod_sandbox_edit))' +qa 2>/dev/null; echo; "
                "h1=$(cd ~/.config/nvim && find . -type f | sort | xargs sha256sum | sha256sum); "
                "[ \"$h0\" = \"$h1\" ] && echo TRUSTED_UNCHANGED; ls /tmp | grep -c devpod-nvim-test || true",
                timeout=1800)
        o = so(r)
        check("devpod-nvim-test runs the checkout's edited config", "EDIT=1" in o, allout(r))
        check("the trusted Neovim config is not affected by the edit", "TRUSTED=nil" in o and "TRUSTED_UNCHANGED" in o, o)
        check("devpod-nvim-test removed its temporary state", o.strip().splitlines()[-1] == "0", o)
        r = dev("run", "dotfiles", "--", "/bin/bash", "-lc",
                f"for p in {HOME}/.local/bin/dev {HOME}/.config/dev-podman {HOME}/.claude {SOURCE} /run/user; do "
                "test -e $p && echo VISIBLE=$p; done; echo CHECKED")
        check("launcher, its config, guards, the original and host sockets are not visible",
              "VISIBLE=" not in so(r) and "CHECKED" in so(r), so(r))
        hold = subprocess.Popen([paths["dev"], "run", "dotfiles", "--", "sleep", "240"], cwd=T, env=env,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for _ in range(120):
            if subprocess.run(["/usr/bin/podman", "container", "exists", f"devpod-{pid}"], env=env0).returncode == 0:
                break
            time.sleep(1)
        time.sleep(3)
        r = dev("doctor", "dotfiles", "--no-network", timeout=1800)
        hold.wait(timeout=600)
        o = allout(r)
        check("`dev doctor dotfiles` passes with the scoped container running (mounts, isolation, profile checks)",
              r.returncode == 0 and "bind mounts: checkout and build dir" in o and "profile dotfiles:" in o
              and "profile editor:" in o and "profile rust" not in o, o)
    finally:
        after = original_state()
        check("original repository unchanged (HEAD, refs, status, stash)", after == before,
              [a == b for a, b in zip(before, after)])
        check("host ~/.config/nvim unchanged", tree_hash(os.path.join(HOME, ".config", "nvim")) == nvim_before)
        check("deployed launcher unchanged", tree_hash(os.path.join(HOME, ".local", "lib", "dev-podman")) == launcher_before)
        if not keep:
            if pid:
                subprocess.run(["/usr/bin/podman", "rm", "-f", f"devpod-{pid}"], env=env0, capture_output=True)
                subprocess.run(["/usr/bin/podman", "volume", "rm", "-f", f"devpod-{pid}-home"], env=env0, capture_output=True)
            testnet.cleanup(RUN, env0)
            for d in (CODE, T):
                subprocess.run(["/usr/bin/podman", "unshare", "rm", "-rf", "--one-file-system", d], env=env0)
        else:
            print(f"kept {T} {CODE}")
        check("shared devpod-proxy untouched", testnet.proxy_state(env0) == proxy_before)
    for k, v in TIMES.items():
        print(f"time: {k}: {v:.0f}s")
    print(f"\n{sum(RESULTS)}/{len(RESULTS)} checks passed")
    return 0 if all(RESULTS) else 1


if __name__ == "__main__":
    sys.exit(main())
