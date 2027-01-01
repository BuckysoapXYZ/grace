#!/usr/bin/env bash
# Live Farm acceptance checks. Set FARM_URL to a running Farm instance (for example http://localhost:8083).
set -euo pipefail

if [[ -z "${FARM_URL:-}" ]]; then
  printf 'skip: set FARM_URL to a running Farm instance\n'
  exit 0
fi
FARM_URL="${FARM_URL%/}"
HTTP_TIMEOUT="${FARM_HTTP_TIMEOUT:-10}"
work="$(mktemp -d)"
planting_id=""
harvested_ok=0

cleanup() {
  if [[ -n "$planting_id" && "$harvested_ok" != 1 ]]; then
    mutation planting harvest "{\"planting_id\":\"$planting_id\"}" >/dev/null || true
  fi
  mutation world pause '{"world_id":"1"}' >/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

fail() {
  printf 'FAIL\t%s\n' "$*" >&2
  [[ ! -f "$work/body" ]] || { printf 'response: '; cat "$work/body" >&2; }
  exit 1
}

fetch_board() {
  curl -fsS --max-time "$HTTP_TIMEOUT" "$FARM_URL/farm/1" -o "$1" || fail 'could not read Farm board'
}

board_state() {
  python3 - "$1" <<'PY'
import re
import sys
from pathlib import Path

html = Path(sys.argv[1]).read_text()
day = re.search(r"Garden day\s+(\d+)", html)
stages = re.findall(r"\bcells\s*·\s*(seedling|leaf|flower|ripe|overripe|spoiled|harvested)\b", html)
season = re.search(r"·\s*season\s+(\d+)\s*·", html)
if day is None or season is None:
    raise SystemExit("Farm board is missing its day or season")
print(day.group(1) + "|" + season.group(1) + "|" + ",".join(stages))
PY
}

mutation() {
  local entity="$1" action="$2" payload="$3" status
  status="$(curl -sS --max-time "$HTTP_TIMEOUT" -o "$work/body" -w '%{http_code}' \
    -H 'Content-Type: application/json' \
    --data "{\"entity\":\"$entity\",\"action\":\"$action\",\"payload\":$payload}" \
    "$FARM_URL/api/mutation" 2>"$work/curl.err" || true)"
  [[ "$status" =~ ^[0-9]{3}$ ]] || status=000
  printf '%s' "$status"
}

expect_status() {
  local expected="$1" actual="$2" name="$3"
  [[ "$actual" == "$expected" ]] || fail "$name returned HTTP $actual; wanted $expected"
  printf 'ok\t%s (%s)\n' "$name" "$actual"
}

status="$(mutation world pause '{"world_id":"1"}')"
expect_status 200 "$status" 'pause garden clock'
fetch_board "$work/season.html"
if grep -q 'is over\.' "$work/season.html"; then
  status="$(mutation world season '{"world_id":"1"}')"
  expect_status 200 "$status" 'start the next season after the last one ended'
else
  status="$(mutation world season '{"world_id":"1"}')"
  expect_status 409 "$status" 'refuse a new season while this one is growing'
fi
fetch_board "$work/reader-one.html"
state_one="$(board_state "$work/reader-one.html")" || fail 'could not read first viewer state'
fetch_board "$work/reader-two.html"
state_two="$(board_state "$work/reader-two.html")" || fail 'could not read second viewer state'
[[ "$state_one" == "$state_two" ]] || fail "viewers disagree: $state_one vs $state_two"
printf 'ok\ttwo independent board reads agree: %s\n' "$state_one"
paused_day="${state_one%%|*}"
sleep 4
fetch_board "$work/paused.html"
paused_again="$(board_state "$work/paused.html")"
[[ "${paused_again%%|*}" == "$paused_day" ]] || fail "paused clock advanced from $paused_day to ${paused_again%%|*}"
printf 'ok\tpaused clock holds day %s\n' "$paused_day"

status="$(mutation world start '{"world_id":"1"}')"
expect_status 200 "$status" 'start garden clock'
sleep 4
fetch_board "$work/resumed.html"
resumed="$(board_state "$work/resumed.html")"
resumed_day="${resumed%%|*}"
season="${resumed#*|}"
season="${season%%|*}"
(( resumed_day > paused_day )) || fail "running clock did not advance beyond day $paused_day"
status="$(mutation world pause '{"world_id":"1"}')"
expect_status 200 "$status" 'pause garden clock after resume'
printf 'ok\tclock resumed from day %s to %s\n' "$paused_day" "$resumed_day"

status="$(mutation planting sow '{"world_id":"1","plot_id":"12","crop_id":"1","player_id":"1","sown_day":"'$((resumed_day - 8))'","season":"'$season'","tray_cells":"12","tray_medium":"acceptance mix"}')"
expect_status 409 "$status" 'reject stale sow day'
status="$(mutation planting sow '{"world_id":"1","plot_id":"12","crop_id":"1","player_id":"1","sown_day":"'$resumed_day'","season":"'$((season - 1))'","tray_cells":"12","tray_medium":"acceptance mix"}')"
expect_status 409 "$status" 'reject stale season'

status="$(mutation planting sow '{"world_id":"1","plot_id":"12","crop_id":"1","player_id":"1","sown_day":"'$resumed_day'","season":"'$season'","tray_cells":"12","tray_medium":"acceptance mix"}')"
expect_status 200 "$status" 'sow valid batch'
planting_id="$(python3 - "$work/body" <<'PY'
import json
import sys

print(json.load(open(sys.argv[1]))["ids"][0])
PY
)" || fail 'sow response did not contain a planting ID'

status="$(mutation planting sow '{"world_id":"1","plot_id":"12","crop_id":"1","player_id":"1","sown_day":"'$resumed_day'","season":"'$season'","tray_cells":"12","tray_medium":"acceptance mix"}')"
expect_status 409 "$status" 'reject second active batch in plot'
status="$(mutation watering water '{"world_id":"1","plot_id":"12","player_id":"1","day":"'$resumed_day'","season":"'$season'","litres":"5"}')"
expect_status 200 "$status" 'water valid plot'
status="$(mutation planting mulch '{"planting_id":"'$planting_id'"}')"
expect_status 200 "$status" 'mulch batch once'
status="$(mutation planting mulch '{"planting_id":"'$planting_id'"}')"
expect_status 200 "$status" 'refuse duplicate mulch without failing request'

status="$(mutation planting harvest '{"planting_id":"'$planting_id'"}')"
expect_status 200 "$status" 'harvest batch'
harvested_ok=1
status="$(mutation planting harvest '{"planting_id":"'$planting_id'"}')"
expect_status 409 "$status" 'reject second harvest'

fetch_detail() {
  curl -fsS --max-time "$HTTP_TIMEOUT" "$FARM_URL/farm/planting/$planting_id" -o "$1" || fail 'could not read planting detail'
}
harvest_snapshot() {
  python3 - "$1" <<'PY'
import re
import sys
from pathlib import Path

html = Path(sys.argv[1]).read_text()
day = re.search(r"Harvested on day\s+(\d+)", html)
yield_value = re.search(r"<small>Harvested yield</small>\s*<strong>([0-9.]+)</strong>", html)
if day is None or yield_value is None:
    raise SystemExit("harvest day or frozen yield is missing from planting detail")
print(day.group(1) + "|" + yield_value.group(1))
PY
}
fetch_detail "$work/harvested.html"
harvested="$(harvest_snapshot "$work/harvested.html")" || fail 'could not read harvested state'

status="$(mutation world start '{"world_id":"1"}')"
expect_status 200 "$status" 'resume clock to verify frozen yield'
sleep 4
status="$(mutation world pause '{"world_id":"1"}')"
expect_status 200 "$status" 'pause clock after frozen-yield check'
fetch_detail "$work/after-tick.html"
after_tick="$(harvest_snapshot "$work/after-tick.html")" || fail 'could not read post-tick harvested state'
[[ "$harvested" == "$after_tick" ]] || fail "harvest changed from $harvested to $after_tick after the world advanced"
printf 'ok\tharvest day and yield stay frozen: %s\n' "$harvested"
printf 'Farm live acceptance passed\n'