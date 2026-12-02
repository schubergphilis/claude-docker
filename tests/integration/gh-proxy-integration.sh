#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Schuberg Philis
#
# gh-proxy-integration.sh — CI-runnable, credential-free integration harness for
# the GitHub auth-proxy sidecar (openspec/changes/gh-auth-proxy-sidecar). Like
# tests/smoke/smoke.sh, this harness drives `run.sh` end-to-end: the entire sidecar lifecycle
# (network, sidecar, CA, Caddyfile, teardown) lives in run.sh, not in a
# standalone docker invocation, so it has to be exercised through the real
# entrypoint. A mock GitHub upstream (the same pinned Caddy image, running as a
# plain-HTTP echo server) stands in for github.com/api.github.com/
# uploads.github.com via run.sh's test-only CLAUDE_DOCKER_GH_UPSTREAM hook, so
# no GitHub credentials are ever needed.
#
# Uses a FAKE token throughout (ghp_fake...); never reads or forwards a real
# host credential.
#
# Assertion → task mapping (see openspec/changes/gh-auth-proxy-sidecar/tasks.md):
#   4.2  placeholder GH_TOKEN, token absent from /proc/1/environ, curl reaches
#        api.github.com with the injected Bearer header (no -k — proves CA
#        trust), gh's Go resolver honours --add-host, git's smart-HTTP request
#        reaches the mock with the injected Basic header.
#   4.3  default policy blocks DELETE /repos/{o}/{r} and /repositories/{id},
#        and one call per kind of lasting grant (403 + policy body, never
#        reaches the mock); benign requests pass; a CLAUDE_DOCKER_GH_POLICY
#        extension is enforced.
#   4.4  sidecar audit log has structured method/path/status entries, never
#        contains the token, and the name run.sh prints matches the running
#        container.
#   4.5  two concurrent sessions get distinct networks/sidecars/CA roots, both
#        work, and teardown leaves no claude-auth-* resources.
#   4.6  --gh-direct forwards the real token with no sidecar; --gh with no
#        discoverable host token starts no sidecar and stays silent; --gh
#        --gh-direct together is rejected; a bad CLAUDE_DOCKER_PROXY_IMAGE
#        fails closed (no agent container, no leftovers).
#   #22  release-asset HEAD probes leave the sidecar with no Authorization
#        header while the GET on the same path keeps the injected Basic one,
#        and UV_SYSTEM_CERTS=1 reaches the agent container.
#   phase 5 (openspec/changes/auth-proxy-glab-api): --glab and --api share one
#        sidecar; placeholders in the agent env, fake credentials absent from
#        /proc/1/environ and the audit log, Bearer on GitLab /api/, Basic on
#        git paths, nothing on web paths, URL-encoded project DELETE blocked
#        before the mock, gateway path prefix kept with the key injected and
#        a stray bearer dropped.
#
# Known deviations / assumptions (see the final report to the orchestrator for
# the full list):
#   - `git ls-remote` against the mock is expected to reach it (proven via
#     mock/sidecar logs) but then fail client-side: the mock is a generic JSON
#     echo, not a git-smart-HTTP server. Task 4.2's wording ("git clone...
#     succeeds") assumes a git-aware mock; this harness deliberately trades
#     that for a much simpler, more robust mock and verifies transport+auth
#     via logs instead. Documented, not silently downgraded.
#   - The CLAUDE_DOCKER_GH_POLICY snippet syntax is inferred (a `@name { }`
#     matcher block + `respond`) — run.sh's own snippet-import mechanics were
#     not available to read against at the time this harness was written.
#   - Caddy REDACTS credential headers (Authorization, Cookie, …) in access
#     logs by default — which is exactly what keeps the sidecar's audit log
#     token-free per spec. The MOCK's Caddyfile deliberately opts back in
#     (`servers { log_credentials }`) so its access log doubles as the
#     evidence trail for header injection on requests we can't inspect the
#     body of (git).
#   - `--gh` with no token is forced deterministically by shadowing any real
#     host `gh` with an always-failing stub prepended to PATH (removing gh's
#     directory instead could also remove docker — on typical CI runners both
#     live in /usr/bin).
#
# `main` runs under `set -euo pipefail`. Several scenarios assert a non-zero
# exit from run.sh, so those exits are captured explicitly (`rc=0; wait "$pid"
# || rc=$?`), and every best-effort docker call carries its own `|| true`.
#
# Without a docker daemon the harness prints SKIP and exits 0. Set
# GH_PROXY_IT_REQUIRE_DOCKER=1 (e.g. in CI) to make that a hard failure.
#
# Sourcing this file only defines functions and constants; nothing runs.

# ---------------------------------------------------------------------------
# Preflight — skip gracefully without docker; fail fast on other missing deps.
# ---------------------------------------------------------------------------

preflight() {
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    if [ "${GH_PROXY_IT_REQUIRE_DOCKER:-}" = "1" ]; then
      echo "FATAL: no working docker daemon, and GH_PROXY_IT_REQUIRE_DOCKER=1 forbids skipping." >&2
      exit 1
    fi
    echo "SKIP: no working docker daemon in this environment — gh-proxy-integration.sh requires docker (not a failure)."
    exit 0
  fi

  if ! command -v script >/dev/null 2>&1; then
    echo "FATAL: 'script' not found (util-linux on Linux; ships with macOS) — required to give run.sh's 'docker run -it' a PTY in a non-interactive shell." >&2
    exit 1
  fi

  # kill_tree walks the process tree with it; without it Ctrl-C would leave
  # run.sh and its docker clients running.
  if ! command -v pgrep >/dev/null 2>&1; then
    echo "FATAL: 'pgrep' not found (procps) — required to stop background sessions on exit." >&2
    exit 1
  fi

  TARGET_IMAGE="${CLAUDE_DOCKER_IMAGE:-claude-code:local}"
  if ! docker image inspect "$TARGET_IMAGE" >/dev/null 2>&1; then
    echo "FATAL: image '$TARGET_IMAGE' not found — build it first (docker build -t claude-code:local .). CI is expected to build it before running this harness." >&2
    exit 1
  fi

  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  RUN_SH="$(cd "$script_dir/../.." && pwd)/run.sh"
  if [ ! -f "$RUN_SH" ]; then
    echo "FATAL: run.sh not found at $RUN_SH" >&2
    exit 1
  fi
}

# Pinned mock image — deliberately the SAME digest-pinned Caddy image the
# sidecar itself uses (see run.sh's PROXY_IMAGE default), reused here as a
# generic plain-HTTP echo server. Not read from CLAUDE_DOCKER_PROXY_IMAGE:
# that env var is reserved below for the 4.6 bad-image scenario, which must
# only affect the SIDECAR run.sh starts, never this harness's own mock.
MOCK_IMAGE="caddy:2.11.4@sha256:844f60b64e4724a5aa8245e019dace0d3f199f7433ce6c57676cb30a920dbad9"

FAKE1="ghp_fakeMainSessionToken0000000000000001"
FAKE_A="ghp_fakeConcurrentSessionTokenA00000001"
FAKE_B="ghp_fakeConcurrentSessionTokenB00000002"
FAKE_DIRECT="ghp_fakeGhDirectToken000000000000000001"
FAKE_GLAB="glpat-fakeGlabProxyToken00000000000001"
FAKE_API="sk-ant-fakeApiProxyKey000000000000000001"
FAKE_REFRESH_OLD="ghu_fakeRefreshOldToken0000000000000001"
FAKE_REFRESH_NEW="ghu_fakeRefreshNewToken0000000000000002"

# ---------------------------------------------------------------------------
# Result bookkeeping
# ---------------------------------------------------------------------------

TOTAL_PASS=0
TOTAL_FAIL=0
TOTAL_SKIP=0

record_pass() { echo "PASS: $1"; TOTAL_PASS=$((TOTAL_PASS + 1)); }
record_fail() { echo "FAIL: $1"; TOTAL_FAIL=$((TOTAL_FAIL + 1)); }
record_skip() { echo "SKIP: $1"; TOTAL_SKIP=$((TOTAL_SKIP + 1)); }

# Folds an in-container assert script's results.txt (PASS:/FAIL:/SKIP: lines)
# into this harness's own counters, prefixed with a session label. A missing
# file is itself a FAIL — the in-container script never ran to completion —
# EXCEPT for the badimage-sentinel scenario, which checks the file's absence
# directly and must never call this helper.
ingest_results_file() {
  local file="$1" label="$2" line
  if [ ! -f "$file" ]; then
    record_fail "$label: results file missing ($file) — in-container assert script did not run to completion"
    return
  fi
  while IFS= read -r line; do
    case "$line" in
      PASS:*) record_pass "$label: ${line#PASS: }" ;;
      FAIL:*) record_fail "$label: ${line#FAIL: }" ;;
      SKIP:*) record_skip "$label: ${line#SKIP: }" ;;
    esac
  done < "$file"
}

# ---------------------------------------------------------------------------
# Scratch dir + cleanup trap
# ---------------------------------------------------------------------------

# Staged under $HOME, NOT $TMPDIR//tmp, for the same reason run.sh stages
# there: macOS docker VMs (Docker Desktop shares /tmp, Colima doesn't; neither
# shares /var/folders) only reliably share $HOME, and this dir is bind-mounted
# into the mock (Caddyfile) — an unshared source path materializes as an empty
# directory inside the VM and the file mount fails with ENOTDIR.
#
# Globals the cleanup trap reads; set here so it sees them even when it fires
# before setup_scratch/start_mock got that far.
SCRATCH=""
MOCK_CID=""
BG_PIDS=()
CLEANUP_DONE=0

# Fails hard instead of leaving SCRATCH empty: every later path is built as
# "$SCRATCH/...", which would otherwise resolve under /.
setup_scratch() {
  local root="$HOME/.cache/claude-docker"
  if ! mkdir -p "$root" || ! SCRATCH=$(mktemp -d "$root/ghtest.XXXXXX"); then
    echo "FATAL: could not create a scratch dir under $root" >&2
    SCRATCH=""
    return 1
  fi
}

# Removes STOPPED claude-auth-* sidecars and unused networks — mirrors run.sh's
# own startup prune (same prefix, same stopped-only rationale). CRITICAL: never
# touches a RUNNING claude-auth-proxy-* container, because that almost certainly
# belongs to a concurrent live `claude-docker --gh` session on this same host
# (e.g. the one you may be running this from) — force-removing it would sever
# that session's GitHub access mid-flight. Network rm is best-effort and fails
# harmlessly on an in-use network (a live session's), so only genuinely orphaned
# networks are removed. Called at pre-flight (so a prior crashed run of THIS
# harness can't confuse discovery) and from the exit trap (backstop only).
sweep_stale_claude_auth() {
  local prefix cid nid
  # claude-gh-* is the name the sidecar had before it served --glab / --api.
  for prefix in claude-auth claude-gh; do
    docker ps -aq --filter "name=^$prefix-proxy-" \
        --filter "status=exited" --filter "status=created" --filter "status=dead" \
        2>/dev/null | while IFS= read -r cid; do
      [ -z "$cid" ] || docker rm -f "$cid" >/dev/null 2>&1 || true
    done || true
    docker network ls -q --filter "name=^$prefix-" 2>/dev/null | while IFS= read -r nid; do
      [ -z "$nid" ] || docker network rm "$nid" >/dev/null 2>&1 || true
    done || true
  done
}

# Signals $1 and all its descendants, children first. Killing the process
# group would miss most of them: timeout(1) moves itself into its own group,
# and script(1) starts a new session for the PTY, so run.sh and the docker
# clients under it never share the background subshell's group.
kill_tree() {
  local pid="$1" child
  for child in $(pgrep -P "$pid" 2>/dev/null); do
    kill_tree "$child"
  done
  kill "$pid" >/dev/null 2>&1 || true
}

# shellcheck disable=SC2329  # invoked indirectly via `trap cleanup EXIT` below
cleanup() {
  local rc=$?
  [ "$CLEANUP_DONE" = "1" ] && return 0
  CLEANUP_DONE=1
  local pid
  # Guarded: macOS /bin/bash is 3.2, where expanding an empty array under
  # set -u is fatal (same convention as run.sh).
  if [ "${#BG_PIDS[@]}" -gt 0 ]; then
    for pid in "${BG_PIDS[@]}"; do
      [ -z "$pid" ] || kill_tree "$pid"
    done
  fi
  wait 2>/dev/null || true
  [ -z "$MOCK_CID" ] || docker rm -f "$MOCK_CID" >/dev/null 2>&1 || true
  sweep_stale_claude_auth
  # Keep the scratch dir (session transcripts, captured sidecar/mock logs,
  # results files) whenever anything failed — it's the only debugging
  # evidence, and several artifacts in it can't be regenerated after the
  # --rm containers are gone. A non-zero exit counts too: under set -e an
  # unexpected error, or Ctrl-C, can end the run before any FAIL is recorded.
  if [ "$TOTAL_FAIL" -gt 0 ] || [ "$rc" -ne 0 ]; then
    [ -z "$SCRATCH" ] || echo "Run failed — keeping scratch dir for debugging: $SCRATCH"
  elif [ -n "$SCRATCH" ]; then
    rm -rf "$SCRATCH" || true
  fi
}

# Baseline: claude-auth-* resources that already exist AFTER the sweep — i.e. a
# concurrent live `claude-docker --gh` session's network/sidecar on this host
# (the sweep leaves running sidecars alone). They legitimately persist for the
# whole run, so teardown assertions must judge "clean" as "nothing NEW beyond
# this baseline", never "nothing at all". Space-padded for whole-word `case`
# membership tests.
BASELINE_NETS=" "
BASELINE_SIDECARS=" "
capture_baseline() {
  echo "Pre-flight: sweeping any stale claude-auth-* resources from a previous run..."
  sweep_stale_claude_auth
  BASELINE_NETS=" $(snapshot_claude_auth_nets)"
  BASELINE_SIDECARS=" $({ docker ps -a --filter 'name=claude-auth-proxy-' --format '{{.Names}}' 2>/dev/null || true; } | tr '\n' ' ')"
  if [ -n "$(printf '%s' "$BASELINE_NETS" | tr -d ' ')" ]; then
    echo "Pre-flight: detected pre-existing claude-auth-* resources (likely a live --gh session) — excluding from teardown checks:$BASELINE_NETS"
  fi
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Runs "$@" under a PTY: run.sh's final step is `docker run -it`, which errors
# ("the input device is not a TTY") without one when stdin/stdout aren't a
# terminal — the normal case for a CI job or a backgrounded shell. Portable
# across script(1) flavors: util-linux takes `-c <command>`, BSD/macOS takes
# the command as trailing argv and never propagates its exit status — so the
# status always travels via a file written by the wrapped shell, and the
# flavor only decides argv shape. A timeout guards against hangs where one
# exists (GNU/BSD `timeout`, coreutils `gtimeout`); its absence (stock macOS
# pre-13) just means no hang guard, not a hard dependency. `-k 10 300` is the
# flag spelling both GNU and BSD timeout accept. SHELL is pinned to bash so
# the inner shell parses the same quoting `printf %q` just produced. The full
# session transcript lands in $1 for later grepping (e.g. the sidecar name
# run.sh prints); the live copy is discarded.
run_wrapped() {
  local logfile="$1"; shift
  local quoted rcfile rc
  rcfile="$SCRATCH/rc.$$.$RANDOM"
  quoted="$(printf '%q ' "$@"); echo \$? > $(printf '%q' "$rcfile")"
  case "$(script --version 2>/dev/null || true)" in
    *util-linux*) set -- script -qec "$quoted" "$logfile" ;;
    *) set -- script -q "$logfile" /bin/bash -c "$quoted" ;;
  esac
  if command -v timeout >/dev/null 2>&1; then
    set -- timeout -k 10 300 "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    set -- gtimeout -k 10 300 "$@"
  fi
  SHELL=/bin/bash "$@" >/dev/null 2>&1 || true
  rc=$(cat "$rcfile" 2>/dev/null) || rc=""
  rm -f "$rcfile"
  # Missing (or garbled) rc file means the wrapped shell never got to write
  # it (timeout kill, script(1) failure) — report it as a timeout-style failure.
  case "$rc" in ''|*[!0-9]*) rc=124 ;; esac
  return "$rc"
}

# True when run.sh's own output in a run_wrapped log contains $2. util-linux
# script(1) writes a "Script started on ... [COMMAND=...]" header (and a
# "Script done" footer) holding the harness's own command line, fake
# credentials included, so those lines are left out.
log_output_has() {
  grep -v -e '^Script started on ' -e '^Script done on ' "$1" 2>/dev/null | grep -qF -- "$2"
}

# sha256 of a file, portable: sha256sum (Linux) vs shasum -a 256 (macOS).
hash_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

wait_for_file() {
  local path="$1" timeout="$2" i=0
  while [ "$i" -lt "$timeout" ]; do
    [ -f "$path" ] && return 0
    i=$((i + 1))
    sleep 1
  done
  return 1
}

wait_for_container_running() {
  local name="$1" timeout="$2" i=0
  while [ "$i" -lt "$timeout" ]; do
    if docker ps --filter "name=^${name}$" --format '{{.Names}}' 2>/dev/null | grep -qx "$name"; then
      return 0
    fi
    i=$((i + 1))
    sleep 1
  done
  return 1
}

# Space-separated list of claude-auth-* resources that exist now but were NOT in
# the pre-existing baseline — i.e. resources this harness created and failed to
# clean up. Empty means clean. A concurrent live session (in the baseline) is
# correctly ignored.
new_claude_auth_leftovers() {
  local n c out=""
  for n in $(docker network ls --filter 'name=claude-auth-' --format '{{.Name}}' 2>/dev/null); do
    case "$BASELINE_NETS" in *" $n "*) ;; *) out="$out net:$n" ;; esac
  done
  for c in $(docker ps -a --filter 'name=claude-auth-proxy-' --format '{{.Names}}' 2>/dev/null); do
    case "$BASELINE_SIDECARS" in *" $c "*) ;; *) out="$out container:$c" ;; esac
  done
  printf '%s' "${out# }"
}

no_new_claude_auth_resources() {
  [ -z "$(new_claude_auth_leftovers)" ]
}

wait_for_absence_claude_auth() {
  local timeout="$1" i=0
  while [ "$i" -lt "$timeout" ]; do
    no_new_claude_auth_resources && return 0
    i=$((i + 1))
    sleep 1
  done
  return 1
}

# Polls `docker network ls` for a claude-auth-* network not already named in
# $2 (space-separated). Session ids are mktemp suffixes chosen by run.sh
# itself and unknowable ahead of time, so discovery is the only option; the
# pre-flight sweep above plus this exclude-list keep concurrent-session
# discovery (phase 2) unambiguous without relying on timing alone.
poll_new_network() {
  local timeout="$1" exclude="$2" i=0 candidates line
  while [ "$i" -lt "$timeout" ]; do
    candidates=$(docker network ls --filter "name=claude-auth-" --format '{{.Name}}' 2>/dev/null) || candidates=""
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      case " $exclude " in
        *" $line "*) continue ;;
      esac
      printf '%s\n' "$line"
      return 0
    done <<<"$candidates"
    i=$((i + 1))
    sleep 1
  done
  return 1
}

# Space-delimited snapshot of the claude-auth-* networks that exist RIGHT NOW.
# Captured immediately before launching a run.sh and fed to poll_new_network as
# the exclude list, so a network stranded by an earlier interrupted run (which
# the pre-flight sweep cannot remove while a wedged sidecar still holds it)
# can never be misidentified as this session's freshly-created network — the
# failure mode that otherwise cascades into wrong-network mock attachment.
snapshot_claude_auth_nets() {
  { docker network ls --filter "name=claude-auth-" --format '{{.Name}}' 2>/dev/null || true; } | tr '\n' ' '
}

# Builds a PATH whose first entry holds an always-failing `gh` stub, for the
# "no discoverable token" 4.6 scenario — run.sh's fallback calls
# `gh auth token` on the HOST, and a stub that exits 1 forces that fallback
# to yield nothing, deterministically, whatever the CI runner has installed.
# Shadowing beats removing gh's directory from PATH: on typical runners gh
# and docker both live in /usr/bin, and hiding that directory would break
# run.sh's runtime discovery instead of testing the no-token path.
make_no_gh_path() {
  local shim_dir="$SCRATCH/no-gh-bin"
  mkdir -p "$shim_dir"
  printf '#!/bin/sh\nexit 1\n' > "$shim_dir/gh"
  chmod +x "$shim_dir/gh"
  printf '%s' "$shim_dir:$PATH"
}

# Generates the in-container assertion script for one session. Parameters are
# baked in as literal shell assignments (NOT forwarded via docker -e): run.sh
# only forwards a fixed allowlist of env vars into the agent container per
# opt-in flag, with no generic passthrough, so a file written into the
# already-bind-mounted workspace is the only channel available to this
# harness for handing parameters to code running inside the container.
gen_assert_script() {
  local out="$1" mode="$2" fake="$3" policy_ext="$4"
  local ws_name results done_marker release_marker sentinel
  ws_name=$(basename "$(dirname "$out")")
  results="/workspaces/${ws_name}/results.txt"
  done_marker="/workspaces/${ws_name}/checks-done"
  release_marker="/workspaces/${ws_name}/release"
  sentinel="/workspaces/${ws_name}/should-not-exist"

  {
    printf '#!/usr/bin/env bash\n'
    printf 'set -uo pipefail\n'
    printf 'MODE=%q\n' "$mode"
    printf 'FAKE_TOKEN=%q\n' "$fake"
    printf 'FAKE_API=%q\n' "$FAKE_API"
    printf 'FAKE_GH=%q\n' "$FAKE1"
    printf 'FAKE_REFRESH_NEW=%q\n' "$FAKE_REFRESH_NEW"
    printf 'POLICY_EXT=%q\n' "$policy_ext"
    printf 'RESULTS=%q\n' "$results"
    printf 'DONE_MARKER=%q\n' "$done_marker"
    printf 'RELEASE_MARKER=%q\n' "$release_marker"
    printf 'SENTINEL=%q\n' "$sentinel"
    cat <<'BODY'
: > "$RESULTS"
pass() { printf 'PASS: %s\n' "$1" >> "$RESULTS"; }
fail() { printf 'FAIL: %s\n' "$1" >> "$RESULTS"; }
skip() { printf 'SKIP: %s\n' "$1" >> "$RESULTS"; }

# Bounded wait for the harness to say it has captured everything it needs
# (sidecar/mock logs, CA roots) before we let the container exit — those are
# only readable while the --rm containers are still alive. The timeout is a
# safety valve in case the harness process itself dies mid-session.
wait_for_release() {
  local i=0
  while [ ! -f "$RELEASE_MARKER" ] && [ "$i" -lt 150 ]; do
    sleep 0.2
    i=$((i + 1))
  done
}

run_main_checks() {
  if [ "${GH_TOKEN:-}" = "claude-docker-proxy" ]; then
    pass "4.2 placeholder GH_TOKEN in agent env (GH_TOKEN=claude-docker-proxy)"
  else
    fail "4.2 placeholder GH_TOKEN: expected 'claude-docker-proxy', got '${GH_TOKEN:-<unset>}'"
  fi

  # PID 1 is this script itself (CLAUDE_DOCKER_TEST_ENTRY is "exec bash
  # <this file>", and the outer `sh -c` execs into it), so /proc/1/environ is
  # our own environment — reading it needs no special privilege.
  if grep -aq -- "$FAKE_TOKEN" /proc/1/environ 2>/dev/null; then
    fail "4.2 fake host token found in /proc/1/environ (token isolation broken)"
  else
    pass "4.2 fake host token absent from /proc/1/environ"
  fi

  local i=0 curl_ok=0 curl_out="" curl_err=""
  while [ "$i" -lt 40 ]; do
    if curl_out=$(curl -sS --max-time 5 https://api.github.com/rate_limit 2>/tmp/gh_curl_err.$$); then
      curl_ok=1
      break
    fi
    curl_err=$(cat /tmp/gh_curl_err.$$ 2>/dev/null)
    i=$((i + 1))
    sleep 1
  done
  rm -f /tmp/gh_curl_err.$$
  if [ "$curl_ok" -eq 1 ]; then
    pass "4.2 curl reached api.github.com through the sidecar without -k (attempt $((i + 1)); TLS verified against the session CA)"
    case "$curl_out" in
      *"Bearer $FAKE_TOKEN"*) pass "4.2 sidecar injected the real Authorization: Bearer <token> header (mock echoed it back)" ;;
      *) fail "4.2 mock response missing the injected Bearer header: $curl_out" ;;
    esac
    case "$curl_out" in
      *'"method":"GET"'*) pass "4.2 mock echo confirms method GET arrived" ;;
      *) fail "4.2 mock echo missing method GET: $curl_out" ;;
    esac
    # The agent image here is a local tag, so the marker's version is "dev".
    case "$curl_out" in
      *'"user_agent":"curl/'*' claude-docker/dev"'*) pass "4.2 sidecar appended the claude-docker marker to the client's User-Agent" ;;
      *) fail "4.2 mock echo missing the claude-docker User-Agent marker: $curl_out" ;;
    esac
  else
    fail "4.2 curl never reached api.github.com within the retry budget: $curl_err"
  fi

  # gh is a Go binary with its own resolver; design.md calls out that this
  # must be asserted explicitly rather than assumed to follow --add-host the
  # same way libc's getaddrinfo (used by curl/git) does.
  if command -v gh >/dev/null 2>&1; then
    local gh_out gh_err
    if gh_out=$(gh api /rate_limit 2>/tmp/gh_gh_err.$$); then
      case "$gh_out" in
        *"Bearer $FAKE_TOKEN"*) pass "4.2 gh (Go resolver) reached api.github.com via --add-host and got the injected Bearer header" ;;
        *) fail "4.2 gh reached api.github.com but the response is missing the injected Bearer header: $gh_out" ;;
      esac
    else
      gh_err=$(cat /tmp/gh_gh_err.$$ 2>/dev/null)
      fail "4.2 gh api /rate_limit failed: $gh_err"
    fi
    rm -f /tmp/gh_gh_err.$$
    if [ "$(gh auth token 2>/dev/null)" = "claude-docker-proxy" ]; then
      pass "4.2 gh auth token returns the placeholder, not the real token"
    else
      fail "4.2 gh auth token did not return the placeholder"
    fi
  else
    skip "4.2 gh not on PATH in this image; cannot assert Go-resolver equivalence for --add-host"
  fi

  # git's smart-HTTP discovery request is expected to reach the mock (proven
  # host-side via mock/sidecar logs — see the harness's own report), but git
  # itself is expected to then fail: the mock is a generic JSON echo, not a
  # git-protocol-aware server, so it can't return a valid smart-HTTP response
  # body. That's intentional; this check doesn't gate on git's own exit code.
  # Nothing is recorded here: the harness checks arrival and the Basic header
  # host-side, from the mock/sidecar logs.
  timeout 15 git ls-remote https://github.com/o/r >/tmp/gh_git_out.$$ 2>/tmp/gh_git_err.$$
  rm -f /tmp/gh_git_out.$$ /tmp/gh_git_err.$$

  if curl -sS --max-time 10 -o /dev/null -w '%{http_code}' https://api.github.com/repos/o/r 2>/dev/null | grep -q '^200$'; then
    pass "4.3 benign GET /repos/o/r passes (200)"
  else
    fail "4.3 benign GET /repos/o/r did not return 200"
  fi

  local delete_code
  delete_code=$(curl -sS --max-time 10 -o /tmp/gh_delete_body.$$ -w '%{http_code}' -X DELETE https://api.github.com/repos/o/r 2>/dev/null)
  if [ "$delete_code" = "403" ] && grep -q "claude-docker gh-proxy policy" /tmp/gh_delete_body.$$; then
    pass "4.3 default policy blocks DELETE /repos/o/r (403, policy body present)"
  else
    fail "4.3 default policy did not block DELETE /repos/o/r as expected (code=$delete_code body=$(cat /tmp/gh_delete_body.$$ 2>/dev/null))"
  fi
  rm -f /tmp/gh_delete_body.$$

  delete_code=$(curl -sS --max-time 10 -o /tmp/gh_delete_body.$$ -w '%{http_code}' -X DELETE https://api.github.com/repositories/123 2>/dev/null)
  if [ "$delete_code" = "403" ] && grep -q "claude-docker gh-proxy policy" /tmp/gh_delete_body.$$; then
    pass "4.3 default policy blocks DELETE /repositories/123 (403, policy body present)"
  else
    fail "4.3 default policy did not block DELETE /repositories/123 as expected (code=$delete_code body=$(cat /tmp/gh_delete_body.$$ 2>/dev/null))"
  fi
  rm -f /tmp/gh_delete_body.$$

  # One call per kind of lasting grant; tests/test_auth_proxy_caddyfile.py
  # covers the full list against the same staged config.
  local grant method gpath grant_code
  for grant in "POST /user/keys" "PUT /repos/o/r/collaborators/eve" "PUT /orgs/acme/teams/devs/repos/o/r" \
               "PATCH /repos/o/r"; do
    method="${grant%% *}" gpath="${grant#* }"
    grant_code=$(curl -sS --max-time 10 -o /tmp/gh_delete_body.$$ -w '%{http_code}' -X "$method" "https://api.github.com$gpath" 2>/dev/null)
    if [ "$grant_code" = "403" ] && grep -q "claude-docker gh-proxy policy" /tmp/gh_delete_body.$$; then
      pass "4.3 default policy blocks $grant (403, policy body present)"
    else
      fail "4.3 default policy did not block $grant as expected (code=$grant_code body=$(cat /tmp/gh_delete_body.$$ 2>/dev/null))"
    fi
    rm -f /tmp/gh_delete_body.$$
  done

  if [ "$POLICY_EXT" = "1" ]; then
    local refs_code
    refs_code=$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' -X DELETE https://api.github.com/repos/o/r/git/refs/heads/foo 2>/dev/null)
    if [ "$refs_code" = "403" ]; then
      pass "4.3 CLAUDE_DOCKER_GH_POLICY extension blocks DELETE .../git/refs/heads/foo (403)"
    else
      fail "4.3 CLAUDE_DOCKER_GH_POLICY extension did not block DELETE .../git/refs/heads/foo (code=$refs_code)"
    fi
  fi

  # --- issue #22: release-asset HEAD probes must leave the sidecar anonymous ---
  # Real GitHub routes a release-asset HEAD that carries ANY Authorization
  # header to a legacy objects.githubusercontent.com pre-signed URL that then
  # 401s, which is what breaks uv (it probes with HEAD before GET). That routing
  # is GitHub-side and cannot be reproduced against a mock, so what the harness
  # asserts here is the sidecar's half of the contract — which credential each
  # method carries — plus the env var that lets uv trust the session CA at all.
  # The HEAD is asserted host-side from the mock's access log: a HEAD response
  # carries no body, so the echo cannot report its own headers.
  if [ "${UV_SYSTEM_CERTS:-}" = "1" ]; then
    pass "#22 UV_SYSTEM_CERTS=1 present in the agent env (uv reads the OS trust store)"
  else
    fail "#22 UV_SYSTEM_CERTS: expected '1', got '${UV_SYSTEM_CERTS:-<unset>}' — uv would fail TLS against the intercepted hostnames"
  fi

  local asset_url="https://github.com/o/r/releases/download/v1.0.0/pkg-1.0.0-py3-none-any.whl"
  curl -sS --max-time 10 -I -o /dev/null "$asset_url" 2>/dev/null
  local asset_get
  asset_get=$(curl -sS --max-time 10 "$asset_url" 2>/dev/null)
  case "$asset_get" in
    *'"authorization":"Basic '*) pass "#22 GET on a release-asset path still carries the injected Basic credential" ;;
    *) fail "#22 GET on a release-asset path lost its injected credential: $asset_get" ;;
  esac
}

run_concurrent_check() {
  local i=0 curl_ok=0 curl_out=""
  while [ "$i" -lt 40 ]; do
    if curl_out=$(curl -sS --max-time 5 https://api.github.com/rate_limit 2>/dev/null); then
      curl_ok=1
      break
    fi
    i=$((i + 1))
    sleep 1
  done
  if [ "$curl_ok" -eq 1 ]; then
    case "$curl_out" in
      *"Bearer $FAKE_TOKEN"*) pass "4.5 session reached api.github.com via its own sidecar with its own token copy" ;;
      *) fail "4.5 session reached api.github.com but with the wrong/missing token: $curl_out" ;;
    esac
  else
    fail "4.5 session never reached api.github.com via its sidecar within the retry budget"
  fi
}

# --glab + --api through one sidecar. The GitLab host is gitlab.example.test
# (redirected to the sidecar by --add-host, upstream repointed at the mock via
# CLAUDE_DOCKER_GLAB_UPSTREAM); the model endpoint is the mock at /gw.
run_glabapi_checks() {
  [ "${GITLAB_TOKEN:-}" = "claude-docker-proxy" ] \
    && pass "glab: placeholder GITLAB_TOKEN in agent env" \
    || fail "glab: GITLAB_TOKEN expected 'claude-docker-proxy', got '${GITLAB_TOKEN:-<unset>}'"
  [ "${GH_TOKEN:-}" = "claude-docker-proxy" ] \
    && pass "gh: placeholder GH_TOKEN in agent env" \
    || fail "gh: GH_TOKEN expected 'claude-docker-proxy', got '${GH_TOKEN:-<unset>}'"
  [ "${ANTHROPIC_API_KEY:-}" = "claude-docker-proxy" ] \
    && pass "api: placeholder ANTHROPIC_API_KEY in agent env" \
    || fail "api: ANTHROPIC_API_KEY expected 'claude-docker-proxy', got '${ANTHROPIC_API_KEY:-<unset>}'"
  [ "${ANTHROPIC_BASE_URL:-}" = "http://claude-docker-api-proxy:8080" ] \
    && pass "api: ANTHROPIC_BASE_URL points at the sidecar" \
    || fail "api: ANTHROPIC_BASE_URL is '${ANTHROPIC_BASE_URL:-<unset>}'"
  if grep -aq -e "$FAKE_TOKEN" -e "$FAKE_API" -e "$FAKE_GH" /proc/1/environ 2>/dev/null; then
    fail "gh/glab/api: a fake host credential is in /proc/1/environ"
  else
    pass "gh/glab/api: no fake host credential is in /proc/1/environ"
  fi

  local i=0 out=""
  while [ "$i" -lt 40 ]; do
    out=$(curl -sS --max-time 5 -H 'PRIVATE-TOKEN: claude-docker-proxy' https://gitlab.example.test/api/v4/user 2>/dev/null) && break
    out=""; i=$((i + 1)); sleep 1
  done
  case "$out" in
    *"\"authorization\":\"Bearer $FAKE_TOKEN\""*'"private_token":""'*) pass "glab: /api/ got the injected Bearer header and no PRIVATE-TOKEN (TLS verified, no -k)" ;;
    *) fail "glab: unexpected echo for /api/v4/user: ${out:-<no response>}" ;;
  esac
  if command -v glab >/dev/null 2>&1; then
    out=$(GLAB_CHECK_UPDATE=false glab api /user 2>&1)
    case "$out" in
      *"Bearer $FAKE_TOKEN"*) pass "glab: the glab CLI reached the sidecar and got the injected header" ;;
      *) fail "glab: glab api /user: $out" ;;
    esac
  else
    skip "glab: glab not on PATH in this image"
  fi
  # The GitLab loop above waited for the mock, so gh can go straight through.
  out=$(curl -sS --max-time 10 https://api.github.com/user 2>/dev/null)
  case "$out" in
    *"\"authorization\":\"Bearer $FAKE_GH\""*) pass "gh: api.github.com got the injected Bearer header from the same sidecar" ;;
    *) fail "gh: unexpected echo for api.github.com/user: ${out:-<no response>}" ;;
  esac
  out=$(curl -sS --max-time 10 'https://gitlab.example.test/g/p.git/info/refs?service=git-upload-pack' 2>/dev/null)
  case "$out" in
    *'"authorization":"Basic '*) pass "glab: git smart-HTTP path got the injected Basic header" ;;
    *) fail "glab: git path echo: $out" ;;
  esac
  out=$(curl -sS --max-time 10 -H 'Authorization: Bearer stray' https://gitlab.example.test/g/p/-/tree/main 2>/dev/null)
  case "$out" in
    *'"authorization":""'*) pass "glab: web path carries no credential" ;;
    *) fail "glab: web path echo: $out" ;;
  esac
  out=$(curl -sS --max-time 10 -X POST -H 'Authorization: Basic Y2xpZW50' 'https://gitlab.example.test/g/p.git/info/lfs/objects/batch' 2>/dev/null)
  case "$out" in
    *'"authorization":""'*) pass "glab: LFS batch path carries no credential" ;;
    *) fail "glab: LFS batch echo: $out" ;;
  esac
  local code body
  # A plain mktemp: this runs inside the agent container, where the host's
  # $SCRATCH does not exist, and the container is discarded afterwards.
  body=$(mktemp)
  code=$(curl -sS --max-time 10 -o "$body" -w '%{http_code}' -X DELETE 'https://gitlab.example.test/api/v4/projects/g%2Fp' 2>/dev/null)
  if [ "$code" = 403 ] && grep -q "claude-docker glab-proxy policy" "$body"; then
    pass "glab: default policy blocks DELETE /api/v4/projects/g%2Fp"
  else
    fail "glab: DELETE /api/v4/projects/g%2Fp got $code"
  fi
  code=$(curl -sS --max-time 10 -o "$body" -w '%{http_code}' -X POST 'https://gitlab.example.test/api/v4/personal_access_tokens/self/rotate' 2>/dev/null)
  if [ "$code" = 403 ] && grep -q "claude-docker glab-proxy policy" "$body"; then
    pass "glab: default policy blocks POST /api/v4/personal_access_tokens/self/rotate"
  else
    fail "glab: POST /api/v4/personal_access_tokens/self/rotate got $code"
  fi
  rm -f "$body"

  out=$(curl -sS --max-time 10 -X POST -H 'x-api-key: claude-docker-proxy' -H 'Authorization: Bearer oauth-from-volume' \
    -d '{}' http://claude-docker-api-proxy:8080/v1/messages 2>/dev/null)
  case "$out" in
    *'"path":"/gw/v1/messages"'*'"authorization":""'*"\"x_api_key\":\"$FAKE_API\""*) pass "api: prefix kept, key injected, stray bearer dropped" ;;
    *) fail "api: unexpected echo for /v1/messages: ${out:-<no response>}" ;;
  esac
}

# Phase 7: the same container sees the old token, then, after the harness has
# run `claude-docker --gh-refresh acme` on the host, the new one.
gh_bearer_now() {
  local i=0 out=""
  while [ "$i" -lt 40 ]; do
    out=$(curl -sS --max-time 5 https://api.github.com/user 2>/dev/null) && break
    i=$((i + 1)); sleep 1
  done
  printf '%s' "$out"
}
run_refresh_checks() {
  local out i=0
  out=$(gh_bearer_now)
  case "$out" in
    *"\"authorization\":\"Bearer $FAKE_TOKEN\""*) pass "refresh: before, the sidecar injects the token the session started with" ;;
    *) fail "refresh: before, unexpected echo: ${out:-<no response>}" ;;
  esac
  touch "${DONE_MARKER%/*}/before-done"
  while [ ! -f "${DONE_MARKER%/*}/refreshed" ] && [ "$i" -lt 300 ]; do
    sleep 0.2; i=$((i + 1))
  done
  out=$(gh_bearer_now)
  case "$out" in
    *"\"authorization\":\"Bearer $FAKE_REFRESH_NEW\""*) pass "refresh: after --gh-refresh, the same session sends the new token" ;;
    *) fail "refresh: after --gh-refresh, unexpected echo: ${out:-<no response>}" ;;
  esac
}

case "$MODE" in
  refresh)
    run_refresh_checks
    touch "$DONE_MARKER"
    wait_for_release
    ;;
  glabapi)
    run_glabapi_checks
    touch "$DONE_MARKER"
    wait_for_release
    ;;
  main)
    run_main_checks
    touch "$DONE_MARKER"
    wait_for_release
    ;;
  concurrent)
    run_concurrent_check
    touch "$DONE_MARKER"
    wait_for_release
    ;;
  direct)
    if [ "${GH_TOKEN:-}" = "$FAKE_TOKEN" ]; then
      pass "4.6 --gh-direct forwarded the real (fake) token into the agent container"
    else
      fail "4.6 --gh-direct: GH_TOKEN mismatch, got '${GH_TOKEN:-<unset>}' want '$FAKE_TOKEN'"
    fi
    ;;
  notoken)
    if [ -z "${GH_TOKEN:-}" ]; then
      pass "4.6 --gh with no host token: GH_TOKEN is unset/empty in the agent container"
    else
      fail "4.6 --gh with no host token: GH_TOKEN unexpectedly set to '${GH_TOKEN}'"
    fi
    ;;
  glab-notoken)
    if [ -z "${GITLAB_TOKEN:-}" ]; then
      pass "2.7 --glab with no token: GITLAB_TOKEN is unset/empty in the agent container"
    else
      fail "2.7 --glab with no token: GITLAB_TOKEN unexpectedly set to '${GITLAB_TOKEN}'"
    fi
    if grep -q 'gitlab.example.test' /etc/hosts 2>/dev/null; then
      fail "2.7 --glab with no token: /etc/hosts redirects gitlab.example.test (expected normal resolution)"
    else
      pass "2.7 --glab with no token: gitlab.example.test is not redirected in /etc/hosts"
    fi
    ;;
  badimage-sentinel)
    # Should never run: if the sidecar fails to start, run.sh must never wire
    # up (let alone start) the agent container. Its existence on the host
    # afterward is itself the FAIL signal the harness checks for.
    touch "$SENTINEL"
    fail "4.6 agent container ran despite the sidecar image being unresolvable (should never have started)"
    ;;
esac
echo "RESULT: assert script finished" >> "$RESULTS"
BODY
  } > "$out"
  chmod +x "$out"
}

# ---------------------------------------------------------------------------
# Mock GitHub upstream — a plain-HTTP echo server on the pinned Caddy image.
# Responds 200 to everything with a JSON body carrying the method, path,
# query, and the Authorization header it received, and logs every request
# (headers included — deliberately, unlike the sidecar's own audit log, which
# must NOT log headers) as JSON to stdout for host-side `docker logs` grepping.
# ---------------------------------------------------------------------------

start_mock() {
  local name caddyfile
  name="ghtest-mock-$$-$(date +%s 2>/dev/null || echo 0)"
  caddyfile="$SCRATCH/mock-Caddyfile"
  cat > "$caddyfile" <<'CADDYFILE'
{
	auto_https off
	servers {
		log_credentials
	}
}

:8080 {
	log {
		output stdout
		format json
	}

	respond "{\"method\":\"{http.request.method}\",\"host\":\"{http.request.host}\",\"path\":\"{http.request.uri.path}\",\"query\":\"{http.request.uri.query}\",\"authorization\":\"{http.request.header.Authorization}\",\"private_token\":\"{http.request.header.PRIVATE-TOKEN}\",\"x_api_key\":\"{http.request.header.X-Api-Key}\",\"user_agent\":\"{http.request.header.User-Agent}\"}" 200
}
CADDYFILE

  echo "Starting mock GitHub upstream ($name, image $MOCK_IMAGE)..."
  MOCK_CID=$(docker run -d --name "$name" \
    -v "$caddyfile:/etc/caddy/Caddyfile:ro" \
    "$MOCK_IMAGE" caddy run --config /etc/caddy/Caddyfile --adapter caddyfile 2>"$SCRATCH/mock-start-err.log") || {
    MOCK_CID=""
    echo "FATAL: could not start the mock GitHub upstream container ($MOCK_IMAGE)" >&2
    cat "$SCRATCH/mock-start-err.log" >&2 2>/dev/null || true
    return 1
  }
  sleep 2
  if [ -z "$(docker ps --filter "id=$MOCK_CID" --filter status=running -q 2>/dev/null)" ]; then
    echo "FATAL: mock GitHub upstream container exited immediately; logs:" >&2
    docker logs "$MOCK_CID" >&2 2>&1 || true
    return 1
  fi
}

# Records PASS when $1 (an exit status) is 0, FAIL otherwise.
record_rc_zero() {
  if [ "$1" -eq 0 ]; then record_pass "$2 exited 0"; else record_fail "$2 exited $1${3:+ (see $3)}"; fi
}

# ===========================================================================
# Phase 1 (tasks 4.2, 4.3, 4.4): one proxied session, functional + policy +
# audit-log checks combined so it only pays for one sidecar/CA/network setup.
# ===========================================================================
phase1_main_session() {
  echo
  echo "=== Phase 1: main proxied session (4.2 token isolation/injection, 4.3 policy, 4.4 audit log) ==="

  local ws="$SCRATCH/ghtest-main" log="$SCRATCH/run1.log" policy_file="$SCRATCH/gh-policy-snippet.Caddyfile"
  local pre net sidecar="" pid rc=0 lines asset_uri
  mkdir -p "$ws"
  gen_assert_script "$ws/assert.sh" main "$FAKE1" "1"

  cat > "$policy_file" <<'POLICY'
@claude_docker_test_policy_ext {
	method DELETE
	path_regexp ^/repos/[^/]+/[^/]+/git/refs/.*
}
respond @claude_docker_test_policy_ext "claude-docker gh-proxy policy (test extension): destructive ref deletion blocked" 403
POLICY

  pre=$(snapshot_claude_auth_nets)
  run_wrapped "$log" env \
    GH_TOKEN="$FAKE1" \
    CLAUDE_DOCKER_RUNTIME=docker \
    CLAUDE_DOCKER_IMAGE="$TARGET_IMAGE" \
    CLAUDE_DOCKER_GH_UPSTREAM="http://ghmock:8080" \
    CLAUDE_DOCKER_GH_POLICY="$policy_file" \
    CLAUDE_DOCKER_TEST_ENTRY="exec bash /workspaces/ghtest-main/assert.sh" \
    bash "$RUN_SH" --gh "$ws" &
  pid=$!
  BG_PIDS+=("$pid")

  net=$(poll_new_network 30 "$pre") || net=""
  if [ -n "$net" ]; then
    record_pass "setup: session network '$net' appeared (task 2.1 naming: claude-auth-<id>)"
    if docker network connect --alias ghmock "$net" "$MOCK_CID" 2>/dev/null; then
      record_pass "setup: mock attached to $net as alias 'ghmock'"
    else
      record_fail "setup: could not attach mock to $net"
    fi
    sidecar="claude-auth-proxy-${net#claude-auth-}"
    if wait_for_container_running "$sidecar" 15; then
      record_pass "4.4 sidecar '$sidecar' is running (task 2.1 naming: claude-auth-proxy-<id>)"
    else
      record_fail "4.4 derived sidecar name '$sidecar' never appeared as a running container"
      sidecar=""
    fi

    if wait_for_file "$ws/checks-done" 90; then
      record_pass "setup: in-container assert script for the main session reached checks-done"
    else
      record_fail "setup: in-container assert script for the main session never reached checks-done (timeout)"
    fi

    # Snapshot logs BEFORE releasing: both containers run --rm and vanish (taking
    # `docker logs` with them) the moment run.sh's own EXIT trap fires.
    if [ -n "$sidecar" ]; then
      docker logs "$sidecar" >"$SCRATCH/sidecar1.log" 2>&1 || true
    fi
    docker logs "$MOCK_CID" >"$SCRATCH/mock-phase1.log" 2>&1 || true

    docker network disconnect "$net" "$MOCK_CID" >/dev/null 2>&1 || true
    touch "$ws/release" || true
  else
    record_fail "setup: session network never appeared within 30s — cannot run phase 1 checks"
  fi

  wait "$pid" || rc=$?
  record_rc_zero "$rc" "setup: main session's run.sh" "$log"

  # Transcript greps only AFTER the session exits: macOS/BSD script(1) buffers
  # the typescript and flushes on exit, so a mid-session grep reads an empty
  # file even though run.sh already printed the line.
  if [ -n "$sidecar" ] && grep -qF "$sidecar" "$log" 2>/dev/null; then
    record_pass "4.4 run.sh printed the sidecar name '$sidecar' before the agent session began"
  else
    record_fail "4.4 run.sh's output never mentioned the sidecar name (see $log)"
  fi

  ingest_results_file "$ws/results.txt" "main-session"

  local sidecar_log="$SCRATCH/sidecar1.log" mock_log="$SCRATCH/mock-phase1.log"
  if [ -f "$sidecar_log" ]; then
    if grep -q '"status":200' "$sidecar_log"; then
      record_pass "4.4 sidecar audit log contains a structured entry with status 200"
    else
      record_fail "4.4 sidecar audit log missing an expected status-200 entry"
    fi
    lines=$(grep -F '"uri":"/repos/o/r"' "$sidecar_log" 2>/dev/null || true)
    if printf '%s\n' "$lines" | grep -qF '"method":"DELETE"'; then
      record_pass "4.3/4.4 sidecar audit log recorded the blocked DELETE /repos/o/r"
    else
      record_fail "4.3/4.4 sidecar audit log missing the blocked DELETE /repos/o/r entry"
    fi
    if grep -F "$FAKE1" "$sidecar_log" >/dev/null 2>&1; then
      record_fail "4.4 sidecar audit log leaks the fake host token"
    else
      record_pass "4.4 sidecar audit log never contains the fake host token"
    fi
  else
    record_fail "4.4 sidecar audit log was never captured (sidecar unresolved or session never started)"
  fi

  if [ ! -f "$mock_log" ]; then
    record_fail "4.2/4.3 mock upstream log for phase 1 was never captured"
    return 0
  fi
  lines=$(grep -F '"uri":"/repos/o/r"' "$mock_log" 2>/dev/null || true)
  if printf '%s\n' "$lines" | grep -qF '"method":"DELETE"'; then
    record_fail "4.3 default-policy DELETE /repos/o/r reached the mock upstream (should have been blocked at the sidecar)"
  else
    record_pass "4.3 default-policy DELETE /repos/o/r never reached the mock upstream"
  fi
  if printf '%s\n' "$lines" | grep -qF '"method":"GET"'; then
    record_pass "4.3 benign GET /repos/o/r arrived at the mock upstream"
  else
    record_fail "4.3 benign GET /repos/o/r never arrived at the mock upstream"
  fi
  if grep -qF '"uri":"/repositories/123"' "$mock_log"; then
    record_fail "4.3 default-policy DELETE /repositories/123 reached the mock upstream (should have been blocked at the sidecar)"
  else
    record_pass "4.3 default-policy DELETE /repositories/123 never reached the mock upstream"
  fi
  lines=$(grep -F '"uri":"/repos/o/r/git/refs/heads/foo"' "$mock_log" 2>/dev/null || true)
  if [ -n "$lines" ]; then
    record_fail "4.3 CLAUDE_DOCKER_GH_POLICY-extended DELETE .../git/refs/heads/foo reached the mock upstream"
  else
    record_pass "4.3 CLAUDE_DOCKER_GH_POLICY-extended DELETE .../git/refs/heads/foo never reached the mock upstream"
  fi
  lines=$(grep -F '/o/r/info/refs' "$mock_log" 2>/dev/null || true)
  if [ -n "$lines" ] && printf '%s\n' "$lines" | grep -qF '"Authorization":["Basic'; then
    record_pass "4.2 git ls-remote's smart-HTTP discovery request reached the mock with a Basic Authorization header"
  else
    record_fail "4.2 could not confirm git's request + Basic header arrived at the mock (see $mock_log)"
  fi

  # Issue #22, the two halves that matter for regressions: the HEAD must arrive
  # with NO Authorization header (otherwise GitHub's dead-legacy-URL routing
  # comes back), and the GET on the very same path must still arrive WITH the
  # injected Basic header (otherwise the exclusion has leaked past HEAD and
  # widened into traffic that works today). Caddy omits the key entirely when
  # the header is absent, so its presence/absence is a reliable signal.
  asset_uri='"uri":"/o/r/releases/download/v1.0.0/pkg-1.0.0-py3-none-any.whl"'
  lines=$(grep -F "$asset_uri" "$mock_log" 2>/dev/null | grep -F '"method":"HEAD"' || true)
  if [ -z "$lines" ]; then
    record_fail "#22 the release-asset HEAD never reached the mock upstream (see $mock_log)"
  elif printf '%s\n' "$lines" | grep -qF '"Authorization"'; then
    record_fail "#22 the release-asset HEAD still carried an Authorization header upstream — GitHub would route it to the 401ing objects.githubusercontent.com URL"
  else
    record_pass "#22 the release-asset HEAD reached the upstream with no Authorization header"
  fi
  lines=$(grep -F "$asset_uri" "$mock_log" 2>/dev/null | grep -F '"method":"GET"' || true)
  if printf '%s\n' "$lines" | grep -qF '"Authorization":["Basic'; then
    record_pass "#22 the release-asset GET still reached the upstream with the injected Basic header (exclusion did not widen past HEAD)"
  else
    record_fail "#22 the release-asset GET lost its injected Basic header (see $mock_log)"
  fi
}

# Starts one concurrent-phase session in the background: $1 workspace name,
# $2 fake token. Sets PID and NET (empty when the network never appeared).
start_concurrent_session() {
  local ws_name="$1" fake="$2" pre
  pre=$(snapshot_claude_auth_nets)
  run_wrapped "$SCRATCH/run-$ws_name.log" env \
    GH_TOKEN="$fake" \
    CLAUDE_DOCKER_RUNTIME=docker \
    CLAUDE_DOCKER_IMAGE="$TARGET_IMAGE" \
    CLAUDE_DOCKER_GH_UPSTREAM="http://ghmock:8080" \
    CLAUDE_DOCKER_TEST_ENTRY="exec bash /workspaces/$ws_name/assert.sh" \
    bash "$RUN_SH" --gh "$SCRATCH/$ws_name" &
  PID=$!
  BG_PIDS+=("$PID")
  NET=$(poll_new_network 30 "$pre") || NET=""
}

# ===========================================================================
# Phase 2 (task 4.5): two concurrent sessions — isolation + CA difference +
# teardown, with no leftovers once both exit.
# ===========================================================================
phase2_concurrent() {
  echo
  echo "=== Phase 2: two concurrent sessions (4.5 isolation, distinct CAs, clean teardown) ==="

  local ws_a="$SCRATCH/ghtest-concA" ws_b="$SCRATCH/ghtest-concB"
  local PID NET pid_a pid_b net_a net_b sidecar_a="" sidecar_b="" ok_a=0 ok_b=0 rc_a=0 rc_b=0 hash_a hash_b
  mkdir -p "$ws_a" "$ws_b"
  gen_assert_script "$ws_a/assert.sh" concurrent "$FAKE_A" ""
  gen_assert_script "$ws_b/assert.sh" concurrent "$FAKE_B" ""

  start_concurrent_session ghtest-concA "$FAKE_A"
  pid_a=$PID net_a=$NET
  if [ -n "$net_a" ]; then
    record_pass "4.5 session A got its own network '$net_a'"
    docker network connect --alias ghmock "$net_a" "$MOCK_CID" 2>/dev/null \
      || record_fail "4.5 could not attach mock to session A's network"
  else
    record_fail "4.5 session A's network never appeared within 30s"
  fi

  # B's snapshot is taken after A's network appeared, so B's discovery
  # excludes both leftovers and session A's network.
  start_concurrent_session ghtest-concB "$FAKE_B"
  pid_b=$PID net_b=$NET
  if [ -n "$net_b" ] && [ "$net_b" != "$net_a" ]; then
    record_pass "4.5 session B got its own, distinct network '$net_b'"
    docker network connect --alias ghmock "$net_b" "$MOCK_CID" 2>/dev/null \
      || record_fail "4.5 could not attach mock to session B's network"
  else
    record_fail "4.5 session B's network never appeared, or collided with session A's ('$net_a' vs '$net_b')"
  fi

  if [ -n "$net_a" ]; then
    sidecar_a="claude-auth-proxy-${net_a#claude-auth-}"
    if wait_for_file "$ws_a/checks-done" 90; then ok_a=1; fi
  fi
  if [ -n "$net_b" ]; then
    sidecar_b="claude-auth-proxy-${net_b#claude-auth-}"
    if wait_for_file "$ws_b/checks-done" 90; then ok_b=1; fi
  fi

  if [ "$ok_a" -eq 1 ] && [ "$ok_b" -eq 1 ]; then
    if wait_for_container_running "$sidecar_a" 5 && wait_for_container_running "$sidecar_b" 5; then
      record_pass "4.5 both sidecars ('$sidecar_a', '$sidecar_b') are running at the same time"
    else
      record_fail "4.5 could not confirm both sidecars were simultaneously running"
    fi
    # CA roots must differ — extract while both sidecars are still alive: --rm
    # destroys the container (and its filesystem) the instant its session tears
    # down, so this has to happen inside the release-handshake window.
    if docker cp "${sidecar_a}:/data/caddy/pki/authorities/local/root.crt" "$SCRATCH/root2a.crt" 2>/dev/null \
      && docker cp "${sidecar_b}:/data/caddy/pki/authorities/local/root.crt" "$SCRATCH/root2b.crt" 2>/dev/null; then
      hash_a=$(hash_file "$SCRATCH/root2a.crt") || hash_a=""
      hash_b=$(hash_file "$SCRATCH/root2b.crt") || hash_b=""
      if [ -n "$hash_a" ] && [ "$hash_a" != "$hash_b" ]; then
        record_pass "4.5 the two sessions' root CAs differ ($hash_a vs $hash_b)"
      else
        record_fail "4.5 the two sessions' root CAs are identical or unreadable (a=$hash_a b=$hash_b)"
      fi
    else
      record_fail "4.5 could not extract root.crt from one or both sidecars via docker cp"
    fi
  else
    record_fail "4.5 one or both concurrent sessions never reached checks-done (session-A-ok=$ok_a session-B-ok=$ok_b)"
  fi

  if [ -n "$net_a" ]; then docker network disconnect "$net_a" "$MOCK_CID" >/dev/null 2>&1 || true; fi
  if [ -n "$net_b" ]; then docker network disconnect "$net_b" "$MOCK_CID" >/dev/null 2>&1 || true; fi
  touch "$ws_a/release" "$ws_b/release" 2>/dev/null || true

  wait "$pid_a" || rc_a=$?
  wait "$pid_b" || rc_b=$?
  record_rc_zero "$rc_a" "4.5 session A's run.sh"
  record_rc_zero "$rc_b" "4.5 session B's run.sh"

  ingest_results_file "$ws_a/results.txt" "concurrent-A"
  ingest_results_file "$ws_b/results.txt" "concurrent-B"

  if wait_for_absence_claude_auth 20; then
    record_pass "4.5 teardown: no claude-auth-* containers or networks remain after both sessions exit"
  else
    record_fail "4.5 teardown: harness-created claude-auth-* leftovers remain (baseline/live-session resources excluded): [$(new_claude_auth_leftovers)]"
  fi
}

# Runs run_wrapped in the background, so the cleanup trap can still reach it
# on Ctrl-C, and waits for it. Sets RC to its exit status; never fails. Not a
# `$(...)`: BG_PIDS must be appended in this shell, where cleanup reads it.
run_wrapped_wait() {
  local pid
  run_wrapped "$@" &
  pid=$!
  BG_PIDS+=("$pid")
  RC=0
  wait "$pid" || RC=$?
}

# ===========================================================================
# Phase 3 (task 4.6): --gh-direct, no-token silence, flag conflict, bad image.
# Run only after phase 1/2 have fully torn down, so "no claude-auth-* resources"
# checks below aren't confused by an unrelated leftover from an earlier phase.
# ===========================================================================
phase3_flags() {
  echo
  echo "=== Phase 3: --gh-direct / no-token / conflicting flags / bad sidecar image (4.6) ==="

  local ws log safe_path RC

  # 4.6.a: --gh-direct forwards the real (fake) token, no sidecar at all.
  ws="$SCRATCH/ghtest-direct" log="$SCRATCH/run3d.log"
  mkdir -p "$ws"
  gen_assert_script "$ws/assert.sh" direct "$FAKE_DIRECT" ""
  run_wrapped_wait "$log" env \
    GH_TOKEN="$FAKE_DIRECT" \
    CLAUDE_DOCKER_RUNTIME=docker \
    CLAUDE_DOCKER_IMAGE="$TARGET_IMAGE" \
    CLAUDE_DOCKER_TEST_ENTRY="exec bash /workspaces/ghtest-direct/assert.sh" \
    bash "$RUN_SH" --gh-direct "$ws"
  record_rc_zero "$RC" "4.6 --gh-direct session"
  ingest_results_file "$ws/results.txt" "gh-direct"
  if no_new_claude_auth_resources; then
    record_pass "4.6 --gh-direct started no claude-auth-* sidecar or network"
  else
    record_fail "4.6 --gh-direct unexpectedly left claude-auth-* resources behind"
  fi

  # 4.6.b: --gh with no discoverable host token — silent, no sidecar.
  ws="$SCRATCH/ghtest-notoken" log="$SCRATCH/run3n.log"
  mkdir -p "$ws"
  gen_assert_script "$ws/assert.sh" notoken "" ""
  safe_path=$(make_no_gh_path)
  run_wrapped_wait "$log" env -u GH_TOKEN -u GITHUB_TOKEN PATH="$safe_path" \
    CLAUDE_DOCKER_RUNTIME=docker \
    CLAUDE_DOCKER_IMAGE="$TARGET_IMAGE" \
    CLAUDE_DOCKER_TEST_ENTRY="exec bash /workspaces/ghtest-notoken/assert.sh" \
    bash "$RUN_SH" --gh "$ws"
  record_rc_zero "$RC" "4.6 --gh with no host token (silent fallback)"
  # Heuristic, not a strict silence check: "error" is specific enough in
  # practice (unlike e.g. "gh", which false-positives on ordinary English words)
  # to flag a regression that starts printing warnings on this path.
  if grep -qi 'error' "$log" 2>/dev/null; then
    record_fail "4.6 --gh with no host token printed something matching /error/i (expected silence): $(grep -i error "$log" | head -3 | tr '\n' ' ')"
  else
    record_pass "4.6 --gh with no host token printed no error-like output"
  fi
  ingest_results_file "$ws/results.txt" "gh-no-token"
  if no_new_claude_auth_resources; then
    record_pass "4.6 --gh with no host token started no sidecar or network"
  else
    record_fail "4.6 --gh with no host token unexpectedly left claude-auth-* resources behind"
  fi

  # 4.6.c: --gh and --gh-direct together are rejected before anything starts.
  ws="$SCRATCH/ghtest-conflict" log="$SCRATCH/run3x.log"
  mkdir -p "$ws"
  run_wrapped_wait "$log" env GH_TOKEN="$FAKE1" CLAUDE_DOCKER_RUNTIME=docker CLAUDE_DOCKER_IMAGE="$TARGET_IMAGE" \
    bash "$RUN_SH" --gh --gh-direct "$ws"
  if [ "$RC" -ne 0 ]; then
    record_pass "4.6 --gh --gh-direct together exits non-zero ($RC)"
  else
    record_fail "4.6 --gh --gh-direct together exited 0 (expected rejection)"
  fi
  # `--gh` must not be satisfied by the `--gh` prefix of `--gh-direct`.
  if grep -qE -- '--gh([^-]|$)' "$log" 2>/dev/null && grep -qF -- '--gh-direct' "$log" 2>/dev/null; then
    record_pass "4.6 --gh --gh-direct rejection message names the conflicting flags"
  else
    record_fail "4.6 --gh --gh-direct rejection message doesn't clearly name both flags (see $log)"
  fi
  if no_new_claude_auth_resources; then
    record_pass "4.6 --gh --gh-direct started no container or sidecar"
  else
    record_fail "4.6 --gh --gh-direct unexpectedly left claude-auth-* resources behind"
  fi

  # 4.6.d: sidecar start failure (unresolvable pinned image) fails closed.
  ws="$SCRATCH/ghtest-badimage" log="$SCRATCH/run3i.log"
  mkdir -p "$ws"
  gen_assert_script "$ws/assert.sh" badimage-sentinel "$FAKE1" ""
  run_wrapped_wait "$log" env \
    GH_TOKEN="$FAKE1" \
    CLAUDE_DOCKER_RUNTIME=docker \
    CLAUDE_DOCKER_IMAGE="$TARGET_IMAGE" \
    CLAUDE_DOCKER_PROXY_IMAGE="localhost/does-not-exist:0" \
    CLAUDE_DOCKER_TEST_ENTRY="exec bash /workspaces/ghtest-badimage/assert.sh" \
    bash "$RUN_SH" --gh "$ws"
  if [ "$RC" -ne 0 ]; then
    record_pass "4.6 sidecar start failure (bad image) exits non-zero ($RC)"
  else
    record_fail "4.6 sidecar start failure (bad image) exited 0 (expected fatal error)"
  fi
  # Absence of the sentinel is the pass condition: the assert script must NEVER
  # run in this scenario, so results.txt is deliberately not ingested here.
  if [ -f "$ws/should-not-exist" ]; then
    record_fail "4.6 agent container started and ran despite the sidecar failing to start — fail-closed regression (a real token could have been forwarded)"
  else
    record_pass "4.6 agent container never started when the sidecar failed to start (fail-closed)"
  fi
  if no_new_claude_auth_resources; then
    record_pass "4.6 sidecar start failure left no claude-auth-* resources behind"
  else
    record_fail "4.6 sidecar start failure left claude-auth-* resources behind"
  fi
}

# ===========================================================================
# Phase 5 (task 4.1): --gh, --glab and --api through the same sidecar
# (gh-, glab- and api-auth-proxy). The mock answers for GitHub, GitLab and
# the model gateway.
# ===========================================================================
phase5_glab_api() {
  echo
  echo "=== Phase 5: --gh + --glab + --api through one sidecar ==="

  local ws="$SCRATCH/ghtest-glabapi" log="$SCRATCH/run5.log" home="$SCRATCH/home5"
  local pre net sidecar="" pid rc=0
  mkdir -p "$ws" "$home"
  gen_assert_script "$ws/assert.sh" glabapi "$FAKE_GLAB" "0"
  pre=$(snapshot_claude_auth_nets)
  # A HOME of its own, so host glab config can't change which host is proxied.
  run_wrapped "$log" env \
    HOME="$home" \
    GH_TOKEN="$FAKE1" \
    CLAUDE_DOCKER_GH_UPSTREAM="http://ghmock:8080" \
    GITLAB_TOKEN="$FAKE_GLAB" \
    GITLAB_HOST=gitlab.example.test \
    ANTHROPIC_API_KEY="$FAKE_API" \
    ANTHROPIC_BASE_URL="http://ghmock:8080/gw" \
    CLAUDE_DOCKER_RUNTIME=docker \
    CLAUDE_DOCKER_IMAGE="$TARGET_IMAGE" \
    CLAUDE_DOCKER_GLAB_UPSTREAM="http://ghmock:8080" \
    CLAUDE_DOCKER_TEST_ENTRY="exec bash /workspaces/ghtest-glabapi/assert.sh" \
    bash "$RUN_SH" --ephemeral --gh --glab --api "$ws" &
  pid=$!
  BG_PIDS+=("$pid")

  net=$(poll_new_network 30 "$pre") || net=""
  if [ -n "$net" ]; then
    docker network connect --alias ghmock "$net" "$MOCK_CID" 2>/dev/null \
      || record_fail "phase 5: could not attach mock to $net"
    sidecar="claude-auth-proxy-${net#claude-auth-}"
    if wait_for_container_running "$sidecar" 15; then
      record_pass "phase 5: one sidecar '$sidecar' serves --gh, --glab and --api"
    else
      record_fail "phase 5: sidecar '$sidecar' never ran"
      sidecar=""
    fi
    if [ "$({ docker ps --filter "name=^claude-auth-proxy-${net#claude-auth-}$" -q 2>/dev/null || true; } | wc -l | tr -d ' ')" = 1 ]; then
      record_pass "phase 5: exactly one sidecar container for the session"
    else
      record_fail "phase 5: expected exactly one sidecar for the session"
    fi
    wait_for_file "$ws/checks-done" 90 || record_fail "phase 5: in-container checks never finished"
    if [ -n "$sidecar" ]; then docker logs "$sidecar" >"$SCRATCH/sidecar5.log" 2>&1 || true; fi
    docker logs "$MOCK_CID" >"$SCRATCH/mock-phase5.log" 2>&1 || true
    docker network disconnect "$net" "$MOCK_CID" >/dev/null 2>&1 || true
    touch "$ws/release"
  else
    record_fail "phase 5: session network never appeared within 30s"
  fi
  wait "$pid" || rc=$?
  record_rc_zero "$rc" "phase 5: run.sh" "$log"
  ingest_results_file "$ws/results.txt" "gh+glab+api-session"
  if [ -f "$SCRATCH/sidecar5.log" ]; then
    if grep -qF -e "$FAKE_GLAB" -e "$FAKE_API" -e "$FAKE1" "$SCRATCH/sidecar5.log"; then
      record_fail "phase 5: sidecar audit log leaks a fake credential"
    else
      record_pass "phase 5: sidecar audit log contains neither fake credential"
    fi
    if grep -q '"host":"gitlab.example.test"' "$SCRATCH/sidecar5.log"; then
      record_pass "phase 5: audit log names the GitLab host"
    else
      record_fail "phase 5: audit log has no gitlab.example.test entry"
    fi
    if grep -q '"host":"api.github.com"' "$SCRATCH/sidecar5.log"; then
      record_pass "phase 5: the same audit log names api.github.com"
    else
      record_fail "phase 5: audit log has no api.github.com entry"
    fi
  fi
  # grep -c, not -q: under pipefail an early-exiting -q can SIGPIPE the first grep.
  if [ -f "$SCRATCH/mock-phase5.log" ] \
     && [ "$(grep -F '"uri":"/api/v4/projects/g%2Fp"' "$SCRATCH/mock-phase5.log" | grep -cF '"method":"DELETE"' || true)" != 0 ]; then
    record_fail "phase 5: the blocked project DELETE reached the mock"
  else
    record_pass "phase 5: the blocked project DELETE never reached the mock"
  fi
  if wait_for_absence_claude_auth 20; then
    record_pass "phase 5: teardown left no claude-auth-* resources"
  else
    record_fail "phase 5: claude-auth-* leftovers: [$(new_claude_auth_leftovers)]"
  fi
}

# ===========================================================================
# Phase 6 (tasks 2.7, 3.6): --glab and --api fail closed, and --glab with no
# token stays out of the way. Runs after phase 5 has fully torn down.
# ===========================================================================
phase6_glab_api_fail_closed() {
  echo
  echo "=== Phase 6: --glab / --api fail-closed and no-token (2.7, 3.6) ==="

  local ws log home RC

  # 2.7.a: an invalid CLAUDE_DOCKER_GLAB_POLICY stops the sidecar, so the
  # agent never starts and the token reaches no container.
  ws="$SCRATCH/ghtest-badpolicy" log="$SCRATCH/run6p.log" home="$SCRATCH/home6p"
  mkdir -p "$ws" "$home"
  gen_assert_script "$ws/assert.sh" badimage-sentinel "$FAKE_GLAB" ""
  printf 'this is { not a caddy directive\n' > "$SCRATCH/bad-policy.caddy"
  run_wrapped_wait "$log" env \
    HOME="$home" \
    GITLAB_TOKEN="$FAKE_GLAB" \
    GITLAB_HOST=gitlab.example.test \
    CLAUDE_DOCKER_GLAB_POLICY="$SCRATCH/bad-policy.caddy" \
    CLAUDE_DOCKER_RUNTIME=docker \
    CLAUDE_DOCKER_IMAGE="$TARGET_IMAGE" \
    CLAUDE_DOCKER_TEST_ENTRY="exec bash /workspaces/ghtest-badpolicy/assert.sh" \
    bash "$RUN_SH" --glab "$ws"
  if [ "$RC" -ne 0 ]; then
    record_pass "2.7 invalid CLAUDE_DOCKER_GLAB_POLICY exits non-zero ($RC)"
  else
    record_fail "2.7 invalid CLAUDE_DOCKER_GLAB_POLICY exited 0 (expected fatal error)"
  fi
  # run.sh relays the sidecar's own log lines, prefixed '  | ', after its abort message.
  if grep -q 'sidecar exited during startup' "$log" 2>/dev/null && grep -q '^  | ' "$log" 2>/dev/null; then
    record_pass "2.7 invalid policy: the output carries Caddy's own error"
  else
    record_fail "2.7 invalid policy: no relayed Caddy error in the output (see $log)"
  fi
  if [ -f "$ws/should-not-exist" ]; then
    record_fail "2.7 agent container ran despite an invalid glab policy (fail-closed regression)"
  else
    record_pass "2.7 agent container never started with an invalid glab policy"
  fi
  if log_output_has "$log" "$FAKE_GLAB"; then
    record_fail "2.7 invalid policy: the GitLab token appears in run.sh output"
  else
    record_pass "2.7 invalid policy: the GitLab token appears nowhere in run.sh output"
  fi
  if wait_for_absence_claude_auth 20; then
    record_pass "2.7 invalid policy left no claude-auth-* resources behind"
  else
    record_fail "2.7 invalid policy left claude-auth-* resources: [$(new_claude_auth_leftovers)]"
  fi

  # 2.7.b: --glab with no token anywhere: no sidecar, no redirect, no token.
  ws="$SCRATCH/ghtest-glabnotoken" log="$SCRATCH/run6n.log" home="$SCRATCH/home6n"
  mkdir -p "$ws" "$home"
  gen_assert_script "$ws/assert.sh" glab-notoken "" ""
  run_wrapped_wait "$log" env -u GITLAB_TOKEN -u GITLAB_ACCESS_TOKEN -u OAUTH_TOKEN \
    HOME="$home" \
    GITLAB_HOST=gitlab.example.test \
    GLAB_CONFIG_DIR="$home/glab-cli" \
    CLAUDE_DOCKER_RUNTIME=docker \
    CLAUDE_DOCKER_IMAGE="$TARGET_IMAGE" \
    CLAUDE_DOCKER_TEST_ENTRY="exec bash /workspaces/ghtest-glabnotoken/assert.sh" \
    bash "$RUN_SH" --glab "$ws"
  record_rc_zero "$RC" "2.7 --glab with no token"
  ingest_results_file "$ws/results.txt" "glab-no-token"
  if no_new_claude_auth_resources; then
    record_pass "2.7 --glab with no token started no sidecar or network"
  else
    record_fail "2.7 --glab with no token left claude-auth-* resources behind"
  fi

  # 3.6: --api with an unresolvable proxy image fails closed and names --api-direct.
  ws="$SCRATCH/ghtest-apibadimage" log="$SCRATCH/run6i.log" home="$SCRATCH/home6i"
  mkdir -p "$ws" "$home"
  gen_assert_script "$ws/assert.sh" badimage-sentinel "" ""
  run_wrapped_wait "$log" env \
    HOME="$home" \
    ANTHROPIC_API_KEY="$FAKE_API" \
    ANTHROPIC_BASE_URL="http://ghmock:8080/gw" \
    CLAUDE_DOCKER_RUNTIME=docker \
    CLAUDE_DOCKER_IMAGE="$TARGET_IMAGE" \
    CLAUDE_DOCKER_PROXY_IMAGE="localhost/does-not-exist:0" \
    CLAUDE_DOCKER_TEST_ENTRY="exec bash /workspaces/ghtest-apibadimage/assert.sh" \
    bash "$RUN_SH" --api "$ws"
  if [ "$RC" -ne 0 ]; then
    record_pass "3.6 --api with a bad proxy image exits non-zero ($RC)"
  else
    record_fail "3.6 --api with a bad proxy image exited 0 (expected fatal error)"
  fi
  if grep -qF -- '--api-direct' "$log" 2>/dev/null; then
    record_pass "3.6 --api failure message names --api-direct"
  else
    record_fail "3.6 --api failure message does not name --api-direct (see $log)"
  fi
  if [ -f "$ws/should-not-exist" ]; then
    record_fail "3.6 agent container ran despite the sidecar failing to start (fail-closed regression)"
  else
    record_pass "3.6 agent container never started when the --api sidecar failed"
  fi
  if log_output_has "$log" "$FAKE_API"; then
    record_fail "3.6 bad image: the API key appears in run.sh output"
  else
    record_pass "3.6 bad image: the API key appears nowhere in run.sh output"
  fi
  if wait_for_absence_claude_auth 20; then
    record_pass "3.6 bad image left no claude-auth-* resources behind"
  else
    record_fail "3.6 bad image left claude-auth-* resources: [$(new_claude_auth_leftovers)]"
  fi
}

summary() {
  echo
  echo "=== gh-proxy-integration summary ==="
  echo "PASS=$TOTAL_PASS FAIL=$TOTAL_FAIL SKIP=$TOTAL_SKIP"
  if [ "$TOTAL_FAIL" -gt 0 ]; then
    echo "RESULT: FAIL"
    return 1
  fi
  echo "RESULT: PASS"
}

# ===========================================================================
# Phase 7: --gh=ORG labels the sidecar, the token lives on its tmpfs (never in
# its env), and `--gh-refresh ORG` swaps it in a running session: the same
# container sees the new token, with no sidecar restart.
# ===========================================================================
phase7_refresh() {
  echo
  echo "=== Phase 7: --gh=ORG and --gh-refresh in a running session ==="
  local ws="$SCRATCH/ghtest-refresh" log="$SCRATCH/run7.log" rlog="$SCRATCH/refresh7.log"
  local pre net sidecar="" pid rc=0 started_before started_after restarts env_dump labels
  mkdir -p "$ws"
  gen_assert_script "$ws/assert.sh" refresh "$FAKE_REFRESH_OLD" ""

  pre=$(snapshot_claude_auth_nets)
  run_wrapped "$log" env \
    GH_TOKEN="$FAKE_REFRESH_OLD" \
    CLAUDE_DOCKER_RUNTIME=docker \
    CLAUDE_DOCKER_IMAGE="$TARGET_IMAGE" \
    CLAUDE_DOCKER_GH_UPSTREAM="http://ghmock:8080" \
    CLAUDE_DOCKER_TEST_ENTRY="exec bash /workspaces/ghtest-refresh/assert.sh" \
    bash "$RUN_SH" --gh=Acme "$ws" &
  pid=$!
  BG_PIDS+=("$pid")

  net=$(poll_new_network 30 "$pre") || net=""
  if [ -z "$net" ]; then
    record_fail "refresh: session network never appeared within 30s"
    wait "$pid" || true
    return 0
  fi
  docker network connect --alias ghmock "$net" "$MOCK_CID" 2>/dev/null \
    || record_fail "refresh: could not attach mock to $net"
  sidecar="claude-auth-proxy-${net#claude-auth-}"
  wait_for_container_running "$sidecar" 15 || record_fail "refresh: sidecar '$sidecar' never ran"

  labels=$(docker inspect -f '{{index .Config.Labels "io.github.schubergphilis.claude-docker.gh-org"}}/{{index .Config.Labels "io.github.schubergphilis.claude-docker.gh-kind"}}' "$sidecar" 2>/dev/null || true)
  if [ "$labels" = "acme/narrow" ]; then
    record_pass "refresh: sidecar labelled org=acme (lowercased), kind=narrow"
  else
    record_fail "refresh: sidecar labels were '$labels', want 'acme/narrow'"
  fi
  env_dump=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}{{range .Args}}{{println .}}{{end}}' "$sidecar" 2>/dev/null || true)
  if printf '%s' "$env_dump" | grep -qF "$FAKE_REFRESH_OLD"; then
    record_fail "refresh: the token is in the sidecar's env or args"
  else
    record_pass "refresh: the token is in neither the sidecar's env nor its args"
  fi

  if wait_for_file "$ws/before-done" 90; then
    started_before=$(docker inspect -f '{{.State.StartedAt}}' "$sidecar" 2>/dev/null || true)
    rc=0
    printf '%s\n' "$FAKE_REFRESH_NEW" | env CLAUDE_DOCKER_RUNTIME=docker bash "$RUN_SH" --gh-refresh acme >"$rlog" 2>&1 || rc=$?
    record_rc_zero "$rc" "refresh: claude-docker --gh-refresh acme" "$rlog"
    if grep -qF "updated $sidecar" "$rlog"; then
      record_pass "refresh: --gh-refresh reported updating '$sidecar'"
    else
      record_fail "refresh: --gh-refresh didn't report '$sidecar' (see $rlog)"
    fi
    touch "$ws/refreshed"
  else
    record_fail "refresh: the in-container check never reached its first request"
    touch "$ws/refreshed"
  fi

  if wait_for_file "$ws/checks-done" 90; then
    started_after=$(docker inspect -f '{{.State.StartedAt}}' "$sidecar" 2>/dev/null || true)
    restarts=$(docker inspect -f '{{.RestartCount}}' "$sidecar" 2>/dev/null || true)
    if [ -n "$started_before" ] && [ "$started_before" = "$started_after" ] && [ "$restarts" = "0" ]; then
      record_pass "refresh: the sidecar was not restarted"
    else
      record_fail "refresh: sidecar StartedAt '$started_before' -> '$started_after', RestartCount '$restarts'"
    fi
  else
    record_fail "refresh: the in-container check never finished"
  fi
  docker network disconnect "$net" "$MOCK_CID" >/dev/null 2>&1 || true
  touch "$ws/release" || true
  rc=0
  wait "$pid" || rc=$?
  record_rc_zero "$rc" "refresh: the session's run.sh" "$log"
  ingest_results_file "$ws/results.txt" "refresh-session"
}

main() {
  set -euo pipefail
  preflight
  setup_scratch || return 1
  trap cleanup EXIT
  # Exit (and so run cleanup once) on Ctrl-C/TERM instead of resuming the phases.
  trap 'exit 130' INT
  trap 'exit 143' TERM
  capture_baseline
  start_mock || return 1
  phase1_main_session
  phase2_concurrent
  phase3_flags
  phase5_glab_api
  phase6_glab_api_fail_closed
  phase7_refresh
  summary
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
