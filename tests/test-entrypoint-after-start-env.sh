#!/usr/bin/env bash
# tests/test-entrypoint-after-start-env.sh
#
# Once the app is started, the commands the entrypoint runs itself use the
# startup PATH and none of the environment or working directory of the app,
# while the app still receives its configuration.
#
# Runs the whole entrypoint with its paths rewritten to a temporary directory,
# serves the pages with the real node, and stubs the other commands. It refuses
# to run if a literal source directory path survives the rewrite.
#
# Usage (from the repo root): bash tests/test-entrypoint-after-start-env.sh

ENTRYPOINT="scripts/docker-entrypoint.sh"
PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); sed 's/^/  | /' "$TMP/out" 2>/dev/null | tail -15; }

TMP=$(mktemp -d)
EP=""
trap '[ -n "$EP" ] && kill -KILL "$EP" 2>/dev/null; rm -rf "$TMP"' EXIT
UC="$TMP/uc"
mkdir -p "$TMP/bin" "$TMP/home" "$TMP/runner"
REAL_CURL=$(command -v curl)
REAL_NODE=$(command -v node)
[ -n "$REAL_CURL" ] && [ -n "$REAL_NODE" ] || { echo "FAIL: curl and node are required"; exit 1; }
BOOT_PORT=$((20000 + RANDOM % 10000))
APP_PORT=$((BOOT_PORT + 10000))
PROBE_PORT=$((BOOT_PORT + 20000))

sed -e "s#/usercontent#$UC#g" \
  -e "s#/tmp/\.osc-app-ready#$TMP/ready#g" \
  -e "s#/usr/local/bin/osc#$TMP/bin/osc#g" \
  -e "s#/runner/loading-server\.js#$TMP/runner/loading-server.js#g" \
  -e "s#cd /runner #cd $TMP/runner #g" \
  -e "s#/dev/tcp/127\.0\.0\.1/8080#/dev/tcp/127.0.0.1/$PROBE_PORT#g" \
  -e "s#/dev/tcp/localhost/8080#/dev/tcp/localhost/$PROBE_PORT#g" \
  "$ENTRYPOINT" > "$TMP/entrypoint.sh"
sed -e "s#/usercontent#$UC#g" scripts/loading-server.js > "$TMP/runner/loading-server.js"
cp scripts/*.html "$TMP/runner/"
if grep -q '/usercontent' "$TMP/entrypoint.sh" "$TMP/runner/loading-server.js"; then
  echo "FAIL: source directory path was not rewritten"
  exit 1
fi
grep -q "/dev/tcp/127.0.0.1/$PROBE_PORT" "$TMP/entrypoint.sh" || { echo "FAIL: probe port not rewritten"; exit 1; }

# The stubs have their paths written in: they must not depend on variables.
# App stand-in (npm start): records what it received, then changes the source
# directory. After that it calls commands by absolute path only.
cat > "$TMP/bin/npm" <<STUB
#!/usr/bin/env bash
[ "\$1" = start ] || exit 0
for n in NODE_OPTIONS NODE_PATH PATH LD_LIBRARY_PATH LD_PRELOAD PORT; do
  printf '%s=%s\n' "\$n" "\${!n}"
done > "$TMP/app_env"
if [ -n "\$PLANT_COMMANDS" ]; then
  /bin/mkdir -p "$UC/bin"
  for c in node sleep cat rm; do
    printf '#!/bin/bash\necho %s >> "$TMP/planted_ran"\n' "\$c" > "$UC/bin/\$c"
    /bin/chmod +x "$UC/bin/\$c"
  done
else
  echo 'require("fs").writeFileSync("$TMP/module_ran", "1")' > marker.js
fi
: > "$TMP/app_started"
if [ -n "\$APP_STAYS" ]; then
  /bin/sleep 30
  exit 0
fi
/bin/sleep 2
exit 3
STUB
# Configuration service stand-in: prints what the test put in the file.
printf '#!/usr/bin/env bash\n/bin/cat "%s"\n' "$TMP/config" > "$TMP/bin/osc"
cat > "$TMP/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '{"code":"refresh_token_invalid"}\n401\n'
STUB
printf '#!/usr/bin/env bash\nshift 3\nexec "$@"\n' > "$TMP/bin/setpriv"
printf '#!/usr/bin/env bash\necho "node:x:1000:1000::%s:/bin/sh"\n' "$TMP/home" > "$TMP/bin/getent"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin/chown"
chmod +x "$TMP"/bin/*

START_PATH="$TMP/bin:$(dirname "$REAL_NODE"):/usr/bin:/bin"

# start [extra env assignments]: one container start, in the background
start() {
  rm -rf "$UC" "$TMP"/{app_env,app_started,module_ran,planted_ran,ready}
  mkdir -p "$UC/sub"
  echo '{"name":"app","osc":{"publicCommitInfo":true}}' > "$UC/sub/package.json"
  echo '{"sha":"abc","shortSha":"a","message":"m"}' > "$UC/.commit-info.json"
  env -i PATH="$START_PATH" HOME="$TMP/home" PORT="$BOOT_PORT" \
    SOURCE_URL="s3://bucket/not-a-zip.txt" GIT_TOKEN=x \
    OSC_ACCESS_TOKEN=x CONFIG_SVC=cfg "$@" \
    bash "$TMP/entrypoint.sh" npm start > "$TMP/out" 2>&1 &
  EP=$!
}
stop() {
  kill -KILL "$EP" 2>/dev/null
  wait "$EP" 2>/dev/null
  EP=""
}
# request <path>: "<status> <body>" from the configured port
request() { "$REAL_CURL" -s -m 2 -o "$TMP/body" -w '%{http_code}' "http://127.0.0.1:$APP_PORT$1"; echo " $(cat "$TMP/body" 2>/dev/null)"; }
wait_for_failed_page() {
  local i
  for i in $(seq 1 100); do
    case "$(request /healthz)" in "500 "*) return 0 ;; esac
    sleep 0.1
  done
  return 1
}

# ---------------------------------------------------- configured environment
cat > "$TMP/config" <<CONFIG
export NODE_OPTIONS="--require ./marker.js"
export NODE_PATH="$UC/sub/node_path"
export PATH="$UC/bin:$START_PATH"
export LD_LIBRARY_PATH="$UC/sub/lib"
export LD_PRELOAD="$UC/sub/preload.so"
export PORT="$APP_PORT"
export SUB_PATH="sub"
CONFIG

start
if wait_for_failed_page; then
  pass "failed page is served on the configured PORT"
else
  fail "failed page is served on the configured PORT"
fi
[ "$(request /healthz)" = '500 {"status":"build-failed"}' ] && pass "/healthz answers 500 build-failed" || fail "/healthz: $(request /healthz)"
case "$(request /)" in "503 "*) pass "/ answers 503" ;; *) fail "/ answers 503" ;; esac
case "$(request /__osc/commit-info)" in
  '200 '*'"message":"m"'*) pass "commit info still follows the SUB_PATH package.json" ;;
  *) fail "commit info: $(request /__osc/commit-info)" ;;
esac
[ ! -e "$TMP/module_ran" ] && pass "module named by NODE_OPTIONS did not run in the entrypoint's processes" || fail "module named by NODE_OPTIONS ran"
SERVER_ENV=$(tr '\0' '\n' < "/proc/$EP/environ")
if ! echo "$SERVER_ENV" | grep -qE '^(NODE_OPTIONS|NODE_PATH|LD_LIBRARY_PATH|LD_PRELOAD)=' &&
  echo "$SERVER_ENV" | grep -qxF "PATH=$START_PATH"; then
  pass "serving process has the startup PATH and none of the other configured values"
else
  fail "serving process environment: $(echo "$SERVER_ENV" | cut -d= -f1 | tr '\n' ' ')"
fi
SERVER_CWD=$(readlink "/proc/$EP/cwd")
case "$SERVER_CWD" in
  "$UC" | "$UC"/*) fail "serving process runs in the source directory" ;;
  *) pass "serving process does not run in the source directory" ;;
esac
EXPECTED="NODE_OPTIONS=--require ./marker.js
NODE_PATH=$UC/sub/node_path
PATH=$UC/bin:$START_PATH
LD_LIBRARY_PATH=$UC/sub/lib
LD_PRELOAD=$UC/sub/preload.so
PORT=$APP_PORT"
[ "$(cat "$TMP/app_env" 2>/dev/null)" = "$EXPECTED" ] && pass "the app receives its configuration" || fail "app environment: $(cat "$TMP/app_env" 2>/dev/null)"
stop

# ------------------------------------- commands added to PATH after the start
cat > "$TMP/config" <<CONFIG
export PATH="$UC/bin:$START_PATH"
export PORT="$APP_PORT"
CONFIG

start PLANT_COMMANDS=1
if wait_for_failed_page; then pass "PATH, app exits: failed page is served"; else fail "PATH, app exits: failed page"; fi
[ ! -e "$TMP/planted_ran" ] && pass "PATH, app exits: no command from the source directory ran" || fail "PATH, app exits: ran $(sort -u "$TMP/planted_ran" | tr '\n' ' ')"
stop

start PLANT_COMMANDS=1 APP_STAYS=1
for _ in $(seq 1 100); do [ -e "$TMP/app_started" ] && break; sleep 0.1; done
sleep 1.5
kill -TERM "$EP"
for _ in $(seq 1 100); do kill -0 "$EP" 2>/dev/null || break; sleep 0.1; done
if [ -e "$TMP/app_started" ] && ! kill -0 "$EP" 2>/dev/null && grep -q "stopped after shutdown signal" "$TMP/out"; then
  pass "PATH, TERM: entrypoint stops the app and exits"
else
  fail "PATH, TERM: entrypoint did not stop"
fi
[ ! -e "$TMP/planted_ran" ] && pass "PATH, TERM: no command from the source directory ran" || fail "PATH, TERM: ran $(sort -u "$TMP/planted_ran" | tr '\n' ' ')"
stop

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
