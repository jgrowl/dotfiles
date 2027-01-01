"""Effective development requirements of a project, and their approval.

Sources, in precedence order (docs/dev-podman/decisions.md D1, D4):

1. `base`, always.
2. Host defaults: policy `environment.implicit` (normally the editor), or the
   project's projects.toml `implicit` if set. Trusted.
3. Project profiles: projects.toml `profiles` if set (trusted; the descriptor
   is then ignored), otherwise the checkout's `.devpod.toml` (untrusted; needs
   approval).
4. Ceilings: policy `environment.permitted` and projects.toml `permitted`.
   Nothing beyond them can be used, approved or not.

The approved set lives in the project's registry record (host only). A
profile or version that is effective but not approved and not trusted is
pending: the container starts without it (and without anything that needs
it) until the user approves it at a host terminal.

A project with no descriptor, no host selection and no approved environment
is a legacy project: it keeps the legacy image (policy container.image).
"""

import os
import time

from . import descriptor as desc
from .catalog import CatalogError
from .util import DevError, clean

# The profile set equivalent to the legacy image (image/Containerfile): used
# for its doctor checks and the equivalence test.
LEGACY_EQUIVALENT = ["base", "node", "native", "rust", "wasm", "web", "fonts", "browsers", "python-xml", "editor"]


class Requirements:
    def __init__(self):
        self.mode = "legacy"          # "legacy" | "profiles"
        self.source = "none"          # "descriptor" | "host" | "approved" | "none"
        self.descriptor_state = "absent"  # absent | valid | invalid | ignored | unread
        self.descriptor_problems = []
        self.descriptor_path = None
        self.descriptor = None
        self.implicit = []
        self.project_profiles = []    # from the descriptor or the host entry
        self.requested = {}           # name -> origin text
        self.wanted = []              # resolved closure of everything requested
        self.why = {}
        self.versions = {}            # effective selected versions (wanted)
        self.trusted = set()          # closure of host-side selections
        self.approved = set()
        self.approved_versions = {}
        self.pending = []             # [(name, reason)]
        self.pending_versions = []    # [(name, approved value, wanted value)]
        self.blocked = []             # requested names left out because they need a pending profile
        self.profiles = []            # what the container gets now (ordered)
        self.effective_versions = {}  # versions the container gets now
        self.errors = []              # ceiling violations and other hard errors
        self.notes = []

    @property
    def needs_approval(self):
        return bool(self.pending or self.pending_versions)

    def summary(self):
        return ", ".join(self.profiles) if self.mode == "profiles" else "legacy image"


def descriptor_location(cfg, rec, where):
    """(anchor, relative path, display path) of the descriptor to read."""
    if where == "source":
        return rec["source"], desc.FILENAME, os.path.join(rec["source"], desc.FILENAME)
    ws = rec["workspace"]
    # A live workspace is the original directory: read beneath / (no symlinks).
    root = "" if rec.get("live") else (rec.get("storage_root") or "/mnt/code")
    if not ws.startswith(root + "/"):
        raise DevError(f"workspace {ws} is not on {root}")
    rel = ws[len(root) + 1:] + "/" + desc.FILENAME
    return root or "/", rel, os.path.join(ws, desc.FILENAME)


def read_descriptor(cfg, rec, catalog, where="workspace"):
    """(state, Descriptor or None, problems, display path)."""
    anchor, rel, shown = descriptor_location(cfg, rec, where)
    try:
        data = desc.read_beneath(anchor, rel)
    except desc.DescriptorError as e:
        return "invalid", None, e.problems, shown
    except OSError as e:
        return "invalid", None, [f"cannot read: {e.strerror}"], shown
    if data is None:
        return "absent", None, [], shown
    try:
        return "valid", desc.parse(data, catalog), [], shown
    except desc.DescriptorError as e:
        return "invalid", None, e.problems, shown


def compute(cfg, catalog, settings, rec, where="workspace", descriptor_override=None):
    """Resolve the project's requirements. Never raises for a bad descriptor
    (it is reported in .descriptor_state/.descriptor_problems); raises
    DevError for trusted-configuration errors."""
    r = Requirements()
    key, entry = settings.entry(rec)
    env_rec = rec.get("environment") or {}
    r.approved = set(env_rec.get("approved", []))
    r.approved_versions = dict(env_rec.get("versions", {}))
    r.implicit = list(entry["implicit"]) if "implicit" in entry else list(cfg.policy["environment"]["implicit"])
    host_profiles = entry.get("profiles")
    host_versions = dict(entry.get("versions", {}))
    # Descriptor (read even when ignored, to report it).
    if descriptor_override is not None:
        state, d, problems, shown = descriptor_override
    else:
        state, d, problems, shown = read_descriptor(cfg, rec, catalog, where)
    r.descriptor_path, r.descriptor_problems = shown, problems
    r.descriptor = d
    if host_profiles is not None:
        r.descriptor_state = "ignored" if state != "absent" else "absent"
        if state != "absent":
            r.notes.append(f"{desc.FILENAME} is ignored: projects.toml [projects.{key}] selects the profiles")
        r.source = "host"
        r.project_profiles = list(host_profiles)
        versions = host_versions
    else:
        r.descriptor_state = state
        if state == "valid":
            r.source = "descriptor"
            r.project_profiles = list(d.profiles)
            versions = dict(d.versions)
        elif env_rec.get("approved"):
            r.source = "approved"
            approved_project = [n for n in env_rec.get("requested", []) if n in catalog.profiles]
            r.project_profiles = approved_project
            versions = dict(r.approved_versions)
            if state == "invalid":
                r.notes.append(f"{desc.FILENAME} was rejected; using the approved requirements")
            else:
                r.notes.append(f"no {desc.FILENAME}; using the approved requirements "
                               "(`dev requirements reset` returns the project to the legacy image)")
        else:
            if state == "invalid":
                r.notes.append(f"{desc.FILENAME} was rejected; the project keeps the legacy image")
            r.mode = "legacy"
            return r
    r.mode = "profiles"
    # Trusted configuration: unknown names here are configuration errors.
    for n in r.implicit + (r.project_profiles if r.source == "host" else []):
        if n not in catalog.profiles:
            raise DevError(f"host configuration selects unknown profile {n} "
                           f"({'projects.toml' if n in r.project_profiles else 'policy environment.implicit'})")
    for n in r.implicit:
        r.requested.setdefault(n, "host default (implicit)")
    origin = {"host": "projects.toml", "descriptor": desc.FILENAME, "approved": "approved earlier"}[r.source]
    for n in r.project_profiles:
        r.requested[n] = origin
    try:
        r.wanted, r.why = catalog.resolve(list(r.requested))
        r.versions = {n: catalog.variant_value(n, versions.get(n)) for n in r.wanted if catalog.profiles[n].variant}
    except CatalogError as e:
        if r.source == "host":
            raise
        r.errors.append(str(e))
        r.profiles = []
        return r
    # Ceilings.
    ceilings = [set(cfg.policy["environment"]["permitted"]), set(entry.get("permitted", []))]
    for i, c in enumerate(ceilings):
        if not c:
            continue
        c = c | {"base"}
        over = [n for n in r.wanted if n not in c]
        if over:
            where_c = "policy environment.permitted" if i == 0 else f"projects.toml [projects.{key}] permitted"
            r.errors.append(f"not permitted by {where_c}: " + ", ".join(f"{n} ({r.why[n]})" for n in over))
    if r.errors:
        r.profiles = []
        return r
    trusted_names = r.implicit + (r.project_profiles if r.source == "host" else [])
    r.trusted = set(catalog.resolve(trusted_names)[0])  # base is always trusted
    ok = r.approved | r.trusted
    r.pending = [(n, r.why[n]) for n in r.wanted if n not in ok]
    for n, v in r.versions.items():
        if n in r.trusted and r.source == "host":
            continue
        approved_v = r.approved_versions.get(n, catalog.variant_value(n))
        if v != approved_v:
            r.pending_versions.append((n, approved_v, v))
    pend = {n for n, _ in r.pending}
    usable = []
    for n in r.requested:
        closure = set(catalog.resolve([n])[0])
        if closure & pend:
            if n not in pend:
                r.blocked.append(n)
            continue
        usable.append(n)
    r.profiles = catalog.resolve(usable)[0]
    pv = {n for n, _, _ in r.pending_versions}
    r.effective_versions = {n: (r.approved_versions.get(n, catalog.variant_value(n)) if n in pv else v)
                            for n, v in r.versions.items() if n in r.profiles}
    return r


def approve(reg, rec, req):
    """Record the wanted set as approved (a ceiling: earlier approvals stay)."""
    env = dict(rec.get("environment") or {})
    env["approved"] = sorted(set(env.get("approved", [])) | set(req.wanted))
    versions = dict(env.get("versions", {}))
    versions.update(req.versions)
    env["versions"] = versions
    env["requested"] = sorted(req.project_profiles)
    env["approved_at"] = time.strftime("%Y-%m-%dT%H:%M:%S%z")
    env["approved_from"] = req.source
    hist = list(env.get("history", []))[-9:]
    hist.append({"at": env["approved_at"], "added": sorted(n for n, _ in req.pending),
                 "versions": {n: w for n, _, w in req.pending_versions}, "source": req.source})
    env["history"] = hist
    rec["environment"] = env
    reg.save(rec)
    return rec


def reset(reg, rec):
    rec.pop("environment", None)
    reg.save(rec)
    return rec


def describe(req, catalog, out, rec=None):
    """Human-readable explanation of the requirements and pending changes."""
    w = out.write
    if req.descriptor_state == "valid":
        w(f"descriptor   {clean(req.descriptor_path)} (version {req.descriptor.version}, valid)\n")
    elif req.descriptor_state == "invalid":
        w(f"descriptor   {clean(req.descriptor_path)}: REJECTED\n")
        for p in req.descriptor_problems:
            w(f"               - {clean(p)}\n")
    elif req.descriptor_state == "ignored":
        w(f"descriptor   {clean(req.descriptor_path)} (ignored: host selection takes precedence)\n")
    else:
        w(f"descriptor   none ({desc.FILENAME} not present)\n")
    for n in req.notes:
        w(f"note         {clean(n)}\n")
    if req.mode == "legacy":
        w("environment  legacy image (no descriptor, host selection or approved environment)\n")
        return
    w(f"source       {req.source}\n")
    w(f"implicit     {', '.join(req.implicit) or 'none'} (host default)\n")
    w(f"requested    {', '.join(req.project_profiles) or 'none'}\n")
    for e in req.errors:
        w(f"ERROR        {clean(e)}\n")
    if req.errors:
        return
    w(f"wanted       {', '.join(req.wanted)}\n")
    if req.versions:
        w("versions     " + ", ".join(f"{k}={v}" for k, v in sorted(req.versions.items())) + "\n")
    w(f"approved     {', '.join(n for n in catalog.order if n in req.approved) or 'none'}"
      + (f"  (at {rec['environment'].get('approved_at', '?')})" if rec and rec.get('environment') else "") + "\n")
    if req.pending or req.pending_versions:
        w("PENDING APPROVAL (the container starts without these until approved):\n")
        for n, why in req.pending:
            w(f"  + {n:<11} {why}: {catalog.profiles[n].description}\n")
        for n, old, new in req.pending_versions:
            w(f"  ~ {n:<11} version {old} -> {new}\n")
        if req.blocked:
            w(f"  (also waiting: {', '.join(req.blocked)}, which need the above)\n")
        w("  approve at a host terminal: dev requirements approve" + (f" {rec['aliases'][0]}" if rec and rec.get('aliases') else "") + "\n")
    w(f"effective    {', '.join(req.profiles)}\n")
