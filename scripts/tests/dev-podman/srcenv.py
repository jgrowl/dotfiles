"""Run the launcher from this source tree, isolated from the deployed one.

install(root) copies the source launcher library and configuration into a
disposable directory and writes a `dev` shim there that loads only that copy.
The deployed ~/.local/bin/dev, ~/.local/lib/dev-podman and
~/.config/dev-podman are never used or changed. The machine-local
drives.toml is copied (the launcher refuses to run without verified drives);
network allowlists come from the source tree.
"""

import atexit
import os
import pwd
import shutil

HOME = pwd.getpwuid(os.getuid()).pw_dir
REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", ".."))
SRC_LIB = os.path.join(REPO, "dot_local", "lib", "private_dev-podman")
SRC_CFG = os.path.join(REPO, "dot_config", "private_dev-podman")
REAL_CFG = os.path.join(HOME, ".config", "dev-podman")

SHIM = """#!/usr/bin/python3 -IS
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, {lib!r})
from devpod.cli import main
sys.exit(main())
"""


def _ignore(_d, names):
    return {n for n in names if n in ("__pycache__", ".git")}


def install(root, policy_extra="", with_drives=True):
    """Install into root/{lib,config,state,bin}; returns a dict of paths."""
    lib = os.path.join(root, "lib")
    cfg = os.path.join(root, "config")
    state = os.path.join(root, "state")
    bindir = os.path.join(root, "bin")
    os.makedirs(root, mode=0o700, exist_ok=True)
    shutil.copytree(SRC_LIB, os.path.join(lib, "dev-podman"), ignore=_ignore)
    shutil.copytree(SRC_CFG, cfg, ignore=_ignore)
    os.chmod(cfg, 0o700)
    if with_drives:
        shutil.copy(os.path.join(REAL_CFG, "drives.toml"), os.path.join(cfg, "drives.toml"))
    if policy_extra:
        with open(os.path.join(cfg, "policy.toml"), "a", encoding="utf-8") as f:
            f.write("\n" + policy_extra + "\n")
    os.makedirs(state, mode=0o700, exist_ok=True)
    os.makedirs(bindir, mode=0o700, exist_ok=True)
    dev = os.path.join(bindir, "dev")
    with open(dev, "w", encoding="utf-8") as f:
        f.write(SHIM.format(lib=os.path.join(lib, "dev-podman")))
    os.chmod(dev, 0o700)
    return {"root": root, "lib": os.path.join(lib, "dev-podman"), "cfg": cfg, "state": state, "dev": dev}


def launcher(tag="suite"):
    """(dev path, configuration source dir) for the older suites.

    Default: the deployed launcher and ~/.config/dev-podman. With
    DEVPOD_TEST_SOURCE=1 (a test-only switch; the launcher never reads it):
    this source tree, installed into ~/.cache/devpod-test/src-<tag>-<pid>."""
    if os.environ.get("DEVPOD_TEST_SOURCE") != "1":
        return os.path.join(HOME, ".local", "bin", "dev"), REAL_CFG
    root = os.path.join(HOME, ".cache", "devpod-test", f"src-{tag}-{os.getpid()}")
    if os.path.exists(root):
        shutil.rmtree(root)
    p = install(root, with_drives=False)
    atexit.register(shutil.rmtree, root, True)
    return p["dev"], p["cfg"]


def config_links(cfg_src, cfg):
    """Symlink the trusted build definitions of cfg_src into a test config."""
    for sub in ("image", "proxy", "profiles", "builders"):
        if os.path.isdir(os.path.join(cfg_src, sub)) and not os.path.lexists(os.path.join(cfg, sub)):
            os.symlink(os.path.join(cfg_src, sub), os.path.join(cfg, sub))


def env(paths, extra=None):
    e = {"PATH": "/usr/bin:/bin", "HOME": HOME, "LANG": "C.UTF-8", "USER": pwd.getpwuid(os.getuid()).pw_name,
         "XDG_RUNTIME_DIR": os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}"),
         "DEVPOD_CONFIG_DIR": paths["cfg"], "DEVPOD_STATE_DIR": paths["state"], "TERM": "dumb"}
    if extra:
        e.update(extra)
    return e


def set_policy(paths, section, key, value):
    """Replace key in [section] of the installed policy.toml (value: TOML text)."""
    p = os.path.join(paths["cfg"], "policy.toml")
    lines = open(p, encoding="utf-8").read().splitlines()
    out, cur, done = [], None, False
    for line in lines:
        s = line.strip()
        if s.startswith("[") and s.endswith("]"):
            if cur == section and not done:
                out.append(f"{key} = {value}")
                done = True
            cur = s[1:-1]
        elif cur == section and s.split("=", 1)[0].strip() == key:
            if not done:
                out.append(f"{key} = {value}")
                done = True
            continue
        out.append(line)
    if not done:
        if cur != section:
            out.append(f"[{section}]")
        out.append(f"{key} = {value}")
    with open(p, "w", encoding="utf-8") as f:
        f.write("\n".join(out) + "\n")
