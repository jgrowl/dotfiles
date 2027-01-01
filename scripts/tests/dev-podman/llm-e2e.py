#!/usr/bin/python3 -I
"""Tests for `dev --llm` with synthetic canary credentials.

No real secrets and no paid requests: a fake resolver implementing
`inject --in-file` returns canaries, the Glimmer key file is a canary file, and
relays point at local test servers. Uses the isolated configuration of e2e.py
(its setup), so the real registry, backups and allowlist are untouched.

Checks: canaries reach the requested Neovim session and CodeCompanion's
adapters; they are not in Neovim's process environment, child processes, the
container's or exec's configuration, Podman's database or runtime files,
logs, backups, exports, diagnostics, the home volume, other sessions or later
sessions; Neovim is non-dumpable; relays reach only their targets; cancelled
or missing credentials fail cleanly.

Usage: scripts/tests/dev-podman/llm-e2e.py [--keep]
"""

import hashlib
import http.server
import json
import os
import socketserver
import subprocess
import sys
import threading
import time

sys.dont_write_bytecode = True  # imports the launcher and e2e.py; leave no __pycache__
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import e2e  # noqa: E402
from e2e import CFG, CODE, DATA, HOME, PODMAN, RUN, STATE, SRC, T, check, dev, out, write  # noqa: E402

CANARIES = {name: f"DEVPODCANARY-{name}-{RUN}-{os.urandom(6).hex()}"
            for name in ("OPENAI_API_KEY", "GEMINI_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY",
                         "GLIMMER_API_KEY")}
SHA = {k: hashlib.sha256(v.encode()).hexdigest() for k, v in CANARIES.items()}

FAKE_RESOLVER = r'''#!/usr/bin/python3 -I
import json, os, re, sys
here = os.path.dirname(os.path.abspath(__file__))
if open(os.path.join(here, "resolver-mode")).read().strip() == "cancel":
    sys.stderr.write("[ERROR] authorization prompt dismissed\n")
    sys.exit(1)
values = json.load(open(os.path.join(here, "canaries.json")))
assert sys.argv[1:3] == ["inject", "--in-file"], sys.argv
for line in open(sys.argv[3]):
    m = re.match(r"^([A-Z_]+)=\{\{ op://Test/([A-Za-z_]+)/key \}\}$", line.strip())
    print(f"{m.group(1)}={values[m.group(2)]}")
'''


class Handler(http.server.BaseHTTPRequestHandler):
    body = b"RELAY-OK"

    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(self.body)

    def log_message(self, *a):
        pass


def serve(body):
    cls = type("H", (Handler,), {"body": body})
    srv = socketserver.ThreadingTCPServer(("127.0.0.1", 0), cls)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


def setup_llm(port_a, port_b):
    write(os.path.join(CFG, "canaries.json"), json.dumps({
        "openai": CANARIES["OPENAI_API_KEY"], "gemini": CANARIES["GEMINI_API_KEY"],
        "claude": CANARIES["CLAUDE_CODE_OAUTH_TOKEN"], "anthropic": CANARIES["ANTHROPIC_API_KEY"]}))
    write(os.path.join(CFG, "resolver-mode"), "ok\n")
    write(os.path.join(CFG, "fake-resolver"), FAKE_RESOLVER, 0o700)
    write(os.path.join(T, "glimmer-key"), CANARIES["GLIMMER_API_KEY"] + "\n", 0o600)
    write(os.path.join(CFG, "llm.toml"), f"""
resolver = "{CFG}/fake-resolver"
default = ["openai", "glimmer"]
[provider.openai]
env = "OPENAI_API_KEY"
op = "op://Test/openai/key"
[provider.gemini]
env = "GEMINI_API_KEY"
op = "op://Test/gemini/key"
[provider.claude]
env = "CLAUDE_CODE_OAUTH_TOKEN"
op = "op://Test/claude/key"
[provider.anthropic]
env = "ANTHROPIC_API_KEY"
op = "op://Test/anthropic/key"
[provider.glimmer]
env = "GLIMMER_API_KEY"
file = "{T}/glimmer-key"
container_file = "~/.config/codecompanion/glimmer-api-key"
relay = {{ listen = 18080, host = "127.0.0.1", port = {port_a} }}
[provider.relaytest]
relay = {{ listen = 11434, host = "127.0.0.1", port = {port_b}, alias = "devpod-relay-test" }}
""")


NVIM_CHECKS = r"""
local sha = vim.json.decode(vim.env.DEVPOD_TEST_SHA)
local res = {}
local function h(v) return v and vim.fn.sha256(v) or nil end
for name, want in pairs(sha) do
  if name == 'GLIMMER_API_KEY' then
    -- file-backed: offered only to CodeCompanion's file: lookup
    res['file-backed key not served by getenv'] = os.getenv(name) == nil
  else
    res['getenv ' .. name] = h(os.getenv(name)) == want
  end
  res['not in process env ' .. name] = vim.env[name] == nil
end
local childenv = vim.fn.system({ 'env' })
local clean = true
for name, _ in pairs(sha) do
  local v = os.getenv(name)
  if v and childenv:find(v, 1, true) then clean = false end
end
res['child process env has no credential'] = clean
local ffi = require 'ffi'
pcall(ffi.cdef, 'int prctl(int option, unsigned long a2, unsigned long a3, unsigned long a4, unsigned long a5);')
res['neovim non-dumpable'] = ffi.C.prctl(3, 0, 0, 0, 0) == 0
require('lazy').load({ plugins = { 'codecompanion.nvim' } })
local adapters = require 'codecompanion.adapters'
local u = require 'codecompanion.adapters.utils'
local function env_of(name)
  local a = adapters.resolve(name)
  u.get_env_vars(a)
  return a
end
res['openai_responses adapter key'] = h(env_of('openai_responses').env_replaced.api_key) == sha.OPENAI_API_KEY
res['gemini adapter key'] = h(env_of('gemini').env_replaced.api_key) == sha.GEMINI_API_KEY
res['gemini_cli adapter env'] = h(env_of('gemini_cli').env_replaced.GEMINI_API_KEY) == sha.GEMINI_API_KEY
local cc = env_of('claude_code')
res['claude_code adapter token'] = h(cc.env_replaced.CLAUDE_CODE_OAUTH_TOKEN) == sha.CLAUDE_CODE_OAUTH_TOKEN
res['claude_code adapter has no Anthropic key'] = cc.env_replaced.ANTHROPIC_API_KEY == nil
res['claude_code auth handler accepts token'] = cc.handlers.lifecycle.auth(cc) == true
res['claude_code auth leaves Neovim env clean'] = vim.env.CLAUDE_CODE_OAUTH_TOKEN == nil
res['anthropic adapter key'] = h(env_of('anthropic').env_replaced.api_key) == sha.ANTHROPIC_API_KEY
res['glimmer adapter key (file:)'] = h(env_of('glimmer').env_replaced.api_key) == sha.GLIMMER_API_KEY
local opts = { env = { ANTHROPIC_API_KEY = os.getenv('ANTHROPIC_API_KEY'), KEEP = 'x' } }
vim.system({ 'claude', '--version' }, opts):wait()
res['Anthropic key stripped from Claude Code processes'] = opts.env.ANTHROPIC_API_KEY == nil and opts.env.KEEP == 'x'
local cfg = require 'codecompanion.config'
res['firefox MCP not auto-started'] = #(cfg.mcp.opts.default_servers or {}) == 0
res['glimmer relay'] = vim.fn.system({ 'curl', '-s', '--max-time', '10', 'http://127.0.0.1:18080/' }) == 'GLIMMER-RELAY-OK'
res['aliased relay (durendal-style)'] = vim.fn.system({ 'curl', '-s', '--max-time', '10', 'http://devpod-relay-test:11434/' }) == 'RELAY-B-OK'
local dir = vim.fn.fnamemodify(vim.fn.tempname(), ':h')
local f = io.open(dir .. '/x.headers', 'w'); f:write('Authorization: test'); f:close()
vim.api.nvim_exec_autocmds('User', { pattern = 'CodeCompanionRequestFinished' })
res['request header files removed'] = vim.uv.fs_stat(dir .. '/x.headers') == nil
res['providers recorded'] = vim.env.DEVPOD_LLM ~= nil
res['overlay from the image: clipboard'] = (vim.g.clipboard or {}).name == 'OSC 52 (dev-podman)'
res['overlay from the image: <leader>mC mapped after init.lua'] = vim.fn.maparg(' mC', 'n') ~= ''
res['title shows the LLM session'] = vim.o.titlestring:find('[llm]', 1, true) ~= nil
io.stdout:write('RESULTS ' .. vim.json.encode(res) .. '\n')
io.stdout:flush()
local marker = vim.env.DEVPOD_WORKSPACE .. '/.git/llm-session-waiting'
io.open(marker, 'w'):close()
vim.wait(30000, function() return vim.uv.fs_stat(marker) == nil end, 200)
"""


def find_bytes(root, needles, skip=()):
    hits = []
    for dirpath, dirnames, files in os.walk(root):
        for fn in files:
            p = os.path.join(dirpath, fn)
            # auth.json holds registry credentials: never read it.
            if any(p.startswith(s) for s in skip) or os.path.islink(p) or fn == "auth.json":
                continue
            try:
                with open(p, "rb") as f:
                    data = f.read()
            except OSError:
                continue
            for n in needles:
                if n in data:
                    hits.append(p)
    return hits


def main():
    keep = "--keep" in sys.argv
    srv_a, srv_b = serve(b"GLIMMER-RELAY-OK"), serve(b"RELAY-B-OK")
    e2e.setup()
    setup_llm(srv_a.server_address[1], srv_b.server_address[1])
    # DEVPOD_TEST_PROFILES=dotfiles (for example): run the project in that
    # profile environment (host-side selection) instead of the legacy image.
    if os.environ.get("DEVPOD_TEST_PROFILES"):
        names = [n for n in os.environ["DEVPOD_TEST_PROFILES"].split(",") if n]
        write(os.path.join(e2e.CFG, "projects.toml"), f"[projects.tllm]\nprofiles = {json.dumps(names)}\n")
        print(f"profile environment for tllm: {names}")
    needles = [v.encode() for v in CANARIES.values()]
    proj = f"{SRC}/llmproj"
    os.makedirs(proj)
    e2e.hgit(proj, "init", "-q")
    write(f"{proj}/README", "llm test\n")
    e2e.hgit(proj, "add", "README")
    e2e.hgit(proj, "commit", "-q", "-m", "init")
    try:
        r = dev("--yes", "init", "--root", proj, "--alias", "tllm")
        check("fixture project", r.returncode == 0, out(r)[-500:])
        pid = e2e.pid_of("tllm")
        ws = f"{CODE}/workspaces/llmproj"

        r = dev("--llm", "claude", "tllm")
        check("--llm applies only to Neovim sessions", r.returncode != 0 and "Neovim" in out(r))

        # Session A (with credentials) and, concurrently, unrelated session B.
        res = {}

        # Expected hashes and the checks reach Neovim as files in the test
        # checkout; nothing secret is ever an argument.
        write(f"{ws}/.git/test-sha.json", json.dumps(SHA))
        write(f"{ws}/.git/llm-checks.lua", NVIM_CHECKS.replace(
            "vim.json.decode(vim.env.DEVPOD_TEST_SHA)",
            "vim.json.decode(io.open(vim.env.DEVPOD_WORKSPACE .. '/.git/test-sha.json'):read('*a'))"))

        def session_a2():
            res["a"] = subprocess.run(
                [e2e.DEV, "--llm=all", "run", "tllm", "--", "nvim", "--headless", "-c", f"luafile {ws}/.git/llm-checks.lua",
                 "-c", "qa!"], env=e2e.env(), cwd=T, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=900)
        th = threading.Thread(target=session_a2)
        th.start()
        marker = f"{ws}/.git/llm-session-waiting"
        for _ in range(600):
            if os.path.exists(marker) or not th.is_alive():
                break
            time.sleep(0.5)
        check("credential session reached its wait point", os.path.exists(marker))
        # --- while session A runs -------------------------------------------------
        probe = r"""
pid=$(pgrep -f -- '--cmd lua dofile' | head -1)
echo "NVIMPID=$pid"
cat /proc/$pid/environ >/dev/null 2>&1 && echo ENVIRON-READABLE || echo ENVIRON-DENIED
head -c 16 /proc/$pid/mem >/dev/null 2>&1 && echo MEM-READABLE || echo MEM-DENIED
env > /tmp/probe-env
cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\0' '\n' > /tmp/probe-cmdlines
for p in /proc/[0-9]*; do [ "$p" = "/proc/$pid" ] && continue; cat $p/environ 2>/dev/null; done | tr '\0' '\n' > /tmp/probe-environs
grep -rlF -f /dev/stdin /tmp /home/dev /mnt/code 2>/dev/null <<EOF | grep -v '^/tmp/probe' | head -5
""" + "\n".join(CANARIES.values()) + r"""
EOF
for f in /tmp/probe-env /tmp/probe-cmdlines /tmp/probe-environs; do
  if grep -qF -f /dev/stdin "$f" <<EOF
""" + "\n".join(CANARIES.values()) + r"""
EOF
  then echo "LEAK $f"; fi
done
rm -f /tmp/probe-*
"""
        # The probe script contains the canaries only so it can search for
        # them; it is passed on stdin, never as an argument.
        pb = subprocess.run([e2e.DEV, "run", "tllm", "--", "bash", "-s"], input=probe.encode(), env=e2e.env(), cwd=T,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=300)
        po = pb.stdout.decode(errors="replace")
        check("other session cannot read Neovim's environ", "ENVIRON-DENIED" in po, po[-400:])
        check("other session cannot read Neovim's memory", "MEM-DENIED" in po, po[-400:])
        check("no credential in other sessions' env, any cmdline or other processes' environ", "LEAK" not in po, po[-400:])
        lines = [l for l in po.splitlines() if l.startswith("/")]
        check("no credential in container files (/tmp, home volume, drives) during the session", not lines, str(lines))
        insp = subprocess.run([PODMAN, "container", "inspect", f"devpod-{pid}"], env=e2e.env(), stdout=subprocess.PIPE).stdout
        check("not in the container configuration (inspect)", not any(n in insp for n in needles))
        podman_files = find_bytes(os.path.join(HOME, ".local", "share", "containers", "storage"), needles,
                                  skip=(os.path.join(HOME, ".local", "share", "containers", "storage", "overlay"),
                                        os.path.join(HOME, ".local", "share", "containers", "storage", "volumes")))
        runtime = find_bytes(f"/run/user/{os.getuid()}/containers", needles) + find_bytes(f"/run/user/{os.getuid()}/libpod", needles)
        check("not in Podman's database or exec/runtime state", not podman_files and not runtime,
              str(podman_files + runtime))
        os.unlink(marker)
        th.join()
        # --- after session A --------------------------------------------------------
        a = res["a"]
        ao = a.stdout.decode(errors="replace")
        results = {}
        for line in ao.splitlines():
            if line.startswith("RESULTS "):
                results = json.loads(line[8:])
        check("credential session ran", a.returncode == 0 and results, (ao + a.stderr.decode(errors="replace"))[-1500:])
        for k, v in sorted(results.items()):
            check(f"in session: {k}", v is True)
        launcher_out = a.stdout + a.stderr + pb.stdout + pb.stderr
        check("not in launcher output", not any(n in launcher_out for n in needles))
        vol = subprocess.run([PODMAN, "volume", "inspect", "--format", "{{.Mountpoint}}", f"devpod-{pid}-home"],
                             env=e2e.env(), stdout=subprocess.PIPE).stdout.decode().strip()
        g = subprocess.run([PODMAN, "unshare", "grep", "-rlF", "-f", "/dev/stdin", vol], input="\n".join(CANARIES.values()).encode(),
                           env=e2e.env(), stdout=subprocess.PIPE)
        check("not persisted in the home volume after exit", g.stdout.strip() == b"", g.stdout.decode()[:300])
        r_b = dev("backup", "tllm")
        r_x = dev("export", "tllm")
        r_d = dev("doctor", "tllm", timeout=900)
        r_s = dev("status", "tllm")
        diag = r_b.stdout + r_b.stderr + r_x.stdout + r_x.stderr + r_d.stdout + r_d.stderr + r_s.stdout + r_s.stderr
        check("not in backup/export/doctor/status output", not any(n in diag for n in needles))
        check("doctor lists LLM providers without resolving", b"LLM providers" in r_d.stdout + r_d.stderr)
        state_hits = find_bytes(STATE, needles)
        cfg_hits = find_bytes(CFG, needles, skip=(os.path.join(CFG, "canaries.json"),))
        check("not in registry, backups, exports, sessions, proxy config (state and config dirs)",
              not state_hits and not cfg_hits, str(state_hits + cfg_hits))
        ws_hits = find_bytes(CODE, needles) + find_bytes(DATA, needles)
        check("not on the drives (workspace, builds)", not ws_hits, str(ws_hits))
        logs = subprocess.run([PODMAN, "logs", f"devpod-{pid}"], env=e2e.env(), stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE)
        plog = subprocess.run([PODMAN, "logs", e2e.testnet.names(RUN)["proxy_name"]], env=e2e.env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        check("not in container or proxy logs", not any(n in logs.stdout + logs.stderr + plog.stdout + plog.stderr
                                                        for n in needles))
        jr = subprocess.run(["journalctl", "--user", "--since", "-30min", "--no-pager", "-q"], env=e2e.env(),
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        check("not in the user journal", not any(n in jr.stdout for n in needles))
        # A later session without --llm.
        later = "lua local ok = true; for _, n in ipairs({'OPENAI_API_KEY','GEMINI_API_KEY','CLAUDE_CODE_OAUTH_TOKEN','ANTHROPIC_API_KEY','GLIMMER_API_KEY'}) do if os.getenv(n) then ok = false end end; io.stdout:write(ok and 'LATER-CLEAN\\n' or 'LATER-LEAK\\n')"
        r = dev("run", "tllm", "--", "nvim", "--headless", "-c", later, "-c", "qa!")
        check("later session without --llm has no credentials", "LATER-CLEAN" in out(r), out(r)[-400:])
        # Failure handling.
        write(os.path.join(CFG, "resolver-mode"), "cancel\n")
        mark = f"{ws}/.git/should-not-exist"
        r = dev("--llm=openai", "run", "tllm", "--", "nvim", "--headless", "-c", f"lua io.open('{mark}','w'):close()", "-c", "qa!")
        check("cancelled 1Password resolution aborts an explicit --llm session",
              r.returncode != 0 and "cancelled" in out(r) and not os.path.exists(mark), out(r)[-400:])
        sys.path.insert(0, e2e.LIB_DIR)
        os.environ["DEVPOD_CONFIG_DIR"], os.environ["DEVPOD_STATE_DIR"] = CFG, STATE
        from devpod.config import Config
        from devpod.llm import LLMConfig, resolve
        c = Config()
        lc = LLMConfig(c)
        payload, usable = resolve(c, lc, lc.select("default"), explicit=False)
        check("default preference continues without cancelled providers",
              [p.name for p in usable] == ["glimmer"] and "OPENAI_API_KEY" not in payload["env"])
        write(os.path.join(CFG, "resolver-mode"), "ok\n")
        os.rename(os.path.join(T, "glimmer-key"), os.path.join(T, "glimmer-key.moved"))
        r = dev("--llm=glimmer", "run", "tllm", "--", "nvim", "--headless", "-c", "qa!")
        check("missing key file reported by provider name, nothing started",
              r.returncode != 0 and "glimmer: key file unavailable" in out(r) and not any(n in out(r).encode() for n in needles),
              out(r)[-400:])
        os.rename(os.path.join(T, "glimmer-key.moved"), os.path.join(T, "glimmer-key"))
        r = dev("--llm=nonexistent", "run", "tllm", "--", "nvim", "--headless", "-c", "qa!")
        check("unknown provider rejected", r.returncode != 0 and "unknown" in out(r))
        # Provider endpoints through the proxy, unauthenticated (no billing).
        r = dev("run", "tllm", "--", "bash", "-c",
                "curl -s -o /dev/null -w '%{http_code} ' https://api.openai.com/v1/models; "
                "curl -s -o /dev/null -w '%{http_code}' https://generativelanguage.googleapis.com/v1beta/models")
        codes = r.stdout.decode().split()[-2:] if r.returncode == 0 else []
        check("OpenAI and Gemini endpoints reachable through the proxy (unauthenticated: 401/403)",
              len(codes) == 2 and codes[0] in ("401", "403") and codes[1] in ("400", "401", "403"), out(r)[-300:])
    finally:
        srv_a.shutdown()
        srv_b.shutdown()
        e2e.cleanup(keep)
    fails = [x for x in e2e.RESULTS if x[0] == "FAIL"]
    print(f"\n{len(e2e.RESULTS) - len(fails)} passed, {len(fails)} failed")
    for f in fails:
        print(f"FAIL {f[1]}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
