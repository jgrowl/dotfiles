"""Seeding, checkpoints, review and restore.

All Git and file operations on source trees run in the isolated helper
container. The host only verifies drives, chooses paths, and validates and
stores what the helper returns.
"""

import difflib
import hashlib
import json
import os
import shutil
import stat
import sys
import time

from . import podman
from .drives import require_drives
from .registry import project_id, reject_root
from .store import Store, compare, normalized
from .util import DevError, alert, clean, confirm, human_bytes, info, warn

RO = "ro,bind,private,nosuid,nodev,noexec"
RW = "rw,bind,private,nosuid,nodev"
UNSAFE_MOUNT_CHARS = set(":,\n\x00")


def _mountable(path):
    if UNSAFE_MOUNT_CHARS & set(path):
        raise DevError(f"path {clean(path)!r} contains characters Podman cannot mount (':' or ',')")
    return path


def storage_root(rec):
    """The directory holding the project's checkout and build dir: /mnt/code,
    or the protected root recorded at init (storage = "protected")."""
    return rec.get("storage_root") or "/mnt/code"


def is_live(rec):
    """A live project's workspace is its original directory (workspace = "live",
    fixed at init): nothing is copied, checkpointed, reviewed or restored."""
    return bool(rec.get("live"))


def require_copy(rec, what):
    if is_live(rec):
        raise DevError(f"{what} needs an independent checkout; {rec['id']} is a live project: it works in the "
                       f"original {rec['source']} directly, whose own Git history is the record")


def _code_rel(cfg, path, root="/mnt/code"):
    if not path.startswith(root + "/"):
        raise DevError(f"{path} is not on {root}")
    return path[len(root) + 1:]


def require_storage(cfg, rec):
    """Verify the project's storage root before the helper mounts it."""
    root = storage_root(rec)
    if root == "/mnt/code":
        return root
    if root != cfg.protected_root:
        raise DevError(f"{rec['id']} is stored under {root}, which is not the policy's storage.protected_root "
                       f"({cfg.protected_root}); refusing to use it")
    problems = cfg.check_protected_root({s.dev for s in require_drives(cfg)})
    if problems:
        raise DevError("protected storage: " + "; ".join(problems))
    return root


def import_opts(cfg, rec):
    """Options for inventories of the original (import and reinit): host policy
    import_untracked = false leaves untracked files out."""
    from .projects import ProjectSettings
    _, entry = ProjectSettings(cfg).entry(rec)
    return {"skip_untracked": True} if entry.get("import_untracked") is False else {}


def check_import_policy(cfg, manifest, opts):
    """Refuse an inventory that contains files the policy excluded (for
    example from a helper image that predates the option)."""
    if not opts.get("skip_untracked"):
        return
    keep = set(cfg.policy["storage"]["keep_ignored_names"])
    bad = []
    for r in manifest["repos"]:
        if r["kind"] != "git":
            continue
        tracked = {e[3] for e in r["index"]}
        for e in r["files"]:
            if e[0] not in tracked and os.path.basename(e[0]) not in keep:
                bad.append(f"{r['path']}/{e[0]}" if r["path"] else e[0])
    if bad:
        raise DevError("the import contains untracked files although import_untracked = false "
                       f"({', '.join(clean(b) for b in bad[:5])}); the helper image may be outdated. Nothing was created.")


def export_opts(cfg, **kw):
    s = cfg.policy["storage"]
    opts = {
        "exclude_prefixes": s["exclude_prefixes"],
        "keep_ignored_names": s["keep_ignored_names"],
        "max_untracked_bytes": int(s["max_untracked_file_mib"]) << 20,
        "drives": cfg.drive_paths,
    }
    opts.update(kw)
    return opts


def run_export(cfg, store, mounts, args, opts):
    """Run the helper's export and ingest its stream into the store."""
    store.ensure()
    limit = int(cfg.policy["storage"]["max_export_gib"]) << 30
    p = podman.helper_popen(cfg, mounts, ["export", *args], name_hint="export")
    try:
        p.stdin.write(json.dumps(opts).encode())
        p.stdin.close()
        res = store.ingest(p.stdout, limit, int(cfg.policy["storage"]["min_backup_free_gib"]) << 30)
    except BaseException:
        p.kill()
        p.wait()
        err = p.stderr.read().decode(errors="replace").strip()
        if err:
            warn(f"helper: {clean(err[-600:])}")
        raise
    err = p.stderr.read().decode(errors="replace").strip()
    if p.wait() != 0:
        raise DevError(f"isolated helper failed: {clean(err[-800:])}")
    return res


def check_backup_space(cfg):
    st = os.statvfs(cfg.backups_dir)
    free = st.f_bavail * st.f_frsize
    need = int(cfg.policy["storage"]["min_backup_free_gib"]) << 30
    if free < need:
        raise DevError(f"only {human_bytes(free)} free for backups in {cfg.backups_dir} "
                       f"(min_backup_free_gib = {cfg.policy['storage']['min_backup_free_gib']})")
    return free


# ---------------------------------------------------------------------------
# Inventory report
# ---------------------------------------------------------------------------

def print_inventory(m, out=sys.stderr):
    repos = m["repos"]
    git_repos = [r for r in repos if r["kind"] == "git"]
    files = sum(len(r["files"]) for r in repos)
    size = sum(e[4] for r in repos for e in r["files"] if e[1] == "f")
    print(f"  repositories: {len(git_repos)} Git" + (f", {len(repos) - len(git_repos)} plain" if len(repos) != len(git_repos) else ""), file=out)
    for r in git_repos:
        h = r["head"]
        where = h.get("ref", "").removeprefix("refs/heads/") if h["type"] != "detached" else "detached HEAD"
        dirty = sum(1 for e in r["index"] if r.get("staged_blobs", {}).get(e[1]))
        extra = f", {dirty} staged" if dirty else ""
        print(f"    {clean(r['path'] or '.')}: {clean(where)} {(h.get('oid') or 'unborn')[:12]}, "
              f"{len(r['refs'])} refs{extra}", file=out)
    print(f"  working files: {files} ({human_bytes(size)})", file=out)
    links = m.get("extra_links", [])
    if links:
        keep = sum(1 for e in links if e[2] == "keep")
        remap = [e for e in links if e[2] == "remap"]
        print(f"  preserved symlinks into the drives: {keep}; build links redirected to the build dir: {len(remap)}", file=out)
    for key, title in (("unsupported", "UNSUPPORTED repository states"), ("missing_deps", "path dependencies outside the project (not visible in the container)"),
                       ("warnings", "warnings")):
        items = m.get(key) or []
        if items:
            print(f"  {title}:", file=out)
            for e in items[:40]:
                print(f"    - {clean(' : '.join(e) if isinstance(e, list) else e)}", file=out)
            if len(items) > 40:
                print(f"    ... {len(items) - 40} more", file=out)
    exc = m.get("excluded") or []
    if exc:
        print(f"  excluded ({len(exc)}):", file=out)
        for p, why in exc[:60]:
            print(f"    - {clean(p)}: {clean(why)}", file=out)
        if len(exc) > 60:
            print(f"    ... {len(exc) - 60} more (see the baseline manifest)", file=out)


# ---------------------------------------------------------------------------
# Initialization (first launch)
# ---------------------------------------------------------------------------

def git_fingerprint(source, manifest):
    """Stat-based fingerprint of the original's Git metadata (host, trusted)."""
    h = hashlib.sha256()
    for r in manifest["repos"]:
        if r["kind"] != "git":
            continue
        top = os.path.join(source, r["path"]) if r["path"] else source
        dotgit = os.path.join(top, ".git")
        gitdir = dotgit
        try:
            if os.path.isfile(dotgit):
                with open(dotgit, encoding="utf-8", errors="replace") as f:
                    gitdir = os.path.normpath(os.path.join(top, f.read(4096).strip()[8:]))
        except OSError:
            continue
        for name in ("HEAD", "index", "packed-refs"):
            try:
                st = os.stat(os.path.join(gitdir, name))
                h.update(f"{r['path']}:{name}:{st.st_mtime_ns}:{st.st_size};".encode())
            except OSError:
                pass
        newest = 0
        for dirpath, _, files in os.walk(os.path.join(gitdir, "refs")):
            for fn in files:
                try:
                    newest = max(newest, os.lstat(os.path.join(dirpath, fn)).st_mtime_ns)
                except OSError:
                    pass
        h.update(f"{r['path']}:refs:{newest};".encode())
    return h.hexdigest()


def init_project(cfg, reg, root, plain=False, alias=None, yes=False, force=False):
    source = os.path.realpath(root)
    if not os.path.isdir(source):
        raise DevError(f"{source} is not a directory")
    reject_root(cfg, source)
    _mountable(source)
    pid = project_id(source)
    if reg.get(pid) and reg.get(pid).get("state") == "ready":
        return reg.get(pid)
    for other in reg.all():
        o = other["source"]
        if other["id"] != pid and (source.startswith(o + "/") or o.startswith(source + "/")):
            raise DevError(f"{source} overlaps the registered project {other['id']} ({o}); "
                           f"use `dev {(other.get('aliases') or [other['id']])[0]}` instead")
    require_drives(cfg)
    from .projects import ProjectSettings
    probe_rec = {"id": pid, "aliases": [alias] if alias else []}
    settings = ProjectSettings(cfg)
    protected = settings.storage(probe_rec) == "protected"
    if settings.workspace(probe_rec) == "live":
        return _init_live(cfg, reg, source, pid, plain, alias, protected, settings.live_git(probe_rec), yes)
    with reg.project_lock(pid):
        existing = reg.get(pid)
        if existing and existing.get("state") == "ready":
            return existing
        with reg.lock():
            if existing:
                workspace, build_dir, sroot = existing["workspace"], existing["build_dir"], storage_root(existing)
            elif protected:
                sroot = cfg.protected_root
                workspace = reg.workspace_for(source, pid, under=f"{sroot}/workspaces")
                build_dir = f"{sroot}/build/{pid}"
            else:
                sroot, workspace, build_dir = "/mnt/code", reg.workspace_for(source, pid), f"{cfg.build_root}/{pid}"
            rec = existing or {
                "id": pid, "aliases": [], "source": source, "kind": "plain" if plain else "git",
                "workspace": workspace, "build_dir": build_dir,
                "created": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "state": "initializing", "ports": [],
            }
            if sroot != "/mnt/code":
                rec["storage_root"] = sroot
            if alias:
                other = reg.by_alias(alias)
                if other and other["id"] != pid:
                    raise DevError(f"alias {alias!r} already belongs to {other['id']}")
                if alias not in rec["aliases"]:
                    rec["aliases"].append(alias)
            reg.save(rec)
        root = require_storage(cfg, rec)
        ws_rel = _code_rel(cfg, workspace, root)
        code_mount = [(root, root, RW)]
        probe = podman.helper_json(cfg, code_mount, ["probe", "--root", root, "--path", ws_rel])
        if probe.get("exists"):
            raise DevError(
                f"{workspace} already exists ({clean(probe.get('type'))}"
                + (f", marked for {clean(probe['marker'])}" if probe.get("marker") else "")
                + "). Refusing to overwrite an existing directory. If it is left over from an interrupted "
                  "initialization, inspect it and move it away, then retry.")
        store = Store(cfg, pid)
        store.ensure()
        check_backup_space(cfg)
        info(f"inventory of {source} (isolated helper, no network) ...")
        iopts = import_opts(cfg, rec)
        if iopts:
            podman.helper_image(cfg, current=True)  # the import policy needs this launcher's helper
        res = run_export(cfg, store, [(source, "/src", RO)], ["--src", "/src"],
                         export_opts(cfg, inventory=True, full_bundles=True, plain=plain, **iopts))
        check_import_policy(cfg, res["manifest"], iopts)
        baseline = store.build_manifest(res["manifest"], res, "baseline", "original")
        print(f"\nSource {clean(source)}", file=sys.stderr)
        print_inventory(baseline)
        print(f"  backup data received: {human_bytes(res['received'])}\n", file=sys.stderr)
        if baseline.get("unsupported") and not force:
            raise DevError("the source has repository states that cannot be reproduced faithfully (listed above). "
                           "Finish or abort them in the original first, or rerun with `dev init --force` to "
                           "import without the affected repositories.")
        print(f"Independent checkout: {workspace}\nBuild outputs:        {rec['build_dir']}", file=sys.stderr)
        if not yes:
            if not sys.stdin.isatty():
                raise DevError("first launch needs confirmation; rerun interactively or with --yes")
            if not confirm("Create the independent checkout now?", default=True):
                raise DevError("cancelled; nothing was created")
        baseline_name = store.publish(baseline)
        baseline = store.load(baseline_name)
        info(f"baseline checkpoint {baseline_name} saved")
        initial = seed_checkout(cfg, store, rec, baseline, ws_rel, marker=pid)
        rec.update(state="ready", baseline=baseline_name, last_checkpoint=initial,
                   source_fingerprint=git_fingerprint(source, baseline),
                   exclusions=len(baseline.get("excluded", [])))
        reg.save(rec)
        info(f"verified and published {workspace} (checkpoint {initial})")
        return rec


def _init_live(cfg, reg, source, pid, plain, alias, protected, live_git, yes):
    """Register a live project: its workspace is the original directory,
    mounted read/write at the same path (decision D14). Nothing is read from
    the directory beyond path checks, and nothing is copied."""
    from .environment import dir_identity
    from .projects import _inside, _sensitive
    if reg.get(pid):
        raise DevError(f"{source} is already registered as {pid} with an independent checkout (perhaps an "
                       "unfinished initialization); a project's workspace mode is fixed when it is registered")
    for s in _sensitive(cfg.home):
        if _inside(source, s) or _inside(s, source):
            raise DevError(f"refusing to mount {source} live: it is, or contains, a protected location ({s})")
    dir_identity(source, "/")
    if not plain:
        try:
            st = os.lstat(os.path.join(source, ".git"))
        except FileNotFoundError:
            st = None
        if st is None or not stat.S_ISDIR(st.st_mode):
            raise DevError(f"{source}/.git is not a directory (a linked work tree or a submodule?); a live "
                           "project mounts the repository's own .git, which must be inside the directory")
    sroot = cfg.protected_root if protected else "/mnt/code"
    build_dir = f"{sroot}/build/{pid}" if protected else f"{cfg.build_root}/{pid}"
    git_note = "" if plain else (" .git is read-only inside (commit on the host)." if live_git == "readonly"
                                 else " .git is read/write inside, including its config and hooks.")
    print(f"\nLive workspace: {source}\n  mounted read/write in the container at the same path; nothing is "
          f"copied or checkpointed.{git_note}\n  Build outputs: {build_dir}\n"
          "  Whatever the container writes there is run by the host when you build, test, commit or open it\n"
          "  there (hooks, build scripts, .envrc, nested repositories): treat it as code you wrote yourself.\n",
          file=sys.stderr)
    if not yes:
        if not sys.stdin.isatty():
            raise DevError("first launch needs confirmation; rerun interactively or with --yes")
        if not confirm("Register this directory as a live workspace?", default=False):
            raise DevError("cancelled; nothing was created")
    with reg.project_lock(pid):
        with reg.lock():
            if reg.get(pid):
                raise DevError(f"{pid} was registered concurrently; retry")
            rec = {"id": pid, "aliases": [], "source": source, "kind": "plain" if plain else "git",
                   "workspace": source, "build_dir": build_dir, "live": True,
                   "created": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "state": "ready", "ports": []}
            if protected:
                rec["storage_root"] = sroot
            if alias:
                other = reg.by_alias(alias)
                if other:
                    raise DevError(f"alias {alias!r} already belongs to {other['id']}")
                rec["aliases"].append(alias)
            reg.save(rec)
    require_storage(cfg, rec)
    info(f"registered {source} as a live workspace")
    return rec


def seed_checkout(cfg, store, rec, baseline, ws_rel, marker, staging=None, on_verified=None):
    """Materialize a baseline at /mnt/code/<ws_rel> (which must not exist):
    build it in a private staging sibling, verify it against the baseline,
    then publish it with a no-overwrite rename. Returns the name of the
    published 'initial' checkpoint. A failed verification leaves the staging
    tree for inspection and publishes nothing.

    staging: optional '.devpod-staging-<hex>' name chosen by the caller;
    on_verified: called just before publication (reinit journals it)."""
    root = storage_root(rec)
    code_mount = [(root, root, RW)]
    backup_mount = (store.root, "/backup", "ro,bind,private,nosuid,nodev,noexec")
    opts = {"build_dir": rec["build_dir"], "root_path": root, "marker": marker, "publish": False}
    if staging:
        opts["staging"] = staging
    mat = podman.helper_json(
        cfg, [*code_mount, backup_mount],
        ["materialize", "--checkpoint", baseline["name"], "--root", root, "--dest", ws_rel], opts)
    staging_rel = os.path.join(os.path.dirname(ws_rel), mat["staging"])
    info(f"seeded {mat['repos']} repositories, {mat['files']} files, {mat['links']} links; verifying ...")
    for w in mat.get("warnings", []):
        warn(clean(w))
    vres = run_export(cfg, store, [(root, root, RO)], ["--src", root, "--rel", staging_rel],
                      export_opts(cfg, prereq=_prereq(baseline), plain=rec.get("kind") == "plain"))
    seeded = store.build_manifest(vres["manifest"], vres, "initial", "workspace", baseline)
    diffs = compare(baseline, seeded)
    if diffs:
        alert("Verification FAILED: the new checkout does not match the source:\n  "
              + "\n  ".join(clean(d) for d in diffs[:30])
              + f"\nThe unpublished copy is left at /mnt/code/{staging_rel} for inspection.")
        raise DevError("initialization aborted")
    if on_verified:
        on_verified()
    podman.helper_json(cfg, code_mount, ["publish", "--root", root, "--staging", staging_rel, "--dest", ws_rel])
    return store.publish(seeded)


def _prereq(baseline):
    out = {}
    for r in baseline["repos"]:
        if r["kind"] == "git":
            tips = set(r["refs"].values())
            if r["head"].get("oid"):
                tips.add(r["head"]["oid"])
            out[r["path"]] = sorted(tips)
    return out


# ---------------------------------------------------------------------------
# Checkpoints
# ---------------------------------------------------------------------------

def checkpoint(cfg, reg, rec, kind, patches=False, quiet=False, force=False):
    """Checkpoint the workspace. Returns (name or None if unchanged, manifest, ingest).

    force: publish a checkpoint of this kind even when nothing changed (a
    named recovery point such as 'pre-reinit'; unchanged files cost nothing)."""
    require_copy(rec, "a checkpoint")
    require_drives(cfg)
    store = Store(cfg, rec["id"])
    store.ensure()
    check_backup_space(cfg)
    with reg.project_lock(rec["id"]):
        baseline = store.load(rec["baseline"])
        latest = store.latest()
        prev = {}
        if latest and latest.get("origin") == "workspace":
            for r in latest["repos"]:
                prev[r["path"]] = {e[0]: [e[5], e[3]] for e in r["files"] if e[1] == "f" and len(e) > 5 and e[5]}
        opts = export_opts(cfg, prev=prev, prereq=_prereq(baseline), patches=patches,
                           patch_base={r["path"]: r["head"].get("oid") for r in baseline["repos"] if r["kind"] == "git"},
                           plain=rec.get("kind") == "plain")
        root = require_storage(cfg, rec)
        ws_rel = _code_rel(cfg, rec["workspace"], root)
        res = run_export(cfg, store, [(root, root, RO)], ["--src", root, "--rel", ws_rel], opts)
        m = store.build_manifest(res["manifest"], res, kind, "workspace", baseline)
        if latest and not force and normalized(m) == normalized(latest):
            rec["last_checkpoint"] = latest["name"]
            rec["last_verified"] = time.strftime("%Y-%m-%dT%H:%M:%S%z")
            reg.save(rec)
            if not quiet:
                info(f"source unchanged since checkpoint {latest['name']}")
            m["name"] = latest["name"]
            return None, m, res
        name = store.publish(m)
        m["name"] = name
        rec["last_checkpoint"] = name
        rec["last_verified"] = time.strftime("%Y-%m-%dT%H:%M:%S%z")
        rec.pop("last_checkpoint_error", None)
        reg.save(rec)
        if not quiet:
            info(f"checkpoint {name} saved ({human_bytes(store.usage())} used by this project's backups)")
        for w in m.get("warnings", []):
            warn(clean(w))
        return name, m, res


def safe_checkpoint(cfg, reg, rec, kind):
    """Checkpoint, reporting failure prominently instead of raising."""
    try:
        return checkpoint(cfg, reg, rec, kind)
    except (DevError, OSError) as e:
        alert(f"CHECKPOINT FAILED for {rec['id']} ({kind}): {clean(e)}\n"
              f"Your files in {rec['workspace']} are untouched, but they are NOT backed up.\n"
              "Fix the cause, then run `dev backup`.")
        rec["last_checkpoint_error"] = f"{time.strftime('%Y-%m-%dT%H:%M:%S%z')} {kind}: {e}"[:500]
        try:
            reg.save(rec)
        except OSError:
            pass
        return None


# ---------------------------------------------------------------------------
# Review: diff and export
# ---------------------------------------------------------------------------

def _is_text(data):
    if b"\x00" in data[:8192]:
        return False
    try:
        data.decode("utf-8")
        return True
    except UnicodeDecodeError:
        return False


def file_changes(a_repo, b_repo):
    fa = {e[0]: e for e in (a_repo or {}).get("files", [])}
    fb = {e[0]: e for e in (b_repo or {}).get("files", [])}
    out = []
    for p in sorted(set(fa) | set(fb)):
        x, y = fa.get(p), fb.get(p)
        if x and y and x[:4] == y[:4]:
            continue
        out.append((p, x, y))
    return out


def _label(e):
    if e is None:
        return "absent"
    return f"symlink -> {e[2]}" if e[1] == "l" else f"file {oct(e[2])[2:]}"


def render_diff(store, a, b, out, stat_only=False, max_bytes=2 << 20):
    ra = {r["path"]: r for r in a["repos"]}
    rb = {r["path"]: r for r in b["repos"]}
    total = 0
    for path in sorted(set(ra) | set(rb), key=lambda p: (p.count("/") if p else -1, p)):
        x, y = ra.get(path), rb.get(path)
        name = path or "."
        changes = file_changes(x, y)
        head_moved = x and y and x.get("head") != y.get("head")
        refs_changed = x and y and x.get("refs") != y.get("refs")
        index_changed = x and y and x.get("index") != y.get("index")
        if not (changes or head_moved or refs_changed or index_changed or x is None or y is None):
            continue
        out.write(f"\n=== {clean(name)} ===\n")
        if x is None:
            out.write("  new repository since the baseline\n")
        if y is None:
            out.write("  repository removed since the baseline\n")
        if y and y["kind"] == "git":
            if head_moved:
                hx, hy = x["head"], y["head"]
                out.write(f"  HEAD: {clean(hx.get('ref') or 'detached')} {(hx.get('oid') or '-')[:12]} -> "
                          f"{clean(hy.get('ref') or 'detached')} {(hy.get('oid') or '-')[:12]}\n")
            commits = (y.get("log") or {}).get("HEAD") or []
            if commits:
                out.write(f"  commits since the baseline ({len(commits)}):\n")
                for oid, subj in commits:
                    out.write(f"    {oid[:12]} {clean(subj)}\n")
            if refs_changed:
                ax, ay = x["refs"], y["refs"]
                for ref in sorted(set(ax) | set(ay)):
                    if ax.get(ref) != ay.get(ref):
                        out.write(f"  ref {clean(ref)}: {(ax.get(ref) or 'none')[:12]} -> {(ay.get(ref) or 'deleted')[:12]}\n")
            if index_changed:
                staged = len({e[3] for e in y["index"]} ^ {e[3] for e in x["index"]}) + sum(
                    1 for e in y["index"] if e[1] in y.get("staged_blobs", {}))
                out.write(f"  index differs from the baseline ({staged} entries staged or changed)\n")
        for p, ex, ey in changes:
            total += 1
            status = "added" if ex is None else "deleted" if ey is None else "modified"
            out.write(f"  {status:8} {clean(p)}" + ("" if status == "modified" and _label(ex) == _label(ey)
                                                 else f"  ({_label(ex)} -> {_label(ey)})") + "\n")
        if stat_only:
            continue
        for p, ex, ey in changes:
            da = store.read_object(ex[3]) if ex and ex[1] == "f" else (ex[2].encode() if ex else b"")
            db = store.read_object(ey[3]) if ey and ey[1] == "f" else (ey[2].encode() if ey else b"")
            fname = f"{path}/{p}" if path else p
            if len(da) > max_bytes or len(db) > max_bytes or not (_is_text(da) and _is_text(db)):
                out.write(f"\n--- a/{clean(fname)}\n+++ b/{clean(fname)}\nBinary or large file differs\n")
                continue
            lines = difflib.unified_diff(
                da.decode().splitlines(keepends=True), db.decode().splitlines(keepends=True),
                fromfile=f"a/{fname}" if ex else "/dev/null", tofile=f"b/{fname}" if ey else "/dev/null")
            out.write("\n")
            for line in lines:
                out.write(clean(line.rstrip("\n")) + "\n")
    return total


def export_review(cfg, reg, rec):
    name, m, res = checkpoint(cfg, reg, rec, "export", patches=True, quiet=True)
    store = Store(cfg, rec["id"])
    baseline = store.load(rec["baseline"])
    stamp = time.strftime("%Y%m%dT%H%M%S")
    dest = os.path.join(cfg.exports_dir, rec["id"], stamp)
    os.makedirs(dest, mode=0o700)
    lines = [f"# dev-podman export of {rec['id']}", "",
             f"* Source (original, never modified): `{rec['source']}`",
             f"* Workspace: `{rec['workspace']}`",
             f"* Baseline checkpoint: `{baseline['name']}`; compared checkpoint: `{m['name']}`",
             "", "Everything here comes from the sandbox: review it before applying anything.", ""]
    ra = {r["path"]: r for r in baseline["repos"]}
    n = 0
    for r in m["repos"]:
        base = ra.get(r["path"])
        changes = file_changes(base, r)
        commits = (r.get("log") or {}).get("HEAD") or []
        if not changes and not commits and (not base or (base.get("refs") == r.get("refs") and base.get("head") == r.get("head"))):
            continue
        n += 1
        sub = os.path.join(dest, f"{n:02d}-" + ("root" if not r["path"] else r["path"].replace("/", "__")))
        os.makedirs(sub, mode=0o700)
        lines += [f"## `{r['path'] or '.'}` -> `{os.path.basename(sub)}/`", ""]
        if commits:
            lines.append(f"Commits since the baseline ({len(commits)}): `patches.mbox` (apply with `git am`),"
                         " and `commits.bundle` (fetch with `git fetch <bundle> <ref>`; it needs the baseline commits).")
            for oid, subj in commits:
                lines.append(f"* `{oid[:12]}` {clean(subj)}")
            lines.append("")
        patch_tmp = r.get("_patch")
        if patch_tmp and os.path.exists(patch_tmp):
            shutil.move(patch_tmp, os.path.join(sub, "patches.mbox"))
        new_bundles = [b for b in r.get("bundles", []) if b not in (base or {}).get("bundles", [])]
        if new_bundles:
            shutil.copyfile(store.bundle_path(new_bundles[-1]), os.path.join(sub, "commits.bundle"))
        with open(os.path.join(sub, "working.diff"), "w", encoding="utf-8") as f:
            render_diff(store, {"repos": [base] if base else []}, {"repos": [r]}, f)
        files_dir = os.path.join(sub, "files")
        others = []
        for p, ex, ey in changes:
            if ey and ey[1] == "f":
                target = os.path.join(files_dir, p)
                os.makedirs(os.path.dirname(target), mode=0o700, exist_ok=True)
                fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
                with os.fdopen(fd, "wb") as f:
                    f.write(store.read_object(ey[3]))
                if ey[2] == 0o755:
                    others.append(f"executable: `{p}`")
            elif ey and ey[1] == "l":
                others.append(f"symlink: `{clean(p)}` -> `{clean(ey[2])}`")
            elif ey is None:
                others.append(f"deleted: `{clean(p)}`")
        lines.append(f"Changed and new files (current content): `files/`; full diff against the baseline: `working.diff`.")
        if others:
            lines += ["", "Not represented in `files/`:"] + [f"* {o}" for o in others]
        lines.append("")
    for f in res["patches"].values():
        if os.path.exists(f):
            os.unlink(f)
    lines += ["## Integrating", "",
              "Nothing is ever applied to the original automatically. In the original checkout, on a new branch:",
              "", "```sh", "git switch -c from-sandbox", "git am /path/to/NN-repo/patches.mbox   # commits",
              "git apply --3way /path/to/NN-repo/working.diff   # or: uncommitted work only, after git am", "```", ""]
    with open(os.path.join(dest, "SUMMARY.md"), "w", encoding="utf-8") as f:
        f.write("\n".join(lines))
    return dest, n


# ---------------------------------------------------------------------------
# Restore
# ---------------------------------------------------------------------------

def restore(cfg, reg, rec, cp_ref, dest):
    store = Store(cfg, rec["id"])
    # 'baseline' is the project's current baseline (a reinit makes a new one).
    name = rec["baseline"] if cp_ref == "baseline" else store.find(cp_ref)
    manifest = store.load(name)
    dest = os.path.abspath(dest)
    _mountable(dest)
    if os.path.lexists(dest):
        raise DevError(f"{dest} already exists; restore only into a new directory")
    parent = os.path.dirname(dest)
    if os.path.realpath(parent) != parent or not os.path.isdir(parent):
        raise DevError(f"{parent} must be an existing directory reached without symlinks")
    backup_mount = (store.root, "/backup", "ro,bind,private,nosuid,nodev,noexec")
    proot = storage_root(rec)
    opts = {"build_dir": rec["build_dir"], "root_path": proot, "publish": True}
    if dest.startswith(proot + "/"):
        root = require_storage(cfg, rec)
        require_drives(cfg)
        rel = _code_rel(cfg, dest, root)
        mounts = [(root, root, RW), backup_mount]
        verify_mounts, verify_args = [(root, root, RO)], ["--src", root, "--rel", rel]
    else:
        for d in [*cfg.drive_paths, cfg.protected_root]:
            if dest == d or dest.startswith(d + "/"):
                raise DevError(f"restore into {d} is supported only below the project's own storage ({proot})")
        os.mkdir(dest, 0o700)
        root, rel = "/work", "tree"
        mounts = [(dest, "/work", RW), backup_mount]
        verify_mounts, verify_args = [(os.path.join(dest, "tree"), "/src", RO)], ["--src", "/src"]
        opts["root_path"] = "/work"
    res = podman.helper_json(cfg, mounts, ["materialize", "--checkpoint", name, "--root", root, "--dest", rel], opts)
    final = dest if root == proot else os.path.join(dest, "tree")
    info(f"restored {res['repos']} repositories, {res['files']} files from {name} into {final}; verifying ...")
    vres = run_export(cfg, store, verify_mounts, verify_args, export_opts(cfg, prereq=_prereq(manifest)))
    restored = store.build_manifest(vres["manifest"], vres, "verify", "workspace", store.load(rec["baseline"]))
    diffs = compare(manifest, restored)
    if diffs:
        alert("restore verification FAILED:\n  " + "\n  ".join(clean(d) for d in diffs[:30]))
        raise DevError("restored tree does not match the checkpoint")
    info("restore verified: HEADs, refs, index and files match the checkpoint")
    return final


def verify_checkpoint(cfg, reg, rec, cp_ref):
    """Test-restore a checkpoint into the build dir and compare, then remove it."""
    require_drives(cfg)
    stamp = time.strftime("%Y%m%dT%H%M%S")
    dest = f"{rec['build_dir']}/restore-test-{stamp}"
    root = require_storage(cfg, rec)
    code_mount = [(root, root, RW)]
    podman.helper_json(cfg, code_mount, ["mkdirs", "--root", root, "--path", _code_rel(cfg, rec["build_dir"], root)])
    final = restore(cfg, reg, rec, cp_ref, dest)
    podman.helper_json(cfg, code_mount, ["remove", "--root", root, "--path", _code_rel(cfg, final, root)])
    return True


def original_diff(cfg, reg, rec, out, stat_only=False):
    """Compare the original checkout now with the baseline (review divergence)."""
    store = Store(cfg, rec["id"])
    baseline = store.load(rec["baseline"])
    res = run_export(cfg, store, [(rec["source"], "/src", RO)], ["--src", "/src"],
                     export_opts(cfg, prereq=_prereq(baseline), no_bundles=True, plain=rec.get("kind") == "plain",
                                 patch_base={r["path"]: r["head"].get("oid") for r in baseline["repos"] if r["kind"] == "git"}))
    now = store.build_manifest(res["manifest"], res, "original-review", "review", baseline)
    return render_diff(store, baseline, now, out, stat_only=stat_only)


def stat_mode(path):
    try:
        return stat.filemode(os.lstat(path).st_mode)
    except OSError:
        return "missing"
