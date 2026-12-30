#!/usr/bin/env bash
# lint.sh: grace lint, the build token lookup, grace check --offline and grace build's wait while the build service
# is busy, against a stub build service on 127.0.0.1. Needs python3 and curl; no network or Docker.
set -euo pipefail

GRACE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

python3 - "$GRACE_DIR/grace" "$tmp" <<'PY'
import os
import pathlib
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

grace, tmp = sys.argv[1:]
tmp = pathlib.Path(tmp)
requests = []
reply = {"status": 200, "body": b"PHASE: lint\nCheck passed\n", "busy": 0}

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def answer(self, status, body, headers=()):
        self.send_response(status)
        for name, value in headers:
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        requests.append(("GET", self.path, self.headers.get("Authorization"), b""))
        self.answer(200, b"ok")

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        requests.append(("POST", self.path, self.headers.get("Authorization"), body))
        if reply["busy"] > 0:
            reply["busy"] -= 1
            return self.answer(429, b"a build for this token is already running\n", [("X-Hub-Error", "busy"), ("Retry-After", "1")])
        self.answer(reply["status"], reply["body"])

server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = "http://127.0.0.1:%d" % server.server_port

domains = tmp / "domains"
(domains / "demo" / "contract").mkdir(parents=True)
(domains / "demo" / "ui").mkdir()
(domains / "demo" / "contract" / "spec.go").write_text("package contract\n")
(domains / "demo" / "ui" / "page.html").write_text("<p>demo</p>\n")
config = tmp / "config"
config.mkdir()

# Hermetic: no build URL, token or allowed signers from the caller (nor their older private aliases).
env = {k: v for k, v in os.environ.items() if not k.startswith("GRACE_") and not k.endswith(("_URL", "_TOKEN", "_TOKEN_FILE", "_SIGNERS"))}
env.update({"GRACE_DOMAINS": str(domains), "GRACE_CONFIG_DIR": str(config), "GRACE_BUILD_URL": base + "/build"})

def run(*args, ok=True, **extra):
    e = dict(env, **extra)
    result = subprocess.run([grace, *args], env=e, text=True, capture_output=True)
    if ok and result.returncode:
        raise AssertionError("grace %s failed: %s%s" % (" ".join(args), result.stdout, result.stderr))
    if not ok and not result.returncode:
        raise AssertionError("grace %s succeeded unexpectedly: %s" % (" ".join(args), result.stdout))
    return result

def last_post():
    posts = [r for r in requests if r[0] == "POST"]
    assert posts, "no POST reached the build service"
    return posts[-1]

# Anonymous: no token anywhere, the lint lane is asked with check=lint and no Authorization header.
result = run("lint", "demo")
assert result.stdout.strip() == "lint\tdemo\tok", result.stdout
method, path, auth, body = last_post()
assert path == "/build" and auth is None, (path, auth)
assert b'name="check"\r\n\r\nlint\r\n' in body and b'name="path"\r\n\r\ngrace/demo/contract/spec.go' in body

# A token file others can read is ignored with a warning.
token = config / "token"
token.write_text("hubc_from_file\n")
token.chmod(0o644)
result = run("lint", "demo")
assert "warning" in result.stderr and "chmod 600" in result.stderr, result.stderr
assert last_post()[2] is None

# Mode 600: ~/.config/grace/token is used.
token.chmod(0o600)
run("lint", "demo")
assert last_post()[2] == "Bearer hubc_from_file"

# GRACE_TOKEN_FILE wins over the config file; BUCKYSOAP_TOKEN over both; GRACE_TOKEN over everything.
other = tmp / "other.token"
other.write_text("hubc_from_env_file")
other.chmod(0o600)
run("lint", "demo", GRACE_TOKEN_FILE=str(other))
assert last_post()[2] == "Bearer hubc_from_env_file"
run("lint", "demo", GRACE_TOKEN_FILE=str(other), BUCKYSOAP_TOKEN="hubc_secret")
assert last_post()[2] == "Bearer hubc_secret"
result = run("lint", "demo", BUCKYSOAP_TOKEN="hubc_secret", GRACE_TOKEN="hubc_grace")
assert last_post()[2] == "Bearer hubc_grace"
assert "hubc_" not in result.stdout + result.stderr
token.unlink()

# A failing lint shows the build service's lines; an anonymous 401 says the lane needs a token.
reply.update(status=200, body=b"PHASE: lint\nspec.go:3: unknown field\n---X_BUILD_FAILED---\n")
result = run("lint", "demo", ok=False)
assert "lint failed" in result.stderr and "unknown field" in result.stderr, result.stderr
assert "BUILD_FAILED" not in result.stderr, "wire markers are not shown: " + result.stderr
reply.update(status=401, body=b"unauthorized\n")
result = run("lint", "demo", ok=False)
assert "does not lint anonymously" in result.stderr, result.stderr
reply.update(status=200, body=b"Check passed\n")
result = run("lint", "demo", ok=False, GRACE_BUILD_URL="http://127.0.0.1:1/build")
assert "unavailable" in result.stderr, result.stderr

# grace check --offline needs no build service.
before = len(requests)
result = run("check", "--offline", "demo", GRACE_BUILD_URL="http://127.0.0.1:1/build")
assert "offline ok" in result.stdout, result.stdout
assert len(requests) == before

# Without GRACE_DOMAINS the domains are the siblings of grace/, also when grace is run through a symlink on PATH
# (the setup action links it into $RUNNER_TEMP/grace-bin).
(domains / "grace").symlink_to(pathlib.Path(grace).parent)
(tmp / "bin").mkdir()
(tmp / "bin" / "grace").symlink_to(domains / "grace" / "grace")
e = {k: v for k, v in env.items() if k != "GRACE_DOMAINS"}
e["GRACE_BUILD_URL"] = "http://127.0.0.1:1/build"
result = subprocess.run([str(tmp / "bin" / "grace"), "check", "--offline", "demo"], env=e, text=True, capture_output=True)
assert result.returncode == 0 and "offline ok" in result.stdout, (result.stdout, result.stderr)

# grace build waits its turn while the build service says the token's build slot is busy, then goes on (here to the stub's
# answer without a bundle); with GRACE_BUSY_WAIT=0 the first "busy" fails at once.
reply["busy"] = 2
busy_before = len(requests)
result = run("build", "--out", str(tmp / "out-busy"), "demo", ok=False)
assert len(requests) - busy_before == 3, requests[busy_before:]
assert result.stderr.count("build service busy; retrying in 1s") == 2, result.stderr
assert "the build service sent no bundle" in result.stderr, result.stderr
reply["busy"] = 1
result = run("build", "--out", str(tmp / "out-nowait"), "demo", ok=False, GRACE_BUSY_WAIT="0")
assert "rate limit was reached (HTTP 429)" in result.stderr and "retrying" not in result.stderr, result.stderr
assert reply["busy"] == 0
server.shutdown()
print("ok: lint")
PY
