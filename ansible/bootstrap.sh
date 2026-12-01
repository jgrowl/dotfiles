#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   bootstrap.sh [-u USER] [--no-ask-pass] [--check|--dry-run]
#
# Defaults to the original login user when invoked via sudo,
# otherwise to the current user.

USER_ARG="${SUDO_USER:-$(id -un)}"

ASK_PASS_ARGS=(-K)
CHECK_ARGS=()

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

    -h|--help)
      cat <<EOF
Usage: $0 [OPTIONS]

Options:
  -u, --user USER     Configure for USER
                      Default: original sudo user or current user

  --no-ask-pass       Do not ask for privilege-escalation password

  --check
  --dry-run           Run Ansible in check mode and show diffs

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
  echo "  $0 -u jon" >&2
  exit 1
fi

echo ">> Running Ansible for user: ${USER_ARG}"

if (( ${#CHECK_ARGS[@]} )); then
  echo ">> DRY RUN: check mode enabled; no changes should normally be applied"
fi

ansible-playbook \
  -i hosts.ini \
  site.yml \
  -e "sway_user=${USER_ARG}" \
  "${ASK_PASS_ARGS[@]}" \
  "${CHECK_ARGS[@]}"

# #!/usr/bin/env bash
# set -euo pipefail
# 
# # Usage: bootstrap.sh [-u USER] [--no-ask-pass]
# # Defaults to the account you’re logged in as.
# USER_ARG="$(id -un)"
# ASK_PASS="-K"
# 
# while [[ $# -gt 0 ]]; do
#   case "$1" in
#     -u|--user) USER_ARG="$2"; shift 2 ;;
#     --no-ask-pass) ASK_PASS=""; shift ;;
#     -h|--help)
#       echo "Usage: $0 [-u USER] [--no-ask-pass]"
#       exit 0
#       ;;
#     *) echo "Unknown arg: $1" >&2; exit 2 ;;
#   esac
# done
# 
# # cd to this script’s directory (the ansible folder)
# cd "$(dirname "$0")"
# 
# # sanity checks
# command -v ansible-playbook >/dev/null || {
#   echo "ansible-playbook not found. Try: sudo apt install ansible" >&2
#   exit 1
# }
# 
# # Run the play
# echo ">> Running Ansible for user: ${USER_ARG}"
# # ansible-playbook ${ASK_PASS} playbooks/debian_unstable.yml -e "sway_user=${USER_ARG}"
# # ansible-playbook ${ASK_PASS} playbooks/sway.yml -e "sway_user=${USER_ARG}"
# #
# #
# #ansible-playbook -i hosts.ini site.yml -e "sway_user=${USER_ARG}" -e "sway_session_path=/usr/local/bin/sway-session" ${ASK_PASS}
# ansible-playbook -i hosts.ini site.yml -e "sway_user=${USER_ARG}" -e "sway_session_path=/usr/local/bin/sway-session" ${ASK_PASS}
# 
# 
# 
