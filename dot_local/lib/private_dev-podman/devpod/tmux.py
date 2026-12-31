"""tmux window labels for interactive sessions. Host side only.

The launcher labels the pane it runs in (TMUX_PANE) with pane-local user
options; it never renames windows. The tmux configuration shows the label
through automatic-rename-format and the tab label, so a window shows the label
of its active pane while automatic renaming is on, and manually named windows
keep their name. The container never sees TMUX, TMUX_PANE or the socket: tmux
is only called here, with the socket path taken from $TMUX.

  @devpod_label  text to show, e.g. "myproj:sh"
  @devpod_cmd    the pane's foreground command when the label was set
                 ("python3"); the configuration shows the label only while
                 the pane still runs it, so a launcher killed without cleanup
                 leaves an inert label (the shell prompt hides it)
  @devpod_owner  "<pid>" of the launcher that set it; cleanup only removes
                 its own label
"""

import os
import re
import stat
import subprocess

from .config import sanitized_env

TMUX_BINS = ("/usr/bin/tmux", "/usr/local/bin/tmux", "/bin/tmux")
OPTIONS = ("@devpod_label", "@devpod_cmd", "@devpod_owner")
PANE_RE = re.compile(r"^%[0-9]+$")
TIMEOUT = 3


def label_for(rec, kind="edit", offline=False):
    """Window label: registered alias (else the checkout's directory name),
    plus the session type and ':offline'."""
    aliases = rec.get("aliases") or []
    base = aliases[0] if aliases else os.path.basename(rec.get("source", "").rstrip("/")) or rec.get("id", "dev")
    parts = [base]
    suffix = {"edit": None, "shell": "sh", "claude": "claude", "run": "run"}.get(kind, kind)
    if suffix:
        parts.append(suffix)
    if offline:
        parts.append("offline")
    text = ":".join(parts)
    # Shown verbatim by tmux; keep it plain (no '#' format or control characters).
    return re.sub(r"[^A-Za-z0-9._:+-]", "_", text)[:60]


def _tmux_bin():
    for b in TMUX_BINS:
        if os.access(b, os.X_OK):
            return b
    return None


class PaneLabel:
    """Context manager: label the originating pane, restore it on exit.

    A no-op outside tmux, without a terminal, in the background, when
    TMUX_PANE does not belong to this terminal, or when tmux fails."""

    def __init__(self, label, environ=None):
        self.label = label
        self.environ = os.environ if environ is None else environ
        self.active = False
        self.target = None

    # -- tmux access -------------------------------------------------------

    def _socket(self):
        raw = self.environ.get("TMUX", "")
        sock = raw.split(",", 1)[0]
        if not sock.startswith("/"):
            return None
        try:
            st = os.stat(sock)
        except OSError:
            return None
        if not stat.S_ISSOCK(st.st_mode) or st.st_uid != os.getuid():
            return None
        return sock

    def _run(self, *args):
        cmd = [self.bin, "-S", self.sock, *args]
        try:
            p = subprocess.run(cmd, env=sanitized_env(), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, timeout=TIMEOUT)
        except (OSError, subprocess.SubprocessError):
            return None
        return p.stdout.decode(errors="replace") if p.returncode == 0 else None

    def _foreground_tty(self):
        """This process's terminal, if it is the terminal's foreground job."""
        for fd in (0, 1, 2):
            try:
                if os.isatty(fd) and os.tcgetpgrp(fd) == os.getpgrp():
                    return os.ttyname(fd)
            except OSError:
                continue
        return None

    # -- lifecycle ---------------------------------------------------------

    def set(self, label=None):
        if label is not None:
            self.label = label
        if not self.active:
            return self._start()
        self._run("set-option", "-p", "-t", self.target, "@devpod_label", self.label)
        return True

    def _start(self):
        pane = self.environ.get("TMUX_PANE", "")
        if not PANE_RE.match(pane):
            return False
        self.sock, self.bin = self._socket(), _tmux_bin()
        tty = self._foreground_tty()
        if not (self.sock and self.bin and tty):
            return False
        out = self._run("display-message", "-p", "-t", pane, "#{pane_id}\t#{pane_tty}\t#{pane_current_command}")
        if not out:
            return False
        fields = out.rstrip("\n").split("\t")
        if len(fields) != 3 or fields[0] != pane or os.path.realpath(fields[1]) != os.path.realpath(tty):
            return False  # TMUX_PANE was inherited from elsewhere; not our pane
        current = fields[2]
        self.target = pane
        ok = self._run("set-option", "-p", "-t", pane, "@devpod_owner", str(os.getpid()), ";",
                       "set-option", "-p", "-t", pane, "@devpod_cmd", current, ";",
                       "set-option", "-p", "-t", pane, "@devpod_label", self.label)
        self.active = ok is not None
        return self.active

    def clear(self):
        if not self.active:
            return
        self.active = False
        owner = self._run("display-message", "-p", "-t", self.target, "#{@devpod_owner}")
        if owner is None or owner.strip() != str(os.getpid()):
            return  # pane gone, or another launcher took it over
        args = []
        for opt in OPTIONS:
            args += ["set-option", "-p", "-u", "-t", self.target, opt, ";"]
        self._run(*args[:-1])

    def __enter__(self):
        try:
            self.set()
        except Exception:  # noqa: BLE001 - labels are cosmetic, never fatal
            self.active = False
        return self

    def __exit__(self, *exc):
        try:
            self.clear()
        except Exception:  # noqa: BLE001
            pass
        return False
