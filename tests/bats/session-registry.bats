#!/usr/bin/env bats
# Unit tests for session-registry.sh (#306): the copy pass, dead-PID skipping,
# the heartbeat and pruning. No container needed.

setup() {
  # shellcheck source=../../session-registry.sh
  source "${BATS_TEST_DIRNAME}/../../session-registry.sh"
  SESSIONS_DIR="$BATS_TEST_TMPDIR/sessions"
  REGISTRY_DIR="$BATS_TEST_TMPDIR/sessions.d"
  DST="$REGISTRY_DIR/self"
  mkdir -p "$SESSIONS_DIR" "$DST"
}

@test "registry_sync: copies live records only, never the .key files" {
  printf '{"pid":%s}\n' "$$" >"$SESSIONS_DIR/$$.json"
  printf 'token\n' >"$SESSIONS_DIR/$$.abc.key"
  # Above the kernel's pid_max ceiling (2^22), so never alive.
  printf '{"pid":4194305}\n' >"$SESSIONS_DIR/4194305.json"
  printf '{}\n' >"$SESSIONS_DIR/notapid.json"
  registry_sync "$DST" self
  cmp "$SESSIONS_DIR/$$.json" "$DST/$$.json"
  [ ! -e "$DST/4194305.json" ]
  [ ! -e "$DST/notapid.json" ]
  [ -z "$(find "$DST" -name '*.key')" ]
}

@test "registry_sync: takes the PID from the record, whatever the filename" {
  # Named by session ID (as upstream may do): copied while its pid lives.
  printf '{"pid":%s,"sessionId":"s1"}\n' "$$" >"$SESSIONS_DIR/s1.json"
  # A live-looking filename whose pid field is dead: the field wins.
  printf '{"pid":4194305}\n' >"$SESSIONS_DIR/$$.json"
  # A string pid, as the format is undocumented.
  printf '{"pid":"%s"}\n' "$$" >"$SESSIONS_DIR/s2.json"
  registry_sync "$DST" self
  cmp "$SESSIONS_DIR/s1.json" "$DST/s1.json"
  cmp "$SESSIONS_DIR/s2.json" "$DST/s2.json"
  [ ! -e "$DST/$$.json" ]
}

@test "registry_sync: drops copies whose record is gone" {
  printf '{}\n' >"$DST/$$.json"
  registry_sync "$DST" self
  [ ! -e "$DST/$$.json" ]
}

@test "registry_sync: writes a versioned heartbeat and leaves no temp files" {
  registry_sync "$DST" self
  [ "$(jq -r '.v, .container' "$DST/.heartbeat.json" | tr '\n' ' ')" = "1 self " ]
  [ $(( $(date +%s) - $(jq .ts "$DST/.heartbeat.json") )) -le 2 ]
  [ -z "$(find "$DST" -name '.tmp.*')" ]
}

@test "registry_sync: recreates its directory after a prune removed it" {
  printf '{"pid":%s}\n' "$$" >"$SESSIONS_DIR/$$.json"
  registry_sync "$DST" self
  rm -r "$DST"
  registry_sync "$DST" self
  [ "$(jq -r .container "$DST/.heartbeat.json")" = self ]
  [ -f "$DST/$$.json" ]
}

@test "registry_prune: removes stale directories, keeps fresh ones and its own" {
  local now
  now=$(date +%s)
  mkdir -p "$REGISTRY_DIR/stale" "$REGISTRY_DIR/fresh" "$REGISTRY_DIR/nobeat"
  printf '{"v":1,"ts":%s}\n' $((now - 300)) >"$REGISTRY_DIR/stale/.heartbeat.json"
  printf '{"v":1,"ts":%s}\n' $((now - 3)) >"$REGISTRY_DIR/fresh/.heartbeat.json"
  printf '{"v":1,"ts":%s}\n' $((now - 300)) >"$DST/.heartbeat.json"
  touch -d "@$((now - 300))" "$REGISTRY_DIR/nobeat"
  registry_prune self
  [ ! -e "$REGISTRY_DIR/stale" ]
  [ ! -e "$REGISTRY_DIR/nobeat" ]
  [ -d "$REGISTRY_DIR/fresh" ]
  [ -d "$DST" ]
}

@test "registry_prune: a malformed or future heartbeat falls back to the directory's age" {
  local now d
  now=$(date +%s)
  for d in huge future float string; do mkdir -p "$REGISTRY_DIR/$d"; done
  printf '{"v":1,"ts":1e30}\n' >"$REGISTRY_DIR/huge/.heartbeat.json"
  printf '{"v":1,"ts":%s}\n' $((now + 3600)) >"$REGISTRY_DIR/future/.heartbeat.json"
  printf '{"v":1,"ts":-1e30}\n' >"$REGISTRY_DIR/float/.heartbeat.json"
  printf '{"v":1,"ts":"%s"}\n' "$now" >"$REGISTRY_DIR/string/.heartbeat.json"
  touch -d "@$((now - 300))" "$REGISTRY_DIR/huge" "$REGISTRY_DIR/future" "$REGISTRY_DIR/float"
  run registry_prune self
  [ "$status" -eq 0 ]
  [ ! -e "$REGISTRY_DIR/huge" ]
  [ ! -e "$REGISTRY_DIR/future" ]
  [ ! -e "$REGISTRY_DIR/float" ]
  # Recent mtime, unusable ts: kept until the directory itself is old.
  [ -d "$REGISTRY_DIR/string" ]
}

@test "registry_sync: a FIFO planted at a copy doesn't block the pass" {
  printf '{"pid":%s,"sessionId":"s1"}\n' "$$" >"$SESSIONS_DIR/$$.json"
  mkfifo "$DST/$$.json"
  run timeout 10 bash -c "source '${BATS_TEST_DIRNAME}/../../session-registry.sh'; SESSIONS_DIR='$SESSIONS_DIR'; registry_sync '$DST' self"
  [ "$status" -eq 0 ]
  [ -f "$DST/$$.json" ]
  [ "$(jq -r .sessionId "$DST/$$.json")" = s1 ]
}

@test "registry_prune: a symlinked directory is not followed" {
  mkdir -p "$BATS_TEST_TMPDIR/target"
  touch "$BATS_TEST_TMPDIR/target/keep"
  ln -s "$BATS_TEST_TMPDIR/target" "$REGISTRY_DIR/link"
  registry_prune self
  [ -e "$BATS_TEST_TMPDIR/target/keep" ]
}

@test "registry_id: refuses a hostname that isn't a plain name" {
  HOSTNAME=abc123 run registry_id
  [ "$output" = abc123 ]
  HOSTNAME=../x run registry_id
  [ "$status" -ne 0 ]
}
