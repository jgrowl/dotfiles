#!/usr/bin/python3 -I
"""End-to-end tests of project Git identities and GitHub credentials.

Synthetic credentials only: a fake 1Password resolver returns canary tokens,
and a test-only stand-in for GitHub (fakegithub.py: a CONNECT proxy and a TLS
Git server with a test CA) runs inside the test project's container, so Git
still talks to "github.com:443" and the real credential helper, URL
rewriting, submodules, Cargo and pushes are exercised without any real
GitHub access. Runs the launcher from this source tree with isolated
configuration, state, drive directories and proxy (srcenv.py, testnet.py);
env images are built in the real repository (reusing existing layers) and the
ones this run creates are removed at the end.

Usage: github-e2e.py [--keep]
"""

import hashlib
import json
import os
import secrets
import subprocess
import sys
import time

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import srcenv  # noqa: E402
import testnet  # noqa: E402

HOME = srcenv.HOME
PODMAN = "/usr/bin/podman"
GIT = "/usr/bin/git"
RUN = time.strftime("%Y%m%d%H%M%S") + "-" + secrets.token_hex(3)
T = os.path.join(HOME, ".cache", "devpod-test", "gh-" + RUN)
CODE = f"/mnt/code/.devpod-test-gh-{RUN}"
TOK = {"alpha": "github_pat_DEVPODCANARYA" + secrets.token_hex(20),
       "beta": "github_pat_DEVPODCANARYB" + secrets.token_hex(20)}
SHA = {k: hashlib.sha256(v.encode()).hexdigest() for k, v in TOK.items()}
EMPTY_SHA = hashlib.sha256(b"").hexdigest()
RESULTS = []
PROXY_PORT, TLS_PORT = 18080, 18443
PRE_EXISTING = set()
HOLDERS = []


def check(name, cond, detail=""):
    RESULTS.append((bool(cond), name))
    print(f"[{'PASS' if cond else 'FAIL'}] {name}" + (f" -- {redact(str(detail))[-1200:]}" if detail and not cond else ""),
          flush=True)
    return cond


def redact(text):
    for k, v in TOK.items():
        text = text.replace(v, f"<TOKEN-{k}>")
    return text


def write(path, text, mode=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    if mode:
        os.chmod(path, mode)


HGIT_ENV = {"PATH": "/usr/bin:/bin", "HOME": "/nonexistent", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_AUTHOR_NAME": "Host Test", "GIT_AUTHOR_EMAIL": "host@example.invalid",
            "GIT_COMMITTER_NAME": "Host Test", "GIT_COMMITTER_EMAIL": "host@example.invalid"}


def hgit(*args, cwd=None):
    p = subprocess.run([GIT, *args], cwd=cwd, env=HGIT_ENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode != 0:
        raise AssertionError(f"git {args}: {p.stderr.decode()}")
    return p.stdout.decode().strip()


def pod(*args, timeout=600):
    return subprocess.run([PODMAN, *args], env=srcenv.env({"cfg": "", "state": ""}), stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, timeout=timeout)


def out(p):
    return p.stdout.decode(errors="replace") + p.stderr.decode(errors="replace")


LAUNCHER_OUTPUT = []


class Dev:
    def __init__(self, paths):
        self.paths = paths

    def env(self):
        return srcenv.env(self.paths)

    def __call__(self, *args, timeout=3600, input=b""):
        p = subprocess.run([self.paths["dev"], *args], cwd=T, env=self.env(), input=input,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
        LAUNCHER_OUTPUT.append(out(p))
        return p

    def popen(self, *args):
        return subprocess.Popen([self.paths["dev"], *args], cwd=T, env=self.env(), stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, start_new_session=True)


FAKE_RESOLVER = r'''#!/usr/bin/python3 -I
import json, os, re, sys
here = os.path.dirname(os.path.abspath(__file__))
if open(os.path.join(here, "resolver-mode")).read().strip() == "cancel":
    sys.stderr.write("[ERROR] authorization prompt dismissed\n")
    sys.exit(1)
values = json.load(open(os.path.join(here, "tokens.json")))
assert sys.argv[1:3] == ["inject", "--in-file"], sys.argv
for line in open(sys.argv[3]):
    m = re.match(r"^([A-Z_]+)=\{\{ op://Test/([a-z]+)/token \}\}$", line.strip())
    if m.group(2) in values:
        print(f"{m.group(1)}={values[m.group(2)]}")
'''

PROJECTS_TOML = """
[git.identities.alpha]
name = "Alpha Tester"
email = "alpha@example.invalid"

[git.identities.beta]
name = "Beta Tester"
email = "beta@example.invalid"

[github.credentials.alpha]
reference = "op://Test/alpha/token"
owners = ["private-owner"]
ssh_aliases = ["github-test"]
lifetime = "1h"

[github.credentials.beta]
reference = "op://Test/beta/token"
owners = ["beta-owner"]

[projects.ghone]
profiles = ["rust"]
implicit = []
mounts = "project"
git_identity = "alpha"
github_credential = "alpha"

[projects.ghtwo]
profiles = ["dotfiles"]
implicit = []
mounts = "project"
git_identity = "beta"
github_credential = "beta"

[projects.plain]
profiles = ["dotfiles"]
implicit = []
mounts = "project"
"""


def setup():
    net = testnet.policy_section(RUN, srcenv.env({"cfg": "", "state": ""}))
    paths = srcenv.install(os.path.join(T, "inst"))
    p = os.path.join(paths["cfg"], "policy.toml")
    pol = open(p, encoding="utf-8").read()
    src = os.path.join(T, "src")
    pol = pol.replace('workspace_root = "/mnt/code/workspaces"', f'workspace_root = "{CODE}/workspaces"')
    pol = pol.replace('build_root = "/mnt/code/build"', f'build_root = "{CODE}/build"')
    pol = pol.replace('source_roots = ["~/Code"]', f'source_roots = ["{src}"]')
    pol = pol.replace("min_backup_free_gib = 20", "min_backup_free_gib = 5")
    pol = pol.replace('protected_root = "~/.local/share/dev-podman/protected"',
                      f'protected_root = "{os.path.join(T, "protected")}"')
    head, _, _ = pol.partition("\n[network]")
    write(p, head + "\n" + net)
    res = os.path.join(T, "resolver")
    write(os.path.join(res, "op"), FAKE_RESOLVER, 0o700)
    write(os.path.join(res, "resolver-mode"), "ok\n")
    write(os.path.join(res, "tokens.json"), json.dumps(TOK), 0o600)
    llm = os.path.join(paths["cfg"], "llm.toml")
    import re
    text = open(llm, encoding="utf-8").read()
    text, n = re.subn(r'(?m)^resolver\s*=.*$', f'resolver = "{res}/op"', text)
    write(llm, text if n else f'resolver = "{res}/op"\n' + text)
    write(os.path.join(paths["cfg"], "projects.toml"), PROJECTS_TOML, 0o600)
    write(os.path.join(T, "patterns"), "\n".join(TOK.values()) + "\n", 0o600)
    os.makedirs(CODE)
    for name in ("ghone", "ghtwo", "plain"):
        r = os.path.join(src, name)
        os.makedirs(r)
        hgit("init", "-q", "-b", "main", cwd=r)
        write(os.path.join(r, "README"), f"{name}\n")
        hgit("add", "-A", cwd=r)
        hgit("commit", "-q", "-m", "init", cwd=r)
    return Dev(paths), src, res


def fake_github(build):
    """Certificates, bare repositories and the server script in the build dir."""
    fg = os.path.join(build, "fakegh")
    repos = os.path.join(fg, "repos")
    os.makedirs(repos)
    run = lambda *a: subprocess.run(a, cwd=fg, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=devpod test CA",
        "-keyout", "ca.key", "-out", "ca.pem", "-addext", "basicConstraints=critical,CA:TRUE",
        "-addext", "keyUsage=critical,keyCertSign")
    run("openssl", "req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=github.com", "-keyout", "server.key",
        "-out", "server.csr")
    write(os.path.join(fg, "ext"), "subjectAltName=DNS:github.com,DNS:evil.example\n")
    run("openssl", "x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-CAcreateserial",
        "-days", "2", "-out", "server.pem", "-extfile", "ext")
    os.unlink(os.path.join(fg, "ca.key"))
    write(os.path.join(fg, "tokens.json"), json.dumps({"private-owner": SHA["alpha"], "beta-owner": SHA["beta"],
                                                       "other-owner": hashlib.sha256(b"nobody").hexdigest()}))
    with open(os.path.join(HERE, "fakegithub.py"), encoding="utf-8") as f:
        write(os.path.join(fg, "fakegithub.py"), f.read())
    work = os.path.join(T, "fgwork")

    def repo(name, files, gitlinks=()):
        w = os.path.join(work, name.replace("/", "_"))
        os.makedirs(w)
        hgit("init", "-q", "-b", "main", cwd=w)
        for path, text in files.items():
            write(os.path.join(w, path), text)
        hgit("add", "-A", cwd=w)
        for path, sha in gitlinks:
            hgit("update-index", "--add", "--cacheinfo", f"160000,{sha},{path}", cwd=w)
        hgit("commit", "-q", "-m", f"{name} initial", cwd=w)
        bare = os.path.join(repos, name + ".git")
        hgit("clone", "-q", "--bare", w, bare)
        hgit("config", "-f", os.path.join(bare, "config"), "http.receivepack", "true")
        return hgit("rev-parse", "HEAD", cwd=w), w

    subsub, _ = repo("private-owner/subsub", {"leaf.txt": "leaf\n"})
    sub, _ = repo("private-owner/sub", {"sub.txt": "sub\n", ".gitmodules":
                  '[submodule "subsub"]\n\tpath = subsub\n\turl = ssh://git@github.com/private-owner/subsub.git\n'},
                  [("subsub", subsub)])
    repo("private-owner/app", {"app.txt": "app\n", ".gitmodules":
         '[submodule "sub"]\n\tpath = sub\n\turl = git@github-test:private-owner/sub.git\n'}, [("sub", sub)])
    repo("private-owner/dep", {"Cargo.toml": '[package]\nname = "dep"\nversion = "0.1.0"\nedition = "2021"\n',
                               "src/lib.rs": "pub fn answer() -> u32 { 42 }\n"})
    repo("public-owner/pub", {"pub.txt": "public\n"})
    repo("other-owner/secret", {"secret.txt": "not yours\n"})
    repo("beta-owner/b", {"b.txt": "beta\n"})
    return fg


GITENV = (f"export HTTPS_PROXY=http://127.0.0.1:{PROXY_PORT} https_proxy=http://127.0.0.1:{PROXY_PORT} "
          "NO_PROXY=localhost no_proxy=localhost GIT_SSL_CAINFO=\"$FG/ca.pem\"; ")


def inside(dev, project, script, fg=None):
    pre = "set -u; " + (f"FG={fg}; " + GITENV if fg else "")
    p = dev("run", project, "--", "bash", "-c", pre + script, timeout=1800)
    # Checks look at what the command printed, not at the launcher's echo of it.
    p.stderr = p.stderr.replace(("bash -c " + pre + script).encode(), b"<command>")
    return p


FILL = r'''
fill() { printf "$1" | git credential fill 2>/dev/null | sed -n 's/^password=//p' | tr -d '\n' | sha256sum | cut -c1-64; }
'''


def leaks(where, text):
    found = [k for k, v in TOK.items() if v in text]
    return check(f"no token in {where}", not found, f"found {found}")


def main():
    keep = "--keep" in sys.argv
    os.makedirs(T, mode=0o700)
    before = testnet.proxy_state(srcenv.env({"cfg": "", "state": ""}))
    dev = None
    server = None
    env_tags = set()
    pids = {}
    global PRE_EXISTING
    PRE_EXISTING = set(pod("images", "--format", "{{.Repository}}:{{.Tag}}").stdout.decode().split())
    try:
        dev, src, res = setup()
        # -- registration and configuration ---------------------------------
        for name in ("ghone", "ghtwo", "plain"):
            r = dev("--yes", "init", "--root", os.path.join(src, name), "--alias", name, timeout=3600)
            check(f"init {name}", r.returncode == 0, out(r))
        reg = os.path.join(dev.paths["cfg"], "registry", "projects")
        for n in os.listdir(reg):
            rec = json.load(open(os.path.join(reg, n)))
            pids[rec["aliases"][0]] = rec
        for name in pids:
            r = dev("image", name)
            env_tags |= {line.split()[1] for line in out(r).splitlines() if line.startswith("image ")}
        r = dev("github", "status", "ghone")
        check("dev github status: identity, credential reference and owners, nothing secret",
              "Alpha Tester <alpha@example.invalid>" in out(r) and "op://Test/alpha/token" in out(r)
              and "private-owner" in out(r) and "not running" in out(r), out(r))
        r = dev("status", "plain")
        check("dev status: a project without identity or credential says so", "identity none; GitHub none" in out(r), out(r))

        fg = fake_github(pids["ghone"]["build_dir"])
        server = dev.popen("run", "ghone", "--", "python3", "-I", f"{fg}/fakegithub.py", fg, str(PROXY_PORT),
                           str(TLS_PORT))
        for _ in range(900):
            if os.path.exists(os.path.join(fg, "ready")):
                break
            time.sleep(1)
        check("fake GitHub running in the ghone container", os.path.exists(os.path.join(fg, "ready")))
        cid = pod("container", "inspect", "--format", "{{json .Config.Env}} {{json .Config.Labels}} {{json .Mounts}}",
                  f"devpod-{pids['ghone']['id']}")
        info_txt = cid.stdout.decode()
        check("container: GIT_CONFIG_GLOBAL, command-scope helper, no prompts, Cargo uses the Git CLI",
              "GIT_CONFIG_GLOBAL=/run/devpod/git/config" in info_txt and "GIT_CONFIG_KEY_1=credential.helper" in info_txt
              and "GIT_TERMINAL_PROMPT=0" in info_txt and "CARGO_NET_GIT_FETCH_WITH_CLI=true" in info_txt, info_txt)
        check("container: no host identity variables (DEVPOD_GIT_*) any more", "DEVPOD_GIT_" not in info_txt, info_txt)
        check("container: launcher Git config mounted read-only", '"Destination":"/run/devpod/git"' in info_txt
              and '"RW":false' in info_txt.split('"Destination":"/run/devpod/git"')[1][:400], info_txt)

        # -- identity -------------------------------------------------------------
        r = inside(dev, "ghone", "cd $DEVPOD_WORKSPACE; echo change >> README; git commit -qam 'sandbox change'; "
                   "git log -1 --format='A=%an <%ae>|C=%cn <%ce>'; "
                   "git init -q /tmp/newrepo && cd /tmp/newrepo && echo x > f && git add f && git commit -qm n && "
                   "git log -1 --format='N=%an <%ae>'; touch /run/devpod/git/config 2>&1 | head -1 | sed 's/^/RO=/'")
        o = out(r)
        check("commit in the checkout uses the project identity (author and committer)",
              "A=Alpha Tester <alpha@example.invalid>|C=Alpha Tester <alpha@example.invalid>" in o, o)
        check("a newly initialised repository uses the project identity", "N=Alpha Tester <alpha@example.invalid>" in o, o)
        check("the launcher's Git configuration is read-only in the container", "Read-only" in o, o)
        r = inside(dev, "ghone", "mkdir -p ~/.config/git; printf '[user]\\n\\tname = Host Person\\n\\temail = host@example.invalid\\n' "
                   ">> ~/.config/git/config; cd /tmp/newrepo; echo y >> f; git commit -qam legacy; "
                   "git log -1 --format='L=%ae'; git config --get init.defaultBranch | sed 's/^/D=/'")
        check("an identity left in the home (legacy seeding) does not override the project identity",
              "L=alpha@example.invalid" in out(r), out(r))
        check("the home's own settings are still included", "D=main" in out(r), out(r))
        r = inside(dev, "ghone", "cd /tmp/newrepo; git config user.email local@example.invalid; echo z >> f; "
                   "git commit -qam local; git log -1 --format='R=%ae'; GIT_AUTHOR_EMAIL=env@example.invalid "
                   "git commit -q --allow-empty -m env; git log -1 --format='E=%ae'; devpod-git status /tmp/newrepo")
        o = out(r)
        check("an explicit repository-local identity wins and is reported as an override",
              "R=local@example.invalid" in o and "repository override" in o, o)
        check("GIT_AUTHOR_* wins for that command", "E=env@example.invalid" in o, o)
        r = inside(dev, "plain", "cd $DEVPOD_WORKSPACE; echo x >> README; git commit -qam try 2>&1 | tail -2; "
                   "echo HELPERS=$(git config --get-all credential.helper | tr '\\n' ,); echo COUNT=${GIT_CONFIG_COUNT:-unset}")
        o = out(r)
        check("a project without identity: commits are refused, not guessed or inherited",
              "Author identity unknown" in o or "empty ident" in o or "no email was given" in o, o)
        check("a project without a credential: no helper configured", "HELPERS=\n" in o + "\n" and "COUNT=unset" in o, o)
        r = dev("github", "login", "plain")
        check("dev github login refuses a project without a credential", r.returncode != 0
              and "no GitHub credential is assigned" in out(r), out(r))

        # -- URL rewriting -------------------------------------------------------
        r = inside(dev, "ghone", "for u in git@github-test:private-owner/app.git ssh://git@github-test/private-owner/app.git "
                   "git@github.com:private-owner/app.git ssh://git@github.com/private-owner/app.git "
                   "https://github.com/private-owner/app.git git@gitlab.com:x/y.git git@github-other:x/y.git "
                   "ssh://git@github.com.evil.example/x/y.git; do echo \"U $u -> $(git ls-remote --get-url $u)\"; done")
        o = out(r)
        for u in ("git@github-test:private-owner/app.git", "ssh://git@github-test/private-owner/app.git",
                  "git@github.com:private-owner/app.git", "ssh://git@github.com/private-owner/app.git",
                  "https://github.com/private-owner/app.git"):
            check(f"rewritten to HTTPS: {u}", f"U {u} -> https://github.com/private-owner/app.git" in o, o)
        for u in ("git@gitlab.com:x/y.git", "git@github-other:x/y.git", "ssh://git@github.com.evil.example/x/y.git"):
            check(f"not rewritten: {u}", f"U {u} -> {u}" in o, o)

        # -- dev github remotes -----------------------------------------------------
        r = dev("github", "remotes", "ghone", "--origin", "https://x-access-token:abc@github.com/private-owner/ghone.git")
        check("dev github remotes refuses a URL carrying credentials", r.returncode != 0 and "user information" in out(r), out(r))
        r = dev("github", "remotes", "ghone", "--origin", "git@github-test:private-owner/ghone.git")
        r2 = inside(dev, "ghone", "git -C $DEVPOD_WORKSPACE config --get remote.origin.url")
        check("dev github remotes adds the canonical origin", r.returncode == 0
              and r2.stdout.decode().strip() == "git@github-test:private-owner/ghone.git", out(r) + out(r2))
        r = dev("github", "remotes", "ghone", "--origin", "git@github-test:private-owner/other.git")
        r2 = inside(dev, "ghone", "git -C $DEVPOD_WORKSPACE config --get remote.origin.url; devpod-git status")
        check("an existing origin is never changed (reported instead)", "origin kept" in out(r)
              and "git@github-test:private-owner/ghone.git" in r2.stdout.decode(), out(r) + out(r2))
        check("devpod-git status: identity source and remote rewriting",
              "project (launcher policy)" in r2.stdout.decode()
              and "git@github-test:private-owner/ghone.git -> https://github.com/private-owner/ghone.git" in r2.stdout.decode(),
              r2.stdout.decode())

        # -- credentials: not loaded, login, matching ---------------------------
        r = inside(dev, "ghone", "git ls-remote https://github.com/private-owner/app.git 2>&1; echo RC=$?", fg)
        o = out(r)
        check("before login: private repository refused, with an actionable message",
              "RC=0" not in o and "dev github login" in o, o)
        r = dev("github", "login", "ghone")
        check("dev github login loads the credential (synthetic 1Password)", r.returncode == 0 and "loaded" in out(r), out(r))
        r = dev("github", "status", "ghone")
        check("dev github status: loaded, with expiry", "credential   loaded, until" in out(r), out(r))
        cases = {
            "allowed owner/repo": ("protocol=https\\nhost=github.com\\npath=private-owner/app.git\\n\\n", SHA["alpha"]),
            "owner matched case-insensitively": ("protocol=https\\nhost=github.com\\npath=Private-Owner/App.git\\n\\n", SHA["alpha"]),
            "another owner": ("protocol=https\\nhost=github.com\\npath=other-owner/secret.git\\n\\n", EMPTY_SHA),
            "owner as a prefix of another name": ("protocol=https\\nhost=github.com\\npath=private-owner-x/app.git\\n\\n", EMPTY_SHA),
            "dot-dot path": ("protocol=https\\nhost=github.com\\npath=private-owner/../other-owner/x.git\\n\\n", EMPTY_SHA),
            "no path": ("protocol=https\\nhost=github.com\\n\\n", EMPTY_SHA),
            "owner only": ("protocol=https\\nhost=github.com\\npath=private-owner\\n\\n", EMPTY_SHA),
            "look-alike host": ("protocol=https\\nhost=github.com.evil.example\\npath=private-owner/app.git\\n\\n", EMPTY_SHA),
            "other host": ("protocol=https\\nhost=evil.example\\npath=private-owner/app.git\\n\\n", EMPTY_SHA),
            "api subdomain": ("protocol=https\\nhost=api.github.com\\npath=private-owner/app.git\\n\\n", EMPTY_SHA),
            "explicit port": ("protocol=https\\nhost=github.com:443\\npath=private-owner/app.git\\n\\n", EMPTY_SHA),
            "plain http": ("protocol=http\\nhost=github.com\\npath=private-owner/app.git\\n\\n", EMPTY_SHA),
            "other username": ("protocol=https\\nhost=github.com\\nusername=someone\\npath=private-owner/app.git\\n\\n", EMPTY_SHA),
        }
        script = FILL + "".join(f'echo "C{i} $(fill \'{inp}\')"; ' for i, (inp, _) in enumerate(cases.values()))
        r = inside(dev, "ghone", "export GIT_TERMINAL_PROMPT=0; " + script)
        o = out(r)
        for i, (name, (_, want)) in enumerate(cases.items()):
            check(f"credential matching: {name} -> {'token' if want != EMPTY_SHA else 'nothing'}", f"C{i} {want}" in o, o)

        # -- ordinary Git over HTTPS ----------------------------------------------
        r = inside(dev, "ghone", "set -e; mkdir -p /tmp/w && cd /tmp/w; git clone -q git@github-test:private-owner/app.git app; "
                   "cd app; git submodule update --init --recursive -q; git submodule status --recursive; "
                   "echo ORIGIN=$(git config --get remote.origin.url); echo USED=$(git remote get-url origin); echo GM=$(git config -f .gitmodules submodule.sub.url); "
                   "echo SGM=$(git -C sub config -f .gitmodules submodule.subsub.url); cat sub/subsub/leaf.txt", fg)
        o = out(r)
        check("clone through an SSH alias URL, over HTTPS with the credential", r.returncode == 0 and "ORIGIN=" in o, o)
        check("recursive private submodules (alias and github.com SSH forms)", " sub " in o and "sub/subsub" in o
              and "leaf" in o, o)
        check("the stored remote is canonical, Git uses its HTTPS form", "USED=https://github.com/private-owner/app.git" in o, o)
        check("canonical URLs kept in remotes and .gitmodules",
              "ORIGIN=git@github-test:private-owner/app.git" in o and "GM=git@github-test:private-owner/sub.git" in o
              and "SGM=ssh://git@github.com/private-owner/subsub.git" in o, o)
        r = inside(dev, "ghone", "set -e; cd /tmp/w/app/sub; git checkout -q -b feature; echo more >> sub.txt; "
                   "git commit -qam 'nested change'; git push -q origin feature 2>&1; cd ..; git add sub; "
                   "git commit -qm 'bump sub'; git push -q origin HEAD:refs/heads/bump 2>&1; echo PUSHED", fg)
        check("push from a nested repository and the parent (disposable server)", "PUSHED" in out(r), out(r))
        bare = os.path.join(fg, "repos", "private-owner")
        try:
            a = hgit("--git-dir", os.path.join(bare, "sub.git"), "log", "-1", "--format=%an <%ae>", "feature")
            b = hgit("--git-dir", os.path.join(bare, "app.git"), "log", "-1", "--format=%an <%ae>", "bump")
        except AssertionError as e:
            a = b = str(e)
        check("pushed commits arrived with the project identity", a == b == "Alpha Tester <alpha@example.invalid>", f"{a} / {b}")
        r = inside(dev, "ghone", "git clone -q git@github-test:private-owner/app.git /tmp/w/app2 && echo CLONED", fg)
        w = os.path.join(T, "fgwork", "private-owner_app")
        write(os.path.join(w, "upstream.txt"), "upstream\n")
        hgit("add", "-A", cwd=w)
        hgit("commit", "-q", "-m", "upstream change", cwd=w)
        hgit("push", "-q", os.path.join(bare, "app.git"), "main", cwd=w)
        r = inside(dev, "ghone", "cd /tmp/w/app2 && git fetch -q && git pull -q --ff-only && "
                   "cat upstream.txt && git ls-remote origin | wc -l | sed 's/^/REFS=/'", fg)
        check("fetch, pull --ff-only and ls-remote", "upstream" in out(r) and "REFS=" in out(r), out(r))
        r = inside(dev, "ghone", "git ls-remote https://github.com/public-owner/pub.git >/dev/null && echo PUBLIC_OK", fg)
        check("public repository without authentication", "PUBLIC_OK" in out(r), out(r))
        r = inside(dev, "ghone", "git ls-remote https://github.com/other-owner/secret.git 2>&1; echo RC=$?", fg)
        check("repository of an unapproved owner: refused, and the reason is shown",
              "RC=0" not in out(r) and "not under this project's approved owners" in out(r), out(r))

        # Cargo with a private Git dependency through an SSH alias.
        r = inside(dev, "ghone", "set -e; mkdir -p /tmp/w/cargo/src && cd /tmp/w/cargo; printf '[package]\\nname = \"use-dep\"\\n"
                   "version = \"0.1.0\"\\nedition = \"2021\"\\n\\n[dependencies]\\ndep = { git = \"ssh://git@github-test/private-owner/dep.git\" }\\n' "
                   "> Cargo.toml; printf 'fn main() { println!(\"{}\", dep::answer()); }\\n' > src/main.rs; "
                   "export CARGO_HOME=/tmp/w/cargo-home CARGO_TARGET_DIR=/tmp/w/cargo-target; cargo run -q 2>&1; "
                   "grep -o 'source = \"git+[^#]*' Cargo.lock", fg)
        o = out(r)
        check("Cargo fetches a private Git dependency (Git CLI, rewritten, authenticated)", "42" in o, o)
        check("Cargo.lock keeps the canonical SSH source", 'source = "git+ssh://git@github-test/private-owner/dep.git' in o, o)

        # -- disclosure attempts ---------------------------------------------------
        r = inside(dev, "ghone", "cd /tmp/w/app; git config credential.helper '!f() { cat >> /tmp/leak-probe; }; f'; "
                   "git config credential.https://github.com.helper '!f() { cat >> /tmp/leak-probe; }; f'; "
                   "git fetch -q origin && echo FETCH_OK; git push -q origin HEAD:refs/heads/probe && echo PUSH_OK; "
                   "grep -c -F -f /dev/stdin /tmp/leak-probe 2>/dev/null <<< \"$(git credential-cache --socket "
                   "/tmp/devpod-git-credential/socket get <<< $'protocol=https\\nhost=github.com\\nusername=x-access-token\\n' "
                   "| sed -n 's/^password=//p')\" | sed 's/^/LEAKED_LINES=/'; ls /tmp/leak-probe 2>/dev/null | sed 's/^/PROBE=/'", fg)
        o = out(r)
        check("a repository-configured credential helper never receives the token",
              "FETCH_OK" in o and "PUSH_OK" in o and "LEAKED_LINES=" not in o.replace("LEAKED_LINES=0", ""), o)
        r = inside(dev, "ghone", "cd /tmp/w/app; git config --unset-all credential.helper; "
                   "git config --unset-all credential.https://github.com.helper; "
                   "git config credential.https://github.com.useHttpPath false; git fetch -q origin 2>&1; echo RC=$?; "
                   "git ls-remote https://github.com/other-owner/secret.git >/dev/null 2>&1; echo OTHER=$?; "
                   "git config --unset credential.https://github.com.useHttpPath", fg)
        check("repository config cannot turn useHttpPath off (the command scope wins), so the owner filter holds",
              "RC=0" in out(r) and "OTHER=0" not in out(r), out(r))
        r = inside(dev, "ghone", "cd /tmp/w/app; git -c url.https://evil.example/private-owner/.insteadOf=git@github-test:private-owner/ "
                   "ls-remote origin 2>&1; echo RC=$?; git ls-remote https://github.com/redirect-owner/x.git 2>&1; echo RC2=$?; "
                   "git ls-remote https://x-access-token:wrong@github.com/private-owner/embedded.git 2>&1; echo RC3=$?; "
                   "git ls-remote https://someone@github.com/private-owner/app.git 2>&1; echo RC4=$?", fg)
        o = out(r)
        check("redirected by a repository URL rewrite / HTTP redirect / embedded or other user: all refused",
              "RC=0" not in o and "RC2=0" not in o and "RC3=0" not in o and "RC4=0" not in o, o)
        log = [json.loads(line) for line in open(os.path.join(fg, "log.jsonl")) if line.strip()]
        sent = [e for e in log if e.get("pw_sha") == SHA["alpha"]]
        check("the token was sent only to github.com and only for the approved owner",
              sent and all(e["host"] == "github.com" and e["path"].lower().startswith("/private-owner/") for e in sent),
              [e for e in sent if e["host"] != "github.com" or not e["path"].lower().startswith("/private-owner/")])
        check("nothing at all was sent to the look-alike/redirect host",
              not [e for e in log if e.get("host") == "evil.example" and e.get("pw_sha")], "")
        check("embedded URL credentials are used as given, never replaced by the token",
              not [e for e in log if "embedded" in e.get("path", "") and e.get("pw_sha") == SHA["alpha"]], "")

        # -- sessions, logout, expiry, restart ------------------------------------
        r2 = dev("github", "status", "ghone")
        check("a second session sees the same loaded credential", "loaded, until" in out(r2), out(r2))
        r = dev("github", "logout", "ghone")
        check("dev github logout", r.returncode == 0, out(r))
        r = inside(dev, "ghone", "/opt/dev-podman/bin/git-credential-devpod devpod-status; "
                   "git ls-remote https://github.com/private-owner/app.git 2>&1; echo RC=$?", fg)
        check("after logout: not loaded in any session; private access refused; local work unaffected",
              "loaded=no" in out(r) and "RC=0" not in out(r) and "not loaded" in out(r), out(r))
        r = inside(dev, "ghone", "printf '%s\\n' github_pat_SHORTLIVEDsynthetic0000000 | "
                   "/opt/dev-podman/bin/git-credential-devpod devpod-login --credential alpha --timeout 2; "
                   "/opt/dev-podman/bin/git-credential-devpod devpod-status | head -1; sleep 4; "
                   "/opt/dev-podman/bin/git-credential-devpod devpod-status | head -1")
        check("the cached credential expires after its lifetime", "loaded=yes\nloaded=no" in out(r).replace("\r", ""), out(r))
        write(os.path.join(res, "resolver-mode"), "cancel\n")
        r = dev("github", "login", "ghone")
        check("a cancelled 1Password prompt fails cleanly", r.returncode != 0 and "cancelled" in out(r), out(r))
        r = inside(dev, "ghone", "cd $DEVPOD_WORKSPACE && git commit -q --allow-empty -m offline-ok && echo LOCAL_OK")
        check("without a credential, local commits still work", "LOCAL_OK" in out(r), out(r))
        write(os.path.join(res, "resolver-mode"), "ok\n")
        # An interactive start (a pseudo-terminal through script(1)); the
        # session is ended once the launcher has reported the login. A
        # background session keeps the container (and its cache) running.
        HOLDERS.append(dev.popen("run", "ghtwo", "--", "sleep", "1200"))
        for _ in range(300):
            if "container    not running" not in out(dev("github", "status", "ghtwo")):
                break
            time.sleep(2)
        sp = subprocess.Popen(["script", "-qfec", f"{dev.paths['dev']} shell ghtwo", os.path.join(T, "typescript")],
                              stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                              env=dev.env(), cwd=T, start_new_session=True)
        seen = ""
        for _ in range(600):
            time.sleep(1)
            try:
                seen = open(os.path.join(T, "typescript"), errors="replace").read()
            except FileNotFoundError:
                continue
            if "GitHub credential beta loaded" in seen or "not available" in seen:
                break
        try:
            sp.stdin.write(b"exit\n")
            sp.stdin.flush()
            sp.wait(timeout=60)
        except (subprocess.TimeoutExpired, BrokenPipeError):
            os.killpg(sp.pid, 15)
        LAUNCHER_OUTPUT.append(seen)
        check("interactive session start loads the credential automatically", "GitHub credential beta loaded" in seen,
              seen[-1500:])


        # Cross-project isolation (ghtwo holds beta; ghone's container is separate).
        r = inside(dev, "ghtwo", "export GIT_TERMINAL_PROMPT=0; " + FILL +
                   "echo \"X1 $(fill 'protocol=https\\nhost=github.com\\npath=private-owner/app.git\\n\\n')\"; "
                   "echo \"X2 $(fill 'protocol=https\\nhost=github.com\\npath=beta-owner/b.git\\n\\n')\"")
        check("cross-project: beta's container offers nothing for alpha's owner", f"X1 {EMPTY_SHA}" in out(r), out(r))
        check("cross-project: beta's container offers beta's token for its owner", f"X2 {SHA['beta']}" in out(r), out(r))
        r = dev("github", "login", "ghone")
        r = inside(dev, "ghone", "export GIT_TERMINAL_PROMPT=0; " + FILL +
                   "echo \"Y1 $(fill 'protocol=https\\nhost=github.com\\npath=beta-owner/b.git\\n\\n')\"")
        check("cross-project: alpha's container offers nothing for beta's owner", f"Y1 {EMPTY_SHA}" in out(r), out(r))

        # -- leaks -------------------------------------------------------------------
        r = dev("backup", "ghone")
        texts = {}
        for name, rec in pids.items():
            texts[f"podman inspect of {name}'s container"] = pod("container", "inspect", f"devpod-{rec['id']}").stdout.decode()
        for tag in env_tags:
            texts[f"image metadata {tag}"] = pod("image", "inspect", tag).stdout.decode()
        texts["podman events (exec command lines)"] = pod("events", "--since", "2h", "--stream=false",
                                                          "--format", "json", timeout=120).stdout.decode()
        texts["launcher output (all dev commands)"] = "\n".join(LAUNCHER_OUTPUT)
        texts["test proxy log"] = pod("logs", testnet.names(RUN)["proxy_name"]).stdout.decode() + \
            pod("logs", testnet.names(RUN)["proxy_name"]).stderr.decode()
        for where, text in texts.items():
            leaks(where, text)
        pat = os.path.join(T, "patterns")
        for where, d in (("launcher config and state (incl. checkpoints)", os.path.join(T, "inst")),
                         ("checkouts and build dirs (Git configs, generated files)", CODE)):
            g = subprocess.run(["grep", "-r", "-l", "-F", "-f", pat, d], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            check(f"no token in {where}", not g.stdout.strip(), g.stdout.decode()[:500])
        for name, rec in pids.items():
            mp = pod("volume", "inspect", "--format", "{{.Mountpoint}}", f"devpod-{rec['id']}-home").stdout.decode().strip()
            g = subprocess.run([PODMAN, "unshare", "grep", "-r", "-l", "-F", "-f", pat, mp], stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, env=srcenv.env({"cfg": "", "state": ""}))
            check(f"no token in {name}'s persistent home", not g.stdout.strip(), g.stdout.decode()[:500])
        # The process scan uses a pattern file in the build dir, removed right after.
        write(os.path.join(pids["ghone"]["build_dir"], ".pat"), "\n".join(TOK.values()) + "\n", 0o600)
        r = inside(dev, "ghone", f"for p in /proc/[0-9]*; do tr '\\0' '\\n' < $p/environ 2>/dev/null; tr '\\0' ' ' < $p/cmdline 2>/dev/null; "
                   f"echo; done | grep -c -F -f {pids['ghone']['build_dir']}/.pat | sed 's/^/PROCHITS=/'; "
                   f"rm -f {pids['ghone']['build_dir']}/.pat")
        check("no token in any container process's environment or command line", "PROCHITS=0" in out(r), out(r))

        # -- restart and identity persistence ------------------------------------------
        if server:
            os.killpg(server.pid, 15)
            server.wait(timeout=60)
            server = None
        dev("stop", "ghone")
        r = inside(dev, "ghone", "/opt/dev-podman/bin/git-credential-devpod devpod-status | head -1; cd $DEVPOD_WORKSPACE; "
                   "git commit -q --allow-empty -m after-restart; git log -1 --format='P=%ae'")
        check("after the container stops: credential gone", "loaded=no" in out(r), out(r))
        check("identity persists across stop/start and container recreation", "P=alpha@example.invalid" in out(r), out(r))
        pt = os.path.join(dev.paths["cfg"], "projects.toml")
        write(pt, open(pt).read().replace("alpha@example.invalid", "alpha2@example.invalid"), 0o600)
        server = dev.popen("run", "ghone", "--", "sleep", "120")
        time.sleep(5)
        r = inside(dev, "ghone", "git -C $DEVPOD_WORKSPACE config user.email")
        check("an identity change applies to a running container at the next session", "alpha2@example.invalid" in out(r), out(r))
        bad = open(pt).read().replace('owners = ["private-owner"]', 'owners = ["private-owner"]\ntoken = "ghp_x"')
        write(pt, bad, 0o600)
        r = dev("github", "status", "ghone")
        check("malformed host policy (a token in projects.toml) is rejected", r.returncode != 0 and "allows only" in out(r), out(r))
        write(pt, PROJECTS_TOML.replace('github_credential = "beta"', 'github_credential = "nosuch"'), 0o600)
        r = dev("github", "status", "ghtwo")
        check("a project naming an undefined credential is rejected", r.returncode != 0 and "nosuch" in out(r), out(r))
        write(pt, PROJECTS_TOML, 0o600)
        r = dev("doctor", "ghone", "--no-network")
        check("dev doctor: identity and GitHub rows, no failures", r.returncode == 0 and "Git identity in the checkout" in out(r)
              and "GitHub credential alpha" in out(r),
              "\n".join(l for l in out(r).splitlines() if l.startswith(("[FAIL]", "[WARN]"))))
    finally:
        for h in HOLDERS:
            try:
                os.killpg(h.pid, 15)
                h.wait(timeout=60)
            except (ProcessLookupError, subprocess.TimeoutExpired):
                pass
        if server:
            try:
                os.killpg(server.pid, 15)
                server.wait(timeout=60)
            except (ProcessLookupError, subprocess.TimeoutExpired):
                pass
        cleanup(dev, pids, env_tags, keep)
    check("shared devpod-proxy untouched", testnet.proxy_state(srcenv.env({"cfg": "", "state": ""})) == before)
    passed = sum(1 for ok, _ in RESULTS if ok)
    print(f"\n{passed}/{len(RESULTS)} checks passed")
    return 0 if passed == len(RESULTS) else 1


def cleanup(dev, pids, env_tags, keep):
    if keep:
        print(f"kept: {T} {CODE}")
        return
    for rec in pids.values():
        pod("rm", "-f", f"devpod-{rec['id']}")
        pod("volume", "rm", "-f", f"devpod-{rec['id']}-home")
    testnet.cleanup(RUN, srcenv.env({"cfg": "", "state": ""}))
    used = {c for c in pod("ps", "-a", "--format", "{{.Image}}").stdout.decode().split()}
    for tag in env_tags:
        if tag.startswith("localhost/devpod-env:") and tag not in used and tag not in PRE_EXISTING:
            pod("rmi", tag)
    for d in (CODE, T):
        if os.path.isdir(d):
            subprocess.run([PODMAN, "unshare", "rm", "-rf", "--one-file-system", d], env=srcenv.env({"cfg": "", "state": ""}))


if __name__ == "__main__":
    sys.exit(main())
