#!/usr/bin/env bash
set -euo pipefail

SOURCE_GRACE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/grace-prompt-test.XXXXXX")"
# The fixture domain lives outside the workspace; GRACE_DOMAINS points grace at it.
mkdir -p "$TEST_ROOT/domains"
export GRACE_DOMAINS="$TEST_ROOT/domains"
GRACE_DIR="$TEST_ROOT/prompt-grace"
mkdir -p "$GRACE_DIR"
cp -p "$SOURCE_GRACE_DIR/grace" "$GRACE_DIR/grace"
cp -R "$SOURCE_GRACE_DIR/contract" "$SOURCE_GRACE_DIR/archetype" "$SOURCE_GRACE_DIR/lib" "$GRACE_DIR/"
PROJECT_DIR="$(mktemp -d "$GRACE_DOMAINS/prompt-test.XXXXXX")"
PROJECT="${PROJECT_DIR##*/}"

cleanup() {
  rm -rf "$TEST_ROOT" "$PROJECT_DIR"
}
trap cleanup EXIT

STUB_DIR="$TEST_ROOT/bin"
ANSWERS="$TEST_ROOT/answers"
UI_ANSWERS="$TEST_ROOT/ui-answers"
SCOPE_ANSWERS="$TEST_ROOT/scope-answers"
mkdir -p "$STUB_DIR" "$ANSWERS" "$UI_ANSWERS" "$PROJECT_DIR/contract"
mkdir -p "$SCOPE_ANSWERS"
printf 'package fixture\n' > "$PROJECT_DIR/contract/spec.go"
cp "$PROJECT_DIR/contract/spec.go" "$TEST_ROOT/original-spec.go"

cat > "$ANSWERS/round-1.json" <<'EOF'
{"contract/spec.go":"package fixture\n// INVALID\n"}
EOF
cat > "$ANSWERS/round-2.json" <<'EOF'
{"contract/spec.go":"package fixture\n// FIXED\n"}
EOF
cat > "$UI_ANSWERS/round-1.json" <<'EOF'
{"ui/shared/gohtml.sidebar.xyz":"<aside>UI_FIXTURE</aside>\n"}
EOF
cat > "$SCOPE_ANSWERS/round-1.json" <<'EOF'
{"contract/spec.go":"package fixture\n// Crop @xyz: mesh=\"shared\"\n"}
EOF


cat > "$STUB_DIR/curl" <<'EOF'
#!/bin/bash
config_mode=0
config_text=""
headers_file=""
output_file=""
spec_file=""
accept_scope=0
original_args="$*"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) config_mode=1; shift 2 ;;
    --output|-o) output_file="$2"; shift 2 ;;
    -D) headers_file="$2"; shift 2 ;;
    -F)
      case "$2" in
        spec=@*) spec_file="${2#spec=@}" ;;
        accept_scope=1) accept_scope=1 ;;
      esac
      shift 2
      ;;
    *)
      if [[ "$1" == */ping ]]; then printf 'pong'; exit 0; fi
      shift
      ;;
  esac
done

if [[ "$config_mode" -eq 1 ]]; then
  case " $original_args " in *fake-test-key*) exit 90 ;; esac
  while IFS= read -r line; do config_text="$config_text
$line"; done
  case "$config_text" in *'Authorization: Bearer fake-test-key'*) ;; *) exit 91 ;; esac
  case " $original_args " in *--noproxy*) ;; *) exit 92 ;; esac
  printf '%s' '{"choices":[{"message":{"content":"{\"contract/spec.go\":\"package fixture\\n// KEY_TRANSPORT\\n\"}"}}]}' > "$output_file"
  printf '200'
  exit 0
fi

[[ -n "$headers_file" && -n "$output_file" && -n "$spec_file" ]] || exit 93
status=200
scope_required=0
while IFS= read -r line; do
  case "$line" in
    *INVALID*) status=400 ;;
    *'@xyz: mesh='*) scope_required=1 ;;
  esac
done < "$spec_file"
if [[ "$scope_required" -eq 1 && "$accept_scope" -ne 1 ]]; then status=400; fi
printf 'HTTP/1.1 %s Test\r\n' "$status" > "$headers_file"
if [[ "$status" -eq 200 ]]; then
  printf 'Check passed\n' > "$output_file"
  printf '200'
else
  printf 'contract rejected\n' > "$output_file"
  printf '400'
fi
EOF
chmod +x "$STUB_DIR/curl"

expect_diff() {
  local expected="$1" output status
  shift
  if output="$(env PATH="$STUB_DIR:$PATH" GRACE_BUILD_URL=http://127.0.0.1:9973/build "$@" 2>&1)"; then
    status=0
  else
    status=$?
  fi
  [[ "$status" -eq 1 ]] || { printf 'prompt test: expected diff-only exit 1, got %s\n' "$status" >&2; return 1; }
  [[ "$output" == *"$expected"* ]] || { printf 'prompt test: expected output marker %s\n' "$expected" >&2; return 1; }
  [[ "$output" == *'changes were not applied'* ]] || { printf 'prompt test: missing non-interactive approval warning\n' >&2; return 1; }
}

expect_diff FIXED \
  "GRACE_AI=file:$ANSWERS" GRACE_AI_ROUNDS=2 \
  "$GRACE_DIR/grace" prompt "$PROJECT" 'retry after a failed check'
cmp -s "$PROJECT_DIR/contract/spec.go" "$TEST_ROOT/original-spec.go" || {
  printf 'prompt test: diff-only mode changed the source project\n' >&2
  exit 1
}

printf 'package fixture\n// FIXED\n' > "$TEST_ROOT/fixed-spec.go"
if output="$(env PATH="$STUB_DIR:$PATH" GRACE_BUILD_URL=http://127.0.0.1:9973/build \
  "GRACE_AI=file:$ANSWERS" GRACE_AI_ROUNDS=2 \
  "$GRACE_DIR/grace" prompt "$PROJECT" --yes 'apply the checked correction' 2>&1)"; then
  status=0
else
  status=$?
fi
[[ "$status" -eq 0 ]] && cmp -s "$PROJECT_DIR/contract/spec.go" "$TEST_ROOT/fixed-spec.go" || {
  printf 'prompt test: --yes did not apply the checked proposal (exit %s)\n%s\n' "$status" "$output" >&2
  exit 1
}

expect_diff UI_FIXTURE \
  "GRACE_AI=file:$UI_ANSWERS" \
  "$GRACE_DIR/grace" prompt "$PROJECT" --ui sidebar 'change the sidebar'

if output="$(env PATH="$STUB_DIR:$PATH" GRACE_BUILD_URL=http://127.0.0.1:9973/build \
  GRACE_AI=openai GRACE_AI_OFFLINE=1 OPENAI_BASE_URL=http://127.0.0.1:9000/v1 \
  OPENAI_API_KEY=fake-test-key "$GRACE_DIR/grace" prompt "$PROJECT" 'test key handling' 2>&1)"; then
  status=0
else
  status=$?
fi
[[ "$status" -eq 1 && "$output" == *KEY_TRANSPORT* && "$output" != *fake-test-key* ]] || {
  printf 'prompt test: key-safe local provider request failed\n' >&2
  exit 1
}

if output="$(env PATH="$STUB_DIR:$PATH" GRACE_BUILD_URL=http://127.0.0.1:9973/build \
  GRACE_AI=openai GRACE_AI_OFFLINE=1 OPENAI_BASE_URL=https://api.openai.com/v1 OPENAI_API_KEY=fake-test-key \
  "$GRACE_DIR/grace" prompt "$PROJECT" --offline 'refuse a public endpoint' 2>&1)"; then
  status=0
else
  status=$?
fi
[[ "$status" -eq 1 && "$output" == *'offline mode refuses AI endpoints'* ]] || {
  printf 'prompt test: offline mode did not refuse a public endpoint\n' >&2
  exit 1
}

if output="$(env PATH="$STUB_DIR:$PATH" GRACE_BUILD_URL=http://127.0.0.1:9973/build \
  GRACE_AI=openai GRACE_AI_OFFLINE=1 OPENAI_BASE_URL=http://127.0.0.1:123@public.example/v1 \
  OPENAI_API_KEY=fake-test-key "$GRACE_DIR/grace" prompt "$PROJECT" 'reject userinfo host' 2>&1)"; then
  status=0
else
  status=$?
fi
[[ "$status" -eq 1 && "$output" == *'offline mode refuses AI endpoints'* && "$output" != *fake-test-key* ]] || {
  printf 'prompt test: offline mode accepted an ambiguous URL authority\n' >&2
  exit 1
}

if output="$(GRACE_AI=anthropic ANTHROPIC_API_KEY='' \
  "$GRACE_DIR/grace" prompt "$PROJECT" 'require an API key' 2>&1)"; then
  status=0
else
  status=$?
fi
[[ "$status" -eq 1 && "$output" == *'ANTHROPIC_API_KEY is required'* ]] || {
  printf 'prompt test: missing provider key was not rejected\n' >&2
  exit 1
}

printf 'package fixture\n// Crop @xyz: mesh="shared"\n' > "$PROJECT_DIR/contract/spec.go"
if output="$(env PATH="$STUB_DIR:$PATH" GRACE_BUILD_URL=http://127.0.0.1:9973/build \
  "$GRACE_DIR/grace" check "$PROJECT" 2>&1)"; then
  status=0
else
  status=$?
fi
[[ "$status" -eq 1 && "$output" == *'grace: check failed'* ]] || {
  printf 'prompt test: non-consenting scope check was not refused (exit %s)\n%s\n' "$status" "$output" >&2
  exit 1
}
if output="$(env PATH="$STUB_DIR:$PATH" GRACE_BUILD_URL=http://127.0.0.1:9973/build \
  "$GRACE_DIR/grace" check --accept-scope "$PROJECT" 2>&1)"; then
  status=0
else
  status=$?
fi
[[ "$status" -eq 0 ]] || {
  printf 'prompt test: explicit scope acceptance failed: %s\n' "$output" >&2
  exit 1
}

printf 'package fixture\n' > "$PROJECT_DIR/contract/spec.go"
expect_diff 'mesh="shared"' \
  "GRACE_AI=file:$SCOPE_ANSWERS" \
  "$GRACE_DIR/grace" prompt "$PROJECT" --accept-scope 'publish a shared crop reference'

# --- --ui on a domain-owned template (docs/agents.md): search/replace edits, checked by grace ui --check ----------
SKIN_DIR="$GRACE_DOMAINS/skin-test"
mkdir -p "$SKIN_DIR/contract" "$SKIN_DIR/ui/shared/page"
printf 'package skin\n' > "$SKIN_DIR/contract/spec.go"
cat > "$SKIN_DIR/contract/workflow.go" <<'EOF'
package skin

// TodayPage @ui: route="/skin/today", title="Today"
// TodayPage @xyz: value="DueCount = 1"
type TodayPage interface {
	Home() HomePage
}
EOF
cat > "$SKIN_DIR/ui/shared/page/gohtml.today_page.xyz" <<'EOF'
{{/* @page: TodayPage */}}
<section class="today">
  <h1>Today</h1>
  <p>{{ "{{" }} .DueCount {{ "}}" }} due</p>
</section>
<style>
  .today { padding: 1rem; }
</style>
EOF
printf '<header>frame</header>\n' > "$SKIN_DIR/ui/shared/gohtml.header.xyz"
cp "$SKIN_DIR/ui/shared/page/gohtml.today_page.xyz" "$TEST_ROOT/skin-original.xyz"
SKIN="$TEST_ROOT/skin-answers"
mkdir -p "$SKIN"/{pass,ambiguous,missing,outside,retry}
printf '%s\n' '{"edits":[{"search":"padding: 1rem;","replace":"padding: 2rem;"}]}' > "$SKIN/pass/round-1.json"
printf '%s\n' '{"edits":[{"search":"Today","replace":"Now"}]}' > "$SKIN/ambiguous/round-1.json"
printf '%s\n' '{"edits":[{"search":"padding: 3rem;","replace":"padding: 2rem;"}]}' > "$SKIN/missing/round-1.json"
printf '%s\n' '{"edits":[{"path":"contract/workflow.go","search":"package skin","replace":"package other"}]}' > "$SKIN/outside/round-1.json"
printf '%s\n' '{"edits":[{"search":".DueCount {{","replace":".DueCounts {{"}]}' > "$SKIN/retry/round-1.json"
printf '%s\n' '{"edits":[{"search":".DueCounts {{","replace":".DueCount {{"},{"search":"<h1>Today</h1>","replace":"<h1>Today on the farm</h1>"}]}' > "$SKIN/retry/round-2.json"

# skin_run <answers> <rounds> <grace prompt arguments...>: sets output and status
skin_run() {
  local answers="$1" rounds="$2"
  shift 2
  if output="$(env GRACE_AI="file:$answers" GRACE_AI_ROUNDS="$rounds" "$GRACE_DIR/grace" prompt skin-test "$@" 2>&1)"; then
    status=0
  else
    status=$?
  fi
}
skin_fail() {
  printf 'prompt test: %s (exit %s)\n%s\n' "$1" "$status" "$output" >&2
  exit 1
}

skin_run "$SKIN/pass" 1 --ui TodayPage --yes 'more padding'
[[ "$status" -eq 0 && "$output" == *'gohtml.today_page.xyz: applied'* ]] &&
  grep -q 'padding: 2rem;' "$SKIN_DIR/ui/shared/page/gohtml.today_page.xyz" || skin_fail 'a passing edit was not applied'
cp "$TEST_ROOT/skin-original.xyz" "$SKIN_DIR/ui/shared/page/gohtml.today_page.xyz"

skin_run "$SKIN/ambiguous" 1 --ui page/today_page 'rename'
[[ "$status" -eq 1 && "$output" == *'edit 1: "search" occurs 2 times'* && "$output" == *'ui check did not pass after 1 rounds'* ]] ||
  skin_fail 'an ambiguous search was not refused'

skin_run "$SKIN/missing" 1 --ui TodayPage 'padding'
[[ "$status" -eq 1 && "$output" == *'edit 1: "search" does not occur in the current file'* ]] || skin_fail 'a missing search was not refused'

skin_run "$SKIN/outside" 1 --ui TodayPage 'rename the package'
[[ "$status" -eq 1 && "$output" == *'only ui/shared/page/gohtml.today_page.xyz may be edited, not contract/workflow.go'* ]] &&
  grep -q '^package skin$' "$SKIN_DIR/contract/workflow.go" || skin_fail 'an edit outside the template was not refused'

skin_run "$SKIN/pass" 1 --ui ui/shared/gohtml.header.xyz 'restyle the header'
[[ "$status" -eq 1 && "$output" == *'is the frame: change it with grace reforge'* ]] || skin_fail 'a frame file was not refused'

skin_run "$SKIN/retry" 2 --ui TodayPage 'longer heading'
[[ "$status" -eq 1 && "$output" == *'<h1>Today on the farm</h1>'* && "$output" == *'changes were not applied'* ]] &&
  cmp -s "$SKIN_DIR/ui/shared/page/gohtml.today_page.xyz" "$TEST_ROOT/skin-original.xyz" ||
  skin_fail 'a failed ui check was not fixed in the next round'
printf 'ok\tprompt --ui on domain-owned templates\n'

printf 'prompt tests passed\n'