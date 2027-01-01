"""Small host-side helpers: output, sanitizing, atomic files, locks."""

import ctypes
import fcntl
import json
import os
import re
import secrets
import sys

_CTRL_RE = re.compile(r"[\x00-\x08\x0b-\x1f\x7f-\x9f‪-‮⁦-⁩]")


class DevError(Exception):
    """A failure to report to the user without a traceback."""


def clean(text):
    """Make untrusted text safe to print on a terminal (no escapes, no bidi)."""
    if not isinstance(text, str):
        text = str(text)
    return _CTRL_RE.sub(lambda m: f"\\x{ord(m.group()):02x}", text)


def _tty():
    return sys.stderr.isatty()


def _paint(code, text):
    return f"\x1b[{code}m{text}\x1b[0m" if _tty() else text


def info(msg):
    print(f"{_paint('1;35', 'dev')}: {msg}", file=sys.stderr)


def warn(msg):
    print(f"{_paint('1;33', 'dev: warning')}: {msg}", file=sys.stderr)


def alert(msg):
    """A prominent failure the user must notice (for example a failed checkpoint)."""
    bar = "!" * 72
    print(_paint("1;31", f"{bar}\n{msg}\n{bar}"), file=sys.stderr)


def human_bytes(n):
    n = float(n)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if n < 1024 or unit == "TiB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1024
    return f"{n:.1f} TiB"


def ensure_private_dir(path, mode=0o700):
    """Create a directory (and parents) owned by us; refuse symlinks."""
    parts = os.path.abspath(path).split("/")
    cur = "/"
    for p in parts[1:]:
        cur = os.path.join(cur, p)
        try:
            st = os.lstat(cur)
        except FileNotFoundError:
            try:
                os.mkdir(cur, mode)
            except FileExistsError:
                pass  # created meanwhile by a concurrent launcher; checked below
            st = os.lstat(cur)
        if not (st.st_mode & 0o170000 == 0o040000):
            raise DevError(f"{cur} is not a plain directory (symlink or file)")
    st = os.lstat(path)
    if st.st_uid != os.getuid():
        raise DevError(f"{path} is not owned by the current user")
    return path


def atomic_write(path, data, mode=0o600):
    """Write a file atomically in its own directory; never follows symlinks."""
    d = os.path.dirname(path)
    tmp = os.path.join(d, f".tmp-{secrets.token_hex(6)}")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, mode)
    try:
        if isinstance(data, str):
            data = data.encode()
        os.write(fd, data)
        os.fsync(fd)
    finally:
        os.close(fd)
    os.replace(tmp, path)
    dfd = os.open(d, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def write_json(path, obj, mode=0o600):
    atomic_write(path, json.dumps(obj, indent=2, sort_keys=True) + "\n", mode)


def read_json(path, default=None):
    try:
        with open(path, "rb") as f:
            return json.load(f)
    except FileNotFoundError:
        return default


_libc = ctypes.CDLL(None, use_errno=True)


def rename_noreplace(src, dst):
    """rename(2) that fails if dst exists (renameat2 RENAME_NOREPLACE)."""
    fn = _libc.renameat2
    fn.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    if fn(-100, os.fsencode(src), -100, os.fsencode(dst), 1) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err), dst)


class FileLock:
    """flock(2)-based lock on a file in a private directory."""

    def __init__(self, path, exclusive=True):
        self.path = path
        self.exclusive = exclusive
        self.fd = None

    def acquire(self, blocking=True, what=None):
        self.fd = os.open(self.path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        flags = fcntl.LOCK_EX if self.exclusive else fcntl.LOCK_SH
        try:
            fcntl.flock(self.fd, flags | fcntl.LOCK_NB)
        except BlockingIOError:
            if not blocking:
                os.close(self.fd)
                self.fd = None
                return False
            if what:
                info(f"waiting for {what} ...")
            fcntl.flock(self.fd, flags)
        return True

    def release(self):
        if self.fd is not None:
            fcntl.flock(self.fd, fcntl.LOCK_UN)
            os.close(self.fd)
            self.fd = None

    def __enter__(self):
        self.acquire(what=f"lock {os.path.basename(self.path)}")
        return self

    def __exit__(self, *exc):
        self.release()


def is_locked(path):
    """True if another process holds a lock on path."""
    try:
        fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC)
    except FileNotFoundError:
        return False
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    except BlockingIOError:
        return True
    finally:
        os.close(fd)


def confirm(question, default=False):
    if not sys.stdin.isatty():
        return default
    suffix = " [Y/n] " if default else " [y/N] "
    try:
        ans = input(question + suffix).strip().lower()
    except EOFError:
        return default
    if not ans:
        return default
    return ans in ("y", "yes")
