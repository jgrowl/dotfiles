#!/usr/bin/python3 -I
"""Unit tests for profiles, descriptors, approvals and image identities.

No containers are started and no images are built: this runs the source
launcher library (srcenv.py) against fixture catalogs and descriptors in a
temporary directory. `podman info` is called once for the architecture.

Usage: scripts/tests/dev-podman/profiles-unit.py [--keep]
"""

import io
import json
import os
import shutil
import sys
import tempfile
import time

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import srcenv  # noqa: E402

RESULTS = []


def check(name, cond, detail=""):
    RESULTS.append((bool(cond), name))
    print(f"[{'PASS' if cond else 'FAIL'}] {name}" + (f": {detail}" if detail and not cond else ""))


def raises(fn, *a, contains=None, **kw):
    try:
        fn(*a, **kw)
    except Exception as e:  # noqa: BLE001
        return contains is None or contains in str(e), str(e)
    return False, "no exception"


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


FRAG = "ARG DEVPOD_PARENT\nFROM ${DEVPOD_PARENT}\nRUN true\n"
DEB = "docker.io/library/debian:trixie-slim@sha256:" + "0" * 64


def fixture_catalog(root, profiles, order=None, extra=""):
    """profiles: {name: profile.toml text}."""
    shutil.rmtree(root, ignore_errors=True)
    os.makedirs(os.path.join(root, "profiles"))
    os.makedirs(os.path.join(root, "builders"))
    order = order or list(profiles)
    write(os.path.join(root, "profiles", "catalog.toml"),
          f'schema = 1\ndebian_image = "{DEB}"\narchitectures = []\norder = {json.dumps(order)}\n{extra}')
    for n, text in profiles.items():
        write(os.path.join(root, "profiles", n, "profile.toml"), text)
        write(os.path.join(root, "profiles", n, "Containerfile"), FRAG)
    return os.path.join(root, "profiles"), os.path.join(root, "builders")


def prof(desc="x", requires=(), conflicts=(), variant=None):
    t = f'description = "{desc}"\nrequires = {json.dumps(list(requires))}\nconflicts = {json.dumps(list(conflicts))}\n'
    if variant:
        t += f'[variant]\narg = "V"\ndefault = "{variant[0]}"\nallowed = {json.dumps(variant)}\n'
    return t


def main():
    keep = "--keep" in sys.argv
    T = tempfile.mkdtemp(prefix="devpod-unit-", dir=os.path.join(srcenv.HOME, ".cache"))
    paths = srcenv.install(os.path.join(T, "inst"), with_drives=False)
    os.environ["DEVPOD_CONFIG_DIR"] = paths["cfg"]
    os.environ["DEVPOD_STATE_DIR"] = paths["state"]
    sys.path.insert(0, paths["lib"])
    from devpod.catalog import Catalog
    from devpod import descriptor as desc
    from devpod import requirements as reqs
    from devpod import images
    from devpod.config import Config
    from devpod.projects import ProjectSettings

    cfg = Config()
    real = Catalog(cfg.profiles_dir, cfg.builders_dir)

    # -- the real catalog ------------------------------------------------------
    r = lambda names: real.resolve(names + ["editor"])[0]  # noqa: E731
    check("dotfiles resolves to base, node, dotfiles, editor", r(["dotfiles"]) == ["base", "node", "dotfiles", "editor"])
    rust = r(["rust"])
    check("rust-only gets no browsers, web, wasm, fonts", not {"browsers", "web", "wasm", "fonts"} & set(rust), rust)
    check("rust requires native (C toolchain)", "native" in rust)
    full = r(["rust", "wasm", "web", "browsers", "fonts", "python-xml", "native"])
    check("full Mnemosyne set equals the legacy-equivalent set", full == reqs.LEGACY_EQUIVALENT, full)
    check("resolution is independent of request order",
          real.resolve(["fonts", "rust", "browsers"])[0] == real.resolve(["browsers", "rust", "fonts"])[0])
    _, why = real.resolve(["web"])
    check("dependency reasons are reported", why["native"] == "required by rust" and why["web"] == "requested", why)
    ok, msg = raises(real.resolve, ["rust", "gpu"], contains="unknown profile")
    check("unknown profile rejected with the known list", ok and "known:" in msg, msg)
    check("variant default", real.variant_value("browsers") == "1.66.1")
    ok, msg = raises(real.variant_value, "browsers", "9.9.9", contains="not in the catalog's allowed list")
    check("variant outside the allowed list rejected", ok, msg)

    # -- fixture catalogs: graph errors ------------------------------------------
    fx = os.path.join(T, "fx")
    p, b = fixture_catalog(fx, {"base": prof(), "a": prof(requires=["b"]), "b": prof(requires=["a"])})
    ok, msg = raises(Catalog, p, b, contains="cycle")
    check("dependency cycle rejected with the cycle path", ok and "->" in msg, msg)
    p, b = fixture_catalog(fx, {"base": prof(), "a": prof(requires=["b"]), "b": prof()}, order=["base", "a", "b"])
    ok, msg = raises(Catalog, p, b, contains="must come after")
    check("catalog order violating a dependency rejected", ok, msg)
    p, b = fixture_catalog(fx, {"base": prof(), "a": prof(conflicts=["b"]), "b": prof()})
    c = Catalog(p, b)
    ok, msg = raises(c.resolve, ["a", "b"], contains="cannot be combined")
    check("declared conflict rejected", ok, msg)
    p, b = fixture_catalog(fx, {"base": prof(), "a": prof(requires=["zzz"])})
    ok, msg = raises(Catalog, p, b, contains="unknown profile zzz")
    check("dependency on an unknown profile rejected", ok, msg)
    p, b = fixture_catalog(fx, {"base": prof(), "a": 'description = "x"\nshell = "rm -rf /"\n'})
    ok, msg = raises(Catalog, p, b, contains="unknown key")
    check("unknown key in a profile definition rejected", ok, msg)
    p, b = fixture_catalog(fx, {"base": prof(), "a": prof()})
    write(os.path.join(p, "a", "Containerfile"), "FROM debian\nRUN true\n")
    ok, msg = raises(Catalog, p, b, contains="DEVPOD_PARENT")
    check("fragment whose final stage is not FROM ${DEVPOD_PARENT} rejected", ok, msg)
    p, b = fixture_catalog(fx, {"base": prof(), "a": prof()}, order=["base"])
    ok, msg = raises(Catalog, p, b, contains="not in `order`")
    check("profile directory missing from order rejected", ok, msg)

    # -- descriptor parsing ------------------------------------------------------
    good = b'version = 1\n[environment]\nprofiles = ["rust", "browsers"]\n'
    d1 = desc.parse(good, real)
    d2 = desc.parse(b'# comment\nversion=1\n\n[environment]\nprofiles=[ "browsers",\n  "rust" ]  # reordered\n', real)
    check("formatting, comments and order do not change the normalized form", d1.normalized() == d2.normalized())
    d3 = desc.parse(b'version = 1\n[environment]\nprofiles = ["rust", "browsers"]\nversions = { browsers = "1.66.1" }\n', real)
    check("catalog-allowed version accepted", d3.versions == {"browsers": "1.66.1"})
    bad_cases = {
        "shell command field": (b'version = 1\nrun = "curl x | sh"\n', "commands are not supported"),
        "build instructions": (b'version = 1\n[build]\ncontainerfile = "RUN x"\n', "trusted catalog"),
        "packages": (b'version = 1\n[environment]\npackages = ["nmap"]\n', "catalog profiles"),
        "download URL as profile": (b'version = 1\n[environment]\nprofiles = ["https://x.example/p"]\n', "invalid profile name"),
        "remote image": (b'version = 1\nimage = "docker.io/evil"\n', "trusted catalog"),
        "mounts": (b'version = 1\n[mounts]\nhome = "/home"\n', "host policy"),
        "env injection": (b'version = 1\n[env]\nLD_PRELOAD = "/x"\n', "cannot be injected"),
        "network policy": (b'version = 1\n[network]\nallow = ["evil.example"]\n', "host policy"),
        "proxy": (b'version = 1\nproxy = "http://x"\n', "host policy"),
        "credentials": (b'version = 1\ncredentials = ["claude"]\n', "host policy"),
        "capabilities": (b'version = 1\ncapabilities = ["SYS_ADMIN"]\n', "fixed by the launcher"),
        "privileged": (b'version = 1\nprivileged = true\n', "fixed by the launcher"),
        "resource limits": (b'version = 1\nmemory = "999g"\n', "host policy"),
        "hooks": (b'version = 1\nhooks = { pre = "x" }\n', "not supported"),
        "include": (b'version = 1\ninclude = "../../etc/passwd"\n', "not supported"),
        "unknown nested field": (b'version = 1\n[environment]\nprofiles = []\nextra = 1\n', "unknown field"),
        "GitHub credential choice": (b'version = 1\ngithub_credential = "work"\n', "host policy"),
        "GitHub section": (b'version = 1\n[github]\nreference = "op://x/y/z"\n', "host policy"),
        "Git identity": (b'version = 1\ngit_identity = "other"\n', "host policy"),
        "token": (b'version = 1\ntoken = "ghp_x"\n', "host policy"),
        "nested credential field": (b'version = 1\n[environment]\nprofiles = []\ngithub_credential = "x"\n', "host policy"),
        "unknown profile": (b'version = 1\n[environment]\nprofiles = ["gpu"]\n', "unknown profile gpu"),
        "version outside the list": (b'version = 1\n[environment]\nprofiles = ["browsers"]\nversions = { browsers = "1.0.0" }\n', "not supported"),
        "version for an unlisted profile": (b'version = 1\n[environment]\nprofiles = []\nversions = { browsers = "1.66.1" }\n', "not in environment.profiles"),
        "future schema": (b'version = 2\n[environment]\nprofiles = ["rust"]\n', "unsupported descriptor version"),
        "missing version": (b'[environment]\nprofiles = ["rust"]\n', "`version` is required"),
        "string version": (b'version = "1"\n', "unsupported descriptor version"),
        "duplicate profile": (b'version = 1\n[environment]\nprofiles = ["rust", "rust"]\n', "listed twice"),
        "not TOML": (b'version = 1\n[environment\n', "invalid TOML"),
        "not UTF-8": (b'version = 1\n# \xff\xfe\n', "UTF-8"),
        "profiles not a list": (b'version = 1\n[environment]\nprofiles = "rust"\n', "must be a list"),
        "too many profiles": (b'version = 1\n[environment]\nprofiles = [' + b",".join(b'"p%d"' % i for i in range(40)) + b"]\n",
                              "more than"),
    }
    for name, (data, needle) in bad_cases.items():
        ok, msg = raises(desc.parse, data, real, contains=needle)
        check(f"descriptor rejected: {name}", ok, msg)
    ok, msg = raises(desc.parse, b'version = 1\nmounts = 1\nnetwork = 2\n', real)
    check("every problem is reported at once", ok and "mounts" in msg and "network" in msg, msg)

    # -- safe reading ------------------------------------------------------------
    root = os.path.join(T, "ws")
    os.makedirs(os.path.join(root, "proj", "sub"))
    secret = os.path.join(T, "outside.toml")
    write(secret, 'version = 1\n[environment]\nprofiles = ["rust"]\n')
    write(os.path.join(root, "proj", ".devpod.toml"), good.decode())
    check("regular descriptor read", desc.read_beneath(root, "proj/.devpod.toml") == good)
    check("absent descriptor is None", desc.read_beneath(root, "proj/sub/.devpod.toml") is None)
    os.unlink(os.path.join(root, "proj", ".devpod.toml"))
    os.symlink(secret, os.path.join(root, "proj", ".devpod.toml"))
    ok, msg = raises(desc.read_beneath, root, "proj/.devpod.toml", contains="symlink")
    check("descriptor that is a symlink is refused", ok, msg)
    os.unlink(os.path.join(root, "proj", ".devpod.toml"))
    os.makedirs(os.path.join(T, "elsewhere"))
    write(os.path.join(T, "elsewhere", ".devpod.toml"), good.decode())
    os.symlink(os.path.join(T, "elsewhere"), os.path.join(root, "link"))
    ok, msg = raises(desc.read_beneath, root, "link/.devpod.toml", contains="symlink")
    check("symlinked directory component is refused", ok, msg)
    os.mkfifo(os.path.join(root, "proj", ".devpod.toml"))
    t0 = time.monotonic()
    ok, msg = raises(desc.read_beneath, root, "proj/.devpod.toml", contains="not a regular file")
    check("FIFO refused without blocking", ok and time.monotonic() - t0 < 2, msg)
    os.unlink(os.path.join(root, "proj", ".devpod.toml"))
    os.mkdir(os.path.join(root, "proj", ".devpod.toml"))
    ok, msg = raises(desc.read_beneath, root, "proj/.devpod.toml", contains="not a regular file")
    check("directory in place of the descriptor refused", ok, msg)
    os.rmdir(os.path.join(root, "proj", ".devpod.toml"))
    write(os.path.join(root, "proj", ".devpod.toml"), "version = 1\n#" + "x" * (20 << 10) + "\n")
    ok, msg = raises(desc.read_beneath, root, "proj/.devpod.toml", contains="larger than")
    check("oversized descriptor refused", ok, msg)
    ok, msg = raises(desc.read_beneath, root, "proj/../../etc/passwd", contains="unsafe")
    check("'..' in the relative path refused", ok, msg)

    # -- requirements and approval -----------------------------------------------
    src = os.path.join(T, "src")
    os.makedirs(src)
    rec = {"id": "unit-0000aaaa", "aliases": ["unit"], "source": src, "workspace": "/mnt/code/unused",
           "build_dir": "/mnt/code/build/x"}

    class Reg:
        def save(self, r):
            pass

    reg = Reg()
    settings = ProjectSettings(cfg)

    def compute(text=None, r=None):
        dpath = os.path.join(src, ".devpod.toml")
        if text is None:
            if os.path.lexists(dpath):
                os.unlink(dpath)
        else:
            write(dpath, text)
        return reqs.compute(cfg, real, settings, r or rec, where="source")

    q = compute()
    check("no descriptor, no host entry, no approval: legacy", q.mode == "legacy")
    q = compute('version = 1\n[environment]\nprofiles = ["dotfiles"]\n')
    check("descriptor makes it a profile project", q.mode == "profiles" and q.source == "descriptor")
    check("implicit editor and its node dependency are trusted", {"editor", "node", "base"} <= q.trusted)
    check("a new descriptor profile is pending", [n for n, _ in q.pending] == ["dotfiles"], q.pending)
    check("without approval the container gets only trusted profiles", q.profiles == ["base", "node", "editor"], q.profiles)
    reqs.approve(reg, rec, q)
    q = compute('version = 1\n[environment]\nprofiles = ["dotfiles"]\n')
    check("approved: nothing pending, dotfiles effective", not q.needs_approval and "dotfiles" in q.profiles)
    q = compute('# reformatted\nversion=1\n[environment]\nprofiles=["dotfiles"]   # same\n')
    check("formatting change needs no approval", not q.needs_approval)
    q = compute('version = 1\n[environment]\nprofiles = []\n')
    check("removal needs no approval and applies", not q.needs_approval and "dotfiles" not in q.profiles)
    q = compute('version = 1\n[environment]\nprofiles = ["dotfiles", "rust"]\n')
    pend = [n for n, _ in q.pending]
    check("dependency expansion: rust and native both pending", pend == ["native", "rust"], pend)
    check("reasons explain the expansion", dict(q.pending)["native"] == "required by rust", q.pending)
    check("unapproved expansion is not effective; approved part is",
          "rust" not in q.profiles and "native" not in q.profiles and "dotfiles" in q.profiles, q.profiles)
    buf = io.StringIO()
    reqs.describe(q, real, buf, rec)
    check("the pending change is explained for a human", "PENDING APPROVAL" in buf.getvalue()
          and "+ rust" in buf.getvalue() and "dev requirements approve unit" in buf.getvalue(), buf.getvalue())
    reqs.approve(reg, rec, q)
    q = compute('version = 1\n[environment]\nprofiles = ["rust", "dotfiles"]\n')
    check("after approval: reordered list, nothing pending", not q.needs_approval and "rust" in q.profiles)
    q = compute('version = 1\n[environment]\nprofiles = ["dotfiles"]\n')
    q = compute('version = 1\n[environment]\nprofiles = ["rust", "dotfiles"]\n')
    check("re-adding a previously approved profile needs no approval", not q.needs_approval)
    q = compute('version = 1\n[environment]\nprofiles = ["rust"]\nmounts = "/"\n')
    check("forbidden field: descriptor rejected, approved requirements used",
          q.descriptor_state == "invalid" and q.source == "approved" and "rust" in q.profiles, (q.descriptor_state, q.source))
    q = compute('version = 2\n[environment]\nprofiles = ["rust","browsers"]\n')
    check("schema change: rejected explicitly, approved requirements used",
          q.descriptor_state == "invalid" and "unsupported descriptor version" in " ".join(q.descriptor_problems)
          and "browsers" not in q.profiles)
    q = compute(None)
    check("descriptor deleted: approved requirements kept (no silent downgrade)", q.source == "approved"
          and "rust" in q.profiles and any("reset" in n for n in q.notes), q.notes)
    q = compute('version = 1\n[environment]\nprofiles = ["browsers"]\nversions = { browsers = "1.66.1" }\n')
    check("selecting the default version explicitly is not a change", not q.pending_versions)
    # Catalog change: a profile gains a dependency -> pending.
    fxc = os.path.join(T, "fxc")
    p, b = fixture_catalog(fxc, {"base": prof(), "node": prof(), "editor": prof(requires=["node"]), "tool": prof()},
                           order=["base", "node", "tool", "editor"])
    c1 = Catalog(p, b)
    rec2 = dict(rec, id="unit-0000bbbb", environment=None)
    rec2.pop("environment")
    write(os.path.join(src, ".devpod.toml"), 'version = 1\n[environment]\nprofiles = ["tool"]\n')
    q = reqs.compute(cfg, c1, settings, rec2, where="source")
    reqs.approve(reg, rec2, q)
    write(os.path.join(p, "helper2", "profile.toml"), prof())
    write(os.path.join(p, "helper2", "Containerfile"), FRAG)
    write(os.path.join(p, "tool", "profile.toml"), prof(requires=["helper2"]))
    write(os.path.join(p, "catalog.toml"),
          f'schema = 1\ndebian_image = "{DEB}"\narchitectures = []\norder = ["base", "node", "helper2", "tool", "editor"]\n')
    c2 = Catalog(p, b)
    q = reqs.compute(cfg, c2, settings, rec2, where="source")
    check("trusted catalog adding a dependency makes it pending", [n for n, _ in q.pending] == ["helper2"], q.pending)
    check("the profile needing it waits too", "tool" in q.blocked and "tool" not in q.profiles, (q.blocked, q.profiles))

    # Host precedence and ceilings (projects.toml).
    write(os.path.join(paths["cfg"], "projects.toml"),
          '[projects.unit]\nprofiles = ["rust"]\n\n[projects.capped]\npermitted = ["dotfiles", "editor", "node"]\n')
    settings2 = ProjectSettings(cfg)
    write(os.path.join(src, ".devpod.toml"), 'version = 1\n[environment]\nprofiles = ["browsers"]\n')
    q = reqs.compute(cfg, real, settings2, dict(rec, environment={}), where="source")
    check("host selection wins over the descriptor and needs no approval",
          q.source == "host" and q.descriptor_state == "ignored" and "browsers" not in q.profiles
          and "rust" in q.profiles and not q.needs_approval, (q.source, q.profiles))
    rec3 = {"id": "capd-0000cccc", "aliases": ["capped"], "source": src, "workspace": "/mnt/code/x", "build_dir": "/x"}
    write(os.path.join(src, ".devpod.toml"), 'version = 1\n[environment]\nprofiles = ["rust"]\n')
    q = reqs.compute(cfg, real, settings2, rec3, where="source")
    check("profile beyond the host ceiling is an error, not approvable",
          q.errors and "not permitted" in q.errors[0] and not q.profiles, q.errors)
    write(os.path.join(paths["cfg"], "projects.toml"), '[projects.unit]\nprofiles = ["nosuch"]\n')
    ok, msg = raises(reqs.compute, cfg, real, ProjectSettings(cfg), rec, where="source", contains="unknown profile")
    check("unknown profile in trusted host config is a configuration error", ok, msg)
    write(os.path.join(paths["cfg"], "projects.toml"), '[projects.unit]\nmounts = "everything"\n')
    ok, msg = raises(ProjectSettings, cfg, contains="mounts must be")
    check("invalid mounts value in projects.toml rejected", ok, msg)
    write(os.path.join(paths["cfg"], "projects.toml"), '[projects.unit]\ndata_drive = true\n')
    ok, msg = raises(ProjectSettings, cfg, contains="data_drive applies only")
    check("data_drive without project mounts rejected", ok, msg)
    write(os.path.join(paths["cfg"], "projects.toml"), '[projects.unit]\nmounts = "project"\n')
    s3 = ProjectSettings(cfg)
    check("project mounts without data_drive omit /mnt/data", s3.mount_scope(rec) == ("project", False))
    check("default mount scope unchanged (both drives)", s3.mount_scope(rec3) == ("drives", True))
    write(os.path.join(paths["cfg"], "projects.toml"), '[projects.unit]\nstorage = "protected"\n')
    ok, msg = raises(ProjectSettings, cfg, contains='needs mounts = "project"')
    check("protected storage without project mounts rejected", ok, msg)
    write(os.path.join(paths["cfg"], "projects.toml"), '[projects.unit]\nstorage = "elsewhere"\nmounts = "project"\n')
    ok, msg = raises(ProjectSettings, cfg, contains="storage must be")
    check("unknown storage value rejected", ok, msg)
    write(os.path.join(paths["cfg"], "projects.toml"), '[projects.unit]\nstorage = "protected"\nmounts = "project"\n')
    check("protected storage with project mounts accepted", ProjectSettings(cfg).storage(rec) == "protected")
    # The protected root itself.
    pr = os.path.join(T, "prot")
    cfg.protected_root = pr
    check("protected root is created private and passes", cfg.check_protected_root() == []
          and os.stat(pr).st_mode & 0o777 == 0o700)
    os.chmod(pr, 0o755)
    check("a protected root readable by others is refused", any("other users" in x for x in cfg.check_protected_root()))
    os.chmod(pr, 0o700)
    os.rmdir(pr)
    os.makedirs(os.path.join(T, "prot-real"), mode=0o700)
    os.symlink(os.path.join(T, "prot-real"), pr)
    check("a protected root reached through a symlink is refused", cfg.check_protected_root() != [])
    os.unlink(pr)
    cfg.protected_root = cfg.state_dir + "/prot"
    check("a protected root inside the launcher state is refused",
          any("overlaps" in x for x in cfg.check_protected_root()))
    cfg.protected_root = "/mnt/code/prot"
    check("a protected root on a drive is refused", cfg.check_protected_root() != [])
    write(os.path.join(paths["cfg"], "projects.toml"), '[projects.unit]\nmounts = "project"\ndata_paths = ["/mnt/data/datasets"]\n')
    check("data_paths below /mnt/data accepted", ProjectSettings(cfg).data_paths(rec) == ["/mnt/data/datasets"])
    for bad, needle in (('data_paths = ["/mnt/data"]', "below /mnt/data"), ('data_paths = ["/home/x"]', "below /mnt/data"),
                        ('data_paths = ["/mnt/data/a/../b"]', "below /mnt/data"),
                        ('data_paths = ["/mnt/data/a", "/mnt/data/a/b"]', "overlap")):
        write(os.path.join(paths["cfg"], "projects.toml"), f'[projects.unit]\nmounts = "project"\n{bad}\n')
        ok, msg = raises(ProjectSettings, cfg, contains=needle)
        check(f"data_paths rejected: {bad}", ok, msg)
    write(os.path.join(paths["cfg"], "projects.toml"), '[projects.unit]\ndata_paths = ["/mnt/data/datasets"]\n')
    ok, msg = raises(ProjectSettings, cfg, contains="needs mounts")
    check("data_paths without project mounts rejected", ok, msg)
    # -- live workspaces (decision D14) -------------------------------------------
    for bad, needle in (('workspace = "shared"\nmounts = "project"', "workspace must be"),
                        ('workspace = "live"', 'needs mounts = "project"'),
                        ('mounts = "project"\nlive_git = "readonly"', "live_git must be"),
                        ('workspace = "live"\nmounts = "project"\nlive_git = "yes"', "live_git must be"),
                        ('workspace = "live"\nmounts = "project"\nimport_untracked = false', "does not apply")):
        write(os.path.join(paths["cfg"], "projects.toml"), f"[projects.unit]\n{bad}\n")
        ok, msg = raises(ProjectSettings, cfg, contains=needle)
        check(f"live settings rejected: {bad!r}", ok, msg)
    from devpod import environment as envmod
    from devpod.workflow import _init_live, require_copy
    from devpod.registry import Registry
    lreg = Registry(cfg)
    lsrc = os.path.join(T, "live-src")
    os.makedirs(os.path.join(lsrc, ".git"))
    lbuild_root = os.path.join(T, "live-store")
    os.makedirs(os.path.join(lbuild_root, "build", "b"))
    write(os.path.join(paths["cfg"], "projects.toml"), '[projects.livep]\nworkspace = "live"\nmounts = "project"\n')
    ls = ProjectSettings(cfg)
    probe = {"id": "x", "aliases": ["livep"]}
    check("live workspace accepted; .git read-only by default",
          ls.workspace(probe) == "live" and ls.live_git(probe) == "readonly" and ls.workspace(rec) == "copy")
    lrec = _init_live(cfg, lreg, lsrc, "live-src-0000dddd", False, "livep", False, "readonly", True)
    check("live registration: the workspace is the original, ready, nothing seeded",
          lrec["workspace"] == lsrc and lrec["live"] and lrec["state"] == "ready" and "baseline" not in lrec
          and lreg.get("live-src-0000dddd")["workspace"] == lsrc, lrec)
    ok, msg = raises(_init_live, cfg, lreg, lsrc, "live-src-0000dddd", False, None, False, "readonly", True,
                     contains="already registered")
    check("live registration refuses an already registered project", ok, msg)
    ok, msg = raises(require_copy, lrec, "`dev review`", contains="live project")
    check("copy-only commands refuse a live project", ok, msg)
    anchor, rel, _ = reqs.descriptor_location(cfg, lrec, "workspace")
    check("a live project's descriptor is read beneath / without symlinks",
          anchor == "/" and "/" + rel == os.path.join(lsrc, ".devpod.toml"), (anchor, rel))
    ok, msg = raises(_init_live, cfg, lreg, os.path.join(srcenv.HOME, ".config", "x"), "cfgx-0000eeee", False, None,
                     False, "readonly", True, contains="protected location")
    check("a live source inside a protected home location is refused", ok, msg)
    wt = os.path.join(T, "live-worktree")
    write(os.path.join(wt, ".git"), "gitdir: /elsewhere\n")
    ok, msg = raises(_init_live, cfg, lreg, wt, "wt-0000ffff", False, None, False, "readonly", True,
                     contains="not a directory")
    check("a live source whose .git is a file (linked work tree) is refused", ok, msg)
    os.symlink(lsrc, os.path.join(T, "live-link"))
    ok, msg = raises(envmod.dir_identity, os.path.join(T, "live-link"), "/", contains="symlink")
    check("a live workspace reached through a symlink is refused", ok, msg)
    brec = dict(lrec, build_dir=os.path.join(lbuild_root, "build", "b"), storage_root=lbuild_root)
    scope, _, binds = envmod.bind_plan(cfg, brec, ls)
    check("live bind plan: the original and the build dir, identities checked",
          scope == "project" and [b for b, _ in binds] == [lsrc, brec["build_dir"]] and all(i for _, i in binds), binds)
    gb = envmod.live_git_bind(brec, ls)
    check("live .git is a checked read-only bind by default", gb and gb[0] == os.path.join(lsrc, ".git") and gb[1])
    check("a plain live directory has no .git bind", envmod.live_git_bind(dict(brec, kind="plain"), ls) is None)
    ro_label = ls.label_scope(brec)
    write(os.path.join(paths["cfg"], "projects.toml"),
          '[projects.livep]\nworkspace = "live"\nmounts = "project"\nlive_git = "readwrite"\n')
    ls2 = ProjectSettings(cfg)
    check("live_git = readwrite: no read-only .git bind", envmod.live_git_bind(brec, ls2) is None)
    check("changing live_git changes the container settings label", ls2.label_scope(brec) != ro_label)
    check("copy projects' settings label is unchanged by the live keys",
          ls2.label_scope(rec) == (*ls2.mount_scope(rec), *ls2.data_paths(rec)))
    write(os.path.join(paths["cfg"], "projects.toml"), "")
    ok, msg = raises(envmod.bind_plan, cfg, brec, ProjectSettings(cfg), contains="live project")
    check("a live project whose host entry lost mounts = project does not start", ok, msg)
    os.unlink(lreg._path("live-src-0000dddd"))
    from devpod.registry import Registry
    wreg = Registry(cfg)
    inside_root = os.path.join(cfg.source_roots[0], "org", "proj")
    check("workspace mapping: default root, path below a source root",
          wreg.workspace_for(inside_root, "proj-0000aaaa") == f"{cfg.workspace_root}/org/proj")
    check("workspace mapping: protected root",
          wreg.workspace_for(inside_root, "proj-0000aaaa", under="/p/workspaces") == "/p/workspaces/org/proj")
    check("workspace mapping: source outside the source roots",
          wreg.workspace_for("/elsewhere/dots", "dots-0000bbbb", under="/p/workspaces") == "/p/workspaces/_other/dots-0000bbbb")
    from devpod.registry import reject_root
    cfg.protected_root = pr
    ok, msg = raises(reject_root, cfg, pr + "/workspaces/x", contains="protected storage root")
    check("importing a source from inside the protected root is refused", ok, msg)
    # -- Git identities and GitHub credentials (host policy) ----------------------
    from devpod import gitcfg
    pt = os.path.join(paths["cfg"], "projects.toml")
    base = ('[git.identities.work]\nname = "Work Person"\nemail = "work@example.com"\n\n'
            '[github.credentials.work]\nreference = "op://Dev/gh-work/token"\nowners = ["work-org", "me/one"]\n'
            'ssh_aliases = ["github-work"]\nlifetime = "8h"\n\n')
    write(pt, base + '[projects.unit]\ngit_identity = "work"\ngithub_credential = "work"\n')
    ps = ProjectSettings(cfg)
    pg = gitcfg.ProjectGit(ps, rec)
    text = pg.config_text()
    check("identity and credential resolved from host policy", pg.identity.email == "work@example.com"
          and pg.credential.owners == ["work-org", "me/one"] and pg.credential.lifetime == 8 * 3600)
    check("generated Git config: home files included before the project identity",
          text.index("path = /home/dev/.config/git/config") < text.index("name = Work Person")
          and "useConfigOnly = true" in text)
    check("generated Git config: rewrites for github.com and the alias only",
          all(f"insteadOf = {u}" in text for u in ("git@github.com:", "ssh://git@github.com/", "git@github-work:",
                                                   "ssh://git@github-work/")) and "gitlab" not in text)
    check("generated Git config never contains the reference or a value", "op://" not in text)
    envs = pg.container_env()
    check("container environment: command-scope helper reset and helper, no credential value",
          envs["GIT_CONFIG_KEY_0"] == "credential.helper" and envs["GIT_CONFIG_VALUE_0"] == ""
          and envs["GIT_CONFIG_VALUE_1"] == gitcfg.HELPER and not any("op://" in v for v in envs.values()))
    write(pt, base + '[projects.unit]\nmounts = "project"\n')
    pg0 = gitcfg.ProjectGit(ProjectSettings(cfg), rec)
    check("no assignment: no identity, no helper, only GIT_CONFIG_GLOBAL", pg0.identity is None and pg0.credential is None
          and set(pg0.container_env()) == {"GIT_CONFIG_GLOBAL"} and "insteadOf" not in pg0.config_text())
    check("the devpod.git label distinguishes GitHub access", pg.label != pg0.label)
    bad_policy = {
        "undefined identity": ('[projects.unit]\ngit_identity = "nobody"\n', "not defined"),
        "undefined credential": ('[projects.unit]\ngithub_credential = "nobody"\n', "not defined"),
        "a token instead of a reference": (base.replace('"op://Dev/gh-work/token"', '"github_pat_abc123"'), "op://"),
        "a literal token field": (base.replace("lifetime", 'token = "x"\nlifetime'), "allows only"),
        "another provider": (base.replace("lifetime", 'provider = "env"\nlifetime'), "provider must be"),
        "no owners": (base.replace('owners = ["work-org", "me/one"]', "owners = []"), "owners must"),
        "a bad owner": (base.replace('"me/one"', '"me/one/two"'), "ACCOUNT"),
        "github.com as an alias": (base.replace('["github-work"]', '["github.com"]'), "always rewritten"),
        "lifetime too long": (base.replace('"8h"', '"30d"'), "lifetime"),
        "identity with quotes": ('[git.identities.x]\nname = "a\\"b"\nemail = "a@b.cd"\n', "plain text"),
        "identity with newline": ('[git.identities.x]\nname = "a\\nb"\nemail = "a@b.cd"\n', "plain text"),
        "bad email": ('[git.identities.x]\nname = "A"\nemail = "a@b"\n', "plain address"),
        "unknown git key": ('[git]\nsigning = true\n', "allows only identities"),
    }
    for name, (text_, needle) in bad_policy.items():
        write(pt, text_)
        ok, msg = raises(ProjectSettings, cfg, contains=needle)
        check(f"host policy rejected: {name}", ok, msg)
    for url, want in (("git@github-work:o/r.git", "https://github.com/o/r.git"),
                      ("ssh://git@github.com/o/r", "https://github.com/o/r.git"),
                      ("https://github.com/o/r.git", "https://github.com/o/r.git"),
                      ("git@github-other:o/r.git", None), ("git@gitlab.com:o/r.git", None)):
        got, _ = gitcfg.classify_url(url, pg.credential)
        check(f"remote URL classification: {url}", got == want, got)
    from devpod.projects import unmatched_entries

    class FakeReg:
        def all(self):
            return [{"id": "unit-0000aaaa", "aliases": ["unit"]}]
    write(pt, '[projects.unit]\nmounts = "project"\n\n[projects.unit-0000aaaa]\nmemory = "4g"\n\n[projects.typo]\nmounts = "project"\n')
    check("projects.toml entries naming no registered project are found (aliases and ids match)",
          unmatched_entries(cfg, FakeReg()) == ["typo"], unmatched_entries(cfg, FakeReg()))
    write(pt, '[projects.unit]\nmounts = "nonsense"\n')
    check("an invalid projects.toml is left to the commands that use it", unmatched_entries(cfg, FakeReg()) == [])
    from devpod.projects import settings_label
    check("default scope keeps the existing settings label", settings_label(None, [], ("drives", True)) == settings_label(None, []))
    os.unlink(os.path.join(paths["cfg"], "projects.toml"))

    # -- shell configuration copy -----------------------------------------------------
    fh = os.path.join(T, "shell-home")
    z = os.path.join(fh, ".config", "zsh")
    for rel, text in [(".zshenv", "export ZDOTDIR=x\n"), (".config/zsh/.zshrc", "rc\n"),
                      (".config/zsh/.zimrc", "zmodule git\n"), (".config/zsh/.zsh_history", "secret\n"),
                      (".config/zsh/.zsh_history_bak", "secret\n"), (".config/zsh/notes.txt", "private\n"),
                      (".config/zsh/.zcompdump", "dump\n"), (".config/zsh/.zcompcache/x", "cache\n"),
                      (".config/zsh/completions/_tool", "#compdef tool\n"),
                      (".config/zsh/.zim/init.zsh", "source ${HOME}/.config/zsh/.zim/modules/git/init.zsh\n"),
                      (".config/zsh/.zim/init.zsh.old", "old\n"), (".config/zsh/.zim/.latest_version", "1\n"),
                      (".config/zsh/.zim/modules/git/init.zsh", "g\n"),
                      (".config/zsh/.zim/modules/zsh-history-substring-search/zsh-history-substring-search.zsh", "s\n"),
                      (".config/zsh/custom/.python_history", "secret\n"), (".config/zsh/.zim/modules/git/.git/HEAD", "h\n"),
                      (".config/zsh/.zim/modules/git/init.zsh.zwc", "c\n")]:
        write(os.path.join(fh, rel), text)
    os.symlink("/etc/passwd", os.path.join(z, ".zprofile"))
    home_saved, cfg.home_dir = cfg.home_dir, fh
    try:
        out = os.path.join(T, "shell-copy")
        d1 = images.copy_shell_config(cfg, out)
        got = sorted(os.path.relpath(os.path.join(dp, f), out) for dp, _, fs in os.walk(out) for f in fs)
        want = sorted([".dev-podman-stamp", ".zshenv", ".config/zsh/.zshrc", ".config/zsh/.zimrc",
                       ".config/zsh/completions/_tool", ".config/zsh/.zim/init.zsh",
                       ".config/zsh/.zim/modules/git/init.zsh",
                       ".config/zsh/.zim/modules/zsh-history-substring-search/zsh-history-substring-search.zsh"])
        check("shell copy: startup files, completions and built Zim modules only", got == want, got)
        write(os.path.join(z, ".zsh_history"), "more secret\n")
        write(os.path.join(z, ".zcompcache", "y"), "more cache\n")
        check("shell copy: history and caches do not change the digest", images.shell_digest(cfg) == d1)
        write(os.path.join(z, ".zshrc"), "rc changed\n")
        check("shell copy: a startup file change changes the digest", images.shell_digest(cfg) != d1)
    finally:
        cfg.home_dir = home_saved

    # -- image identities ----------------------------------------------------------
    P = lambda names, **kw: images.Plan(cfg, real, real.resolve(names)[0], **kw)  # noqa: E731
    a = P(["rust", "editor"], nvim="n1", shell="s1")
    check("identical requirements give the identical image", a.tag == P(["editor", "rust"], nvim="n1", shell="s1").tag)
    check("implied profiles do not change identity", a.tag == P(["rust", "native", "editor"], nvim="n1", shell="s1").tag)
    bplan = P(["rust", "editor"], nvim="n2", shell="s1")
    check("a Neovim config change changes only the overlay",
          bplan.tag != a.tag and [s.id for s in bplan.layers] == [s.id for s in a.layers])
    splan = P(["rust", "editor"], nvim="n1", shell="s2")
    check("a shell config change changes only the overlay",
          splan.tag != a.tag and [s.id for s in splan.layers] == [s.id for s in a.layers])
    full = P(["rust", "wasm", "web", "browsers", "fonts", "python-xml", "editor"], nvim="n1", shell="s1")
    shared = [x.name for x, y in zip(a.layers, full.layers) if x.id == y.id]
    check("rust project shares base..rust layers with the full environment", shared == ["base", "node", "native", "rust"], shared)
    dot = P(["dotfiles", "editor"], nvim="n1", shell="s1")
    check("dotfiles environment has no rust builder-built toolchain layer",
          [s.name for s in dot.layers] == ["base", "node", "dotfiles", "editor"])
    helper = P(["base"], nvim="none", shell="s1")
    check("helper environment is base only, without the Neovim config", helper.profiles == ["base"] and not helper.editor)
    check("versions script records every profile probe", "devpod_v rustc" in full.versions_script()
          and "devpod_v playwright" in full.versions_script())
    # Changing one profile definition changes that layer and the ones after it only.
    alt = os.path.join(T, "alt")
    shutil.copytree(cfg.config_dir, alt, symlinks=True)
    with open(os.path.join(alt, "profiles", "fonts", "Containerfile"), "a") as f:
        f.write("# changed\n")
    cat2 = Catalog(os.path.join(alt, "profiles"), os.path.join(alt, "builders"))
    full2 = images.Plan(cfg, cat2, full.profiles, nvim="n1", shell="s1")
    changed = [x.name for x, y in zip(full.layers, full2.layers) if x.id != y.id]
    check("changing fonts rebuilds fonts and later layers only", changed == ["fonts", "browsers", "python-xml", "editor"], changed)
    with open(os.path.join(alt, "profiles", "rust", "profile.toml"), "a") as f:
        f.write('\n[[checks]]\nname = "extra"\nrun = "true"\n')
    cat3 = Catalog(os.path.join(alt, "profiles"), os.path.join(alt, "builders"))
    a3 = images.Plan(cfg, cat3, a.profiles, nvim="n1", shell="s1")
    check("editing a profile's checks changes no layer", [s.id for s in a3.layers] == [s.id for s in a.layers])
    a2 = images.Plan(cfg, cat2, a.profiles, nvim="n1", shell="s1")
    check("an environment without fonts is unaffected by the fonts change", a2.tag == a.tag)
    check("identity tags use the policy repository", a.tag.startswith("localhost/devpod-env:"))

    # -- shipped examples ---------------------------------------------------------
    exdir = os.path.join(cfg.config_dir, "examples")
    for fn in sorted(os.listdir(exdir)):
        if fn.endswith(".devpod.toml"):
            ok, msg = True, ""
            try:
                d = desc.parse(desc.read_beneath(exdir, fn), real)
                real.resolve(d.profiles)
            except Exception as e:  # noqa: BLE001
                ok, msg = False, str(e)
            check(f"example {fn} is valid", ok, msg)
    md = desc.parse(desc.read_beneath(exdir, "mnemosyne.devpod.toml"), real)
    check("proposed Mnemosyne descriptor resolves to the legacy-equivalent set",
          real.resolve(md.profiles + ["editor"])[0] == reqs.LEGACY_EQUIVALENT)
    import tomllib as _tl
    with open(os.path.join(exdir, "projects.toml.example"), "rb") as f:
        _tl.load(f)
    shutil.copy(os.path.join(exdir, "projects.toml.example"), os.path.join(paths["cfg"], "projects.toml"))
    ok, msg = raises(lambda: ProjectSettings(cfg))
    check("projects.toml.example is valid host policy", not ok or msg == "no exception", msg)
    os.unlink(os.path.join(paths["cfg"], "projects.toml"))

    # -- legacy equivalence (static) ---------------------------------------------
    import re as _re

    def args_of(text):
        return dict(_re.findall(r'^ARG ([A-Z][A-Z0-9_]*)="?([^"\n]*)"?\s*$', text, _re.M))

    def apt_of(text):
        pk = set()
        for m in _re.finditer(r"apt-get install -y --no-install-recommends(.*?)(?:\\n|&&|$)", text.replace("\\\n", " "), _re.S):
            pk |= {w for w in m.group(1).split() if _re.match(r"^[a-z0-9][a-z0-9.+-]+$", w)}
        return pk

    legacy = open(os.path.join(cfg.image_dir, "Containerfile"), encoding="utf-8").read()
    frags = [open(os.path.join(real.profiles[n].path, "Containerfile"), encoding="utf-8").read() for n in real.order]
    frags += [open(os.path.join(cfg.builders_dir, bn, "Containerfile"), encoding="utf-8").read() for bn in real.builder_defs]
    cat_args = {}
    for t in frags:
        cat_args.update(args_of(t))
    for n in real.order:
        v = real.profiles[n].variant
        if v:
            cat_args[v["arg"]] = v["default"]
    la = args_of(legacy)
    ignore = {"DEBIAN_IMAGE", "RUST_TARGETS"}  # catalog debian_image; wasm adds the target
    diff = {k: (v, cat_args.get(k)) for k, v in la.items() if k not in ignore and cat_args.get(k) != v}
    check("legacy Containerfile and catalog pin the same versions", not diff, diff)
    check("legacy Debian image equals the catalog's", la.get("DEBIAN_IMAGE") == real.debian_image)
    missing = apt_of(legacy) - set().union(*[apt_of(t) for t in frags])
    check("every legacy apt package is in some profile", not missing, missing)

    passed = sum(1 for ok, _ in RESULTS if ok)
    print(f"\n{passed}/{len(RESULTS)} checks passed")
    if not keep:
        shutil.rmtree(T, ignore_errors=True)
    else:
        print(f"kept {T}")
    return 0 if passed == len(RESULTS) else 1


if __name__ == "__main__":
    sys.exit(main())
