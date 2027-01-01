"""`dev reinit`: replace a project's independent checkout with a fresh copy of
its original, keeping every checkpoint and export, the build outputs and (by
default) the project's container home.

Steps, ordered so that an interruption at any point loses nothing:

  1. plan     a 'pre-reinit' checkpoint of the checkout (forced, so it is a
              named recovery point); a new inventory of the original; what in
              the checkout the original lacks. Nothing is changed yet.
  2. confirm  a typed confirmation; --full asks a second one for the home
              volume.
  3. journal  the registry record becomes 'reinitializing' and records the
              names this run uses (new baseline, retired and staging names,
              the new checkout's marker). Sessions refuse to start.
  4. stop     the project's container.
  5. retire   the checkout is renamed to a sibling '.devpod-retired-*' name.
  6. seed     the new baseline is materialized under the journaled staging
              name, verified against the inventory and published with a
              no-overwrite rename (as on first launch).
  7. finish   the retired copy is removed; --full removes the home volume;
              the record becomes 'ready' with the new baseline.

Running `dev reinit` again after an interruption reads the journal and the
disk and continues from where it stopped (or, when the checkout was not yet
moved, starts over). Only paths this run named are ever removed.
"""

import os
import re
import secrets
import sys
import time

from . import podman
from .drives import require_drives
from .session import live_sessions
from .store import Store
from .util import DevError, FileLock, alert, clean, human_bytes, info, warn
from .workflow import RO, RW, _code_rel, _prereq, check_backup_space, check_import_policy, checkpoint, export_opts, \
    file_changes, import_opts, storage_root, \
    git_fingerprint, print_inventory, run_export, seed_checkout

# Refs that editor tools write as snapshots of the working tree; reported,
# but not counted as work (their content is the working tree itself).
TOOL_REF_PREFIXES = ("refs/worktree/codecompanion/",)
# Exclusion reasons for content that is rebuilt (not counted as work).
REGENERABLE = ("build output (CACHEDIR.TAG)", "cache or build output")
# An ignored directory is recreated (its links) only if the original has it.
IGNORED_DIR = "ignored directory (contents not exported; symlinks into the drives kept)"


def _name(rec):
    return (rec.get("aliases") or [rec["id"]])[0]


def _tips(repo, skip_tools=False):
    out = {o for ref, o in repo.get("refs", {}).items()
           if ref != "refs/stash" and not (skip_tools and ref.startswith(TOOL_REF_PREFIXES))}
    if repo.get("head", {}).get("oid"):
        out.add(repo["head"]["oid"])
    out |= {o for o, _ in repo.get("stash", [])}
    return out


def _entry(e):
    return None if e is None else (e[:4] if e[1] == "f" else e)


# ---------------------------------------------------------------------------
# Analysis: what in the checkout the new original lacks
# ---------------------------------------------------------------------------

def analyze(cfg, rec, old_base, pre, new):
    """Compare the checkout (pre) with the new inventory (new).

    Only what changed in the checkout since its baseline (old_base) can be
    sandbox work, so a source that moved ahead is not mistaken for it."""
    rb = {r["path"]: r for r in old_base["repos"]}
    rn = {r["path"]: r for r in new["repos"]}
    res = {"files": [], "index": [], "commits": [], "lost": [], "links": [], "tool_refs": [],
           "errors": [], "head_moves": []}
    candidates = []
    for r in pre["repos"]:
        path, base, nr = r["path"], rb.get(r["path"]), rn.get(r["path"])
        label = path or "."
        nfiles = {e[0]: e for e in (nr or {}).get("files", [])}
        for p, ex, ey in file_changes(base, r):
            if _entry(ey) == _entry(nfiles.get(p)):
                continue
            what = "deleted in the checkout" if ey is None else "added in the checkout" if ex is None else "changed"
            res["files"].append((label, p, what))
        if r["kind"] != "git":
            continue
        if nr and nr.get("head") != r.get("head"):
            res["head_moves"].append((label, r["head"], nr["head"]))
        bidx = {e[3]: e[:3] for e in (base or {}).get("index", [])}
        nidx = {e[3]: e[:3] for e in (nr or {}).get("index", [])}
        for e in r.get("index", []):
            if bidx.get(e[3]) != e[:3] and nidx.get(e[3]) != e[:3]:
                res["index"].append((label, e[3]))
        for ref, oid in r.get("refs", {}).items():
            if ref.startswith(TOOL_REF_PREFIXES) and (nr or {}).get("refs", {}).get(ref) != oid:
                res["tool_refs"].append((label, ref))
        ws_tips = _tips(r, skip_tools=True)
        src_tips = _tips(nr or {}) | _tips(base or {})
        if ws_tips - src_tips:
            candidates.append({"path": path, "ws_tips": sorted(ws_tips), "src_tips": sorted(src_tips)})
    if candidates:
        out = podman.helper_json(
            cfg, [(storage_root(rec), storage_root(rec), RO), (rec["source"], "/src", RO)],
            ["unique", "--ws", storage_root(rec), "--ws-rel", _code_rel(cfg, rec["workspace"], storage_root(rec)),
             "--src", "/src"],
            {"repos": candidates, "limit": 2000})
        for r in out.get("repos", []):
            label = clean(r.get("path") or ".")
            if r.get("error"):
                res["errors"].append((label, clean(r["error"])))
                continue
            for oid, subject in r.get("unique", []):
                res["commits"].append((label, clean(oid)[:12], clean(subject)))
            extra = int(r.get("unique_count", 0)) - len(r.get("unique", []))
            if extra > 0:
                res["commits"].append((label, "...", f"{extra} more"))
            if r.get("truncated"):
                res["errors"].append((label, "more than 2000 commits only in the checkout; not all were compared"))
    # Seeding never copies excluded content, so whatever the checkout's own
    # export excludes was made there, and no checkpoint holds it.
    new_dirs = {p for p, why in new.get("excluded", []) if why == IGNORED_DIR}
    for p, why in pre.get("excluded", []):
        if why in REGENERABLE or (why == IGNORED_DIR and p in new_dirs):
            continue
        res["lost"].append((p, why))
    new_links = {(e[0], e[1]) for e in new.get("extra_links", []) if e[2] != "remap"}
    for e in pre.get("extra_links", []):
        if e[2] != "remap" and (e[0], e[1]) not in new_links:
            res["links"].append((e[0], e[1]))
    res["unique"] = sum(len(res[k]) for k in ("files", "index", "commits", "lost", "links", "errors"))
    return res


def print_analysis(a, out=sys.stderr):
    titles = [
        ("commits", "commits whose changes the original lacks"),
        ("files", "files that differ from the original (changed in the checkout since its baseline)"),
        ("index", "staged entries the original lacks"),
        ("lost", "ignored or excluded content, in no checkpoint (deleted with the checkout)"),
        ("links", "symlinks made in the checkout"),
        ("errors", "repositories that could not be compared (counted as unique)"),
    ]
    if not a["unique"]:
        print("  none: everything in the checkout is in the original", file=out)
    for key, title in titles:
        items = a[key]
        if not items:
            continue
        print(f"  {title} ({len(items)}):", file=out)
        for item in items[:40]:
            print("    - " + " : ".join(clean(x) for x in item), file=out)
        if len(items) > 40:
            print(f"    ... {len(items) - 40} more", file=out)
    if a["tool_refs"]:
        print(f"  not counted: {len(a['tool_refs'])} editor snapshot refs (CodeCompanion), whose content is "
              "the working tree", file=out)


# ---------------------------------------------------------------------------
# Plan, confirm, run
# ---------------------------------------------------------------------------

def _probe(cfg, rec, rel):
    root = storage_root(rec)
    return podman.helper_json(cfg, [(root, root, RO)], ["probe", "--root", root, "--path", rel])


def _remove(cfg, rec, rel):
    root = storage_root(rec)
    podman.helper_json(cfg, [(root, root, RW)], ["remove", "--root", root, "--path", rel])


def _ask(prompt, expected):
    try:
        return input(prompt).strip() == expected
    except EOFError:
        return False


def plan(cfg, reg, rec, dry_run=False, force=False):
    store = Store(cfg, rec["id"])
    store.ensure()
    check_backup_space(cfg)
    old_base = store.load(rec["baseline"])
    info("checkpointing the current checkout ...")
    _, pre, _ = checkpoint(cfg, reg, rec, "pre-reinit", quiet=True, force=not dry_run)
    info(f"inventory of {rec['source']} (isolated helper, no network) ...")
    iopts = import_opts(cfg, rec)
    if iopts:
        podman.helper_image(cfg, current=True)  # the import policy needs this launcher's helper
    res = run_export(cfg, store, [(rec["source"], "/src", RO)], ["--src", "/src"],
                     export_opts(cfg, inventory=True, prereq=_prereq(old_base), plain=rec.get("kind") == "plain",
                                 **iopts))
    check_import_policy(cfg, res["manifest"], iopts)
    new = store.build_manifest(res["manifest"], res, "baseline", "original", old_base, chain=True)
    if new.get("unsupported") and not force:
        print_inventory(new)
        raise DevError("the original has repository states that cannot be reproduced faithfully (listed above). "
                       "Finish or abort them there first, or rerun with --force.")
    info("comparing the checkout with the original ...")
    return {"store": store, "old_base": old_base, "pre": pre, "pre_name": pre["name"], "new": new,
            "analysis": analyze(cfg, rec, old_base, pre, new), "received": res["received"]}


def show_plan(cfg, rec, p, full, out=sys.stderr):
    store, new, a = p["store"], p["new"], p["analysis"]
    vol = podman.volume_name(rec["id"])
    git_repos = [r for r in new["repos"] if r["kind"] == "git"]
    root = next((r for r in git_repos if r["path"] == ""), None)
    print(f"\ndev reinit {_name(rec)}: replace the independent checkout with a fresh copy of the original\n", file=out)
    print(f"  Source (read only; never changed)  {rec['source']}", file=out)
    if root:
        h = root["head"]
        print(f"    {len(git_repos)} Git repositories; root {clean((h.get('ref') or 'detached').removeprefix('refs/heads/'))}"
              f" {(h.get('oid') or 'unborn')[:12]}", file=out)
    if a["head_moves"]:
        print(f"    HEAD differs from the checkout in {len(a['head_moves'])} repositories:", file=out)
        for label, x, y in a["head_moves"][:20]:
            print(f"      {label}: {(x.get('oid') or '-')[:12]} -> {(y.get('oid') or '-')[:12]}", file=out)
    pre_files = sum(len(r["files"]) for r in p["pre"]["repos"])
    new_files = sum(len(r["files"]) for r in new["repos"])
    print("  Replaced", file=out)
    print(f"    checkout        {rec['workspace']}  ({len(p['pre']['repos'])} repositories, {pre_files} files; "
          f"renamed aside, deleted once the new copy is verified)", file=out)
    print(f"      by            {len(new['repos'])} repositories, {new_files} files from the source "
          f"({len(new.get('excluded', []))} exclusions, as on first launch)", file=out)
    print(f"    container       {podman.container_name(rec['id'])}  (stopped; the next session starts it again)", file=out)
    print(f"    baseline        {rec['baseline']} -> a new baseline of the source (`dev diff` starts there)", file=out)
    if full:
        print(f"    container home  volume {vol}: Claude login, Neovim plugins and state, Cargo and npm "
              "caches (DELETED: full reset)", file=out)
    print("  Kept", file=out)
    print(f"    checkpoints     {len(store.list())} in {store.root} ({human_bytes(store.usage())}); the current "
          f"checkout is in {p['pre_name']}", file=out)
    print(f"    exports         {os.path.join(cfg.exports_dir, rec['id'])}", file=out)
    print(f"    build outputs   {rec['build_dir']}", file=out)
    if not full:
        print(f"    container home  volume {vol} (Claude login, Neovim plugins and state, Cargo and npm caches)", file=out)
    print(f"    registry        aliases ({', '.join(rec.get('aliases', [])) or 'none'}), ports", file=out)
    print("  Work in the checkout that the original lacks:", file=out)
    print_analysis(a, out)
    print(file=out)


def confirm(rec, p, full, yes, discard_unique, yes_full):
    name = _name(rec)
    unique = p["analysis"]["unique"]
    if sys.stdin.isatty() and not yes:
        word = f"discard {name}" if unique else name
        if unique:
            alert(f"The checkout holds {unique} items the original lacks (listed above). They stay recoverable from "
                  f"checkpoint {p['pre_name']} (`dev restore {name} --checkpoint {p['pre_name'][:4]} DEST`), "
                  "except ignored or excluded content, which no checkpoint holds.")
        if not _ask(f"Type '{word}' to replace the checkout: ", word):
            raise DevError(f"cancelled; the checkout is unchanged (checkpoint {p['pre_name']} was added)")
        if full and not _ask(f"Full reset: type 'reset home {name}' to also delete the container home "
                             f"(Claude login, plugins, caches): ", f"reset home {name}"):
            raise DevError(f"cancelled; the checkout is unchanged (checkpoint {p['pre_name']} was added)")
        return
    if not yes:
        raise DevError("reinit needs confirmation: run it in a terminal, or pass --yes")
    if unique and not discard_unique:
        raise DevError(f"the checkout holds {unique} items the original lacks (listed above); export or integrate "
                       "them first (`dev export`), or pass --discard-unique as well")
    if full and not yes_full:
        raise DevError("a full reset also deletes the container home; pass --yes-full as well")


def _retired_name(rec):
    base = re.sub(r"[^0-9A-Za-z._-]", "_", os.path.basename(rec["workspace"]))[:80]
    return f".devpod-retired-{base}-{time.strftime('%Y%m%dT%H%M%S')}-{secrets.token_hex(3)}"


def run(cfg, reg, rec, full=False, yes=False, discard_unique=False, yes_full=False, dry_run=False, force=False):
    require_drives(cfg)
    pid = rec["id"]
    os.makedirs(cfg.locks_dir, mode=0o700, exist_ok=True)
    lock = FileLock(os.path.join(cfg.locks_dir, f"{pid}.reinit.lock"))
    if not lock.acquire(blocking=False):
        raise DevError(f"another `dev reinit` of {pid} is running")
    try:
        if rec.get("reinit"):
            return resume(cfg, reg, rec, yes=yes)
        if rec.get("state") != "ready":
            raise DevError(f"project {pid} is {rec.get('state')}, not ready; finish `dev init` first")
        if not os.path.isdir(rec["workspace"]):
            raise DevError(f"the checkout {rec['workspace']} is missing; restore it first "
                           f"(`dev restore {_name(rec)} --checkpoint latest {rec['workspace']}`) or see `dev status`")
        others = live_sessions(cfg, pid)
        if others:
            raise DevError(f"{len(others)} session(s) of {_name(rec)} are attached; end them first (nothing was changed)")
        if podman.exists("container", podman.container_name(pid)):
            if dry_run:
                warn(f"{podman.container_name(pid)} is running (no sessions); a real run stops it first")
            else:
                # No session is attached, so nothing is lost; stopped before the
                # checkpoint, so nothing writes after it.
                info(f"stopping {podman.container_name(pid)} (no sessions attached)")
                podman.stop_container(pid)
        p = plan(cfg, reg, rec, dry_run=dry_run, force=force)
        show_plan(cfg, rec, p, full)
        if dry_run:
            info("dry run: nothing was changed")
            return 0
        confirm(rec, p, full, yes, discard_unique, yes_full)
        try:
            cwd = os.path.realpath(os.getcwd())
            if cwd == rec["workspace"] or cwd.startswith(rec["workspace"] + "/"):
                warn("this shell is inside the checkout being replaced; `cd` again afterwards")
        except FileNotFoundError:
            pass
        rec = reg.get(pid)
        token = secrets.token_hex(6)
        new_name = p["store"].publish(p["new"])
        rec["state"] = "reinitializing"
        rec["reinit"] = {
            "started": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "full": bool(full), "token": token,
            "old_baseline": rec["baseline"], "new_baseline": new_name, "pre_checkpoint": p["pre_name"],
            "retired": os.path.join(os.path.dirname(_code_rel(cfg, rec["workspace"], storage_root(rec))),
                                    _retired_name(rec)),
            "staging": f".devpod-staging-{token}", "marker": f"{pid} reinit-{token}",
            "unique": p["analysis"]["unique"], "stage": "confirmed",
        }
        reg.save(rec)
        info(f"new baseline {new_name} saved; journal written (rerun `dev reinit {_name(rec)}` if interrupted)")
        others = live_sessions(cfg, pid)
        if others:
            rec["state"] = "ready"
            rec.pop("reinit")
            reg.save(rec)
            raise DevError("a session started meanwhile; nothing was changed")
        return execute(cfg, reg, rec)
    finally:
        lock.release()


def execute(cfg, reg, rec):
    """Carry out a journaled reinit from whatever state the disk is in."""
    pid = rec["id"]
    j = rec["reinit"]
    store = Store(cfg, pid)
    ws_rel = _code_rel(cfg, rec["workspace"], storage_root(rec))
    staging_rel = os.path.join(os.path.dirname(ws_rel), j["staging"])
    if podman.exists("container", podman.container_name(pid)):
        info(f"stopping {podman.container_name(pid)}")
        podman.stop_container(pid)
    ws = _probe(cfg, rec, ws_rel)
    retired = _probe(cfg, rec, j["retired"])
    if ws.get("exists") and ws.get("marker") == j["marker"]:
        info("the new checkout is already in place")
    else:
        if ws.get("exists"):
            if retired.get("exists"):
                raise DevError(f"both {rec['workspace']} and the retired copy {storage_root(rec)}/{j["retired"]} exist, and the "
                               "checkout is not the one this reinit made. Nothing was changed; inspect both.")
            if ws.get("type") != "dir":
                raise DevError(f"{rec['workspace']} is a {ws.get('type')}, not a directory; nothing was changed")
            info(f"moving the old checkout aside to {storage_root(rec)}/{j["retired"]}")
            root = storage_root(rec)
            podman.helper_json(cfg, [(root, root, RW)],
                               ["retire", "--root", root, "--src", ws_rel, "--dest", j["retired"]])
            j["stage"] = "retired"
            reg.save(rec)
        elif not retired.get("exists"):
            warn(f"the old checkout is gone (no {rec['workspace']}, no retired copy); its source is in checkpoint "
                 f"{j['pre_checkpoint']}")
        if _probe(cfg, rec, staging_rel).get("exists"):
            info(f"removing the unfinished copy {storage_root(rec)}/{staging_rel} left by the interrupted run")
            _remove(cfg, rec, staging_rel)
        new_base = store.load(j["new_baseline"])

        def journal_verified():
            j["stage"] = "verified"
            reg.save(rec)
        j["initial"] = seed_checkout(cfg, store, rec, new_base, ws_rel, marker=j["marker"], staging=j["staging"],
                                     on_verified=journal_verified)
        j["stage"] = "published"
        reg.save(rec)
        info(f"verified and published {rec['workspace']} (checkpoint {j['initial']})")
    return finish(cfg, reg, rec)


def finish(cfg, reg, rec):
    pid = rec["id"]
    j = rec["reinit"]
    store = Store(cfg, pid)
    if _probe(cfg, rec, j["retired"]).get("exists"):
        info(f"removing the old checkout {storage_root(rec)}/{j["retired"]} (its source is in checkpoint {j['pre_checkpoint']})")
        _remove(cfg, rec, j["retired"])
    if j.get("full"):
        podman.stop_container(pid)
        vol = podman.volume_name(pid)
        if podman.exists("volume", vol):
            podman.podman(["volume", "rm", vol])
            info(f"removed the container home {vol}; the next session starts with a fresh one (Claude needs /login)")
    new_base = store.load(j["new_baseline"])
    rec["baseline"] = j["new_baseline"]
    if not j.get("initial"):
        name, _, _ = checkpoint(cfg, reg, rec, "initial", quiet=True, force=True)
        j["initial"] = name
    rec.update(state="ready", last_checkpoint=j["initial"], source_fingerprint=git_fingerprint(rec["source"], new_base),
               exclusions=len(new_base.get("excluded", [])), last_verified=time.strftime("%Y-%m-%dT%H:%M:%S%z"))
    rec.pop("last_checkpoint_error", None)
    hist = rec.setdefault("reinits", [])
    hist.append({k: j.get(k) for k in ("started", "full", "old_baseline", "new_baseline", "pre_checkpoint", "unique")}
                | {"finished": time.strftime("%Y-%m-%dT%H:%M:%S%z")})
    rec.pop("reinit")
    reg.save(rec)
    info(f"{_name(rec)} reinitialized from {rec['source']}: baseline {rec['baseline']}; the previous checkout is "
         f"recoverable from checkpoint {j['pre_checkpoint']}")
    return 0


def resume(cfg, reg, rec, yes=False):
    j = rec["reinit"]
    info(f"an interrupted reinit of {_name(rec)} (started {j.get('started')}, stage {j.get('stage')}) is recorded")
    ws_rel = _code_rel(cfg, rec["workspace"], storage_root(rec))
    ws = _probe(cfg, rec, ws_rel)
    if ws.get("exists") and ws.get("marker") != j["marker"] and not _probe(cfg, rec, j["retired"]).get("exists"):
        # Stopped before the old checkout was moved: nothing on disk changed.
        rec["state"] = "ready"
        rec.pop("reinit")
        reg.save(rec)
        info("it stopped before the checkout was touched; the checkout is unchanged and ready. "
             "Run `dev reinit` again to start over.")
        return 0
    if sys.stdin.isatty() and not yes:
        from .util import confirm as yn
        if not yn("Continue it now?", default=True):
            raise DevError("not continued; the project stays unusable until `dev reinit` finishes it")
    return execute(cfg, reg, rec)


def check_journal(rec, out):
    """Lines for `dev status` describing an unfinished reinit."""
    j = rec.get("reinit")
    if not j:
        return
    print(f"reinit      UNFINISHED (started {j.get('started')}, stage {j.get('stage')}): run `dev reinit {_name(rec)}` "
          f"to continue; the previous checkout is in checkpoint {j.get('pre_checkpoint')}", file=out)
