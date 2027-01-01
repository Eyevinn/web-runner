#!/bin/bash
# Runs the entrypoint's runner-token exchange block against a stubbed curl.
# Usage: bash tests/test-entrypoint-credential-refused.sh
BLOCK=$(sed -n '/^if \[\[ ! -z "\$OSC_ACCESS_TOKEN" \]\] && \[\[ ! -z "\$CONFIG_SVC" \]\]; then/,/^fi$/p' scripts/docker-entrypoint.sh | sed '/^LOADED_CONFIG_EXPORTS=/q' | awk '{print} /^fi$/{exit}')
FAIL=0

run() {
  OUT=$(STUB_BODY="$1" STUB_HTTP="$2" BLOCK="$BLOCK" bash -c '
    OSC_ACCESS_TOKEN=secret-token-value
    CONFIG_SVC=mystore
    run_cancellable() { "$@"; }
    curl() { printf "%s\n%s\n" "$STUB_BODY" "$STUB_HTTP"; }
    eval "$BLOCK"
    echo "TOKEN_AFTER=$([ "$OSC_ACCESS_TOKEN" = fresh ] && echo fresh || echo other)"
  ' 2>&1)
  RC=$?
}
check() { if eval "$2"; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi; }
has() { echo "$OUT" | grep -qF -- "$1"; }

run '{"code":"refresh_token_expired","cause":"expired"}' 401
check "expired names its cause" 'has "runner credential refused: it has expired" && [ $RC -eq 1 ]'
check "expired names the step" 'has "update-my-app-config" && has "mystore"'
check "no token in log" '! has secret-token-value'
run '{"code":"refresh_token_expired","cause":"invalid"}' 401
check "invalid names its cause" 'has "runner credential refused: it failed verification" && [ $RC -eq 1 ]'
check "invalid never says expired" '! has expired'
run '{"code":"refresh_token_revoked"}' 401
check "revoked names its cause" 'has "runner credential refused: it has been revoked" && [ $RC -eq 1 ]'
run '{"code":"refresh_token_expired"}' 401
check "missing cause names none" 'has "runner credential refused." && ! has expired && [ $RC -eq 1 ]'
run '{"token":"fresh"}' 200
check "successful exchange" 'has TOKEN_AFTER=fresh && ! has refused && [ $RC -eq 0 ]'
exit $FAIL
