#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Schuberg Philis
#
# session-registry.sh — end-to-end check of the per-container session records,
# the shared registry and the resume guard (#306). It drives the real run.sh,
# several containers at once, against throwaway volumes. A stand-in replaces
# claude (CLAUDE_DOCKER_TEST_ENTRY): it writes a session record the way Claude
# Code does, ~/.claude/sessions/<pid>.json plus a .key file, and sleeps.
#
# Usage: bash tests/smoke/session-registry.sh [--image=TAG] [--uid=N]
#   --image=TAG  image to run (default: $IMAGE, else claude-code:local)
#   --uid=N      HOST_UID for the containers (default: id -u; 0 = the root path)
#
# Takes about a minute. Exit 0 = every check passed.

log() { echo "[registry] $*"; }
die() { echo "[registry] FAIL: $*" >&2; exit 1; }

FAILS=0
check() {
  local desc=$1
  shift
  # stdout only: guard prints run.sh's output to stderr when it fails.
  if "$@" >/dev/null; then
    log "PASS: $desc"
  else
    echo "[registry] FAIL: $desc" >&2
    FAILS=$((FAILS + 1))
  fi
}

parse_args() {
  local arg
  IMAGE="${IMAGE:-claude-code:local}"
  UID_ARG="$(id -u)"
  for arg in "$@"; do
    case "$arg" in
      --image=*) IMAGE="${arg#--image=}" ;;
      --uid=*) UID_ARG="${arg#--uid=}" ;;
      *) die "unknown argument '$arg'" ;;
    esac
  done
  [[ "$UID_ARG" =~ ^[0-9]+$ ]] || die "--uid must be numeric, got '$UID_ARG'"
}

cleanup() {
  local ids
  # Background run.sh jobs first, then whatever containers they left.
  # shellcheck disable=SC2046 # one PID per word
  kill $(jobs -p) 2>/dev/null || true
  ids=$(docker ps -aq --filter "label=sr-run=$RUN_ID" 2>/dev/null) || ids=""
  # shellcheck disable=SC2086 # one ID per word
  [ -z "$ids" ] || docker rm -f $ids >/dev/null 2>&1 || true
  docker volume rm "$VOL-root" "$VOL-home" >/dev/null 2>&1 || true
  [ -z "${TMPROOT:-}" ] || rm -rf "$TMPROOT"
}

# Staged under $HOME: macOS docker VMs (Colima) share only $HOME, so a bind
# mount from the mktemp default would arrive empty. Same as smoke.sh.
setup() {
  local stage="$HOME/.cache/claude-docker-tests" script_dir
  # Under $HOME for Colima, but not in run.sh's stage root ~/.cache/claude-docker:
  # run.sh refuses a writable workspace there.
  mkdir -p "$stage" || die "cannot create $stage"
  TMPROOT=$(mktemp -d "$stage/registry.XXXXXX") || die "mktemp failed"
  RUN_ID="sr$$"
  VOL="registry-test-$$"
  trap cleanup EXIT
  # Two workspaces: the guard matches --continue on the working directory.
  WS="$TMPROOT/ws1"
  WS2="$TMPROOT/ws2"
  FAKE_HOME="$TMPROOT/home"
  SHIM_DIR="$TMPROOT/bin"
  mkdir -p "$WS" "$WS2" "$FAKE_HOME/.claude" "$SHIM_DIR" || die "cannot create the temp dirs"
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  RUN_SH="$(cd "$script_dir/../.." && pwd)/run.sh"
  [ -f "$RUN_SH" ] || die "run.sh not found at $RUN_SH"
  REAL_DOCKER=$(command -v docker) || die "docker not found on PATH"
  DOCKER_ENV=("DOCKER_CONFIG=${DOCKER_CONFIG:-$HOME/.docker}")
  [ -z "${DOCKER_HOST:-}" ] || DOCKER_ENV+=("DOCKER_HOST=$DOCKER_HOST")
  [ -z "${DOCKER_CONTEXT:-}" ] || DOCKER_ENV+=("DOCKER_CONTEXT=$DOCKER_CONTEXT")
  # Catches the easy mistake of testing an image built before this change.
  docker run --rm --entrypoint test "$IMAGE" -x /usr/local/bin/session-registry.sh \
    || die "$IMAGE has no /usr/local/bin/session-registry.sh: build it from this checkout first"
  write_shim
}

# docker shim, as in smoke.sh: run.sh's own `docker run` with the volumes
# swapped for throwaway ones, -it dropped (no TTY here), labels added so this
# script can find each container, and HOST_UID/GID rewritten for --uid. It
# fails closed if a claude-code-* volume reaches the real engine unrewritten.
write_shim() {
  cat >"$SHIM_DIR/docker" <<'SHIM'
#!/usr/bin/env bash
[ "${1:-}" = "run" ] || exec "$SR_REAL_DOCKER" "$@"
agent=0
for a in "$@"; do [ "$a" = "$SR_IMAGE" ] && agent=1; done
[ "$agent" = 1 ] || exec "$SR_REAL_DOCKER" "$@"
shift
args=(run --label "sr-run=$SR_RUN" --label "sr-name=$SR_RUN-$SR_NAME")
skip=0
for a in "$@"; do
  if [ "$skip" = 1 ]; then skip=0; continue; fi
  case "$a" in
    -it) continue ;;
    --cap-add) [ "$SR_UID" = 0 ] && { skip=1; continue; } ;;
    HOST_UID=*) a="HOST_UID=$SR_UID" ;;
    HOST_GID=*) [ "$SR_UID" = 0 ] && a="HOST_GID=0" ;;
    claude-code-root:/root) a="$SR_VOL-root:/root" ;;
    claude-code-home:/root/.claude) a="$SR_VOL-home:/root/.claude" ;;
    claude-code-*:/root*) echo "[registry] FAIL: shim: unexpected volume $a" >&2; exit 1 ;;
  esac
  args+=("$a")
done
exec "$SR_REAL_DOCKER" "${args[@]}"
SHIM
  chmod +x "$SHIM_DIR/docker"
}

# sr_run NAME ENTRY RUN.SH-ARGS... — run.sh with ENTRY in place of claude.
# EXTRA_ENV (an array) adds env, such as the guard override.
EXTRA_ENV=()
sr_run() {
  local name=$1 entry=$2
  shift 2
  env -i HOME="$FAKE_HOME" PATH="$SHIM_DIR:$PATH" "${DOCKER_ENV[@]}" \
    SR_REAL_DOCKER="$REAL_DOCKER" SR_IMAGE="$IMAGE" SR_VOL="$VOL" SR_RUN="$RUN_ID" \
    SR_NAME="$name" SR_UID="$UID_ARG" \
    CLAUDE_DOCKER_RUNTIME=docker CLAUDE_DOCKER_IMAGE="$IMAGE" \
    CLAUDE_DOCKER_TEST_ENTRY="$entry" \
    "${EXTRA_ENV[@]+"${EXTRA_ENV[@]}"}" \
    bash "$RUN_SH" "$@" </dev/null
}

quiet_run() { sr_run "$@" >/dev/null 2>&1; }

new_uuid() {
  { uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid; } | tr 'A-Z' 'a-z'
}

# The stand-in for claude: its record and .key under its own PID, then sleep
# under that same PID (exec), so the registry sees a live process.
fake_claude() {
  printf '%s' "printf '{\"pid\":%s,\"sessionId\":\"$1\",\"cwd\":\"%s\",\"status\":\"idle\"}\n' \$\$ \"\$PWD\" >/root/.claude/sessions/\$\$.json && printf token >/root/.claude/sessions/\$\$.0123.key && exec sleep 600"
}

xc() { docker exec "$1" sh -c "$2"; }

# wait_cid NAME JOB — the container's ID once it runs; fails as soon as
# run.sh (background job JOB) exits instead.
wait_cid() {
  local cid
  for _ in $(seq 1 90); do
    cid=$(docker ps -q --filter "label=sr-name=$RUN_ID-$1")
    [ -n "$cid" ] && { printf '%s' "$cid"; return 0; }
    kill -0 "$2" 2>/dev/null || return 1
    sleep 1
  done
  return 1
}

# start_session NAME SESSION-ID — a long-running stand-in session in $WS;
# sets CID and JOB. Dies with run.sh's output if it doesn't come up.
start_session() {
  sr_run "$1" "$(fake_claude "$2")" "$WS" >"$TMPROOT/$1.log" 2>&1 &
  JOB=$!
  if ! CID=$(wait_cid "$1" "$JOB"); then
    echo "[registry] run.sh output for $1:" >&2
    sed 's/^/    | /' "$TMPROOT/$1.log" >&2
    die "container $1 did not start"
  fi
  wait_registry "$CID" || die "$1 never published its record to sessions.d"
}

# Until the container's registry directory holds its record copy.
wait_registry() {
  for _ in $(seq 1 30); do
    xc "$1" 'd=/root/.claude/sessions.d/$(hostname); test -f $d/.heartbeat.json && ls $d | grep -qE "^[0-9]+\.json$"' \
      2>/dev/null && return 0
    sleep 1
  done
  return 1
}

# Assertion helpers, run inside a container that sees the shared volume.
own_records() { xc "$1" 'ls /root/.claude/sessions/ | grep -cE "^[0-9]+\.json$"'; }
own_sid() { xc "$1" 'jq -r .sessionId /root/.claude/sessions/*.json'; }
heartbeat_ts() { xc "$1" "jq .ts /root/.claude/sessions.d/$2/.heartbeat.json"; }
is_eq() { [ "$1" = "$2" ]; }
copy_matches() { [ "$(xc "$1" "jq -r .sessionId /root/.claude/sessions.d/$2/$3.json")" = "$4" ]; }
heartbeat_ok() {
  local hb now
  hb=$(xc "$1" "cat /root/.claude/sessions.d/$2/.heartbeat.json") || return 1
  now=$(date +%s)
  [ "$(jq -r '.v' <<<"$hb")" = 1 ] && [ "$(jq -r '.container' <<<"$hb")" = "$2" ] \
    && [ $((now - $(jq '.ts' <<<"$hb"))) -le 10 ]
}
no_keys() { [ -z "$(xc "$1" 'find /root/.claude/sessions.d -name "*.key"')" ]; }
exists() { xc "$1" "test -e '$2'"; }
absent() { xc "$1" "test ! -e '$2'"; }

# guard NAME WANT ARGS... — a short run.sh; WANT is "starts" or
# "refused <ERE matching the container named>". The stand-in only echoes, so a run the guard lets through exits 0.
guard() {
  local name=$1 want=$2 out rc=0
  shift 2
  out=$(sr_run "$name" 'echo SR-STARTED' "$@" 2>&1) || rc=$?
  case "$want" in
    starts) [ "$rc" = 0 ] && grep -q SR-STARTED <<<"$out" ;;
    refused\ *)
      [ "$rc" != 0 ] && ! grep -q SR-STARTED <<<"$out" \
        && grep -qE "is live in container '?${want#refused }" <<<"$out" ;;
    *) false ;;
  esac || { printf '%s\n' "$out" | sed 's/^/    | /' >&2; return 1; }
}

main() {
  set -uo pipefail
  parse_args "$@"
  setup
  log "image=$IMAGE uid=$UID_ARG"

  # 1. Two sessions on the same volumes.
  local sid_a sid_b ca cb ha hb pa pb ts1 ts2 xu=()
  sid_a=$(new_uuid)
  sid_b=$(new_uuid)
  # One after the other: the first run creates the throwaway volumes, and
  # two runs creating them at once can race (real volumes already exist).
  start_session A "$sid_a"
  ca=$CID
  local job_a=$JOB
  start_session B "$sid_b"
  cb=$CID
  ha=$(xc "$ca" hostname)
  hb=$(xc "$cb" hostname)
  pa=$(xc "$ca" 'ls /root/.claude/sessions/ | grep -E "^[0-9]+\.json$" | cut -d. -f1')
  pb=$(xc "$cb" 'ls /root/.claude/sessions/ | grep -E "^[0-9]+\.json$" | cut -d. -f1')
  log "A=$ha (pid $pa)  B=$hb (pid $pb)"

  log "--- separate records"
  check "A's sessions/ holds one record" is_eq "$(own_records "$ca")" 1
  check "B's sessions/ holds one record" is_eq "$(own_records "$cb")" 1
  check "A's record is A's session" is_eq "$(own_sid "$ca")" "$sid_a"
  check "B's record is B's session" is_eq "$(own_sid "$cb")" "$sid_b"
  check "registry has A's copy" copy_matches "$cb" "$ha" "$pa" "$sid_a"
  check "registry has B's copy" copy_matches "$ca" "$hb" "$pb" "$sid_b"
  check "A's heartbeat is fresh and versioned" heartbeat_ok "$cb" "$ha"
  check "B's heartbeat is fresh and versioned" heartbeat_ok "$ca" "$hb"
  check "no .key file in the registry" no_keys "$cb"

  log "--- resume guard"
  check "--continue is refused, naming A or B" guard C1 "refused ($ha|$hb)" "$WS" -- --continue
  check "--continue in another workspace starts" guard C2 starts "$WS2" -- --continue
  check "--continue --fork-session starts" guard C3 starts "$WS" -- --continue --fork-session
  check "--resume <B's id> is refused, naming B" guard C4 "refused $hb" "$WS2" -- --resume "$sid_b"
  check "--resume=<B's id> is refused" guard C5 "refused $hb" "$WS2" -- "--resume=$sid_b"
  check "--resume <unknown id> starts" guard C6 starts "$WS" -- --resume "$(new_uuid)"
  EXTRA_ENV=(CLAUDE_DOCKER_ALLOW_SHARED_SESSION=1)
  check "the override lets --resume <B's id> start" guard C7 starts "$WS" -- --resume "$sid_b"
  EXTRA_ENV=()

  log "--- opt-outs"
  check "--no-session-registry turns the guard off" guard N1 starts --no-session-registry "$WS" -- --continue
  # Stand-ins that check their own container.
  check "--no-session-registry publishes nothing" quiet_run N2 \
    'sleep 4; test ! -e /root/.claude/sessions.d/$(hostname)' --no-session-registry "$WS"
  check "--ephemeral: sessions tmpfs, no registry, no guard" quiet_run E1 \
    'grep -q " /root/.claude/sessions tmpfs " /proc/mounts && sleep 4 && test ! -e /root/.claude/sessions.d' \
    --ephemeral "$WS" -- --continue

  log "--- a container that stops"
  docker stop -t 5 "$ca" >/dev/null
  wait "$job_a" 2>/dev/null || true
  ts1=$(heartbeat_ts "$cb" "$ha")
  log "waiting 12 s for A's heartbeat to go stale"
  sleep 12
  ts2=$(heartbeat_ts "$cb" "$ha")
  check "B's record survives A stopping" is_eq "$(own_sid "$cb")" "$sid_b"
  check "A's registry directory stays" exists "$cb" "/root/.claude/sessions.d/$ha"
  check "A's heartbeat stopped" is_eq "$ts1" "$ts2"
  check "--resume <A's id> starts once A's heartbeat is stale" guard C8 starts "$WS2" -- --resume "$sid_a"

  log "--- pruning at start"
  [ "$UID_ARG" = 0 ] || xu=(-u claude)
  docker exec "${xu[@]+"${xu[@]}"}" "$cb" sh -c \
    'mkdir -p /root/.claude/sessions.d/sr-stale && printf "{\"v\":1,\"ts\":%s}\n" $(( $(date +%s) - 300 )) >/root/.claude/sessions.d/sr-stale/.heartbeat.json' \
    || die "cannot plant the stale directory"
  sr_run D 'sleep 3' "$WS2" >/dev/null 2>&1 || true
  check "a new container prunes a dead container's directory" absent "$cb" /root/.claude/sessions.d/sr-stale
  check "a recently stopped container's directory is kept" exists "$cb" "/root/.claude/sessions.d/$ha"

  if [ "$FAILS" -gt 0 ]; then
    die "$FAILS check(s) failed"
  fi
  log "RESULT: PASS"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
