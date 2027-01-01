"""`dev profiles`, `dev requirements`, `dev image`, `dev images`: environment commands."""

import argparse
import io
import json
import os
import sys
import time

from . import images, podman
from . import descriptor as desc
from . import requirements as reqs
from .catalog import load as load_catalog
from .environment import requirements_for
from .projects import ProjectSettings
from .util import DevError, clean, confirm, human_bytes, info, warn


def _name(rec):
    return (rec.get("aliases") or [rec["id"]])[0]


def _parser(cmd):
    return argparse.ArgumentParser(prog=f"dev {cmd}")


# ---------------------------------------------------------------------------
# dev profiles
# ---------------------------------------------------------------------------

def cmd_profiles(cfg, args):
    ap = _parser("profiles")
    ap.add_argument("action", nargs="?", choices=["list", "show", "check"], default="list")
    ap.add_argument("names", nargs="*")
    ap.add_argument("--image", help="with check: image to test (default: an environment with the profiles)")
    ns = ap.parse_args(args)
    cat = load_catalog(cfg)
    if ns.action == "list":
        print(f"{'PROFILE':<11} {'REQUIRES':<16} DESCRIPTION")
        for n in cat.order:
            p = cat.profiles[n]
            print(f"{n:<11} {','.join(p.requires) or '-':<16} {p.description}")
        implicit = cfg.policy["environment"]["implicit"]
        print(f"\nImplicit for every project (policy environment.implicit): {', '.join(implicit) or 'none'}")
        return 0
    if ns.action == "show":
        if len(ns.names) != 1:
            raise DevError("usage: dev profiles show NAME")
        n = ns.names[0]
        if n not in cat.profiles:
            raise DevError(f"unknown profile {n} (known: {', '.join(cat.order)})")
        p = cat.profiles[n]
        closure, why = cat.resolve([n])
        print(f"profile      {n}\npurpose      {p.description}")
        print(f"requires     {', '.join(p.requires) or 'nothing'}  (with dependencies: {', '.join(closure)})")
        if p.conflicts:
            print(f"conflicts    {', '.join(p.conflicts)}")
        print(f"builders     {', '.join(p.builders) or 'none'}")
        if p.variant:
            v = p.variant
            print(f"version      {v['arg']} = {v['default']} (selectable: {', '.join(v['allowed'])})")
        print("components")
        for c in p.components:
            print(f"  - {c}")
        print("version probes (recorded in /opt/dev-podman/versions.txt)")
        for k, c in p.versions.items():
            print(f"  {k}: {c}")
        print("checks (`dev profiles check " + n + "`)")
        for c in p.checks:
            print(f"  - {c['name']}")
        print(f"definition   {p.path}/ (digest {cat.profile_digest(n)[:16]})")
        return 0
    # check
    names = ns.names or [n for n in cat.order]
    for n in names:
        if n not in cat.profiles:
            raise DevError(f"unknown profile {n}")
    if ns.image:
        image = ns.image
        if not podman.exists("image", image):
            raise DevError(f"no image {image}")
    else:
        plan = images.Plan(cfg, cat, cat.resolve(names)[0])
        if plan.missing():
            raise DevError(f"{plan.tag} ({', '.join(plan.profiles)}) is not built; `dev image build --profiles "
                           f"{','.join(names)}` first, or give --image")
        image = plan.tag
    return run_checks(cfg, cat, image, names)


def run_checks(cfg, cat, image, names, report=None):
    """Run the checks of the named profiles in a disposable, offline,
    read-only container of image. Returns 0 if all pass."""
    failed = 0
    for n in names:
        for c in cat.profiles[n].checks:
            argv = ["run", "--rm", "--log-driver=none", "--network=none", "--cap-drop=ALL",
                    "--security-opt=no-new-privileges", "--read-only", "--tmpfs", "/tmp:rw,nosuid,nodev,size=512m",
                    "--userns=keep-id:uid=1000,gid=1000", "--user", "1000:1000", "--passwd=false",
                    "--http-proxy=false", "--env", "HOME=/tmp", "--entrypoint", "/bin/bash", image, "-lc", c["run"]]
            p = podman.podman(argv, check=False, timeout=600)
            ok = p.returncode == 0
            detail = "" if ok else clean(((p.stdout or b"") + (p.stderr or b"")).decode(errors="replace").strip()[-300:])
            if report:
                report.add("PASS" if ok else "FAIL", f"profile {n}: {c['name']}", detail)
            else:
                print(f"[{'PASS' if ok else 'FAIL'}] {n}: {c['name']}" + (f": {detail}" if detail else ""))
            failed += 0 if ok else 1
    return 1 if failed else 0


# ---------------------------------------------------------------------------
# dev requirements
# ---------------------------------------------------------------------------

def cmd_requirements(cfg, reg, resolve, args, yes=False):
    ap = _parser("requirements")
    ap.add_argument("words", nargs="*", metavar="[approve|reset] [PROJECT]")
    ap.add_argument("--file", help="validate a descriptor file and show what it resolves to")
    ap.add_argument("--yes", "-y", action="store_true")
    ns = ap.parse_args(args)
    words = list(ns.words)
    action = words.pop(0) if words and words[0] in ("approve", "reset", "show") else "show"
    if len(words) > 1:
        raise DevError("usage: dev requirements [approve|reset] [PROJECT] | dev requirements --file PATH")
    cat = load_catalog(cfg)
    if ns.file:
        path = os.path.abspath(ns.file)
        data = desc.read_beneath(os.path.dirname(path), os.path.basename(path))
        if data is None:
            raise DevError(f"{path} does not exist")
        d = desc.parse(data, cat, path)
        closure, why = cat.resolve(d.profiles + cfg.policy["environment"]["implicit"])
        print(f"{path}: valid (version {d.version})")
        print(f"requested  {', '.join(d.profiles) or 'none'}")
        print(f"resolves   {', '.join(closure)} (with the implicit {', '.join(cfg.policy['environment']['implicit'])})")
        return 0
    rec, _ = resolve(cfg, reg, words[0] if words else None, init_ok=False, any_state=True)
    settings = ProjectSettings(cfg)
    _, _, req = requirements_for(cfg, rec, catalog=cat, settings=settings)
    name = _name(rec)
    if action == "reset":
        if not rec.get("environment"):
            info(f"{name} has no recorded approval")
            return 0
        if not (ns.yes or yes) and not confirm(f"Forget the approved requirements of {name}? Without a descriptor or "
                                              "host selection it returns to the legacy image.", default=False):
            raise DevError("cancelled")
        reqs.reset(reg, rec)
        info(f"{name}: approvals cleared (applies at the next container start)")
        return 0
    print(f"project      {rec['id']} ({name})")
    buf = io.StringIO()
    reqs.describe(req, cat, buf, rec)
    sys.stdout.write(buf.getvalue())
    if action == "show":
        return 0
    if not req.needs_approval:
        info("nothing to approve")
        return 0
    if not (ns.yes or yes):
        if not sys.stdin.isatty():
            raise DevError("approval needs a terminal (or --yes, typed by you on the host)")
        if not confirm(f"Approve these requirements for {name}?", default=False):
            raise DevError("not approved; nothing changed")
    reqs.approve(reg, rec, req)
    _, _, req = requirements_for(cfg, rec, catalog=cat, settings=settings)
    info(f"{name}: approved. Effective at the next container start: {', '.join(req.profiles)}")
    return 0


# ---------------------------------------------------------------------------
# dev image
# ---------------------------------------------------------------------------

def _versions(image):
    p = podman.podman(["run", "--rm", "--log-driver=none", "--network=none", "--entrypoint", "/bin/cat", image,
                       "/opt/dev-podman/versions.txt"], check=False, timeout=120)
    return (p.stdout or b"").decode(errors="replace").splitlines()


def _project_plans(cfg, reg, cat):
    """{project id: (rec, Requirements, Plan or None)} for every registered project."""
    settings = ProjectSettings(cfg)
    out = {}
    for rec in reg.all():
        try:
            _, _, req = requirements_for(cfg, rec, catalog=cat, settings=settings)
            plan = images.Plan(cfg, cat, req.profiles, req.effective_versions) if req.mode == "profiles" else None
        except DevError as e:
            warn(f"{_name(rec)}: {clean(e)}")
            continue
        out[rec["id"]] = (rec, req, plan)
    return out


def cmd_image(cfg, reg, resolve, args):
    ap = _parser("image")
    ap.add_argument("words", nargs="*", metavar="[build] [PROJECT]")
    ap.add_argument("--profiles", help="comma-separated profiles instead of a project's (with the implicit ones)")
    ap.add_argument("--no-implicit", action="store_true", help="with --profiles: leave out the implicit profiles")
    ap.add_argument("--no-cache", action="store_true")
    ap.add_argument("--verbose", "-v", action="store_true", help="with build: stream the build output")
    ns = ap.parse_args(args)
    words = list(ns.words)
    build = bool(words) and words[0] == "build"
    if build:
        words.pop(0)
    cat = load_catalog(cfg)
    rec = req = None
    if ns.profiles:
        if words:
            raise DevError("give either PROJECT or --profiles")
        names = [x for x in ns.profiles.split(",") if x]
        if not ns.no_implicit:
            names += cfg.policy["environment"]["implicit"]
        profiles = cat.resolve(names)[0]
        plan = images.Plan(cfg, cat, profiles)
    else:
        rec, _ = resolve(cfg, reg, words[0] if words else None, init_ok=False, any_state=True)
        _, _, req = requirements_for(cfg, rec, catalog=cat)
        if req.mode == "legacy":
            img = cfg.policy["container"]["image"]
            print(f"project      {rec['id']} ({_name(rec)})\nenvironment  legacy image {img} "
                  f"({podman.image_id(img)[:12] if podman.image_id(img) else 'missing'}); built by `dev rebuild`")
            print("             add a .devpod.toml or a projects.toml `profiles` entry to use profiles")
            return 0
        plan = images.Plan(cfg, cat, req.profiles, req.effective_versions)
    if build:
        t0 = time.monotonic()
        images.ensure(cfg, plan, no_cache=ns.no_cache, stream=ns.verbose)
        info(f"{plan.tag} ready ({time.monotonic() - t0:.0f}s)")
        return 0
    missing = plan.missing()
    if rec:
        print(f"project      {rec['id']} ({_name(rec)})")
        if req.needs_approval:
            print("requirements changes are pending approval (`dev requirements`)")
    print(f"profiles     {', '.join(plan.profiles)}")
    if plan.versions:
        print("versions     " + ", ".join(f"{k}={v}" for k, v in sorted(plan.versions.items())))
    im = podman.inspect("image", plan.tag) if not missing else None
    if im:
        print(f"image        {plan.tag}  ({im['Id'][:12]}, {human_bytes(im.get('Size', 0))}, created {im.get('Created', '?')[:19]})")
        print("rebuild      not needed: every input is unchanged")
    else:
        print(f"image        {plan.tag}  NOT BUILT")
        print("rebuild      needed for: " + ", ".join(f"{s.kind} {s.name}" for s in missing)
              + f"  (`dev image build{' ' + _name(rec) if rec else ' --profiles ' + ns.profiles}`)")
        if rec and (rec.get("images") or {}).get("current") and rec["images"]["current"] != plan.tag:
            print(f"last used    {rec['images']['current']} (its inputs or requirements changed since)")
    if rec:
        st = podman.container_state(rec["id"])
        if st and st["running"]:
            same = st["labels"].get("devpod.env") == plan.id
            print(f"container    running on {'the same image' if same else 'another image: ' + (st['labels'].get('devpod.env') or 'legacy') + ' (the new one applies after `dev stop`)'}")
        else:
            print("container    not running")
    plans = _project_plans(cfg, reg, cat)
    same = [_name(r) for r, _, p in plans.values() if p and p.id == plan.id and (not rec or r["id"] != rec["id"])]
    print(f"shared with  {', '.join(same) or 'no other project'} (same image)")
    prefix = []
    for r, _, p in plans.values():
        if not p or (rec and r["id"] == rec["id"]) or p.id == plan.id:
            continue
        common = [a.name for a, b in zip(plan.layers, p.layers) if a.id == b.id]
        if common:
            prefix.append(f"{_name(r)} ({common[0]}..{common[-1]})")
    if prefix:
        print(f"layers with  {', '.join(prefix)}")
    if im:
        print("contents (/opt/dev-podman/versions.txt)")
        for line in _versions(plan.tag):
            print(f"  {clean(line)}")
    return 0


# ---------------------------------------------------------------------------
# dev images
# ---------------------------------------------------------------------------

def _current_tags(cfg, reg, cat):
    current, previous, builders, layers = {}, {}, set(), set()
    for rec, req, plan in _project_plans(cfg, reg, cat).values():
        name = _name(rec)
        if plan:
            current.setdefault(plan.tag, []).append(name)
            builders |= {s.id for s in plan.builders.values()}
            layers |= {s.id for s in plan.layers}
        hist = rec.get("images") or {}
        for key, dest in (("current", current), ("previous", previous)):
            if hist.get(key) and (not plan or hist[key] != plan.tag):
                dest.setdefault(hist[key], []).append(name + (" (recorded)" if key == "current" else ""))
    try:
        helper = images.Plan(cfg, cat, ["base"], nvim="none", shell="none")
        current.setdefault(helper.tag, []).append("isolated helper")
        layers |= {s.id for s in helper.layers}
        builders |= {s.id for s in helper.builders.values()}
    except DevError:
        pass
    return ({k: ", ".join(v) for k, v in current.items()}, {k: ", ".join(v) for k, v in previous.items()},
            builders, layers)


def cmd_images(cfg, reg, args):
    ap = _parser("images")
    ap.add_argument("action", nargs="?", choices=["list", "prune"], default="list")
    ap.add_argument("--usage", action="store_true", help="measure shared and unique storage (slow)")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--yes", "-y", action="store_true")
    ns = ap.parse_args(args)
    cat = load_catalog(cfg)
    current, previous, builders, layers = _current_tags(cfg, reg, cat)
    if ns.action == "prune":
        remove, kept, stale = images.prune_candidates(cfg, current, previous, builders, layers)
        for im, why in kept:
            print(f"keep    {im['tags'][0]:<48} {why}")
        for im in remove:
            print(f"remove  {im['tags'][0]:<48} {im['kind']} {im['chain'] or ''} {human_bytes(im['size'])}")
        for t in stale:
            print(f"untag   {t:<48} leftover temporary build tag")
        if not remove and not stale:
            info("nothing to remove")
            return 0
        if ns.dry_run:
            info(f"dry run: {len(remove)} image(s) would be removed, {len(stale)} temporary tag(s) untagged")
            return 0
        if not ns.yes and not confirm(f"Remove {len(remove)} image(s) and {len(stale)} temporary tag(s) listed above?",
                                      default=False):
            raise DevError("cancelled")
        for t in stale:
            podman.podman(["untag", t, t], check=False)
        removed, failed = images.remove_images(remove)
        info(f"removed {len(removed)} image(s) (including their own build-cache steps)"
             + (f"; could not untag {', '.join(failed)}" if failed else ""))
        return 1 if failed else 0
    owned = images.owned_images(cfg)
    build_repo = images.repos(cfg)["build"] + ":"
    usage = images.df_usage() if ns.usage else {}
    in_use = images.container_image_ids()
    by_kind = {}
    for im in owned:
        by_kind.setdefault(im["kind"], []).append(im)
    for kind, title in (("env", "ENVIRONMENTS"), ("layer", "PROFILE LAYERS"), ("builder", "BUILDERS")):
        rows = sorted(by_kind.get(kind, []), key=lambda i: i["created"] or 0)
        if not rows:
            continue
        print(title)
        for im in rows:
            tag = next((t for t in im["tags"] if not t.startswith(build_repo)), im["tags"][0])
            u = usage.get(im["id"][:12])
            size = (f"{human_bytes(u[0])} (unique {human_bytes(u[2])})" if u else human_bytes(im["size"]))
            users = []
            if im["id"] in in_use:
                users.append("container")
            if tag in current:
                users.append(current[tag])
            elif tag in previous:
                users.append("previous: " + previous[tag])
            label = im["chain"] if kind != "builder" else im["labels"].get("devpod.profile", "")
            print(f"  {tag:<44} {label:<56} {size:>26}  {'; '.join(users) or 'unused'}")
    temp = [t for im in owned for t in im["tags"] if t.startswith(build_repo)]
    if temp:
        print(f"TEMPORARY BUILD TAGS: {len(temp)} (removed by `dev images prune` unless a build is running)")
    legacy_repo = cfg.policy["container"]["image"].rsplit(":", 1)[0]
    p = podman.podman(["images", "--format", "json", legacy_repo], check=False)
    legacy = json.loads(p.stdout or b"[]")
    if legacy:
        tags = sorted(n for i in legacy for n in (i.get("Names") or []))
        rec_tags = [t for t in tags if ":recovery-" in t]
        print(f"LEGACY {legacy_repo}: {len(legacy)} image(s), {len(tags)} tag(s) (never pruned by dev)"
              + (f"; recovery: {', '.join(rec_tags)}" if rec_tags else ""))
        if usage:
            for i in legacy:
                u = usage.get(i["Id"][:12])
                if u:
                    print(f"  {i['Id'][:12]} {', '.join(n.rsplit(':', 1)[1] for n in i['Names'])[:60]:<60} "
                          f"{human_bytes(u[0])} (unique {human_bytes(u[2])})")
    if not ns.usage:
        print("\nSizes are image sizes (shared layers counted in each); `dev images --usage` measures unique storage.")
    return 0
