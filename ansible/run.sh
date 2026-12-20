#!/usr/bin/env bash
set -euo pipefail

# Apply this machine's system configuration with ansible. Safe to run at any
# time: it installs missing packages only (never upgrades), never restarts
# sway, and installs the apt session guard plus `sysupgrade`. Usually run via
# `dotfiles-sync`, which also updates the repo and dotfiles first.
#
# Usage:
#   run.sh [-u USER] [--no-ask-pass] [--check|--dry-run] [--plan]
#
# Hardware is detected by scripts/detect-hardware.sh. Feature flags (desktop,
# gaming, dev, containers, ollama, vmHost) come from USER's chezmoi data; run
# `chezmoi init` first on a new machine. Without chezmoi data, all features
# default to off.

USER_ARG="${SUDO_USER:-$(id -un)}"

ASK_PASS_ARGS=(-K)
CHECK_ARGS=()
PLAN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    -u|--user)
      if [[ $# -lt 2 ]]; then
        echo "Missing argument for $1" >&2
        exit 2
      fi
      USER_ARG="$2"
      shift 2
      ;;

    --no-ask-pass)
      ASK_PASS_ARGS=()
      shift
      ;;

    --check|--dry-run)
      CHECK_ARGS=(--check --diff)
      shift
      ;;

    --plan)
      PLAN=1
      shift
      ;;

    -h|--help)
      cat <<EOF
Usage: $0 [OPTIONS]

Options:
  -u, --user USER     Configure for USER
                      Default: original sudo user or current user

  --no-ask-pass       Do not ask for privilege-escalation password

  --check
  --dry-run           Run Ansible in check mode and show diffs

  --plan              Show detected hardware, features, and missing
                      packages without changing anything (no sudo needed)

  -h, --help          Show this help
EOF
      exit 0
      ;;

    *)
      echo "Unknown argument: $1" >&2
      echo "Run '$0 --help' for usage." >&2
      exit 2
      ;;
  esac
done

# Move to the directory containing this script.
cd -- "$(dirname -- "$0")"

if ! command -v ansible-playbook >/dev/null 2>&1; then
  echo "ansible-playbook not found." >&2
  echo "Install it with: sudo apt install ansible" >&2
  exit 1
fi

# Prevent accidentally configuring the graphical session for root.
if [[ "$USER_ARG" == "root" ]]; then
  echo "Refusing to configure Sway for root." >&2
  echo "Specify the intended user explicitly, for example:" >&2
  echo "  $0 -u <user>" >&2
  exit 1
fi

# Run a command as USER_ARG, also when this script itself runs under sudo.
as_user() {
  if [[ "$(id -un)" == "$USER_ARG" ]]; then
    "$@"
  else
    sudo -u "$USER_ARG" -H -- "$@"
  fi
}

# Read feature flags from USER_ARG's chezmoi data into an extra-vars file.
VARS_FILE="$(mktemp)"
trap 'rm -f "$VARS_FILE"' EXIT
echo '{}' > "$VARS_FILE"

user_home="$(getent passwd "$USER_ARG" | cut -d: -f6)"
chezmoi_bin="$(command -v chezmoi || true)"
if [[ -z "$chezmoi_bin" && -x "$user_home/.local/bin/chezmoi" ]]; then
  chezmoi_bin="$user_home/.local/bin/chezmoi"
fi

if [[ -n "$chezmoi_bin" ]] && chezmoi_json="$(as_user "$chezmoi_bin" data --format json 2>/dev/null)"; then
  python3 -c '
import json, sys
d = json.load(sys.stdin)
keys = {"desktop": "desktop", "gaming": "gaming", "dev": "dev",
        "containers": "containers", "ollama": "ollama",
        "nvidia_compute": "nvidiaCompute", "vm_host": "vmHost"}
features = {k: bool(d.get(v, False)) for k, v in keys.items()}
json.dump({"machine_features": features}, open(sys.argv[1], "w"))
' "$VARS_FILE" <<<"$chezmoi_json"
else
  echo ">> chezmoi data not available for ${USER_ARG}; feature flags default to off." >&2
  echo ">> Run 'chezmoi init' first to choose features for this machine." >&2
fi

if (( PLAN )); then
  echo ">> PLAN: detecting hardware and listing missing packages (no changes)"
  ansible-playbook \
    -i hosts.ini \
    site.yml \
    --tags plan \
    -e ansible_become=false \
    -e "sway_user=${USER_ARG}" \
    -e "@${VARS_FILE}"
  exit
fi

echo ">> Running Ansible for user: ${USER_ARG}"

if (( ${#CHECK_ARGS[@]} )); then
  echo ">> DRY RUN: check mode enabled; no changes should normally be applied"
fi

ansible-playbook \
  -i hosts.ini \
  site.yml \
  -e "sway_user=${USER_ARG}" \
  -e "@${VARS_FILE}" \
  "${ASK_PASS_ARGS[@]}" \
  "${CHECK_ARGS[@]}"
