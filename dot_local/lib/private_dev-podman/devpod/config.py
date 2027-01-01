"""Trusted host paths, policy and the sanitized execution environment."""

import os
import pwd
import tomllib

from .util import DevError, ensure_private_dir

PODMAN = "/usr/bin/podman"
FINDMNT = "/usr/bin/findmnt"
GIT = "/usr/bin/git"

DEFAULT_POLICY = {
    "storage": {
        "workspace_root": "/mnt/code/workspaces",
        "build_root": "/mnt/code/build",
        "source_roots": ["~/Code"],
        "exclude_prefixes": ["datasets", "data", "node_modules"],
        "keep_ignored_names": ["Cargo.lock"],
        "max_untracked_file_mib": 50,
        "max_export_gib": 64,
        "min_backup_free_gib": 20,
    },
    "container": {
        "image": "localhost/devpod:latest",
        "proxy_image": "localhost/devpod-proxy:latest",
        "tmp_size": "4g",
        "pids_limit": 8192,
        "memory": "auto",
        "stop_when_idle": True,
    },
    "network": {
        "mode": "proxy",
        "proxy_name": "devpod-proxy",
        "internal_network": "devpod-int",
        "egress_network": "devpod-egress",
        "subnet": "10.213.77.0/24",
        "proxy_ip": "10.213.77.2",
        "proxy_port": 3128,
    },
}


def home_dir():
    # The passwd entry, not $HOME: the launcher's own locations must not be
    # redirected by the environment.
    return pwd.getpwuid(os.getuid()).pw_dir


class Config:
    def __init__(self, config_dir=None, state_dir=None):
        home = home_dir()
        self.home = home
        self.config_dir = os.path.abspath(config_dir or os.environ.get("DEVPOD_CONFIG_DIR") or
                                          os.path.join(home, ".config", "dev-podman"))
        self.state_dir = os.path.abspath(state_dir or os.environ.get("DEVPOD_STATE_DIR") or
                                         os.path.join(home, ".local", "state", "dev-podman"))
        self.policy = self._load_policy()
        s = self.policy["storage"]
        self.workspace_root = s["workspace_root"].rstrip("/")
        self.build_root = s["build_root"].rstrip("/")
        self.source_roots = [os.path.realpath(home + p[1:] if p.startswith("~") else p)
                             for p in s["source_roots"]]
        self.drives_file = os.path.join(self.config_dir, "drives.toml")
        self.registry_dir = os.path.join(self.config_dir, "registry")
        self.allow_files = [os.path.join(self.config_dir, "network", "allow.txt"),
                            os.path.join(self.config_dir, "network", "allow.local.txt")]
        self.image_dir = os.path.join(self.config_dir, "image")
        self.proxy_dir = os.path.join(self.config_dir, "proxy")
        self.backups_dir = os.path.join(self.state_dir, "backups")
        self.exports_dir = os.path.join(self.state_dir, "exports")
        self.locks_dir = os.path.join(self.state_dir, "locks")
        self.sessions_dir = os.path.join(self.state_dir, "sessions")
        self.proxy_state_dir = os.path.join(self.state_dir, "proxy")
        self.build_ctx_dir = os.path.join(self.state_dir, "build-context")
        self.nvim_config_dir = os.path.join(home, ".config", "nvim")

    def _load_policy(self):
        policy = {k: dict(v) for k, v in DEFAULT_POLICY.items()}
        path = os.path.join(self.config_dir, "policy.toml")
        try:
            with open(path, "rb") as f:
                data = tomllib.load(f)
        except FileNotFoundError:
            data = {}
        except tomllib.TOMLDecodeError as e:
            raise DevError(f"{path}: {e}") from e
        for section, values in data.items():
            if section not in policy or not isinstance(values, dict):
                raise DevError(f"{path}: unknown section [{section}]")
            for k, v in values.items():
                if k not in policy[section]:
                    raise DevError(f"{path}: unknown key {section}.{k}")
                if type(v) is not type(policy[section][k]):
                    raise DevError(f"{path}: {section}.{k} has the wrong type")
                policy[section][k] = v
        return policy

    @property
    def drive_paths(self):
        return ["/mnt/code", "/mnt/data"]

    def ensure_state_dirs(self):
        for d in (self.state_dir, self.backups_dir, self.exports_dir, self.locks_dir,
                  self.sessions_dir, self.proxy_state_dir, self.registry_dir):
            ensure_private_dir(d)

    def check_host_paths_off_drives(self, drive_devs):
        """Refuse control or recovery storage that physically lives on a drive."""
        problems = []
        for label, p in (("config", self.config_dir), ("state", self.state_dir)):
            real = os.path.realpath(p)
            if real != os.path.abspath(p):
                problems.append(f"{label} directory {p} resolves through a symlink to {real}")
            for d in self.drive_paths:
                if real == d or real.startswith(d + "/"):
                    problems.append(f"{label} directory {p} is on {d}")
            probe = real
            while not os.path.exists(probe):
                probe = os.path.dirname(probe)
            if os.stat(probe).st_dev in drive_devs:
                problems.append(f"{label} directory {p} is on a development drive")
        return problems


def sanitized_env(extra=None):
    """Minimal environment for host subprocesses (podman, findmnt)."""
    env = {
        "PATH": "/usr/bin:/bin",
        "HOME": home_dir(),
        "LANG": "C.UTF-8",
        "USER": pwd.getpwuid(os.getuid()).pw_name,
    }
    runtime = os.environ.get("XDG_RUNTIME_DIR")
    if runtime and os.path.isdir(runtime) and os.stat(runtime).st_uid == os.getuid():
        env["XDG_RUNTIME_DIR"] = runtime
    else:
        env["XDG_RUNTIME_DIR"] = f"/run/user/{os.getuid()}"
    if extra:
        env.update(extra)
    return env
