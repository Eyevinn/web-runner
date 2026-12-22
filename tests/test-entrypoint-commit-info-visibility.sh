#!/usr/bin/env bash
# tests/test-entrypoint-commit-info-visibility.sh
#
# A source cloned with a credential publishes only {sha, shortSha} on
# GET /__osc/commit-info and in public/__osc/commit-info.json, unless the app's
# package.json has "osc": {"publicCommitInfo": true}. A source cloned without a
# credential publishes the full commit info.
#
# Runs the real loading-server.js with /usercontent rewritten to a temporary
# directory, and the functions and visibility block of the real entrypoint.
#
# Usage (from the repo root): bash tests/test-entrypoint-commit-info-visibility.sh

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

ENTRYPOINT=scripts/docker-entrypoint.sh
TMP=$(mktemp -d)
SERVER_PID=""
stop_server() {
  [ -n "$SERVER_PID" ] || return 0
  kill -KILL "$SERVER_PID" 2>/dev/null
  wait "$SERVER_PID" 2>/dev/null
  SERVER_PID=""
}
trap 'stop_server; rm -rf "$TMP"' EXIT
UC="$TMP/uc"
INFO="$UC/.commit-info.json"
mkdir -p "$TMP/runner"

sed -e "s#/usercontent#$UC#g" scripts/loading-server.js > "$TMP/runner/loading-server.js"
if grep -q '/usercontent' "$TMP/runner/loading-server.js"; then
  echo "FAIL: source directory path was not rewritten"
  exit 1
fi
cp scripts/loading-page.html scripts/error-page.html "$TMP/runner/"

# --- which sources count as cloned with a credential ---
DETECT=$(sed -n '/^SOURCE_AUTHORITY=/,/^fi$/p' "$ENTRYPOINT")
detect() { # <token> <source url>
  TOKEN="$1" SOURCE_URL="$2" bash -c "$DETECT"$'\necho "$OSC_COMMIT_INFO_VISIBILITY"'
}
expect_visibility() { # <expected> <token> <source url> <label>
  local got
  got=$(detect "$2" "$3")
  if [ "$got" = "$1" ]; then pass "$4"; else fail "$4 (got '$got')"; fi
}
expect_visibility full "" "https://github.com/o/r" "no credential"
expect_visibility full "" "https://github.com/o/r#release@2" "@ in the branch is not a credential"
expect_visibility full "" "https://github.com/o/r@x" "@ in the path is not a credential"
expect_visibility hashes "tok" "https://github.com/o/r" "token set"
expect_visibility hashes "" "https://user:pa@ss@git.example.com/o/r" "credentials in SOURCE_URL"
expect_visibility hashes "" "https://tok@git.example.com/o/r" "token as user in SOURCE_URL"

# --- every loading server start passes the visibility ---
STARTS=$(grep -c 'node /runner/loading-server.js' "$ENTRYPOINT")
PASSING=$(grep -c 'OSC_COMMIT_INFO_VISIBILITY="\$OSC_COMMIT_INFO_VISIBILITY" .*node /runner/loading-server.js' "$ENTRYPOINT")
if [ "$STARTS" -gt 0 ] && [ "$STARTS" = "$PASSING" ]; then
  pass "all $STARTS loading server starts pass the visibility"
else
  fail "loading server starts: $STARTS, passing the visibility: $PASSING"
fi

# --- fixtures ---
FULL='{"sha":"abc1234def","shortSha":"abc1234","message":"secret","author":"a","date":"d","recentCommits":[{"sha":"abc1234def"}]}'
HASHES='{"sha":"abc1234def","shortSha":"abc1234"}'
OPT_IN='{"osc":{"publicCommitInfo":true}}'

reset_source() {
  rm -rf "$UC"
  mkdir -p "$UC/sub"
  printf '%s\n' "$FULL" > "$INFO"
  cp "$INFO" "$TMP/original"
}

# --- the public file ---
eval "$(sed -n '/^public_commit_info_opted_in() {/,/^}/p;/^publish_commit_info() {/,/^}/p' "$ENTRYPOINT")"

check_file() { # <visibility> <work dir> <full|hashes> <label>
  local dest="$2/public/__osc/commit-info.json" ok=1
  OSC_COMMIT_INFO_VISIBILITY="$1" publish_commit_info "$INFO" "$2"
  if [ "$3" = full ]; then
    cmp -s "$dest" "$TMP/original" || ok=0
  else
    [ "$(jq -c . "$dest" 2>/dev/null)" = "$HASHES" ] || ok=0
  fi
  cmp -s "$INFO" "$TMP/original" || ok=0
  if [ "$ok" = 1 ]; then pass "file: $4"; else fail "file: $4"; fi
}

reset_source
check_file full "$UC" full "no credential"
check_file hashes "$UC" hashes "credential, no package.json, full copy from before replaced"
echo '{"name":"x"}' > "$UC/package.json"
check_file hashes "$UC" hashes "credential, not opted in"
echo '{"osc":{"publicCommitInfo":"true"}}' > "$UC/package.json"
check_file hashes "$UC" hashes "credential, string instead of boolean"
echo 'not json' > "$UC/package.json"
check_file hashes "$UC" hashes "credential, unreadable package.json"
echo "$OPT_IN" > "$UC/package.json"
check_file hashes "$UC/sub" hashes "SUB_PATH set, only the root opted in"
check_file hashes "$UC" full "credential, opted in"

# --- the route ---
request() {
  STATUS=$(curl -s --max-time 3 -o "$TMP/body" -w '%{http_code}' "http://127.0.0.1:$PORT$1")
}

start_server() { # <SUB_PATH> <visibility> [loading server arguments]
  local sub="$1" visibility="$2"
  shift 2
  stop_server
  PORT=$(node -e 'const s=require("net").createServer().listen(0,()=>{console.log(s.address().port);s.close()})')
  OSC_COMMIT_INFO_VISIBILITY="$visibility" SUB_PATH="$sub" PORT=$PORT node "$TMP/runner/loading-server.js" "$@" > "$TMP/server.log" 2>&1 &
  SERVER_PID=$!
  for _ in $(seq 50); do
    request /healthz
    [ "$STATUS" != 000 ] && return 0
    sleep 0.1
  done
  echo "FAIL: server did not start"
  cat "$TMP/server.log"
  exit 1
}

check_route() { # <full|hashes> <label>
  local ok=1
  request /__osc/commit-info
  [ "$STATUS" = 200 ] || ok=0
  if [ "$1" = full ]; then
    cmp -s "$TMP/body" "$TMP/original" || ok=0
  else
    [ "$(cat "$TMP/body")" = "$HASHES" ] || ok=0
  fi
  if [ "$ok" = 1 ]; then pass "route $STATE: $2"; else fail "route $STATE: $2 (status=$STATUS)"; fi
}

for STATE in building failed; do
  page=loading-page.html
  [ "$STATE" = failed ] && page=error-page.html

  reset_source
  start_server "" full "$page" "$STATE"
  check_route full "no credential"

  start_server "" hashes "$page" "$STATE"
  check_route hashes "credential, no package.json"
  echo "$OPT_IN" > "$UC/package.json"
  check_route full "credential, opted in"

  start_server "sub" hashes "$page" "$STATE"
  check_route hashes "SUB_PATH set, only the root opted in"
  echo "$OPT_IN" > "$UC/sub/package.json"
  check_route full "SUB_PATH opted in"

  start_server "" "" "$page" "$STATE"
  rm "$UC/package.json"
  check_route hashes "visibility not set"

  echo 'not json' > "$INFO"
  request /__osc/commit-info
  if [ "$STATUS" = 404 ] && [ "$(cat "$TMP/body")" = '{"error":"no commit info available"}' ]; then
    pass "route $STATE: unparsable commit info is a 404"
  else
    fail "route $STATE: unparsable commit info (status=$STATUS)"
  fi
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
