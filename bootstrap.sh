#!/usr/bin/env bash
# First-time setup of a fresh Debian machine. Run as your normal user (it uses
# sudo), either from a clone:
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
command -v sudo >/dev/null 2>&1 || die "sudo is not installed. As root run:
  apt install sudo && adduser $(id -un) sudo
then log out and back in, and re-run this script."
grep -qi '^ID=debian' /etc/os-release || die "this script expects Debian."

echo ">> Installing prerequisites (git, curl, ansible, chezmoi)"
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y git curl ansible chezmoi

if src="$(chezmoi source-path 2>/dev/null)" && [[ -d "$src/.git" ]]; then
  echo ">> chezmoi is already initialised at $src"
else
  echo ">> Cloning dotfiles from $REPO (answer this machine's questions)"
  chezmoi init "$REPO"
  src="$(chezmoi source-path)"
fi

echo ">> Applying dotfiles and system configuration"
# The source file is not executable itself; chezmoi sets the bit on deploy.
exec bash "$src/dot_local/bin/executable_dotfiles-sync" --no-pull
