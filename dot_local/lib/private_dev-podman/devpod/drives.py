"""Verify that /mnt/code and /mnt/data are the expected, mounted filesystems.

The expected identities are recorded once in ~/.config/dev-podman/drives.toml
(`dev setup-drives`). That file is machine-specific and not managed by chezmoi
(filesystem UUIDs are identifiers that do not belong in a public repository).
"""

import json
import os
import stat
import subprocess
import tomllib

from .config import FINDMNT, sanitized_env
from .util import DevError, atomic_write


def findmnt(path):
    """Mount record whose mount point is exactly path, or None."""
    p = subprocess.run(
        [FINDMNT, "-J", "-n", "--mountpoint", path, "-o", "TARGET,SOURCE,FSTYPE,UUID,MAJ:MIN,ID,PROPAGATION,OPTIONS"],
        env=sanitized_env(), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=20,
    )
    if p.returncode != 0 or not p.stdout.strip():
        return None
    data = json.loads(p.stdout)
    fs = data.get("filesystems") or []
    return fs[0] if fs else None


def nested_mounts(path):
    """Mount points strictly below path (reported; never bound into containers)."""
    p = subprocess.run([FINDMNT, "-J", "-R", "-n", "-o", "TARGET,SOURCE,FSTYPE", path],
                       env=sanitized_env(), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=20)
    if p.returncode != 0 or not p.stdout.strip():
        return []
    out = []

    def walk(nodes):
        for n in nodes:
            if n.get("target") != path:
                out.append(n)
            walk(n.get("children") or [])

    walk(json.loads(p.stdout).get("filesystems") or [])
    return out


def load_expected(cfg):
    try:
        with open(cfg.drives_file, "rb") as f:
            data = tomllib.load(f)
    except FileNotFoundError:
        raise DevError(f"{cfg.drives_file} is missing; record the drives once with `dev setup-drives`")
    drives = {d["path"]: d for d in data.get("drive", [])}
    for p in cfg.drive_paths:
        if p not in drives:
            raise DevError(f"{cfg.drives_file} has no entry for {p}")
    return drives


class DriveStatus:
    def __init__(self, path):
        self.path = path
        self.ok = False
        self.problems = []
        self.record = None
        self.dev = None

    @property
    def mount_id(self):
        return (self.record or {}).get("id")


def verify_drive(path, expected):
    s = DriveStatus(path)
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        s.problems.append("does not exist")
        return s
    if stat.S_ISLNK(st.st_mode):
        s.problems.append("is a symlink")
        return s
    if not stat.S_ISDIR(st.st_mode):
        s.problems.append("is not a directory")
        return s
    if not os.path.ismount(path):
        s.problems.append("is not a mount point (drive not mounted?)")
        return s
    rec = findmnt(path)
    if rec is None:
        s.problems.append("no mount record from findmnt")
        return s
    s.record = rec
    for key in ("uuid", "fstype", "source"):
        want = expected.get(key)
        got = rec.get(key)
        if want and got != want:
            s.problems.append(f"{key} is {got!r}, expected {want!r}")
    majmin = rec.get("maj:min", "")
    try:
        ma, mi = (int(x) for x in majmin.split(":"))
        if os.makedev(ma, mi) != st.st_dev:
            s.problems.append("device of the path differs from the mount record")
    except ValueError:
        s.problems.append("unreadable device number")
    if "rw" not in (rec.get("options") or "").split(","):
        s.problems.append("mounted read-only")
    s.dev = st.st_dev
    s.ok = not s.problems
    return s


def verify_all(cfg, expected=None):
    expected = expected or load_expected(cfg)
    return [verify_drive(p, expected[p]) for p in cfg.drive_paths]


def require_drives(cfg):
    """Verify both drives or raise; returns the statuses."""
    statuses = verify_all(cfg)
    bad = [s for s in statuses if not s.ok]
    if bad:
        lines = [f"  {s.path}: {'; '.join(s.problems)}" for s in bad]
        raise DevError("refusing to continue: a development drive is missing or not the expected one:\n"
                       + "\n".join(lines)
                       + "\nNothing was created. Mount the right drive, then retry (`dev doctor` shows details).")
    devs = {s.dev for s in statuses}
    problems = cfg.check_host_paths_off_drives(devs)
    if problems:
        raise DevError("refusing to continue: " + "; ".join(problems))
    return statuses


def setup_drives(cfg, force=False):
    if os.path.exists(cfg.drives_file) and not force:
        raise DevError(f"{cfg.drives_file} already exists (use --force to re-record)")
    lines = ["# Recorded by `dev setup-drives`. Machine-specific; not managed by chezmoi.",
             "# The launcher refuses to run when a drive does not match.", ""]
    for p in cfg.drive_paths:
        if not os.path.ismount(p):
            raise DevError(f"{p} is not mounted")
        rec = findmnt(p)
        if not rec or not rec.get("uuid"):
            raise DevError(f"{p}: no filesystem UUID found")
        lines += ["[[drive]]", f'path = "{p}"', f'uuid = "{rec["uuid"]}"',
                  f'fstype = "{rec["fstype"]}"', f'source = "{rec["source"]}"', ""]
    os.makedirs(cfg.config_dir, exist_ok=True)
    atomic_write(cfg.drives_file, "\n".join(lines), 0o600)
    return cfg.drives_file
