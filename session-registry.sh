#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Schuberg Philis
#
# claude-docker's session registry (#306). Claude Code keeps one record per
# running session in ~/.claude/sessions/<pid>.json. run.sh makes that
# directory a per-container tmpfs, because PIDs come from each container's own
# PID namespace and collide in a shared directory. This loop publishes a copy
# of the live records to the shared claude-code-home volume, one directory per
# container, so tools outside the container (and the entrypoint's resume
# guard) can still see every session:
#
#   ~/.claude/sessions.d/<container-id>/<name>.json   copy of a live record,
#       under Claude Code's own filename (<pid>.json today)
#   ~/.claude/sessions.d/<container-id>/.heartbeat.json
#       {"v":1,"container":"<container-id>","ts":<unix seconds>}
#
# Readers treat a directory whose heartbeat is over 10 s old as gone. The
# container stops with this loop killed (tini exits with claude), so the
# heartbeat is the cleanup; the next container to start deletes directories
# whose heartbeat is over a minute old. Internal and best-effort: for
# reading, not locking.
#
# Started by entrypoint.sh as the session user, with no capabilities. Only the
# .json records are copied: the .key files beside them hold peer-messaging
# tokens and stay in the tmpfs.

# Fixed paths, plain globals like entrypoint.sh's; the BATS suite reassigns them.
SESSIONS_DIR=/root/.claude/sessions
REGISTRY_DIR=/root/.claude/sessions.d
REGISTRY_INTERVAL=2
REGISTRY_PRUNE_AGE=60
REGISTRY_CLOCK_SKEW=5

# The container ID: the hostname docker and podman give a container by default.
registry_id() {
  local id="${HOSTNAME:-}"
  [ -n "$id" ] || id=$(cat /etc/hostname 2>/dev/null) || true
  case "$id" in
    '' | . | .. | *[!A-Za-z0-9_.-]*) return 1 ;;
  esac
  printf '%s' "$id"
}

# Delete sibling directories of containers that are gone: a heartbeat older
# than REGISTRY_PRUNE_AGE, or no usable heartbeat and a directory that old.
# Safe against concurrent starts: a live container rewrites its heartbeat
# every REGISTRY_INTERVAL seconds, far inside the age. Any session can write
# a heartbeat, so its ts must be a plain integer no later than now plus a
# little clock skew: anything else (1e30 would abort the arithmetic, a future
# ts would never age) counts as no heartbeat. The jq read is under a timeout
# against a heartbeat swapped for a FIFO.
registry_prune() {
  local own=$1 now d ts mtime
  now=$(date +%s)
  for d in "$REGISTRY_DIR"/*/; do
    d=${d%/}
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    [ "${d##*/}" = "$own" ] && continue
    ts=""
    if [ -f "$d/.heartbeat.json" ] && [ ! -L "$d/.heartbeat.json" ]; then
      ts=$(timeout 2 jq -r 'select(type == "object") | .ts | numbers | floor' "$d/.heartbeat.json" 2>/dev/null) || ts=""
    fi
    if ! [[ $ts =~ ^[0-9]{1,10}$ ]] || [ "$ts" -gt $((now + REGISTRY_CLOCK_SKEW)) ]; then
      mtime=$(stat -c %Y "$d" 2>/dev/null) || continue
      ts=$mtime
    fi
    [ $((now - ts)) -gt "$REGISTRY_PRUNE_AGE" ] || continue
    rm -rf -- "$d"
  done
}

# Replace file $1 with stdin by rename, so a reader never sees half a file.
registry_write() {
  local tmp
  tmp=$(mktemp "${1%/*}/.tmp.XXXXXX") || return
  if cat >"$tmp" && mv -f "$tmp" "$1"; then return 0; fi
  rm -f "$tmp"
  return 1
}

# The PID a record belongs to: its "pid" field, else a numeric filename.
# Not the filename alone: upstream may name records by session ID instead
# (anthropics/claude-code#108495), and the registry would then publish nothing.
record_pid() {
  local pid name=${1##*/}
  pid=$(jq -r 'select(type == "object") | .pid | tostring' "$1" 2>/dev/null) || pid=""
  case "$pid" in '' | *[!0-9]*) pid=${name%.json} ;; esac
  case "$pid" in '' | *[!0-9]*) return 1 ;; esac
  printf '%s' "$pid"
}

# One pass: copy live records that changed, drop copies whose record is gone
# or whose process died, rewrite the heartbeat. Recreates the directory first:
# a container paused past REGISTRY_PRUNE_AGE has it pruned by the next start,
# and would otherwise stay out of the registry until it exits.
registry_sync() {
  local dst=$1 id=$2 f name pid
  local -A keep=()
  [ -d "$dst" ] || mkdir -m 0700 "$dst" || return
  for f in "$SESSIONS_DIR"/*.json; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    name=${f##*/}
    pid=$(record_pid "$f") || continue
    kill -0 "$pid" 2>/dev/null || continue
    keep[$name]=1
    # Under a timeout: a FIFO planted at the copy would block cmp for good.
    timeout 2 cmp -s "$f" "$dst/$name" && continue
    registry_write "$dst/$name" <"$f" || true
  done
  for f in "$dst"/*.json; do
    [ -e "$f" ] || continue
    name=${f##*/}
    [ -n "${keep[$name]:-}" ] || rm -f -- "$f"
  done
  printf '{"v":1,"container":"%s","ts":%s}\n' "$id" "$(date +%s)" \
    | registry_write "$dst/.heartbeat.json"
}

registry_main() {
  local id dst d
  id=$(registry_id) || { printf 'session-registry: no usable container ID; registry off\n' >&2; return 1; }
  dst="$REGISTRY_DIR/$id"
  # ~/.claude always exists here (the volume, or run.sh's tmpfs under it).
  for d in "$REGISTRY_DIR" "$dst"; do
    [ -d "$d" ] || mkdir -m 0700 "$d" || [ -d "$d" ] || return
  done
  registry_prune "$id"
  while :; do
    # A failed pass (a full volume, say) is retried on the next tick.
    registry_sync "$dst" "$id" || true
    sleep "$REGISTRY_INTERVAL"
  done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  registry_main
fi
