"""Command-line interface for `dev`."""

import argparse
import hashlib
import io
import os
import pwd
import re
import shutil
import subprocess
import sys
import time

from . import podman
from .config import PODMAN, Config, sanitized_env
from .drives import load_expected, nested_mounts, setup_drives, verify_all
from .llm import LLMConfig
from .registry import Registry, find_git_root
from .session import live_sessions, resolve, run_session, stop, workspace_present
from .store import Store
from .util import DevError, alert, atomic_write, clean, human_bytes, info, read_json, warn
from .workflow import export_review, init_project, is_live, original_diff, render_diff, require_copy, restore, \
    verify_checkpoint, checkpoint

COMMANDS = {"edit", "claude", "shell", "run", "status", "diff", "export", "backup", "restore", "doctor", "rebuild",
            "stop", "init", "reinit", "alias", "list", "net", "setup-drives", "help", "profiles", "requirements",
            "image", "images", "review", "github"}
USAGE = """\
usage: dev [--offline] [--port N] [--llm[=P,..]|--no-llm] [PROJECT]
                                                 open Neovim in the project's container;
                                                 --llm: host-resolved LLM credentials
                                                 (openai, gemini, claude, ... or all)
       dev claude|shell [PROJECT]                Claude Code or a shell in the same container
       dev run [PROJECT] -- COMMAND...           run one command there (no TTY needed)
       dev status|diff|export|backup|stop [PROJECT]
       dev restore [PROJECT] [--checkpoint N] DEST
       dev doctor [PROJECT] | dev rebuild [--no-cache] | dev list
       dev init [--root PATH | --dir PATH] [--alias NAME] [--yes]
       dev reinit [PROJECT] [--dry-run] [--full] [--yes [--discard-unique] [--yes-full]]
                                                 replace the checkout with a fresh copy of the
                                                 original (checkpoints, exports, builds kept;
                                                 --full also resets the container home)
       dev alias NAME [PROJECT] | dev net list|allow DOMAIN|reload|log|test
       dev setup-drives [--force]
       dev review [PROJECT]                      import proposed commits into a new review branch
                                                 of the original (no checkout, hooks disabled)
       dev github status|login|logout [PROJECT]  the project's Git identity and GitHub credential
                                                 (1Password on the host; memory-only in the container)
       dev github remotes [PROJECT] [--dry-run]  add missing origin remotes in the checkout

Environments (profiles, descriptors, approvals, images):
       dev profiles [show NAME | check [NAME...] [--image IMG]]
       dev requirements [approve|reset] [PROJECT] | dev requirements --file PATH
       dev image [build] [PROJECT | --profiles A,B [--no-implicit]] [--no-cache] [-v]
       dev images [--usage] | dev images prune [--dry-run] [--yes]

PROJECT is a registered alias or id; without it, the project containing the
current directory (first use creates its independent checkout).
See ~/.config/dev-podman/README.md.
"""


def parse(argv):
    # Keep everything after the first "--" verbatim (argparse would drop the
    # separator, and `dev run` needs it).
    tail = None
    if "--" in argv:
        i = argv.index("--")
        argv, tail = argv[:i], argv[i + 1:]
    # --llm / --llm=SPEC / --no-llm, handled here so a bare --llm never takes
    # the following project name as its value.
    llm, rest_argv = None, []
    for tok in argv:
        if tok == "--llm":
            llm = "default"
        elif tok.startswith("--llm="):
            llm = tok.split("=", 1)[1] or "default"
        elif tok == "--no-llm":
            llm = "none"
        else:
            rest_argv.append(tok)
    argv = rest_argv
    ap = argparse.ArgumentParser(prog="dev", usage=USAGE, add_help=False)
    ap.add_argument("--offline", action="store_true")
    ap.add_argument("--port", action="append", type=int, default=[])
    ap.add_argument("--yes", "-y", action="store_true")
    ap.add_argument("-h", "--help", action="store_true")
    ap.add_argument("cmd", nargs="?")
    ap.add_argument("rest", nargs=argparse.REMAINDER)
    ns = ap.parse_args(argv)
    if ns.help or ns.cmd == "help":
        print(USAGE)
        sys.exit(0)
    if ns.cmd is None:
        ns.cmd, ns.rest = "edit", []
    elif ns.cmd not in COMMANDS:
        ns.rest = [ns.cmd, *ns.rest]
        ns.cmd = "edit"
    if tail is not None:
        ns.rest = [*ns.rest, "--", *tail]
    ns.llm = llm
    return ns


def sub_parser(cmd):
    return argparse.ArgumentParser(prog=f"dev {cmd}", add_help=True)


# ---------------------------------------------------------------------------
# status
# ---------------------------------------------------------------------------

def cmd_status(cfg, reg, rec):
    from .workflow import git_fingerprint
    store = Store(cfg, rec["id"])
    names = store.list()
    aliases = ", ".join(rec.get("aliases", [])) or "none (`dev alias NAME`)"
    print(f"project     {rec['id']}  (aliases: {aliases})")
    live = is_live(rec)
    if live:
        from .projects import ProjectSettings
        try:
            git = ProjectSettings(cfg).live_git(rec)
        except DevError:
            git = "?"
        print(f"source      {rec['source']}  (LIVE: mounted read/write in the container"
              + ("" if rec.get("kind") == "plain" else f"; .git {git}") + "; no checkpoints)")
    else:
        print(f"source      {rec['source']}  (original; never modified)")
    try:
        if live:
            raise KeyError("live")
        baseline = store.load(rec["baseline"])
        changed = git_fingerprint(rec["source"], baseline) != rec.get("source_fingerprint")
        print("            " + ("Git metadata changed since import: review with `dev diff --original`"
                                if changed else "Git metadata unchanged since import"))
    except (OSError, DevError, KeyError):
        baseline = None
    present = workspace_present(rec)
    name = (rec.get("aliases") or [rec["id"]])[0]
    if not live:
        print(f"checkout    {rec['workspace']}  [" + ("present" if present else
              f"MISSING: restore with `dev restore {name} --checkpoint latest {rec['workspace']}`") + "]")
    elif not present:
        print(f"source      MISSING: {rec['workspace']} (a live project is registered at this path)")
    print(f"build dir   {rec['build_dir']}")
    st = podman.container_state(rec["id"])
    if st:
        print(f"container   {podman.container_name(rec['id'])}: {st['status']}, network "
              f"{st['labels'].get('devpod.network', '?')}, sessions attached: {len(live_sessions(cfg, rec['id']))}")
    else:
        print(f"container   {podman.container_name(rec['id'])}: not running")
    try:
        from .projects import describe, settings_label
        limit, src, mounts = describe(cfg, rec)
        from .projects import ProjectSettings
        ps = ProjectSettings(cfg)
        want = settings_label(limit, mounts, ps.label_scope(rec))
        stale = st and st["running"] and st["labels"].get("devpod.settings") != want
        print(f"memory      {human_bytes(limit) if limit else 'no limit'} ({src})"
              + ("  [running container differs: applies after `dev stop`]" if stale else ""))
        for s_, t_ in mounts:
            print(f"read-only   {t_} <- {s_}")
        scope, data = ps.mount_scope(rec)
        rw = ["/mnt/code", "/mnt/data"] if scope == "drives" else \
            [rec["workspace"], rec["build_dir"], *(["/mnt/data"] if data else []), *ps.data_paths(rec)]
        print(f"mounts      {scope}: " + ", ".join(rw) + " (read/write)")
        print(f"storage     {'protected (' + rec['storage_root'] + ')' if rec.get('storage_root') else 'drive (/mnt/code)'}")
        try:
            from .environment import requirements_for
            _, _, req = requirements_for(cfg, rec, settings=ps)
            print(f"environment {req.summary()}" + ("  [changes pending approval: `dev requirements`]"
                                                    if req.needs_approval else ""))
        except DevError as e:
            print(f"environment error: {e}")
        from .gitcfg import ProjectGit
        pg = ProjectGit(ps, rec)
        print(f"git         identity {pg.identity.key + ' (' + pg.identity.email + ')' if pg.identity else 'none'}; "
              f"GitHub {pg.credential.key if pg.credential else 'none'} (`dev github status`)"
              + ("  [running container differs: applies after `dev stop`]"
                 if st and st["running"] and st["labels"].get("devpod.git") != pg.label else ""))
    except DevError as e:
        print(f"memory      configuration error: {e}")
    if live:
        return
    print(f"baseline    {rec.get('baseline')}")
    from .reinit import check_journal
    check_journal(rec, sys.stdout)
    for h in rec.get("reinits", [])[-3:]:
        print(f"reinit      {h.get('finished', '?')}{' (full reset)' if h.get('full') else ''}: previous checkout in "
              f"checkpoint {h.get('pre_checkpoint')}")
    latest = store.latest() if names else None
    if latest:
        print(f"checkpoint  {latest['name']}  (last verified {rec.get('last_verified', '?')})")
    print(f"backups     {len(names)} checkpoints, {human_bytes(store.usage())} in {store.root}")
    if rec.get("last_checkpoint_error"):
        alert(f"LAST CHECKPOINT FAILED: {clean(rec['last_checkpoint_error'])}")
    if baseline and latest:
        buf = io.StringIO()
        n = render_diff(store, baseline, latest, buf, stat_only=True)
        print(f"changes     {n} files differ from the baseline (as of {latest['name']}; `dev diff` for live)")
        text = buf.getvalue().strip("\n")
        if text:
            lines = text.splitlines()
            print("\n".join("  " + line for line in lines[:40]))
            if len(lines) > 40:
                print(f"  ... {len(lines) - 40} more lines")


# ---------------------------------------------------------------------------
# doctor
# ---------------------------------------------------------------------------

class Report:
    def __init__(self):
        self.rows = []

    def add(self, status, what, detail=""):
        self.rows.append((status, what, detail))
        color = {"PASS": "32", "FAIL": "31", "WARN": "33", "PEND": "36", "INFO": "37"}[status]
        tag = f"\x1b[{color}m{status}\x1b[0m" if sys.stdout.isatty() else status
        print(f"[{tag}] {what}" + (f": {detail}" if detail else ""))

    def failed(self):
        return any(r[0] == "FAIL" for r in self.rows)


def _curl_test(cfg, args, timeout=40):
    n = cfg.policy["network"]
    argv = ["run", "--rm", "--log-driver=none", "--network", n["internal_network"], "--add-host",
            f"devpod-proxy:{n['proxy_ip']}", "--dns", "127.0.0.1", "--cap-drop=ALL",
            "--security-opt=no-new-privileges", "--read-only", "--userns=keep-id:uid=1000,gid=1000",
            "--user", "1000:1000", "--passwd=false", "--http-proxy=false", "--entrypoint", "/usr/bin/curl",
            podman.helper_image(cfg), "-sS", "-o", "/dev/null", "-w", "%{http_code} %{http_connect}",
            "--max-time", "20", *args]
    p = podman.podman(argv, check=False, timeout=timeout)
    return p.returncode, (p.stdout or b"").decode(errors="replace").strip(), (p.stderr or b"").decode(errors="replace").strip()


def network_tests(cfg, r):
    proxy = f"http://devpod-proxy:{cfg.policy['network']['proxy_port']}"
    rc, out, err = _curl_test(cfg, ["-x", proxy, "https://index.crates.io/config.json"])
    r.add("PASS" if rc == 0 and out.startswith("200") else "FAIL", "allowed HTTPS via proxy (index.crates.io)", out or err[-200:])
    rc, out, err = _curl_test(cfg, ["-x", proxy, "-I", "https://api.anthropic.com/"])
    r.add("PASS" if rc == 0 and out[:1] in "234" else "FAIL", "Claude API reachable via proxy (api.anthropic.com)", out or err[-200:])
    local = _first_local_origin(cfg)
    if local:
        rc, out, err = _curl_test(cfg, ["-x", proxy, "-I", f"https://{local}/"])
        r.add("PASS" if rc == 0 and out[:1] in "234" else "WARN", f"machine-approved origin via proxy ({local})",
              out or err[-200:])
    rc, out, err = _curl_test(cfg, ["-x", proxy, "https://example.com/"])
    r.add("PASS" if "403" in (out + err) else "FAIL", "unlisted domain refused by proxy (example.com)", out or err[-200:])
    for target, label in (("https://169.254.169.254/", "metadata address refused"),
                          ("https://10.255.255.1/", "private address refused"),
                          ("https://[fd00::1]/", "IPv6 ULA refused")):
        rc, out, err = _curl_test(cfg, ["-x", proxy, target])
        r.add("PASS" if "403" in (out + err) else "FAIL", label, out or err[-200:])
    rc, out, err = _curl_test(cfg, ["--noproxy", "*", "https://1.1.1.1/"])
    r.add("PASS" if rc != 0 else "FAIL", "direct connection without proxy blocked", f"curl exit {rc}")
    rc, out, err = _curl_test(cfg, ["--noproxy", "*", "http://example.com/"])
    r.add("PASS" if rc != 0 else "FAIL", "direct name resolution unavailable", f"curl exit {rc}")


def _first_local_origin(cfg):
    """First plain name in network/allow.local.txt (machine-approved origins), if any."""
    try:
        with open(cfg.allow_files[1], encoding="utf-8") as f:
            for raw in f:
                line = raw.split("#", 1)[0].strip().lower().lstrip(".")
                if line and podman.DOMAIN_RE.match(line):
                    return line
    except OSError:
        pass
    return None


def subid_checks(r, files=("/etc/subuid", "/etc/subgid")):
    """Subordinate ID entries for the calling user. The name comes from the
    passwd entry, as newuidmap does: the launcher runs with a sanitized
    environment in which $USER may be unset or wrong."""
    pw = pwd.getpwuid(os.getuid())
    for f in files:
        try:
            with open(f, encoding="utf-8", errors="replace") as fh:
                ok = any(line.split(":")[0] in (pw.pw_name, str(pw.pw_uid)) for line in fh)
        except OSError:
            ok = False
        r.add("PASS" if ok else "FAIL", f"{f} entry for this user")


def cmd_doctor(cfg, reg, rec, network=True):
    r = Report()
    p = podman.podman(["info", "--format", "{{.Host.Security.Rootless}} {{.Host.NetworkBackend}} {{.Store.GraphRoot}}"], check=False)
    parts = (p.stdout or b"").decode().split()
    r.add("PASS" if parts[:1] == ["true"] else "FAIL", "rootless Podman", " ".join(parts))
    if len(parts) >= 2:
        r.add("PASS" if parts[1] == "netavark" else "WARN", "network backend", parts[1])
    subid_checks(r)
    from .projects import unmatched_entries
    stray = unmatched_entries(cfg, reg)
    r.add("WARN" if stray else "PASS", "projects.toml entries name registered projects",
          ", ".join(f"[projects.{n}] matches none" for n in stray))
    try:
        expected = load_expected(cfg)
        statuses = verify_all(cfg, expected)
        for s in statuses:
            r.add("PASS" if s.ok else "FAIL", f"drive {s.path}", "; ".join(s.problems) or
                  f"{s.record['source']} {s.record['fstype']} mount id {s.mount_id}")
            for nm in nested_mounts(s.path):
                r.add("WARN", f"nested mount below {s.path}", f"{nm['target']} ({nm.get('fstype')}); not visible in containers")
        devs = {s.dev for s in statuses if s.dev}
        probs = cfg.check_host_paths_off_drives(devs)
        r.add("FAIL" if probs else "PASS", "control and backup storage off the drives", "; ".join(probs))
        users = [x["id"] for x in reg.all() if x.get("storage_root")]
        if users:
            probs = cfg.check_protected_root(devs)
            r.add("FAIL" if probs else "PASS", f"protected storage {cfg.protected_root} (private, off the drives)",
                  "; ".join(probs) or f"used by {', '.join(users)}")
    except DevError as e:
        r.add("FAIL", "drive identities", str(e))
    for path in (os.path.join(cfg.home, ".local", "bin", "dev"), os.path.join(cfg.home, ".local", "lib", "dev-podman"),
                 cfg.config_dir):
        try:
            st = os.stat(path)
            weak = st.st_mode & 0o002
            r.add("WARN" if weak else "PASS", f"launcher file {path}", "world-writable" if weak else "not world-writable")
        except OSError:
            r.add("WARN", f"launcher file {path}", "missing")
    try:
        stv = os.statvfs(cfg.state_dir)
        r.add("INFO", "free space for backups", human_bytes(stv.f_bavail * stv.f_frsize))
    except OSError:
        pass
    img = cfg.policy["container"]["image"]
    try:
        from .catalog import load as load_catalog
        cat = load_catalog(cfg)
        r.add("PASS", "profile catalog", f"{len(cat.order)} profiles ({', '.join(cat.order)})")
    except DevError as e:
        r.add("FAIL", "profile catalog", str(e))
    try:
        himg = podman.helper_image(cfg)
        r.add("PASS", "isolated helper image", himg)
    except DevError as e:
        himg = None
        r.add("FAIL", "isolated helper image", str(e))
    if podman.exists("image", img):
        r.add("PASS", "legacy development image (projects without profiles)", img)
    else:
        r.add("INFO", "legacy development image", f"{img} not present (only projects without profiles need it)")
    if podman.exists("image", cfg.policy["container"]["proxy_image"]):
        r.add("PASS", "proxy image", cfg.policy["container"]["proxy_image"])
    else:
        r.add("FAIL", "proxy image", "missing: run `dev rebuild`")
    from .llm import doctor_rows
    for row in doctor_rows(cfg):
        r.add(*row)
    if network and himg:
        try:
            podman.ensure_proxy(cfg)
            r.add("PASS", "proxy running", podman.proxy_name(cfg))
            network_tests(cfg, r)
        except DevError as e:
            r.add("FAIL", "proxy", str(e))
    if rec:
        container_checks(cfg, rec, r)
    print()
    print("Some checks FAILED." if r.failed() else "All checks passed (see WARN/PEND items).")
    return 1 if r.failed() else 0


def container_checks(cfg, rec, r):
    store = Store(cfg, rec["id"])
    live = is_live(rec)
    r.add("PASS" if workspace_present(rec) else "FAIL", f"{'live directory' if live else 'checkout'} {rec['workspace']}")
    if live:
        r.add("INFO", "checkpoints", "none: a live project works in the original directory")
    elif rec.get("last_checkpoint_error"):
        r.add("FAIL", "last checkpoint", clean(rec["last_checkpoint_error"]))
    else:
        r.add("PASS", "last checkpoint", f"{rec.get('last_checkpoint')} ({len(store.list())} kept, {human_bytes(store.usage())})")
    st = podman.container_state(rec["id"])
    if not st or not st["running"]:
        r.add("INFO", "project container", "not running (start a session, then rerun `dev doctor` for runtime checks)")
        return
    raw = st["raw"]
    hc = raw.get("HostConfig", {})
    eff_caps = raw.get("EffectiveCaps") or []
    r.add("PASS" if not eff_caps else "FAIL", "container capabilities (podman inspect)", ",".join(eff_caps) or "none")
    r.add("PASS" if hc.get("ReadonlyRootfs") else "FAIL", "read-only image root")
    r.add("PASS" if not hc.get("Privileged") else "FAIL", "not privileged")
    so = hc.get("SecurityOpt") or []
    r.add("PASS" if any("no-new-privileges" in s for s in so) else "FAIL", "no-new-privileges", ",".join(so))
    mounts = raw.get("Mounts") or []
    from .projects import describe
    try:
        _, _, ro_cfg = describe(cfg, rec)
    except DevError as e:
        ro_cfg = []
        r.add("FAIL", "projects.toml", str(e))
    from .gitcfg import GIT_DIR_IN_CONTAINER, host_dir
    from .projects import ProjectSettings
    allowed_ro = {(s_, t_) for s_, t_ in ro_cfg} | {(host_dir(cfg, rec), GIT_DIR_IN_CONTAINER)}
    if live:
        from .environment import live_git_bind
        try:
            gb = live_git_bind(rec, ProjectSettings(cfg))
        except DevError as e:
            gb = None
            r.add("FAIL", "live .git", str(e))
        if gb:
            allowed_ro.add((gb[0], gb[0]))
            r.add("PASS" if any(m.get("Destination") == gb[0] and not m.get("RW") for m in mounts) else "FAIL",
                  "live .git mounted read-only", gb[0])
    scope, data = ProjectSettings(cfg).mount_scope(rec)
    rw_allowed = set(cfg.drive_paths) if scope == "drives" else \
        {rec["workspace"], rec["build_dir"], *(["/mnt/data"] if data else []), *ProjectSettings(cfg).data_paths(rec)}
    srcs = sorted({m.get("Source", "") for m in mounts if m.get("Type") == "bind"})
    bad = [m.get("Source", "") for m in mounts if m.get("Type") == "bind"
           and not (m.get("Source") in rw_allowed and m.get("Destination") == m.get("Source"))
           and not ((m.get("Source"), m.get("Destination")) in allowed_ro and not m.get("RW"))]
    missing = sorted(rw_allowed - {m.get("Source") for m in mounts if m.get("Type") == "bind"})
    what = "the two drives" if scope == "drives" else "checkout and build dir" + (" and /mnt/data" if data else "") + \
        ("".join(f", {p}" for p in ProjectSettings(cfg).data_paths(rec)))
    r.add("PASS" if not bad and not missing else "FAIL", f"bind mounts: {what}, configured read-only mounts",
          ", ".join(srcs) + (f"; unexpected: {', '.join(bad)}" if bad else "")
          + (f"; missing: {', '.join(missing)}" if missing else ""))
    mem = hc.get("Memory") or 0
    r.add("PASS" if mem else "INFO", "container memory limit",
          f"{human_bytes(mem)}, swap {'none' if hc.get('MemorySwap') == mem else human_bytes(hc.get('MemorySwap') or 0)}"
          if mem else "none")
    for m in mounts:
        if m.get("Type") == "bind":
            r.add("PASS" if "rprivate" in m.get("Propagation", "") or m.get("Propagation") in ("private", "")
                  else "WARN", f"propagation of {m.get('Destination')}", m.get("Propagation") or "private")
    script = ("set -u; id -u; grep -E '^(CapEff|CapBnd|NoNewPrivs|Seccomp):' /proc/self/status | tr '\\n' ' '; echo; "
              "for p in " + " ".join(sorted({os.path.join(cfg.home, '.ssh'), '/run/user', '/var/run/docker.sock',
                                             f'/run/user/{os.getuid()}/podman',
                                             *([] if live else [rec['source']])})) +
              "; do [ -e \"$p\" ] && echo \"VISIBLE $p\"; done; "
              # The host home path exists inside only as the empty directories
              # leading to a protected project's own mounts.
              f"[ -e {cfg.home} ] && echo HOMEDIR && find {cfg.home} -mindepth 1 \\( -path {rec['workspace']} -o -path "
              f"{rec['build_dir']} \\) -prune -o -print | sed 's/^/HOMEENTRY /'; "
              "env | cut -d= -f1 | grep -E '^(SSH_AUTH_SOCK|GPG_AGENT_INFO|DBUS_SESSION_BUS_ADDRESS|WAYLAND_DISPLAY|DISPLAY|XDG_RUNTIME_DIR|"
              "[A-Z_]*(API_KEY|TOKEN|SECRET))$' | sed 's/^/ENV /'; "
              "grep -E ' /mnt/(code|data) ' /proc/self/mountinfo | awk '{print \"MNT\", $5, $6, $7}'; "
              "[ -s ~/.claude/.credentials.json ] && echo LOGIN yes || echo LOGIN no; "
              "sh -lc 'echo LOGINSH ok' 2>&1 | tail -1 | sed 's/^/LOGINSH_OUT /'; "
              "echo MEMMAX $(cat /sys/fs/cgroup/memory.max 2>/dev/null)")
    p = podman.exec_capture(rec["id"], ["/bin/bash", "-c", script], timeout=60)
    out = (p.stdout or b"").decode(errors="replace").splitlines()
    if out:
        r.add("PASS" if out[0].strip() == "1000" else "FAIL", "effective uid in container", out[0].strip())
        if len(out) > 1:
            eff = re.search(r"CapEff:\s*(\S+)", out[1])
            r.add("PASS" if eff and int(eff.group(1), 16) == 0 else "FAIL", "process capabilities", clean(out[1].strip()))
    vis = [line for line in out if line.startswith("VISIBLE ")]
    ws, bd = rec["workspace"], rec["build_dir"]
    entries = [line[len("HOMEENTRY "):] for line in out if line.startswith("HOMEENTRY ")]
    if "HOMEDIR" in out:
        chain = ws.startswith(cfg.home + "/") or bd.startswith(cfg.home + "/")
        stray = [e for e in entries if not (ws.startswith(e + "/") or bd.startswith(e + "/") or e in (ws, bd))]
        if not chain or stray:
            vis.append(f"VISIBLE {cfg.home}" + (f" ({', '.join(stray[:5])})" if stray else ""))
    r.add("PASS" if not vis else "FAIL", "host home, " + ("" if live else "original source, ") + "sockets not visible"
          + (" (home path: only the directories leading to this project's mounts)" if "HOMEDIR" in out and not vis else ""),
          ", ".join(vis))
    env = [line for line in out if line.startswith("ENV ")]
    r.add("PASS" if not env else "FAIL", "no host agent/desktop/credential variables", ", ".join(env))
    for line in out:
        if line.startswith("MNT "):
            r.add("INFO", "drive mount in container", clean(line[4:]))
        elif line.startswith("TOOL "):
            _, t, s = line.split()
            r.add("PASS" if s == "ok" else "FAIL", f"tool {t}")
    ls = [line[len("LOGINSH_OUT "):] for line in out if line.startswith("LOGINSH_OUT ")]
    r.add("PASS" if ls == ["LOGINSH ok"] else "FAIL", "POSIX login shell (sh -lc)", clean(ls[0] if ls else "no output"))
    profile_checks(cfg, rec, st, r)
    git_checks(cfg, rec, st, r)
    login = [line for line in out if line.startswith("LOGIN ")]
    if login and login[0] == "LOGIN yes":
        r.add("PASS", "Claude login state present in the project volume")
    else:
        r.add("PEND", "Claude login", "run `dev claude`, then /login (browser handoff on the host)")


def git_checks(cfg, rec, st, r):
    """Git identity and GitHub setup of the running container (never a secret)."""
    from .gitcfg import ProjectGit, container_status, write_config
    from .projects import ProjectSettings
    try:
        pg = ProjectGit(ProjectSettings(cfg), rec)
        write_config(cfg, pg)   # what the next session would see
    except DevError as e:
        r.add("FAIL", "Git identity / GitHub policy", str(e))
        return
    if st["labels"].get("devpod.git") != pg.label:
        r.add("WARN", "Git identity / GitHub setup", "the container predates the current policy; `dev stop`, then start")
        return
    p = podman.exec_capture(rec["id"], ["/bin/sh", "-c", "cd \"$DEVPOD_WORKSPACE\" 2>/dev/null; "
                                        "printf 'NAME %s\\nEMAIL %s\\n' \"$(git config user.name)\" \"$(git config user.email)\"; "
                                        "git config --show-scope --show-origin --get user.email | sed 's/^/ORIGIN /'"], timeout=30)
    lines = (p.stdout or b"").decode(errors="replace").splitlines()
    got = {l.split(" ", 1)[0]: l.split(" ", 1)[1] if " " in l else "" for l in lines}
    eff = f"{got.get('NAME', '')} <{got.get('EMAIL', '')}>"
    origin = clean(got.get("ORIGIN", "none").split("\t")[0])
    if pg.identity:
        want = f"{pg.identity.name} <{pg.identity.email}>"
        r.add("PASS" if eff == want else "WARN", f"Git identity in the checkout ({pg.identity.key})",
              clean(eff) + ("" if eff == want else f" from {origin} (project identity: {want}; a repository-local "
                            "or GIT_AUTHOR_* setting overrides it)"))
    else:
        r.add("INFO", "Git identity", (f"{clean(eff)} from {origin}" if got.get("EMAIL") else "none: commits are "
              "refused until projects.toml assigns git_identity") + " (no project identity assigned)")
    if not pg.credential:
        r.add("INFO", "GitHub credential", "none assigned (projects.toml github_credential)")
        return
    cs = container_status(rec["id"])
    if cs is None:
        r.add("WARN", f"GitHub credential {pg.credential.key}", "helper unavailable in this image (rebuild: `dev image build`)")
    elif cs.get("loaded") == "yes":
        r.add("PASS", f"GitHub credential {pg.credential.key}", f"loaded (until {cs.get('expires', '?')}); "
              f"owners {', '.join(pg.credential.owners)}")
    else:
        r.add("INFO", f"GitHub credential {pg.credential.key}", "not loaded: `dev github login` (local work is unaffected)")


def profile_checks(cfg, rec, st, r):
    """The checks of the profiles the running container's image contains
    (legacy image: the profiles equivalent to it)."""
    from .catalog import load as load_catalog
    from .envcli import run_checks
    from .requirements import LEGACY_EQUIVALENT
    try:
        cat = load_catalog(cfg)
    except DevError as e:
        r.add("WARN", "profile checks", f"catalog unavailable: {e}")
        return
    names = [n for n in (st["labels"].get("devpod.profiles") or "").split(",") if n]
    env = st["labels"].get("devpod.env", "legacy")
    if env == "legacy" or not names:
        names = [n for n in LEGACY_EQUIVALENT if n in cat.profiles]
        r.add("INFO", "environment", "legacy image; checking the profiles it is equivalent to")
    else:
        r.add("INFO", "environment", f"{env}: {', '.join(names)}")
    run_checks(cfg, cat, st["raw"].get("Image"), [n for n in names if n in cat.profiles], report=r)


# ---------------------------------------------------------------------------
# rebuild
# ---------------------------------------------------------------------------

SECRETISH = re.compile(r"^(\.env(\..*)?|.*\.(pem|key|p12|pfx|kdbx)|id_(rsa|dsa|ecdsa|ed25519).*|\.netrc|credentials.*)$")


def _copy_tree(src, dst):
    def ignore(d, names):
        skip = {n for n in names if n in (".git", "__pycache__") or SECRETISH.match(n)}
        return skip
    shutil.copytree(src, dst, symlinks=True, ignore=ignore)


def _tree_digest(root):
    h = hashlib.sha256()
    for dirpath, dirnames, files in os.walk(root):
        dirnames.sort()
        for f in sorted(files):
            p = os.path.join(dirpath, f)
            rel = os.path.relpath(p, root)
            h.update(rel.encode() + b"\0")
            if os.path.islink(p):
                h.update(b"L" + os.readlink(p).encode())
            else:
                with open(p, "rb") as fh:
                    h.update(hashlib.sha256(fh.read()).digest())
    return h.hexdigest()


def cmd_rebuild(cfg, no_cache=False, only=None):
    ctx = cfg.build_ctx_dir
    if os.path.lexists(ctx):
        shutil.rmtree(ctx)
    os.makedirs(ctx, mode=0o700)
    img_ctx = os.path.join(ctx, "image")
    shutil.copytree(cfg.image_dir, img_ctx, symlinks=False)
    if os.path.isdir(cfg.nvim_config_dir):
        _copy_tree(cfg.nvim_config_dir, os.path.join(img_ctx, "nvim-config"))
    else:
        os.makedirs(os.path.join(img_ctx, "nvim-config"))
        warn(f"{cfg.nvim_config_dir} not found; the image gets an empty Neovim configuration")
    digest = _tree_digest(os.path.join(img_ctx, "nvim-config"))
    atomic_write(os.path.join(img_ctx, "nvim-config", ".dev-podman-stamp"), digest + "\n", 0o644)
    stamp = time.strftime("%Y%m%d%H%M%S")
    common = ["build", "--layers", "--pull=missing"] + (["--no-cache"] if no_cache else [])
    jobs = []
    if only in (None, "image"):
        jobs.append((cfg.policy["container"]["image"], img_ctx))
    if only in (None, "proxy"):
        jobs.append((cfg.policy["container"]["proxy_image"], cfg.proxy_dir))
    for tag, context in jobs:
        repo = tag.rsplit(":", 1)[0]
        info(f"building {repo}:{stamp} from {context} (this can take a while the first time)")
        rc = subprocess.call([PODMAN, *common, "-t", f"{repo}:{stamp}", "-f", os.path.join(context, "Containerfile"), context],
                             env=sanitized_env())
        if rc != 0:
            raise DevError(f"image build failed for {repo} (previous image, if any, is unchanged)")
        podman.podman(["tag", f"{repo}:{stamp}", tag])
        info(f"tagged {tag}; previous builds stay available as {repo}:<timestamp> for rollback")
    info("source, login state, plugins and caches are untouched; running containers switch after `dev stop`")


# ---------------------------------------------------------------------------
# net
# ---------------------------------------------------------------------------

def cmd_net(cfg, args):
    ap = sub_parser("net")
    ap.add_argument("action", choices=["list", "allow", "reload", "log", "test", "stop"])
    ap.add_argument("domain", nargs="?")
    ns = ap.parse_args(args)
    if ns.action == "list":
        domains, bad = podman.read_allowlist(cfg)
        print("\n".join(domains))
        for b in bad:
            warn(f"invalid entry ignored: {b}")
    elif ns.action == "allow":
        d = (ns.domain or "").strip().lower()
        if not podman.DOMAIN_RE.match(d):
            raise DevError("give a domain such as data.example.org (a leading dot allows subdomains)")
        local = cfg.allow_files[1]
        os.makedirs(os.path.dirname(local), mode=0o700, exist_ok=True)
        old = open(local, encoding="utf-8").read() if os.path.exists(local) else \
            "# Machine-specific approved origins (dev net allow). Not managed by chezmoi.\n"
        if d in [line.strip() for line in old.splitlines()]:
            info(f"{d} already allowed")
        else:
            atomic_write(local, old.rstrip("\n") + f"\n{d}\n", 0o600)
            info(f"allowed {d} (in {local})")
        if podman.exists("container", podman.proxy_name(cfg)):
            podman.ensure_proxy(cfg)
    elif ns.action == "reload":
        podman.ensure_proxy(cfg, restart=True)
    elif ns.action == "stop":
        podman.stop_proxy(cfg)
    elif ns.action == "log":
        p = podman.podman(["logs", "--tail", "60", podman.proxy_name(cfg)], check=False)
        for line in (p.stdout or b"").decode(errors="replace").splitlines():
            print(clean(line))
    else:
        r = Report()
        podman.ensure_proxy(cfg)
        network_tests(cfg, r)
        return 1 if r.failed() else 0
    return 0


# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

def project_arg(cfg, reg, rest, cmd, init_ok=False, extra=None, any_state=False):
    ap = sub_parser(cmd)
    ap.add_argument("project", nargs="?")
    for args, kw in (extra or []):
        ap.add_argument(*args, **kw)
    ns = ap.parse_args(rest)
    rec, sub = resolve(cfg, reg, ns.project, init_ok=init_ok, any_state=any_state)
    return rec, sub, ns


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    ns = parse(argv)
    cfg = Config()
    cfg.ensure_state_dirs()
    reg = Registry(cfg)
    cmd, rest = ns.cmd, ns.rest
    if cmd != "init":
        from .projects import unmatched_entries
        for name in unmatched_entries(cfg, reg):
            warn(f"projects.toml [projects.{name}] matches no registered project (`dev list` shows aliases "
                 "and ids), so its settings apply to nothing; rename it, or register the project with "
                 f"`dev init --alias {name}`")
    try:
        if cmd in ("edit", "claude", "shell"):
            ap = sub_parser(cmd)
            ap.add_argument("project", nargs="?")
            pns = ap.parse_args(rest)
            if cmd != "edit" and ns.llm not in (None, "none"):
                raise DevError("--llm applies to Neovim sessions only (`dev claude` uses the container's "
                               "own Claude login)")
            rec, sub = resolve(cfg, reg, pns.project, init_ok=True, yes=ns.yes)
            command = {"edit": ["nvim"], "claude": ["claude"], "shell": ["/usr/bin/zsh", "-l"]}[cmd]
            llm, explicit = ns.llm, ns.llm is not None
            if cmd == "edit" and llm is None and LLMConfig(cfg).default:
                llm = "default"
            return run_session(cfg, reg, rec, sub, command, offline=ns.offline, ports=ns.port,
                               llm=llm if cmd == "edit" else None, llm_explicit=explicit, kind=cmd)
        if cmd == "run":
            if "--" not in rest:
                raise DevError("usage: dev run [PROJECT] -- COMMAND...")
            i = rest.index("--")
            head, command = rest[:i], rest[i + 1:]
            if len(head) > 1 or not command:
                raise DevError("usage: dev run [PROJECT] -- COMMAND...")
            rec, sub = resolve(cfg, reg, head[0] if head else None, init_ok=True, yes=ns.yes)
            return run_session(cfg, reg, rec, sub, command, offline=ns.offline, ports=ns.port,
                               llm=ns.llm, llm_explicit=ns.llm is not None, kind="run")
        if cmd == "init":
            ap = sub_parser("init")
            g = ap.add_mutually_exclusive_group()
            g.add_argument("--root")
            g.add_argument("--dir")
            ap.add_argument("--alias")
            ap.add_argument("--force", action="store_true")
            ins = ap.parse_args(rest)
            root = ins.root or ins.dir
            if not root:
                root, why = find_git_root(os.path.realpath(os.getcwd()))
                if root is None:
                    raise DevError(why)
            rec = init_project(cfg, reg, root, plain=bool(ins.dir), alias=ins.alias, yes=ns.yes, force=ins.force)
            info(f"ready: `dev {(rec.get('aliases') or [rec['id']])[0]}` opens it")
            return 0
        if cmd == "reinit":
            from .reinit import run as reinit_run
            rec, _, rns = project_arg(cfg, reg, rest, "reinit", any_state=True, extra=[
                (("--full",), {"action": "store_true", "help": "also delete the container home (login, plugins, caches)"}),
                (("--dry-run",), {"action": "store_true", "help": "show the plan and the unique work; change nothing"}),
                (("--yes", "-y"), {"action": "store_true", "help": "confirm without a terminal"}),
                (("--discard-unique",), {"action": "store_true", "help": "with --yes: discard work the original lacks"}),
                (("--yes-full",), {"action": "store_true", "help": "with --yes --full: confirm deleting the home"}),
                (("--force",), {"action": "store_true", "help": "import despite unsupported repository states"})])
            require_copy(rec, "`dev reinit`")
            return reinit_run(cfg, reg, rec, full=rns.full, yes=rns.yes or ns.yes, discard_unique=rns.discard_unique,
                              yes_full=rns.yes_full, dry_run=rns.dry_run, force=rns.force)
        if cmd == "list":
            for rec in reg.all():
                print(f"{rec['id']:<40} {','.join(rec.get('aliases', [])) or '-':<14} {rec.get('state'):<12} {rec['workspace']}")
            return 0
        if cmd == "alias":
            ap = sub_parser("alias")
            ap.add_argument("name")
            ap.add_argument("project", nargs="?")
            ans = ap.parse_args(rest)
            rec, _ = resolve(cfg, reg, ans.project, init_ok=False)
            reg.set_alias(rec, ans.name)
            info(f"{rec['id']} is now also `{ans.name}`")
            return 0
        if cmd == "setup-drives":
            ap = sub_parser("setup-drives")
            ap.add_argument("--force", action="store_true")
            path = setup_drives(cfg, ap.parse_args(rest).force)
            info(f"recorded drive identities in {path}")
            return 0
        if cmd == "rebuild":
            ap = sub_parser("rebuild")
            ap.add_argument("--no-cache", action="store_true")
            ap.add_argument("--only", choices=["image", "proxy"])
            rns = ap.parse_args(rest)
            cmd_rebuild(cfg, rns.no_cache, rns.only)
            return 0
        if cmd == "net":
            return cmd_net(cfg, rest)
        if cmd == "profiles":
            from .envcli import cmd_profiles
            return cmd_profiles(cfg, rest)
        if cmd == "requirements":
            from .envcli import cmd_requirements
            return cmd_requirements(cfg, reg, resolve, rest, yes=ns.yes)
        if cmd == "image":
            from .envcli import cmd_image
            return cmd_image(cfg, reg, resolve, rest)
        if cmd == "images":
            from .envcli import cmd_images
            return cmd_images(cfg, reg, rest)
        if cmd == "github":
            from .gitcfg import cmd_github
            return cmd_github(cfg, reg, resolve, rest)
        if cmd == "review":
            from .review import run as review_run
            rec, _, _ = project_arg(cfg, reg, rest, "review")
            require_copy(rec, "`dev review`")
            review_run(cfg, reg, rec, sys.stdout)
            return 0
        if cmd == "doctor":
            ap = sub_parser("doctor")
            ap.add_argument("project", nargs="?")
            ap.add_argument("--no-network", action="store_true")
            dns = ap.parse_args(rest)
            rec = None
            try:
                rec, _ = resolve(cfg, reg, dns.project, init_ok=False, any_state=True)
            except DevError as e:
                if dns.project:
                    raise
                info(f"no project checks: {e}")
            return cmd_doctor(cfg, reg, rec, network=not dns.no_network)
        if cmd == "status":
            rec, _, _ = project_arg(cfg, reg, rest, "status", any_state=True)
            cmd_status(cfg, reg, rec)
            return 0
        if cmd == "stop":
            rec, _, _ = project_arg(cfg, reg, rest, "stop", any_state=True)
            stop(cfg, reg, rec)
            return 0
        if cmd == "backup":
            rec, _, bns = project_arg(cfg, reg, rest, "backup", extra=[
                (("--list",), {"action": "store_true"}),
                (("--verify",), {"nargs": "?", "const": "latest", "metavar": "CHECKPOINT"})])
            require_copy(rec, "`dev backup`")
            store = Store(cfg, rec["id"])
            if bns.list:
                for n in store.list():
                    s = read_json(os.path.join(store.checkpoints, n, "summary.json"), {})
                    print(f"{n:<40} {s.get('files', '?'):>7} files {human_bytes(s.get('bytes', 0)):>10}  "
                          f"warnings {s.get('warnings', 0)}")
                print(f"total stored: {human_bytes(store.usage())} in {store.root}")
                return 0
            if bns.verify:
                verify_checkpoint(cfg, reg, rec, bns.verify)
                return 0
            name, m, _ = checkpoint(cfg, reg, rec, "manual")
            return 0
        if cmd == "diff":
            rec, _, dns = project_arg(cfg, reg, rest, "diff", extra=[
                (("--stat",), {"action": "store_true"}),
                (("--original",), {"action": "store_true", "help": "what changed in the original since import"}),
                (("--no-checkpoint",), {"action": "store_true", "help": "compare the last checkpoint only"})])
            require_copy(rec, "`dev diff`")
            store = Store(cfg, rec["id"])
            out = io.StringIO()
            if dns.original:
                n = original_diff(cfg, reg, rec, out, stat_only=dns.stat)
                title = f"Original {rec['source']} compared with the baseline ({n} files differ)"
            else:
                if not dns.no_checkpoint:
                    checkpoint(cfg, reg, rec, "diff", quiet=True)
                latest = store.latest()
                n = render_diff(store, store.load(rec["baseline"]), latest, out, stat_only=dns.stat)
                title = f"Checkout compared with the baseline ({n} files differ; as of {latest['name']})"
            _page(title + "\n" + out.getvalue())
            return 0
        if cmd == "export":
            rec, _, _ = project_arg(cfg, reg, rest, "export")
            require_copy(rec, "`dev export`")
            dest, n = export_review(cfg, reg, rec)
            info(f"export of {n} changed repositories written to {dest} (start with SUMMARY.md)")
            return 0
        if cmd == "restore":
            ap = sub_parser("restore")
            ap.add_argument("args", nargs="+", metavar="[PROJECT] DEST")
            ap.add_argument("--checkpoint", default="latest")
            rns = ap.parse_intermixed_args(rest)
            if len(rns.args) > 2:
                raise DevError("usage: dev restore [PROJECT] [--checkpoint N] DEST")
            project = rns.args[0] if len(rns.args) == 2 else None
            rec, _ = resolve(cfg, reg, project, init_ok=False, any_state=True)
            require_copy(rec, "`dev restore`")
            final = restore(cfg, reg, rec, rns.checkpoint, rns.args[-1])
            info(f"restored into {final}. It is a new, independent copy; nothing else was changed.")
            return 0
    except DevError as e:
        print(f"dev: {e}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("dev: interrupted", file=sys.stderr)
        return 130
    return 0


def _page(text):
    if sys.stdout.isatty() and os.path.exists("/usr/bin/less"):
        p = subprocess.Popen(["/usr/bin/less", "-FX"], stdin=subprocess.PIPE, env=sanitized_env({"LESSSECURE": "1"}))
        try:
            p.communicate(text.encode())
        except BrokenPipeError:
            pass
    else:
        sys.stdout.write(text)
