"""Project descriptor (.devpod.toml): untrusted input, read safely, validated strictly.

Schema 1 (docs: ARCHITECTURE.md, "Project descriptor"):

    version = 1

    [environment]
    profiles = ["rust", "browsers"]      # names from the trusted catalog
    versions = { browsers = "1.66.1" }   # optional, values from the catalog's allowed lists

Everything else is rejected. The file is read by the host launcher without
following symlinks in any path component below a trusted anchor directory,
only if it is a regular file of at most MAX_BYTES, and parsed with tomllib
(no code execution). Its strings only ever select catalog entries.
"""

import errno
import os
import re
import stat
import tomllib

from .util import DevError, clean

FILENAME = ".devpod.toml"
MAX_BYTES = 16 << 10
SCHEMA_VERSIONS = {1}
NAME_RE = re.compile(r"^[a-z][a-z0-9-]{0,31}$")
VALUE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$")
MAX_PROFILES = 32

# Keys people might try, with the reason they are not descriptor material.
HOST_ONLY = {
    "mounts": "mounts are host policy (projects.toml)",
    "volumes": "mounts are host policy (projects.toml)",
    "network": "network access is host policy (dev net)",
    "proxy": "network access is host policy (dev net)",
    "allow": "network access is host policy (dev net)",
    "env": "environment variables cannot be injected by a project",
    "environment_variables": "environment variables cannot be injected by a project",
    "build": "build instructions come only from the trusted catalog",
    "containerfile": "build instructions come only from the trusted catalog",
    "dockerfile": "build instructions come only from the trusted catalog",
    "image": "images come only from the trusted catalog",
    "packages": "packages come only from catalog profiles",
    "apt": "packages come only from catalog profiles",
    "run": "commands are not supported",
    "commands": "commands are not supported",
    "hooks": "hooks are not supported",
    "scripts": "scripts are not supported",
    "include": "file inclusion is not supported",
    "credentials": "credentials are host policy",
    "secrets": "credentials are host policy",
    "github": "GitHub credentials are host policy (projects.toml)",
    "github_credential": "GitHub credentials are host policy (projects.toml)",
    "token": "credentials are host policy",
    "git": "Git identities and credentials are host policy (projects.toml)",
    "git_identity": "Git identities are host policy (projects.toml)",
    "identity": "Git identities are host policy (projects.toml)",
    "memory": "resource limits are host policy (projects.toml)",
    "resources": "resource limits are host policy (projects.toml)",
    "capabilities": "container privileges are fixed by the launcher",
    "privileged": "container privileges are fixed by the launcher",
    "ports": "ports are chosen on the host (dev --port)",
}


class DescriptorError(DevError):
    def __init__(self, problems, path=None):
        self.problems = list(problems)
        self.path = path
        where = f"{path}: " if path else ""
        super().__init__(where + "; ".join(self.problems))


class Descriptor:
    def __init__(self, version, profiles, versions, digest_text):
        self.version = version
        self.profiles = profiles
        self.versions = versions
        self.digest_text = digest_text

    def normalized(self):
        """Comparable form: formatting, comments and order do not matter."""
        return {"version": self.version, "profiles": sorted(set(self.profiles)),
                "versions": dict(sorted(self.versions.items()))}


def read_beneath(anchor, rel, limit=MAX_BYTES):
    """Bytes of anchor/rel, or None if it does not exist.

    anchor is a trusted directory (opened normally). Every component of rel
    is opened relative to its parent with O_NOFOLLOW, directories with
    O_DIRECTORY, so a symlink anywhere below the anchor is refused rather
    than followed. The final file must be a regular file; it is opened with
    O_NONBLOCK so a FIFO cannot block the launcher, and at most limit bytes
    are accepted. Raises DescriptorError for anything unexpected."""
    parts = [p for p in rel.split("/") if p]
    if not parts or any(p in (".", "..") for p in parts):
        raise DescriptorError([f"unsafe relative path {rel!r}"])
    flags_dir = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
    fds = []
    try:
        fd = os.open(anchor, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        fds.append(fd)
        for comp in parts[:-1]:
            try:
                fd = os.open(comp, flags_dir, dir_fd=fd)
            except FileNotFoundError:
                return None
            except OSError as e:
                if e.errno in (errno.ELOOP, errno.ENOTDIR):
                    raise DescriptorError([f"path component {clean(comp)!r} is a symlink or not a directory"]) from None
                raise
            fds.append(fd)
        try:
            ffd = os.open(parts[-1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC | os.O_NOCTTY, dir_fd=fd)
        except FileNotFoundError:
            return None
        except OSError as e:
            if e.errno == errno.ELOOP:
                raise DescriptorError([f"{FILENAME} is a symlink (refused)"]) from None
            raise DescriptorError([f"cannot open {FILENAME}: {e.strerror}"]) from None
        fds.append(ffd)
        st = os.fstat(ffd)
        if not stat.S_ISREG(st.st_mode):
            raise DescriptorError([f"{FILENAME} is not a regular file"])
        if st.st_size > limit:
            raise DescriptorError([f"{FILENAME} is larger than {limit} bytes"])
        data = b""
        while len(data) <= limit:
            chunk = os.read(ffd, limit + 1 - len(data))
            if not chunk:
                break
            data += chunk
        if len(data) > limit:
            raise DescriptorError([f"{FILENAME} is larger than {limit} bytes"])
        return data
    finally:
        for f in reversed(fds):
            os.close(f)


def parse(data, catalog=None, path=None):
    """Validate descriptor bytes. With a catalog, also check names and
    versions against it. Returns a Descriptor or raises DescriptorError
    listing every problem found."""
    problems = []
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        raise DescriptorError(["not valid UTF-8"], path) from None
    if "\x00" in text:
        raise DescriptorError(["contains NUL bytes"], path)
    try:
        doc = tomllib.loads(text)
    except tomllib.TOMLDecodeError as e:
        raise DescriptorError([f"invalid TOML: {e}"], path) from None
    version = doc.get("version")
    if "version" not in doc:
        problems.append("`version` is required (this launcher supports version 1)")
    elif type(version) is not int or version not in SCHEMA_VERSIONS:
        problems.append(f"unsupported descriptor version {clean(repr(version))} (this launcher supports "
                        f"{', '.join(map(str, sorted(SCHEMA_VERSIONS)))}); update the launcher or the descriptor")
    for key in sorted(set(doc) - {"version", "environment"}):
        problems.append(_unknown(key, ""))
    env = doc.get("environment", {})
    profiles, versions = [], {}
    if not isinstance(env, dict):
        problems.append("`environment` must be a table")
        env = {}
    for key in sorted(set(env) - {"profiles", "versions"}):
        problems.append(_unknown(key, "environment."))
    raw = env.get("profiles", [])
    if not isinstance(raw, list):
        problems.append("`environment.profiles` must be a list of profile names")
        raw = []
    if len(raw) > MAX_PROFILES:
        problems.append(f"`environment.profiles` lists more than {MAX_PROFILES} entries")
    for p in raw[:MAX_PROFILES]:
        if not isinstance(p, str) or not NAME_RE.match(p):
            problems.append(f"invalid profile name {clean(repr(p))[:80]} (lower-case letters, digits, '-')")
        elif p in profiles:
            problems.append(f"profile {p} is listed twice")
        else:
            profiles.append(p)
    rv = env.get("versions", {})
    if not isinstance(rv, dict):
        problems.append("`environment.versions` must be a table of profile = \"version\"")
        rv = {}
    for k, v in rv.items():
        if not NAME_RE.match(k):
            problems.append(f"invalid profile name {clean(repr(k))[:80]} in environment.versions")
        elif not isinstance(v, str) or not VALUE_RE.match(v):
            problems.append(f"environment.versions.{k} must be a version string from the catalog")
        elif k not in profiles:
            problems.append(f"environment.versions.{k}: {k} is not in environment.profiles")
        else:
            versions[k] = v
    if catalog is not None and not problems:
        for p in profiles:
            if p not in catalog.profiles:
                problems.append(f"unknown profile {p} (available: {', '.join(n for n in catalog.order if n != 'base')})")
        for k, v in versions.items():
            if k in catalog.profiles:
                var = catalog.profiles[k].variant
                if not var:
                    problems.append(f"profile {k} has no selectable version")
                elif v not in var["allowed"]:
                    problems.append(f"version {v} of {k} is not supported (catalog allows: {', '.join(var['allowed'])})")
    if problems:
        raise DescriptorError(problems, path)
    return Descriptor(version, profiles, versions, text)


def _unknown(key, prefix):
    k = clean(key)[:60]
    base = key.lower()
    reason = HOST_ONLY.get(base)
    if reason:
        return f"`{prefix}{k}` is not allowed: {reason}"
    return f"unknown field `{prefix}{k}` (schema 1 allows version, environment.profiles, environment.versions)"
