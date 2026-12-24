#!/usr/bin/env bash
# ~/.local/bin/sway-start-swayidle.sh
set -euo pipefail

# ---- Config ----
LOCK_TIME="${LOCK_TIME:-3600}"                         # seconds to auto-lock
LOCK_DPMS_OFF_TIME="${LOCK_DPMS_OFF_TIME:-7200}"       # seconds to DPMS off
#DISABLE_DPMS="${DISABLE_DPMS:-0}"                      # 1 = do not DPMS off/on (no "sleep-ish" display power events)
DISABLE_DPMS="${DISABLE_DPMS:-1}"                      # 1 = do not DPMS off/on (no "sleep-ish" display power events)
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/sway"
LOG="$STATE_DIR/swayidle.log"
LOCKFILE="${XDG_RUNTIME_DIR:-/run/user/$UID}/swayidle.lock"

mkdir -p "$STATE_DIR"

# ---- Ensure runtime and session env ----
export XDG_SESSION_TYPE="${XDG_SESSION_TYPE:-wayland}"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$UID}"
export XDG_CURRENT_DESKTOP="${XDG_CURRENT_DESKTOP:-sway}"

# Prefer existing env; otherwise wait for and pick first live wayland socket
pick_wayland_display() {
  local i=0 max=50
  while (( i < max )); do
    if [[ -n "${WAYLAND_DISPLAY:-}" && -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]]; then
      return 0
    fi
    for s in "$XDG_RUNTIME_DIR"/wayland-*; do
      [[ -S "$s" ]] || continue
      export WAYLAND_DISPLAY="$(basename "$s")"
      return 0
    done
    sleep 0.2
    ((i++))
  done
  return 1
}

# Wait for responsive Sway IPC (avoids compositor races)
wait_for_ipc() {
  local i=0 max=50
  while (( i < max )); do
    if [[ -z "${SWAYSOCK:-}" ]]; then
      SWAYSOCK="$(ls "$XDG_RUNTIME_DIR"/sway-ipc.*.sock 2>/dev/null | head -n1 || true)"
      export SWAYSOCK
    fi
    if [[ -n "${SWAYSOCK:-}" && -S "$SWAYSOCK" ]]; then
      if swaymsg -t get_version >/dev/null 2>&1; then
        return 0
      fi
    fi
    sleep 0.2
    ((i++))
  done
  return 1
}

# Resolve sockets
pick_wayland_display || { echo "[swayidle] no WAYLAND_DISPLAY" >>"$LOG"; exit 1; }
wait_for_ipc || { echo "[swayidle] sway IPC not ready" >>"$LOG"; exit 1; }

# ---- single instance guard ----
exec 9>"$LOCKFILE"
if ! flock -n 9; then
  echo "[swayidle] already running" >>"$LOG"
  exit 0
fi

# Optional: clean up stale swaylock instances before starting
pkill -x swaylock || true

# ---- build swayidle command ----
CMD=(/usr/bin/swayidle -w)

# Always support locking
CMD+=(lock '/usr/bin/swaylock -f')
CMD+=(timeout "$LOCK_TIME" '/usr/bin/swaylock -f')
CMD+=(before-sleep '/usr/bin/swaylock -f')

# Optional DPMS off/on
if [[ "${DISABLE_DPMS}" != "1" ]]; then
  CMD+=(unlock 'swaymsg -q "output * dpms on"')
  CMD+=(timeout "$LOCK_DPMS_OFF_TIME" 'swaymsg -q "output * dpms off"')
  CMD+=(resume 'swaymsg -q "output * dpms on"')
fi

if [[ "${DEBUG:-0}" == "1" ]]; then
  exec "${CMD[@]}" -d >>"$LOG" 2>&1
else
  exec "${CMD[@]}"
fi
