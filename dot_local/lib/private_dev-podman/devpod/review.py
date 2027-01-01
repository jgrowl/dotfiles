"""`dev review`: bring a project's proposed commits into the original as a
review branch, without running anything from them.

1. `dev export` machinery checkpoints the checkout and writes a bundle of the
   commits since the baseline (everything stays in the host export dir).
2. The bundle's branch is fetched into the original as a NEW branch
   `review/<name>-<stamp>`. The original's HEAD, index, working tree and other
   refs are untouched; nothing is checked out. Git runs with hooks,
   fsmonitor and automatic maintenance disabled and with object checking
   (a malformed object aborts the fetch).
3. A raw summary is printed: commits, changed files, and the changes that
   deserve the closest reading (hooks, templates, scripts, launcher and
   security sources; executables and symlinks).

Only the root repository is imported; nested repositories are listed with
their export directory. Reviewing, testing and applying are separate, manual
steps (ARCHITECTURE.md, "Developing the dotfiles safely").
"""

import fnmatch
import hashlib
import os
import re
import subprocess
import time

from .config import GIT, sanitized_env
from .projects import ProjectSettings
from .store import Store
from .util import DevError, clean, info
from .workflow import export_review

GIT_SAFE = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "gc.auto=0",
            "-c", "maintenance.auto=false", "-c", "transfer.fsckObjects=true", "-c", "fetch.fsckObjects=true",
            "-c", "diff.external=", "-c", "core.pager=cat"]

# Paths whose changes can alter what runs, on the host or in a sandbox, by
# category. Projects add their own launcher/security paths with
# projects.toml `review_sensitive`.
CATEGORIES = [
    ("Git hooks and repository config", [
        ".githooks/*", ".githooks/**", ".gitattributes", "**/.gitattributes", ".gitmodules", ".gitconfig",
        ".git*/**"]),
    ("chezmoi templates and scripts (run when rendered or applied)", [
        "*.tmpl", "**/*.tmpl", ".chezmoi*", "**/.chezmoi*", "run_*", "**/run_*", "**/.chezmoiscripts/**"]),
    ("build, agent and editor configuration", [
        ".devpod.toml", ".claude/**", ".mcp.json", "CLAUDE.md", "AGENTS.md", "**/CLAUDE.md", "Justfile", "justfile",
        "Makefile", "build.rs", "**/build.rs", "package.json", "**/package.json", ".github/**", ".envrc", ".nvim.lua",
        ".nvimrc", ".exrc", ".cargo/config*", "**/.cargo/config*"]),
]
LAUNCHER_CATEGORY = "launcher and security configuration (projects.toml review_sensitive)"
DEFAULT_SENSITIVE = [p for _, pats in CATEGORIES for p in pats]


def _git(source, args, check=True, timeout=600):
    p = subprocess.run([GIT, "-C", source, *GIT_SAFE, *args], env=sanitized_env({"GIT_TERMINAL_PROMPT": "0"}),
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
    if check and p.returncode != 0:
        raise DevError(f"git {' '.join(args[:2])} failed: {clean(p.stderr.decode(errors='replace').strip()[-600:])}")
    return p


def _match(path, patterns):
    return any(fnmatch.fnmatchcase(path, pat) or fnmatch.fnmatchcase(path, pat.replace("**/", "")) for pat in patterns)


def run(cfg, reg, rec, out):
    if rec.get("kind") == "plain":
        raise DevError("dev review needs a Git project (use `dev export` for plain directories)")
    name = (rec.get("aliases") or [rec["id"]])[0]
    source = rec["source"]
    if not os.path.isdir(os.path.join(source, ".git")):
        raise DevError(f"{source} has no .git directory (linked worktrees and external Git directories are not "
                       "supported by dev review; use `dev export`)")
    dest, n = export_review(cfg, reg, rec)
    store = Store(cfg, rec["id"])
    latest = store.latest()
    root = next((r for r in latest["repos"] if r["path"] == "" and r["kind"] == "git"), None)
    if root is None:
        raise DevError("the checkout's root is not a Git repository")
    others = [d for d in sorted(os.listdir(dest)) if re.match(r"^[0-9]{2}-", d) and d[3:] != "root"]
    rootdir = next((os.path.join(dest, d) for d in os.listdir(dest) if d[3:] == "root"), None)
    bundle = os.path.join(rootdir, "commits.bundle") if rootdir else None
    head = root["head"]
    ref = head.get("ref") if head.get("type") != "detached" else None
    w = out.write
    w(f"Export: {dest} (SUMMARY.md)\n")
    if others:
        w("Nested repositories with changes (not imported; see their export directories): "
          + ", ".join(o[3:].replace("__", "/") for o in others) + "\n")
    if not bundle or not os.path.exists(bundle):
        w("No new commits in the root repository since the baseline.\n")
        if rootdir and os.path.exists(os.path.join(rootdir, "working.diff")):
            w(f"Uncommitted changes only: {os.path.join(rootdir, 'working.diff')}\n")
        return None
    if not ref or not ref.startswith("refs/heads/"):
        raise DevError("the checkout's HEAD is detached; commit on a branch in the sandbox first")
    heads = _git(source, ["bundle", "list-heads", bundle]).stdout.decode(errors="replace").split("\n")
    if not any(line.endswith(" " + ref) for line in heads):
        raise DevError(f"the export bundle has no {ref}")
    branch = f"review/{name}-{time.strftime('%Y%m%dT%H%M%S')}"
    if _git(source, ["rev-parse", "--verify", "--quiet", f"refs/heads/{branch}"], check=False).returncode == 0:
        raise DevError(f"branch {branch} already exists")
    _git(source, ["fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--no-auto-maintenance",
                  bundle, f"{ref}:refs/heads/{branch}"])
    base = _git(source, ["merge-base", "HEAD", branch], check=False).stdout.decode().strip()
    if not base:
        raise DevError(f"{branch} shares no history with the original's HEAD (fetched; inspect it with git log)")
    info(f"fetched {ref} of the checkout into {source} as branch {branch} (not checked out; hooks disabled)")
    summarize(cfg, rec, store, source, base, branch, rootdir, out, ref)
    return branch


def uncommitted_paths(store, baseline, latest):
    """Paths of the root repository that differ from its index or are
    staged, among those changed since the baseline (the Git blob ID is
    computed from the stored content only for those)."""
    from .workflow import file_changes
    base = next((r for r in baseline["repos"] if r["path"] == ""), None)
    root = next((r for r in latest["repos"] if r["path"] == ""), None)
    if not root or root.get("kind") != "git":
        return []
    index = {e[3]: e[1] for e in root.get("index", []) if e[2] == 0}
    out = set()
    for path, _, now in file_changes(base, root):
        if now is None:
            if path in index:
                out.add(path)       # deleted but still in the index
            continue
        if now[1] == "l":
            data = now[2].encode()
        else:
            data = store.read_object(now[3])
        oid = hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()
        if index.get(path) != oid:
            out.add(path)           # modified or untracked
    staged = root.get("staged_blobs") or {}
    out |= {e[3] for e in root.get("index", []) if e[1] in staged}
    return sorted(out)


def _rev(source, what):
    return _git(source, ["rev-parse", "--short=12", what], check=False).stdout.decode().strip() or "?"


def summarize(cfg, rec, store, source, base, branch, rootdir, out, ref):
    """The concise review summary of `dev review`."""
    w = out.write
    rng = f"{base}..{branch}"
    host_head = _git(source, ["symbolic-ref", "--short", "-q", "HEAD"], check=False).stdout.decode().strip() or "detached"
    log = _git(source, ["log", "--no-show-signature", "--format=%h %s", rng]).stdout.decode(errors="replace").splitlines()
    ahead = int(_git(source, ["rev-list", "--count", f"{branch}..HEAD"]).stdout.decode().strip() or 0)
    raw = _git(source, ["diff", "--no-ext-diff", "--no-textconv", "--raw", "-M", rng]).stdout.decode(errors="replace")
    _, entry = ProjectSettings(cfg).entry(rec)
    launcher = list(entry.get("review_sensitive", []))
    files, attention, modes = [], {}, []
    for line in raw.splitlines():
        if not line.startswith(":") or "\t" not in line:
            continue
        meta, *paths = line.split("\t")
        old_mode, new_mode, _, _, status = meta[1:].split()
        status = status[0]
        shown = " -> ".join(clean(p) for p in paths)
        files.append(f"{status} {shown}")
        if new_mode in ("100755", "120000") and new_mode != old_mode:
            modes.append(f"{'executable' if new_mode == '100755' else 'symlink'} ({status}) {shown}")
        for title, pats in CATEGORIES + [(LAUNCHER_CATEGORY, launcher)]:
            if pats and any(_match(p, pats) for p in paths):
                attention.setdefault(title, []).append(f"{status} {shown}")
    baseline = store.load(rec["baseline"])
    left_out = [p for p, why in baseline.get("excluded", []) if "import policy" in why]
    uncommitted = uncommitted_paths(store, baseline, store.latest())
    g = f"git -C {source} -c core.hooksPath=/dev/null"
    w(f"\nReview {(rec.get('aliases') or [rec['id']])[0]}: {len(log)} incoming commit(s), {len(files)} changed file(s)\n")
    w(f"  original    {source} ({host_head} at {_rev(source, 'HEAD')}; not checked out, not changed)\n")
    w(f"  proposed    {branch} at {_rev(source, branch)} (the checkout's {clean(ref.removeprefix('refs/heads/'))}; "
      f"based on {base[:12]})\n")
    w("  divergence  " + (f"the original has {ahead} commit(s) the proposal lacks: merge or rebase, not fast-forward\n"
                          if ahead else "none: the original's HEAD is in the proposal's history (fast-forward)\n"))
    w("commits\n" + "".join(f"  {clean(c)}\n" for c in log[:30]) + (f"  ... {len(log) - 30} more\n" if len(log) > 30 else ""))
    w("files\n" + "".join(f"  {f}\n" for f in files[:60]) + (f"  ... {len(files) - 60} more\n" if len(files) > 60 else ""))
    if attention or modes:
        w("ATTENTION (read these before anything from the branch runs)\n")
        for title, items in attention.items():
            w(f"  {title}:\n" + "".join(f"    {i}\n" for i in items))
        if modes:
            w("  new executables and symlinks:\n" + "".join(f"    {m}\n" for m in modes))
    else:
        w("ATTENTION   nothing in the sensitive categories; still read the diff\n")
    w("not transferred\n")
    w("  uncommitted changes in the checkout: " + (f"{len(uncommitted)} ({', '.join(clean(p) for p in uncommitted[:5])}"
                                                    f"{', ...' if len(uncommitted) > 5 else ''}); commit them in the "
                                                    "sandbox to include them" if uncommitted else "none") + "\n")
    w(f"  untracked files left out at import (import_untracked = false): {len(left_out)}\n")
    w("inspect (no hooks, external diff helpers, text conversion or rendering)\n"
      f"  {g} log --no-show-signature --stat {base[:12]}..{branch}\n"
      f"  {g} diff --no-ext-diff --no-textconv {base[:12]} {branch}\n"
      f"  {g} diff --no-ext-diff --no-textconv {base[:12]} {branch} -- PATH\n"
      "then (see GUIDE.md, \"Adopting changes\")\n"
      f"  {g} merge --ff-only {branch}      # adopt; chezmoi apply TARGET... separately\n"
      f"  git -C {source} branch -D {branch}                             # reject\n")
