"""Host-protected, versioned source checkpoints.

Layout under ~/.local/state/dev-podman/backups/<project-id>/:
  objects/<aa>/<sha256>      file and staged-blob contents (content-addressed)
  bundles/<sha256>.bundle    Git bundles (baseline: full; later: delta vs baseline)
  checkpoints/<name>/        manifest.json (+ summary.json); published atomically
  tmp/                       private staging for incoming data

Everything received from the isolated helper is untrusted: frame names, sizes,
hashes, paths and manifest fields are validated here before anything is kept.
"""

import hashlib
import json
import os
import re
import secrets
import shutil
import time

from .util import DevError, ensure_private_dir, rename_noreplace, write_json

SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
OID_RE = re.compile(r"^([0-9a-f]{40}|[0-9a-f]{64})$")
REF_RE = re.compile(r"^refs/[\x21-\x7e]+$")
MODE_RE = re.compile(r"^(100644|100755|120000|160000|040000)$")
CP_RE = re.compile(r"^[0-9]{4}-[0-9]{8}T[0-9]{6}-[a-z-]{1,20}$")
FRAME_RE = re.compile(r"^(blob/[0-9a-f]{64}|git/[0-9]{1,5}/([0-9a-f]{40}|[0-9a-f]{64})|bundle/[0-9]{1,5}|patch/[0-9]{1,5}|manifest\.json)$")
MAX_MANIFEST = 256 << 20
MAX_PATCH = 1 << 30
CHUNK = 1 << 20


def check_rel(path, allow_empty=False):
    if not isinstance(path, str):
        raise DevError("manifest: path is not a string")
    if path == "" and allow_empty:
        return path
    if (not path or "\x00" in path or path.startswith("/") or len(path) > 4096
            or any(p in ("", ".", "..") for p in path.split("/"))):
        raise DevError(f"manifest: unsafe path {path!r}")
    return path


class Store:
    def __init__(self, cfg, pid):
        self.cfg = cfg
        self.pid = pid
        self.root = os.path.join(cfg.backups_dir, pid)
        self.objects = os.path.join(self.root, "objects")
        self.bundles = os.path.join(self.root, "bundles")
        self.checkpoints = os.path.join(self.root, "checkpoints")
        self.tmp = os.path.join(self.root, "tmp")

    def ensure(self):
        for d in (self.root, self.objects, self.bundles, self.checkpoints, self.tmp):
            ensure_private_dir(d)

    # -- objects -------------------------------------------------------------

    def object_path(self, sha):
        return os.path.join(self.objects, sha[:2], sha)

    def bundle_path(self, sha):
        return os.path.join(self.bundles, sha + ".bundle")

    def has_object(self, sha):
        return SHA256_RE.match(sha) and os.path.isfile(self.object_path(sha))

    def _keep(self, tmp, final):
        os.makedirs(os.path.dirname(final), mode=0o700, exist_ok=True)
        if os.path.exists(final):
            os.unlink(tmp)
            return False
        os.chmod(tmp, 0o400)
        try:
            rename_noreplace(tmp, final)
        except FileExistsError:
            os.unlink(tmp)
            return False
        return True

    def read_object(self, sha):
        if not SHA256_RE.match(sha):
            raise DevError("bad object name")
        with open(self.object_path(sha), "rb") as f:
            return f.read()

    # -- ingestion -------------------------------------------------------------

    def ingest(self, stream, limit_bytes, min_free=0):
        """Read the helper's frame stream; store blobs and bundles.

        Returns dict(manifest=..., bundles={idx: sha}, git={(idx, oid): sha},
        patches={idx: tmp_path}, received=bytes, new_objects=n).
        """
        res = {"manifest": None, "bundles": {}, "git": {}, "patches": {}, "received": 0, "new_objects": 0}
        total = 0
        next_space_check = 0

        def read_exact(n):
            nonlocal total, next_space_check
            buf = bytearray()
            while len(buf) < n:
                b = stream.read(n - len(buf))
                if not b:
                    raise DevError("helper stream ended early (export incomplete)")
                buf += b
            total += n
            if total > limit_bytes:
                raise DevError(f"export exceeded the {limit_bytes >> 30} GiB limit (max_export_gib)")
            if min_free and total >= next_space_check:
                st = os.statvfs(self.tmp)
                if st.f_bavail * st.f_frsize < min_free:
                    raise DevError("backup filesystem is running out of space; export stopped (min_backup_free_gib)")
                next_space_check = total + (256 << 20)
            return bytes(buf)

        def u32():
            return int.from_bytes(read_exact(4), "big")

        while True:
            nlen = u32()
            if nlen == 0:
                break
            if nlen > 255:
                raise DevError("helper stream: bad frame header")
            name = read_exact(nlen).decode("ascii", "strict")
            if not FRAME_RE.match(name):
                raise DevError(f"helper stream: unexpected frame {name[:80]!r}")
            if res["manifest"] is not None:
                raise DevError("helper stream: data after manifest")
            tmp = os.path.join(self.tmp, f"in-{secrets.token_hex(8)}")
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
            h256 = hashlib.sha256()
            size = 0
            mem = bytearray() if name == "manifest.json" or name.startswith("git/") else None
            try:
                while True:
                    clen = u32()
                    if clen == 0:
                        break
                    if clen > CHUNK:
                        raise DevError("helper stream: oversized chunk")
                    data = read_exact(clen)
                    size += clen
                    h256.update(data)
                    if mem is not None:
                        mem += data
                        if name == "manifest.json" and size > MAX_MANIFEST:
                            raise DevError("helper stream: manifest too large")
                    if name.startswith("patch/") and size > MAX_PATCH:
                        raise DevError("helper stream: patch series too large")
                    os.write(fd, data)
                os.fsync(fd)
            finally:
                os.close(fd)
            sha = h256.hexdigest()
            kind = name.split("/", 1)[0]
            if kind == "blob":
                if name[5:] != sha:
                    os.unlink(tmp)
                    raise DevError("helper stream: blob content does not match its name")
                if self._keep(tmp, self.object_path(sha)):
                    res["new_objects"] += 1
            elif kind == "git":
                _, idx, oid = name.split("/")
                h = hashlib.sha1() if len(oid) == 40 else hashlib.sha256()
                h.update(b"blob %d\x00" % len(mem))
                h.update(mem)
                if h.hexdigest() != oid:
                    os.unlink(tmp)
                    raise DevError("helper stream: staged blob does not match its Git object id")
                if self._keep(tmp, self.object_path(sha)):
                    res["new_objects"] += 1
                res["git"][(int(idx), oid)] = sha
            elif kind == "bundle":
                self._keep(tmp, self.bundle_path(sha))
                res["bundles"][int(name.split("/")[1])] = sha
            elif kind == "patch":
                res["patches"][int(name.split("/")[1])] = tmp
            else:
                os.unlink(tmp)
                try:
                    res["manifest"] = json.loads(bytes(mem))
                except ValueError as e:
                    raise DevError("helper stream: malformed manifest") from e
        if stream.read(1):
            raise DevError("helper stream: trailing data")
        if res["manifest"] is None:
            raise DevError("helper stream: no manifest (export incomplete)")
        res["received"] = total
        return res

    # -- manifests -------------------------------------------------------------

    def build_manifest(self, raw, ingest, kind, origin, baseline=None, chain=None):
        """Validate the helper manifest and convert it into a stored manifest.

        chain: list the baseline's bundles before the new ones (default: for
        workspace checkpoints). A re-baseline (reinit) chains onto the
        previous baseline, so its bundles hold only the new history."""
        if chain is None:
            chain = origin == "workspace" and kind != "baseline"
        if not isinstance(raw, dict) or raw.get("format") != 1 or not isinstance(raw.get("repos"), list):
            raise DevError("manifest: unsupported format")
        base_repos = {r["path"]: r for r in (baseline or {}).get("repos", [])}
        repos = []
        seen_paths = set()
        repo_paths = []
        for r in raw["repos"]:
            path = check_rel(r.get("path", ""), allow_empty=True)
            if path in seen_paths:
                raise DevError("manifest: duplicate repository")
            seen_paths.add(path)
            repo_paths.append(path)
            k = r.get("kind")
            if k not in ("git", "plain"):
                raise DevError("manifest: bad repository kind")
            out = {"path": path, "kind": k}
            files = []
            fseen = set()
            for ent in r.get("files", []):
                if not isinstance(ent, list) or len(ent) < 3:
                    raise DevError("manifest: bad file entry")
                p = check_rel(ent[0])
                if ".git" in p.split("/"):
                    raise DevError("manifest: file inside .git")
                if p in fseen:
                    raise DevError("manifest: duplicate file")
                fseen.add(p)
                if ent[1] == "f":
                    mode, sha, size = ent[2], ent[3], ent[4]
                    if mode not in (0o644, 0o755) or not SHA256_RE.match(sha) or not isinstance(size, int):
                        raise DevError("manifest: bad file fields")
                    if not self.has_object(sha):
                        raise DevError(f"manifest: content for {p} was not received")
                    key = ent[5] if len(ent) > 5 and isinstance(ent[5], str) and len(ent[5]) < 100 else ""
                    files.append([p, "f", mode, sha, size, key])
                elif ent[1] == "l":
                    tgt = ent[2]
                    if not isinstance(tgt, str) or "\x00" in tgt or len(tgt) > 4096:
                        raise DevError("manifest: bad symlink")
                    files.append([p, "l", tgt])
                else:
                    raise DevError("manifest: bad file type")
            files.sort(key=lambda e: e[0])
            out["files"] = files
            if k == "git":
                fmt = r.get("object_format")
                if fmt not in ("sha1", "sha256"):
                    raise DevError("manifest: bad object format")
                out["object_format"] = fmt
                head = r.get("head") or {}
                if head.get("type") not in ("branch", "unborn", "detached"):
                    raise DevError("manifest: bad HEAD")
                if head.get("oid") is not None and not OID_RE.match(head["oid"]):
                    raise DevError("manifest: bad HEAD oid")
                if head["type"] != "detached" and not REF_RE.match(head.get("ref", "")):
                    raise DevError("manifest: bad HEAD ref")
                out["head"] = {k2: head.get(k2) for k2 in ("type", "ref", "oid")}
                refs = r.get("refs") or {}
                if not all(REF_RE.match(a) and OID_RE.match(b) for a, b in refs.items()):
                    raise DevError("manifest: bad refs")
                out["refs"] = dict(sorted(refs.items()))
                index = []
                for e in r.get("index", []):
                    if (not isinstance(e, list) or len(e) != 4 or not MODE_RE.match(e[0])
                            or not OID_RE.match(e[1]) or e[2] not in (0, 1, 2, 3)):
                        raise DevError("manifest: bad index entry")
                    index.append([e[0], e[1], e[2], check_rel(e[3])])
                out["index"] = index
                idx = r.get("repo_index")
                staged = {}
                for oid in r.get("staged", []):
                    sha = ingest["git"].get((idx, oid))
                    if not sha:
                        raise DevError("manifest: staged blob not received")
                    staged[oid] = sha
                out["staged_blobs"] = staged
                new_bundles = []
                for bi in r.get("bundle_members", []):
                    sha = ingest["bundles"].get(bi)
                    if not sha or bi != idx:
                        raise DevError("manifest: bundle not received")
                    new_bundles.append(sha)
                base = base_repos.get(path)
                if chain and base:
                    out["bundles"] = list(base.get("bundles", [])) + new_bundles
                else:
                    out["bundles"] = new_bundles
                if origin != "review" and (out["refs"] or out["head"].get("oid")) and not out["bundles"]:
                    raise DevError(f"manifest: repository {path or '.'} has history but no bundle")
                stash = []
                for e in r.get("stash", []) or []:
                    if not (isinstance(e, list) and len(e) == 2 and isinstance(e[0], str) and OID_RE.match(e[0])
                            and isinstance(e[1], str)):
                        raise DevError("manifest: bad stash entry")
                    stash.append([e[0], e[1][:500]])
                out["stash"] = stash
                out["gitlink_dirs"] = sorted(check_rel(g) for g in r.get("gitlink_dirs", []) or [])
                out["has_gitlinks"] = bool(r.get("has_gitlinks"))
                log = {}
                for ref, entries in (r.get("log") or {}).items():
                    if ref == "HEAD" and isinstance(entries, list):
                        log[ref] = [[str(a)[:64], str(b)[:300]] for a, b in entries[:200]
                                    if isinstance(a, str) and isinstance(b, str)]
                out["log"] = log
                out["_patch"] = ingest["patches"].get(idx)
            repos.append(out)
        # A repository's files must not lie inside another (nested) repository.
        for r in repos:
            inner = [p for p in repo_paths if p != r["path"] and (r["path"] == "" or p.startswith(r["path"] + "/"))]
            if not inner:
                continue
            for ent in r["files"]:
                full = ent[0] if not r["path"] else f"{r['path']}/{ent[0]}"
                for p in inner:
                    if full.startswith(p + "/"):
                        raise DevError("manifest: file overlaps a nested repository")
        links = []
        for ent in raw.get("extra_links", []):
            if not isinstance(ent, list) or len(ent) != 3 or ent[2] not in ("keep", "remap", "relative"):
                raise DevError("manifest: bad link entry")
            p = check_rel(ent[0])
            if ".git" in p.split("/") or not isinstance(ent[1], str) or "\x00" in ent[1]:
                raise DevError("manifest: bad link entry")
            links.append([p, ent[1], ent[2]])
        repos.sort(key=lambda r: (r["path"].count("/") if r["path"] else -1, r["path"]))

        def strs(key, n=2):
            out = []
            for e in raw.get(key, []) or []:
                if isinstance(e, list):
                    out.append([str(x)[:2000] for x in e[:n]])
                elif isinstance(e, str):
                    out.append(e[:2000])
            return out

        manifest = {
            "format": 1, "project": self.pid, "kind": kind, "origin": origin,
            "created": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
            "repos": repos, "extra_links": sorted(links),
            "excluded": strs("excluded"), "warnings": strs("warnings"),
            "missing_deps": strs("missing_deps"), "unsupported": strs("unsupported"),
        }
        if baseline:
            manifest["baseline"] = baseline.get("name")
        return manifest

    # -- checkpoints -----------------------------------------------------------

    def list(self):
        try:
            names = sorted(n for n in os.listdir(self.checkpoints) if CP_RE.match(n))
        except FileNotFoundError:
            return []
        return names

    def load(self, name):
        if not CP_RE.match(name):
            raise DevError(f"bad checkpoint name {name!r}")
        with open(os.path.join(self.checkpoints, name, "manifest.json"), "rb") as f:
            m = json.load(f)
        m["name"] = name
        return m

    def latest(self):
        names = self.list()
        return self.load(names[-1]) if names else None

    def find(self, ref):
        """Checkpoint by full name, sequence number or 'latest'/'baseline'."""
        names = self.list()
        if ref in (None, "latest"):
            if not names:
                raise DevError("no checkpoints yet")
            return names[-1]
        if ref == "baseline":
            # The current baseline: the last one (`dev reinit` adds one).
            for n in reversed(names):
                if n.endswith("-baseline"):
                    return n
            raise DevError("no baseline checkpoint")
        for n in names:
            if n == ref or (ref.isdigit() and n.startswith(f"{int(ref):04d}-")):
                return n
        raise DevError(f"no checkpoint {ref!r}")

    def publish(self, manifest):
        self.ensure()
        names = self.list()
        seq = int(names[-1][:4]) + 1 if names else 1
        name = f"{seq:04d}-{time.strftime('%Y%m%dT%H%M%S')}-{manifest['kind']}"
        manifest = json.loads(json.dumps({k: v for k, v in manifest.items() if k != "name"}))
        for r in manifest["repos"]:
            r.pop("_patch", None)
        tmpdir = os.path.join(self.tmp, f"cp-{secrets.token_hex(6)}")
        os.mkdir(tmpdir, 0o700)
        write_json(os.path.join(tmpdir, "manifest.json"), manifest, 0o400)
        write_json(os.path.join(tmpdir, "summary.json"), summarize(manifest), 0o400)
        rename_noreplace(tmpdir, os.path.join(self.checkpoints, name))
        return name

    def usage(self):
        total = 0
        for dirpath, _, files in os.walk(self.root):
            for f in files:
                try:
                    total += os.lstat(os.path.join(dirpath, f)).st_size
                except OSError:
                    pass
        return total

    def clean_tmp(self):
        try:
            for n in os.listdir(self.tmp):
                p = os.path.join(self.tmp, n)
                if os.path.isdir(p) and not os.path.islink(p):
                    shutil.rmtree(p)
                else:
                    os.unlink(p)
        except FileNotFoundError:
            pass


def normalized(manifest):
    """Content of a manifest that matters for equality (no keys, logs, bundles)."""
    repos = []
    for r in manifest["repos"]:
        nr = {"path": r["path"], "kind": r["kind"],
              "files": [e[:4] if e[1] == "f" else e for e in r["files"]]}
        if r["kind"] == "git":
            nr.update(head=r["head"], refs=r["refs"], index=r["index"], staged=sorted(r.get("staged_blobs", {})),
                      stash=r.get("stash", []), gitlink_dirs=r.get("gitlink_dirs", []))
        repos.append(nr)
    links = [[p, t if k != "remap" else None, k] for p, t, k in manifest.get("extra_links", [])]
    return json.dumps({"repos": repos, "links": sorted(links, key=lambda x: x[0])}, sort_keys=True)


def summarize(manifest):
    files = sum(len(r["files"]) for r in manifest["repos"])
    size = sum(e[4] for r in manifest["repos"] for e in r["files"] if e[1] == "f")
    return {
        "kind": manifest["kind"], "origin": manifest["origin"], "created": manifest["created"],
        "repos": len(manifest["repos"]), "files": files, "bytes": size,
        "excluded": len(manifest.get("excluded", [])), "warnings": len(manifest.get("warnings", [])),
    }


def compare(a, b):
    """Human-readable differences between two manifests' normalized content."""
    diffs = []
    ra = {r["path"]: r for r in a["repos"]}
    rb = {r["path"]: r for r in b["repos"]}
    for p in sorted(set(ra) | set(rb)):
        x, y = ra.get(p), rb.get(p)
        label = p or "."
        if x is None or y is None:
            diffs.append(f"{label}: repository present in only one side")
            continue
        if x["kind"] == "git" and y["kind"] == "git":
            if x["head"] != y["head"]:
                diffs.append(f"{label}: HEAD differs")
            if x["refs"] != y["refs"]:
                diffs.append(f"{label}: refs differ")
            if x["index"] != y["index"]:
                diffs.append(f"{label}: index differs")
            if x.get("stash", []) != y.get("stash", []):
                diffs.append(f"{label}: stash list differs")
            if x.get("gitlink_dirs", []) != y.get("gitlink_dirs", []):
                diffs.append(f"{label}: unpopulated submodule directories differ")
        fx = {e[0]: e[:4] if e[1] == "f" else e for e in x["files"]}
        fy = {e[0]: e[:4] if e[1] == "f" else e for e in y["files"]}
        for f in sorted(set(fx) | set(fy)):
            if fx.get(f) != fy.get(f):
                diffs.append(f"{label}: {f} differs")
                if len(diffs) > 50:
                    return diffs
    la = {e[0]: (e[1] if e[2] != "remap" else None) for e in a.get("extra_links", [])}
    lb = {e[0]: (e[1] if e[2] != "remap" else None) for e in b.get("extra_links", [])}
    for p in sorted(set(la) | set(lb)):
        if la.get(p) != lb.get(p):
            diffs.append(f"link {p} differs")
    return diffs
