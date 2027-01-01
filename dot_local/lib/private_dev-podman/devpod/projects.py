"""Per-project container settings: memory limit and read-only data mounts.

Machine-local file ~/.config/dev-podman/projects.toml (not managed by
chezmoi; read only by the host launcher, never mounted):

    [projects.myproj]              # a registered alias or project id
    memory = "40g"                 # "auto", "none" or a size (k, m, g)
    readonly_mounts = [
      { source = "~/Code/myproj/datasets/ephe", target = "/mnt/ro/ephe" },
    ]

The policy default (`container.memory`, normally "auto": half the host's
RAM) applies to projects without a `memory` entry. Swap is never added on
top (--memory-swap equals --memory), so a runaway build is killed inside the
container instead of pushing the host into swap. Changes apply when the
container next starts (`dev stop`, then start again).

Read-only mounts expose one host directory or file each, below /mnt/ro/,
mounted ro,nosuid,nodev,noexec without submounts. Home directories, the
whole of ~/.config, credential and key stores, browser profiles, the
launcher's own code and state, runtime sockets and system directories are
refused, and so is anything containing one of them.

Environment and isolation keys (host policy; a project's own descriptor can
never set them):

    profiles = ["rust"]            # host-side profile selection; the
                                   # descriptor is then ignored (trusted,
                                   # needs no approval)
    versions = { browsers = "1.66.1" }
    implicit = []                  # replaces policy environment.implicit
    permitted = ["rust", "wasm"]   # ceiling for this project (with the policy's)
    mounts = "project"             # "drives" (default: both drives whole) or
                                   # "project": only the checkout and build dir
    storage = "protected"          # checkout and build dir under the policy's
                                   # storage.protected_root instead of the drives,
                                   # out of reach of whole-drive containers
                                   # (needs mounts = "project"; fixed at init)
    data_drive = true              # with mounts = "project": also /mnt/data
    data_paths = ["/mnt/data/datasets"]   # or instead: just these directories below
                                   # /mnt/data, read/write at the same paths
    import_untracked = false       # leave untracked files out of the import
    workspace = "live"             # "copy" (default): an independent checkout,
                                   # checkpointed and reviewed; "live": the
                                   # original directory itself, mounted read/write
                                   # (needs mounts = "project"; fixed at init)
    live_git = "readwrite"         # live only: the top-level .git is mounted
                                   # "readonly" (default) or "readwrite"
    review_sensitive = ["dot_local/lib/**"]   # extra paths `dev review` flags
    git_identity = "work"          # a [git.identities.NAME] for commits (gitcfg.py)
    github_credential = "work"     # a [github.credentials.NAME] (gitcfg.py)

Top-level [git.identities.NAME] and [github.credentials.NAME] tables define
the identities and GitHub credentials (1Password references only) that
projects select; see gitcfg.py.
"""

import hashlib
import os
import re
import tomllib

from .util import DevError

SIZE_RE = re.compile(r"^([0-9]+)([kmg]?)$", re.I)
TARGET_RE = re.compile(r"^/mnt/ro(/[A-Za-z0-9][A-Za-z0-9._-]{0,63}){1,4}$")
MIN_MEMORY = 2 << 30
KEYS = {"memory", "readonly_mounts", "profiles", "versions", "implicit", "permitted", "mounts", "data_drive",
        "import_untracked", "review_sensitive", "storage", "data_paths", "git_identity", "github_credential",
        "workspace", "live_git"}
PROFILE_NAME_RE = re.compile(r"^[a-z][a-z0-9-]{0,31}$")
GLOB_RE = re.compile(r"^[A-Za-z0-9._*?/\[\]-]{1,200}$")


def parse_size(text):
    m = SIZE_RE.match(str(text).strip())
    if not m:
        raise DevError(f"invalid size {text!r} (use for example 24g or 16384m)")
    return int(m.group(1)) << {"": 0, "k": 10, "m": 20, "g": 30}[m.group(2).lower()]


def host_memory():
    with open("/proc/meminfo", encoding="ascii") as f:
        for line in f:
            if line.startswith("MemTotal:"):
                return int(line.split()[1]) * 1024
    raise DevError("cannot read MemTotal from /proc/meminfo")


def _human(n):
    return f"{n / (1 << 30):.0f} GiB" if n % (1 << 30) == 0 else f"{n / (1 << 30):.1f} GiB"


def _sensitive(home):
    rel = [".ssh", ".gnupg", ".config", ".local/share/keyrings", ".password-store", ".mozilla",
           ".local/state/dev-podman", ".local/lib/dev-podman", ".local/bin", ".docker", ".aws", ".azure",
           ".kube", ".op", ".cargo/credentials.toml", ".netrc", ".git-credentials", ".pki", ".claude",
           ".local/share/containers", ".var"]
    paths = [os.path.join(home, r) for r in rel]
    paths += ["/run", "/var/run", "/proc", "/sys", "/dev", "/etc", "/boot", "/root", "/tmp"]
    return [os.path.realpath(p) for p in paths]


def _inside(path, parent):
    return path == parent or path.startswith(parent.rstrip("/") + "/")


class ProjectSettings:
    def __init__(self, cfg):
        self.cfg = cfg
        self.path = os.path.join(cfg.config_dir, "projects.toml")
        try:
            with open(self.path, "rb") as f:
                data = tomllib.load(f)
        except FileNotFoundError:
            data = {}
        except tomllib.TOMLDecodeError as e:
            raise DevError(f"{self.path}: {e}") from e
        unknown = set(data) - {"projects", "git", "github"}
        if unknown:
            raise DevError(f"{self.path}: unknown section(s) {', '.join(sorted(unknown))}")
        from .gitcfg import parse_sections, validate_project
        self.identities, self.credentials = parse_sections(data, self.path)
        self.projects = data.get("projects", {})
        if not isinstance(self.projects, dict):
            raise DevError(f"{self.path}: [projects] must be a table")
        for name, entry in self.projects.items():
            if not isinstance(entry, dict) or set(entry) - KEYS:
                raise DevError(f"{self.path}: [projects.{name}] allows only {', '.join(sorted(KEYS))}")
            self._validate(name, entry)
            validate_project(name, entry, self.identities, self.credentials, self.path)

    def _validate(self, name, e):
        where = f"{self.path} [projects.{name}]"
        for key in ("profiles", "implicit", "permitted"):
            if key in e and (not isinstance(e[key], list)
                             or not all(isinstance(x, str) and PROFILE_NAME_RE.match(x) for x in e[key])):
                raise DevError(f"{where}: {key} must be a list of profile names")
        if "versions" in e and (not isinstance(e["versions"], dict)
                                or not all(isinstance(v, str) for v in e["versions"].values())):
            raise DevError(f"{where}: versions must be a table of profile = \"version\"")
        if e.get("storage", "drives") not in ("drives", "protected"):
            raise DevError(f"{where}: storage must be \"drives\" or \"protected\"")
        if e.get("storage") == "protected" and e.get("mounts") != "project":
            raise DevError(f"{where}: storage = \"protected\" needs mounts = \"project\" (a whole-drive mount "
                           "would defeat it)")
        if e.get("mounts", "drives") not in ("drives", "project"):
            raise DevError(f"{where}: mounts must be \"drives\" or \"project\"")
        for key in ("data_drive", "import_untracked"):
            if key in e and not isinstance(e[key], bool):
                raise DevError(f"{where}: {key} must be true or false")
        if "data_paths" in e:
            dp = e["data_paths"]
            if (not isinstance(dp, list) or not all(isinstance(x, str) and re.match(r"^/mnt/data(/[A-Za-z0-9._-]+){1,6}$", x)
                                                      and ".." not in x.split("/") for x in dp)):
                raise DevError(f"{where}: data_paths must be a list of directories below /mnt/data")
            if e.get("mounts", "drives") != "project" or e.get("data_drive"):
                raise DevError(f"{where}: data_paths needs mounts = \"project\" and replaces data_drive")
            for a in dp:
                for b in dp:
                    if a != b and b.startswith(a + "/"):
                        raise DevError(f"{where}: data_paths {a} and {b} overlap")
        if e.get("workspace", "copy") not in ("copy", "live"):
            raise DevError(f"{where}: workspace must be \"copy\" or \"live\"")
        if e.get("workspace") == "live" and e.get("mounts") != "project":
            raise DevError(f"{where}: workspace = \"live\" needs mounts = \"project\"")
        if "live_git" in e and (e.get("workspace") != "live" or e["live_git"] not in ("readonly", "readwrite")):
            raise DevError(f"{where}: live_git must be \"readonly\" or \"readwrite\", with workspace = \"live\"")
        if e.get("workspace") == "live" and "import_untracked" in e:
            raise DevError(f"{where}: import_untracked does not apply to workspace = \"live\" (nothing is "
                           "imported; every file in the original is visible)")
        if e.get("data_drive") and e.get("mounts", "drives") != "project":
            raise DevError(f"{where}: data_drive applies only with mounts = \"project\" (\"drives\" mounts both)")
        if "review_sensitive" in e and (not isinstance(e["review_sensitive"], list)
                                        or not all(isinstance(x, str) and GLOB_RE.match(x) for x in e["review_sensitive"])):
            raise DevError(f"{where}: review_sensitive must be a list of path globs")

    def entry(self, rec):
        for key in [rec["id"], *rec.get("aliases", [])]:
            if key in self.projects:
                return key, self.projects[key]
        return None, {}

    def storage(self, rec):
        _, e = self.entry(rec)
        return e.get("storage", "drives")

    def workspace(self, rec):
        """"copy" or "live" as the policy asks; a registered project's record
        (rec["live"]) is what counts, since the mode is fixed at init."""
        _, e = self.entry(rec)
        return e.get("workspace", "copy")

    def live_git(self, rec):
        _, e = self.entry(rec)
        return e.get("live_git", "readonly")

    def label_scope(self, rec):
        """What settings_label records besides memory and read-only mounts."""
        scope = (*self.mount_scope(rec), *self.data_paths(rec))
        return (*scope, f"live_git={self.live_git(rec)}") if rec.get("live") else scope

    def data_paths(self, rec):
        _, e = self.entry(rec)
        return list(e.get("data_paths", []))

    def mount_scope(self, rec):
        """("drives" | "project", with /mnt/data) for the project's container."""
        _, e = self.entry(rec)
        scope = e.get("mounts", "drives")
        return scope, (scope == "drives" or bool(e.get("data_drive")))

    def memory(self, rec):
        """(limit in bytes or None, description of where it came from)."""
        key, entry = self.entry(rec)
        if "memory" in entry:
            value, source = str(entry["memory"]), f"projects.toml [projects.{key}]"
        else:
            value, source = str(self.cfg.policy["container"]["memory"]), "policy container.memory"
        total = host_memory()
        if value == "none":
            return None, f"{source}: none"
        if value == "auto":
            limit = (total // 2) >> 30 << 30
            return limit, f"{source}: auto (half of {_human(total)} RAM)"
        limit = parse_size(value)
        if limit < MIN_MEMORY:
            raise DevError(f"{source}: memory {value} is below the minimum of 2g")
        if limit > total:
            raise DevError(f"{source}: memory {value} exceeds the host's {_human(total)}")
        return limit, f"{source}: {value}"

    def readonly_mounts(self, rec):
        """[(host realpath, container target)], validated."""
        key, entry = self.entry(rec)
        raw = entry.get("readonly_mounts", [])
        if not isinstance(raw, list):
            raise DevError(f"{self.path}: readonly_mounts must be a list")
        home = os.path.realpath(self.cfg.home)
        sensitive = _sensitive(self.cfg.home)
        out, targets = [], set()
        for m in raw:
            where = f"{self.path} [projects.{key}] readonly_mounts"
            if not isinstance(m, dict) or set(m) != {"source", "target"}:
                raise DevError(f"{where}: each entry needs exactly source and target")
            src, tgt = str(m["source"]), str(m["target"])
            if src.startswith("~"):
                src = self.cfg.home + src[1:]
            if not os.path.isabs(src):
                raise DevError(f"{where}: source {src!r} must be absolute or start with ~")
            real = os.path.realpath(src)
            if any(c in real for c in ",=\n"):
                raise DevError(f"{where}: source {src!r} contains ',' or '=' (not supported in mounts)")
            if not os.path.exists(real):
                raise DevError(f"{where}: source {src} does not exist")
            if real == "/" or _inside(home, real):
                raise DevError(f"{where}: {src} is or contains the home directory")
            for s in sensitive:
                if _inside(real, s) or _inside(s, real):
                    raise DevError(f"{where}: {src} is, or contains, a protected location ({s})")
            for d in self.cfg.drive_paths:
                if _inside(real, d) or _inside(d, real):
                    raise DevError(f"{where}: {src} overlaps {d}, which is already mounted")
            if not TARGET_RE.match(tgt) or tgt in targets:
                raise DevError(f"{where}: target {tgt!r} must be a unique path below /mnt/ro/")
            targets.add(tgt)
            out.append((real, tgt))
        return out


def unmatched_entries(cfg, reg):
    """[projects.NAME] entries naming no registered alias or id: their settings
    (mounts, storage, identity, credentials...) silently apply to nothing."""
    try:
        names = set(ProjectSettings(cfg).projects)
    except DevError:
        return []   # reported by the commands that use the file
    known = set()
    for rec in reg.all():
        known.add(rec["id"])
        known.update(rec.get("aliases", []))
    return sorted(names - known)


def settings_label(memory, mounts, scope=("drives", True)):
    """Short digest stored on the container to detect changed settings."""
    text = f"{memory or 'none'}|" + "|".join(f"{s}={t}" for s, t in mounts)
    if tuple(scope) != ("drives", True):
        text += "|scope=" + ",".join(str(x) for x in scope)
    return hashlib.sha256(text.encode()).hexdigest()[:16]


def describe(cfg, rec):
    ps = ProjectSettings(cfg)
    limit, src = ps.memory(rec)
    mounts = ps.readonly_mounts(rec)
    return limit, src, mounts
