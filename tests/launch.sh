#!/usr/bin/env bash
# launch.sh: grace build, grace launch and grace update (docs/release.md) with a throwaway signing key, a stub
# build service on 127.0.0.1 and a stub docker that only records its arguments. Needs python3, curl, tar and
# ssh-keygen; no network or Docker.
set -euo pipefail

GRACE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin"
cat > "$tmp/bin/docker" <<'SH'
#!/usr/bin/env bash
# Stub docker: logs every call; compose up fails for the build named in DOCKER_FAIL_UP_ID; with DOCKER_NO_COMPOSE=1
# there is no compose subcommand (Docker Desktop with a fresh ~/.docker).
printf '%s\n' "$*" >> "$DOCKER_LOG"
if [[ "$1" == compose && "${DOCKER_NO_COMPOSE:-0}" == 1 ]]; then
  echo "unknown shorthand flag: 'p' in -p" >&2
  exit 125
fi
case "$1" in
  image)
    if [[ "${2:-}" == inspect ]]; then
      case " $* " in
        *" grace-demo-db:1004 "*) [[ "${DOCKER_DB_IMAGE_AVAILABLE:-0}" == 1 ]] && { echo db-image-id; exit 0; } ;;
      esac
      exit 1
    fi
    ;;
  create) echo cid-test ;;
  cp) cp -R "$DOCKER_IMAGE_DIR/." "$3" ;;
  compose)
    case " $* " in
      *" up "*) [[ -n "${DOCKER_FAIL_UP_ID:-}" && "$*" == *"/releases/$DOCKER_FAIL_UP_ID/"* ]] && exit 1 ;;
      *" logs "*) echo 'Starting HTTP server' ;;
      *" ps "*) echo running-id ;;
    esac
    ;;
esac
exit 0
SH
cat > "$tmp/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
[[ "${GH_ATTEST_OK:-1}" == 1 ]]
SH
chmod +x "$tmp/bin/docker" "$tmp/bin/gh"

python3 - "$GRACE_DIR/grace" "$tmp" <<'PY'
import hashlib
import io
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tarfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

grace, tmp = sys.argv[1:]
tmp = pathlib.Path(tmp)
docker_log = tmp / "docker.log"
gh_log = tmp / "gh.log"

def sh(*args):
    subprocess.run(args, check=True, capture_output=True)

sh("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "test-signer", "-f", str(tmp / "key"))
sh("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "intruder", "-f", str(tmp / "intruder"))
pub = (tmp / "key.pub").read_text().split()
# Principal and namespace come from the allowed signers file: a rotated-out key first, then the signing one.
old = (tmp / "intruder.pub").read_text().split()
(tmp / "allowed_signers").write_text('# comment\nold-signer namespaces="old-release" %s %s\ntest-signer namespaces="test-release" %s %s\n'
                                     % (old[0], old[1], pub[0], pub[1]))

SPEC = "package contract // demo\n"
COMPOSE = """services:
  db:
    container_name: unified-db
    build:
      context: ./unified/db
    volumes:
      - db-data:/var/lib/postgresql
      - ./grace/demo/data:/data/demo:ro
      - ./grace/contract/data:/data/contract:ro
    networks: [app_net]
  unified:
    container_name: unified-core
    image: unified:latest
    ports: ["8080:8080"]
    volumes:
      - ./grace/demo/ui:/templates:ro
    networks: [app_net]
  caddy:
    image: caddy
networks:
  app_net:
    external: true
volumes:
  db-data:
"""

def tgz(files):
    """files: {name: bytes} -> tar.gz bytes"""
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w:gz") as tar:
        for name, data in sorted(files.items()):
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mode = 0o644
            tar.addfile(info, io.BytesIO(data))
    return out.getvalue()

def bundle_files(build_id, spec=SPEC, tamper=False, db_image=False):
    image = tgz({"manifest.json": json.dumps([{"RepoTags": ["unified:latest"]}]).encode()})
    files = {
        "docker-compose.yml": COMPOSE.encode(),
        "unified/db/Dockerfile": b"FROM postgres:16\n",
        "images/unified.tar.gz": image,
        "grace/demo/contract/spec.go": spec.encode(),
    }
    if db_image:
        db = tgz({"manifest.json": json.dumps([{"RepoTags": ["unified-db:latest", "unified-db:" + str(build_id)]}]).encode()})
        files["images/db.tar.gz"] = db
    entries = ",\n".join('    {"path": "%s", "sha256": "%s", "size": %d}' % (p, hashlib.sha256(d).hexdigest(), len(d))
                         for p, d in sorted(files.items()))
    manifest = ('{\n  "format": 1,\n  "build_id": "%s",\n  "project": "demo",\n  "spec_sha256": "%s",\n'
                '  "created": "2026-12-24T00:00:00Z",\n  "files": [\n%s\n  ]\n}\n') % (
        build_id, hashlib.sha256(spec.encode()).hexdigest(), entries)
    files["BUNDLE.json"] = manifest.encode()
    if tamper:
        files["docker-compose.yml"] += b"# changed after the manifest\n"
    return files

def sign(path, key="key"):
    sig = pathlib.Path(str(path) + ".sig")
    sig.unlink(missing_ok=True)
    sh("ssh-keygen", "-Y", "sign", "-f", str(tmp / key), "-n", "test-release", str(path))

def make_release(name, build_id, spec=SPEC, src_spec=None, tamper=False, key="key", db_image=False):
    out = tmp / name
    out.mkdir()
    (out / "demo.tar.gz").write_bytes(tgz(bundle_files(build_id, spec, tamper, db_image)))
    sign(out / "demo.tar.gz", key)
    (out / "demo-src.tar.gz").write_bytes(tgz({
        "contract/spec.go": (src_spec or spec).encode(),
        "ui/page.html": b"<p>demo</p>\n",
        "data/films.tsv": b"id\ttitle\n1\tAlien\n",
    }))
    (out / "sbom.spdx.json").write_text('{"spdxVersion": "SPDX-2.3"}\n')
    return out

# Hermetic: no build URL, token or allowed signers from the caller (nor their older private aliases).
env = {k: v for k, v in os.environ.items() if not k.startswith("GRACE_") and not k.endswith(("_URL", "_TOKEN", "_TOKEN_FILE", "_SIGNERS"))}
env.update({
    "PATH": "%s:%s" % (tmp / "bin", os.environ["PATH"]),
    "DOCKER_LOG": str(docker_log),
    "GH_LOG": str(gh_log),
    "GRACE_ALLOWED_SIGNERS": str(tmp / "allowed_signers"),
    "GRACE_LAUNCH_HOME": str(tmp / "launch"),
    "GRACE_CONFIG_DIR": str(tmp / "config"),
    "GRACE_START_TIMEOUT": "10",
})

def run(*args, ok=True, **extra):
    docker_log.write_text("")
    result = subprocess.run([grace, *args], env=dict(env, **extra), text=True, capture_output=True)
    if ok and result.returncode:
        raise AssertionError("grace %s failed:\n%s%s" % (" ".join(args), result.stdout, result.stderr))
    if not ok and not result.returncode:
        raise AssertionError("grace %s succeeded unexpectedly:\n%s%s" % (" ".join(args), result.stdout, result.stderr))
    return result

def docker_calls():
    return docker_log.read_text().splitlines()

def started():
    return [c for c in docker_calls() if c.startswith("compose ") and " up " in " %s " % c]

r1 = make_release("r1", "1001")
r2 = make_release("r2", "1002")
r3 = make_release("r3", "1003")
r4 = make_release("r4", "1004", db_image=True)

# --- launch: a signed release runs as compose project grace-demo on a loopback port.
result = run("launch", "--port", "18080", str(r1))
assert "url\thttp://127.0.0.1:18080/" in result.stdout, result.stdout
assert "verified\tdemo\tbuild 1001" in result.stderr, result.stderr
home = tmp / "launch" / "demo"
assert os.readlink(home / "current") == "releases/1001"
stack = (home / "current" / "grace-stack.yml").read_text()
assert '"127.0.0.1:18080:8080"' in stack and "container_name: grace-demo-core" in stack and "pgdata:" in stack
assert "image: grace-demo-db:1001" in stack
assert (home / "current" / "bundle" / "grace" / "demo" / "ui" / "page.html").is_file()
assert any(c.startswith("compose -p grace-demo ") and "up -d" in c for c in docker_calls()), docker_calls()
assert "tag unified:latest grace-demo-core:1001" in docker_calls()
assert any(c.startswith("compose -p grace-demo ") and " build db" in c for c in docker_calls()), docker_calls()

# A bundled database image is tagged separately and means launch never builds or pulls it.
db_home = tmp / "db-launch"
result = run("launch", str(r4), GRACE_LAUNCH_HOME=str(db_home), DOCKER_DB_IMAGE_AVAILABLE="1")
assert "tag unified-db:latest grace-demo-db:1004" in docker_calls(), docker_calls()
assert any(c == "load -q -i " + str(db_home / "demo" / "releases" / "1004" / "bundle" / "images" / "db.tar.gz") for c in docker_calls()), docker_calls()
assert not any(c.startswith("compose -p grace-demo ") and " build db" in c for c in docker_calls()), docker_calls()
assert os.readlink(db_home / "demo" / "current") == "releases/1004"
assert "image: grace-demo-db:1004" in (db_home / "demo" / "current" / "grace-stack.yml").read_text()

# The same port is kept on the next launch; a new build replaces the running one and the old one is kept.
result = run("launch", str(r2))
assert "url\thttp://127.0.0.1:18080/" in result.stdout
assert os.readlink(home / "current") == "releases/1002" and os.readlink(home / "previous") == "releases/1001"

# --- refusals: nothing is started.
def refused(release, message):
    result = run("launch", str(release), ok=False)
    assert message in result.stderr, result.stderr
    assert not started(), docker_calls()

tampered = tmp / "tampered"
shutil.copytree(r1, tampered)
with open(tampered / "demo.tar.gz", "ab") as f:
    f.write(b"\0")
refused(tampered, "signature verification failed")
refused(make_release("intruder-release", "1009", key="intruder"), "signature verification failed")
unsigned = tmp / "unsigned"
shutil.copytree(r1, unsigned)
(unsigned / "demo.tar.gz.sig").unlink()
refused(unsigned, "has no signature")
refused(make_release("manifest", "1010", tamper=True), "BUNDLE.json does not verify")
refused(make_release("src", "1011", src_spec="package contract // other\n"), "not the one that was signed")
nosrc = tmp / "nosrc"
shutil.copytree(r1, nosrc)
(nosrc / "demo-src.tar.gz").unlink()
refused(nosrc, "demo-src.tar.gz")
assert os.readlink(home / "current") == "releases/1002"
assert not list((tmp / "launch").glob(".incoming.*"))

# --- an OCI image carries the release in /release.
result = run("launch", "ghcr.io/buckysoapxyz/demo:pr-7", DOCKER_IMAGE_DIR=str(r3))
assert "pull -q ghcr.io/buckysoapxyz/demo:pr-7" in docker_calls() and "cp cid-test:/release/. " in "\n".join(docker_calls())
assert os.readlink(home / "current") == "releases/1003"
run("launch", "ghcr.io/buckysoapxyz/demo:pr-8", ok=False, DOCKER_IMAGE_DIR=str(tampered))

# --- launch --down stops the project and keeps the data.
result = run("launch", "--down", "demo")
assert any(c.startswith("compose -p grace-demo ") and c.endswith("down --remove-orphans") for c in docker_calls())
assert "grace-demo_pgdata" in result.stdout

# --- without `docker compose` (no ~/.docker plugin registration) the Compose plugin binary is run directly.
plugin_home = tmp / "plugin-home"
(plugin_home / ".docker" / "cli-plugins").mkdir(parents=True)
plugin = plugin_home / ".docker" / "cli-plugins" / "docker-compose"
plugin.write_text("""#!/usr/bin/env bash
printf 'plugin %s\\n' "$*" >> "$DOCKER_LOG"
case " $* " in
  *" logs "*) echo 'Starting HTTP server' ;;
  *" ps "*) echo running-id ;;
esac
exit 0
""")
plugin.chmod(0o755)
result = run("launch", str(r1), HOME=str(plugin_home), DOCKER_NO_COMPOSE="1")
assert "url\thttp://127.0.0.1:18080/" in result.stdout, result.stdout + result.stderr
assert any(c.startswith("plugin -p grace-demo ") and "up -d" in c for c in docker_calls()), docker_calls()
run("launch", "--down", "demo", HOME=str(plugin_home), DOCKER_NO_COMPOSE="1")
assert any(c.startswith("plugin -p grace-demo ") and c.endswith("down --remove-orphans") for c in docker_calls())

# --- update from a directory: stage, switch, keep previous, roll back.
host = tmp / "host"
result = run("update", "demo", "--from", str(r1), "--host-dir", str(host), "--port", "18081")
assert "update\tdemo\tbuild 1001" in result.stdout and "url\thttp://127.0.0.1:18081/" in result.stdout, result.stdout
result = run("update", "demo", "--from", str(r1), "--host-dir", str(host))
assert "up to date" in result.stdout and not started()
run("update", "demo", "--from", str(r2), "--host-dir", str(host))
assert os.readlink(host / "demo" / "current") == "releases/1002"
assert os.readlink(host / "demo" / "previous") == "releases/1001"
assert "18081" in (host / "demo" / "current" / "grace-stack.yml").read_text()
result = run("update", "demo", "--rollback", "--host-dir", str(host))
assert "rollback\tdemo\tbuild 1001 (was 1002)" in result.stdout, result.stdout
assert os.readlink(host / "demo" / "current") == "releases/1001"
assert os.readlink(host / "demo" / "previous") == "releases/1002"

# A release that does not start is rolled back to the running one.
result = run("update", "demo", "--from", str(r3), "--host-dir", str(host), ok=False, DOCKER_FAIL_UP_ID="1003")
assert "did not start" in result.stderr and "rolling back to 1001" in result.stderr, result.stderr
assert os.readlink(host / "demo" / "current") == "releases/1001"
assert any("/releases/1001/" in c and " up " in " %s " % c for c in docker_calls())

# Refusals: another domain's release, a tampered one, a host folder that grace deploy owns.
result = run("update", "other", "--from", str(r1), "--host-dir", str(host), ok=False)
assert "it is for demo, not other" in result.stderr, result.stderr
run("update", "demo", "--from", str(tampered), "--host-dir", str(host), ok=False)
assert os.readlink(host / "demo" / "current") == "releases/1001"
(host / "deployed").mkdir()
(host / "deployed" / "docker-compose.yml").write_text("services: {}\n")
result = run("update", "deployed", "--from", str(r1), "--host-dir", str(host), ok=False)
assert "a stack grace update does not manage" in result.stderr

# Edge mode: container names a reverse proxy on the shared network can reach, no published port.
edge_host = tmp / "edge-host"
result = run("update", "demo", "--from", str(r1), "--host-dir", str(edge_host), "--edge", "buckysoap_edge")
stack = (edge_host / "demo" / "current" / "grace-stack.yml").read_text()
assert "container_name: demo-core" in stack and "ports: !reset []" in stack and "external: true" in stack
assert "  app_net: !reset {}" in stack, stack
assert "on network buckysoap_edge" in result.stdout

# --- update from release metadata over HTTP (the GitHub Releases API shape), and the stub build service for build.
served = {}
stream = {}

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def answer(self, status, body):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        served.setdefault(self.path, 0)
        served[self.path] += 1
        base = "http://127.0.0.1:%d" % self.server.server_port
        if self.path == "/repos/example/demo/releases/latest":
            assets = [{"name": p.name, "browser_download_url": "%s/assets/%s" % (base, p.name)} for p in sorted(r2.iterdir())]
            return self.answer(200, json.dumps({"tag_name": "v1.0.2", "assets": assets}).encode())
        if self.path.startswith("/assets/"):
            return self.answer(200, (r2 / self.path[len("/assets/"):]).read_bytes())
        if self.path == "/ping":
            return self.answer(200, b"ok")
        self.answer(404, b"not found")

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.answer(200, stream["body"])

server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = "http://127.0.0.1:%d" % server.server_port
api_host = tmp / "api-host"
latest = base + "/repos/example/demo/releases/latest"
result = run("update", "demo", "--from", latest, "--host-dir", str(api_host))
assert "update\tdemo\tbuild 1002" in result.stdout, result.stdout + result.stderr
assert (api_host / "demo" / "current" / "TAG").read_text().strip() == "v1.0.2"
downloads = sum(n for p, n in served.items() if p.startswith("/assets/"))
result = run("update", "demo", "--from", latest, "--host-dir", str(api_host))
assert "up to date (v1.0.2)" in result.stdout, result.stdout
assert sum(n for p, n in served.items() if p.startswith("/assets/")) == downloads

# GitHub provenance: checked with gh when a repo is known; a failed attestation refuses the release.
gh_host = tmp / "gh-host"
run("update", "demo", "--from", str(r1), "--host-dir", str(gh_host), "--attest-repo", "example/demo", "--require-attestation")
assert "attestation verify" in gh_log.read_text() and "--repo example/demo" in gh_log.read_text()
assert "--signer-workflow BuckysoapXYZ/grace/.github/workflows/build.yml" in gh_log.read_text(), gh_log.read_text()
result = run("update", "demo", "--from", str(r2), "--host-dir", str(gh_host), "--attest-repo", "example/demo", ok=False, GH_ATTEST_OK="0")
assert "no valid GitHub build provenance" in result.stderr, result.stderr
assert os.readlink(gh_host / "demo" / "current") == "releases/1001"
result = run("update", "demo", "--from", str(r2), "--host-dir", str(gh_host), "--require-attestation", ok=False)
assert "--attest-repo" in result.stderr

# --- grace build: the build stream becomes a release folder that grace launch accepts.
domains = tmp / "domains"
for d in ("contract", "ui", "data"):
    (domains / "demo" / d).mkdir(parents=True)
(domains / "demo" / "contract" / "spec.go").write_text(SPEC)
(domains / "demo" / "ui" / "page.html").write_text("<p>demo</p>\n")
(domains / "demo" / "data" / "films.tsv").write_text("id\ttitle\n")
bundle = tgz(bundle_files("2001"))
(tmp / "built.tar.gz").write_bytes(bundle)
sign(tmp / "built.tar.gz")
import base64
sig = base64.b64encode((tmp / "built.tar.gz.sig").read_bytes())
stream["body"] = b"PHASE: generate\nPHASE: compile\n@@@BUNDLE_SIGNATURE@@@ " + sig + b"\n@@@BUNDLE_START@@@\n" + bundle
built = tmp / "built"
result = run("build", "--out", str(built), "demo", GRACE_DOMAINS=str(domains), GRACE_BUILD_URL=base + "/build")
assert "release\tdemo\tbuild 2001" in result.stdout, result.stdout + result.stderr
assert (built / "demo.tar.gz").read_bytes() == bundle
assert sorted(p.name for p in built.iterdir()) == ["compose.yml", "demo-src.tar.gz", "demo.tar.gz", "demo.tar.gz.sig"]
assert "name: grace-demo" in (built / "compose.yml").read_text()
run("launch", str(built))
assert os.readlink(home / "current") == "releases/2001"
# A prefix before the marker names is read the same way.
stream["body"] = b"PHASE: compile\n@@@X1_BUNDLE_SIGNATURE@@@ " + sig + b"\n@@@X1_BUNDLE_START@@@\n" + bundle
result = run("build", "--out", str(tmp / "prefixed"), "demo", GRACE_DOMAINS=str(domains), GRACE_BUILD_URL=base + "/build")
assert (tmp / "prefixed" / "demo.tar.gz").read_bytes() == bundle, result.stderr
stream["body"] = b"PHASE: generate\n@@@BUNDLE_START@@@\n" + bundle
result = run("build", "--out", str(tmp / "unsigned-build"), "demo", ok=False, GRACE_DOMAINS=str(domains), GRACE_BUILD_URL=base + "/build")
assert "unsigned" in result.stderr, result.stderr
for marker in (b"---BUILD_FAILED---", b"---X1_BUILD_FAILED---"):
    stream["body"] = b"PHASE: compile\nspec.go:1: boom\n" + marker + b"\n"
    out = tmp / ("failed-build-" + marker.decode().strip("-"))
    result = run("build", "--out", str(out), "demo", ok=False, GRACE_DOMAINS=str(domains), GRACE_BUILD_URL=base + "/build")
    assert "build failed" in result.stderr and "boom" in result.stderr and "BUILD_FAILED" not in result.stderr, result.stderr
server.shutdown()
print("ok: launch")
PY
