#!/usr/bin/env bash
# try.sh: tests of grace/try.sh with a throwaway HOME, a stub docker and a grace tarball whose
# `grace` only records its arguments. Run as `curl | bash -s` would (the script on stdin). Needs python3, curl and
# tar; no network, Docker or build service.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export HOME="$work/home"
mkdir -p "$HOME" "$work/bin" "$work/src/grace-1"

cat > "$work/bin/docker" <<'SH'
#!/usr/bin/env bash
[[ "${DOCKER_DOWN:-0}" != 1 ]] || exit 1
exit 0
SH
cat > "$work/src/grace-1/grace" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$HOME/launch.args"
cat > "$HOME/launch.stdin"
[[ "${LAUNCH_FAIL:-0}" != 1 ]]
SH
chmod +x "$work/bin/docker" "$work/src/grace-1/grace"
tar -czf "$work/grace.tar.gz" -C "$work/src" grace-1

base_path="/usr/bin:/bin:/usr/sbin:/sbin"
export GRACE_TARBALL="file://$work/grace.tar.gz" TRY_RELEASES="file://$work/releases"

fail() {
  printf 'FAIL\t%s\n' "$*" >&2
  exit 1
}

# run <expect-exit> <example> [env...]: pipe try.sh into bash like the README command; output in $work/out.
run() {
  local expect="$1" example="$2" status=0
  shift 2
  env PATH="$work/bin:$base_path" "$@" bash -s "$example" < "$root/try.sh" > "$work/out" 2>&1 || status=$?
  [[ "$status" -eq "$expect" ]] || { cat "$work/out" >&2; fail "try.sh $example exited $status, want $expect"; }
}

run 1 nosuch
grep -q 'Unknown example "nosuch"' "$work/out" || fail 'unknown example message'
[[ ! -e "$HOME/grace" ]] || fail 'unknown example installed grace'
printf 'ok\tunknown example refused\n'

if [[ ! -x /usr/bin/docker && ! -x /bin/docker ]]; then
  PATH="$base_path" bash -s grow < "$root/try.sh" > "$work/out" 2>&1 && fail 'ran without docker'
  grep -q 'Docker is not installed' "$work/out" || fail 'no-docker message'
  printf 'ok\tno docker: points to Docker Desktop\n'
fi

run 1 grow DOCKER_DOWN=1
grep -q 'Docker is installed but not running' "$work/out" || fail 'docker-down message'
printf 'ok\tdocker not running\n'

run 0 grow
[[ -x "$HOME/grace/grace" && -f "$HOME/grace/.installed-by-try" ]] || fail 'grace not installed in ~/grace'
[[ "$(cat "$HOME/launch.args")" == "launch --port 8081 file://$work/releases/grow/releases/latest" ]] ||
  fail "launch args: $(cat "$HOME/launch.args")"
[[ ! -s "$HOME/launch.stdin" ]] || fail 'grace launch could read the rest of the piped script'
grep -q 'Open http://localhost:8081' "$work/out" || fail 'URL not printed'
grep -q 'grace launch --down grow' "$work/out" || fail 'stop hint not printed'
printf 'ok\tinstall and launch (grow on 8081)\n'

touch "$HOME/grace/stale-file"
run 0 dine
[[ ! -e "$HOME/grace/stale-file" ]] || fail 'update kept the old ~/grace'
[[ "$(cat "$HOME/launch.args")" == "launch --port 8082 file://$work/releases/dine/releases/latest" ]] || fail 'dine args'
[[ -z "$(find "$HOME" -maxdepth 1 -name '.grace-try.*')" ]] || fail 'staging folder left behind'
printf 'ok\tupdate replaces ~/grace\n'

run 1 dvdrental LAUNCH_FAIL=1
grep -q 'dvdrental did not start' "$work/out" || fail 'launch failure message'
printf 'ok\tlaunch failure reported\n'

rm -rf "$HOME/grace"
mkdir "$HOME/grace"
touch "$HOME/grace/mine"
run 1 dvdrental
grep -q 'was not created by this script' "$work/out" || fail 'foreign ~/grace message'
[[ -f "$HOME/grace/mine" ]] || fail 'foreign ~/grace touched'
printf 'ok\ta foreign ~/grace is left alone\n'

# Neither try.sh nor grace needs Node: no node, npm or npx anywhere in them.
if grep -nwE 'node|nodejs|npm|npx' "$root/try.sh" "$root/grace"; then fail 'try.sh or grace calls Node'; fi
printf 'ok\tno Node\n'

printf 'try tests passed\n'
