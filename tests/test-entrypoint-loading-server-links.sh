#!/usr/bin/env bash
# tests/test-entrypoint-loading-server-links.sh
#
# The loading server's GET /__osc/commit-info answers with the content of a
# regular file only. A symbolic link or other kind of entry at that name gets the
# same 404 as a missing file.
#
# Runs the real loading-server.js with /usercontent rewritten to a temporary
# directory. It refuses to run if any literal source directory path survives the
# rewrite.
#
# Usage (from the repo root): bash tests/test-entrypoint-loading-server-links.sh

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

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

# request <path>: sets STATUS, TYPE and writes the body to $TMP/body
request() {
  local out
  out=$(curl -s --max-time 3 -o "$TMP/body" -w '%{http_code} %{content_type}' \
    "http://127.0.0.1:$PORT$1")
  STATUS=${out%% *}
  TYPE=${out#* }
}

# start_server [loading server arguments], as for a source cloned without a credential
start_server() {
  stop_server
  PORT=$(node -e 'const s=require("net").createServer().listen(0,()=>{console.log(s.address().port);s.close()})')
  OSC_COMMIT_INFO_VISIBILITY=full PORT=$PORT node "$TMP/runner/loading-server.js" "$@" > "$TMP/server.log" 2>&1 &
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

reset_source() {
  rm -rf "$UC"
  mkdir -p "$UC"
}

not_found() {
  request /__osc/commit-info
  if [ "$STATUS" = 404 ] && [ "$TYPE" = "application/json" ] &&
    [ "$(cat "$TMP/body")" = '{"error":"no commit info available"}' ]; then
    pass "$1"
  else
    fail "$1 (status=$STATUS)"
  fi
}

served() {
  request /__osc/commit-info
  if [ "$STATUS" = 200 ] && [ "$TYPE" = "application/json" ] && cmp -s "$TMP/body" "$TMP/expected"; then
    pass "$1"
  else
    fail "$1 (status=$STATUS)"
  fi
}

printf '{"shortSha":"abc1234","message":"caf\xc3\xa9"}\n' > "$TMP/expected"
echo "sentinel" > "$TMP/other-file"

# No arguments is the building state, the others are the failed state
for state in building failed; do
  args=()
  [ "$state" = failed ] && args=(error-page.html failed)

  reset_source
  ln -s "$TMP/other-file" "$INFO"
  start_server "${args[@]}"
  not_found "$state: link present before the server starts"

  reset_source
  start_server "${args[@]}"
  not_found "$state: no file"

  cp "$TMP/expected" "$INFO"
  served "$state: regular file"

  ln -sfn "$TMP/other-file" "$INFO"
  not_found "$state: link put in place while running"

  rm -f "$INFO" && ln -s "$UC/absent" "$INFO"
  not_found "$state: link to a missing file"

  rm -f "$INFO" && mkdir "$INFO"
  not_found "$state: directory"

  rmdir "$INFO" && mkfifo "$INFO"
  not_found "$state: FIFO"

  request /healthz
  expected=503
  [ "$state" = failed ] && expected=500
  if [ "$STATUS" = "$expected" ]; then pass "$state: server still answers /healthz"; else fail "$state: /healthz (status=$STATUS)"; fi
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
