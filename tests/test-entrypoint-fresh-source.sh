#!/usr/bin/env bash
# tests/test-entrypoint-fresh-source.sh
#
# Every container start fetches a git or zip source into an empty directory.
#
# Runs the whole entrypoint with /usercontent and the readiness marker rewritten
# to a temporary directory, real git against a local repository (the https URL
# is redirected with url.insteadOf), and stubs for the other commands. It
# refuses to run if any literal source directory path survives the rewrite.
#
# Usage (from the repo root): bash tests/test-entrypoint-fresh-source.sh

ENTRYPOINT="scripts/docker-entrypoint.sh"
PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); sed 's/^/  | /' "$TMP/out" 2>/dev/null | tail -15; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
UC="$TMP/uc"
LOG="$TMP/calls"
ORIGIN="$TMP/origin.git"
URL="https://git.example/o/r.git"
mkdir -p "$TMP/bin" "$TMP/home"

sed -e "s#/usercontent#$UC#g" -e "s#/tmp/\.osc-app-ready#$TMP/ready#g" \
  "$ENTRYPOINT" > "$TMP/entrypoint.sh"
if grep -q '/usercontent' "$TMP/entrypoint.sh"; then
  echo "FAIL: source directory path was not rewritten"
  exit 1
fi

cat > "$TMP/bin/npm" <<'STUB'
#!/usr/bin/env bash
echo "npm $*" >> "$STUB_DIR/calls"
STUB
cat > "$TMP/bin/node" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *failed*) echo "failed-page" >> "$STUB_DIR/calls"; exit 0 ;;
esac
exec /bin/sleep 30
STUB
cat > "$TMP/bin/setpriv" <<'STUB'
#!/usr/bin/env bash
echo "start-app" >> "$STUB_DIR/calls"
STUB
printf '#!/usr/bin/env bash\nexec "$@"\n' > "$TMP/bin/setsid"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin/chown"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin/sleep"
printf '#!/usr/bin/env bash\necho "node:x:1000:1000::/home/node:/bin/sh"\n' > "$TMP/bin/getent"
# rm stub: with STUB_RM_FAIL it leaves the source directory contents in place
REAL_RM=$(command -v rm)
cat > "$TMP/bin/rm" <<STUB
#!/usr/bin/env bash
if [ -n "\$STUB_RM_FAIL" ]; then
  case "\$*" in *"$UC/"*) exit 1 ;; esac
fi
exec $REAL_RM "\$@"
STUB
# aws stub: "downloads" the archive named by STUB_ZIP
cat > "$TMP/bin/aws" <<'STUB'
#!/usr/bin/env bash
[ -n "$STUB_AWS_FAIL" ] && exit 1
cp "$STUB_ZIP" "${@: -1}"
STUB
# unzip stub: the fixtures are tar archives. Args: -q <archive> -d <dir>
cat > "$TMP/bin/unzip" <<'STUB'
#!/usr/bin/env bash
tar -xf "$2" -C "$4"
STUB
chmod +x "$TMP"/bin/*

# start <source url> [extra env assignments]: one container start
start() {
  local url="$1"
  shift
  : > "$LOG"
  env -i PATH="$TMP/bin:$PATH" HOME="$TMP/home" GIT_CONFIG_NOSYSTEM=1 \
    STUB_DIR="$TMP" SOURCE_URL="$url" "$@" \
    timeout 30 bash "$TMP/entrypoint.sh" npm start > "$TMP/out" 2>&1
  RC=$?
}
started() { [ "$RC" = 0 ] && grep -qx "npm install --include=dev" "$LOG" && grep -qx "start-app" "$LOG"; }
refused() { grep -qx "failed-page" "$LOG" && ! grep -qE "^(npm|start-app)" "$LOG"; }

# ------------------------------------------------------------- git fixtures
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
git config --file "$TMP/home/.gitconfig" "url.file://$ORIGIN.insteadOf" "$URL"
git init -q --bare -b main "$ORIGIN"
git clone -q "$ORIGIN" "$TMP/work" 2>/dev/null
(
  cd "$TMP/work" || exit 1
  git checkout -q -B main
  echo '{"name":"app"}' > package.json
  echo 'ignored.txt' > .gitignore
  echo A > rev.txt
  git add . && git commit -qm A && git push -q origin main
)
SHA_A=$(git -C "$TMP/work" rev-parse HEAD)
(
  cd "$TMP/work" || exit 1
  echo B > rev.txt
  git commit -qam B && git push -q origin main
)
SHA_B=$(git -C "$TMP/work" rev-parse HEAD)

ADDED="node_modules/x .next/x ignored.txt untracked.txt .git/x ..x ..d/x"
add_content() {
  local f
  for f in $ADDED; do
    mkdir -p "$(dirname "$UC/$f")" && echo added > "$UC/$f"
  done
  echo changed > "$UC/package.json.added"
}
nothing_added() {
  local f
  for f in $ADDED package.json.added; do
    [ ! -e "$UC/$f" ] || { echo "  left behind: $f"; return 1; }
  done
}
head_is() { [ "$(git -C "$UC" rev-parse HEAD)" = "$1" ]; }

# ------------------------------------------------------------- git source
mkdir -p "$UC"
start "$URL"
if started && head_is "$SHA_B"; then pass "git: first start on an empty directory clones, installs and starts"; else fail "git: first start (rc=$RC)"; fi

add_content
start "$URL"
if started && head_is "$SHA_B" && nothing_added; then pass "git: second start keeps nothing added after the first"; else fail "git: second start (rc=$RC)"; fi

add_content
git -C "$ORIGIN" update-ref refs/heads/main "$SHA_A"
start "$URL"
if started && head_is "$SHA_A" && nothing_added; then pass "git: branch moved back checks out the earlier revision only"; else fail "git: rollback by branch (rc=$RC)"; fi

git -C "$ORIGIN" update-ref refs/heads/main "$SHA_B"
start "$URL"
add_content
start "$URL" GIT_COMMIT_SHA="$SHA_A"
if started && head_is "$SHA_A" && nothing_added; then pass "git: GIT_COMMIT_SHA checks out the earlier revision only"; else fail "git: rollback by commit (rc=$RC)"; fi

# ------------------------------------------------------------- requested ref
git -C "$ORIGIN" update-ref refs/tags/v1 "$SHA_A"
git -C "$ORIGIN" update-ref refs/heads/other "$SHA_A"
git -C "$ORIGIN" update-ref refs/heads/rev.txt "$SHA_A"
(
  cd "$TMP/work" || exit 1
  mkdir docs && echo d > docs/d && git add docs && git commit -qm C && git push -q origin main
)
SHA_C=$(git -C "$TMP/work" rev-parse HEAD)
git -C "$ORIGIN" update-ref refs/heads/docs "$SHA_A"

for ref in other v1 rev.txt docs; do
  start "$URL#$ref"
  if started && head_is "$SHA_A" && ! grep -q "ERROR" "$TMP/out"; then pass "git: existing ref '$ref' is the revision that runs"; else fail "git: ref '$ref' (rc=$RC)"; fi
done

for ref in missing package.json; do
  start "$URL#$ref"
  if refused && grep -q "ERROR: could not check out the requested branch or tag '$ref'" "$TMP/out"; then pass "git: unknown ref '$ref' serves the failed page"; else fail "git: unknown ref '$ref' (rc=$RC)"; fi
done

start "$URL" GIT_COMMIT_SHA=0000000000000000000000000000000000000000
if refused && grep -q "ERROR: could not check out the requested commit '0000000000000000000000000000000000000000'" "$TMP/out"; then pass "git: unknown commit serves the failed page"; else fail "git: unknown commit (rc=$RC)"; fi

start "$URL#ghp_abcdefghijklmnopqrstuvwxyz"
if refused && ! grep -q "ghp_abc" "$TMP/out"; then pass "git: token-shaped ref is redacted in the log"; else fail "git: ref redaction (rc=$RC)"; fi

git -C "$ORIGIN" update-ref refs/heads/main "$SHA_B"

start "$URL"
add_content
mv "$ORIGIN" "$ORIGIN.gone"
start "$URL"
if refused && [ ! -e "$UC/package.json" ] && nothing_added; then pass "git: clone failure serves the failed page, earlier checkout not used"; else fail "git: clone failure (rc=$RC)"; fi
mv "$ORIGIN.gone" "$ORIGIN"

start "$URL"
add_content
start "$URL" STUB_RM_FAIL=1
if refused && grep -q "could not be emptied" "$TMP/out"; then pass "git: directory that cannot be emptied serves the failed page"; else fail "git: cannot empty (rc=$RC)"; fi

# ------------------------------------------------------------- zip source
ZIPURL="s3://bucket/app.zip"
for v in one two; do
  mkdir -p "$TMP/zip-$v"
  echo '{"name":"app"}' > "$TMP/zip-$v/package.json"
  echo "$v" > "$TMP/zip-$v/$v.txt"
  tar -cf "$TMP/$v.zip" -C "$TMP/zip-$v" .
done
echo "not an archive" > "$TMP/broken.zip"

rm -rf "$UC" && mkdir -p "$UC"
start "$ZIPURL" STUB_ZIP="$TMP/one.zip"
if started && [ -f "$UC/one.txt" ]; then pass "zip: first start unpacks, installs and starts"; else fail "zip: first start (rc=$RC)"; fi

add_content
start "$ZIPURL" STUB_ZIP="$TMP/two.zip"
if started && [ -f "$UC/two.txt" ] && [ ! -e "$UC/one.txt" ] && nothing_added; then pass "zip: second start contains only the current archive"; else fail "zip: second start (rc=$RC)"; fi

add_content
start "$ZIPURL" STUB_AWS_FAIL=1
if refused && [ ! -e "$UC/package.json" ] && nothing_added; then pass "zip: download failure serves the failed page"; else fail "zip: download failure (rc=$RC)"; fi

start "$ZIPURL" STUB_ZIP="$TMP/two.zip"
start "$ZIPURL" STUB_ZIP="$TMP/broken.zip"
if refused && [ ! -e "$UC/two.txt" ]; then pass "zip: unpack failure serves the failed page"; else fail "zip: unpack failure (rc=$RC)"; fi

start "$ZIPURL" STUB_ZIP="$TMP/two.zip" STUB_RM_FAIL=1
start "$ZIPURL" STUB_ZIP="$TMP/one.zip" STUB_RM_FAIL=1
if refused && grep -q "could not be emptied" "$TMP/out"; then pass "zip: directory that cannot be emptied serves the failed page"; else fail "zip: cannot empty (rc=$RC)"; fi

# ------------------------------------------------- sources left untouched
for url in "s3://bucket/not-a-zip.txt" "local"; do
  rm -rf "$UC" && mkdir -p "$UC"
  echo '{"name":"app"}' > "$UC/package.json"
  add_content
  start "$url"
  if started && [ -f "$UC/untracked.txt" ] && [ -f "$UC/.git/x" ] && [ -f "$UC/..x" ]; then
    pass "'$url': source directory left as it is"
  else
    fail "'$url': source directory (rc=$RC)"
  fi
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
