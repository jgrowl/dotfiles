"""The trusted profile catalog: loading, validation and dependency resolution.

The catalog lives in ~/.config/dev-podman/profiles/ (chezmoi-managed, host
only). It is trusted; project descriptors only select names from it (see
descriptor.py). Resolution is deterministic: the requested names plus their
transitive requirements, sorted by the catalog's global `order`.
"""

import hashlib
import json
import os
import re
import stat
import tomllib

from .util import DevError

NAME_RE = re.compile(r"^[a-z][a-z0-9-]{0,31}$")
VALUE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}( [A-Za-z0-9][A-Za-z0-9._+-]{0,63}){0,7}$")
ARG_RE = re.compile(r"^[A-Z][A-Z0-9_]{0,63}$")
CATALOG_SCHEMA = 1
PROFILE_KEYS = {"description", "requires", "conflicts", "builders", "components", "versions", "checks", "variant"}
VARIANT_KEYS = {"arg", "default", "allowed", "description"}
MAX_FILE = 1 << 20


class CatalogError(DevError):
    pass


class Profile:
    def __init__(self, name, path, data):
        self.name = name
        self.path = path
        self.description = data.get("description", "")
        self.requires = list(data.get("requires", []))
        self.conflicts = list(data.get("conflicts", []))
        self.builders = list(data.get("builders", []))
        self.components = list(data.get("components", []))
        self.versions = dict(data.get("versions", {}))
        self.checks = list(data.get("checks", []))
        self.variant = data.get("variant")

    @property
    def containerfile(self):
        return os.path.join(self.path, "Containerfile")


def _load_toml(path, what):
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        raise CatalogError(f"{what}: {path} is missing") from None
    if not stat.S_ISREG(st.st_mode) or st.st_size > MAX_FILE:
        raise CatalogError(f"{what}: {path} is not a regular file of reasonable size")
    try:
        with open(path, "rb") as f:
            return tomllib.load(f)
    except (tomllib.TOMLDecodeError, UnicodeDecodeError) as e:
        raise CatalogError(f"{what}: {path}: {e}") from e


def _str_list(v, where, pattern=None):
    if not isinstance(v, list) or not all(isinstance(x, str) for x in v):
        raise CatalogError(f"{where} must be a list of strings")
    if pattern is not None:
        bad = [x for x in v if not pattern.match(x)]
        if bad:
            raise CatalogError(f"{where}: invalid name(s) {', '.join(bad)}")
    return v


def tree_digest(root, skip=()):
    """Digest of a directory's regular files and symlinks (names, modes, bytes).
    skip: top-level file names left out."""
    h = hashlib.sha256()
    for dirpath, dirnames, files in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in (".git", "__pycache__"))
        for f in sorted(files):
            if dirpath == root and f in skip:
                continue
            p = os.path.join(dirpath, f)
            rel = os.path.relpath(p, root)
            st = os.lstat(p)
            if stat.S_ISLNK(st.st_mode):
                h.update(b"L\0" + rel.encode() + b"\0" + os.readlink(p).encode() + b"\0")
            elif stat.S_ISREG(st.st_mode):
                with open(p, "rb") as fh:
                    h.update(b"F\0" + rel.encode() + b"\0" + str(st.st_mode & 0o111 != 0).encode() + b"\0"
                             + hashlib.sha256(fh.read()).digest())
    return h.hexdigest()


class Catalog:
    def __init__(self, root, builders_root):
        self.root = root
        self.builders_root = builders_root
        data = _load_toml(os.path.join(root, "catalog.toml"), "profile catalog")
        unknown = set(data) - {"schema", "debian_image", "architectures", "order", "builders"}
        if unknown:
            raise CatalogError(f"catalog.toml: unknown key(s) {', '.join(sorted(unknown))}")
        if data.get("schema") != CATALOG_SCHEMA:
            raise CatalogError(f"catalog.toml: schema {data.get('schema')!r} is not supported (expected {CATALOG_SCHEMA})")
        self.debian_image = data.get("debian_image", "")
        if not re.match(r"^[a-z0-9./-]+(:[A-Za-z0-9._-]+)?@sha256:[0-9a-f]{64}$", self.debian_image):
            raise CatalogError("catalog.toml: debian_image must be a registry reference pinned by @sha256 digest")
        self.architectures = _str_list(data.get("architectures", []), "catalog.toml architectures")
        self.order = _str_list(data.get("order", []), "catalog.toml order", NAME_RE)
        if len(set(self.order)) != len(self.order):
            raise CatalogError("catalog.toml: order lists a profile twice")
        self.builder_defs = data.get("builders", {})
        if not isinstance(self.builder_defs, dict) or not all(NAME_RE.match(b) for b in self.builder_defs):
            raise CatalogError("catalog.toml: [builders.NAME] tables with valid names expected")
        for b in self.builder_defs:
            if not os.path.isfile(os.path.join(builders_root, b, "Containerfile")):
                raise CatalogError(f"builder {b}: {builders_root}/{b}/Containerfile is missing")
        present = sorted(d for d in os.listdir(root) if os.path.isdir(os.path.join(root, d)))
        unlisted = [d for d in present if d not in self.order]
        if unlisted:
            raise CatalogError(f"catalog: profile directories not in `order`: {', '.join(unlisted)}")
        self.profiles = {}
        for name in self.order:
            path = os.path.join(root, name)
            if not os.path.isdir(path) or os.path.islink(path):
                raise CatalogError(f"profile {name} is listed in `order` but {path} is not a directory")
            self.profiles[name] = self._load_profile(name, path)
        self._check_graph()

    def _load_profile(self, name, path):
        where = f"profile {name}"
        data = _load_toml(os.path.join(path, "profile.toml"), where)
        unknown = set(data) - PROFILE_KEYS
        if unknown:
            raise CatalogError(f"{where}: unknown key(s) {', '.join(sorted(unknown))}")
        if not isinstance(data.get("description"), str) or not data["description"]:
            raise CatalogError(f"{where}: description is required")
        for key in ("requires", "conflicts", "builders"):
            _str_list(data.get(key, []), f"{where} {key}", NAME_RE)
        _str_list(data.get("components", []), f"{where} components")
        vers = data.get("versions", {})
        if not isinstance(vers, dict) or not all(re.match(r"^[a-z][a-z0-9_]{0,39}$", k) and isinstance(v, str)
                                                  for k, v in vers.items()):
            raise CatalogError(f"{where}: [versions] maps lower_case names to shell commands")
        checks = data.get("checks", [])
        if not isinstance(checks, list) or not all(isinstance(c, dict) and set(c) == {"name", "run"}
                                                   and all(isinstance(x, str) for x in c.values()) for c in checks):
            raise CatalogError(f"{where}: each [[checks]] entry needs exactly name and run")
        var = data.get("variant")
        if var is not None:
            if not isinstance(var, dict) or set(var) - VARIANT_KEYS or not {"arg", "default", "allowed"} <= set(var):
                raise CatalogError(f"{where}: [variant] needs arg, default and allowed")
            if not ARG_RE.match(str(var["arg"])):
                raise CatalogError(f"{where}: variant arg {var['arg']!r} is not a build-argument name")
            allowed = _str_list(var["allowed"], f"{where} variant allowed", VALUE_RE)
            if var["default"] not in allowed:
                raise CatalogError(f"{where}: variant default is not in allowed")
        for b in data.get("builders", []):
            if b not in self.builder_defs:
                raise CatalogError(f"{where}: unknown builder {b}")
        cf = os.path.join(path, "Containerfile")
        if not os.path.isfile(cf) or os.path.islink(cf):
            raise CatalogError(f"{where}: Containerfile is missing")
        with open(cf, encoding="utf-8") as f:
            text = f.read()
        if not re.search(r"^FROM \$\{DEVPOD_PARENT\}\s*$", text, re.M):
            raise CatalogError(f"{where}: the Containerfile's final stage must be `FROM ${{DEVPOD_PARENT}}`")
        finals = [m for m in re.finditer(r"^FROM\s+(\S+)", text, re.M)]
        if finals[-1].group(1) != "${DEVPOD_PARENT}":
            raise CatalogError(f"{where}: the last FROM must be ${{DEVPOD_PARENT}}")
        return Profile(name, path, data)

    def _check_graph(self):
        pos = {n: i for i, n in enumerate(self.order)}
        for p in self.profiles.values():
            for dep in p.requires + p.conflicts:
                if dep not in self.profiles:
                    raise CatalogError(f"profile {p.name} refers to unknown profile {dep}")
        # Cycles first (clearer than an ordering complaint).
        state = {}

        def visit(n, path):
            if state.get(n) == 1:
                cyc = path[path.index(n):] + [n]
                raise CatalogError("profile dependency cycle: " + " -> ".join(cyc))
            if state.get(n) == 2:
                return
            state[n] = 1
            for d in self.profiles[n].requires:
                visit(d, path + [n])
            state[n] = 2

        for n in self.order:
            visit(n, [])
        for p in self.profiles.values():
            for dep in p.requires:
                if pos[dep] > pos[p.name]:
                    raise CatalogError(f"catalog order: {p.name} must come after {dep}, which it requires")
        if self.order and self.order[0] != "base":
            raise CatalogError("catalog order must start with base")
        if self.order and self.profiles["base"].requires:
            raise CatalogError("base cannot require other profiles")

    # -- resolution ------------------------------------------------------------

    def resolve(self, requested):
        """(ordered profile names, {name: reason}) for a set of requested names.

        reason is 'requested' or 'required by X'. Raises CatalogError for
        unknown names and conflicts."""
        unknown = sorted(set(requested) - set(self.profiles))
        if unknown:
            raise CatalogError(f"unknown profile(s): {', '.join(unknown)} (known: {', '.join(self.order)})")
        why = {}
        stack = [(n, "requested") for n in sorted(set(requested))]
        stack.append(("base", "always included"))
        while stack:
            n, reason = stack.pop()
            if n in why:
                continue
            why[n] = reason
            for d in self.profiles[n].requires:
                stack.append((d, f"required by {n}"))
        chosen = [n for n in self.order if n in why]
        for n in chosen:
            for c in self.profiles[n].conflicts:
                if c in why:
                    raise CatalogError(f"profiles {n} and {c} cannot be combined (declared conflict)")
        return chosen, why

    def closure_of(self, name):
        return self.resolve([name])[0]

    def variant_value(self, name, requested=None):
        var = self.profiles[name].variant
        if not var:
            if requested is not None:
                raise CatalogError(f"profile {name} has no selectable version")
            return None
        if requested is None:
            return var["default"]
        if requested not in var["allowed"]:
            raise CatalogError(f"version {requested!r} of {name} is not in the catalog's allowed list "
                               f"({', '.join(var['allowed'])})")
        return requested

    def profile_digest(self, name):
        """Build inputs of a profile's layer: the fragment's files and the
        profile.toml settings that change the build (builders, variant).
        Descriptions, components, checks and version probes do not, so
        editing them rebuilds nothing (probes are part of the overlay)."""
        p = self.profiles[name]
        extra = json.dumps({"builders": sorted(p.builders), "variant": p.variant}, sort_keys=True)
        return hashlib.sha256((tree_digest(p.path, skip=("profile.toml",)) + extra).encode()).hexdigest()

    def builder_digest(self, name):
        return tree_digest(os.path.join(self.builders_root, name))


def load(cfg):
    return Catalog(cfg.profiles_dir, cfg.builders_dir)
