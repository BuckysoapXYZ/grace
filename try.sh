#!/usr/bin/env bash
# try.sh <example>: build and run a buckysoap example on this computer, for people who have never used Docker.
#
#   curl -fsSL https://raw.githubusercontent.com/BuckysoapXYZ/grace/v1/try.sh | bash -s dvdrental
#
# Checks that Docker and a build token are available, installs or updates grace in ~/grace from the GitHub tarball
# (no git needed), downloads the example's current source and builds it on buckysoap.xyz (about four minutes), then
# verifies and runs the signed release. Set TRY_PREBUILT=1 to launch the latest published release instead. The
# examples and their ports: dvdrental 8080, grow 8081, dine 8082, farm 8083. TRY_ACCEPT_SCOPE=0/1 overrides the source
# workflow's accept-scope setting; an explicitly set GRACE_ACCEPT_SCOPE takes precedence. Stop one with
# `~/grace/grace launch --down <example>`; its data is kept.
#
# Environment (for testing): GRACE_DIR (default ~/grace), GRACE_REF (default v1), GRACE_TARBALL (default the
# GitHub tarball of GRACE_REF), TRY_SOURCES (default https://github.com/BuckysoapXYZ), TRY_SOURCE_REF (default main),
# TRY_RELEASES (default https://github.com/BuckysoapXYZ), TRY_PREBUILT (default 0), TRY_ACCEPT_SCOPE (default
# from the example's .github/workflows/ci.yml).
set -euo pipefail

GRACE_DIR="${GRACE_DIR:-$HOME/grace}"
GRACE_REF="${GRACE_REF:-v1}"
GRACE_TARBALL="${GRACE_TARBALL:-https://github.com/BuckysoapXYZ/grace/archive/refs/tags/$GRACE_REF.tar.gz}"
TRY_SOURCES="${TRY_SOURCES:-https://github.com/BuckysoapXYZ}"
TRY_SOURCE_REF="${TRY_SOURCE_REF:-main}"
TRY_RELEASES="${TRY_RELEASES:-https://github.com/BuckysoapXYZ}"

# The whole script is one function, so bash reads it completely before running anything: under `curl | bash`
# the rest of the script is still on stdin, and no command may read it.
stop() {
    printf '\n%s\n\n' "$*" >&2
    exit 1
}

token_file_mode() {
    stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null
}

has_build_token() {
    local file mode token
    local files=()
    [[ -n "${GRACE_TOKEN:-}" || -n "${BUCKYSOAP_TOKEN:-}" ]] && return 0
    [[ -n "${GRACE_TOKEN_FILE:-}" ]] && files+=("$GRACE_TOKEN_FILE")
    files+=("${GRACE_CONFIG_DIR:-$HOME/.config/grace}/token")
    for file in "${files[@]}"; do
        if [[ -L "$file" ]]; then
            printf 'grace: warning: ignoring %s: it is a symlink\n' "$file" >&2
            continue
        fi
        [[ -f "$file" ]] || continue
        mode="$(token_file_mode "$file")"
        case "$mode" in
            600|400) ;;
            *)
                printf 'grace: warning: ignoring %s: it has mode %s, it must be 600 (chmod 600 %s)\n' \
                    "$file" "$mode" "$file" >&2
                continue
                ;;
        esac
        token="$(tr -d '[:space:]' < "$file")"
        [[ -n "$token" ]] && return 0
    done
    return 1
}

stage=""

main() {
    local example="${1:-}" port parent tool source_url domains release accept_scope scope_accepted_by_source
    case "$example" in
        dvdrental) port=8080 ;;
        grow) port=8081 ;;
        dine) port=8082 ;;
        farm) port=8083 ;;
        *) stop "Unknown example \"$example\". Choose one of: dvdrental, grow, dine, farm." ;;
    esac

    # 1. Docker runs the app and its database.
    command -v docker >/dev/null 2>&1 ||
        stop "Docker is not installed. Install Docker Desktop from https://www.docker.com/products/docker-desktop/, open it once, then paste the command again."
    docker info </dev/null >/dev/null 2>&1 ||
        stop "Docker is installed but not running. Open Docker Desktop, wait until it says it is running, then paste the command again."

    # 2. grace needs python3 and curl. On a Mac without developer tools, /usr/bin/python3 is only a stub that asks to
    #    install them.
    if [[ "$(uname -s)" == Darwin ]] && ! xcode-select -p >/dev/null 2>&1; then
        xcode-select --install >/dev/null 2>&1 || true
        stop "Your Mac needs its free developer tools first. Click \"Install\" in the window that just opened (or run: xcode-select --install), wait until it finishes, then paste the command again."
    fi
    if ! command -v python3 >/dev/null 2>&1 || ! python3 -c 'import sys' >/dev/null 2>&1; then
        stop "python3 is missing. Install it (for example: sudo apt install python3), then paste the command again."
    fi
    for tool in curl tar ssh-keygen; do
        command -v "$tool" >/dev/null 2>&1 || stop "$tool is missing. Install it, then paste the command again."
    done
    if [[ "${TRY_PREBUILT:-0}" != 1 ]] && ! has_build_token; then
        stop "No build token found; a token is required to build $example. Request one at https://buckysoap.xyz/feedback, then export GRACE_TOKEN or save it in ~/.config/grace/token with mode 600. To launch the latest prebuilt release instead, use: curl -fsSL https://raw.githubusercontent.com/BuckysoapXYZ/grace/v1/try.sh | TRY_PREBUILT=1 bash -s $example"
    fi

    # 3. Install or update grace in ~/grace. A folder that grace did not create is never touched.
    if [[ -e "$GRACE_DIR" && ! -f "$GRACE_DIR/.installed-by-try" ]]; then
        stop "$GRACE_DIR already exists and was not created by this script. Move it away, or set GRACE_DIR to another folder, then paste the command again."
    fi
    parent="$(dirname "$GRACE_DIR")"
    mkdir -p "$parent"
    stage="$(mktemp -d "$parent/.grace-try.XXXXXX")"
    trap 'rm -rf "${stage:-}"' EXIT
    printf 'Downloading grace (%s)...\n' "$GRACE_REF"
    curl -fsSL "$GRACE_TARBALL" -o "$stage/grace.tar.gz" ||
        stop "Could not download grace from $GRACE_TARBALL. Check your internet connection, then paste the command again."
    mkdir "$stage/grace"
    tar -xzf "$stage/grace.tar.gz" -C "$stage/grace" --strip-components=1
    [[ -x "$stage/grace/grace" ]] || stop "The grace download is incomplete. Paste the command again in a minute."
    printf '%s\n' "$GRACE_REF" > "$stage/grace/.installed-by-try"
    if [[ -e "$GRACE_DIR" ]]; then
        mv "$GRACE_DIR" "$stage/old"
    fi
    mv "$stage/grace" "$GRACE_DIR"
    rm -rf "$stage/old"

    # 4. Build current source by default, or use the latest signed release when explicitly requested.
    if [[ "${TRY_PREBUILT:-0}" == 1 ]]; then
        release="$TRY_RELEASES/$example/releases/latest"
        printf 'Starting the latest prebuilt %s release...\n' "$example"
    else
        source_url="$TRY_SOURCES/$example/archive/refs/heads/$TRY_SOURCE_REF.tar.gz"
        domains="$stage/domains"
        release="$stage/release"
        mkdir -p "$domains/$example" "$stage/source"
        printf 'Downloading %s source (%s)...\n' "$example" "$TRY_SOURCE_REF"
        curl -fsSL "$source_url" -o "$stage/source.tar.gz" ||
            stop "Could not download $example source from $source_url. Check your internet connection, then paste the command again."
        tar -xzf "$stage/source.tar.gz" -C "$domains/$example" --strip-components=1 ||
            stop "Could not unpack $example source. Paste the command again."
        [[ -f "$domains/$example/contract/spec.go" ]] ||
            stop "The downloaded $example source is missing contract/spec.go. Check the source repository and try again."
        accept_scope=0
        scope_accepted_by_source=0
        if [[ -f "$domains/$example/.github/workflows/ci.yml" ]] &&
            grep -Eq '^[[:space:]]*accept-scope:[[:space:]]*true([[:space:]]*(#.*)?)?$' \
                "$domains/$example/.github/workflows/ci.yml"; then
            accept_scope=1
            scope_accepted_by_source=1
        fi
        if [[ -n "${TRY_ACCEPT_SCOPE+x}" ]]; then
            case "$TRY_ACCEPT_SCOPE" in
                0|1) accept_scope="$TRY_ACCEPT_SCOPE" ;;
                *) stop "TRY_ACCEPT_SCOPE must be 0 or 1." ;;
            esac
        fi
        if [[ -n "${GRACE_ACCEPT_SCOPE+x}" ]]; then
            accept_scope="$GRACE_ACCEPT_SCOPE"
        fi
        if [[ "$accept_scope" == 1 ]]; then
            if [[ "$scope_accepted_by_source" == 1 ]]; then
                printf "%s's contract shares some records with a mesh (up/shared scopes) when one is configured; its maintainers accept these scopes in their release build, so this build accepts them too.\n" \
                    "$example"
            else
                printf 'Accepting non-local mesh scopes for %s because an explicit override is set.\n' "$example"
            fi
        fi
        printf 'Building %s on buckysoap.xyz (about 4 minutes)...\n' "$example"
        GRACE_ACCEPT_SCOPE="$accept_scope" GRACE_DOMAINS="$domains" \
            "$GRACE_DIR/grace" build --out "$release" "$example" </dev/null ||
            stop "The build of $example failed. Review the build output above, then try again."
        printf 'Starting the signed %s build...\n' "$example"
    fi
    "$GRACE_DIR/grace" launch --port "$port" "$release" </dev/null ||
        stop "$example did not start. Paste the command again; if it fails twice, open an issue at https://github.com/BuckysoapXYZ/$example/issues with the lines above."

    printf '\n%s is running. Open http://localhost:%s\n' "$example" "$port"
    printf 'To stop it, paste: ~/grace/grace launch --down %s  (your data is kept for next time)\n\n' "$example"
}

main "$@"
