"""Project Git identities and GitHub credentials (host policy).

Configuration lives in the machine-local ~/.config/dev-podman/projects.toml
(host only, never mounted; a project's .devpod.toml can set none of it):

    [git.identities.work]
    name = "Work Name"
    email = "work@example.com"

    [github.credentials.work]
    reference = "op://Vault/Item/token"   # 1Password reference (never a value)
    owners = ["work-acct"]                 # accounts (or "owner/repo") it is offered for
    ssh_aliases = ["github-work"]         # host SSH aliases rewritten to https://github.com/
    lifetime = "12h"                      # how long the container keeps it (5m .. 7d)
    auto_login = true                     # load it when an interactive session starts

    [projects.myproj]
    git_identity = "work"
    github_credential = "work"

Identity: every container gets a launcher-written Git configuration, mounted
read-only at /run/devpod/git/config and used as Git's global configuration
(GIT_CONFIG_GLOBAL). It includes the home volume's own ~/.gitconfig and
~/.config/git/config first, then sets the project identity (if any) and
user.useConfigOnly, so an identity left in the home (the host identity older
launchers seeded) never overrides the project's. Repository-local user.* and
GIT_AUTHOR_*/GIT_COMMITTER_* still win, as explicit choices. The file is
rewritten at every session start, so identity changes apply without a restart.

GitHub: the token is resolved on the host (the LLM resolver, normally the
1Password CLI, one prompt) and written to the stdin of a helper in the
container, which stores it in Git's own credential-cache daemon (memory,
socket on /tmp; gone when the container stops or the lifetime ends). Git
reaches it only through /opt/dev-podman/bin/git-credential-devpod, configured
at Git's command scope (container environment), so repository configuration
cannot add other helpers; the helper answers only for https://github.com/ and
the credential's owners. The value never appears in arguments, environment,
files, images, labels, logs or checkpoints. Anything running as the container
user can still ask the cache for it while it is loaded: GitHub's token
permissions are the real boundary.
"""

import os
import re
import subprocess
import sys

from . import podman
from .config import sanitized_env
from .util import DevError, atomic_write, info, warn

GIT_DIR_IN_CONTAINER = "/run/devpod/git"
GIT_CONFIG_IN_CONTAINER = GIT_DIR_IN_CONTAINER + "/config"
HELPER = "/opt/dev-podman/bin/git-credential-devpod"
USERNAME = "x-access-token"
# Version of the container-side Git setup; part of the devpod.git label.
FORMAT = "1"

NAME_RE = re.compile(r"^[a-z][a-z0-9-]{0,31}$")
OP_REF_RE = re.compile(r"^op://[^\s{}\"\\]+$")
GH_NAME_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$")
REPO_RE = re.compile(r"^[A-Za-z0-9._-]{1,100}$")
ALIAS_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$")
EMAIL_RE = re.compile(r"^[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,190}\.[A-Za-z]{2,63}$")
PERSON_RE = re.compile(r"^[^\x00-\x1f\x7f\"\\<>]{1,100}$")
LIFETIME_RE = re.compile(r"^([0-9]{1,4})([mhd])$")
TOKEN_RE = re.compile(r"^[A-Za-z0-9_]{20,255}$")
IDENTITY_KEYS = {"name", "email"}
CREDENTIAL_KEYS = {"provider", "reference", "owners", "ssh_aliases", "lifetime", "auto_login", "description"}


def parse_lifetime(text):
    m = LIFETIME_RE.match(str(text))
    if not m:
        raise ValueError
    secs = int(m.group(1)) * {"m": 60, "h": 3600, "d": 86400}[m.group(2)]
    if not 300 <= secs <= 7 * 86400:
        raise ValueError
    return secs


class Identity:
    def __init__(self, name, d, where):
        if not isinstance(d, dict) or set(d) != IDENTITY_KEYS:
            raise DevError(f"{where}: [git.identities.{name}] needs exactly name and email")
        if not isinstance(d["name"], str) or not PERSON_RE.match(d["name"]) or d["name"].strip() != d["name"]:
            raise DevError(f"{where}: [git.identities.{name}] name must be plain text (no quotes, backslashes, "
                           "angle brackets or control characters)")
        if not isinstance(d["email"], str) or not EMAIL_RE.match(d["email"]):
            raise DevError(f"{where}: [git.identities.{name}] email is not a plain address")
        self.key, self.name, self.email = name, d["name"], d["email"]


class Credential:
    def __init__(self, name, d, where):
        w = f"{where}: [github.credentials.{name}]"
        if not isinstance(d, dict) or set(d) - CREDENTIAL_KEYS:
            raise DevError(f"{w} allows only {', '.join(sorted(CREDENTIAL_KEYS))}")
        if d.get("provider", "1password") != "1password":
            raise DevError(f"{w}: provider must be \"1password\"")
        ref = d.get("reference")
        if not isinstance(ref, str) or not OP_REF_RE.match(ref):
            raise DevError(f"{w}: reference must be a 1Password op:// reference (never a token)")
        owners = d.get("owners")
        if not isinstance(owners, list) or not owners or not all(isinstance(o, str) for o in owners):
            raise DevError(f"{w}: owners must list the GitHub accounts (or owner/repo) it is for")
        for o in owners:
            parts = o.split("/")
            if not (GH_NAME_RE.match(parts[0]) and (len(parts) == 1 or (len(parts) == 2 and REPO_RE.match(parts[1])
                                                                        and parts[1] not in (".", "..")))):
                raise DevError(f"{w}: owner {o!r} must be ACCOUNT or ACCOUNT/REPOSITORY")
        aliases = d.get("ssh_aliases", [])
        if not isinstance(aliases, list) or not all(isinstance(a, str) and ALIAS_RE.match(a) for a in aliases):
            raise DevError(f"{w}: ssh_aliases must be a list of SSH host alias names")
        if "github.com" in aliases:
            raise DevError(f"{w}: github.com is always rewritten; list only aliases")
        try:
            self.lifetime = parse_lifetime(d.get("lifetime", "12h"))
        except ValueError:
            raise DevError(f"{w}: lifetime must be like 30m, 12h or 2d (5m to 7d)") from None
        if not isinstance(d.get("auto_login", True), bool):
            raise DevError(f"{w}: auto_login must be true or false")
        if not isinstance(d.get("description", ""), str):
            raise DevError(f"{w}: description must be text")
        self.key, self.reference = name, ref
        self.owners = [o.lower() for o in owners]
        self.ssh_aliases = list(aliases)
        self.auto_login = d.get("auto_login", True)


def parse_sections(data, where):
    """Validate the [git] and [github] sections of projects.toml.
    Returns ({identity name: Identity}, {credential name: Credential})."""
    git, gh = data.get("git", {}), data.get("github", {})
    if not isinstance(git, dict) or set(git) - {"identities"}:
        raise DevError(f"{where}: [git] allows only identities")
    if not isinstance(gh, dict) or set(gh) - {"credentials"}:
        raise DevError(f"{where}: [github] allows only credentials")
    ids, creds = {}, {}
    for name, d in (git.get("identities") or {}).items():
        if not NAME_RE.match(name):
            raise DevError(f"{where}: bad identity name {name!r}")
        ids[name] = Identity(name, d, where)
    for name, d in (gh.get("credentials") or {}).items():
        if not NAME_RE.match(name):
            raise DevError(f"{where}: bad credential name {name!r}")
        creds[name] = Credential(name, d, where)
    return ids, creds


def validate_project(name, e, ids, creds, where):
    w = f"{where} [projects.{name}]"
    if "git_identity" in e and e["git_identity"] not in ids:
        raise DevError(f"{w}: git_identity {e['git_identity']!r} is not defined in [git.identities]")
    if "github_credential" in e and e["github_credential"] not in creds:
        raise DevError(f"{w}: github_credential {e['github_credential']!r} is not defined in [github.credentials]")


class ProjectGit:
    """The Git identity and GitHub credential of one project (or none)."""

    def __init__(self, settings, rec):
        _, e = settings.entry(rec)
        self.rec = rec
        self.identity = settings.identities.get(e.get("git_identity")) if e.get("git_identity") else None
        self.credential = settings.credentials.get(e.get("github_credential")) if e.get("github_credential") else None

    @property
    def label(self):
        """devpod.git label: what needs a container restart to change."""
        return FORMAT + (",github" if self.credential else "")

    def config_text(self):
        alias = (self.rec.get("aliases") or [self.rec["id"]])[0]
        lines = ["# Written by the dev-podman launcher from host policy (projects.toml) for "
                 f"project {alias}.", "# Read-only here; it is Git's global configuration (GIT_CONFIG_GLOBAL).",
                 "# Your own settings: ~/.config/git/config or ~/.gitconfig (included first).",
                 "[include]", "\tpath = /home/dev/.gitconfig", "\tpath = /home/dev/.config/git/config",
                 "[user]", "\tuseConfigOnly = true"]
        if self.identity:
            lines += [f"\tname = {self.identity.name}", f"\temail = {self.identity.email}"]
        lines += ["[devpod]", f"\tproject = {alias}",
                  f"\tidentity = {self.identity.key if self.identity else ''}",
                  f"\tgithubCredential = {self.credential.key if self.credential else ''}"]
        if self.credential:
            lines += [f"\tgithubOwner = {o}" for o in self.credential.owners]
            lines += ['[url "https://github.com/"]', "\tinsteadOf = git@github.com:", "\tinsteadOf = ssh://git@github.com/"]
            for a in self.credential.ssh_aliases:
                lines += [f"\tinsteadOf = git@{a}:", f"\tinsteadOf = ssh://git@{a}/"]
        return "\n".join(lines) + "\n"

    def container_env(self):
        """Environment of the container (non-secret; visible in podman inspect)."""
        env = {"GIT_CONFIG_GLOBAL": GIT_CONFIG_IN_CONTAINER}
        if self.credential:
            # Command scope: read after system, global and repository config,
            # so no repository can add a helper or drop this one.
            pairs = [("credential.helper", ""), ("credential.helper", HELPER),
                     ("credential.https://github.com.useHttpPath", "true")]
            env["GIT_CONFIG_COUNT"] = str(len(pairs))
            for i, (k, v) in enumerate(pairs):
                env[f"GIT_CONFIG_KEY_{i}"] = k
                env[f"GIT_CONFIG_VALUE_{i}"] = v
            env["GIT_TERMINAL_PROMPT"] = "0"
            env["CARGO_NET_GIT_FETCH_WITH_CLI"] = "true"
        return env


def host_dir(cfg, rec):
    return os.path.join(cfg.state_dir, "git", rec["id"])


def write_config(cfg, pg):
    """(Re)write the project's Git configuration on the host; returns its directory."""
    d = host_dir(cfg, pg.rec)
    os.makedirs(os.path.dirname(d), mode=0o700, exist_ok=True)
    os.makedirs(d, mode=0o700, exist_ok=True)
    path = os.path.join(d, "config")
    text = pg.config_text()
    try:
        with open(path, encoding="utf-8") as f:
            if f.read() == text:
                return d
    except FileNotFoundError:
        pass
    atomic_write(path, text, mode=0o600)
    return d


def mount_args(d):
    return ["--mount", f"type=bind,source={d},destination={GIT_DIR_IN_CONTAINER},ro=true,"
                       "bind-propagation=rprivate,nosuid,nodev,noexec"]


# ---------------------------------------------------------------------------
# Credentials in a running container
# ---------------------------------------------------------------------------

def _exec(pid, args, data=None, timeout=30):
    return subprocess.run([podman.PODMAN, "exec", "-i", podman.container_name(pid), HELPER, *args],
                          input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout,
                          env=sanitized_env())


def container_status(pid):
    """Cache state in the running container: dict (loaded, credential, expires) or None."""
    try:
        p = _exec(pid, ["devpod-status"])
    except (OSError, subprocess.TimeoutExpired):
        return None
    if p.returncode != 0:
        return None
    out = {}
    for line in p.stdout.decode(errors="replace").splitlines():
        k, _, v = line.partition("=")
        if k in ("loaded", "credential", "expires", "owners"):
            out[k] = v
    return out


def resolve_token(cfg, cred):
    """The credential's value, resolved on the host. Never printed."""
    from .llm import LLMConfig, op_inject
    resolver = LLMConfig(cfg).resolver
    info(f"resolving GitHub credential {cred.key} with 1Password on the host ...")
    got, why = op_inject(cfg, resolver, {"DEVPOD_GITHUB_TOKEN": cred.reference})
    if why:
        raise DevError(f"GitHub credential {cred.key} not available ({why})")
    token = got.get("DEVPOD_GITHUB_TOKEN", "").strip()
    if not TOKEN_RE.match(token):
        raise DevError(f"GitHub credential {cred.key}: the 1Password field does not hold a GitHub token "
                       "(expected letters, digits and underscores only; check the reference's field)")
    return token


def login(cfg, rec, pg):
    """Resolve the project's credential and load it into its running container."""
    if not pg.credential:
        raise DevError("no GitHub credential is assigned to this project (projects.toml github_credential)")
    st = podman.container_state(rec["id"])
    if not st or not st["running"]:
        raise DevError("the project's container is not running; start a session first (the credential lives "
                       "only in the running container)")
    if st["labels"].get("devpod.git") != pg.label:
        raise DevError("this container was started before GitHub access was configured for the project; "
                       "run `dev stop`, then start a session again")
    token = resolve_token(cfg, pg.credential)
    data = (token + "\n").encode()
    del token
    try:
        p = _exec(rec["id"], ["devpod-login", "--credential", pg.credential.key,
                              "--timeout", str(pg.credential.lifetime)], data=data)
    finally:
        del data
    if p.returncode != 0:
        raise DevError("loading the credential into the container failed: "
                       + p.stderr.decode(errors="replace").strip()[-300:])
    hours = pg.credential.lifetime / 3600
    info(f"GitHub credential {pg.credential.key} loaded into the container for "
         f"{hours:g} h (or until it stops, or `dev github logout`)")


def logout(rec):
    st = podman.container_state(rec["id"])
    if not st or not st["running"]:
        info("the container is not running: no credential is loaded")
        return
    p = _exec(rec["id"], ["devpod-logout"])
    if p.returncode != 0:
        raise DevError("clearing the credential failed: " + p.stderr.decode(errors="replace").strip()[-300:])
    info("GitHub credential cleared from the container")


def auto_login(cfg, rec, pg):
    """At the start of an interactive session: load the credential when it is
    assigned, allowed to load automatically and not loaded yet. Failures only
    warn: local work never depends on GitHub."""
    if not (pg.credential and pg.credential.auto_login and sys.stdin.isatty()):
        return
    st = podman.container_state(rec["id"])
    if not st or st["labels"].get("devpod.git") != pg.label or st["labels"].get("devpod.network") == "offline":
        return
    cs = container_status(rec["id"])
    if cs is None or cs.get("loaded") == "yes":
        return
    try:
        login(cfg, rec, pg)
    except DevError as e:
        warn(f"{e}. Local editing, tests and commits work as usual; `dev github login` retries.")


# ---------------------------------------------------------------------------
# dev github status|login|logout|remotes
# ---------------------------------------------------------------------------

URL_FORMS = (
    re.compile(r"^https://github\.com/(?P<path>[A-Za-z0-9-]+/[A-Za-z0-9._-]+?)(\.git)?/?$"),
    re.compile(r"^git@(?P<host>[A-Za-z0-9][A-Za-z0-9._-]*):(?P<path>[A-Za-z0-9-]+/[A-Za-z0-9._-]+?)(\.git)?$"),
    re.compile(r"^ssh://git@(?P<host>[A-Za-z0-9][A-Za-z0-9._-]*)/(?P<path>[A-Za-z0-9-]+/[A-Za-z0-9._-]+?)(\.git)?$"),
)


def classify_url(url, cred):
    """(https URL the container uses, None) or (None, why) for a remote URL."""
    for rx in URL_FORMS:
        m = rx.match(url)
        if not m:
            continue
        host = m.groupdict().get("host") or "github.com"
        if host != "github.com" and (not cred or host not in cred.ssh_aliases):
            return None, f"SSH host {host} is not a configured alias of github.com (ssh_aliases)"
        return f"https://github.com/{m.group('path')}.git", None
    return None, "not a supported GitHub URL form"


def original_origin(cfg, rec):
    """remote.origin.url of the original checkout, read in a network-less
    helper container (never by running Git on the host in that checkout)."""
    src = rec["source"]
    argv = [podman.PODMAN, "run", "--rm", "--log-driver=none", "--network=none", "--cap-drop=ALL",
            "--security-opt=no-new-privileges", "--read-only", "--userns=keep-id:uid=1000,gid=1000",
            "--user", "1000:1000", "--passwd=false", "--http-proxy=false", "--tmpfs", "/tmp:rw,nosuid,nodev,size=16m",
            "--env", "HOME=/tmp", "--env", "GIT_CONFIG_NOSYSTEM=1", "--env", "GIT_CONFIG_GLOBAL=/dev/null",
            "-v", f"{src}:{src}:ro,bind", "--entrypoint", "/usr/bin/git", podman.helper_image(cfg),
            "-c", "safe.directory=*", "-C", src, "config", "--get", "remote.origin.url"]
    p = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120, env=sanitized_env())
    url = p.stdout.decode(errors="replace").strip()
    if p.returncode != 0 or not url or "\n" in url or len(url) > 300:
        return None
    return url


def cmd_github(cfg, reg, resolve, rest):
    import argparse
    from .projects import ProjectSettings
    ap = argparse.ArgumentParser(prog="dev github")
    ap.add_argument("action", choices=["status", "login", "logout", "remotes"])
    ap.add_argument("project", nargs="?")
    ap.add_argument("--origin", help="remotes: URL for the checkout's origin (default: the original's)")
    ap.add_argument("--dry-run", action="store_true", help="remotes: show what would be added")
    ns = ap.parse_args(rest)
    rec, _ = resolve(cfg, reg, ns.project, init_ok=False)
    pg = ProjectGit(ProjectSettings(cfg), rec)
    alias = (rec.get("aliases") or [rec["id"]])[0]
    if ns.action == "login":
        login(cfg, rec, pg)
        return 0
    if ns.action == "logout":
        logout(rec)
        return 0
    st = podman.container_state(rec["id"])
    running = bool(st and st["running"])
    if ns.action == "remotes":
        if not running:
            raise DevError(f"start a session first (`dev shell {alias}`); remotes are set in the running container")
        url = ns.origin or original_origin(cfg, rec)
        args = []
        if url:
            if "@" in url.split("//", 1)[-1].split("/", 1)[0] and not url.startswith(("git@", "ssh://git@")):
                raise DevError("the origin URL carries user information (possibly a credential); refusing it")
            used, why = classify_url(url, pg.credential)
            if why:
                warn(f"origin {url}: {why}; it is added as is, but GitHub authentication will not apply to it")
            args = ["--origin", url]
        else:
            warn("the original checkout has no origin remote; only submodule remotes are added")
        cmd = [podman.PODMAN, "exec", "-i", "-w", rec["workspace"], podman.container_name(rec["id"]),
               "/opt/dev-podman/bin/devpod-git", "remotes", *args, *(["--dry-run"] if ns.dry_run else [])]
        return subprocess.run(cmd, env=sanitized_env()).returncode
    # status
    print(f"project      {rec['id']} ({alias})")
    if pg.identity:
        print(f"identity     {pg.identity.key}: {pg.identity.name} <{pg.identity.email}>  (projects.toml git_identity)")
    else:
        print("identity     none assigned: new containers refuse commits until `git_identity` is set "
              "(a home seeded by an older launcher may still supply one)")
    if pg.credential:
        c = pg.credential
        print(f"github       {c.key}: {c.reference}")
        print(f"             owners {', '.join(c.owners)}; SSH aliases {', '.join(c.ssh_aliases) or 'none'}; "
              f"lifetime {c.lifetime // 3600 if c.lifetime >= 3600 else c.lifetime // 60}"
              f"{'h' if c.lifetime >= 3600 else 'm'}; auto_login {'on' if c.auto_login else 'off'}")
    else:
        print("github       no credential assigned (projects.toml github_credential)")
    if not running:
        print("container    not running (a credential is only ever held by the running container)")
        return 0
    if st["labels"].get("devpod.git") != pg.label:
        print("container    started before the current Git/GitHub policy: `dev stop`, then start a session")
        return 0
    cs = container_status(rec["id"]) if pg.credential else None
    if pg.credential:
        if cs is None:
            print("credential   helper unavailable in this image (`dev image build`, then `dev stop`)")
        elif cs.get("loaded") == "yes":
            print(f"credential   loaded, until {cs.get('expires', '?')} (`dev github logout` clears it)")
        else:
            print(f"credential   not loaded (`dev github login {alias}`)")
    print(f"in container `devpod-git status` shows each repository's effective identity and remote rewriting")
    return 0
