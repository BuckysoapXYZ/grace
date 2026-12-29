#!/usr/bin/env bash
# try.sh <example>: run a buckysoap example on this computer, for people who have never used Docker.
#
#   curl -fsSL https://raw.githubusercontent.com/BuckysoapXYZ/grace/v1/try.sh | bash -s dvdrental
#
# Checks that Docker is installed and running, installs or updates grace in ~/grace from the GitHub tarball (no git
# needed), then runs `~/grace/grace launch --port <port> https://github.com/BuckysoapXYZ/<example>/releases/latest`,
# which verifies the release signature before anything starts. The examples and their ports: dvdrental 8080,
# grow 8081, dine 8082. Stop one with `~/grace/grace launch --down <example>`; its data is kept.
#
# Environment (for testing): GRACE_DIR (default ~/grace), GRACE_REF (default v1), GRACE_TARBALL (default the
# GitHub tarball of GRACE_REF), TRY_RELEASES (default https://github.com/BuckysoapXYZ).
set -euo pipefail

GRACE_DIR="${GRACE_DIR:-$HOME/grace}"
GRACE_REF="${GRACE_REF:-v1}"
GRACE_TARBALL="${GRACE_TARBALL:-https://github.com/BuckysoapXYZ/grace/archive/refs/tags/$GRACE_REF.tar.gz}"
TRY_RELEASES="${TRY_RELEASES:-https://github.com/BuckysoapXYZ}"

# The whole script is one function, so bash reads it completely before running anything: under `curl | bash`
# the rest of the script is still on stdin, and no command may read it.
stop() {
    printf '\n%s\n\n' "$*" >&2
    exit 1
}

stage=""

main() {
    local example="${1:-}" port parent tool
    case "$example" in
        dvdrental) port=8080 ;;
        grow) port=8081 ;;
        dine) port=8082 ;;
        *) stop "Unknown example \"$example\". Choose one of: dvdrental, grow, dine." ;;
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
    command -v python3 >/dev/null 2>&1 && python3 -c 'import sys' >/dev/null 2>&1 ||
        stop "python3 is missing. Install it (for example: sudo apt install python3), then paste the command again."
    for tool in curl tar ssh-keygen; do
        command -v "$tool" >/dev/null 2>&1 || stop "$tool is missing. Install it, then paste the command again."
    done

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
    rm -rf "$stage"

    # 4. Fetch, verify and start the example.
    printf 'Starting %s (the first start downloads about 100 MB and takes a few minutes)...\n' "$example"
    "$GRACE_DIR/grace" launch --port "$port" "$TRY_RELEASES/$example/releases/latest" </dev/null ||
        stop "$example did not start. Paste the command again; if it fails twice, open an issue at https://github.com/BuckysoapXYZ/$example/issues with the lines above."

    printf '\n%s is running. Open http://localhost:%s\n' "$example" "$port"
    printf 'To stop it, paste: ~/grace/grace launch --down %s  (your data is kept for next time)\n\n' "$example"
}

main "$@"
