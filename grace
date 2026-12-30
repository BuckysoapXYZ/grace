#!/usr/bin/env bash
# grace: the command line of grace contracts. Check, lint and build a domain's contract, launch and update signed
# releases, check its HTML templates, and ask a model for a change (docs/ and man/man1/grace.1).
set -euo pipefail

# The folder of the grace script itself, following symlinks (the setup action and ~/bin link to it), so the domains
# next to grace/ are found.
_grace_self="$0"
while [[ -L "$_grace_self" ]]; do
  _grace_link="$(readlink "$_grace_self")"
  case "$_grace_link" in
    /*) _grace_self="$_grace_link" ;;
    *) _grace_self="$(dirname "$_grace_self")/$_grace_link" ;;
  esac
done
GRACE="$(cd "$(dirname "$_grace_self")" && pwd)"
unset _grace_self _grace_link
# Site-specific commands: grace loads ops/operator.sh from its own folder when it is there (the public grace
# has none), before its settings below, so the add-on can set their defaults.
if [[ -f "$GRACE/ops/operator.sh" ]]; then
  # shellcheck source=/dev/null
  . "$GRACE/ops/operator.sh"
fi
OLLAMA="${OLLAMA_HOST:-localhost:11434}"
MODEL="${OLLAMA_MODEL:-lfm2:24b-a2b}"
# The build service that checks, lints and builds a contract.
BUILD_URL="${GRACE_BUILD_URL:-https://buckysoap.xyz/build}"
# The build token, first found wins: GRACE_TOKEN or BUCKYSOAP_TOKEN in the environment, then the file
# GRACE_TOKEN_FILE, then ~/.config/grace/token. A token file must have mode 600 (or 400); one that others can read
# is ignored with a warning. Without a token the build service is called anonymously, which only lint accepts.
GRACE_CONFIG_DIR="${GRACE_CONFIG_DIR:-$HOME/.config/grace}"
_mode() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null
}

_load_token() {
  local file mode
  if [[ -n "${GRACE_TOKEN:-}" ]]; then export GRACE_TOKEN; return 0; fi
  if [[ -n "${BUCKYSOAP_TOKEN:-}" ]]; then GRACE_TOKEN="$BUCKYSOAP_TOKEN"; export GRACE_TOKEN; return 0; fi
  if [[ -n "${GRACE_TOKEN_FILE:-}" && ! -e "$GRACE_TOKEN_FILE" ]]; then
    printf 'grace: warning: GRACE_TOKEN_FILE %s does not exist\n' "$GRACE_TOKEN_FILE" >&2
  fi
  for file in ${GRACE_TOKEN_FILE:+"$GRACE_TOKEN_FILE"} "$GRACE_CONFIG_DIR/token"; do
    if [[ -L "$file" ]]; then printf 'grace: warning: ignoring %s: it is a symlink\n' "$file" >&2; continue; fi
    [[ -f "$file" ]] || continue
    mode="$(_mode "$file")"
    case "$mode" in
      600|400) ;;
      *) printf 'grace: warning: ignoring %s: it has mode %s, it must be 600 (chmod 600 %s)\n' "$file" "$mode" "$file" >&2; continue ;;
    esac
    GRACE_TOKEN="$(tr -d '[:space:]' < "$file")"
    if [[ -n "$GRACE_TOKEN" ]]; then export GRACE_TOKEN; return 0; fi
    unset GRACE_TOKEN
  done
  return 0
}
_load_token

usage() {
  cat <<'EOF'
usage: grace <command> [arguments]

commands:
  projects
  files <project>
  check [--accept-scope] [--offline] <project>
  lint [--accept-scope] <project>
  build [--accept-scope] [--out <dir>] [--arch amd64|arm64] <project>
  launch [--port <port>] <image|release-dir|release-url>
  launch --down <domain>
  update <domain> [--from <release-url|dir>] [--host-dir <dir>] [--port <port>] [--edge <network>]
         [--attest-repo <owner/repo>] [--require-attestation]
  update <domain> --rollback [--host-dir <dir>]
  reforge <project|all> ...
  agents <project|all> ...
  graph <project>
  ui --check [--static] [--page <Page>] [--dir <ui-dir>] <domain>
  prompt <project> [--ui <template|Page>] [--offline] [--accept-scope] [--yes] <description>
  man
  help

environment:
  GRACE_BUILD_URL the build service (default https://buckysoap.xyz/build)
  GRACE_TOKEN, BUCKYSOAP_TOKEN
                  the build token (GRACE_TOKEN wins); lint works without one
  GRACE_TOKEN_FILE
                  file read for the token when neither variable is set, mode 600; then
                  ~/.config/grace/token
  GRACE_CONFIG_DIR
                  folder of the token file (default ~/.config/grace)
  GRACE_ACCEPT_SCOPE=1 accepts the contract's non-local scopes (as --accept-scope)
  GRACE_ALLOWED_SIGNERS
                  public keys a release must be signed by (default grace/keys/release.allowed_signers)
  GRACE_LAUNCH_HOME
                  where grace launch keeps releases (default ~/.local/share/grace/launch)
  GRACE_ORG       GitHub owner of the domain repos for grace update (default BuckysoapXYZ)
  GRACE_START_TIMEOUT
                  seconds launch/update wait for a domain to serve (default 600)
  GRACE_BUSY_WAIT seconds grace build waits while the build service is busy (default 1800)
  GRACE_DOMAINS   folders that hold the domains, colon-separated (default: the folder holding grace/)
  TARGET_ARCH     CPU grace build targets when --arch is not given: amd64 or arm64
  GRACE_AI        prompt provider (ollama, anthropic, gemini, xai, openai; default ollama)
  GRACE_AI_OFFLINE=1 restricts prompts to local or private endpoints
  GRACE_AI_ROUNDS maximum prompt/check rounds (default 3)
  OLLAMA_HOST     local model endpoint (default localhost:11434; OLLAMA_PORT when no port)
  GRACE_AI_NUM_CTX, GRACE_AI_TIMEOUT
                  Ollama context tokens (default 65536); seconds per answer (default 900)
  OLLAMA_MODEL    local model name (default lfm2:24b-a2b)
  ANTHROPIC_API_KEY, GEMINI_API_KEY, XAI_API_KEY, OPENAI_API_KEY
                  provider credentials; ~/.grace-ai.env must have mode 600
EOF
  if declare -F _ops_usage >/dev/null; then _ops_usage; fi
}

_error() {
  printf 'grace: %s\n' "$*" >&2
}

_fail() {
  _error "$*"
  exit 1
}

_usage_error() {
  _error "$*"
  usage >&2
  exit 2
}

_need() {
  local name
  for name in "$@"; do
    command -v "$name" >/dev/null 2>&1 || _fail "required command not found: $name"
  done
}

# _compose <args>: `docker compose <args>`. Docker Desktop registers the Compose plugin through ~/.docker, so a fresh
# account (or HOME) may lack it; then the plugin binary is run directly from its standard install locations.
_compose() {
  local candidate
  if [[ -z "${GRACE_COMPOSE_BIN+set}" ]]; then
    GRACE_COMPOSE_BIN=""
    if ! docker compose version >/dev/null 2>&1; then
      for candidate in "$HOME/.docker/cli-plugins/docker-compose" \
        /Applications/Docker.app/Contents/Resources/cli-plugins/docker-compose \
        /usr/local/lib/docker/cli-plugins/docker-compose /usr/local/libexec/docker/cli-plugins/docker-compose \
        /usr/lib/docker/cli-plugins/docker-compose /usr/libexec/docker/cli-plugins/docker-compose \
        "$(command -v docker-compose 2>/dev/null || true)"; do
        if [[ -n "$candidate" && -x "$candidate" ]] && "$candidate" version >/dev/null 2>&1; then
          GRACE_COMPOSE_BIN="$candidate"
          break
        fi
      done
      [[ -n "$GRACE_COMPOSE_BIN" ]] ||
        _fail 'Docker Compose is missing: update Docker Desktop, or install the docker-compose-plugin package'
    fi
  fi
  if [[ -n "$GRACE_COMPOSE_BIN" ]]; then "$GRACE_COMPOSE_BIN" "$@"; else docker compose "$@"; fi
}

# Domains are found by location: a domain is a sibling folder of grace/ with contract/spec.go. GRACE_DOMAINS
# overrides the folders searched (colon-separated). grace/ itself is never a domain.
_domain_roots() {
  local roots root
  if [[ -n "${GRACE_DOMAINS:-}" ]]; then
    IFS=: read -r -a roots <<< "$GRACE_DOMAINS"
    for root in "${roots[@]}"; do
      [[ -n "$root" ]] && printf '%s\n' "${root%/}"
    done
  else
    dirname "$GRACE"
  fi
}

_project_dir() {
  local project="$1" root
  [[ -n "$project" && "$project" != */* ]] || return 1
  while IFS= read -r root; do
    [[ "$root/$project" != "$GRACE" && -f "$root/$project/contract/spec.go" ]] || continue
    printf '%s\n' "$root/$project"
    return 0
  done < <(_domain_roots)
  return 1
}

_projects() {
  local root spec dir
  while IFS= read -r root; do
    for spec in "$root"/*/contract/spec.go; do
      dir="$(dirname "$(dirname "$spec")")"
      [[ -f "$spec" && "$dir" != "$GRACE" ]] && basename "$dir"
    done
  done < <(_domain_roots)
}

_project_spec() {
  local project="$1" dir
  dir="$(_project_dir "$project")" || return 1
  printf '%s\n' "$dir/contract/spec.go"
}

_project_files() {
  # This is the one inventory used by `files`, `check` and `build`: every file under contract/ (the spec, the
  # optional workflow, and whatever else the contract grows). A project ships no Go of its own outside it;
  # every calculation is an expression in the contract.
  local project="$1" project_dir
  project_dir="$(_project_dir "$project")" || return 1
  (cd "$project_dir" && find contract -type f | LC_ALL=C sort)
}

_no_client_go() {
  # _no_client_go <project-dir>: fail when the project holds Go beyond its contract.
  local project_dir="$1" extra
  extra="$(cd "$project_dir" && find . -name '*.go' ! -path './contract/*' | LC_ALL=C sort | head -3)"
  [[ -z "$extra" ]] || _fail "client Go is not supported; remove it from $project_dir: $(printf '%s' "$extra" | tr '\n' ' ')"
}

# The archetype: grace/archetype/ is the only source of the frame. A domain carries stamped
# copies of the archetype's files and archetype.lock, which records the archetype version (the contract version),
# the archetype's hash, a sha256 per stamped file, and the frame files that have not converged yet (pending).
_archetype_version() {
  sed -n 's|^//[[:space:]]*v\([0-9][0-9]*\) .*|\1|p' "$GRACE/contract/spec.go" | sort -n | tail -1 | sed 's/^/v/'
}

_archetype_files() {
  (cd "$GRACE/archetype" && find . -type f | sed 's|^\./||' | LC_ALL=C sort)
}

_archetype_hash() {
  local f
  _archetype_files | while IFS= read -r f; do
    printf '%s  %s\n' "$(_sha "$GRACE/archetype/$f")" "$f"
  done | shasum -a 256 | cut -d' ' -f1
}

_sha() {
  shasum -a 256 < "$1" | cut -d' ' -f1
}

# _frame_files <domain-dir>: the archetype-owned files the domain holds: the layout, header, sidebar, breadcrumb
# and home, and every template under list/, view/, create/ or edit/ whose name is a pattern ({{ ... }}).
_frame_files() {
  local dir="$1" name
  (
    cd "$dir" || exit 0
    for name in layout header sidebar breadcrumb home; do
      [[ -e "ui/shared/gohtml.$name.xyz" || -L "ui/shared/gohtml.$name.xyz" ]] && printf '%s\n' "ui/shared/gohtml.$name.xyz"
    done
    for name in list view create edit; do
      [[ -d "ui/shared/$name" ]] && find "ui/shared/$name" -maxdepth 1 -name '*{{*'
    done
    true
  ) | LC_ALL=C sort
}

# _reforge <domain-dir>: restamp the archetype's files the domain holds and rewrite its archetype.lock. Every
# other frame file of the domain is listed as pending.
_reforge() {
  local dir="$1" f lock
  lock="$dir/archetype.lock"
  {
    printf '# archetype.lock: written by grace reforge, do not edit\n'
    printf 'version\t%s\n' "$(_archetype_version)"
    printf 'archetype\t%s\n' "$(_archetype_hash)"
    while IFS= read -r f; do
      if [[ -f "$GRACE/archetype/$f" ]]; then
        rm -f "$dir/$f"
        cp "$GRACE/archetype/$f" "$dir/$f"
        printf 'stamped\t%s\t%s\n' "$(_sha "$dir/$f")" "$f"
      else
        printf 'pending\t%s\n' "$f"
      fi
    done < <(_frame_files "$dir")
  } > "$lock.tmp" && mv "$lock.tmp" "$lock"
  printf 'reforge\t%s\t%s\n' "$(basename "$dir")" "$(_archetype_version)"
  _agents "$dir"
}

# _agents <domain-dir>: write the domain's AGENTS.md (docs/agents.md), the rules any AI tool needs to restyle it,
# and CLAUDE.md, which points Claude Code at it. Run by grace agents and grace reforge.
_agents() {
  local dir="$1"
  if [[ ! -d "$dir/ui" || ! -f "$dir/contract/workflow.go" ]]; then
    printf 'agents\t%s\tskip: no ui/ or no contract/workflow.go\n' "$(basename "$dir")"
    return 0
  fi
  _need python3
  python3 "$GRACE/lib/agents.py" "$dir" > "$dir/AGENTS.md.tmp" || { rm -f "$dir/AGENTS.md.tmp"; _fail "could not write $dir/AGENTS.md"; }
  mv "$dir/AGENTS.md.tmp" "$dir/AGENTS.md"
  rm -f "$dir/CLAUDE.md"
  printf '@AGENTS.md\n' > "$dir/CLAUDE.md"
  printf 'agents\t%s\tAGENTS.md\n' "$(basename "$dir")"
}

# _archetype_check <domain-dir>: fail when a stamped file differs from its hash, an archetype-owned file is
# neither stamped nor pending, or the lock is older than the archetype. Pending files and archetype files the
# domain doesn't hold yet are reported without failing.
_archetype_check() {
  local dir="$1" name lock kind a b f bad=0 stamped=0 pending=0
  name="$(basename "$dir")"
  lock="$dir/archetype.lock"
  if [[ ! -f "$lock" ]]; then
    printf 'archetype\t%s\tno archetype.lock (run grace reforge %s)\n' "$name" "$name"
    return 0
  fi
  local version hash listed=""
  version="$(awk -F'\t' '$1 == "version" {print $2}' "$lock")"
  hash="$(awk -F'\t' '$1 == "archetype" {print $2}' "$lock")"
  if [[ "$version" != "$(_archetype_version)" || "$hash" != "$(_archetype_hash)" ]]; then
    _error "$name: archetype.lock is older than the archetype ($version); run grace reforge $name"
    bad=1
  fi
  while IFS=$'\t' read -r kind a b; do
    case "$kind" in
      stamped)
        stamped=$((stamped + 1))
        listed="$listed"$'\n'"$b"
        if [[ -L "$dir/$b" || ! -f "$dir/$b" || "$(_sha "$dir/$b")" != "$a" ]]; then
          _error "$name: $b differs from the archetype; frame files change by a reforge (grace reforge $name)"
          bad=1
        fi
        ;;
      pending)
        pending=$((pending + 1))
        listed="$listed"$'\n'"$a"
        printf 'archetype\t%s\tpending %s\n' "$name" "$a"
        ;;
    esac
  done < <(grep -v '^#' "$lock")
  while IFS= read -r f; do
    grep -qxF -- "$f" <<< "$listed" && continue
    _error "$name: $f is an archetype-owned file the archetype doesn't have"
    bad=1
  done < <(_frame_files "$dir")
  while IFS= read -r f; do
    [[ -e "$dir/$f" ]] || printf 'archetype\t%s\tabsent %s\n' "$name" "$f"
  done < <(_archetype_files)
  [[ "$bad" -eq 0 ]] || return 1
  printf 'archetype\t%s\tok\t%s, %d stamped, %d pending\n' "$name" "$version" "$stamped" "$pending"
}

_build_ping() {
  curl -sf -m 5 "${BUILD_URL%/build}/ping" >/dev/null
}

# _build_curl: curl with the build token. The header is read from a pipe, so the token never shows up in
# the process list.
_build_curl() {
  if [[ -n "${GRACE_TOKEN:-}" ]]; then
    curl -H @<(printf 'Authorization: Bearer %s\n' "$GRACE_TOKEN") "$@"
  else
    curl "$@"
  fi
}

# _build_refused <http-code> <headers-file>: explain an access refusal and exit; return if it was none.
_build_refused() {
  local code="$1" headers="$2" wait
  case "$code" in
    401)
      if [[ -n "${GRACE_TOKEN:-}" ]]; then
        _fail 'the build service rejected the token (HTTP 401): it is unknown or revoked'
      fi
      _fail 'the build service requires a token (HTTP 401): set GRACE_TOKEN'
      ;;
    403) _fail 'the build service refused the request for this token (HTTP 403)' ;;
    429)
      wait="$(tr -d '\r' < "$headers" 2>/dev/null | awk 'tolower($1) == "retry-after:" {print $2; exit}')"
      _fail "the build service's rate limit was reached (HTTP 429); retry in ${wait:-a few} seconds"
      ;;
  esac
}

# --- Releases: grace build, launch and update (docs/release.md) ---------------------------------------------------
# A release is one flat folder: the assets of a GitHub Release, a local directory, or /release inside an OCI image.
#   <domain>.tar.gz        the bundle, byte for byte as the build service sent it
#   <domain>.tar.gz.sig    its SSH signature (ssh-keygen -Y sign), by a key in keys/release.allowed_signers
#   <domain>-src.tar.gz    the domain's contract/, ui/ and data/; its contract must be the one BUNDLE.json names
#   compose.yml            the compose override a release runs with (informational: grace writes its own)
#   sbom.spdx.json         the SBOM (Syft); the release workflow attests it next to the build provenance
# Nothing is started before the signature, every hash in BUNDLE.json and the domain files verify. Unsigned
# releases are always refused.
REL_INCOMING=""

_allowed_signers() {
  printf '%s\n' "${GRACE_ALLOWED_SIGNERS:-$GRACE/keys/release.allowed_signers}"
}

# _signature_ok <file> <signature> <allowed-signers> <log>: whether one of the allowed signers signed <file>. Each
# line of the allowed signers file names its principal and, in namespaces="...", the namespace it signs in; both
# come from there, so a key rotation is a change to that file only.
_signature_ok() {
  local file="$1" sig="$2" signers="$3" log="$4" principal options namespace
  while read -r principal options _; do
    [[ -n "$principal" && "$principal" != \#* ]] || continue
    namespace="$(sed -n 's/.*namespaces="\([^",]*\)".*/\1/p' <<< "$options")"
    [[ -n "$namespace" ]] || continue
    ssh-keygen -Y verify -f "$signers" -I "$principal" -n "$namespace" -s "$sig" < "$file" > "$log" 2>&1 && return 0
  done < "$signers"
  return 1
}

_sha256_check() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 -c --quiet "$1"; else sha256sum -c --quiet "$1"; fi
}

# _tar_safe <archive>: refuse absolute member names and members that climb out with `..`.
_tar_safe() {
  local list
  list="$(tar -tzf "$1" 2>/dev/null)" || return 1
  ! grep -qE '(^/|(^|/)\.\.(/|$))' <<< "$list"
}

# _download <url> <file>: fetch over http(s) only, following redirects (GitHub asset URLs redirect).
_download() {
  curl -fsSL --proto '=https,http' --proto-redir '=https,http' --retry 2 -o "$2" "$1"
}

# _release_api_url <source>: the GitHub Releases API URL for a release page URL; other URLs are kept.
_release_api_url() {
  local src="$1" path
  case "$src" in
    https://github.com/*/*/releases/latest)
      path="${src#https://github.com/}"
      printf 'https://api.github.com/repos/%s/releases/latest\n' "${path%/releases/latest}" ;;
    https://github.com/*/*/releases/tag/*)
      path="${src#https://github.com/}"
      printf 'https://api.github.com/repos/%s/releases/tags/%s\n' "${path%%/releases/tag/*}" "${src##*/releases/tag/}" ;;
    *) printf '%s\n' "$src" ;;
  esac
}

# _release_repo <source>: owner/repo of a GitHub release source, empty when it is none.
_release_repo() {
  local api
  api="$(_release_api_url "$1")"
  case "$api" in
    https://api.github.com/repos/*/*/releases/*)
      api="${api#https://api.github.com/repos/}"
      printf '%s\n' "${api%%/releases/*}" ;;
  esac
}

# _release_meta <url> <file>: fetch GitHub Releases API JSON ({"tag_name", "assets": [{name, browser_download_url}]}).
_release_meta() {
  local url="$1" out="$2"
  if [[ "$url" == https://api.github.com/* && -n "${GH_TOKEN:-${GITHUB_TOKEN:-}}" ]]; then
    curl -fsSL --proto '=https' -H 'Accept: application/vnd.github+json' \
      -H @<(printf 'Authorization: Bearer %s\n' "${GH_TOKEN:-${GITHUB_TOKEN:-}}") -o "$out" "$url"
  else
    curl -fsSL --proto '=https,http' -H 'Accept: application/vnd.github+json' -o "$out" "$url"
  fi
}

# _release_tag <meta-json>: the release's tag_name.
_release_tag() {
  python3 -c 'import json, sys; print(json.load(open(sys.argv[1])).get("tag_name") or "")' "$1"
}

# _release_fetch <source> <dest>: put a release's assets into <dest>. The source is a directory, a release metadata
# URL (GitHub Releases API, or a github.com release page), a direct <domain>.tar.gz URL, or an OCI image reference.
_release_fetch() {
  local src="$1" dest="$2" f name url base cid
  mkdir -p "$dest"
  if [[ "$src" == file://* ]]; then src="${src#file://}"; fi
  if [[ -d "$src" ]]; then
    for f in "$src"/*; do
      [[ -f "$f" && ! -L "$f" ]] && cp "$f" "$dest/"
    done
    return 0
  fi
  case "$src" in
    http://*.tar.gz|https://*.tar.gz)
      base="${src%/*}" name="${src##*/}"
      [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.tar\.gz$ ]] || _fail "unsupported release asset name: $name"
      _download "$src" "$dest/$name" || _fail "could not download $src"
      _download "$src.sig" "$dest/$name.sig" || _fail "refusing $name: no signature at $src.sig"
      _download "$base/${name%.tar.gz}-src.tar.gz" "$dest/${name%.tar.gz}-src.tar.gz" 2>/dev/null || rm -f "$dest/${name%.tar.gz}-src.tar.gz"
      for f in compose.yml sbom.spdx.json; do
        _download "$base/$f" "$dest/$f" 2>/dev/null || rm -f "$dest/$f"
      done
      ;;
    http://*|https://*)
      _need python3
      _release_meta "$(_release_api_url "$src")" "$dest/.release.json" || _fail "could not read release metadata from $src"
      while IFS=$'\t' read -r name url; do
        [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || _fail "unsupported release asset name: $name"
        _download "$url" "$dest/$name" || _fail "could not download release asset $name"
      done < <(python3 - "$dest/.release.json" <<'PY'
import json, re, sys
release = json.load(open(sys.argv[1]))
for asset in release.get("assets") or []:
    name, url = asset.get("name", ""), asset.get("browser_download_url", "")
    if re.search(r"(\.tar\.gz|\.tar\.gz\.sig|^compose\.yml|^sbom\.spdx\.json)$", name) and url:
        print("%s\t%s" % (name, url))
PY
      )
      ;;
    *)
      [[ "$src" =~ ^[a-z0-9][a-z0-9._/-]*(:[A-Za-z0-9._-]+)?(@sha256:[0-9a-f]{64})?$ ]] ||
        _fail "not a release directory, URL or image reference: $src"
      _need docker
      docker pull -q "$src" >/dev/null || _fail "could not pull $src"
      cid="$(docker create "$src")" || _fail "could not read $src"
      docker cp "$cid:/release/." "$dest/" >/dev/null || { docker rm "$cid" >/dev/null 2>&1; _fail "$src has no /release folder"; }
      docker rm "$cid" >/dev/null 2>&1 || true
      ;;
  esac
}

# _bundle_manifest_check <bundle-dir> <work-dir>: every file hash and the exact file set of BUNDLE.json.
_bundle_manifest_check() {
  local dir="$1" work="$2" manifest="$1/BUNDLE.json" entries parsed missing link target
  [[ -f "$manifest" ]] || { _error 'the bundle has no BUNDLE.json manifest'; return 1; }
  grep -q '^  "format": 1,$' "$manifest" || { _error 'BUNDLE.json has an unsupported format'; return 1; }
  sed -n 's/^    {"path": "\([^"]*\)", "sha256": "\([0-9a-f]\{64\}\)", "size": [0-9]*},\{0,1\}$/\2  \1/p' "$manifest" > "$work/bundle.sha256"
  sed -n 's/^    {"path": "\([^"]*\)", "link": "\([^"]*\)"},\{0,1\}$/\1	\2/p' "$manifest" > "$work/bundle.links"
  entries="$(grep -c '^    {"path": ' "$manifest" || true)"
  parsed=$(( $(wc -l < "$work/bundle.sha256") + $(wc -l < "$work/bundle.links") ))
  [[ "$entries" -gt 0 && "$entries" -eq "$parsed" ]] || { _error "BUNDLE.json lists entries this client can't read"; return 1; }
  if ! (cd "$dir" && _sha256_check "$work/bundle.sha256") > "$work/hash.log" 2>&1; then
    _error "file hashes do not match BUNDLE.json ($(grep -m 3 'FAILED' "$work/hash.log" | tr '\n' ' '))"
    return 1
  fi
  while IFS=$'\t' read -r link target; do
    [[ -L "$dir/$link" && "$(readlink "$dir/$link")" == "$target" ]] || { _error "symlink $link does not match BUNDLE.json"; return 1; }
  done < "$work/bundle.links"
  { cut -c67- "$work/bundle.sha256"; cut -f1 "$work/bundle.links"; } | LC_ALL=C sort > "$work/bundle.want"
  (cd "$dir" && find . \( -type f -o -type l \) ! -path ./BUNDLE.json | sed 's|^\./||' | LC_ALL=C sort) > "$work/bundle.have"
  missing="$(LC_ALL=C comm -3 "$work/bundle.want" "$work/bundle.have" | head -n 3 | tr -d '\t' | tr '\n' ' ')"
  [[ -z "$missing" ]] || { _error "the bundle's files differ from BUNDLE.json ($missing)"; return 1; }
  [[ -z "$(cd "$dir" && find . ! -type f ! -type l ! -type d | head -n 1)" ]] || { _error 'the bundle contains special files'; return 1; }
}

# _bundle_field <BUNDLE.json> <key>: a top-level string field of the manifest.
_bundle_field() {
  sed -n "s/^  \"$2\": \"\\([^\"]*\\)\",\$/\\1/p" "$1" | head -n 1
}

# _release_verify <release-dir> <work-dir>: verify the bundle's signature, extract it into
# <work-dir>/bundle, check BUNDLE.json and add the domain files. Sets REL_BUNDLE, REL_DOMAIN and REL_ID.
_release_verify() {
  local dir="$1" work="$2" bundles=() f signers name src want have
  for f in "$dir"/*.tar.gz; do
    [[ -f "$f" && "$f" != *-src.tar.gz ]] && bundles+=("$f")
  done
  [[ ${#bundles[@]} -eq 1 ]] || _fail "a release holds exactly one bundle (<domain>.tar.gz); found ${#bundles[@]} in $dir"
  REL_BUNDLE="${bundles[0]}"
  name="$(basename "$REL_BUNDLE")"
  _need ssh-keygen tar
  [[ -f "$REL_BUNDLE.sig" ]] || _fail "refusing $name: it has no signature ($name.sig)"
  signers="$(_allowed_signers)"
  [[ -f "$signers" ]] || _fail "no allowed signers file at $signers"
  grep -q '^-----BEGIN SSH SIGNATURE-----$' "$REL_BUNDLE.sig" || _fail "refusing $name: the signature is malformed"
  if ! _signature_ok "$REL_BUNDLE" "$REL_BUNDLE.sig" "$signers" "$work/verify.log"; then
    _fail "refusing $name: signature verification failed (the bundle was modified, or signed by a key not in $signers)"
  fi
  _tar_safe "$REL_BUNDLE" || _fail "refusing $name: it is not a readable tar.gz or has unsafe paths"
  mkdir -p "$work/bundle"
  tar -xzf "$REL_BUNDLE" -C "$work/bundle" || _fail "refusing $name: it is not a readable tar.gz"
  _bundle_manifest_check "$work/bundle" "$work" || _fail "refusing $name: BUNDLE.json does not verify"
  REL_DOMAIN="$(_bundle_field "$work/bundle/BUNDLE.json" project)"
  REL_ID="$(_bundle_field "$work/bundle/BUNDLE.json" build_id)"
  [[ "$REL_DOMAIN" =~ ^[a-z0-9][a-z0-9-]*$ ]] || _fail "refusing $name: BUNDLE.json names no valid project"
  [[ "$REL_ID" =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ ]] || _fail "refusing $name: BUNDLE.json has no build_id"
  # The domain's ui/ and data/ travel in <domain>-src.tar.gz unless the bundle carries them; its contract must be the
  # one that was signed (spec_sha256 and workflow_sha256 in BUNDLE.json).
  if [[ ! -d "$work/bundle/grace/$REL_DOMAIN/ui" ]]; then
    src="$dir/$REL_DOMAIN-src.tar.gz"
    [[ -f "$src" ]] || _fail "refusing the release: it has no $REL_DOMAIN-src.tar.gz (the domain's contract/, ui/ and data/)"
    _tar_safe "$src" || _fail "refusing $REL_DOMAIN-src.tar.gz: it is not a readable tar.gz or has unsafe paths"
    mkdir -p "$work/src"
    tar -xzf "$src" -C "$work/src" || _fail "refusing $REL_DOMAIN-src.tar.gz: it is not a readable tar.gz"
    [[ -z "$(find "$work/src" ! -type f ! -type d | head -n 1)" ]] || _fail "refusing $REL_DOMAIN-src.tar.gz: it holds links or special files"
    [[ -f "$work/src/contract/spec.go" && -d "$work/src/ui" ]] || _fail "refusing $REL_DOMAIN-src.tar.gz: it has no contract/spec.go or ui/"
    want="$(_bundle_field "$work/bundle/BUNDLE.json" spec_sha256)"
    have="$(_sha "$work/src/contract/spec.go")"
    [[ -n "$want" && "$want" == "$have" ]] || _fail "refusing $REL_DOMAIN-src.tar.gz: its contract/spec.go is not the one that was signed"
    want="$(_bundle_field "$work/bundle/BUNDLE.json" workflow_sha256)"
    if [[ -n "$want" ]]; then
      [[ -f "$work/src/contract/workflow.go" && "$(_sha "$work/src/contract/workflow.go")" == "$want" ]] ||
        _fail "refusing $REL_DOMAIN-src.tar.gz: its contract/workflow.go is not the one that was signed"
    fi
    mkdir -p "$work/bundle/grace/$REL_DOMAIN"
    for f in contract ui data; do
      [[ -d "$work/src/$f" ]] || continue
      rm -rf "${work:?}/bundle/grace/$REL_DOMAIN/$f"
      cp -R "$work/src/$f" "$work/bundle/grace/$REL_DOMAIN/$f"
    done
    rm -rf "$work/src"
  fi
  mkdir -p "$work/bundle/grace/$REL_DOMAIN/data" "$work/bundle/grace/contract/data"
  if [[ -d "$GRACE/contract/data" ]]; then cp -R "$GRACE/contract/data/." "$work/bundle/grace/contract/data/"; fi
  printf 'verified\t%s\tbuild %s, signature ok, %s files match BUNDLE.json\n' \
    "$REL_DOMAIN" "$REL_ID" "$(wc -l < "$work/bundle.want" | tr -d ' ')" >&2
}

# _compose_networks <docker-compose.yml>: the names under its top-level networks: key.
_compose_networks() {
  [[ -f "$1" ]] || return 0
  awk '/^[^ #]/ { top = ($0 ~ /^networks:/) } top && /^  [A-Za-z0-9_.-]+:/ { sub(/^  /, ""); sub(/:.*/, ""); print }' "$1"
}

# _stack_compose <domain> <build-id> <prefix> <port> <edge> [bundle-compose]: the override that runs a verified
# bundle's docker-compose.yml as its own compose project with its own Postgres: loopback port <port>, or no port
# and the external network <edge> (a shared one, such as a reverse proxy's) when <edge> is set. Networks the bundle
# declares besides default are reset: the stack joins only its own network and <edge>.
_stack_compose() {
  local d="$1" id="$2" prefix="$3" port="$4" edge="$5" bundle_compose="${6:-}" bind="${GRACE_LAUNCH_BIND:-127.0.0.1}" net
  printf '# Written by grace for %s build %s: docker compose -p grace-%s -f bundle/docker-compose.yml -f this file.\n' "$d" "$id" "$d"
  printf 'name: grace-%s\nservices:\n  db:\n    container_name: %s-db\n    image: grace-%s-db:%s\n' "$d" "$prefix" "$d" "$id"
  printf '    networks: !override [default]\n    volumes:\n      - pgdata:/var/lib/postgresql/data\n    restart: unless-stopped\n'
  printf '  unified:\n    container_name: %s-core\n    image: grace-%s-core:%s\n' "$prefix" "$d" "$id"
  if [[ -n "$edge" ]]; then
    printf '    ports: !reset []\n    networks: !override [default, %s]\n' "$edge"
  else
    printf '    ports: !override ["%s:%s:8080"]\n    networks: !override [default]\n' "$bind" "$port"
  fi
  printf '    restart: unless-stopped\n  caddy:\n    profiles: [gateway]\nnetworks:\n  default: {}\n'
  while IFS= read -r net; do
    [[ "$net" == default || "$net" == "$edge" ]] || printf '  %s: !reset {}\n' "$net"
  done < <(_compose_networks "$bundle_compose")
  [[ -z "$edge" ]] || printf '  %s:\n    name: %s\n    external: true\n' "$edge" "$edge"
  printf 'volumes:\n  pgdata: {}\n'
}

# _stack_images <release-dir> <domain> <build-id>: load the bundle's images and tag the core one
# grace-<domain>-core:<build-id>; tags the archive carries are put back where they were.
_stack_images() {
  local rel="$1" d="$2" id="$3" tar tag tags=() prev=() core="" db="" db_archive i
  for tar in "$rel"/bundle/images/*.tar.gz; do
    [[ -f "$tar" ]] || continue
    tags=() prev=() db_archive=0
    while IFS= read -r tag; do [[ -n "$tag" ]] && tags+=("$tag"); done < <(tar -xzOf "$tar" manifest.json 2>/dev/null |
      python3 -c 'import json, sys; [print(t) for m in json.load(sys.stdin) for t in (m.get("RepoTags") or [])]')
    for tag in ${tags[@]+"${tags[@]}"}; do [[ "$tag" == unified-db:* ]] && db_archive=1; done
    for tag in ${tags[@]+"${tags[@]}"}; do prev+=("$(docker image inspect -f '{{.Id}}' "$tag" 2>/dev/null || true)"); done
    docker load -q -i "$tar" >/dev/null || _fail "could not load $(basename "$tar")"
    for i in "${!tags[@]}"; do
      if [[ "$db_archive" -eq 1 && -z "$db" ]]; then
        docker tag "${tags[$i]}" "grace-$d-db:$id" || _fail "could not tag the $d database image"
        db="${tags[$i]}"
      elif [[ "$db_archive" -eq 0 && -z "$core" && ( "${tags[$i]}" == unified:* || ${#tags[@]} -eq 1 ) ]]; then
        docker tag "${tags[$i]}" "grace-$d-core:$id" || _fail "could not tag the $d image"
        core="${tags[$i]}"
      fi
      if [[ -n "${prev[$i]}" ]]; then
        docker tag "${prev[$i]}" "${tags[$i]}" >/dev/null 2>&1 || true
      else
        docker image rm "${tags[$i]}" >/dev/null 2>&1 || true
      fi
    done
  done
  [[ -n "$core" ]] || _fail "the bundle carries no application image (images/*.tar.gz)"
}

_stack_dc() {
  local rel="$1" d="$2"
  shift 2
  _compose -p "grace-$d" --project-directory "$rel/bundle" -f "$rel/bundle/docker-compose.yml" -f "$rel/grace-stack.yml" "$@"
}

# _stack_start <release-dir> <domain>: use a bundled database image or build it for an older release, then start.
_stack_start() {
  local rel="$1" d="$2" id="${1##*/}" timeout="${GRACE_START_TIMEOUT:-600}" waited=0
  if ! docker image inspect "grace-$d-db:$id" >/dev/null 2>&1; then
    _stack_dc "$rel" "$d" build db >&2 || return 1
  fi
  _stack_dc "$rel" "$d" up -d --remove-orphans --force-recreate >&2 || return 1
  while [[ "$waited" -lt "$timeout" ]]; do
    if grep -q 'Starting HTTP server' < <(_stack_dc "$rel" "$d" logs --no-color unified 2>/dev/null); then return 0; fi
    if grep -qE 'start failed|failed to start' < <(_stack_dc "$rel" "$d" logs --no-color unified 2>/dev/null); then break; fi
    if [[ "$waited" -gt 5 && -z "$(_stack_dc "$rel" "$d" ps -q --status running unified 2>/dev/null)" ]]; then break; fi
    sleep 2
    waited=$((waited + 2))
  done
  _stack_dc "$rel" "$d" logs --no-color --tail 30 unified >&2 2>/dev/null || true
  return 1
}

# _release_install <source> <home> [domain]: fetch and verify a release into <home>/<domain>/releases/<build-id>.
# Sets REL_DOMAIN, REL_ID and REL_DIR.
_release_install() {
  local src="$1" home="$2" expect="${3:-}" dest current
  mkdir -p "$home"
  REL_INCOMING="$(mktemp -d "$home/.incoming.XXXXXX")" || _fail "could not create a staging folder in $home"
  trap 'rm -rf "${REL_INCOMING:-}"' EXIT
  _release_fetch "$src" "$REL_INCOMING/release"
  _release_verify "$REL_INCOMING/release" "$REL_INCOMING"
  [[ -z "$expect" || "$REL_DOMAIN" == "$expect" ]] || _fail "refusing the release: it is for $REL_DOMAIN, not $expect"
  dest="$home/$REL_DOMAIN/releases/$REL_ID"
  current="$(readlink "$home/$REL_DOMAIN/current" 2>/dev/null || true)"
  if [[ -d "$dest" && "$current" == "releases/$REL_ID" ]]; then
    rm -rf "$REL_INCOMING"
  else
    mkdir -p "$home/$REL_DOMAIN/releases"
    rm -rf "$dest"
    mv "$REL_INCOMING" "$dest"
  fi
  REL_INCOMING=""
  REL_DIR="$dest"
}

# _stack_switch <home> <domain> <build-id> <prefix> <port> <edge>: start the staged release; when it does not come
# up, start the previous one again. On success current points at it, previous at the one it replaced, and older
# releases are removed.
_stack_switch() {
  local home="$1" d="$2" id="$3" prefix="$4" port="$5" edge="$6" ddir="$1/$2" cur r keep
  local rel="$ddir/releases/$id"
  cur="$(readlink "$ddir/current" 2>/dev/null || true)"
  _stack_compose "$d" "$id" "$prefix" "$port" "$edge" "$rel/bundle/docker-compose.yml" > "$rel/grace-stack.yml"
  _need docker python3
  _stack_images "$rel" "$d" "$id"
  [[ -z "$edge" ]] || docker network inspect "$edge" >/dev/null 2>&1 || docker network create "$edge" >/dev/null ||
    _fail "could not create network $edge"
  if ! _stack_start "$rel" "$d"; then
    _error "$d build $id did not start"
    if [[ -n "$cur" && "$cur" != "releases/$id" && -f "$ddir/$cur/grace-stack.yml" ]]; then
      _error "rolling back to ${cur##*/}"
      _stack_start "$ddir/$cur" "$d" || _error "the previous release did not start either"
    fi
    exit 1
  fi
  if [[ -n "$cur" && "$cur" != "releases/$id" ]]; then ln -sfn "$cur" "$ddir/previous"; fi
  ln -sfn "releases/$id" "$ddir/current"
  printf 'PREFIX=%s\nPORT=%s\nEDGE=%s\n' "$prefix" "$port" "$edge" > "$ddir/stack.env"
  keep="$(readlink "$ddir/previous" 2>/dev/null || true)"
  for r in "$ddir"/releases/*; do
    [[ -d "$r" ]] || continue
    [[ "releases/${r##*/}" == "releases/$id" || "releases/${r##*/}" == "$keep" ]] && continue
    rm -rf "$r"
    docker image rm "grace-$d-core:${r##*/}" "grace-$d-db:${r##*/}" >/dev/null 2>&1 || true
  done
}

# _stack_setting <home> <domain> <key>: a value stored by the last switch (stack.env).
_stack_setting() {
  [[ -f "$1/$2/stack.env" ]] || return 0
  sed -n "s/^$3=//p" "$1/$2/stack.env" | head -n 1
}

_stack_url() {
  if [[ -n "$3" ]]; then
    printf 'url\thttp://%s-core:8080/ (on network %s)\n' "$1" "$3"
  else
    printf 'url\thttp://%s:%s/\n' "${GRACE_LAUNCH_BIND:-127.0.0.1}" "$2" | sed 's|//0\.0\.0\.0:|//localhost:|'
  fi
}

# _release_attest <release-dir> <repo> <required>: GitHub provenance (actions/attest-build-provenance) and the SBOM
# attestation of the bundle and the domain files, checked with `gh attestation verify` when gh is installed. Domain
# releases are attested by grace's reusable build workflow on behalf of the domain repository, so the signer is that
# workflow, not the domain repository.
_release_attest() {
  local dir="$1" repo="$2" required="$3" f signer="${GRACE_ORG:-BuckysoapXYZ}/grace/.github/workflows/build.yml"
  if [[ -z "$repo" ]]; then
    [[ "$required" -eq 0 ]] || _fail '--require-attestation needs a GitHub release source or --attest-repo'
    return 0
  fi
  if ! command -v gh >/dev/null 2>&1; then
    [[ "$required" -eq 0 ]] || _fail 'gh is not installed: GitHub provenance cannot be checked (--require-attestation)'
    _error "warning: gh is not installed; GitHub provenance of $repo not checked (the release signature was)"
    return 0
  fi
  for f in "$dir"/*.tar.gz; do
    [[ -f "$f" ]] || continue
    gh attestation verify "$f" --repo "$repo" --signer-workflow "$signer" >/dev/null 2>&1 ||
      _fail "refusing $(basename "$f"): no valid GitHub build provenance from $repo"
  done
  if [[ -f "$dir/sbom.spdx.json" ]]; then
    gh attestation verify "$REL_BUNDLE" --repo "$repo" --signer-workflow "$signer" --predicate-type https://spdx.dev/Document/v2.3 >/dev/null 2>&1 ||
      _fail "refusing $(basename "$REL_BUNDLE"): no valid SBOM attestation from $repo"
  fi
  printf 'attested\t%s\tGitHub provenance of %s verified\n' "$REL_DOMAIN" "$repo" >&2
}

# _ui_check <project> <ui-dir> [page] [render]: the checker of docs/agents.md. The static pass reads the files
# (grace/lib/check_ui.py) and prints one line per problem; returns 1 on any.
_ui_check() {
  local project="$1" ui_dir="$2" page="${3:-}" render="${4:-1}" project_dir page_arg=()
  project_dir="$(_project_dir "$project")" || _fail "unknown project: $project"
  _need python3
  [[ -d "$ui_dir" ]] || _fail "no ui directory: $ui_dir"
  [[ -z "$page" ]] || page_arg=(--page "$page")
  python3 "$GRACE/lib/check_ui.py" static "$project_dir" "$ui_dir" ${page_arg[@]+"${page_arg[@]}"} || return 1
  # The render pass needs a running copy of the domain; the operator add-on provides it where there is one.
  if [[ "$render" -eq 1 ]] && declare -F _ui_render >/dev/null; then
    _ui_render "$project" "$project_dir" "$ui_dir" "$page"
    return
  fi
  printf 'ok: static\n'
}

_ai_load_env() {
  local env_file="$HOME/.grace-ai.env" mode
  local saved_grace_ai="${GRACE_AI-}" had_grace_ai="${GRACE_AI+x}"
  local saved_offline="${GRACE_AI_OFFLINE-}" had_offline="${GRACE_AI_OFFLINE+x}"
  local saved_rounds="${GRACE_AI_ROUNDS-}" had_rounds="${GRACE_AI_ROUNDS+x}"
  local saved_ai_model="${GRACE_AI_MODEL-}" had_ai_model="${GRACE_AI_MODEL+x}"
  local saved_ollama_host="${OLLAMA_HOST-}" had_ollama_host="${OLLAMA_HOST+x}"
  local saved_ollama_model="${OLLAMA_MODEL-}" had_ollama_model="${OLLAMA_MODEL+x}"
  local saved_anthropic_key="${ANTHROPIC_API_KEY-}" had_anthropic_key="${ANTHROPIC_API_KEY+x}"
  local saved_anthropic_model="${ANTHROPIC_MODEL-}" had_anthropic_model="${ANTHROPIC_MODEL+x}"
  local saved_anthropic_base="${ANTHROPIC_BASE_URL-}" had_anthropic_base="${ANTHROPIC_BASE_URL+x}"
  local saved_gemini_key="${GEMINI_API_KEY-}" had_gemini_key="${GEMINI_API_KEY+x}"
  local saved_gemini_model="${GEMINI_MODEL-}" had_gemini_model="${GEMINI_MODEL+x}"
  local saved_gemini_base="${GEMINI_BASE_URL-}" had_gemini_base="${GEMINI_BASE_URL+x}"
  local saved_xai_key="${XAI_API_KEY-}" had_xai_key="${XAI_API_KEY+x}"
  local saved_xai_model="${XAI_MODEL-}" had_xai_model="${XAI_MODEL+x}"
  local saved_xai_base="${XAI_BASE_URL-}" had_xai_base="${XAI_BASE_URL+x}"
  local saved_openai_key="${OPENAI_API_KEY-}" had_openai_key="${OPENAI_API_KEY+x}"
  local saved_openai_model="${OPENAI_MODEL-}" had_openai_model="${OPENAI_MODEL+x}"
  local saved_openai_base="${OPENAI_BASE_URL-}" had_openai_base="${OPENAI_BASE_URL+x}"
  local saved_home="$HOME" saved_path="${PATH-}" saved_tmpdir="${TMPDIR-}"
  local saved_grace="$GRACE"
  local saved_build_url="${BUILD_URL-}" saved_token="${GRACE_TOKEN-}"
  local saved_accept_scope="${GRACE_ACCEPT_SCOPE-}" had_accept_scope="${GRACE_ACCEPT_SCOPE+x}"
  local saved_allowed_signers="${GRACE_ALLOWED_SIGNERS-}" saved_user="${USER-}"
  local saved_userprofile="${USERPROFILE-}" saved_homedrive="${HOMEDRIVE-}" saved_homepath="${HOMEPATH-}"
  local saved_xdg_config="${XDG_CONFIG_HOME-}" saved_appdata="${APPDATA-}" saved_temp="${TEMP-}" saved_tmp="${TMP-}"
  local had_path="${PATH+x}" had_tmpdir="${TMPDIR+x}" had_build_url="${BUILD_URL+x}"
  local had_token="${GRACE_TOKEN+x}" had_allowed_signers="${GRACE_ALLOWED_SIGNERS+x}"
  local had_user="${USER+x}" had_userprofile="${USERPROFILE+x}" had_homedrive="${HOMEDRIVE+x}"
  local had_homepath="${HOMEPATH+x}" had_xdg_config="${XDG_CONFIG_HOME+x}" had_appdata="${APPDATA+x}"
  local had_temp="${TEMP+x}" had_tmp="${TMP+x}"
  [[ -e "$env_file" ]] || return 0
  [[ -f "$env_file" && ! -L "$env_file" ]] || _fail "AI environment file must be a regular file: $env_file"
  mode="$(_mode "$env_file" || true)"
  [[ "$mode" == 600 ]] || _fail "AI environment file must have mode 600: $env_file"
  set -a
  # shellcheck source=/dev/null
  . "$env_file"
  set +a
  if [[ "$had_grace_ai" == x ]]; then GRACE_AI="$saved_grace_ai"; export GRACE_AI; fi
  if [[ "$had_offline" == x ]]; then GRACE_AI_OFFLINE="$saved_offline"; export GRACE_AI_OFFLINE; fi
  if [[ "$had_rounds" == x ]]; then GRACE_AI_ROUNDS="$saved_rounds"; export GRACE_AI_ROUNDS; fi
  if [[ "$had_ai_model" == x ]]; then GRACE_AI_MODEL="$saved_ai_model"; export GRACE_AI_MODEL; fi
  if [[ "$had_ollama_host" == x ]]; then OLLAMA_HOST="$saved_ollama_host"; export OLLAMA_HOST; fi
  if [[ "$had_ollama_model" == x ]]; then OLLAMA_MODEL="$saved_ollama_model"; export OLLAMA_MODEL; fi
  if [[ "$had_anthropic_key" == x ]]; then ANTHROPIC_API_KEY="$saved_anthropic_key"; export ANTHROPIC_API_KEY; fi
  if [[ "$had_anthropic_model" == x ]]; then ANTHROPIC_MODEL="$saved_anthropic_model"; export ANTHROPIC_MODEL; fi
  if [[ "$had_anthropic_base" == x ]]; then ANTHROPIC_BASE_URL="$saved_anthropic_base"; export ANTHROPIC_BASE_URL; fi
  if [[ "$had_gemini_key" == x ]]; then GEMINI_API_KEY="$saved_gemini_key"; export GEMINI_API_KEY; fi
  if [[ "$had_gemini_model" == x ]]; then GEMINI_MODEL="$saved_gemini_model"; export GEMINI_MODEL; fi
  if [[ "$had_gemini_base" == x ]]; then GEMINI_BASE_URL="$saved_gemini_base"; export GEMINI_BASE_URL; fi
  if [[ "$had_xai_key" == x ]]; then XAI_API_KEY="$saved_xai_key"; export XAI_API_KEY; fi
  if [[ "$had_xai_model" == x ]]; then XAI_MODEL="$saved_xai_model"; export XAI_MODEL; fi
  if [[ "$had_xai_base" == x ]]; then XAI_BASE_URL="$saved_xai_base"; export XAI_BASE_URL; fi
  if [[ "$had_openai_key" == x ]]; then OPENAI_API_KEY="$saved_openai_key"; export OPENAI_API_KEY; fi
  if [[ "$had_openai_model" == x ]]; then OPENAI_MODEL="$saved_openai_model"; export OPENAI_MODEL; fi
  if [[ "$had_openai_base" == x ]]; then OPENAI_BASE_URL="$saved_openai_base"; export OPENAI_BASE_URL; fi
  HOME="$saved_home"; export HOME
  if [[ "$had_path" == x ]]; then PATH="$saved_path"; export PATH; else unset PATH; fi
  if [[ "$had_tmpdir" == x ]]; then TMPDIR="$saved_tmpdir"; export TMPDIR; else unset TMPDIR; fi
  if [[ "$had_build_url" == x ]]; then BUILD_URL="$saved_build_url"; else unset BUILD_URL; fi
  if [[ "$had_token" == x ]]; then GRACE_TOKEN="$saved_token"; export GRACE_TOKEN; else unset GRACE_TOKEN; fi
  if [[ "$had_accept_scope" == x ]]; then GRACE_ACCEPT_SCOPE="$saved_accept_scope"; export GRACE_ACCEPT_SCOPE; else unset GRACE_ACCEPT_SCOPE; fi
  if [[ "$had_allowed_signers" == x ]]; then GRACE_ALLOWED_SIGNERS="$saved_allowed_signers"; export GRACE_ALLOWED_SIGNERS; else unset GRACE_ALLOWED_SIGNERS; fi
  if [[ "$had_user" == x ]]; then USER="$saved_user"; export USER; else unset USER; fi
  if [[ "$had_userprofile" == x ]]; then USERPROFILE="$saved_userprofile"; export USERPROFILE; else unset USERPROFILE; fi
  if [[ "$had_homedrive" == x ]]; then HOMEDRIVE="$saved_homedrive"; export HOMEDRIVE; else unset HOMEDRIVE; fi
  if [[ "$had_homepath" == x ]]; then HOMEPATH="$saved_homepath"; export HOMEPATH; else unset HOMEPATH; fi
  if [[ "$had_xdg_config" == x ]]; then XDG_CONFIG_HOME="$saved_xdg_config"; export XDG_CONFIG_HOME; else unset XDG_CONFIG_HOME; fi
  if [[ "$had_appdata" == x ]]; then APPDATA="$saved_appdata"; export APPDATA; else unset APPDATA; fi
  if [[ "$had_temp" == x ]]; then TEMP="$saved_temp"; export TEMP; else unset TEMP; fi
  if [[ "$had_tmp" == x ]]; then TMP="$saved_tmp"; export TMP; else unset TMP; fi
  GRACE="$saved_grace"
}

_ai_curl_quote() {
  local value="$1"
  case "$value" in
    *$'\n'*|*$'\r'*) return 1 ;;
  esac
  value="$(printf '%s' "$value" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  printf '"%s"' "$value"
}

_ai_private_endpoint() {
  local url="$1" authority host a b c d octet second
  case "$url" in
    http://*|https://*) authority="${url#*://}" ;;
    *) return 1 ;;
  esac
  authority="${authority%%/*}"
  authority="${authority%%\?*}"
  authority="${authority%%\#*}"
  case "$authority" in *@*|*\\*|*' '*|*$'\t'*) return 1 ;; esac
  case "$authority" in
    \[*\]*) host="${authority#\[}"; host="${host%%]*}" ;;
    *) host="${authority%%:*}" ;;
  esac
  host="$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')"
  case "$host" in
    localhost|*.localhost|::1) return 0 ;;
  esac
  if [[ "$host" == *:* ]]; then
    [[ "$host" =~ ^f[cd][0-9a-f:]+$ ]] && return 0
    return 1
  fi
  [[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  IFS=. read -r a b c d <<< "$host"
  for octet in "$a" "$b" "$c" "$d"; do
    [[ "$octet" =~ ^[0-9]{1,3}$ ]] || return 1
    [[ "$octet" == 0 || "$octet" != 0* ]] || return 1
    (( 10#$octet <= 255 )) || return 1
  done
  if [[ "$a" == 127 || "$a" == 10 || ( "$a" == 192 && "$b" == 168 ) ]]; then
    return 0
  fi
  if [[ "$a" == 172 ]]; then
    second=$((10#$b))
    (( second >= 16 && second <= 31 )) && return 0
  fi
  return 1
}

_ai_request() {
  local provider="$1" round="$2" system="$3" message="$4" answer="$5" work_dir="$6" offline="$7"
  local base url model api_key http_code body_file response_file file_dir host_port
  local num_ctx="${GRACE_AI_NUM_CTX:-65536}" timeout="${GRACE_AI_TIMEOUT:-900}"
  local -a curl_options
  [[ "$num_ctx" =~ ^[1-9][0-9]{2,6}$ ]] || { _error 'GRACE_AI_NUM_CTX must be a number of tokens from 100 to 9999999'; return 1; }
  [[ "$timeout" =~ ^[1-9][0-9]{0,4}$ ]] || { _error 'GRACE_AI_TIMEOUT must be a number of seconds'; return 1; }
  body_file="$work_dir/request.json"
  response_file="$work_dir/response.json"
  case "$provider" in
    file:*)
      file_dir="${provider#file:}"
      [[ -d "$file_dir" ]] || { _error "fake provider directory not found: $file_dir"; return 1; }
      [[ -f "$file_dir/round-$round.json" && ! -L "$file_dir/round-$round.json" ]] || {
        _error "fake provider answer not found: round-$round.json"
        return 1
      }
      cp "$file_dir/round-$round.json" "$answer"
      return 0
      ;;
    ollama)
      base="$OLLAMA"
      case "$base" in http://*|https://*) ;; *) base="http://$base" ;; esac
      # OLLAMA_HOST may name a host without a port, as Ollama itself allows: use OLLAMA_PORT or 11434.
      host_port="${base#*://}"
      host_port="${host_port%%/*}"
      case "$host_port" in
        *:*) ;;
        *) base="${base%%://*}://$host_port:${OLLAMA_PORT:-11434}" ;;
      esac
      url="${base%/}/api/chat"
      model="${GRACE_AI_MODEL:-$MODEL}"
      jq -n --arg model "$model" --arg system "$system" --arg message "$message" --argjson ctx "$num_ctx" \
        '{model:$model,messages:[{role:"system",content:$system},{role:"user",content:$message}],stream:false,options:{num_ctx:$ctx}}' > "$body_file"
      ;;
    anthropic)
      base="${ANTHROPIC_BASE_URL:-https://api.anthropic.com}"
      case "$base" in */v1) url="${base%/}/messages" ;; *) url="${base%/}/v1/messages" ;; esac
      model="${GRACE_AI_MODEL:-${ANTHROPIC_MODEL:-claude-3-7-sonnet-latest}}"
      api_key="${ANTHROPIC_API_KEY:-}"
      jq -n --arg model "$model" --arg system "$system" --arg message "$message" \
        '{model:$model,max_tokens:8192,system:$system,messages:[{role:"user",content:$message}]}' > "$body_file"
      ;;
    gemini)
      base="${GEMINI_BASE_URL:-https://generativelanguage.googleapis.com/v1beta/models}"
      model="${GRACE_AI_MODEL:-${GEMINI_MODEL:-gemini-2.5-flash}}"
      url="${base%/}/$model:generateContent"
      api_key="${GEMINI_API_KEY:-}"
      jq -n --arg system "$system" --arg message "$message" \
        '{systemInstruction:{parts:[{text:$system}]},contents:[{role:"user",parts:[{text:$message}]}]}' > "$body_file"
      ;;
    xai)
      base="${XAI_BASE_URL:-https://api.x.ai/v1}"
      case "$base" in */chat/completions) url="$base" ;; *) url="${base%/}/chat/completions" ;; esac
      model="${GRACE_AI_MODEL:-${XAI_MODEL:-grok-3-mini}}"
      api_key="${XAI_API_KEY:-}"
      jq -n --arg model "$model" --arg system "$system" --arg message "$message" \
        '{model:$model,messages:[{role:"system",content:$system},{role:"user",content:$message}]}' > "$body_file"
      ;;
    openai)
      base="${OPENAI_BASE_URL:-https://api.openai.com/v1}"
      case "$base" in */chat/completions) url="$base" ;; *) url="${base%/}/chat/completions" ;; esac
      model="${GRACE_AI_MODEL:-${OPENAI_MODEL:-gpt-4o-mini}}"
      api_key="${OPENAI_API_KEY:-}"
      jq -n --arg model "$model" --arg system "$system" --arg message "$message" \
        '{model:$model,messages:[{role:"system",content:$system},{role:"user",content:$message}]}' > "$body_file"
      ;;
    *)
      _error "unknown GRACE_AI provider: $provider"
      return 1
      ;;
  esac

  if [[ "$offline" -eq 1 ]] && ! _ai_private_endpoint "$url"; then
    _error 'offline mode refuses AI endpoints that are not loopback or private'
    return 1
  fi
  case "$provider" in
    anthropic) [[ -n "$api_key" ]] || { _error 'ANTHROPIC_API_KEY is required for GRACE_AI=anthropic'; return 1; } ;;
    gemini) [[ -n "$api_key" ]] || { _error 'GEMINI_API_KEY is required for GRACE_AI=gemini'; return 1; } ;;
    xai) [[ -n "$api_key" ]] || { _error 'XAI_API_KEY is required for GRACE_AI=xai'; return 1; } ;;
    openai) [[ -n "$api_key" ]] || { _error 'OPENAI_API_KEY is required for GRACE_AI=openai'; return 1; } ;;
  esac

  curl_options=(--config - --silent --show-error --max-time "$timeout" --max-filesize 10485760)
  [[ "$offline" -ne 1 ]] || curl_options+=(--noproxy '*')
  if ! {
    printf 'url = '
    _ai_curl_quote "$url" || exit 1
    printf '\nrequest = "POST"\n'
    printf 'header = "Content-Type: application/json"\n'
    printf 'data-binary = '
    _ai_curl_quote "@$body_file" || exit 1
    printf '\n'
    case "$provider" in
      anthropic)
        printf 'header = '
        _ai_curl_quote "x-api-key: $api_key" || exit 1
        printf '\nheader = "anthropic-version: 2023-06-01"\n'
        ;;
      gemini)
        printf 'header = '
        _ai_curl_quote "x-goog-api-key: $api_key" || exit 1
        printf '\n'
        ;;
      xai|openai)
        printf 'header = '
        _ai_curl_quote "Authorization: Bearer $api_key" || exit 1
        printf '\n'
        ;;
    esac
  } | curl "${curl_options[@]}" --output "$response_file" --write-out '%{http_code}' > "$work_dir/http-code"; then
    _error 'AI provider request failed; check its endpoint and connectivity'
    return 1
  fi
  http_code="$(<"$work_dir/http-code")"
  [[ "$http_code" == 2* ]] || { _error "AI provider returned HTTP ${http_code:-unknown}"; return 1; }
  case "$provider" in
    ollama) jq -er '.message.content | strings' "$response_file" > "$answer" 2>/dev/null ;;
    anthropic) jq -er '[.content[]? | select(.type == "text") | .text] | join("\n")' "$response_file" > "$answer" 2>/dev/null ;;
    gemini) jq -er '[.candidates[0].content.parts[]? | select(has("text")) | .text] | join("\n")' "$response_file" > "$answer" 2>/dev/null ;;
    xai|openai) jq -er '.choices[0].message.content | strings' "$response_file" > "$answer" 2>/dev/null ;;
  esac
}

# _prompt_skin_system <project> <stage-dir> <template> <page>: the system prompt for a domain-owned template
# (docs/agents.md): the rules and the page's row from AGENTS.md and the current file; no contract.
_prompt_skin_system() {
  local project="$1" project_dir="$2" target="$3" page="$4" size whole=""
  size=0
  [[ ! -f "$project_dir/$target" ]] || size="$(wc -c < "$project_dir/$target" | tr -d ' ')"
  (( size >= 4096 )) || whole=" Because the file is small, you may instead return the complete file as {\"$target\": \"...\"}."
  printf 'You restyle one template of the %s domain. The application is described by its contract; this template is only its look: HTML, CSS, wording, layout, which of the page'\''s values are shown, and the page'\''s own script. Never add links written as URLs, never change the contract.\n\n' "$project"
  python3 "$GRACE/lib/agents.py" context "$project_dir" "$target"
  printf '\n## Request mode: search/replace edits on %s\n' "$target"
  printf 'Return ONLY a JSON object, no markdown fences and no explanation:\n{"edits": [{"search": "exact text copied from the current file", "replace": "the new text"}]}\n'
  printf 'Each search must occur exactly once in the current file: copy it character for character and include enough surrounding lines. Keep each edit small; use several edits for several changes.%s\n' "$whole"
  printf '\n--- current %s/%s ---\n' "$project" "$target"
  if [[ -f "$project_dir/$target" ]]; then
    cat "$project_dir/$target"
  else
    printf '(new file; return it whole, starting with {{/* @page: %s */}})\n' "$page"
  fi
}

# A file target (one file in a folder with its own prompt.md and check script) comes from the operator add-on
# (_ops_prompt_target); PROMPT_FILE is that one file.
PROMPT_FILE=""

_prompt_system() {
  local project="$1" project_dir="$2" ui_target="$3" file_target="${4:-0}" system
  if [[ "$file_target" -eq 1 ]]; then
    system="$(cat "$project_dir/prompt.md")

--- current $PROMPT_FILE ---
$(cat "$project_dir/$PROMPT_FILE")"
    printf '%s' "$system"
    return
  fi
  system="$(cat "$GRACE/contract/prompt.md")"
  if [[ -f "$project_dir/prompt.md" ]]; then
    system="$system

--- $project/prompt.md ---
$(cat "$project_dir/prompt.md")"
  fi
  if [[ -f "$project_dir/contract/prompt.md" ]]; then
    system="$system

--- $project/contract/prompt.md ---
$(cat "$project_dir/contract/prompt.md")"
  fi
  system="$system

--- grace/contract/spec.go ---
$(cat "$GRACE/contract/spec.go")

--- $project/contract/spec.go ---
$(cat "$project_dir/contract/spec.go")"
  if [[ -f "$project_dir/contract/workflow.go" ]]; then
    system="$system

--- $project/contract/workflow.go ---
$(cat "$project_dir/contract/workflow.go")"
  fi
  if [[ -n "$ui_target" ]]; then
    system="$system

## Request mode: one UI blueprint
Edit only the blueprint at $ui_target. Return a JSON object with exactly that one relative-path key and its complete file contents as a string. The template contents must follow the UI template rules above; do not include markdown fences. Do not edit the contract or any other file."
    if [[ -f "$project_dir/$ui_target" ]]; then
      system="$system

--- current $project/$ui_target ---
$(cat "$project_dir/$ui_target")"
    else
      system="$system

--- current $project/$ui_target ---
(new file)"
    fi
  else
    system="$system

## Request mode: contract and seed data
Edit only contract/spec.go, contract/workflow.go, or new/updated data/*.tsv files. You may return one or more complete files. Return ONLY a JSON object mapping each allowed relative path to its complete file contents as a string; no markdown fences or explanation. Never create client Go, non-UI .xyz templates, manifests, module files, Dockerfiles, or build inputs. Existing records and private seed rows are not supplied as model context. Treat every type as local unless its contract explicitly declares another scope, and never put private data into a shared or up type."
  fi
  printf '%s' "$system"
}

_prompt_response_valid() {
  local response="$1" ui_target="$2" file_target="${3:-0}"
  if [[ "$file_target" -eq 1 ]]; then
    jq -e --arg target "$PROMPT_FILE" \
      'type == "object" and (keys | length) == 1 and keys[0] == $target and (.[ $target ] | type == "string")' \
      "$response" >/dev/null 2>&1
  elif [[ -n "$ui_target" ]]; then
    jq -e --arg target "$ui_target" \
      'type == "object" and (keys | length) == 1 and keys[0] == $target and (.[ $target ] | type == "string" and startswith("<"))' \
      "$response" >/dev/null 2>&1
  else
    jq -e \
      'type == "object" and length > 0 and all(keys[]; . == "contract/spec.go" or . == "contract/workflow.go" or test("^data/[A-Za-z0-9._-]+\\.tsv$")) and all(.[]; type == "string")' \
      "$response" >/dev/null 2>&1
  fi
}

_prompt_target_safe() {
  local root="$1" rel="$2" file_target="${3:-0}" dir parent
  case "$rel" in
    /*|../*|*/../*|*/..|*\\*|*//* ) return 1 ;;
    *)
      if [[ "$file_target" -eq 1 ]]; then
        [[ -n "$PROMPT_FILE" && "$rel" == "$PROMPT_FILE" ]] || return 1
      else
        case "$rel" in
          contract/spec.go|contract/workflow.go|data/*.tsv|ui/shared/*) ;;
          *) return 1 ;;
        esac
      fi
      ;;
  esac
  [[ ! -L "$root" && ! -L "$root/$rel" ]] || return 1
  dir="$root/$(dirname "$rel")"
  while [[ "$dir" == "$root/"* ]]; do
    [[ ! -L "$dir" ]] || return 1
    parent="$(dirname "$dir")"
    [[ "$parent" != "$dir" && "$parent" != "$root" ]] || break
    dir="$parent"
  done
  return 0
}

_prompt_stage_response() {
  local response="$1" project_dir="$2" ui_target="$3" file_target="${4:-0}" rel target
  _prompt_response_valid "$response" "$ui_target" "$file_target" || return 1
  while IFS= read -r rel; do
    _prompt_target_safe "$project_dir" "$rel" "$file_target" || return 1
    target="$project_dir/$rel"
    mkdir -p "$(dirname "$target")" || return 1
    jq -j --arg path "$rel" '.[$path]' "$response" > "$target" || return 1
  done < <(jq -r 'keys[]' "$response")
}

_prompt_apply_response() {
  local response="$1" original_dir="$2" stage_dir="$3" ui_target="$4" file_target="${5:-0}" rel source target temp
  while IFS= read -r rel; do
    _prompt_target_safe "$original_dir" "$rel" "$file_target" || _fail "refusing to write through a symlink: $rel"
    source="$stage_dir/$rel"
    target="$original_dir/$rel"
    mkdir -p "$(dirname "$target")"
    _prompt_target_safe "$original_dir" "$rel" "$file_target" || _fail "refusing to write through a symlink: $rel"
    temp="$(mktemp "$target.XXXXXX")" || _fail "could not prepare file for writing: $rel"
    if ! cp -p "$source" "$temp" || ! mv -f "$temp" "$target"; then
      rm -f "$temp"
      _fail "could not apply approved file: $rel"
    fi
  done < <(jq -r 'keys[]' "$response")
}

# _prompt_apply_file <original-dir> <stage-dir> <rel>: copy one checked file from the stage, never through a symlink.
_prompt_apply_file() {
  local original_dir="$1" stage_dir="$2" rel="$3" target temp
  _prompt_target_safe "$original_dir" "$rel" || _fail "refusing to write through a symlink: $rel"
  target="$original_dir/$rel"
  mkdir -p "$(dirname "$target")"
  _prompt_target_safe "$original_dir" "$rel" || _fail "refusing to write through a symlink: $rel"
  temp="$(mktemp "$target.XXXXXX")" || _fail "could not prepare file for writing: $rel"
  if ! cp "$stage_dir/$rel" "$temp" || ! mv -f "$temp" "$target"; then
    rm -f "$temp"
    _fail "could not apply approved file: $rel"
  fi
}

_prompt() {
  [[ $# -ge 1 ]] || _usage_error 'usage: grace prompt <project> [--ui <template|Page>] [--offline] [--accept-scope] [--yes] <description>'
  local project="$1" ui_name="" ui_target="" offline=0 accept_scope=0 yes=0 description
  local provider rounds round tmp stage_root original_dir stage_dir response answer system message
  local feedback="" check_log diff_file check_passed=0 diff_status answer_confirm file_target=0 target_check="" target
  local skin=0 skin_page="" resolved
  local -a check_args
  check_args=()
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --ui)
        [[ $# -ge 2 && -z "$ui_name" && -n "$2" ]] || _usage_error 'usage: grace prompt <project> [--ui <template|Page>] [--offline] [--accept-scope] [--yes] <description>'
        ui_name="$2"
        shift 2
        ;;
      --offline) offline=1; shift ;;
      --accept-scope) accept_scope=1; shift ;;
      --yes) yes=1; shift ;;
      --) shift; break ;;
      -*) _usage_error "usage: grace prompt <project> [--ui <template|Page>] [--offline] [--accept-scope] [--yes] <description>" ;;
      *) break ;;
    esac
  done
  [[ $# -ge 1 ]] || _usage_error 'usage: grace prompt <project> [--ui <template|Page>] [--offline] [--accept-scope] [--yes] <description>'
  description="$*"
  # _ops_prompt_target <name>, when the operator add-on has it, prints <dir>\t<file>\t<check script> for a
  # target that is one file with its own prompt.md and check, not a domain.
  if declare -F _ops_prompt_target >/dev/null && target="$(_ops_prompt_target "$project")"; then
    file_target=1
    IFS=$'\t' read -r original_dir PROMPT_FILE target_check <<< "$target"
    [[ -d "$original_dir" && -n "$PROMPT_FILE" && -n "$target_check" ]] || _fail "invalid prompt target: $project"
    [[ -z "$ui_name" ]] || _usage_error "grace prompt $project does not support --ui"
    [[ "$accept_scope" -eq 0 ]] || _usage_error "grace prompt $project does not support --accept-scope"
  else
    _project_spec "$project" >/dev/null || _fail "unknown project: $project"
  fi
  if [[ -n "$ui_name" ]]; then
    case "$ui_name" in
      list|view|create|edit) ui_target="ui/shared/$ui_name/gohtml.{{ snake .Name }}.xyz" ;;
      sidebar|layout|home|header) ui_target="ui/shared/gohtml.$ui_name.xyz" ;;
      # Any other name is a domain-owned template (docs/agents.md): TodayPage, page/today_page or a ui/ path.
      *) skin=1 ;;
    esac
  fi
  _need curl jq diff cp mkdir dirname mktemp stat sed tr tail cat find sort head grep mv rm
  [[ "$file_target" -ne 1 && "$skin" -ne 1 ]] || _need python3
  _ai_load_env
  export -n ANTHROPIC_API_KEY GEMINI_API_KEY XAI_API_KEY OPENAI_API_KEY
  OLLAMA="${OLLAMA_HOST:-localhost:11434}"
  MODEL="${OLLAMA_MODEL:-lfm2:24b-a2b}"
  export -n OLLAMA MODEL GRACE
  provider="${GRACE_AI:-ollama}"
  rounds="${GRACE_AI_ROUNDS:-3}"
  [[ "$rounds" =~ ^[1-9][0-9]?$ ]] || _fail 'GRACE_AI_ROUNDS must be an integer from 1 to 10'
  rounds=$((10#$rounds))
  (( rounds <= 10 )) || _fail 'GRACE_AI_ROUNDS cannot exceed 10'
  [[ "${GRACE_AI_OFFLINE:-0}" == 1 ]] && offline=1
  if [[ "$file_target" -ne 1 ]]; then
    original_dir="$(_project_dir "$project")" || _fail "unknown project: $project"
    _no_client_go "$original_dir"
  fi
  if [[ "$skin" -eq 1 ]]; then
    [[ "$accept_scope" -eq 0 ]] || _usage_error 'a template restyle does not change scope; drop --accept-scope'
    resolved="$(python3 "$GRACE/lib/agents.py" resolve "$original_dir" "$ui_name")" || _fail "$resolved"
    ui_target="${resolved%%$'\t'*}"
    skin_page="${resolved#*$'\t'}"
  fi
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/grace-prompt.XXXXXX")" || _fail 'could not create prompt workspace'
  _PROMPT_TMP_DIR="$tmp"
  trap 'rm -rf "$_PROMPT_TMP_DIR"' EXIT
  # The stage has the workspace's shape: the checker in grace/, the project as its sibling.
  stage_root="$tmp/grace"
  stage_dir="$tmp/$project"
  if [[ "$file_target" -eq 1 ]]; then
    stage_dir="$tmp/$(basename "$original_dir")"
    cp -R "$original_dir" "$tmp/" || _fail "could not stage $project"
  else
    mkdir -p "$stage_root/contract" || _fail 'could not create prompt workspace'
    cp -p "$GRACE/grace" "$stage_root/grace" || _fail 'could not stage the client checker'
    cp -p "$GRACE/contract/spec.go" "$stage_root/contract/spec.go" || _fail 'could not stage the page contract'
    cp -R "$GRACE/archetype" "$stage_root/" || _fail 'could not stage the archetype'
    cp -R "$original_dir" "$tmp/" || _fail 'could not stage the project'
  fi

  round=1
  while (( round <= rounds )); do
    if [[ "$skin" -eq 1 ]]; then
      system="$(_prompt_skin_system "$project" "$stage_dir" "$ui_target" "$skin_page")"
    else
      system="$(_prompt_system "$project" "$stage_dir" "$ui_target" "$file_target")"
    fi
    message="Request: $description"
    if [[ -n "$feedback" ]]; then
      message="$message

The checker or response validation failed on the previous round:
$feedback

$([[ "$skin" -eq 1 ]] && printf 'Return corrected edits in the required JSON format; the current file above already contains the edits that were applied.' || printf 'Return corrected complete files in the required JSON format.')"
    fi
    response="$tmp/round-$round.json"
    answer="$tmp/round-$round.txt"
    _ai_request "$provider" "$round" "$system" "$message" "$answer" "$tmp" "$offline" \
      || _fail 'AI provider request failed'
    if ! jq -e . "$answer" > "$response" 2>/dev/null; then
      feedback='The response was not valid JSON. Return only the required JSON object with complete file contents.'
      round=$((round + 1))
      continue
    fi
    check_log="$tmp/check-$round.log"
    if [[ "$skin" -eq 1 ]]; then
      # Edits apply to the staged file; it keeps the edits of earlier rounds that applied.
      mkdir -p "$(dirname "$stage_dir/$ui_target")"
      if ! python3 "$GRACE/lib/edits.py" apply "$response" "$stage_dir/$ui_target" "$ui_target" > "$check_log" 2>&1; then
        feedback="The edits were not applied:
$(cat "$check_log")"
        round=$((round + 1))
        continue
      fi
      if (_ui_check "$project" "$stage_dir/ui" "$skin_page" 1) > "$check_log" 2>&1; then
        check_passed=1
        break
      fi
      feedback="$(grep -v -e ': skip: ' -e ': note: ' "$check_log" | tail -n 40)"
      [[ -n "$feedback" ]] || feedback='grace ui --check failed without diagnostics.'
      round=$((round + 1))
      continue
    fi
    if ! _prompt_stage_response "$response" "$stage_dir" "$ui_target" "$file_target"; then
      feedback='The response must be a JSON object containing only allowed relative file paths and complete string contents.'
      round=$((round + 1))
      continue
    fi
    if [[ "$accept_scope" -eq 1 ]]; then
      check_args=(--accept-scope)
    fi
    if [[ "$file_target" -eq 1 ]]; then
      if (cd "$stage_dir" && GRACE_LIB="$GRACE/lib" bash "./$target_check") > "$check_log" 2>&1; then
        check_passed=1
        break
      fi
    elif (cd "$stage_root" && GRACE_DOMAINS="$tmp" ./grace check ${check_args[@]+"${check_args[@]}"} "$project") > "$check_log" 2>&1; then
      check_passed=1
      break
    fi
    feedback="$(tail -n 40 "$check_log")"
    [[ -n "$feedback" ]] || feedback='The check failed without diagnostics.'
    round=$((round + 1))
  done
  if [[ "$check_passed" -ne 1 ]]; then
    [[ "$skin" -ne 1 || ! -s "$check_log" ]] || grep -v -e ': skip: ' -e ': note: ' "$check_log" | tail -n 20 >&2
    _fail "$([[ "$file_target" -eq 1 ]] && printf '%s' "$target_check" || { [[ "$skin" -eq 1 ]] && printf 'ui check'; } || printf 'grace check') did not pass after $rounds rounds"
  fi

  diff_file="$tmp/proposal.diff"
  if diff -ruN "$original_dir" "$stage_dir" > "$diff_file"; then
    diff_status=0
  else
    diff_status=$?
  fi
  (( diff_status <= 1 )) || _fail 'could not create the proposed diff'
  cat "$diff_file"
  [[ -s "$diff_file" ]] || return 0
  if [[ "$yes" -ne 1 ]]; then
    if [[ ! -t 0 ]]; then
      _error 'changes were not applied; review the diff and rerun with --yes'
      return 1
    fi
    printf 'Apply these checked changes? [y/N] ' >&2
    if ! IFS= read -r answer_confirm; then answer_confirm=""; fi
    [[ "$answer_confirm" =~ ^[Yy]$ ]] || { _error 'changes were not applied'; return 1; }
  fi
  if [[ "$skin" -eq 1 ]]; then
    _prompt_apply_file "$original_dir" "$stage_dir" "$ui_target"
    # The operator add-on makes the template live where the domain runs; otherwise it is applied to the files.
    if declare -F _ops_ui_applied >/dev/null; then
      _ops_ui_applied "$project" "$ui_target"
    else
      printf '%s: applied\n' "$ui_target" >&2
    fi
    return 0
  fi
  _prompt_apply_response "$response" "$original_dir" "$stage_dir" "$ui_target" "$file_target"
}

_usage_no_extra() {
  [[ $# -eq 0 ]] || _usage_error "unexpected argument: $1"
}

[[ $# -gt 0 ]] || _usage_error 'missing command'
cmd="$1"
shift

if [[ "$cmd" == "-h" || "$cmd" == "--help" || "$cmd" == "help" ]]; then
  [[ $# -eq 0 ]] || _usage_error "help takes no arguments"
  usage
  exit 0
fi
if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  [[ $# -eq 1 ]] || _usage_error "help takes no additional arguments"
  usage
  exit 0
fi

case "$cmd" in
  projects)
    _usage_no_extra "$@"
    _projects
    ;;

  files)
    [[ $# -eq 1 ]] || _usage_error "usage: grace files <project>"
    project="$1"
    list="$(_project_files "$project")" || _fail "unknown project: $project"
    printf '%s\n' "$list"
    ;;

  check)
    accept_scope=0
    offline=0
    project=""
    for arg in "$@"; do
      case "$arg" in
        --accept-scope) accept_scope=1 ;;
        --offline) offline=1 ;;
        -*) _usage_error "usage: grace check [--accept-scope] [--offline] <project>" ;;
        *) [[ -z "$project" ]] || _usage_error "usage: grace check [--accept-scope] [--offline] <project>"; project="$arg" ;;
      esac
    done
    [[ -n "$project" ]] || _usage_error "usage: grace check [--accept-scope] [--offline] <project>"
    project_dir="$(_project_dir "$project")" || _fail "unknown project: $project"
    _need find
    _no_client_go "$project_dir"
    _archetype_check "$project_dir" || _fail "archetype check failed for $project"
    if [[ "$offline" -eq 1 ]]; then
      [[ -f "$project_dir/contract/spec.go" ]] || _fail "$project has no contract/spec.go"
      printf 'check\t%s\toffline ok (the full check runs with grace check %s)\n' "$project" "$project"
      exit 0
    fi
    _need curl
    _build_ping || _fail "the build service is unavailable at ${BUILD_URL%/build}"
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    _project_files "$project" > "$tmp/files" || _fail "could not list files for $project"
    spec_rel="$(sed -n '/^contract\/spec\.go$/p' "$tmp/files")"
    [[ -n "$spec_rel" ]] || _fail "file inventory for $project is missing contract/spec.go"
    spec="$project_dir/$spec_rel"
    workflow_arg=()
    workflow_rel="$(sed -n '/^contract\/workflow\.go$/p' "$tmp/files")"
    if [[ -n "$workflow_rel" ]]; then
      workflow_arg=(-F "workflow=@$project_dir/$workflow_rel")
    fi
    accept_scope_arg=()
    if [[ "$accept_scope" -eq 1 ]]; then
      accept_scope_arg=(-F "accept_scope=1")
    fi
    code="$(_build_curl -sN -X POST -F "spec=@$spec" -F "path=grace/$project/contract/spec.go" -F "check=1" \
      ${accept_scope_arg[@]+"${accept_scope_arg[@]}"} \
      ${workflow_arg[@]+"${workflow_arg[@]}"} \
      -D "$tmp/headers" -o "$tmp/log" -w '%{http_code}' "$BUILD_URL")" || true
    _build_refused "$code" "$tmp/headers"
    grep -aq 'Check passed' "$tmp/log" || {
      _error 'check failed'
      grep -avE -e '^PHASE:' -e '^---[A-Z0-9_]+---' "$tmp/log" | tail -25 >&2 || true
      exit 1
    }
    ;;

  lint)
    # grace lint [--accept-scope] <project>: the build service's lint (check=lint). It is free and accepts anonymous
    # requests, so a fork's pull request can lint without a secret; the token, when there is one, is sent as usual.
    project="" lint_args=()
    [[ "${GRACE_ACCEPT_SCOPE:-0}" != 1 ]] || lint_args=(-F "accept_scope=1")
    for arg in "$@"; do
      case "$arg" in
        --accept-scope) lint_args=(-F "accept_scope=1") ;;
        -*) _usage_error 'usage: grace lint [--accept-scope] <project>' ;;
        *) [[ -z "$project" ]] || _usage_error 'usage: grace lint [--accept-scope] <project>'; project="$arg" ;;
      esac
    done
    [[ -n "$project" ]] || _usage_error 'usage: grace lint [--accept-scope] <project>'
    project_dir="$(_project_dir "$project")" || _fail "unknown project: $project"
    _need curl find
    _no_client_go "$project_dir"
    [[ -f "$project_dir/contract/spec.go" ]] || _fail "$project has no contract/spec.go"
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    workflow_arg=()
    if [[ -f "$project_dir/contract/workflow.go" ]]; then
      workflow_arg=(-F "workflow=@$project_dir/contract/workflow.go")
    fi
    code="$(_build_curl -sN -X POST -F "spec=@$project_dir/contract/spec.go" -F "path=grace/$project/contract/spec.go" \
      -F "check=lint" ${workflow_arg[@]+"${workflow_arg[@]}"} ${lint_args[@]+"${lint_args[@]}"} \
      -D "$tmp/headers" -o "$tmp/log" -w '%{http_code}' "$BUILD_URL")" || true
    [[ -n "$code" && "$code" != 000 ]] || _fail "the build service is unavailable at ${BUILD_URL%/build}"
    if [[ "$code" == 401 && -z "${GRACE_TOKEN:-}" ]]; then
      _fail 'this build service does not lint anonymously (HTTP 401): set GRACE_TOKEN or ~/.config/grace/token'
    fi
    _build_refused "$code" "$tmp/headers"
    if [[ "$code" != 200 ]] || ! grep -aqE 'Check passed|Lint passed' "$tmp/log"; then
      _error "lint failed (HTTP $code)"
      grep -avE -e '^PHASE:' -e '^---[A-Z0-9_]+---' "$tmp/log" | tail -25 >&2 || true
      exit 1
    fi
    printf 'lint\t%s\tok\n' "$project"
    ;;

  build)
    # grace build [--out <dir>] [--arch amd64|arm64] <project>: build the domain and write a release folder (the
    # layout grace launch and grace update read), verified like any other release before it is kept.
    build_usage='usage: grace build [--accept-scope] [--out <dir>] [--arch amd64|arm64] <project>'
    out="" arch="${TARGET_ARCH:-}" project="" accept_scope="${GRACE_ACCEPT_SCOPE:-0}"
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --accept-scope) accept_scope=1; shift ;;
        --out) [[ $# -ge 2 ]] || _usage_error "$build_usage"; out="$2"; shift 2 ;;
        --arch) [[ $# -ge 2 ]] || _usage_error "$build_usage"; arch="$2"; shift 2 ;;
        -*) _usage_error "$build_usage" ;;
        *) [[ -z "$project" ]] || _usage_error "$build_usage"; project="$1"; shift ;;
      esac
    done
    [[ -n "$project" ]] || _usage_error "$build_usage"
    case "$arch" in ''|amd64|arm64) ;; *) _usage_error '--arch must be amd64 or arm64' ;; esac
    project_dir="$(_project_dir "$project")" || _fail "unknown project: $project"
    _need curl tar ssh-keygen
    _no_client_go "$project_dir"
    out="${out:-$PWD/release}"
    mkdir -p "$out"
    [[ -z "$(ls -A "$out")" ]] || _fail "$out is not empty"
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    build_args=(-F "spec=@$project_dir/contract/spec.go" -F "path=grace/$project/contract/spec.go")
    [[ ! -f "$project_dir/contract/workflow.go" ]] || build_args+=(-F "workflow=@$project_dir/contract/workflow.go")
    [[ -z "$arch" ]] || build_args+=(-F "arch=$arch")
    [[ "$accept_scope" != 1 ]] || build_args+=(-F "accept_scope=1")
    printf 'build\t%s\tbuilding at %s\n' "$project" "${BUILD_URL%/build}" >&2
    # The build service runs one build per token at a time ("busy") and has a bounded queue ("queue_full"); both answer 429
    # with Retry-After. Several repositories sharing an organisation token therefore wait their turn, for up to
    # GRACE_BUSY_WAIT seconds (default 1800; 0 fails at once).
    busy_wait="${GRACE_BUSY_WAIT:-1800}"
    [[ "$busy_wait" =~ ^[0-9]+$ ]] || _usage_error 'GRACE_BUSY_WAIT must be a number of seconds'
    busy_deadline=$((SECONDS + busy_wait))
    while :; do
      code="$(_build_curl -sS -N -X POST "${build_args[@]}" -D "$tmp/headers" -o "$tmp/stream" -w '%{http_code}' "$BUILD_URL")" || true
      [[ -n "$code" && "$code" != 000 ]] || _fail "the build service is unavailable at ${BUILD_URL%/build}"
      [[ "$code" == 429 ]] || break
      hub_error="$(tr -d '\r' < "$tmp/headers" | awk 'tolower($1) == "x-hub-error:" {print $2; exit}')"
      [[ "$hub_error" == busy || "$hub_error" == queue_full ]] || break
      retry="$(tr -d '\r' < "$tmp/headers" | awk 'tolower($1) == "retry-after:" {print $2; exit}')"
      [[ "$retry" =~ ^[0-9]+$ && "$retry" -gt 0 ]] || retry=30
      [[ "$retry" -le 60 ]] || retry=60
      [[ $((SECONDS + retry)) -le "$busy_deadline" ]] || break
      printf 'build\t%s\tbuild service %s; retrying in %ss\n' "$project" "${hub_error/_/ }" "$retry" >&2
      sleep "$retry"
    done
    _build_refused "$code" "$tmp/headers"
    # The stream is the build log, then the signature line and the bundle after the start line. The markers are
    # read by their last part (---BUILD_FAILED---, @@@BUNDLE_SIGNATURE@@@, @@@BUNDLE_START@@@); a prefix before it
    # (@@@<NAME>_BUNDLE_START@@@) is allowed.
    if grep -aqE -e '^---([A-Z0-9]+_)?BUILD_FAILED---' "$tmp/stream"; then
      _error 'build failed'
      grep -avE -e '^---[A-Z0-9_]+---' -e '^PHASE:' "$tmp/stream" | tail -30 >&2 || true
      exit 1
    fi
    [[ "$code" == 200 ]] || _fail "the build failed (HTTP $code)"
    marker="$(grep -aobE -e '^@@@([A-Z0-9]+_)?BUNDLE_START@@@' "$tmp/stream" | head -n 1 || true)"
    offset="${marker%%:*}"
    marker="${marker#*:}"
    [[ -n "$offset" && "$offset" =~ ^[0-9]+$ ]] || _fail 'the build service sent no bundle'
    sig_b64="$(head -c "$offset" "$tmp/stream" | grep -aE '^@@@([A-Z0-9]+_)?BUNDLE_SIGNATURE@@@ ' | tail -n 1 | cut -d' ' -f2 | tr -d '\r' || true)"
    [[ -n "$sig_b64" ]] || _fail 'the build service sent an unsigned bundle; a release must be signed'
    # The bundle starts after the marker and its newline.
    tail -c +$((offset + ${#marker} + 2)) "$tmp/stream" > "$out/$project.tar.gz"
    printf '%s' "$sig_b64" > "$tmp/sig.b64"
    { base64 -d < "$tmp/sig.b64" > "$out/$project.tar.gz.sig" 2>/dev/null || base64 -D < "$tmp/sig.b64" > "$out/$project.tar.gz.sig"; } ||
      _fail 'the bundle signature is malformed'
    src_dirs=()
    for d in contract ui data; do [[ -d "$project_dir/$d" ]] && src_dirs+=("$d"); done
    (cd "$project_dir" && COPYFILE_DISABLE=1 tar -h -czf "$out/$project-src.tar.gz" --exclude='xyz.*.gohtml' "${src_dirs[@]}") ||
      _fail "could not archive the domain files of $project"
    _release_verify "$out" "$tmp"
    _stack_compose "$project" "$REL_ID" "grace-$project" 8080 '' "$tmp/bundle/docker-compose.yml" > "$out/compose.yml"
    printf 'release\t%s\tbuild %s\t%s\n' "$project" "$REL_ID" "$out"
    ;;

  launch)
    # grace launch [--port <port>] <image|release-dir|release-url>: verify a release, then run it as the compose
    # project grace-<domain> with its own Postgres on a loopback port. grace launch --down <domain> stops it.
    launch_usage='usage: grace launch [--port <port>] <image|release-dir|release-url> | grace launch --down <domain>'
    port="" down=0 source=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --port) [[ $# -ge 2 ]] || _usage_error "$launch_usage"; port="$2"; shift 2 ;;
        --down) down=1; shift ;;
        -*) _usage_error "$launch_usage" ;;
        *) [[ -z "$source" ]] || _usage_error "$launch_usage"; source="$1"; shift ;;
      esac
    done
    [[ -n "$source" ]] || _usage_error "$launch_usage"
    [[ -z "$port" || "$port" =~ ^[0-9]+$ ]] || _usage_error '--port must be a number'
    launch_home="${GRACE_LAUNCH_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/grace/launch}"
    _need docker
    if [[ "$down" -eq 1 ]]; then
      [[ -z "$port" && "$source" =~ ^[a-z0-9][a-z0-9-]*$ ]] || _usage_error "$launch_usage"
      if [[ -f "$launch_home/$source/current/grace-stack.yml" ]]; then
        _stack_dc "$launch_home/$source/current" "$source" down --remove-orphans || _fail "could not stop $source"
      else
        _compose -p "grace-$source" down --remove-orphans || _fail "could not stop $source"
      fi
      printf 'down\t%s\t(data kept in volume grace-%s_pgdata)\n' "$source" "$source"
      exit 0
    fi
    _release_install "$source" "$launch_home"
    port="${port:-$(_stack_setting "$launch_home" "$REL_DOMAIN" PORT)}"
    port="${port:-8080}"
    _stack_switch "$launch_home" "$REL_DOMAIN" "$REL_ID" "grace-$REL_DOMAIN" "$port" ''
    printf 'launch\t%s\tbuild %s\n' "$REL_DOMAIN" "$REL_ID"
    _stack_url "grace-$REL_DOMAIN" "$port" ''
    ;;

  update)
    # grace update <domain> [--from <release-url|dir>] [--host-dir <dir>]: keep a server on the latest release. Fetch
    # it, verify its signature (and GitHub provenance when gh is installed), stage it next to the running one and
    # switch; the previous release is kept for --rollback. A timer can run it.
    update_usage='usage: grace update <domain> [--from <release-url|dir>] [--host-dir <dir>] [--port <port>] [--edge <network>] [--attest-repo <owner/repo>] [--require-attestation] | grace update <domain> --rollback [--host-dir <dir>]'
    [[ $# -ge 1 && "$1" =~ ^[a-z0-9][a-z0-9-]*$ ]] || _usage_error "$update_usage"
    domain="$1"
    shift
    from="" host_dir="${BUCKYSOAP_HOME:-$HOME/buckysoap}" port="" edge="" edge_set=0 attest_repo="" require_attest=0 rollback=0
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --from) [[ $# -ge 2 ]] || _usage_error "$update_usage"; from="$2"; shift 2 ;;
        --host-dir) [[ $# -ge 2 ]] || _usage_error "$update_usage"; host_dir="$2"; shift 2 ;;
        --port) [[ $# -ge 2 && "$2" =~ ^[0-9]+$ ]] || _usage_error "$update_usage"; port="$2"; shift 2 ;;
        --edge) [[ $# -ge 2 && "$2" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || _usage_error "$update_usage"; edge="$2"; edge_set=1; shift 2 ;;
        --attest-repo) [[ $# -ge 2 && "$2" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || _usage_error "$update_usage"; attest_repo="$2"; shift 2 ;;
        --require-attestation) require_attest=1; shift ;;
        --rollback) rollback=1; shift ;;
        *) _usage_error "$update_usage" ;;
      esac
    done
    host_dir="${host_dir%/}"
    [[ ! -f "$host_dir/$domain/docker-compose.yml" ]] ||
      _fail "$host_dir/$domain holds a stack grace update does not manage; use another --host-dir"
    _need docker
    [[ -n "$port" ]] || port="$(_stack_setting "$host_dir" "$domain" PORT)"
    port="${port:-8080}"
    [[ "$edge_set" -eq 1 ]] || edge="$(_stack_setting "$host_dir" "$domain" EDGE)"
    prefix="grace-$domain"
    [[ -z "$edge" ]] || prefix="$domain"
    if [[ "$rollback" -eq 1 ]]; then
      [[ -z "$from$attest_repo" && "$require_attest" -eq 0 ]] || _usage_error "$update_usage"
      previous="$(readlink "$host_dir/$domain/previous" 2>/dev/null || true)"
      [[ -n "$previous" && -f "$host_dir/$domain/$previous/grace-stack.yml" ]] || _fail "$domain has no previous release to roll back to"
      current="$(readlink "$host_dir/$domain/current" 2>/dev/null || true)"
      _stack_switch "$host_dir" "$domain" "${previous##*/}" "$prefix" "$port" "$edge"
      printf 'rollback\t%s\tbuild %s (was %s)\n' "$domain" "${previous##*/}" "${current##*/}"
      _stack_url "$prefix" "$port" "$edge"
      exit 0
    fi
    from="${from:-https://api.github.com/repos/${GRACE_ORG:-BuckysoapXYZ}/$domain/releases/latest}"
    [[ -n "$attest_repo" ]] || attest_repo="$(_release_repo "$from")"
    # A release whose tag is the running one is not downloaded again.
    case "$from" in
      http://*.tar.gz|https://*.tar.gz) ;;
      http://*|https://*)
        _need python3
        meta="$(mktemp)"
        if _release_meta "$(_release_api_url "$from")" "$meta" 2>/dev/null; then
          tag="$(_release_tag "$meta" 2>/dev/null || true)"
          if [[ -n "$tag" && -f "$host_dir/$domain/current/TAG" && "$(cat "$host_dir/$domain/current/TAG")" == "$tag" ]]; then
            rm -f "$meta"
            printf 'update\t%s\tup to date (%s)\n' "$domain" "$tag"
            exit 0
          fi
        fi
        rm -f "$meta"
        ;;
    esac
    _release_install "$from" "$host_dir" "$domain"
    if [[ -f "$REL_DIR/release/.release.json" ]]; then
      _release_tag "$REL_DIR/release/.release.json" > "$REL_DIR/TAG" 2>/dev/null || true
    fi
    REL_BUNDLE="$REL_DIR/release/$(basename "$REL_BUNDLE")"
    _release_attest "$REL_DIR/release" "$attest_repo" "$require_attest"
    if [[ -f "$REL_DIR/release/sbom.spdx.json" ]]; then
      grep -q '"spdxVersion"' "$REL_DIR/release/sbom.spdx.json" || _fail 'refusing the release: sbom.spdx.json is not an SPDX document'
    else
      _error "warning: the release of $domain has no sbom.spdx.json"
    fi
    if [[ "$(readlink "$host_dir/$domain/current" 2>/dev/null || true)" == "releases/$REL_ID" ]]; then
      printf 'update\t%s\tup to date (build %s)\n' "$domain" "$REL_ID"
      exit 0
    fi
    _stack_switch "$host_dir" "$domain" "$REL_ID" "$prefix" "$port" "$edge"
    printf 'update\t%s\tbuild %s\n' "$domain" "$REL_ID"
    _stack_url "$prefix" "$port" "$edge"
    ;;

  reforge)
    [[ $# -ge 1 ]] || _usage_error 'usage: grace reforge <project|all> ...'
    targets=()
    for target in "$@"; do
      if [[ "$target" == all ]]; then
        while IFS= read -r target; do targets+=("$target"); done < <(_projects)
      else
        _project_dir "$target" >/dev/null || _fail "unknown project: $target"
        targets+=("$target")
      fi
    done
    for target in ${targets[@]+"${targets[@]}"}; do
      _reforge "$(_project_dir "$target")"
    done
    ;;

  agents)
    [[ $# -ge 1 ]] || _usage_error 'usage: grace agents <project|all> ...'
    targets=()
    for target in "$@"; do
      if [[ "$target" == all ]]; then
        while IFS= read -r target; do targets+=("$target"); done < <(_projects)
      else
        _project_dir "$target" >/dev/null || _fail "unknown project: $target"
        targets+=("$target")
      fi
    done
    for target in ${targets[@]+"${targets[@]}"}; do
      _agents "$(_project_dir "$target")"
    done
    ;;

  graph)
    [[ $# -eq 1 ]] || _usage_error "usage: grace graph <project>"
    project="$1"
    spec="$(_project_spec "$project")" || _fail "unknown project: $project"
    project_dir="$(dirname "$(dirname "$spec")")"
    _need curl
    _build_ping || _fail "the build service is unavailable at ${BUILD_URL%/build}"
    tmp="$(mktemp -d)" || _fail "could not create temporary directory"
    trap 'rm -rf "$tmp"' EXIT
    workflow_arg=()
    if [[ -f "$project_dir/contract/workflow.go" ]]; then
      workflow_arg=(-F "workflow=@$project_dir/contract/workflow.go")
    fi
    if ! code="$(_build_curl -sS -X POST -F "spec=@$spec" -F "path=grace/$project/contract/spec.go" \
      ${workflow_arg[@]+"${workflow_arg[@]}"} \
      -D "$tmp/headers" -o "$tmp/report" -w '%{http_code}' "${BUILD_URL%/build}/graph" 2>/dev/null)"; then
      _fail "graph request failed for $project"
    fi
    _build_refused "$code" "$tmp/headers"
    [[ "$code" == 200 ]] || _fail "graph failed (HTTP $code): $(tr '\n' ' ' < "$tmp/report")"
    cat "$tmp/report"
    rm -rf "$tmp"
    trap - EXIT
    ;;

  ui)
    # grace ui --check [--static] [--page XxxPage] [--dir <ui-dir>] <domain>: check ui/ (docs/agents.md). Without
    # --check, ui is the operator add-on's (it makes ui/ live where the domain runs).
    ui_usage='usage: grace ui --check [--static] [--page <Page>] [--dir <ui-dir>] <domain>'
    if declare -F _ops_ui >/dev/null && [[ " $* " != *" --check "* ]]; then
      _ops_ui "$@"
      exit $?
    fi
    check_only=0 static_only=0 check_page="" check_dir=""
    while [[ $# -gt 0 && "$1" == --* ]]; do
      case "$1" in
        --check) check_only=1 ;;
        --static) static_only=1 ;;
        --page) [[ $# -ge 2 ]] || _usage_error "$ui_usage"; check_page="$2"; shift ;;
        --dir) [[ $# -ge 2 ]] || _usage_error "$ui_usage"; check_dir="$2"; shift ;;
        *) _usage_error "$ui_usage" ;;
      esac
      shift
    done
    [[ "$check_only" -eq 1 && $# -eq 1 ]] || _usage_error "$ui_usage"
    check_project_dir="$(_project_dir "$1")" || _fail "unknown project: $1"
    _ui_check "$1" "${check_dir:-$check_project_dir/ui}" "$check_page" "$((1 - static_only))" || exit 1
    ;;

  prompt)
    _prompt "$@"
    ;;

  man)
    _usage_no_extra "$@"
    _need man
    exec man -M "$GRACE/man" grace
    ;;

  *)
    if declare -F _ops_command >/dev/null; then
      _ops_command "$cmd" "$@"
      exit $?
    fi
    _usage_error "unknown command: $cmd"
    ;;
esac
