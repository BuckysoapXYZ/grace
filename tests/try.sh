#!/usr/bin/env bash
# try.sh: tests of grace/try.sh with a throwaway HOME, a stub docker and a grace tarball whose
# `grace` only records its arguments. Run as `curl | bash -s` would (the script on stdin). Needs python3, curl and
# tar; no network, Docker or build service.
set -euo pipefail
unset GRACE_TOKEN BUCKYSOAP_TOKEN GRACE_TOKEN_FILE GRACE_CONFIG_DIR GRACE_ACCEPT_SCOPE TRY_ACCEPT_SCOPE

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export HOME="$work/home"
mkdir -p "$HOME" "$work/bin" "$work/src/grace-1" \
  "$work/source/grow-main/contract" "$work/source/grow-main/.github/workflows" \
  "$work/source/dvdrental-main/contract" "$work/source/farm-main/contract"

cat > "$work/bin/docker" <<'SH'
#!/usr/bin/env bash
[[ "${DOCKER_DOWN:-0}" != 1 ]] || exit 1
exit 0
SH
cat > "$work/src/grace-1/grace" <<'SH'
#!/usr/bin/env bash
case "$1" in
  build)
    printf '%s\n' "$@" > "$HOME/build.args"
    printf '%s\n' "$GRACE_DOMAINS" > "$HOME/build.domains"
    printf '%s\n' "$GRACE_ACCEPT_SCOPE" > "$HOME/build.accept_scope"
    [[ -f "$GRACE_DOMAINS/$4/contract/spec.go" ]] || exit 90
    [[ "${BUILD_FAIL:-0}" != 1 ]] || exit 1
    mkdir -p "$3"
    ;;
  launch)
    printf '%s\n' "$@" > "$HOME/launch.args"
    cat > "$HOME/launch.stdin"
    [[ "${LAUNCH_FAIL:-0}" != 1 ]]
    ;;
esac
SH
chmod +x "$work/bin/docker" "$work/src/grace-1/grace"
tar -czf "$work/grace.tar.gz" -C "$work/src" grace-1
printf 'package contract\n' > "$work/source/grow-main/contract/spec.go"
printf 'package contract\n' > "$work/source/dvdrental-main/contract/spec.go"
printf 'package contract\n' > "$work/source/farm-main/contract/spec.go"
cat > "$work/source/grow-main/.github/workflows/ci.yml" <<'YAML'
with:
  domain: grow
  accept-scope: true # the contract publishes up/shared scopes
YAML
tar -czf "$work/grow.tar.gz" -C "$work/source" grow-main
tar -czf "$work/dvdrental.tar.gz" -C "$work/source" dvdrental-main
tar -czf "$work/farm.tar.gz" -C "$work/source" farm-main
for example in grow dvdrental farm; do
  mkdir -p "$work/sources/$example/archive/refs/heads"
  cp "$work/$example.tar.gz" "$work/sources/$example/archive/refs/heads/main.tar.gz"
done

base_path="/usr/bin:/bin:/usr/sbin:/sbin"
export GRACE_TARBALL="file://$work/grace.tar.gz" TRY_RELEASES="file://$work/releases"
export TRY_SOURCES="file://$work/sources"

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

run 1 grow
grep -q 'No build token found' "$work/out" || fail 'no-token message'
grep -q 'TRY_PREBUILT=1' "$work/out" || fail 'no-token prebuilt instructions'
[[ ! -e "$HOME/grace" ]] || fail 'no-token run downloaded or installed grace'
printf 'ok\tbuild token required before downloads\n'

run 0 grow GRACE_TOKEN=test-build-token
[[ -x "$HOME/grace/grace" && -f "$HOME/grace/.installed-by-try" ]] || fail 'grace not installed in ~/grace'
[[ "$(sed -n '1p' "$HOME/build.args")" == build && "$(sed -n '2p' "$HOME/build.args")" == --out ]] ||
  fail 'grace build was not called with --out'
build_out="$(sed -n '3p' "$HOME/build.args")"
[[ "$(sed -n '4p' "$HOME/build.args")" == grow ]] || fail 'grace build project'
[[ "$(sed -n '1p' "$HOME/launch.args")" == launch && "$(sed -n '2p' "$HOME/launch.args")" == --port &&
   "$(sed -n '3p' "$HOME/launch.args")" == 8081 && "$(sed -n '4p' "$HOME/launch.args")" == "$build_out" ]] ||
  fail 'launch did not use the freshly built release'
[[ -f "$(cat "$HOME/build.domains")/grow/contract/spec.go" ]] && fail 'build domain staging directory was not cleaned'
[[ ! -s "$HOME/launch.stdin" ]] || fail 'grace launch could read the rest of the piped script'
grep -q 'Building grow on buckysoap.xyz' "$work/out" || fail 'build progress message'
[[ "$(cat "$HOME/build.accept_scope")" == 1 ]] || fail 'grow CI scope acceptance not passed to build'
grep -q "grow's contract shares some records with a mesh" "$work/out" || fail 'grow scope acceptance notice'
grep -q 'Open http://localhost:8081' "$work/out" || fail 'URL not printed'
grep -q 'grace launch --down grow' "$work/out" || fail 'stop hint not printed'
printf 'ok\tinstall, build and launch (grow on 8081)\n'

run 0 farm GRACE_TOKEN=test-build-token
[[ "$(sed -n '4p' "$HOME/build.args")" == farm ]] || fail 'farm build project'
[[ "$(sed -n '3p' "$HOME/launch.args")" == 8083 ]] || fail 'farm launch port'
grep -q 'Building farm on buckysoap.xyz' "$work/out" || fail 'farm build progress message'
printf 'ok\tinstall, build and launch (farm on 8083)\n'

run 0 grow GRACE_TOKEN=test-build-token TRY_ACCEPT_SCOPE=0
[[ "$(cat "$HOME/build.accept_scope")" == 0 ]] || fail 'TRY_ACCEPT_SCOPE=0 did not override grow CI'
run 0 dvdrental GRACE_TOKEN=test-build-token TRY_ACCEPT_SCOPE=1
[[ "$(cat "$HOME/build.accept_scope")" == 1 ]] || fail 'TRY_ACCEPT_SCOPE=1 did not enable dvdrental scopes'
run 0 grow GRACE_TOKEN=test-build-token GRACE_ACCEPT_SCOPE=0
[[ "$(cat "$HOME/build.accept_scope")" == 0 ]] || fail 'explicit GRACE_ACCEPT_SCOPE was not respected'
printf 'ok\tscope acceptance defaults and overrides\n'

mkdir -p "$HOME/.config/grace"
printf 'test-build-token\n' > "$HOME/.config/grace/token"
chmod 644 "$HOME/.config/grace/token"
rm -rf "$HOME/grace"
run 1 grow
grep -q 'must be 600' "$work/out" || fail 'insecure token file warning'
[[ ! -e "$HOME/grace" ]] || fail 'insecure token file allowed downloads'
chmod 600 "$HOME/.config/grace/token"
run 0 grow
grep -q '^build$' "$HOME/build.args" || fail 'secure token file did not allow build'
printf 'ok\tsecure token file accepted; insecure token file refused\n'

rm -rf "$HOME/.config/grace"
touch "$HOME/grace/stale-file"
run 0 dine TRY_PREBUILT=1
[[ ! -e "$HOME/grace/stale-file" ]] || fail 'update kept the old ~/grace'
[[ "$(tr '\n' ' ' < "$HOME/launch.args")" == "launch --port 8082 file://$work/releases/dine/releases/latest " ]] || fail 'dine prebuilt args'
[[ -z "$(find "$HOME" -maxdepth 1 -name '.grace-try.*')" ]] || fail 'staging folder left behind'
printf 'ok\tprebuilt opt-out updates ~/grace\n'

rm -f "$HOME/launch.args"
run 1 dvdrental GRACE_TOKEN=test-build-token BUILD_FAIL=1
grep -q 'build of dvdrental failed' "$work/out" || fail 'build failure message'
[[ "$(cat "$HOME/build.accept_scope")" == 0 ]] || fail 'dvdrental unexpectedly accepted scopes by default'
[[ ! -e "$HOME/launch.args" ]] || fail 'launched after a failed build'
printf 'ok\tbuild failure stops before launch\n'

rm -f "$HOME/launch.args"
run 1 dvdrental GRACE_TOKEN=test-build-token LAUNCH_FAIL=1
grep -q 'dvdrental did not start' "$work/out" || fail 'launch failure message'
printf 'ok\tlaunch failure reported\n'

rm -rf "$HOME/grace"
mkdir "$HOME/grace"
touch "$HOME/grace/mine"
run 1 dvdrental GRACE_TOKEN=test-build-token
grep -q 'was not created by this script' "$work/out" || fail 'foreign ~/grace message'
[[ -f "$HOME/grace/mine" ]] || fail 'foreign ~/grace touched'
printf 'ok\ta foreign ~/grace is left alone\n'

# Neither try.sh nor grace needs Node: no node, npm or npx anywhere in them.
if grep -nwE 'node|nodejs|npm|npx' "$root/try.sh" "$root/grace"; then fail 'try.sh or grace calls Node'; fi
printf 'ok\tno Node\n'

printf 'try tests passed\n'
