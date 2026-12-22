#!/usr/bin/env bash
# tests/test-entrypoint-no-data-cache.sh
#
# The entrypoint keeps no node_modules or Next.js cache on /data
# (Eyevinn/agent-team-osc-dev#693).
#
# Runs the whole entrypoint with /usercontent, /data and the readiness marker
# pointed at a temp directory, and stub binaries for everything that would touch
# the system. The source URL is a non-zip s3:// URL, so nothing is fetched and
# the prepared source directory is used as is.
#
# Usage (from the repo root): bash tests/test-entrypoint-no-data-cache.sh
#
# Exit code: 0 = all tests pass, 1 = one or more tests failed.

ENTRYPOINT="scripts/docker-entrypoint.sh"
PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

if [ ! -f "$ENTRYPOINT" ]; then
  echo "ERROR: $ENTRYPOINT not found. Run this script from the repo root."
  exit 1
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
UC="$TMP/uc"
DATA="$TMP/data"
LOG="$TMP/calls"
mkdir -p "$TMP/bin"

sed -e "s#/usercontent#$UC#g" -e "s#/data\b#$DATA#g" \
  -e "s#/tmp/\.osc-app-ready#$TMP/ready#g" "$ENTRYPOINT" > "$TMP/entrypoint.sh"

for pm in npm pnpm yarn; do
  cat > "$TMP/bin/$pm" <<'STUB'
#!/usr/bin/env bash
echo "$(basename "$0") $*" >> "$STUB_LOG"
if [ "$*" = "run build" ]; then
  mkdir -p .next/cache && echo built > .next/cache/entry
fi
exit 0
STUB
done
cat > "$TMP/bin/node" <<'STUB'
#!/usr/bin/env bash
exec sleep 30
STUB
cat > "$TMP/bin/chown" <<'STUB'
#!/usr/bin/env bash
echo "chown $*" >> "$STUB_LOG"
STUB
cat > "$TMP/bin/getent" <<'STUB'
#!/usr/bin/env bash
echo "node:x:1000:1000::/home/node:/bin/sh"
STUB
cat > "$TMP/bin/setpriv" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
cat > "$TMP/bin/setsid" <<'STUB'
#!/usr/bin/env bash
exec "$@"
STUB
chmod +x "$TMP"/bin/*

# start_app: one container start against the current $UC and $DATA
start_app() {
  : > "$LOG"
  env -i PATH="$TMP/bin:$PATH" HOME="$TMP" STUB_LOG="$LOG" \
    SOURCE_URL="s3://bucket/not-a-zip.txt" \
    timeout 20 bash "$TMP/entrypoint.sh" npm start > "$TMP/out" 2>&1
  RC=$?
}

# A source directory, and a /data holding a cache an earlier runner would trust
reset_fixture() {
  local lockfile="$1" pm_name="$2" package_manager="$3"
  rm -rf "$UC" "$DATA"
  mkdir -p "$UC" "$DATA/node_modules" "$DATA/next-cache"
  if [ -n "$package_manager" ]; then
    echo "{\"packageManager\":\"$package_manager\",\"scripts\":{\"build\":\"x\"}}" > "$UC/package.json"
  else
    echo '{"scripts":{"build":"x"}}' > "$UC/package.json"
  fi
  echo poison > "$DATA/node_modules/poison"
  echo poison > "$DATA/next-cache/poison"
  if [ -n "$lockfile" ]; then
    echo lock > "$UC/$lockfile"
    echo "$pm_name:$(sha256sum "$UC/$lockfile" | cut -d' ' -f1)" > "$DATA/.lockfile-hash"
  fi
}

snapshot_data() {
  find "$DATA" -printf '%P %y %s %T@ %u\n' | sort
}

# ------------------------------- install on every start, /data left untouched
# check <label> <lockfile> <pm> <packageManager> <expected install command>
check() {
  local label="$1" lockfile="$2" expected="$5" before ok=1 n
  reset_fixture "$2" "$3" "$4"
  before=$(snapshot_data)
  for n in 1 2; do
    start_app
    [ "$RC" = 0 ] || { ok=0; echo "  start $n: exit status $RC"; }
    grep -qxF "$expected" "$LOG" || { ok=0; echo "  start $n: '$expected' was not run"; }
  done
  [ "$(snapshot_data)" = "$before" ] || { ok=0; echo "  /data was changed"; }
  [ ! -e "$UC/node_modules/poison" ] || { ok=0; echo "  node_modules was copied from /data"; }
  [ ! -L "$UC/.next/cache" ] || { ok=0; echo "  .next/cache is a link"; }
  if [ $ok = 1 ]; then
    pass "$label: installs on both starts, /data untouched"
  else
    fail "$label"
    sed 's/^/  | /' "$TMP/out" | head -15
  fi
}

check "npm, lockfile" package-lock.json npm "" "npm install --include=dev"
check "npm, no lockfile" "" npm "" "npm install --include=dev"
check "pnpm, lockfile" pnpm-lock.yaml pnpm pnpm@9.0.0 "pnpm install --frozen-lockfile"
check "pnpm, no lockfile" "" pnpm pnpm@9.0.0 "pnpm install"
check "yarn classic, lockfile" yarn.lock yarn yarn@1.22.22 "yarn install --frozen-lockfile"
check "yarn classic, no lockfile" "" yarn yarn@1.22.22 "yarn install"
check "yarn berry, lockfile" yarn.lock yarn yarn@4.5.0 "yarn install --immutable"
check "yarn berry, no lockfile" "" yarn yarn@4.5.0 "yarn install"

# ------------------------------------- .next/cache stays in the source and is
# ------------------------------------- handed to the node user after the build
reset_fixture package-lock.json npm ""
start_app
build_line=$(grep -nxF "npm run build" "$LOG" | head -1 | cut -d: -f1)
chown_line=$(grep -nxF "chown node:node -R $UC/" "$LOG" | tail -1 | cut -d: -f1)
if [ -f "$UC/.next/cache/entry" ] && [ ! -L "$UC/.next/cache" ] \
  && [ -n "$build_line" ] && [ -n "$chown_line" ] && [ "$chown_line" -gt "$build_line" ]; then
  pass ".next/cache is a directory in the source, chowned to node after the build"
else
  fail ".next/cache: build line '$build_line', chown line '$chown_line'"
fi

# ------------------------------------ a link left by an earlier runner version
reset_fixture package-lock.json npm ""
mkdir -p "$UC/.next"
ln -s "$DATA/next-cache" "$UC/.next/cache"
before=$(snapshot_data)
start_app
if [ "$RC" = 0 ] && [ ! -L "$UC/.next/cache" ] && [ -f "$UC/.next/cache/entry" ] \
  && [ "$(snapshot_data)" = "$before" ]; then
  pass "a leftover .next/cache link into /data is removed before the build"
else
  fail "leftover .next/cache link: rc=$RC link=$([ -L "$UC/.next/cache" ] && echo yes || echo no)"
fi

# ------------------------------------- a link inside the source is left alone
reset_fixture package-lock.json npm ""
mkdir -p "$UC/.next" "$UC/own-cache"
ln -s ../own-cache "$UC/.next/cache"
start_app
if [ "$RC" = 0 ] && [ "$(readlink "$UC/.next/cache")" = "../own-cache" ]; then
  pass "an app's own .next/cache link is kept"
else
  fail "an app's own .next/cache link was changed (rc=$RC)"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
