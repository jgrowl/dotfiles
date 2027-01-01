#!/usr/bin/python3 -I
"""Test-only stand-in for GitHub's Git smart-HTTP service (github-e2e.py).

Runs inside a test project's container:
  * a CONNECT proxy on 127.0.0.1:PROXY_PORT that tunnels github.com:443 and
    evil.example:443 to the TLS server below and refuses everything else;
  * a TLS server (certificate for github.com and evil.example from a test
    CA) serving bare repositories below REPOS with `git http-backend`.

Repositories under an owner listed in tokens.json need HTTP Basic
authentication as x-access-token with that owner's synthetic token; pushes
always do. Paths under redirect-owner/ answer 301 to evil.example. Every
request is logged to LOG as JSON with the SHA-256 of any password received
(never the value).

Usage: fakegithub.py DIR PROXY_PORT TLS_PORT   (DIR: ca.pem, server.pem,
server.key, tokens.json, repos/; writes log.jsonl and ready)
"""

import base64
import hashlib
import http.server
import json
import os
import select
import socket
import socketserver
import ssl
import subprocess
import sys
import threading

DIR, PROXY_PORT, TLS_PORT = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
REPOS = os.path.join(DIR, "repos")
LOG = os.path.join(DIR, "log.jsonl")
TOKENS = json.load(open(os.path.join(DIR, "tokens.json")))  # owner -> sha256(token)
LOCK = threading.Lock()


def log(**kw):
    with LOCK, open(LOG, "a") as f:
        f.write(json.dumps(kw) + "\n")


class Git(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def _auth(self):
        h = self.headers.get("Authorization", "")
        if not h.startswith("Basic "):
            return None, None
        user, _, pw = base64.b64decode(h[6:]).decode().partition(":")
        return user, hashlib.sha256(pw.encode()).hexdigest()

    def _send(self, code, body=b"", headers=()):
        self.send_response(code)
        for k, v in headers:
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def handle_git(self):
        host = self.headers.get("Host", "").split(":")[0]
        path, _, query = self.path.partition("?")
        user, pwsha = self._auth()
        parts = path.strip("/").split("/")
        owner = parts[0].lower() if parts else ""
        log(host=host, method=self.command, path=path, user=user, pw_sha=pwsha)
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            body = b""
            while True:
                n = int(self.rfile.readline().strip(), 16)
                if n == 0:
                    self.rfile.readline()
                    break
                body += self.rfile.read(n)
                self.rfile.readline()
        if host != "github.com":
            return self._send(401, b"auth needed\n", [("WWW-Authenticate", 'Basic realm="evil"')])
        if owner == "redirect-owner":
            return self._send(301, b"", [("Location", "https://evil.example" + self.path)])
        push = "git-receive-pack" in path or "service=git-receive-pack" in query
        need = push or owner in TOKENS
        ok = user == "x-access-token" and pwsha is not None and TOKENS.get(owner) == pwsha
        if need and not ok:
            return self._send(401, b"Authentication required\n", [("WWW-Authenticate", 'Basic realm="GitHub"')])
        env = {"PATH": "/usr/bin:/bin", "GIT_PROJECT_ROOT": REPOS, "GIT_HTTP_EXPORT_ALL": "1",
               "PATH_INFO": path, "QUERY_STRING": query, "REQUEST_METHOD": self.command,
               "CONTENT_TYPE": self.headers.get("Content-Type", ""), "CONTENT_LENGTH": str(len(body)),
               "REMOTE_ADDR": "127.0.0.1", "HOME": DIR, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"}
        if self.headers.get("Content-Encoding"):
            env["HTTP_CONTENT_ENCODING"] = self.headers["Content-Encoding"]
        if ok:
            env["REMOTE_USER"] = "x-access-token"
        p = subprocess.run(["/usr/lib/git-core/git-http-backend"], input=body, env=env, stdout=subprocess.PIPE)
        head, _, rest = p.stdout.partition(b"\r\n\r\n")
        if not _:
            head, _, rest = p.stdout.partition(b"\n\n")
        code, headers = 200, []
        for line in head.decode().splitlines():
            k, _, v = line.partition(":")
            if k.lower() == "status":
                code = int(v.strip().split()[0])
            elif k:
                headers.append((k.strip(), v.strip()))
        self._send(code, rest, headers)

    do_GET = do_POST = handle_git


class TLSServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


class Proxy(socketserver.StreamRequestHandler):
    def handle(self):
        line = self.rfile.readline().decode(errors="replace").strip()
        while self.rfile.readline().strip():
            pass
        parts = line.split()
        target = parts[1] if len(parts) > 1 else ""
        log(proxy=line[:200])
        if parts[:1] != ["CONNECT"] or target not in ("github.com:443", "evil.example:443"):
            self.wfile.write(b"HTTP/1.1 403 Forbidden\r\n\r\n")
            return
        up = socket.create_connection(("127.0.0.1", TLS_PORT))
        self.wfile.write(b"HTTP/1.1 200 Connection established\r\n\r\n")
        self.wfile.flush()
        socks = [self.connection, up]
        while True:
            r, _, _ = select.select(socks, [], [], 60)
            if not r:
                break
            for s in r:
                data = s.recv(65536)
                if not data:
                    up.close()
                    return
                (up if s is self.connection else self.connection).sendall(data)


class ProxyServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    daemon_threads = True
    allow_reuse_address = True


def main():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(os.path.join(DIR, "server.pem"), os.path.join(DIR, "server.key"))
    tls = TLSServer(("127.0.0.1", TLS_PORT), Git)
    tls.socket = ctx.wrap_socket(tls.socket, server_side=True)
    proxy = ProxyServer(("127.0.0.1", PROXY_PORT), Proxy)
    threading.Thread(target=tls.serve_forever, daemon=True).start()
    threading.Thread(target=proxy.serve_forever, daemon=True).start()
    open(os.path.join(DIR, "ready"), "w").close()
    threading.Event().wait()


if __name__ == "__main__":
    main()
