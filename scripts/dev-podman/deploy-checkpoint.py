#!/usr/bin/python3 -I
"""Capture, verify and describe a rollback point before deploying dev-podman.

  deploy-checkpoint.py create             capture the current installation
  deploy-checkpoint.py verify DIR         restore DIR's archive into a scratch
                                          directory and compare it, file by
                                          file, with what it recorded

Captured into ~/.local/state/dev-podman/deploy-backups/<stamp>/ (0700,
files 0600; host-only launcher state, never mounted into containers):

  installed.tar     ~/.local/bin/dev, ~/.local/lib/dev-podman, ~/.config/dev-podman
                    (policy, catalog, image definitions, allowlists, registry,
                    projects.toml, drives.toml, llm.local.toml, switch checks)
  manifest.json     SHA-256 of every archived file
  images.json       every image's ID and tags (incl. recovery tags)
  containers.json   dev-podman containers: image, mounts, limits, labels and
                    the NAMES of environment variables (values are left out)
  podman.json       volumes and networks
  revision.txt      the dotfiles revision and working-tree state
  rollback.sh       the exact rollback (see its header)

Nothing here contains credentials: the launcher keeps none on disk, and the
LLM configuration holds 1Password references and key-file paths only.
Checkpoints, container homes, build directories and checkouts are not
copied: deployment does not touch them.
"""

import hashlib
import io
import json
import os
import pwd
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

HOME = pwd.getpwuid(os.getuid()).pw_dir
PATHS = [".local/bin/dev", ".local/lib/dev-podman", ".config/dev-podman"]
DEST = os.path.join(HOME, ".local", "state", "dev-podman", "deploy-backups")
REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
ENV = {"PATH": "/usr/bin:/bin", "HOME": HOME, "LANG": "C.UTF-8",
       "XDG_RUNTIME_DIR": os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")}

ROLLBACK = """#!/bin/sh
# Roll the dev-podman launcher back to the state captured in this directory.
# Run on the host (not in a container) after closing every dev session.
#   sh rollback.sh            dry run: show what would change
#   sh rollback.sh --apply    do it
# Moves the current launcher, library and ~/.config/dev-podman aside to
# *.rolled-back-<time> (nothing is deleted), restores the captured files,
# then copies the CURRENT registry records back over the captured ones, so
# projects keep their latest checkpoint pointers. Records of projects
# registered after the capture stay; the old launcher cannot start those
# that use protected storage (their checkouts and checkpoints are kept).
# projects.toml is restored as captured (absent if it was); the newer one is
# kept as projects.toml.rolled-back-<time>.
# Images, containers, volumes, checkpoints and checkouts are not touched.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
t=$(date +%Y%m%dT%H%M%S)
cd "$HOME"
if [ "${1:-}" != "--apply" ]; then
  echo "would move aside: .local/bin/dev .local/lib/dev-podman .config/dev-podman (suffix .rolled-back-$t)"
  echo "would restore from $here/installed.tar:"; tar -tf "$here/installed.tar" | head -20; echo "..."
  exit 0
fi
sha256sum -c --quiet "$here/installed.tar.sha256"
for p in .local/bin/dev .local/lib/dev-podman .config/dev-podman; do
  [ -e "$p" ] && mv "$p" "$p.rolled-back-$t"
done
tar -xpf "$here/installed.tar"
if [ -d ".config/dev-podman.rolled-back-$t/registry/projects" ]; then
  mkdir -p .config/dev-podman/registry/projects
  cp -p .config/dev-podman.rolled-back-$t/registry/projects/*.json .config/dev-podman/registry/projects/
fi
[ -e ".config/dev-podman.rolled-back-$t/projects.toml" ] && \\
  cp -p ".config/dev-podman.rolled-back-$t/projects.toml" ".config/dev-podman/projects.toml.rolled-back-$t"
echo "rolled back; the replaced files are in *.rolled-back-$t. Check: dev doctor"
"""


def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def podman_json(*args):
    p = subprocess.run(["/usr/bin/podman", *args], env=ENV, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    return json.loads(p.stdout or b"[]")


def write(path, data, mode=0o600):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    with os.fdopen(fd, "wb") as f:
        f.write(data if isinstance(data, bytes) else data.encode())


def create():
    os.makedirs(DEST, mode=0o700, exist_ok=True)
    d = os.path.join(DEST, time.strftime("%Y%m%dT%H%M%S"))
    os.mkdir(d, 0o700)
    manifest = {}
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.PAX_FORMAT) as tar:
        for rel in PATHS:
            full = os.path.join(HOME, rel)
            if not os.path.lexists(full):
                continue
            tar.add(full, arcname=rel, recursive=True,
                    filter=lambda ti: None if "__pycache__" in ti.name else ti)
            for dp, dn, fn in os.walk(full) if os.path.isdir(full) else [(os.path.dirname(full), [], [os.path.basename(full)])]:
                dn[:] = [x for x in dn if x != "__pycache__"]
                for f in fn:
                    p = os.path.join(dp, f)
                    if os.path.isfile(p) and not os.path.islink(p):
                        manifest[os.path.relpath(p, HOME)] = sha(p)
    write(os.path.join(d, "installed.tar"), buf.getvalue())
    write(os.path.join(d, "installed.tar.sha256"), f"{sha(os.path.join(d, 'installed.tar'))}  {d}/installed.tar\n")
    write(os.path.join(d, "manifest.json"), json.dumps(manifest, indent=1, sort_keys=True))
    imgs = [{"id": i["Id"], "names": i.get("Names") or []} for i in podman_json("images", "--format", "json")
            if i.get("Names")]
    write(os.path.join(d, "images.json"), json.dumps(imgs, indent=1))
    conts = []
    for c in podman_json("ps", "-a", "--format", "json"):
        name = (c.get("Names") or [""])[0]
        if not name.startswith("devpod-"):
            continue
        rec = podman_json("container", "inspect", name)[0]
        hc = rec.get("HostConfig", {})
        conts.append({"name": name, "image": rec.get("Image"), "image_name": rec.get("ImageName"),
                      "mounts": [{k: m.get(k) for k in ("Type", "Name", "Source", "Destination", "RW", "Options")}
                                 for m in rec.get("Mounts", [])],
                      "memory": hc.get("Memory"), "memory_swap": hc.get("MemorySwap"), "pids_limit": hc.get("PidsLimit"),
                      "cap_drop": hc.get("CapDrop"), "security_opt": hc.get("SecurityOpt"),
                      "readonly_rootfs": hc.get("ReadonlyRootfs"), "network_mode": hc.get("NetworkMode"),
                      "networks": sorted((rec.get("NetworkSettings", {}).get("Networks") or {}).keys()),
                      "labels": rec.get("Config", {}).get("Labels"),
                      "env_names": sorted(e.split("=", 1)[0] for e in rec.get("Config", {}).get("Env") or [])})
    write(os.path.join(d, "containers.json"), json.dumps(conts, indent=1))
    write(os.path.join(d, "podman.json"), json.dumps({
        "volumes": [v.get("Name") for v in podman_json("volume", "ls", "--format", "json")],
        "networks": [n.get("name") for n in podman_json("network", "ls", "--format", "json")]}, indent=1))
    g = lambda *a: subprocess.run(["/usr/bin/git", "-C", REPO, "-c", "core.hooksPath=/dev/null", *a], env=ENV,  # noqa: E731
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout.decode()
    write(os.path.join(d, "revision.txt"), f"HEAD {g('rev-parse', 'HEAD')}branch {g('branch', '--show-current')}\n"
          f"status:\n{g('status', '--short')}")
    write(os.path.join(d, "rollback.sh"), ROLLBACK, 0o700)
    print(d)
    print(f"{len(manifest)} files archived; {len(imgs)} tagged images; containers: {', '.join(c['name'] for c in conts)}")
    return d


def verify(d):
    """Extract into a scratch root and compare with the manifest."""
    manifest = json.load(open(os.path.join(d, "manifest.json")))
    with tempfile.TemporaryDirectory() as tmp:
        with tarfile.open(os.path.join(d, "installed.tar")) as tar:
            tar.extractall(tmp, filter="tar")
        bad = [rel for rel, h in manifest.items() if sha(os.path.join(tmp, rel)) != h]
        extra = []
        for dp, _, fn in os.walk(tmp):
            for f in fn:
                rel = os.path.relpath(os.path.join(dp, f), tmp)
                if rel not in manifest and not os.path.islink(os.path.join(dp, f)):
                    extra.append(rel)
        modes = {rel: oct(os.stat(os.path.join(tmp, rel)).st_mode & 0o777) for rel in
                 (".local/bin/dev", ".config/dev-podman/drives.toml") if os.path.exists(os.path.join(tmp, rel))}
    ok = not bad and not extra
    print(f"{'OK' if ok else 'MISMATCH'}: {len(manifest)} files restore identically"
          + (f"; differing: {bad[:5]}" if bad else "") + (f"; unexpected: {extra[:5]}" if extra else "")
          + f"; modes {modes}")
    return 0 if ok else 1


if __name__ == "__main__":
    if len(sys.argv) >= 2 and sys.argv[1] == "create":
        sys.exit(0 if create() else 1)
    if len(sys.argv) == 3 and sys.argv[1] == "verify":
        sys.exit(verify(sys.argv[2]))
    sys.exit(__doc__)
