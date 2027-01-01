"""Project registry (host-only) and resolution of the launch directory."""

import hashlib
import os
import re
import stat
import time

from .util import DevError, FileLock, read_json, write_json

ALIAS_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,39}$")
ID_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,63}-[0-9a-f]{8}$")


def slug(name):
    s = re.sub(r"[^a-z0-9._-]+", "-", name.lower()).strip("-.") or "project"
    return s[:40]


def project_id(source):
    return f"{slug(os.path.basename(source))}-{hashlib.sha256(source.encode()).hexdigest()[:8]}"


class Registry:
    def __init__(self, cfg):
        self.cfg = cfg
        self.dir = os.path.join(cfg.registry_dir, "projects")

    def _path(self, pid):
        if not ID_RE.match(pid):
            raise DevError(f"bad project id {pid!r}")
        return os.path.join(self.dir, pid + ".json")

    def lock(self):
        os.makedirs(self.cfg.locks_dir, mode=0o700, exist_ok=True)
        return FileLock(os.path.join(self.cfg.locks_dir, "registry.lock"))

    def project_lock(self, pid):
        os.makedirs(self.cfg.locks_dir, mode=0o700, exist_ok=True)
        return FileLock(os.path.join(self.cfg.locks_dir, f"{pid}.lock"))

    def all(self):
        try:
            names = sorted(os.listdir(self.dir))
        except FileNotFoundError:
            return []
        out = []
        for n in names:
            if n.endswith(".json") and ID_RE.match(n[:-5]):
                rec = read_json(os.path.join(self.dir, n))
                if rec:
                    out.append(rec)
        return out

    def get(self, pid):
        return read_json(self._path(pid))

    def save(self, rec):
        os.makedirs(self.dir, mode=0o700, exist_ok=True)
        rec["updated"] = time.strftime("%Y-%m-%dT%H:%M:%S%z")
        write_json(self._path(rec["id"]), rec)

    def by_alias(self, name):
        for rec in self.all():
            if name == rec["id"] or name in rec.get("aliases", []):
                return rec
        return None

    def set_alias(self, rec, alias):
        if not ALIAS_RE.match(alias):
            raise DevError("an alias is 1-40 lower-case letters, digits, '.', '_' or '-'")
        other = self.by_alias(alias)
        if other and other["id"] != rec["id"]:
            raise DevError(f"alias {alias!r} already belongs to {other['id']}")
        if alias not in rec.setdefault("aliases", []):
            rec["aliases"].append(alias)
        self.save(rec)

    def containing(self, path, key):
        """Registered project whose `key` directory contains path (longest match)."""
        best = None
        for rec in self.all():
            root = rec.get(key)
            if root and (path == root or path.startswith(root + "/")):
                if best is None or len(root) > len(best[key]):
                    best = rec
        return best

    # -- mapping ---------------------------------------------------------------

    def workspace_for(self, source, pid, under=None):
        """Stable, collision-checked workspace path for a canonical source path
        (below `under`: default policy storage.workspace_root)."""
        rel = None
        for root in self.cfg.source_roots:
            if source.startswith(root + "/"):
                rel = os.path.relpath(source, root)
                break
        if rel is None:
            rel = f"_other/{pid}"
        primary = f"{under or self.cfg.workspace_root}/{rel}"
        taken = {r.get("workspace"): r["id"] for r in self.all()}
        for candidate in (primary, f"{primary}-{pid[-8:]}"):
            owner = taken.get(candidate)
            if owner == pid:
                return candidate
            if owner is None and not any(
                (w + "/").startswith(candidate + "/") or (candidate + "/").startswith(w + "/")
                for w in taken if w
            ):
                return candidate
        raise DevError(f"no collision-free workspace path for {source}")


def find_git_root(path):
    """Classify the repositories enclosing path.

    Returns (root, reason). root is the directory to import, or None with a
    reason when the choice would be ambiguous.
    """
    chain = []
    cur = path
    while True:
        dotgit = os.path.join(cur, ".git")
        try:
            st = os.lstat(dotgit)
            chain.append((cur, "dir" if stat.S_ISDIR(st.st_mode) else "file"))
        except FileNotFoundError:
            pass
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    if not chain:
        return None, "not inside a Git repository (use `dev init --dir PATH` for a plain directory)"
    # chain[0] is the innermost repository. Climb while the repository is a
    # submodule whose Git directory lives inside an enclosing repository.
    idx = 0
    while idx < len(chain):
        root, kind = chain[idx]
        if kind == "file":
            try:
                with open(os.path.join(root, ".git"), "rb") as f:
                    text = f.read(4096).decode("utf-8", "replace").strip()
            except OSError:
                return None, f"{root}/.git is unreadable"
            if text.startswith("gitdir: "):
                tgt = os.path.realpath(os.path.join(root, text[8:].strip()))
                outer = [c for c in chain[idx + 1:] if tgt.startswith(os.path.join(c[0], ".git") + "/")]
                if outer:
                    idx = chain.index(outer[0])
                    continue
                return root, None  # linked worktree or external gitdir; inventory reports it
        break
    root = chain[idx][0]
    outer = chain[idx + 1:]
    if outer:
        return None, (f"{path} is inside the repository {root}, which is nested in {outer[0][0]}. "
                      f"Choose explicitly: `dev init --root {outer[-1][0]}` (whole tree) or "
                      f"`dev init --root {root}` (nested repository only)")
    return root, None


def reject_root(cfg, root):
    home = cfg.home
    bad = {"/", home, "/home", "/mnt", *cfg.drive_paths, cfg.workspace_root, cfg.build_root}
    if root in bad or (home + "/").startswith(root + "/"):
        raise DevError(f"refusing to import {root}: too broad (home, filesystem root or a drive)")
    for d in cfg.drive_paths:
        if root == d or root.startswith(d + "/"):
            raise DevError(f"refusing to import {root}: it is on {d}, which containers can modify. "
                           "Imports must come from trusted host storage.")
    for p in (cfg.config_dir, cfg.state_dir):
        if root == p or root.startswith(p + "/") or p.startswith(root + "/"):
            raise DevError(f"refusing to import {root}: it overlaps the launcher's own files")
    p = cfg.protected_root
    if root == p or root.startswith(p + "/") or p.startswith(root + "/"):
        raise DevError(f"refusing to import {root}: it overlaps the protected storage root {p}, which "
                       "containers can modify. Imports must come from trusted host storage.")
