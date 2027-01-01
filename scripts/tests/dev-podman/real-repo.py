#!/usr/bin/python3 -I
"""Seed a real repository into a disposable dev-podman test root and verify it.

  scripts/tests/dev-podman/real-repo.py ~/Code/github/OWNER/mnemosyne_rs [--keep]

Uses its own configuration and state (~/.cache/devpod-realtest/<run>) and
workspace root (/mnt/code/.devpod-realtest-<run>), so the real registry and
backups are untouched. Checks that every repository's HEAD, branch, refs,
stash list and status match the original, that the original is unchanged
(Git metadata, file metadata), and runs a few read-only commands in the
container. Removes its artifacts unless --keep.
"""

import argparse
import hashlib
import json
import os
import pwd
import secrets
import shutil
import subprocess
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import srcenv  # noqa: E402
import testnet  # noqa: E402

HOME = pwd.getpwuid(os.getuid()).pw_dir
# DEVPOD_TEST_SOURCE=1 runs this source tree instead of the deployed launcher.
DEV, CFG_SRC = srcenv.launcher("realrepo")
LIB_DIR = os.path.join(os.path.dirname(os.path.dirname(DEV)), "lib", "dev-podman") \
    if os.environ.get("DEVPOD_TEST_SOURCE") == "1" else os.path.join(HOME, ".local", "lib", "dev-podman")
REAL_CFG = os.path.join(HOME, ".config", "dev-podman")
RUN = time.strftime("%Y%m%d%H%M%S") + "-" + secrets.token_hex(3)
T = os.path.join(HOME, ".cache", "devpod-realtest", RUN)
CFG, STATE = os.path.join(T, "config"), os.path.join(T, "state")
CODE = f"/mnt/code/.devpod-realtest-{RUN}"
RESULTS = []

REPORT = r'''
import json, os, subprocess, sys
root = sys.argv[1]
repos = json.loads(sys.argv[2])
env = dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null", HOME="/tmp")
def g(path, *a):
    p = subprocess.run(["git", "-c", "core.fsmonitor=false", "-c", "safe.directory=*", "-C", path, *a],
                       env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    return p.stdout.decode("utf-8", "replace")
out = {}
for r in repos:
    p = os.path.join(root, r) if r else root
    out[r] = {"head": g(p, "rev-parse", "HEAD").strip(), "branch": g(p, "symbolic-ref", "-q", "HEAD").strip(),
              "refs": g(p, "for-each-ref", "--format=%(objectname) %(refname)"),
              "stash": g(p, "stash", "list", "--format=%H %gs"),
              "status": g(p, "status", "--porcelain=v1", "-uall", "--ignore-submodules=none")}
print(json.dumps(out))
'''


def env(extra=None):
    e = {"PATH": "/usr/bin:/bin", "HOME": HOME, "LANG": "C.UTF-8", "USER": pwd.getpwuid(os.getuid()).pw_name,
         "XDG_RUNTIME_DIR": os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}"),
         "DEVPOD_CONFIG_DIR": CFG, "DEVPOD_STATE_DIR": STATE, "TERM": "dumb"}
    e.update(extra or {})
    return e


def dev(*args, timeout=7200):
    return subprocess.run([DEV, *args], cwd=T, env=env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          stdin=subprocess.DEVNULL, timeout=timeout)


def check(name, cond, detail=""):
    RESULTS.append(("PASS" if cond else "FAIL", name))
    print(f"[{'PASS' if cond else 'FAIL'}] {name}" + (f" -- {detail}" if detail and not cond else ""), flush=True)


def original_metadata(src):
    """File metadata of the original (excluding the bulk datasets dir) and Git metadata hashes."""
    h = hashlib.sha256()
    n = 0
    for dirpath, dirnames, files in os.walk(src):
        rel = os.path.relpath(dirpath, src)
        if rel == "datasets" or rel.startswith("datasets/") or "/target" in f"/{rel}" and os.path.exists(os.path.join(dirpath, "CACHEDIR.TAG")):
            dirnames[:] = []
            continue
        dirnames.sort()
        for f in sorted(files + [d for d in dirnames if os.path.islink(os.path.join(dirpath, d))]):
            p = os.path.join(dirpath, f)
            st = os.lstat(p)
            h.update(f"{os.path.relpath(p, src)}|{st.st_mode}|{st.st_size}|{st.st_mtime_ns}\n".encode())
            if "/.git" in p and os.path.basename(p) in ("index", "HEAD", "packed-refs") and os.path.isfile(p):
                with open(p, "rb") as fh:
                    h.update(hashlib.sha256(fh.read()).digest())
            n += 1
    return h.hexdigest(), n


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("source")
    ap.add_argument("--keep", action="store_true")
    a = ap.parse_args()
    src = os.path.realpath(a.source)
    os.makedirs(os.path.join(CFG, "network"), mode=0o700)
    os.makedirs(STATE, mode=0o700)
    os.makedirs(CODE)
    shutil.copy(os.path.join(REAL_CFG, "drives.toml"), CFG)
    shutil.copy(os.path.join(REAL_CFG, "network", "allow.txt"), os.path.join(CFG, "network"))
    srcenv.config_links(CFG_SRC, CFG)
    with open(os.path.join(CFG, "policy.toml"), "w") as f:
        f.write(f'[storage]\nworkspace_root = "{CODE}/workspaces"\nbuild_root = "{CODE}/build"\nsource_roots = ["~/Code"]\n' + testnet.policy_section(RUN, env()))
    proxy_before = testnet.proxy_state(env())
    pid = None
    try:
        print("hashing original metadata (before) ...", flush=True)
        before, nfiles = original_metadata(src)
        t0 = time.time()
        r = dev("--yes", "init", "--root", src, "--alias", "realtest")
        took = time.time() - t0
        print(r.stderr.decode(errors="replace")[-6000:])
        check(f"init of the real repository ({took:.0f} s)", r.returncode == 0)
        after, _ = original_metadata(src)
        check(f"original unchanged after init ({nfiles} entries: metadata, Git index/HEAD/packed-refs)", before == after)
        if r.returncode != 0:
            return
        rec = json.load(open(next(os.path.join(CFG, "registry", "projects", n)
                                  for n in os.listdir(os.path.join(CFG, "registry", "projects")))))
        pid, ws = rec["id"], rec["workspace"]
        cps = sorted(os.listdir(os.path.join(STATE, "backups", pid, "checkpoints")))
        baseline = json.load(open(os.path.join(STATE, "backups", pid, "checkpoints", cps[0], "manifest.json")))
        repos = [r["path"] for r in baseline["repos"] if r["kind"] == "git"]
        excluded = {p.rstrip("/") for p, _ in baseline["excluded"]}
        print(f"{len(repos)} repositories; {len(excluded)} exclusions", flush=True)
        # original: host Git on the trusted original (no optional locks: nothing is written)
        p = subprocess.run(["/usr/bin/python3", "-I", "-c", REPORT, src, json.dumps(repos)], env=env(),
                           stdout=subprocess.PIPE, check=True, timeout=1800)
        orig = json.loads(p.stdout)
        # workspace: Git inside a network-less container only
        p = subprocess.run(["/usr/bin/podman", "run", "--rm", "--log-driver=none", "--network=none", "--cap-drop=ALL",
                            "--read-only", "--userns=keep-id:uid=1000,gid=1000", "--user", "1000:1000", "--passwd=false",
                            "--tmpfs", "/tmp", "-v", "/mnt/code:/mnt/code:ro,bind", "--entrypoint", "/usr/bin/python3",
                            "localhost/devpod:latest", "-I", "-c", REPORT, ws, json.dumps(repos)],
                           env=env(), stdout=subprocess.PIPE, check=True, timeout=1800)
        new = json.loads(p.stdout)
        for repo in repos:
            o, n = orig[repo], new[repo]
            for k in ("head", "branch", "refs", "stash"):
                check(f"{repo or '.'}: {k}", o[k] == n[k], f"{o[k][:200]!r} vs {n[k][:200]!r}")
            prefix = f"{repo}/" if repo else ""
            ost = "".join(line for line in o["status"].splitlines(keepends=True)
                          if not (line.startswith("?? ") and (prefix + line[3:].rstrip("\n").rstrip("/")) in excluded))
            check(f"{repo or '.'}: status", ost == n["status"], f"\n{ost[:600]}\nvs\n{n['status'][:600]}")
        # container: project metadata, datasets links, a lightweight offline ephemeris query
        script = ("set -e; cd \"$DEVPOD_WORKSPACE\"; ls -l target | cut -c1-200; "
                  "ls datasets/ephem | head -3; ls datasets/ephem-stars | head -2; "
                  "cargo metadata -q --format-version 1 --no-deps | head -c 80; echo; "
                  "cargo run -q --manifest-path crates/ephem/Cargo.toml -p ephem-cli -- source-info 2>&1 | head -12")
        t0 = time.time()
        r = dev("run", "realtest", "--", "bash", "-c", script, timeout=3600)
        o = r.stdout.decode(errors="replace")
        print(o[-3000:], r.stderr.decode(errors="replace")[-1500:])
        check("target link points to the build dir", f"/build/{pid}/target" in o)
        check("datasets links resolve in the container", ".eph" in o or "ephem" in o)
        check("cargo metadata on the real workspace", '"packages"' in o)
        check(f"offline ephemeris query (ephem source-info on DE441, {time.time() - t0:.0f} s incl. build)",
              r.returncode == 0 and ("de441" in o.lower() or "segment" in o.lower()))
        t0 = time.time()
        r = dev("backup", "realtest")
        check(f"checkpoint after the session ({time.time() - t0:.0f} s)", r.returncode == 0, r.stderr.decode()[-500:])
        r = dev("backup", "realtest", "--list")
        print(r.stdout.decode())
    finally:
        if pid:
            subprocess.run(["/usr/bin/podman", "rm", "-f", f"devpod-{pid}"], env=env(), capture_output=True)
            if not a.keep:
                subprocess.run(["/usr/bin/podman", "volume", "rm", "-f", f"devpod-{pid}-home"], env=env(), capture_output=True)
        if not a.keep:
            testnet.cleanup(RUN, env())
            subprocess.run(["/usr/bin/podman", "unshare", "rm", "-rf", "--one-file-system", CODE, T], env=env())
        else:
            print(f"kept {T} and {CODE} (proxy/networks: {testnet.names(RUN)})")
        after = testnet.proxy_state(env())
        check("shared devpod-proxy untouched by the test", after == proxy_before, f"{proxy_before} -> {after}")
    fails = [r for r in RESULTS if r[0] == "FAIL"]
    print(f"\n{len(RESULTS) - len(fails)} passed, {len(fails)} failed")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
