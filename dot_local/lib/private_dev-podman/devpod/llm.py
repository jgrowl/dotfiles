"""Host-side LLM credentials and local-model relays for `dev --llm`.

Configuration (host only, never mounted into containers):
  ~/.config/dev-podman/llm.toml        providers (chezmoi): 1Password references
  ~/.config/dev-podman/llm.local.toml  machine-local: default selection, file
                                       sources, local model relays

Secrets are resolved here, on the host, only for the Neovim session that asked
for them: 1Password references with one `op inject` call (its prompts use this
terminal; resolved values come back on a pipe), file sources read directly.
Values are written to a pipe inherited by `podman exec` and never appear in
arguments, the container's configuration, files or logs.
"""

import json
import os
import re
import secrets as pysecrets
import socket
import subprocess
import sys
import threading
import tomllib

from .config import sanitized_env
from .util import DevError, info, warn

ENV_RE = re.compile(r"^[A-Z][A-Z0-9_]{0,63}$")
NAME_RE = re.compile(r"^[a-z][a-z0-9-]{0,31}$")
HOST_RE = re.compile(r"^[A-Za-z0-9.-]{1,253}$")
OP_REF_RE = re.compile(r"^op://[^\s{}]+$")
# Never resolved into a container: these would change how Claude Code bills.
FORBIDDEN_ENV = {"ANTHROPIC_AUTH_TOKEN"}
# Environment the 1Password CLI may need to reach the desktop app and prompt.
OP_PASSTHROUGH = ("DBUS_SESSION_BUS_ADDRESS", "WAYLAND_DISPLAY", "DISPLAY", "XDG_SESSION_TYPE", "TERM")


class Provider:
    def __init__(self, name, d, home):
        self.name = name
        self.description = str(d.get("description", ""))
        self.env = d.get("env")
        self.op = d.get("op")
        self.file = d.get("file")
        self.container_file = d.get("container_file")
        self.relay = d.get("relay")
        if self.env is not None and (not isinstance(self.env, str) or not ENV_RE.match(self.env)
                                     or self.env in FORBIDDEN_ENV):
            raise DevError(f"llm provider {name}: bad env name")
        if self.op is not None and (not isinstance(self.op, str) or not OP_REF_RE.match(self.op)):
            raise DevError(f"llm provider {name}: `op` must be an op:// reference")
        if self.file is not None:
            if not isinstance(self.file, str):
                raise DevError(f"llm provider {name}: bad file")
            self.file = os.path.realpath(home + self.file[1:] if self.file.startswith("~") else self.file)
            if not self.file.startswith(home + "/"):
                raise DevError(f"llm provider {name}: file sources must be under the home directory")
        if (self.op or self.file) and not self.env:
            raise DevError(f"llm provider {name}: a secret needs an `env` name")
        if self.op and self.file:
            raise DevError(f"llm provider {name}: use either `op` or `file`")
        if self.container_file is not None and not (isinstance(self.container_file, str) and self.file):
            raise DevError(f"llm provider {name}: container_file needs a file source")
        if self.relay is not None:
            r = self.relay
            ok = (isinstance(r, dict) and isinstance(r.get("listen"), int) and 1024 <= r["listen"] <= 65535
                  and isinstance(r.get("port"), int) and 1 <= r["port"] <= 65535
                  and isinstance(r.get("host"), str) and HOST_RE.match(r["host"])
                  and (r.get("alias") is None or (isinstance(r["alias"], str) and HOST_RE.match(r["alias"]))))
            if not ok:
                raise DevError(f"llm provider {name}: relay needs listen (1024-65535), host, port[, alias]")

    @property
    def has_secret(self):
        return bool(self.op or self.file)


class LLMConfig:
    def __init__(self, cfg):
        self.cfg = cfg
        data = {}
        for name in ("llm.toml", "llm.local.toml"):
            path = os.path.join(cfg.config_dir, name)
            try:
                with open(path, "rb") as f:
                    d = tomllib.load(f)
            except FileNotFoundError:
                continue
            except tomllib.TOMLDecodeError as e:
                raise DevError(f"{path}: {e}") from e
            for k, v in d.items():
                if k == "provider":
                    for pname, pd in v.items():
                        data.setdefault("provider", {}).setdefault(pname, {}).update(pd)
                else:
                    data[k] = v
        self.resolver = data.get("resolver", "/usr/bin/op")
        if not isinstance(self.resolver, str) or not self.resolver.startswith("/"):
            raise DevError("llm.toml: resolver must be an absolute path")
        self.providers = {}
        for pname, pd in (data.get("provider") or {}).items():
            if not NAME_RE.match(pname):
                raise DevError(f"llm.toml: bad provider name {pname!r}")
            if pd.get("enabled", True) is False:
                continue
            self.providers[pname] = Provider(pname, pd, cfg.home)
        self.default = data.get("default", [])
        if not isinstance(self.default, list) or not all(isinstance(x, str) for x in self.default):
            raise DevError("llm.local.toml: default must be a list of provider names")
        ports = [p.relay["listen"] for p in self.providers.values() if p.relay]
        if len(ports) != len(set(ports)):
            raise DevError("llm.toml: two relays use the same listen port")

    def select(self, spec):
        """Provider list for a --llm value ('default', 'all', or a comma list)."""
        if spec in (None, "none"):
            return []
        if spec == "default":
            names = self.default
            if not names:
                raise DevError("no default LLM providers set (`default = [...]` in llm.local.toml); "
                               f"use --llm=NAME (configured: {', '.join(sorted(self.providers)) or 'none'})")
        elif spec == "all":
            names = sorted(self.providers)
        else:
            names = [n.strip() for n in spec.split(",") if n.strip()]
        unknown = [n for n in names if n not in self.providers]
        if unknown:
            raise DevError(f"unknown or unconfigured LLM provider(s): {', '.join(unknown)} "
                           f"(configured: {', '.join(sorted(self.providers)) or 'none'})")
        return [self.providers[n] for n in dict.fromkeys(names)]

    def relay_aliases(self):
        return sorted({p.relay["alias"] for p in self.providers.values() if p.relay and p.relay.get("alias")})


def _op_env():
    env = sanitized_env()
    for k, v in os.environ.items():
        if k.startswith("OP_") or k in OP_PASSTHROUGH:
            env[k] = v
    return env


def op_inject(cfg, resolver, refs, prefix="op-refs"):
    """Resolve {NAME: op:// reference} with one `inject` call of the 1Password
    CLI on the host (shared by LLM keys and GitHub credentials).

    Returns ({NAME: value}, None) or ({}, reason). The template file holds
    references only; values come back on a pipe and are never logged. The
    CLI's prompts use this terminal."""
    if not os.path.isfile(resolver) or not os.access(resolver, os.X_OK):
        return {}, f"the 1Password CLI ({resolver}) is not installed"
    tmp_dir = os.path.join(cfg.state_dir, "tmp")
    os.makedirs(tmp_dir, mode=0o700, exist_ok=True)
    tmpl = os.path.join(tmp_dir, f"{prefix}-{pysecrets.token_hex(6)}")
    fd = os.open(tmpl, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w") as f:
        for name, ref in refs.items():
            f.write(f"{name}={{{{ {ref} }}}}\n")
    try:
        proc = subprocess.run([resolver, "inject", "--in-file", tmpl], env=_op_env(),
                              stdin=None if sys.stdin.isatty() else subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=None, timeout=300)
        rc, out = proc.returncode, proc.stdout
    except KeyboardInterrupt:
        rc, out = -1, b""
        print(file=sys.stderr)
    except subprocess.TimeoutExpired:
        rc, out = -2, b""
    finally:
        os.unlink(tmpl)
    if rc != 0:
        return {}, {-1: "cancelled", -2: "timed out"}.get(rc, "1Password resolution failed or was cancelled")
    got = {}
    for line in out.decode("utf-8", "replace").split("\n"):
        k, sep, v = line.partition("=")
        if sep and k in refs:
            got[k] = v
    del out
    return got, None


def resolve(cfg, llm, chosen, explicit):
    """Resolve the chosen providers' secrets on the host.

    Returns (payload, usable providers). With `explicit`, any failure aborts;
    otherwise failing providers are skipped with a warning. Messages name
    providers only, never values.
    """
    env_values, file_values, failed = {}, {}, []
    op_items = [p for p in chosen if p.op]
    if op_items:
        info(f"resolving {', '.join(p.name for p in op_items)} with 1Password on the host ...")
        got, why = op_inject(cfg, llm.resolver, {p.env: p.op for p in op_items}, prefix="llm-refs")
        if why:
            failed += [(p, why) for p in op_items]
        else:
            for p in op_items:
                v = got.get(p.env, "")
                if not v or "{{" in v:
                    failed.append((p, "no value returned"))
                else:
                    env_values[p.env] = v
            del got
    for p in chosen:
        if not p.file:
            continue
        try:
            fd = os.open(p.file, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
            with os.fdopen(fd, "rb") as f:
                v = f.read(16384).decode("utf-8").strip()
        except (OSError, UnicodeDecodeError) as e:
            failed.append((p, f"key file unavailable ({getattr(e, 'strerror', None) or 'unreadable'})"))
            continue
        if not v or "\n" in v:
            failed.append((p, "key file empty or malformed"))
            continue
        env_values[p.env] = v
        if p.container_file:
            file_values[p.container_file] = v
    if failed:
        msg = "; ".join(f"{p.name}: {why}" for p, why in failed)
        if explicit:
            raise DevError(f"LLM credentials not available ({msg}). Nothing was started.")
        warn(f"continuing without some LLM providers ({msg})")
    bad = {p.name for p, _ in failed}
    usable = [p for p in chosen if p.name not in bad]
    # File-backed keys go only to CodeCompanion's `file:` lookup of the path
    # the Neovim configuration names; other keys to its os.getenv lookups.
    payload = {"providers": [p.name for p in usable],
               "env": {p.env: env_values[p.env] for p in usable if p.has_secret and not p.container_file},
               "files": file_values}
    return payload, usable


def doctor_rows(cfg):
    """(status, what, detail) rows about the LLM setup. Never resolves secrets."""
    rows = []
    try:
        llm = LLMConfig(cfg)
    except DevError as e:
        return [("FAIL", "LLM configuration", str(e))]
    if not llm.providers:
        return [("INFO", "LLM providers", "none configured")]
    rows.append(("INFO", "LLM providers", ", ".join(sorted(llm.providers))
                 + (f"; default for `dev`: {', '.join(llm.default)}" if llm.default else "; no default")))
    if any(p.op for p in llm.providers.values()):
        ok = os.path.isfile(llm.resolver) and os.access(llm.resolver, os.X_OK)
        rows.append(("PASS" if ok else "WARN", "1Password CLI on the host", llm.resolver if ok else "not found"))
    for p in llm.providers.values():
        if p.file:
            rows.append(("PASS" if os.path.isfile(p.file) else "WARN", f"key file for {p.name}",
                         "present" if os.path.isfile(p.file) else "missing (that provider will be skipped)"))
        if p.relay:
            r = p.relay
            try:
                socket.create_connection((r["host"], r["port"]), timeout=3).close()
                rows.append(("PASS", f"relay target for {p.name}", "reachable from the host"))
            except OSError:
                rows.append(("WARN", f"relay target for {p.name}", "not reachable from the host right now"))
    return rows


class RelayServer:
    """Host end of the local-model relay: connects only to configured targets."""

    def __init__(self, providers):
        self.targets = [(p.relay["host"], p.relay["port"]) for p in providers]
        self.host_sock, self.container_sock = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        self.thread = threading.Thread(target=self._run, daemon=True)

    def start(self):
        self.thread.start()

    def _run(self):
        s = self.host_sock
        while True:
            try:
                b = s.recv(1)
            except OSError:
                return
            if not b:
                return
            idx = b[0]
            conn = None
            if idx < len(self.targets):
                try:
                    conn = socket.create_connection(self.targets[idx], timeout=5)
                    conn.settimeout(None)
                except OSError:
                    conn = None
            try:
                if conn is not None:
                    socket.send_fds(s, [b"\x01"], [conn.fileno()])
                    conn.close()
                else:
                    s.sendall(b"\x00")
            except OSError:
                return

    def close(self):
        for sock in (self.host_sock, self.container_sock):
            try:
                sock.close()
            except OSError:
                pass


def secrets_pipe(payload):
    """A pipe whose read end carries the payload (fits the pipe buffer)."""
    data = json.dumps(payload).encode()
    if len(data) > 60000:
        raise DevError("LLM credential payload too large")
    r, w = os.pipe()
    try:
        os.write(w, data)
    finally:
        os.close(w)
    del data
    return r
