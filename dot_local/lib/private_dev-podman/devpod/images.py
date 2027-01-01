"""Profile environment images: identity, locked builds, inspection, lifecycle.

An environment is built as a chain: the catalog's pinned Debian image, one
layer image per profile in catalog order, then the launcher overlay. Every
image is tagged by a content identity (see identities in Plan), so the same
requirements always select the same image, related environments share their
common prefix, and nothing is rebuilt unless one of its inputs changed.

Builds run only trusted definitions from ~/.config/dev-podman (profiles/,
builders/, image/) and a filtered copy of ~/.config/nvim; no project content
is ever part of a build context. Each identity is built under its own lock,
into a temporary tag, and published (tagged) only when the build succeeded;
a failed or interrupted build leaves every existing image as it was.
"""

import hashlib
import json
import os
import re
import secrets
import shutil
import stat
import subprocess
import sys
import time

from . import podman
from .catalog import tree_digest
from .config import PODMAN, sanitized_env
from .util import DevError, FileLock, atomic_write, clean, human_bytes, info, is_locked, warn

FORMAT = "devpod-image/1"
SECRETISH = re.compile(r"^(\.env(\..*)?|.*\.(pem|key|p12|pfx|kdbx)|id_(rsa|dsa|ecdsa|ed25519).*|\.netrc|credentials.*)$")
TAG_ID_RE = re.compile(r"^[0-9a-f]{16}$")


def _h(*parts):
    return hashlib.sha256("\n".join(str(p) for p in parts).encode()).hexdigest()[:16]


_ARCH = {}


def host_arch():
    if "a" not in _ARCH:
        p = podman.podman(["info", "--format", "{{.Host.Arch}}"], check=False)
        _ARCH["a"] = (p.stdout or b"").decode().strip() or "unknown"
    return _ARCH["a"]


def repos(cfg):
    prefix = cfg.policy["environment"]["repository"]
    if not re.match(r"^[a-z0-9][a-z0-9./_-]{0,100}$", prefix):
        raise DevError(f"invalid environment.repository {prefix!r}")
    return {k: f"{prefix}-{k}" for k in ("env", "layer", "builder", "build")}


# ---------------------------------------------------------------------------
# Neovim configuration copy (the editor's build input)
# ---------------------------------------------------------------------------

def _nvim_ignore(_dir, names):
    return {n for n in names if n in (".git", "__pycache__") or SECRETISH.match(n)}


def copy_nvim_config(cfg, dst):
    if os.path.isdir(cfg.nvim_config_dir):
        shutil.copytree(cfg.nvim_config_dir, dst, symlinks=True, ignore=_nvim_ignore)
    else:
        os.makedirs(dst)
        warn(f"{cfg.nvim_config_dir} not found; the image gets an empty Neovim configuration")
    digest = tree_digest(dst)
    atomic_write(os.path.join(dst, ".dev-podman-stamp"), digest + "\n", 0o644)
    return digest


def nvim_digest(cfg):
    """Digest of what copy_nvim_config would copy (without copying)."""
    if not os.path.isdir(cfg.nvim_config_dir):
        return "none"
    h = hashlib.sha256()
    for dirpath, dirnames, files in os.walk(cfg.nvim_config_dir):
        skip = _nvim_ignore(dirpath, dirnames + files)
        dirnames[:] = sorted(d for d in dirnames if d not in skip)
        for f in sorted(x for x in files if x not in skip):
            p = os.path.join(dirpath, f)
            rel = os.path.relpath(p, cfg.nvim_config_dir)
            st = os.lstat(p)
            if stat.S_ISLNK(st.st_mode):
                h.update(b"L\0" + rel.encode() + b"\0" + os.readlink(p).encode() + b"\0")
            elif stat.S_ISREG(st.st_mode):
                with open(p, "rb") as fh:
                    h.update(b"F\0" + rel.encode() + b"\0" + str(st.st_mode & 0o111 != 0).encode() + b"\0"
                             + hashlib.sha256(fh.read()).digest())
    return h.hexdigest()


# ---------------------------------------------------------------------------
# Shell configuration copy (zsh and prompt; every environment gets it)
# ---------------------------------------------------------------------------

# Paths relative to $HOME. In the zsh directory ($ZDOTDIR) only the startup
# files named below are copied, never other top-level files (history and its
# backups, completion dumps); its subdirectories (completions, themes, the
# built Zim modules) are copied without per-machine state, so the container
# needs no download to start a shell. Zim's generated init.zsh uses ${HOME}.
SHELL_FILES = (".zshenv", ".config/starship.toml")
ZSH_DIR = ".config/zsh"
ZSH_STARTUP = (".zshenv", ".zprofile", ".zshrc", ".zlogin", ".zlogout", ".zimrc")
_SHELL_STATE = re.compile(r"^(\..*hist.*|.*_history.*|\.zcompdump.*|\.zcompcache|.*\.zwc|.*\.old|\.zsh_sessions|\.latest_version)$",
                          re.IGNORECASE)


def _shell_ignore(_dir, names):
    return {n for n in names if n in (".git", "__pycache__") or SECRETISH.match(n) or _SHELL_STATE.match(n)}


def copy_shell_config(cfg, dst):
    """Copy the host's deployed zsh configuration into dst (laid out as $HOME).
    Only regular files, and symlinks inside subdirectories; a missing file is skipped."""
    os.makedirs(dst)
    files = list(SHELL_FILES) + [os.path.join(ZSH_DIR, n) for n in ZSH_STARTUP]
    zdir = os.path.join(cfg.home_dir, ZSH_DIR)
    dirs = [] if os.path.islink(zdir) or not os.path.isdir(zdir) else sorted(
        os.path.join(ZSH_DIR, n) for n in os.listdir(zdir)
        if not _shell_ignore(zdir, [n]) and os.path.isdir(os.path.join(zdir, n))
        and not os.path.islink(os.path.join(zdir, n)))
    for rel in files:
        src = os.path.join(cfg.home_dir, rel)
        if os.path.isfile(src) and not os.path.islink(src):
            os.makedirs(os.path.dirname(os.path.join(dst, rel)), exist_ok=True)
            shutil.copy2(src, os.path.join(dst, rel))
    for rel in dirs:
        shutil.copytree(os.path.join(cfg.home_dir, rel), os.path.join(dst, rel), symlinks=True,
                        ignore=_shell_ignore)
    digest = tree_digest(dst)
    atomic_write(os.path.join(dst, ".dev-podman-stamp"), digest + "\n", 0o644)
    return digest


def shell_digest(cfg):
    """Digest of what copy_shell_config would copy."""
    import tempfile
    with tempfile.TemporaryDirectory() as t:
        return copy_shell_config(cfg, os.path.join(t, "s"))


# ---------------------------------------------------------------------------
# Plans and identities
# ---------------------------------------------------------------------------

class Step:
    def __init__(self, kind, name, ident, tag, parent_tag=None, parent_id=None):
        self.kind = kind          # "builder" | "layer" | "env"
        self.name = name
        self.id = ident
        self.tag = tag
        self.parent_tag = parent_tag
        self.parent_id = parent_id


class Plan:
    """Everything needed to build or find one environment image."""

    def __init__(self, cfg, catalog, profiles, versions=None, nvim=None, shell=None):
        self.cfg = cfg
        self.catalog = catalog
        self.profiles = list(profiles)
        if self.profiles != [n for n in catalog.order if n in self.profiles] or "base" not in self.profiles:
            raise DevError("internal: a plan needs resolved profiles in catalog order")
        self.versions = {n: catalog.variant_value(n, (versions or {}).get(n))
                         for n in self.profiles if catalog.profiles[n].variant}
        self.editor = "editor" in self.profiles
        r = repos(cfg)
        arch = host_arch()
        if catalog.architectures and arch not in catalog.architectures:
            raise DevError(f"this host's architecture ({arch}) is not supported by the catalog "
                           f"({', '.join(catalog.architectures)})")
        needed = sorted({b for n in self.profiles for b in catalog.profiles[n].builders})
        self.builders = {}
        for b in needed:
            bid = _h(FORMAT, arch, "builder", b, catalog.debian_image, catalog.builder_digest(b))
            self.builders[b] = Step("builder", b, bid, f"{r['builder']}:{bid}")
        self.layers = []
        parent_tag, parent_id = catalog.debian_image, _h(FORMAT, "debian", catalog.debian_image)
        for n in self.profiles:
            p = catalog.profiles[n]
            lid = _h(FORMAT, arch, "layer", parent_id, n, catalog.profile_digest(n),
                     ",".join(f"{b}={self.builders[b].id}" for b in sorted(p.builders)),
                     self.versions.get(n, ""))
            self.layers.append(Step("layer", n, lid, f"{r['layer']}:{lid}", parent_tag, parent_id))
            parent_tag, parent_id = self.layers[-1].tag, lid
        self.nvim_digest = (nvim if nvim is not None else nvim_digest(cfg)) if self.editor else "none"
        self.shell_digest = shell if shell is not None else shell_digest(cfg)
        self.environment_json = json.dumps({
            "format": FORMAT, "profiles": self.profiles, "versions": self.versions,
            "layers": {s.name: s.id for s in self.layers},
        }, indent=2, sort_keys=True) + "\n"
        overlay = tree_digest(os.path.join(cfg.image_dir, "dev-podman"))
        with open(os.path.join(cfg.image_dir, "overlay.Containerfile"), "rb") as f:
            overlay += hashlib.sha256(f.read()).hexdigest()
        eid = _h(FORMAT, "env", parent_id, overlay, self.nvim_digest, self.shell_digest, self.environment_json, self.versions_script())
        self.env = Step("env", "+".join(self.profiles), eid, f"{r['env']}:{eid}", parent_tag, parent_id)

    @property
    def id(self):
        return self.env.id

    @property
    def tag(self):
        return self.env.tag

    def steps(self):
        return [*self.builders.values(), *self.layers, self.env]

    def versions_script(self):
        lines = ["# Generated by the launcher from the profiles' [versions] tables.",
                 'devpod_v() { printf \'%s=%s\\n\' "$1" "$(sh -c "$2" 2>/dev/null | tr \'\\n\' \' \' | sed \'s/ *$//\')"; }']
        lines.append(f"printf 'profiles=%s\\n' '{','.join(self.profiles)}'")
        for n in self.profiles:
            for k, cmd in self.catalog.profiles[n].versions.items():
                lines.append(f"devpod_v {k} '" + cmd.replace("'", "'\\''") + "'")
        return "\n".join(lines) + "\n"

    def missing(self):
        """Steps whose image is not present (in build order)."""
        return [s for s in self.steps() if not present(s)]


def present(step):
    rec = podman.inspect("image", step.tag)
    return bool(rec) and ((rec.get("Config") or {}).get("Labels") or {}).get("devpod.id") == step.id


# ---------------------------------------------------------------------------
# Building
# ---------------------------------------------------------------------------

def _labels(step, plan):
    chain = [s.name for s in plan.layers[:plan.layers.index(step) + 1]] if step.kind == "layer" else plan.profiles
    labels = {"devpod.format": FORMAT, "devpod.kind": step.kind, "devpod.id": step.id,
              "devpod.profile": step.name if step.kind != "env" else "",
              "devpod.chain": ",".join(chain) if step.kind != "builder" else "",
              "devpod.parent": step.parent_id or ""}
    if step.kind == "env":
        labels["devpod.versions"] = ",".join(f"{k}={v}" for k, v in sorted(plan.versions.items()))
        labels["devpod.nvim"] = plan.nvim_digest[:16]
    return labels


def _context(cfg, step, plan, ctx):
    """Fill ctx (an empty private directory) and return the Containerfile path."""
    cat = plan.catalog
    if step.kind == "builder":
        shutil.copytree(os.path.join(cat.builders_root, step.name), os.path.join(ctx, "c"), symlinks=False)
        return os.path.join(ctx, "c"), {"DEVPOD_DEBIAN": cat.debian_image}
    if step.kind == "layer":
        p = cat.profiles[step.name]
        shutil.copytree(p.path, os.path.join(ctx, "c"), symlinks=False)
        args = {"DEVPOD_PARENT": step.parent_tag, "DEVPOD_DEBIAN": cat.debian_image}
        for b in p.builders:
            args[f"DEVPOD_BUILDER_{b.upper().replace('-', '_')}"] = plan.builders[b].tag
        if p.variant:
            args[p.variant["arg"]] = plan.versions[step.name]
        return os.path.join(ctx, "c"), args
    c = os.path.join(ctx, "c")
    os.makedirs(c)
    shutil.copytree(os.path.join(cfg.image_dir, "dev-podman"), os.path.join(c, "dev-podman"), symlinks=False)
    shutil.copy(os.path.join(cfg.image_dir, "overlay.Containerfile"), os.path.join(c, "Containerfile"))
    if plan.editor:
        digest = copy_nvim_config(cfg, os.path.join(c, "nvim-config"))
        if digest != plan.nvim_digest:
            raise DevError("~/.config/nvim changed while the image was being prepared; retry")
    else:
        os.makedirs(os.path.join(c, "nvim-config"))
    if plan.shell_digest == "none":
        os.makedirs(os.path.join(c, "shell-config"))
    else:
        if copy_shell_config(cfg, os.path.join(c, "shell-config")) != plan.shell_digest:
            raise DevError("the shell configuration changed while the image was being prepared; retry")
    os.makedirs(os.path.join(c, "environment"))
    atomic_write(os.path.join(c, "environment", "environment.json"), plan.environment_json, 0o644)
    atomic_write(os.path.join(c, "environment", "versions.sh"), plan.versions_script(), 0o644)
    return c, {"DEVPOD_PARENT": step.parent_tag}


def _log_path(cfg, step):
    d = os.path.join(cfg.state_dir, "builds")
    os.makedirs(d, mode=0o700, exist_ok=True)
    return os.path.join(d, f"{step.kind}-{step.name.replace('+', '_')[:60]}-{step.id}.log")


def build_step(cfg, plan, step, no_cache=False, stream=False):
    """Build one step under its lock unless it is already present."""
    os.makedirs(cfg.locks_dir, mode=0o700, exist_ok=True)
    r = repos(cfg)
    with FileLock(os.path.join(cfg.locks_dir, f"image-{step.id}.lock")):
        if present(step) and not no_cache:
            return False
        os.makedirs(cfg.build_ctx_dir, mode=0o700, exist_ok=True)
        ctx = os.path.join(cfg.build_ctx_dir, f"{step.id}-{os.getpid()}-{secrets.token_hex(3)}")
        os.mkdir(ctx, 0o700)
        tmp = f"{r['build']}:{step.id}-{os.getpid()}-{secrets.token_hex(3)}"
        log = _log_path(cfg, step)
        t0 = time.monotonic()
        try:
            context, args = _context(cfg, step, plan, ctx)
            argv = [PODMAN, "build", "--layers", "--pull=missing", "-f", os.path.join(context, "Containerfile"),
                    "-t", tmp]
            if no_cache:
                argv.append("--no-cache")
            for k, v in sorted(args.items()):
                argv += ["--build-arg", f"{k}={v}"]
            for k, v in sorted(_labels(step, plan).items()):
                argv += ["--label", f"{k}={v}"]
            argv.append(context)
            info(f"building {step.kind} {step.name} ({step.id}); log: {log}")
            with open(log, "wb") as lf:
                lf.write((" ".join(argv) + "\n").encode())
                lf.flush()
                if stream:
                    p = subprocess.Popen(argv, env=sanitized_env(), stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                    for line in p.stdout:
                        lf.write(line)
                        sys.stderr.write(clean(line.decode(errors="replace")))
                    rc = p.wait()
                else:
                    rc = subprocess.call(argv, env=sanitized_env(), stdout=lf, stderr=subprocess.STDOUT)
            if rc != 0:
                tail = open(log, "rb").read()[-2500:].decode(errors="replace")
                raise DevError(f"build of {step.kind} {step.name} failed (exit {rc}); existing images are unchanged.\n"
                               f"Last lines of {log}:\n{clean(tail)}")
            rec = podman.inspect("image", tmp)
            if not rec or ((rec.get("Config") or {}).get("Labels") or {}).get("devpod.id") != step.id:
                raise DevError(f"build of {step.name} produced no image with the expected label")
            podman.podman(["tag", tmp, step.tag])
            info(f"built {step.tag} in {time.monotonic() - t0:.0f}s")
            return True
        finally:
            # Only the temporary name: `podman untag IMAGE` without a name
            # would remove every tag, including the one just published.
            if podman.exists("image", tmp):
                podman.podman(["untag", tmp, tmp], check=False)
            shutil.rmtree(ctx, ignore_errors=True)


def ensure(cfg, plan, no_cache=False, stream=False):
    """Build whatever the plan is missing, in order. Returns the env tag."""
    todo = plan.steps() if no_cache else plan.missing()
    for i, step in enumerate(todo, 1):
        if len(todo) > 1:
            info(f"step {i}/{len(todo)}")
        build_step(cfg, plan, step, no_cache=no_cache, stream=stream)
    return plan.tag


# ---------------------------------------------------------------------------
# Helper image
# ---------------------------------------------------------------------------

def helper_image(cfg, catalog=None, build=True, current=False):
    """The smallest environment (base + overlay) for the isolated helper.

    Uses it if present; builds it if only the overlay step is missing (seconds);
    otherwise falls back to the legacy image if present; else builds it.
    current=True never falls back: operations that need this launcher's
    helper features (imports with an import policy) build it instead."""
    legacy = cfg.policy["container"]["image"]
    try:
        from .catalog import load
        catalog = catalog or load(cfg)
        plan = Plan(cfg, catalog, ["base"], nvim="none", shell="none")
    except DevError as e:
        if podman.exists("image", legacy):
            return legacy
        raise DevError(f"no helper image: {e}") from e
    missing = plan.missing()
    if not missing:
        return plan.tag
    if build and [s.kind for s in missing] == ["env"]:
        ensure(cfg, plan)
        return plan.tag
    if podman.exists("image", legacy) and not current:
        return legacy
    if not build:
        raise DevError("the helper image is not built yet")
    info("building the base environment for the isolated helper (first use)")
    ensure(cfg, plan)
    return plan.tag


# ---------------------------------------------------------------------------
# Inspection and lifecycle
# ---------------------------------------------------------------------------

def owned_images(cfg):
    """[{id, tags, kind, devpod id, chain, created, size, labels}] of the
    launcher's own repositories (env, layer, builder, build)."""
    r = repos(cfg)
    prefixes = tuple(v + ":" for v in r.values())
    p = podman.podman(["images", "--format", "json"], check=False)
    out = []
    for im in json.loads(p.stdout or b"[]"):
        names = [n for n in (im.get("Names") or []) if n.startswith(prefixes)]
        if not names:
            continue
        labels = im.get("Labels") or {}
        out.append({"id": im["Id"], "tags": names, "kind": labels.get("devpod.kind", "?"),
                    "devpod_id": labels.get("devpod.id"), "chain": labels.get("devpod.chain", ""),
                    "parent": labels.get("devpod.parent", ""), "created": im.get("Created"),
                    "size": im.get("Size", 0), "labels": labels})
    return out


def container_image_ids():
    p = podman.podman(["ps", "-a", "--format", "json"], check=False)
    return {c.get("ImageID") for c in json.loads(p.stdout or b"[]")}


def df_usage():
    """{short image id: (size, shared, unique)} in bytes, from `podman system df -v`."""
    p = podman.podman(["system", "df", "-v"], check=False, timeout=900)
    units = {"B": 1, "kB": 1000, "KB": 1000, "MB": 1000 ** 2, "GB": 1000 ** 3, "TB": 1000 ** 4}

    def num(t):
        m = re.match(r"^([0-9.]+)([A-Za-z]+)$", t)
        return int(float(m.group(1)) * units.get(m.group(2), 1)) if m else 0

    out, section = {}, None
    for line in (p.stdout or b"").decode(errors="replace").splitlines():
        if line.startswith("Images space usage"):
            section = "images"
            continue
        if line.startswith("Containers space usage"):
            section = None
        if section != "images" or not line.strip() or line.startswith("REPOSITORY"):
            continue
        t = line.split()
        if len(t) >= 8 and re.match(r"^[0-9a-f]{12}$", t[2]):
            out[t[2]] = (num(t[-4]), num(t[-3]), num(t[-2]))
    return out


def keep_set(cfg, current_tags, previous_tags):
    """Image IDs and devpod ids to keep: see prune()."""
    images = owned_images(cfg)
    by_devpod = {i["devpod_id"]: i for i in images if i["devpod_id"]}
    in_use = container_image_ids()
    keep = set()
    reasons = {}

    def mark(im, why):
        if im["id"] not in keep:
            keep.add(im["id"])
            reasons[im["id"]] = why
            parent = by_devpod.get(im["parent"])
            if parent:
                mark(parent, f"parent of {im['tags'][0]}")

    for im in images:
        tags = set(im["tags"])
        if im["id"] in in_use:
            mark(im, "used by a container")
        elif any(t.split(":", 1)[1].startswith("recovery-") for t in tags):
            mark(im, "recovery tag")
        elif tags & set(current_tags):
            mark(im, "current image of a project: " + ", ".join(sorted(current_tags[t] for t in tags & set(current_tags))))
        elif tags & set(previous_tags):
            mark(im, "previous image of a project (rollback): "
                 + ", ".join(sorted(previous_tags[t] for t in tags & set(previous_tags))))
    return images, keep, reasons


def prune_candidates(cfg, current_tags, previous_tags, current_builders, current_layers):
    """(remove, keep) lists. Kept: images used by any container, recovery
    tags, current and previous project images and their parent layers,
    builders and layers of the current catalog's plans for registered
    projects. Temporary build tags are removed when no build holds their
    lock. Nothing outside the launcher's repositories is considered."""
    images, keep, reasons = keep_set(cfg, current_tags, previous_tags)
    build_repo = repos(cfg)["build"] + ":"
    stale = []
    for im in images:
        for t in im["tags"]:
            if t.startswith(build_repo) and len(im["tags"]) > 1:
                ident = t.split(":", 1)[1].split("-", 1)[0]
                if not is_locked(os.path.join(cfg.locks_dir, f"image-{ident}.lock")):
                    stale.append(t)
    remove, kept = [], []
    for im in images:
        if im["id"] in keep:
            kept.append((im, reasons[im["id"]]))
            continue
        if im["kind"] == "builder" and im["devpod_id"] in current_builders:
            kept.append((im, "builder of a current plan"))
            continue
        if im["kind"] == "layer" and im["devpod_id"] in current_layers:
            kept.append((im, "layer of a current plan"))
            continue
        build_tags = [t for t in im["tags"] if t.startswith(repos(cfg)["build"] + ":")]
        if build_tags and len(build_tags) == len(im["tags"]):
            ident = build_tags[0].split(":", 1)[1].split("-", 1)[0]
            if is_locked(os.path.join(cfg.locks_dir, f"image-{ident}.lock")):
                kept.append((im, "build in progress"))
                continue
        remove.append(im)
    return remove, kept, stale


def _all_images():
    p = podman.podman(["images", "-a", "--format", "json"], check=False)
    out = {}
    for im in json.loads(p.stdout or b"[]"):
        out[im["Id"]] = {"parent": im.get("ParentId") or "", "names": im.get("Names") or [],
                         "containers": int(im.get("Containers") or 0)}
    return out


def remove_images(images):
    """Remove the launcher's tags from the given images, then delete the
    images that are left untagged and unused, together with the untagged
    build-cache images connected to them (their own intermediate steps). Only
    images without any tag, container or child are deleted, leaf first, so
    anything another image still needs stays. Returns (removed ids, failed tags)."""
    failed = []
    for im in images:
        for t in im["tags"]:
            if podman.podman(["untag", im["id"], t], check=False).returncode != 0:
                failed.append(t)
    in_use = container_image_ids()
    allim = _all_images()
    children = {}
    for iid, rec in allim.items():
        children.setdefault(rec["parent"], set()).add(iid)
    dangling = {iid for iid, rec in allim.items() if not rec["names"] and iid not in in_use and not rec["containers"]}
    # Only straight ancestors and descendants of the pruned images, never up
    # and then down: an ancestor can be a cache step shared with another
    # image's build (the legacy image, for example), whose other children are
    # not ours. Leaf-first deletion below also keeps any image with children.
    family = set()
    for im in images:
        iid = im["id"]
        while iid in dangling and iid not in family:
            family.add(iid)
            iid = allim[iid]["parent"]
        todo = list(children.get(im["id"], ()))
        while todo:
            c = todo.pop()
            if c in dangling and c not in family:
                family.add(c)
                todo.extend(children.get(c, ()))
    removed = set()
    changed = True
    while changed:
        changed = False
        for iid in sorted(family - removed):
            if children.get(iid, set()) - removed:
                continue
            if podman.podman(["rmi", iid], check=False).returncode == 0:
                removed.add(iid)
                changed = True
            else:
                family.discard(iid)
    return removed, failed


def describe_size(n):
    return human_bytes(n) if n else "-"
