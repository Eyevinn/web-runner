#!/bin/bash

STAGING_DIR="/usercontent"

# Write commit metadata to a well-known file for platform visibility
write_commit_info() {
  local repo_dir="$1"
  if [ -d "$repo_dir/.git" ]; then
    local sha shortSha msg author date recentCommits
    sha=$(git -C "$repo_dir" rev-parse HEAD 2>/dev/null) || return 0
    shortSha=$(git -C "$repo_dir" rev-parse --short HEAD 2>/dev/null) || return 0
    msg=$(git -C "$repo_dir" log -1 --format='%s' 2>/dev/null) || return 0
    author=$(git -C "$repo_dir" log -1 --format='%an' 2>/dev/null) || return 0
    date=$(git -C "$repo_dir" log -1 --format='%aI' 2>/dev/null) || return 0
    recentCommits=$(git -C "$repo_dir" log -5 --format='%H' 2>/dev/null | while read -r c_sha; do
      jq -n \
        --arg sha "$c_sha" \
        --arg shortSha "$(git -C "$repo_dir" rev-parse --short "$c_sha" 2>/dev/null)" \
        --arg message "$(git -C "$repo_dir" log -1 --format='%s' "$c_sha" 2>/dev/null)" \
        --arg author "$(git -C "$repo_dir" log -1 --format='%an' "$c_sha" 2>/dev/null)" \
        --arg date "$(git -C "$repo_dir" log -1 --format='%aI' "$c_sha" 2>/dev/null)" \
        '{sha:$sha,shortSha:$shortSha,message:$message,author:$author,date:$date}'
    done | jq -s '.' 2>/dev/null) || recentCommits='[]'
    jq -n \
      --arg sha "$sha" \
      --arg shortSha "$shortSha" \
      --arg message "$msg" \
      --arg author "$author" \
      --arg date "$date" \
      --argjson recentCommits "$recentCommits" \
      '{sha:$sha,shortSha:$shortSha,message:$message,author:$author,date:$date,recentCommits:$recentCommits}' \
      > "$repo_dir/.commit-info.json" 2>/dev/null || true
    echo "Commit info: $(jq -r '.shortSha + " - " + .message' "$repo_dir/.commit-info.json" 2>/dev/null || echo 'unavailable')"
    # Exclude .commit-info.json from git status so build steps asserting a clean
    # working tree are not broken by a platform-generated file. Use
    # rev-parse --git-path so this works with worktrees where .git is a file.
    if git -C "$repo_dir" rev-parse --git-dir >/dev/null 2>&1; then
      local excl
      excl="$(git -C "$repo_dir" rev-parse --git-path info/exclude 2>/dev/null)"
      # git prints this path relative to the -C directory, not to this script's
      # cwd (/runner), so make it absolute before touching it.
      case "$excl" in /*) ;; *) excl="$repo_dir/$excl" ;; esac
      mkdir -p "$(dirname "$excl")"
      grep -qxF '.commit-info.json' "$excl" 2>/dev/null || echo '.commit-info.json' >> "$excl"
    fi
  fi
}

# True if package.json in directory $1 has "osc": {"publicCommitInfo": true}.
public_commit_info_opted_in() {
  local pkg="$1/package.json"
  [ -f "$pkg" ] && [ ! -L "$pkg" ] && jq -e '.osc.publicCommitInfo == true' "$pkg" >/dev/null 2>&1
}

# Write the public copy of the commit info ($1) for the app in directory $2.
# A source cloned with a credential publishes only the hashes unless it opts in.
publish_commit_info() {
  local src="$1" work_dir="$2"
  local dest="$work_dir/public/__osc/commit-info.json"
  [ -f "$src" ] || return 0
  mkdir -p "$work_dir/public/__osc"
  if [ "$OSC_COMMIT_INFO_VISIBILITY" = "full" ] || public_commit_info_opted_in "$work_dir"; then
    cp "$src" "$dest"
  else
    rm -f "$dest"
    jq '{sha,shortSha}' "$src" > "$dest" || rm -f "$dest"
  fi
}

if [ -z "$SOURCE_URL" ] && [ -z "$GITHUB_URL" ]; then
  echo "SOURCE_URL or GITHUB_URL must be set. Exiting."
  exit 1
fi

# Backward compat: GITHUB_URL env var is treated as a GitHub HTTPS URL.
# If it already looks like a full HTTPS URL use it as-is; otherwise prepend
# the github.com base so that bare "owner/repo" values still work.
if [[ -z "$SOURCE_URL" ]] && [[ ! -z "$GITHUB_URL" ]]; then
  if [[ "$GITHUB_URL" =~ ^https?:// ]]; then
    SOURCE_URL="$GITHUB_URL"
  else
    SOURCE_URL="https://github.com/$GITHUB_URL"
  fi
fi

# Prefer GIT_TOKEN; fall back to GITHUB_TOKEN for backward compatibility
TOKEN="${GIT_TOKEN:-$GITHUB_TOKEN}"

# A source cloned with a credential (token, or user info in the URL) is treated
# as private. Decided here, before the config service exports anything.
SOURCE_AUTHORITY="${SOURCE_URL#*://}"
SOURCE_AUTHORITY="${SOURCE_AUTHORITY%%/*}"
OSC_COMMIT_INFO_VISIBILITY="full"
if [[ -n "$TOKEN" ]] || [[ "$SOURCE_URL" =~ ^https?:// && "$SOURCE_AUTHORITY" == *@* ]]; then
  OSC_COMMIT_INFO_VISIBILITY="hashes"
fi

if [[ ! -z "$SOURCE_URL" ]] && [[ "$SOURCE_URL" =~ ^https?:// ]]; then
  GIT_URL="$SOURCE_URL"
elif [[ ! -z "$SOURCE_URL" ]] && [[ "$SOURCE_URL" =~ ^s3://.*$ ]]; then
  S3_URL="$SOURCE_URL"
fi

# Remove anything credential-shaped from a requested ref before it is logged.
redact_ref() {
  printf '%s' "$1" | sed -r 's/gh[pso]_[A-Za-z0-9]{20,}/[REDACTED]/g; s#://[^/]*@#://[REDACTED]@#g'
}

# Serve the failed page instead of installing, building or starting anything.
fail_source() {
  echo "Not starting the application: $1"
  kill $LOADING_PID 2>/dev/null
  wait $LOADING_PID 2>/dev/null
  trap - EXIT
  OSC_COMMIT_INFO_VISIBILITY="$OSC_COMMIT_INFO_VISIBILITY" exec node /runner/loading-server.js error-page.html failed
}

# Empty the source directory, repository metadata included, so that nothing
# from an earlier start is installed, built or run. Fails if anything is left.
# Deletes with rm only: tests/test-entrypoint-clone-retry.sh stubs it.
empty_source_dir() {
  local left
  run_cancellable rm -rf /usercontent/* /usercontent/.[!.]* /usercontent/..?*
  left=$(ls -A /usercontent/) && [ -z "$left" ]
}

# BEGIN signal-handling
# Graceful shutdown (Eyevinn/osaas-deploy-manager#1969).
#
# Kubernetes sends SIGTERM to the container's PID 1 on restart/redeploy and
# SIGKILLs it after the grace period. tini (the image ENTRYPOINT) forwards the
# signal to this script, and this script has to hand it on:
#  - while preparing the app (clone, install, build) every long-running step is
#    started as a background job and waited on, because bash defers a trap
#    until the current *foreground* command has finished;
#  - while the app runs, SIGTERM is sent once to each leaf process of the app's
#    process group (the server itself, not npm/yarn/sh wrappers that may or may
#    not forward it), and the script waits until the group is gone and exits
#    with the app's status, so the app gets the whole grace period to drain.
SHUTDOWN=0
CHILD_PID=""
APP_PID=""
LOADING_PID=""
SIGNALLED_PIDS=" "
# PATH as the container started, before any configuration is loaded.
readonly OSC_RUNNER_STARTUP_PATH="$PATH"

# Once the app is started, the commands this script runs must not take their
# environment or working directory from the app. Removes the export attribute
# from every variable (the script keeps the values), then exports only what the
# runner's own commands need: the startup PATH, and PORT and SUB_PATH for the
# loading server. Shell builtins only.
reset_runner_environment() {
  local osc_name
  unset IFS
  for osc_name in $(compgen -e); do
    export -n "$osc_name"
  done
  PATH="$OSC_RUNNER_STARTUP_PATH"
  export PATH PORT SUB_PATH
  cd /runner 2>/dev/null || cd /
}

# Run a command as a background job so a pending SIGTERM/SIGINT trap fires at
# once. Returns the command's exit status.
run_cancellable() {
  "$@" &
  CHILD_PID=$!
  wait "$CHILD_PID"
  local rc=$?
  CHILD_PID=""
  return $rc
}

# Print "<pid> <ppid>" for every live (non-zombie) process in process group $1.
# /proc/<pid>/stat is "pid (comm) state ppid pgrp ..."; comm may contain
# spaces and parentheses, so everything up to the last ") " is dropped first.
app_group_members() {
  local pgid="$1" stat rest state ppid pgrp f pid
  for f in /proc/[0-9]*/stat; do
    stat=$(cat "$f" 2>/dev/null) || continue
    rest="${stat##*) }"
    read -r state ppid pgrp _ <<< "$rest"
    [ "$pgrp" = "$pgid" ] || continue
    [ "$state" = "Z" ] && continue
    pid="${f#/proc/}"
    echo "${pid%%/*} $ppid"
  done
}

# Send SIGTERM once to every member of the app's process group that has no
# child inside that group (the leaves).
signal_app_leaves() {
  local members pid ppid parents=" "
  members=$(app_group_members "$APP_PID")
  while read -r pid ppid; do
    [ -n "$pid" ] && parents="$parents$ppid "
  done <<< "$members"
  while read -r pid ppid; do
    [ -n "$pid" ] || continue
    case "$parents" in *" $pid "*) continue ;; esac
    case "$SIGNALLED_PIDS" in *" $pid "*) continue ;; esac
    SIGNALLED_PIDS="$SIGNALLED_PIDS$pid "
    echo "Received shutdown signal, sending SIGTERM to application process $pid"
    kill -TERM "$pid" 2>/dev/null
  done <<< "$members"
}

on_term() {
  SHUTDOWN=1
  if [ -n "$APP_PID" ]; then
    reset_runner_environment
    # Application is running: forward and let the main loop wait for it.
    signal_app_leaves
    return 0
  fi
  echo "Received shutdown signal during startup, exiting"
  [ -n "$CHILD_PID" ] && kill -TERM "$CHILD_PID" 2>/dev/null
  [ -n "$LOADING_PID" ] && kill "$LOADING_PID" 2>/dev/null
  exit 143
}
# END signal-handling

trap on_term TERM INT

# Readiness marker for the slot probe (contract with osaas-deploy-manager#2632).
# Present only while the app itself accepts connections on 8080: never while
# the loading page or error page is served. Start without a stale one.
# The path is the runner's own: a reserved, read-only name that loaded
# configuration cannot redirect.
readonly OSC_RUNNER_READY_MARKER=/tmp/.osc-app-ready
rm -f "$OSC_RUNNER_READY_MARKER"

OSC_COMMIT_INFO_VISIBILITY="$OSC_COMMIT_INFO_VISIBILITY" node /runner/loading-server.js &
LOADING_PID=$!
trap 'kill $LOADING_PID 2>/dev/null; wait $LOADING_PID 2>/dev/null' EXIT

if [[ ! -z "$GIT_URL" ]]; then
  # Extract host and path from the URL dynamically (supports any HTTPS git host)
  GIT_HOST="${GIT_URL#*://}"   # strip scheme
  GIT_HOST="${GIT_HOST%%/*}"   # keep only the hostname (may include user:pass@ if SOURCE_URL embeds credentials)
  # Variant with any embedded credentials stripped — used for log lines and the
  # persisted remote URL so that PATs never leak into pod logs or .git/config.
  # When SOURCE_URL has no credentials, this is identical to GIT_HOST.
  GIT_HOST_PUBLIC="${GIT_HOST##*@}"
  GIT_PATH="/${GIT_URL#*://*/}"
  [[ "/${GIT_URL}" == "${GIT_PATH}" ]] && GIT_PATH="/"

  # Extract branch from URL fragment (e.g. #feat/seo-meta-fix-sprint/)
  branch=""
  if [[ "$GIT_URL" == *"#"* ]]; then
    branch="${GIT_URL#*#}"
    branch="${branch%/}"        # strip trailing slash if present
    GIT_PATH="${GIT_PATH%%#*}"  # remove fragment from path
  fi

  # Credentials travel via an HTTP Authorization header (git -c
  # http.<url>.extraheader=...) instead of being embedded in the clone/fetch
  # URL — the same technique actions/checkout uses. A -c value passed to a
  # single git invocation is never persisted to .git/config, and since it
  # isn't part of the URL string it cannot appear in "fatal: ... for '<url>'"
  # -style output either. That URL-in-stderr behavior is exactly how the PAT
  # was leaking into pod logs (promtail -> Loki): git itself echoes the URL
  # argument back on a failed clone/fetch, regardless of what this script
  # logs — embedding the token in the URL argument was the vulnerability,
  # not anything this script explicitly printed.
  #
  # The header config is scoped to the exact host being cloned/fetched from
  # (http.https://<host>/.extraheader), NOT a bare http.extraheader. An
  # unscoped extraheader is attached to every request git makes for the
  # invocation, including a redirect to a different host; scoping it means
  # git only attaches the header when the request host matches
  # GIT_HOST_PUBLIC. Empirically verified: a config key of
  # "http.https://<host>/.extraheader" is sent on requests to that exact
  # host (scheme+host must match) and is NOT sent on requests to a
  # different host, whereas a bare "http.extraheader" is sent to every
  # host — see PR #56 discussion.
  GIT_AUTH_ARGS=()
  if [[ ! -z "$TOKEN" ]]; then
    AUTH_B64=$(printf '%s' "x-access-token:${TOKEN}" | base64 | tr -d '\n')
    GIT_AUTH_ARGS=(-c "http.https://${GIT_HOST_PUBLIC}/.extraheader=AUTHORIZATION: basic ${AUTH_B64}")
  elif [[ "$GIT_HOST" != "$GIT_HOST_PUBLIC" ]]; then
    # Gitea: SOURCE_URL pre-embeds user:pass@host — reuse it as the
    # Basic-Auth pair instead of putting it back into the URL.
    # Use %@* (single %, shortest suffix match) to split on the LAST "@",
    # matching the ##*@ (longest prefix match) convention already used for
    # GIT_HOST_PUBLIC above. A password containing a literal "@" (e.g.
    # "oscadmin:pa@ss@host") must keep the full password — %%@* (longest
    # suffix match) would incorrectly split on the FIRST "@" and silently
    # truncate the password.
    CREDS="${GIT_HOST%@*}"
    AUTH_B64=$(printf '%s' "$CREDS" | base64 | tr -d '\n')
    GIT_AUTH_ARGS=(-c "http.https://${GIT_HOST_PUBLIC}/.extraheader=AUTHORIZATION: basic ${AUTH_B64}")
  fi

  # Defense in depth: redact any credential-shaped token from a git
  # command's own stderr, in case some other/future git diagnostic leaks
  # something sensitive we haven't anticipated. 2> >(...) is process
  # substitution, not a pipe, so it does not affect the wrapped command's
  # exit code ($?), which the exit-code checks below rely on.
  git_scrub_stderr() {
    "$@" 2> >(sed -r 's/gh[pso]_[A-Za-z0-9]{20,}/[REDACTED]/g; s/([Bb]asic )[A-Za-z0-9+\/=]{8,}/\1[REDACTED]/g' >&2)
  }

  git config --global --add safe.directory /usercontent

  # Every start clones into an empty directory. The URL is always
  # credential-free; auth (if any) travels
  # via GIT_AUTH_ARGS, so origin is never set with embedded credentials in
  # the first place and there is nothing to scrub after cloning.
  echo "ensure staging dir is empty"
  if ! empty_source_dir; then
    fail_source "the source directory could not be emptied."
  fi
  echo "cloning https://${GIT_HOST_PUBLIC}${GIT_PATH}"
  # BEGIN clone-retry
  # Retry a failed fresh clone with bounded backoff (a transient 5xx or
  # network error at pod start must not leave the app on the failed page
  # forever). Auth and not-found failures are permanent: one attempt only.
  # Returns 0 on success, 1 when the clone failed for good.
  clone_with_retry() {
    local waits=(5 10 20 40 60 60) # seconds between attempts (~3 min total)
    local max_attempts=$(( ${#waits[@]} + 1 ))
    local attempt=1 rc errfile reason
    errfile=$(mktemp)
    while :; do
      if [ "$attempt" -gt 1 ]; then
        # A partial clone would make the next attempt fail with "destination path exists"
        rm -rf /usercontent/* /usercontent/.[!.]* /usercontent/..?*
      fi
      : > "$errfile"
      run_cancellable git_scrub_stderr git "${GIT_AUTH_ARGS[@]}" clone "https://${GIT_HOST_PUBLIC}${GIT_PATH}" /usercontent/ 2>"$errfile"
      rc=$?
      if [ $rc -eq 0 ]; then
        cat "$errfile" >&2
        rm -f "$errfile"
        return 0
      fi
      # The stderr scrubber is a process substitution: give it a moment to flush
      run_cancellable sleep 1
      cat "$errfile" >&2
      reason=$(tr '\n' ' ' < "$errfile" | cut -c1-200)
      if grep -qi "expired\|unauthorized\|401\|403\|404\|not found\|could not read Username\|Authentication failed" "$errfile"; then
        echo "ERROR: clone failed with a permanent error (exit code $rc), not retrying"
        rm -f "$errfile"
        return 1
      fi
      if [ "$attempt" -ge "$max_attempts" ]; then
        echo "ERROR: clone failed after $attempt attempt(s) (exit code $rc)"
        rm -f "$errfile"
        return 1
      fi
      echo "WARNING: clone failed (attempt $attempt/$max_attempts, exit code $rc: $reason) — retrying in ${waits[$((attempt - 1))]}s"
      run_cancellable sleep "${waits[$((attempt - 1))]}"
      attempt=$((attempt + 1))
    done
  }
  # END clone-retry
  if ! clone_with_retry; then
    echo "Not starting the application: the source could not be cloned."
    kill $LOADING_PID 2>/dev/null
    wait $LOADING_PID 2>/dev/null
    trap - EXIT
    OSC_COMMIT_INFO_VISIBILITY="$OSC_COMMIT_INFO_VISIBILITY" exec node /runner/loading-server.js error-page.html failed
  fi
  if [ -n "${GIT_COMMIT_SHA:-}" ]; then
    echo "checking out exact commit: $GIT_COMMIT_SHA"
    run_cancellable git_scrub_stderr git -C /usercontent/ "${GIT_AUTH_ARGS[@]}" fetch origin "$GIT_COMMIT_SHA" 2>/dev/null || true
    git_scrub_stderr git -C /usercontent/ checkout --detach "$GIT_COMMIT_SHA" -- ||
      fail_source "ERROR: could not check out the requested commit '$(redact_ref "$GIT_COMMIT_SHA")': see the git error above. Check that the commit exists in the repository."
  elif [[ ! -z "$branch" ]]; then
    echo "checking out branch: $(redact_ref "$branch")"
    # The trailing -- makes git read the value as a ref, never as a file path
    git_scrub_stderr git -C /usercontent/ checkout "$branch" -- ||
      fail_source "ERROR: could not check out the requested branch or tag '$(redact_ref "$branch")': see the git error above. Check that it exists in the repository."
  fi
  write_commit_info /usercontent
elif [[ ! -z "$S3_URL" ]]; then
  if [[ "$S3_URL" =~ ^.*\.zip$ ]]; then
    echo "ensure staging dir is empty"
    if ! empty_source_dir; then
      fail_source "the source directory could not be emptied."
    fi
    rm -f /usercontent.zip
    echo "downloading $S3_URL"
    if [[ ! -z "$S3_ENDPOINT_URL" ]]; then
      echo "using S3 endpoint URL: $S3_ENDPOINT_URL"
      run_cancellable aws s3 cp --endpoint-url "$S3_ENDPOINT_URL" "$S3_URL" /usercontent.zip
    else
      run_cancellable aws s3 cp "$S3_URL" /usercontent.zip
    fi
    if [ $? -ne 0 ]; then
      fail_source "the source could not be downloaded."
    fi
    echo "unzipping /usercontent.zip"
    if ! run_cancellable unzip -q /usercontent.zip -d /usercontent/; then
      fail_source "the source could not be unpacked."
    fi
    rm -f /usercontent.zip
    # Remove any node_modules directory if it exists
    rm -rf /usercontent/node_modules
  fi
fi

chown node:node -R /usercontent/

# Exchange runner refresh token for a fresh PAT (if applicable).
# Uses -s (not -f) so the response body is always captured, even on 4xx errors.
# This lets us distinguish a revoked/expired runner token (hard fail) from an
# app that still uses a classic long-lived PAT (backward-compat fallback).
# Transient failures (5xx, network errors) are retried up to 3 times with a
# 3-second backoff before falling back to the stored token.
if [[ ! -z "$OSC_ACCESS_TOKEN" ]] && [[ ! -z "$CONFIG_SVC" ]]; then
  REFRESH_HTTP=""
  REFRESH_JSON=""
  TOKEN_SVC_URL="https://token.svc.${OSC_ENV:-prod}.osaas.io"

  for REFRESH_ATTEMPT in 1 2 3; do
    refresh_out_file=$(mktemp)
    # The request body is read from a 0600 temp file so the token never
    # appears in curl's argv (visible in the pod process list).
    refresh_body_file=$(mktemp)
    chmod 600 "$refresh_body_file"
    printf '{"token":"%s"}' "$OSC_ACCESS_TOKEN" > "$refresh_body_file"
    run_cancellable curl -s -w "\n%{http_code}" -X POST \
      "${TOKEN_SVC_URL}/runner-token/refresh" \
      -H "Content-Type: application/json" \
      --data @"$refresh_body_file" > "$refresh_out_file" 2>/dev/null
    REFRESH_BODY=$(cat "$refresh_out_file")
    rm -f "$refresh_out_file" "$refresh_body_file"
    REFRESH_HTTP=$(echo "$REFRESH_BODY" | tail -1)
    REFRESH_JSON=$(echo "$REFRESH_BODY" | head -n -1)

    # On a definitive response (200 or 401), stop retrying immediately —
    # only transient/network failures (empty HTTP code or 5xx) are worth retrying.
    if [ "$REFRESH_HTTP" = "200" ] || [ "$REFRESH_HTTP" = "401" ]; then
      break
    fi

    if [ "$REFRESH_ATTEMPT" -lt 3 ]; then
      echo "[CONFIG] WARNING: token refresh attempt $REFRESH_ATTEMPT failed (HTTP '$REFRESH_HTTP'), retrying in 3s..."
      run_cancellable sleep 3
    fi
  done

  if [ "$REFRESH_HTTP" = "200" ] && [ ! -z "$REFRESH_JSON" ]; then
    FRESH_PAT=$(echo "$REFRESH_JSON" | jq -r '.token // empty')
    if [ ! -z "$FRESH_PAT" ]; then
      export OSC_ACCESS_TOKEN="$FRESH_PAT"
      echo "[CONFIG] Refreshed access token via runner refresh token"
    fi
  elif [ "$REFRESH_HTTP" = "401" ]; then
    REFRESH_CODE=$(echo "$REFRESH_JSON" | jq -r '.code // empty' 2>/dev/null)
    case "$REFRESH_CODE" in
      refresh_token_expired|refresh_token_revoked)
        # The runner refresh token itself has expired or been revoked.
        # Falling back silently would produce a misleading "Authorization token
        # expired" from app-config-svc. Exit with a clear message instead so the
        # pod enters CrashLoopBackOff with actionable output in the logs.
        REFRESH_CAUSE=$(echo "$REFRESH_JSON" | jq -r '.cause // empty' 2>/dev/null)
        if [ "$REFRESH_CODE" = "refresh_token_revoked" ]; then
          echo "[CONFIG] ERROR: runner credential refused: it has been revoked."
        elif [ "$REFRESH_CAUSE" = "expired" ]; then
          echo "[CONFIG] ERROR: runner credential refused: it has expired."
        elif [ "$REFRESH_CAUSE" = "invalid" ]; then
          echo "[CONFIG] ERROR: runner credential refused: it failed verification."
        else
          echo "[CONFIG] ERROR: runner credential refused."
        fi
        echo "[CONFIG] Action required: bind the same parameter store '$CONFIG_SVC' again with the 'update-my-app-config' MCP tool or PATCH /myapps/{appId}/config. A fine-grained access token cannot do this."
        exit 1
        ;;
      refresh_token_invalid)
        # OSC_ACCESS_TOKEN is a classic long-lived PAT, not a runner refresh token.
        # Use it as-is — this is the intended backward-compat path for older apps.
        ;;
      *)
        # Unexpected 401 — fall back to original token (transient or unknown auth error)
        echo "[CONFIG] WARNING: Runner token refresh returned HTTP 401 (code='$REFRESH_CODE') — using original token"
        ;;
    esac
  else
    # Non-200, non-401 after all retries (5xx, network error, etc.) — fall back to
    # original token so transient infrastructure issues don't hard-block app startup.
    echo "[CONFIG] WARNING: token refresh failed after 3 attempts (last HTTP '$REFRESH_HTTP') — using original token"
  fi
fi

LOADED_CONFIG_EXPORTS=""
if [[ ! -z "$OSC_ACCESS_TOKEN" ]] && [[ ! -z "$CONFIG_SVC" ]]; then
  echo "[CONFIG] Loading environment variables from config service '$CONFIG_SVC'"
  config_err_file=$(mktemp)
  config_failed=0
  config_fail_reason=""
  # Bounded retry (Eyevinn/web-runner#85, decision A4): at most 7 attempts,
  # waits 5 10 20 40 60 (the last repeats), 240 s wall-clock cap from the first
  # attempt. Wall clock comes from `date +%s`, not $SECONDS.
  config_waits=(5 10 20 40 60 60)
  config_max_attempts=7
  config_window_secs=240
  config_attempt=1
  config_start=$(date +%s)
  while true; do
    config_failed=0
    config_out_file=$(mktemp)
    run_cancellable timeout 60s /usr/local/bin/osc web config-to-env ${OSC_ENV:+--env "$OSC_ENV"} "$CONFIG_SVC" >"$config_out_file" 2>"$config_err_file"
    config_exit=$?
    config_env_output=$(cat "$config_out_file")
    rm -f "$config_out_file"
    config_err_output=$(cat "$config_err_file")
    valid_exports=""
    # busybox timeout returns the command's own status, not 124, so a CLI that
    # the timeout killed shows up as 143 (128+15) or as a SIGTERM message.
    if [ $config_exit -eq 124 ] || [ $config_exit -eq 143 ] || echo "$config_err_output" | grep -q "signal SIGTERM"; then
      config_failed=1
      config_fail_reason="config-to-env timed out after 60s"
    elif [ $config_exit -ne 0 ]; then
      config_failed=1
      config_fail_reason="exit code $config_exit"
    else
      # Only eval lines that are valid shell export statements to prevent
      # executing error messages or malformed output as shell commands
      valid_exports=$(echo "$config_env_output" | grep "^export [A-Za-z_][A-Za-z0-9_]*=")
      if [ -z "$valid_exports" ] && [ -n "$config_env_output" ]; then
        config_failed=1
        config_fail_reason="config service returned output with no valid export statements"
      fi
    fi
    if [ $config_failed -eq 0 ]; then
      break
    fi
    # Auth and not-found failures are permanent: do not retry
    if echo "$config_env_output $config_err_output" | grep -qi "expired\|unauthorized\|401\|not found\|404"; then
      break
    fi
    if [ $config_attempt -ge $config_max_attempts ]; then
      break
    fi
    config_wait=${config_waits[$((config_attempt - 1))]}
    config_elapsed=$(( $(date +%s) - config_start ))
    if [ $((config_elapsed + config_wait)) -ge $config_window_secs ]; then
      break
    fi
    echo "[CONFIG] WARNING: Failed to load config (attempt $config_attempt/$config_max_attempts: $config_fail_reason) — retrying in ${config_wait}s"
    config_attempt=$((config_attempt + 1))
    run_cancellable sleep "$config_wait"
  done
  rm -f "$config_err_file"

  if [ $config_failed -eq 1 ]; then
    echo "[CONFIG] ERROR: Failed to load config from '$CONFIG_SVC' ($config_fail_reason, exit code $config_exit)."
    # Never print config_env_output: it carries decrypted secrets as
    # `export NAME=value` lines. Only stderr is echoed, with export lines and
    # credential-shaped tokens removed. The raw variables are still used for
    # the pattern matching below.
    config_safe_output=$(printf '%s' "$config_err_output" | grep -v '^export ' | sed -r 's/gh[pso]_[A-Za-z0-9]{20,}/[REDACTED]/g; s/([Bb]asic )[A-Za-z0-9+\/=]{8,}/\1[REDACTED]/g' | tr '\n' ' ')
    echo "[CONFIG] Diagnostic output (stdout withheld, may contain secrets): $config_safe_output"
    if echo "$config_env_output $config_err_output" | grep -qi "expired\|unauthorized\|401"; then
      echo "[CONFIG] Action required: Your OSC_ACCESS_TOKEN may have expired."
      echo "[CONFIG] Action required: bind the same parameter store '$CONFIG_SVC' again with the 'update-my-app-config' MCP tool or PATCH /myapps/{appId}/config. A fine-grained access token cannot do this."
    fi
    echo "[CONFIG] Not starting the application without its configuration."
    kill $LOADING_PID 2>/dev/null
    wait $LOADING_PID 2>/dev/null
    trap - EXIT
    OSC_COMMIT_INFO_VISIBILITY="$OSC_COMMIT_INFO_VISIBILITY" exec node /runner/loading-server.js error-page.html failed
  fi

  if [ -n "$valid_exports" ]; then
    eval "$valid_exports"
    var_count=$(echo "$valid_exports" | wc -l | tr -d ' ')
    echo "[CONFIG] Loaded $var_count environment variable(s) — available for build and runtime"
    # Save for later: write to .env.osc when SUB_PATH is set (see below)
    LOADED_CONFIG_EXPORTS="$valid_exports"
  else
    echo "[CONFIG] Config service '$CONFIG_SVC' has no parameters"
  fi
fi

if [[ -z "$APP_URL" ]] && [[ ! -z "$OSC_HOSTNAME" ]]; then
  export APP_URL="https://$OSC_HOSTNAME"
  echo "APP_URL set to $APP_URL"
fi

if [[ -z "$AUTH_URL" ]] && [[ ! -z "$OSC_HOSTNAME" ]]; then
  if [[ ! -z "$AUTH_PATH" ]]; then
    export AUTH_URL="https://$OSC_HOSTNAME$AUTH_PATH"
  else
    export AUTH_URL="https://$OSC_HOSTNAME/api/auth"
  fi
  echo "AUTH_URL set to $AUTH_URL"
fi

WORK_DIR="/usercontent"
if [[ ! -z "$SUB_PATH" ]]; then
  WORK_DIR="/usercontent/$SUB_PATH"
  if [[ ! -d "$WORK_DIR" ]]; then
    echo "Error: SUB_PATH directory '$WORK_DIR' does not exist"
    exit 1
  fi
  echo "Using SUB_PATH: $SUB_PATH (working directory: $WORK_DIR)"

  # When using subPath, write config vars to .env.osc so workspace start scripts
  # can load them via dotenv (or equivalent) regardless of shell inheritance.
  # This is necessary because workspace-specific package scripts may be launched
  # in a new shell context that does not inherit the exports evaluated above.
  if [[ -n "$LOADED_CONFIG_EXPORTS" ]]; then
    echo "$LOADED_CONFIG_EXPORTS" | sed 's/^export //' > "$WORK_DIR/.env.osc"
    echo "[CONFIG] Wrote config vars to $WORK_DIR/.env.osc for workspace isolation compatibility"
  fi
fi

# ---------------------------------------------------------------------------
# engines.node / packageManager detection
#
# Both fields live in the deployed app's package.json ($WORK_DIR/package.json)
# and must be resolved before the install step below, since
# they determine which Node binary and which package manager to use.
#
# When package.json has neither field (the overwhelming majority of existing
# apps), PM_NAME stays "npm", LOCKFILE_NAME stays "package-lock.json", and
# the install/build/start commands are unchanged from before this feature.
# ---------------------------------------------------------------------------
PKG_JSON="$WORK_DIR/package.json"
NODE_IMAGE_DEFAULT_MAJOR=24
PM_NAME="npm"
PM_VERSION=""
PM_RUN_BIN="npm"
PACKAGE_MANAGER_FIELD=""

has_script() {
  [ -f "$PKG_JSON" ] && jq -e --arg s "$1" '.scripts[$s] != null' "$PKG_JSON" >/dev/null 2>&1
}

if [ -f "$PKG_JSON" ]; then
  # --- engines.node: switch to an alternate pre-installed Node major if ---
  # --- the app pins one different from the image default.               ---
  ENGINES_NODE=$(jq -r '.engines.node // empty' "$PKG_JSON" 2>/dev/null)
  if [ -n "$ENGINES_NODE" ]; then
    # This is not a full semver-range resolver: we take the first integer
    # in the field as the intended major version (covers ">=20 <21",
    # "^20.11.0", "~20", "20.x", "20.11.0", etc). That's enough to pick
    # one of the majors bundled in this image.
    REQUESTED_MAJOR=$(echo "$ENGINES_NODE" | grep -oE '[0-9]+' | head -1)
    if [ -z "$REQUESTED_MAJOR" ]; then
      echo "engines.node ('$ENGINES_NODE') could not be parsed — using image default Node $NODE_IMAGE_DEFAULT_MAJOR"
    elif [ "$REQUESTED_MAJOR" = "$NODE_IMAGE_DEFAULT_MAJOR" ]; then
      echo "engines.node ('$ENGINES_NODE') is satisfied by the image default Node $NODE_IMAGE_DEFAULT_MAJOR"
    elif [ -x "/opt/nodejs/$REQUESTED_MAJOR/bin/node" ]; then
      echo "engines.node ('$ENGINES_NODE') requests Node $REQUESTED_MAJOR — switching from image default Node $NODE_IMAGE_DEFAULT_MAJOR"
      export PATH="/opt/nodejs/$REQUESTED_MAJOR/bin:$PATH"
    else
      echo "engines.node ('$ENGINES_NODE') requests Node $REQUESTED_MAJOR, which is not bundled in this image (available: 18, 20, 22, $NODE_IMAGE_DEFAULT_MAJOR) — falling back to image default Node $NODE_IMAGE_DEFAULT_MAJOR"
    fi
  fi

  # --- packageManager: activate the Corepack-managed manager the app pins ---
  PACKAGE_MANAGER_FIELD=$(jq -r '.packageManager // empty' "$PKG_JSON" 2>/dev/null)
  if [ -n "$PACKAGE_MANAGER_FIELD" ]; then
    CANDIDATE_PM_NAME="${PACKAGE_MANAGER_FIELD%%@*}"
    case "$CANDIDATE_PM_NAME" in
      pnpm | yarn)
        PM_NAME="$CANDIDATE_PM_NAME"
        PM_VERSION="${PACKAGE_MANAGER_FIELD#*@}"
        [ "$PM_VERSION" = "$PACKAGE_MANAGER_FIELD" ] && PM_VERSION=""
        PM_RUN_BIN="$PM_NAME"
        echo "packageManager '$PACKAGE_MANAGER_FIELD' detected — using Corepack-managed $PM_NAME"
        ;;
      npm)
        echo "packageManager '$PACKAGE_MANAGER_FIELD' detected — npm is already the default, no change"
        ;;
      *)
        echo "packageManager '$PACKAGE_MANAGER_FIELD' is not a manager this runner activates via Corepack (supported: pnpm, yarn) — using npm"
        ;;
    esac
  fi
fi

# Earlier runner versions linked .next/cache into /data. The source directory can
# outlive the container, so drop that link and let the build create a real
# directory. readlink only reads the link itself.
if [ -L "$WORK_DIR/.next/cache" ] && [ "$(readlink "$WORK_DIR/.next/cache")" = "/data/next-cache" ]; then
  rm -f "$WORK_DIR/.next/cache"
fi

# The lockfile the install step looks for depends on the detected package
# manager. Every start installs: nothing is restored from an earlier one.
LOCKFILE_NAME="package-lock.json"
case "$PM_NAME" in
  pnpm) LOCKFILE_NAME="pnpm-lock.yaml" ;;
  yarn) LOCKFILE_NAME="yarn.lock" ;;
esac

cd "$WORK_DIR"
# Global husky install is unrelated to the app's own package manager choice
# (it's a platform-level convenience for npm's "prepare" lifecycle script),
# so it always uses npm regardless of the detected packageManager.
run_cancellable npm install -g husky 2>/dev/null || true

case "$PM_NAME" in
  pnpm)
    if [ -f "$WORK_DIR/$LOCKFILE_NAME" ]; then
      echo "running pnpm install --frozen-lockfile"
      run_cancellable pnpm install --frozen-lockfile
    else
      echo "running pnpm install (no lockfile present)"
      run_cancellable pnpm install
    fi
    ;;
  yarn)
    if [[ "$PM_VERSION" == 1.* ]]; then
      if [ -f "$WORK_DIR/$LOCKFILE_NAME" ]; then
        echo "running yarn install --frozen-lockfile (yarn classic)"
        run_cancellable yarn install --frozen-lockfile
      else
        echo "running yarn install (yarn classic, no lockfile present)"
        run_cancellable yarn install
      fi
    else
      if [ -f "$WORK_DIR/$LOCKFILE_NAME" ]; then
        echo "running yarn install --immutable (yarn berry)"
        run_cancellable yarn install --immutable
      else
        echo "running yarn install (yarn berry, no lockfile present)"
        run_cancellable yarn install
      fi
    fi
    ;;
  *)
    echo "running npm install"
    run_cancellable npm install --include=dev
    ;;
esac

BUILD_EXIT=0
if has_script build; then
  run_cancellable "$PM_RUN_BIN" run build
  BUILD_EXIT=$?
fi
if [ $BUILD_EXIT -eq 0 ] && has_script build:app; then
  run_cancellable "$PM_RUN_BIN" run build:app
  BUILD_EXIT=$?
fi

if [ $BUILD_EXIT -eq 0 ]; then
  # Signal readiness for health checks
  mkdir -p "$WORK_DIR/public"
  echo "OK" > "$WORK_DIR/public/healthz"
  # Make commit info available via static file serving (e.g. Next.js public dir)
  publish_commit_info /usercontent/.commit-info.json "$WORK_DIR"
fi

chown node:node -R /usercontent/

kill $LOADING_PID 2>/dev/null
wait $LOADING_PID 2>/dev/null
trap - EXIT

if [ $BUILD_EXIT -ne 0 ]; then
  echo "Build failed with exit code $BUILD_EXIT"
  OSC_COMMIT_INFO_VISIBILITY="$OSC_COMMIT_INFO_VISIBILITY" exec node /runner/loading-server.js error-page.html failed
fi

# The Docker image's CMD is fixed at build time (default: "npm start"), but
# the package manager is only known once the app's package.json has been
# read at runtime. If a non-npm packageManager was detected, rewrite a
# leading "npm" token in the CMD to the detected binary (e.g. "npm start"
# becomes "pnpm start") so the app actually starts with the manager it
# declared. Any other CMD (e.g. a custom ["node", "server.js"]) is left
# untouched.
RUN_ARGS=("$@")
if [ "$PM_NAME" != "npm" ] && [ "${#RUN_ARGS[@]}" -gt 0 ] && [ "${RUN_ARGS[0]}" = "npm" ]; then
  echo "Rewriting CMD's leading 'npm' to detected package manager '$PM_NAME' (packageManager: $PACKAGE_MANAGER_FIELD)"
  RUN_ARGS[0]="$PM_NAME"
fi

# Start the app as the unprivileged "node" user without a wrapper process that
# would sit between this script and the app: setpriv drops privileges and then
# execs the command. Environment matches what `runuser -u node` provided
# (non-login, no -m): uid/gid/supplementary groups of node, HOME and SHELL from
# the passwd entry, USER and LOGNAME set to node, everything else inherited
# (util-linux login-utils/su-common.c modify_environment()). setsid puts the app
# in its own session and process group, so its processes can be found by group
# id when it is time to signal them.
NODE_PASSWD=$(getent passwd node)
NODE_HOME=$(echo "$NODE_PASSWD" | cut -d: -f6)
NODE_SHELL=$(echo "$NODE_PASSWD" | cut -d: -f7)
env HOME="${NODE_HOME:-/home/node}" SHELL="${NODE_SHELL:-/bin/sh}" USER=node LOGNAME=node \
  setsid setpriv --reuid=node --regid=node --init-groups "${RUN_ARGS[@]}" &
APP_PID=$!
reset_runner_environment

# Create the readiness marker once the app accepts a connection on 8080. The
# loading server is already stopped here, so an accepted connection is the app's.
# The probe uses shell builtins only (bash /dev/tcp). An existing entry at the
# marker path is removed, not written through: rm comes from the startup PATH and
# noclobber makes the create fail if something has reappeared there.
(
  while kill -0 "$APP_PID" 2>/dev/null; do
    if (exec 3<>/dev/tcp/127.0.0.1/8080) 2>/dev/null || (exec 3<>/dev/tcp/localhost/8080) 2>/dev/null; then
      rm -f "$OSC_RUNNER_READY_MARKER"
      set -C
      : > "$OSC_RUNNER_READY_MARKER"
      echo "Application accepts connections on port 8080"
      exit 0
    fi
    sleep 0.5 2>/dev/null || sleep 1
  done
) &
READY_PID=$!

# A trapped signal interrupts `wait` (status > 128) while the app is still
# running; wait again until the process is really gone.
APP_EXIT=0
while true; do
  wait "$APP_PID"
  APP_EXIT=$?
  kill -0 "$APP_PID" 2>/dev/null || break
done

# The app is gone: stop the watcher before removing the marker so it cannot
# recreate it, and never leave it behind for the error page.
kill "$READY_PID" 2>/dev/null
wait "$READY_PID" 2>/dev/null
rm -f "$OSC_RUNNER_READY_MARKER"

if [ "$SHUTDOWN" = "1" ]; then
  # Give leftover members of the app's process group (a server that outlived
  # its package-manager wrapper) the rest of the grace period to finish; the
  # platform SIGKILLs the container when it runs out.
  while [ -n "$(app_group_members "$APP_PID")" ]; do
    sleep 0.2 2>/dev/null || sleep 1
  done
  echo "Application stopped after shutdown signal (exit code $APP_EXIT)"
  exit "$APP_EXIT"
fi

if [ $APP_EXIT -ne 0 ]; then
  echo "Application exited with code $APP_EXIT"
  OSC_COMMIT_INFO_VISIBILITY="$OSC_COMMIT_INFO_VISIBILITY" exec node /runner/loading-server.js error-page.html failed
fi
