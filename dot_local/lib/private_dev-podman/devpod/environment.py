"""Choosing a project's image and mounts at container start.

select() resolves the project's requirements (requirements.py), asks for
approval of pending changes when a session starts at a terminal, and returns
the image to run: the legacy image for legacy projects, otherwise the
environment image for the effective profiles (built if missing and the
policy allows it).

bind_plan() and verify_binds() implement project-scoped mounts
(projects.toml `mounts = "project"`; decisions D6).
"""

import errno
import io
import os
import stat
import sys

from . import images, podman
from . import descriptor as desc
from . import requirements as reqs
from .catalog import load as load_catalog
from .projects import ProjectSettings
from .util import DevError, clean, confirm, info, warn


class Selection:
    def __init__(self, image, req, plan=None):
        self.image = image
        self.req = req
        self.plan = plan

    @property
    def label(self):
        return self.plan.id if self.plan else "legacy"

    @property
    def profiles(self):
        return self.plan.profiles if self.plan else []


def _descriptor_exists(rec):
    try:
        anchor, rel, _ = reqs.descriptor_location(None, rec, "workspace")
        return desc.read_beneath(anchor, rel) is not None
    except (desc.DescriptorError, OSError, DevError):
        return True  # something is there; let the full path report it


def requirements_for(cfg, rec, where="workspace", catalog=None, settings=None):
    """(catalog, settings, Requirements). Falls back to legacy without a
    catalog only when the project could not need one."""
    settings = settings or ProjectSettings(cfg)
    try:
        catalog = catalog or load_catalog(cfg)
    except DevError as e:
        _, entry = settings.entry(rec)
        if not rec.get("environment") and "profiles" not in entry and not _descriptor_exists(rec):
            r = reqs.Requirements()
            r.notes.append(f"profile catalog unavailable ({e}); legacy image")
            return None, settings, r
        raise
    req = reqs.compute(cfg, catalog, settings, rec, where=where)
    if req.errors and req.source == "descriptor":
        # Ceiling violations or unresolvable requests: reject the descriptor.
        override = ("invalid", None, req.errors, req.descriptor_path)
        req = reqs.compute(cfg, catalog, settings, rec, where=where, descriptor_override=override)
    if req.errors:
        raise DevError("; ".join(req.errors))
    return catalog, settings, req


def select(cfg, reg, rec, interactive=False, build=True, quiet=False):
    catalog, settings, req = requirements_for(cfg, rec)
    name = (rec.get("aliases") or [rec["id"]])[0]
    if req.descriptor_state == "invalid":
        warn(f"[{name}] {desc.FILENAME} rejected: " + "; ".join(clean(p) for p in req.descriptor_problems))
    for n in req.notes:
        if not quiet:
            info(f"[{name}] {clean(n)}")
    if req.needs_approval:
        buf = io.StringIO()
        reqs.describe(req, catalog, buf, rec)
        sys.stderr.write(buf.getvalue())
        if interactive and sys.stdin.isatty():
            if confirm(f"Approve these requirements for {name}?", default=False):
                reqs.approve(reg, rec, req)
                catalog, settings, req = requirements_for(cfg, rec, catalog=catalog, settings=settings)
                info(f"[{name}] approved: {', '.join(req.profiles)}")
            else:
                warn(f"[{name}] not approved; starting with: {req.summary()}")
        else:
            warn(f"[{name}] requirement changes need approval at a host terminal "
                 f"(`dev requirements approve {name}`); starting with: {req.summary()}")
    if req.mode == "legacy":
        return Selection(cfg.policy["container"]["image"], req)
    plan = images.Plan(cfg, catalog, req.profiles, req.effective_versions)
    missing = plan.missing()
    if missing:
        if not (build and cfg.policy["environment"]["auto_build"]):
            raise DevError(f"the environment image {plan.tag} ({', '.join(plan.profiles)}) is not built; "
                           f"run `dev image build {name}`")
        info(f"[{name}] building environment {', '.join(plan.profiles)} ({len(missing)} missing step(s))")
        images.ensure(cfg, plan)
    hist = dict(rec.get("images") or {})
    if hist.get("current") != plan.tag:
        if hist.get("current"):
            hist["previous"] = hist["current"]
        hist["current"] = plan.tag
        rec["images"] = hist
        reg.save(rec)
    return Selection(plan.tag, req, plan)


# ---------------------------------------------------------------------------
# Project-scoped mounts
# ---------------------------------------------------------------------------

def dir_identity(path, anchor="/mnt/code"):
    """(st_dev, st_ino) of a directory below anchor, reached without
    following symlinks in any component. Raises DevError otherwise."""
    if not (path == anchor or path.startswith(anchor.rstrip("/") + "/")):
        raise DevError(f"{path} is not below {anchor}")
    parts = [p for p in path[len(anchor.rstrip("/")):].split("/") if p]
    if any(p in (".", "..") for p in parts):
        raise DevError(f"unsafe path {path}")
    fds = [os.open(anchor, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)]
    try:
        for comp in parts:
            try:
                fds.append(os.open(comp, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=fds[-1]))
            except OSError as e:
                if e.errno in (errno.ELOOP, errno.ENOTDIR):
                    raise DevError(f"refusing to mount {path}: {clean(comp)} is a symlink or not a directory") from None
                raise DevError(f"refusing to mount {path}: {e.strerror}") from None
        st = os.fstat(fds[-1])
        if not stat.S_ISDIR(st.st_mode):
            raise DevError(f"{path} is not a directory")
        return st.st_dev, st.st_ino
    finally:
        for fd in reversed(fds):
            os.close(fd)


def bind_plan(cfg, rec, settings=None):
    """(scope, data, [(path, (dev, ino)) or (path, None)]) for the container.
    scope "drives": both drives whole (the default); "project": the checkout
    and build directory, plus /mnt/data when data_drive is set."""
    settings = settings or ProjectSettings(cfg)
    scope, data = settings.mount_scope(rec)
    from .workflow import is_live, storage_root
    if is_live(rec) and scope != "project":
        raise DevError(f"{rec['id']} is a live project, which needs mounts = \"project\" in its projects.toml "
                       "entry; nothing was started")
    if scope == "drives":
        return scope, data, [(d, None) for d in cfg.drive_paths]
    root = storage_root(rec)
    # A live workspace is the original directory, checked from / down.
    binds = [(rec["workspace"], dir_identity(rec["workspace"], "/" if is_live(rec) else root)),
             (rec["build_dir"], dir_identity(rec["build_dir"], root))]
    if data:
        binds.append(("/mnt/data", None))
    for dp in settings.data_paths(rec):
        binds.append((dp, dir_identity(dp, "/mnt/data")))
    return scope, data, binds


def live_git_bind(rec, settings):
    """(path, identity) of a live Git project's .git when host policy keeps it
    read-only inside (live_git = "readonly", the default), else None."""
    from .workflow import is_live
    if not is_live(rec) or rec.get("kind") == "plain" or settings.live_git(rec) != "readonly":
        return None
    path = os.path.join(rec["workspace"], ".git")
    return path, dir_identity(path, "/")


def verify_binds(pid, binds, readonly=()):
    """After start: each checked bind inside the container must be the very
    directory checked on the host, and each path in readonly a read-only
    mount. Returns a list of problems."""
    checked = [(p, ident) for p, ident in binds if ident]
    if not checked:
        return []
    script = "for p in \"$@\"; do stat -L -c '%d %i' -- \"$p\" 2>/dev/null || echo missing; done"
    p = podman.exec_capture(pid, ["/bin/sh", "-c", script, "sh", *[c[0] for c in checked]], timeout=30)
    lines = (p.stdout or b"").decode(errors="replace").split("\n")
    problems = []
    for i, (path, (dev, ino)) in enumerate(checked):
        got = lines[i].strip() if i < len(lines) else "missing"
        if got != f"{dev} {ino}":
            problems.append(f"{path}: container sees {got!r}, host checked {dev} {ino}")
    p2 = podman.exec_capture(pid, ["/bin/sh", "-c", "grep -E ' /mnt/(code|data)( |/)' /proc/self/mountinfo | awk '{print $5}'"],
                             timeout=30)
    want = {c for c, _ in binds}
    for m in (p2.stdout or b"").decode(errors="replace").split():
        if m not in want:
            problems.append(f"unexpected mount {m}")
    for path in readonly:
        p3 = podman.exec_capture(pid, ["/bin/sh", "-c", "awk -v p=\"$1\" '$5 == p {print $6}' /proc/self/mountinfo",
                                       "sh", path], timeout=30)
        opts = (p3.stdout or b"").decode(errors="replace").split()
        if not opts or opts[-1].split(",")[0] != "ro":
            problems.append(f"{path}: not mounted read-only ({' '.join(opts) or 'no mount'})")
    return problems
