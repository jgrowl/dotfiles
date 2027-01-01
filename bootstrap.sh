#!/usr/bin/env bash
# First-time setup of a fresh Debian machine. Run as your normal user, either
# from a clone:
#
#   ./bootstrap.sh
#
# or directly from GitHub:
#
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/jgrowl/dotfiles/main/bootstrap.sh)"
#
# It installs git, ansible and chezmoi, clones the dotfiles with chezmoi (asking
# this machine's feature questions), then runs dotfiles-sync to apply dotfiles
# and system configuration. Afterwards, keep the machine in sync with
# `dotfiles-sync` at any time.
#
# Assumes Debian with the apt sources already set (see README); NVIDIA
# machines also need the contrib/non-free components.
#
# Without sudo (a Debian install with a root password), it asks for the root
# password once through `su`, installs sudo and allows your user to use it.
#
# When the clone is over HTTPS from GitHub, pushes are set to go over SSH
# (fetches stay on HTTPS and need no credentials); see README "Pushing".
set -euo pipefail

die() { echo "bootstrap: $*" >&2; exit 1; }

# Prefer the clone this script is running from; otherwise the public repo.
# (When piped from curl there is no script file, so the current directory is
# never mistaken for the clone.)
script_dir=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
fi
if [[ -z "${DOTFILES_REPO:-}" && -n "$script_dir" && -d "$script_dir/ansible" ]] &&
  git -C "$script_dir" rev-parse --git-dir >/dev/null 2>&1; then
  DOTFILES_REPO="$(git -C "$script_dir" remote get-url origin 2>/dev/null || true)"
fi
REPO="${DOTFILES_REPO:-https://github.com/jgrowl/dotfiles.git}"

[[ $EUID -ne 0 ]] || die "run as your normal user, not root (it uses sudo)."
grep -qi '^ID=debian' /etc/os-release || die "this script expects Debian."

# Give this user sudo through root's password. Group membership only applies
# after the next login, so a sudoers.d rule makes sudo usable right away; it
# is equivalent to the sudo group and can be removed after logging in again.
user="$(id -un)"
if ! command -v sudo >/dev/null 2>&1 || ! id -nG "$user" | grep -qw sudo; then
  [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "unexpected user name '$user'; set up sudo by hand."
  command -v su >/dev/null 2>&1 || die "neither sudo nor su is available."
  echo ">> Setting up sudo for $user (enter the ROOT password)"
  su - root -c "set -e
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y sudo
    adduser $user sudo
    rule=/etc/sudoers.d/90-bootstrap-$user
    tmp=\$(mktemp)
    echo '$user ALL=(ALL:ALL) ALL' > \"\$tmp\"
    visudo -cqf \"\$tmp\"
    install -m 0440 -o root -g root \"\$tmp\" \"\$rule\"
    rm -f \"\$tmp\"" || die "setting up sudo as root failed."
fi

echo ">> Installing prerequisites (git, curl, ansible, chezmoi)"
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y git curl ansible chezmoi

if src="$(chezmoi source-path 2>/dev/null)" && [[ -d "$src/.git" ]]; then
  echo ">> chezmoi is already initialised at $src; updating it"
  # An older clone may predate dotfiles-sync; bring it up to date first.
  git -C "$src" pull --ff-only ||
    die "could not fast-forward $src (local changes or diverged); fix it and re-run."
else
  echo ">> Cloning dotfiles from $REPO (answer this machine's questions)"
  chezmoi init "$REPO"
  src="$(chezmoi source-path)"
fi

# Pull over HTTPS, push over SSH (the 1Password SSH agent, or a key).
origin="$(git -C "$src" remote get-url origin 2>/dev/null || true)"
if [[ "$origin" =~ ^https://github\.com/([^/]+/[^/]+)$ ]] &&
  ! git -C "$src" config --get remote.origin.pushurl >/dev/null; then
  path="${BASH_REMATCH[1]}"
  git -C "$src" remote set-url --push origin "git@github.com:${path%.git}.git"
  echo ">> Pushes go over SSH: $(git -C "$src" remote get-url --push origin)"
fi

echo ">> Applying dotfiles and system configuration"
# The source file is not executable itself; chezmoi sets the bit on deploy.
sync="$src/dot_local/bin/executable_dotfiles-sync"
[[ -f "$sync" ]] || die "$sync is missing; is $src a clone of the dotfiles repository?"
exec bash "$sync" --no-pull
