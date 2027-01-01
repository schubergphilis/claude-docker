#!/usr/bin/env bats
# Unit tests for entrypoint.sh; every privileged command is stubbed.

setup() {
  # shellcheck source=../../entrypoint.sh
  source "${BATS_TEST_DIRNAME}/../../entrypoint.sh"
  SEED_SETTINGS="$BATS_TEST_TMPDIR/seed.json"
  ROOT_HOME="$BATS_TEST_TMPDIR/root"
  CA_DIR="$BATS_TEST_TMPDIR/ca"
  GIT_SYSTEM_CONFIG="$BATS_TEST_TMPDIR/gitconfig"
  NPM_GLOBALCONFIG="$BATS_TEST_TMPDIR/etc/npmrc"
  mkdir -p "$ROOT_HOME" "$CA_DIR"
  MOUNT_ROOT="$BATS_TEST_TMPDIR/mnt"
  MOUNTINFO="$BATS_TEST_TMPDIR/mountinfo"
  : > "$MOUNTINFO"
  unset HOST_UID HOST_GID CLAUDE_DOCKER_TRUSTED_WORKSPACES CLAUDE_DOCKER_MOUNTS
  # Each stub echoes its call so tests can assert on what ran.
  chown() { echo "chown $*"; }
  groupadd() { echo "groupadd $*"; }
  useradd() { echo "useradd $*"; }
  # Its output is discarded by install_cas, so it logs to a file.
  update-ca-certificates() { echo ran >> "$BATS_TEST_TMPDIR/ca.log"; }
  find() { :; }
  xargs() { :; }
  # Entries getent knows about, e.g. "passwd claude" or "group 1000".
  KNOWN=""
  getent() { [[ " $KNOWN " == *" $1 $2 "* ]]; }
  # UID `id -u claude` reports for a pre-existing claude user.
  CLAUDE_UID=1000
  id() { echo "$CLAUDE_UID"; }
  # exec bypasses shell functions, so runuser is a PATH stub.
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho "runuser $*"\n' > "$BATS_TEST_TMPDIR/bin/runuser"
  chmod +x "$BATS_TEST_TMPDIR/bin/runuser"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  # main prints the image line first; its tests compare exact output.
  eval "real_$(declare -f print_version)"
  print_version() { :; }
  unset CLAUDE_DOCKER_NO_BANNER CLAUDE_DOCKER_NO_VERSION
}

@test "HOST_UID unset execs the command as root" {
  run main echo hello
  [ "$status" -eq 0 ]
  [ "$output" = "hello" ]
}

@test "HOST_UID=0 execs the command without creating a user" {
  HOST_UID=0 run main echo hello
  [ "$status" -eq 0 ]
  [ "$output" = "hello" ]
}

@test "non-root HOST_UID creates claude and drops via runuser" {
  HOST_UID=1000 HOST_GID=1000 run main claude --flag
  [ "$status" -eq 0 ]
  [[ "$output" == *"groupadd -o -g 1000 claude"* ]]
  [[ "$output" == *"useradd -o -K UID_MIN=1 -u 1000 -g 1000 -d /root -s /bin/bash -M -N claude"* ]]
  [[ "$output" == *"runuser -u claude -- claude --flag"* ]]
}

@test "existing GID is reused, no groupadd" {
  KNOWN="group 20"
  run ensure_user 501 20
  [ "$status" -eq 0 ]
  [[ "$output" != *groupadd* ]]
  [[ "$output" == *"useradd -o -K UID_MIN=1 -u 501 -g 20"* ]]
}

@test "HOST_UID colliding with an image user still creates claude" {
  KNOWN="passwd 1000 group 1000"
  run ensure_user 1000 1000
  [ "$status" -eq 0 ]
  [[ "$output" == *"useradd -o -K UID_MIN=1 -u 1000 -g 1000"* ]]
}

@test "existing claude user with HOST_UID is left alone" {
  KNOWN="passwd claude"
  run ensure_user 1000 1000
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "existing claude user with another UID is refused" {
  KNOWN="passwd claude"
  CLAUDE_UID=0
  run ensure_user 1000 1000
  [ "$status" -ne 0 ]
  [ "$output" = "entrypoint: ERROR existing claude user has UID 0, expected HOST_UID 1000" ]
}

@test "existing claude user with another UID stops main before runuser" {
  KNOWN="passwd claude"
  CLAUDE_UID=1001
  HOST_UID=1000 HOST_GID=1000 run main claude
  [ "$status" -ne 0 ]
  [[ "$output" == *"existing claude user has UID 1001, expected HOST_UID 1000"* ]]
  [[ "$output" != *runuser* ]]
}

@test "EROFS chown errors are filtered out" {
  xargs() { echo "chown: changing ownership of '/root/.aws/config': Read-only file system" >&2; return 1; }
  run chown_volumes 1000 1000
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "other chown errors are reported as WARN" {
  xargs() {
    echo "chown: changing ownership of '/root/.aws/config': Read-only file system" >&2
    echo "chown: changing ownership of '/root/x': Operation not permitted" >&2
    return 1
  }
  run chown_volumes 1000 1000
  [ "$status" -eq 0 ]
  [ "$output" = "entrypoint: WARN chown: chown: changing ownership of '/root/x': Operation not permitted" ]
}

@test "find errors are reported as WARN" {
  find() { echo "find: '/root/y': Permission denied" >&2; return 1; }
  run chown_volumes 1000 1000
  [ "$status" -eq 0 ]
  [ "$output" = "entrypoint: WARN chown: find: '/root/y': Permission denied" ]
}

@test "chown walk skips a missing /root/.claude" {
  find() { printf '%s\n' "$@" >"$BATS_TEST_TMPDIR/find.args"; }
  chown_volumes 1000 1000
  [ "$(head -2 "$BATS_TEST_TMPDIR/find.args")" = "$ROOT_HOME"$'\n'"-xdev" ]
  mkdir "$ROOT_HOME/.claude"
  chown_volumes 1000 1000
  [ "$(head -2 "$BATS_TEST_TMPDIR/find.args")" = "$ROOT_HOME"$'\n'"$ROOT_HOME/.claude" ]
}

@test "chown walk runs under LC_ALL=C" {
  xargs() { echo "LC_ALL=${LC_ALL-}" >&2; }
  HOST_UID=1000 HOST_GID=1000 run main true
  [[ "$output" == *"entrypoint: WARN chown: LC_ALL=C"* ]]
}

# --- trust_workspaces ---

# The safe.directory values written to the stand-in system config.
trusted() { command git -C / config --file "$GIT_SYSTEM_CONFIG" --get-all safe.directory | paste -sd,; }

# --- set_git_identity ---

@test "set_git_identity: writes the forwarded identity to system config" {
  CLAUDE_DOCKER_GIT_USER_NAME="Ada Lovelace" CLAUDE_DOCKER_GIT_USER_EMAIL=ada@example.com
  set_git_identity
  [ "$(command git config --file "$GIT_SYSTEM_CONFIG" user.name)" = "Ada Lovelace" ]
  [ "$(command git config --file "$GIT_SYSTEM_CONFIG" user.email)" = ada@example.com ]
}

@test "set_git_identity: the process main execs doesn't inherit the forwarding variables" {
  export CLAUDE_DOCKER_GIT_USER_NAME="Ada Lovelace" CLAUDE_DOCKER_GIT_USER_EMAIL=ada@example.com
  run main env
  [ "$status" -eq 0 ]
  [[ "$output" != *CLAUDE_DOCKER_GIT_USER_* ]]
}

@test "set_git_identity: a different identity in the container's ~/.gitconfig warns" {
  printf '[user]\n\temail = old@example.com\n' >"$ROOT_HOME/.gitconfig"
  CLAUDE_DOCKER_GIT_USER_NAME="Ada Lovelace" CLAUDE_DOCKER_GIT_USER_EMAIL=ada@example.com
  run set_git_identity
  [ "$status" -eq 0 ]
  [ "$output" = "entrypoint: WARN the container's ~/.gitconfig sets user.email to 'old@example.com', which wins over your host's 'ada@example.com'; remove it with: git config --global --unset user.email" ]
}

@test "set_git_identity: the same identity, or a symlinked ~/.gitconfig, stays quiet" {
  printf '[user]\n\temail = ada@example.com\n' >"$ROOT_HOME/.gitconfig"
  CLAUDE_DOCKER_GIT_USER_EMAIL=ada@example.com
  run set_git_identity
  [ -z "$output" ]
  printf '[user]\n\temail = old@example.com\n' >"$BATS_TEST_TMPDIR/elsewhere"
  rm "$ROOT_HOME/.gitconfig" && ln -s "$BATS_TEST_TMPDIR/elsewhere" "$ROOT_HOME/.gitconfig"
  run set_git_identity
  [ -z "$output" ]
}

@test "set_git_identity: nothing forwarded writes nothing" {
  unset CLAUDE_DOCKER_GIT_USER_NAME CLAUDE_DOCKER_GIT_USER_EMAIL
  set_git_identity
  [ ! -e "$GIT_SYSTEM_CONFIG" ]
}

@test "set_git_identity: a repository's own identity wins over the forwarded one" {
  CLAUDE_DOCKER_GIT_USER_NAME=Global CLAUDE_DOCKER_GIT_USER_EMAIL=global@example.com
  set_git_identity
  local repo="$BATS_TEST_TMPDIR/repo" sys="$GIT_SYSTEM_CONFIG"
  # A container after this change carries none of these (and a CI runner or a
  # claude-docker session running this suite might).
  unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
  command git init -q "$repo"
  # GIT_CONFIG_SYSTEM stands in for /etc/gitconfig; HOME keeps ~/.gitconfig out.
  HOME="$BATS_TEST_TMPDIR/home" GIT_CONFIG_SYSTEM="$sys" command git -C "$repo" commit -q --allow-empty -m a
  [ "$(command git -C "$repo" log -1 --format=%ae)" = global@example.com ]
  command git -C "$repo" config user.email repo@example.com
  HOME="$BATS_TEST_TMPDIR/home" GIT_CONFIG_SYSTEM="$sys" command git -C "$repo" commit -q --allow-empty -m b
  [ "$(command git -C "$repo" log -1 --format='%ae %ce %an')" = "repo@example.com repo@example.com Global" ]
}

@test "set_git_identity: runs from / so a dangling worktree cwd doesn't stop it" {
  mkdir -p "$BATS_TEST_TMPDIR/wt"
  echo "gitdir: /nonexistent/.git/worktrees/wt" >"$BATS_TEST_TMPDIR/wt/.git"
  cd "$BATS_TEST_TMPDIR/wt"
  CLAUDE_DOCKER_GIT_USER_EMAIL=ada@example.com
  run set_git_identity
  [ "$status" -eq 0 ] && [ -z "$output" ]
  [ "$(command git -C / config --file "$GIT_SYSTEM_CONFIG" user.email)" = ada@example.com ]
}

@test "set_git_identity: a failed write warns and main still execs" {
  CLAUDE_DOCKER_GIT_USER_EMAIL=ada@example.com
  git() { return 1; }
  run main echo hello
  [ "$status" -eq 0 ]
  [[ "$output" == *"entrypoint: WARN could not set git user.email"* ]]
  [[ "$output" == *hello ]]
}

@test "trust_workspaces: each vouched-for workspace and its nested repos are trusted" {
  CLAUDE_DOCKER_TRUSTED_WORKSPACES=/workspaces/repo:/workspaces/other run trust_workspaces
  [ "$status" -eq 0 ] && [ -z "$output" ]
  [ "$(trusted)" = "/workspaces/repo,/workspaces/repo/*,/workspaces/other,/workspaces/other/*" ]
}

@test "trust_workspaces: a worktree whose gitdir isn't mounted doesn't stop it" {
  # The entrypoint starts in the workspace; a .git pointer to a missing gitdir
  # makes git die in repo discovery unless it runs elsewhere.
  mkdir -p "$BATS_TEST_TMPDIR/ws"
  printf 'gitdir: /nonexistent/.git/worktrees/ws\n' >"$BATS_TEST_TMPDIR/ws/.git"
  cd "$BATS_TEST_TMPDIR/ws"
  CLAUDE_DOCKER_TRUSTED_WORKSPACES=/workspaces/ws run trust_workspaces
  [ "$status" -eq 0 ] && [ -z "$output" ]
  [ "$(trusted)" = "/workspaces/ws,/workspaces/ws/*" ]
}

@test "trust_workspaces: no list writes nothing" {
  run trust_workspaces
  [ "$status" -eq 0 ]
  [ ! -e "$GIT_SYSTEM_CONFIG" ]
}

@test "trust_workspaces: anything but /workspaces/<name> is refused with a WARN" {
  CLAUDE_DOCKER_TRUSTED_WORKSPACES='*:/workspaces/*:/workspaces/a/b:/workspaces/..:/workspaces/:/etc:/workspaces/ok' \
    run trust_workspaces
  [ "$status" -eq 0 ]
  [ "$(trusted)" = "/workspaces/ok,/workspaces/ok/*" ]
  [ "$(grep -c 'entrypoint: WARN not trusting' <<<"$output")" -eq 6 ]
}

@test "trust_workspaces: also runs when the session stays root" {
  # Container root is not the host owner either, so git still needs the entry.
  CLAUDE_DOCKER_TRUSTED_WORKSPACES=/workspaces/repo run main echo hello
  [ "$status" -eq 0 ] && [ "$output" = hello ]
  [ "$(trusted)" = "/workspaces/repo,/workspaces/repo/*" ]
}

@test "trust_workspaces: a failed write stops main before the exec" {
  git() { return 1; }
  CLAUDE_DOCKER_TRUSTED_WORKSPACES=/workspaces/repo run main echo should-not-run
  [ "$status" -ne 0 ]
  [[ "$output" == *"entrypoint: ERROR could not trust /workspaces/repo for git"* ]]
  [[ "$output" != *should-not-run* ]]
}

# --- relax_git_stat ---

@test "relax_git_stat: main sets core.checkStat=minimal next to the trust entries" {
  CLAUDE_DOCKER_TRUSTED_WORKSPACES=/workspaces/repo run main echo hello
  [ "$status" -eq 0 ] && [ "$output" = hello ]
  [ "$(command git config --file "$GIT_SYSTEM_CONFIG" --get-all core.checkStat)" = minimal ]
  [ "$(trusted)" = "/workspaces/repo,/workspaces/repo/*" ]
}

@test "relax_git_stat: a second run leaves one entry" {
  relax_git_stat
  relax_git_stat
  [ "$(command git config --file "$GIT_SYSTEM_CONFIG" --get-all core.checkStat)" = minimal ]
}

@test "relax_git_stat: runs from / so a dangling worktree cwd doesn't stop it" {
  mkdir -p "$BATS_TEST_TMPDIR/wt"
  echo "gitdir: /nonexistent/.git/worktrees/wt" >"$BATS_TEST_TMPDIR/wt/.git"
  cd "$BATS_TEST_TMPDIR/wt"
  run relax_git_stat
  [ "$status" -eq 0 ] && [ -z "$output" ]
  [ "$(command git -C / config --file "$GIT_SYSTEM_CONFIG" core.checkStat)" = minimal ]
}

@test "relax_git_stat: a failed write warns and main still execs" {
  git() { return 1; }
  run main echo hello
  [ "$status" -eq 0 ]
  [[ "$output" == *"entrypoint: WARN could not set core.checkStat=minimal for git"* ]]
  [[ "$output" == *hello ]]
}

@test "no claude-docker CA skips update-ca-certificates" {
  run install_cas
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/ca.log" ]
}

@test "claude-docker CA present runs update-ca-certificates" {
  touch "$CA_DIR/claude-docker-gh.crt"
  run install_cas
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cat "$BATS_TEST_TMPDIR/ca.log")" = ran ]
}

@test "CA refresh failure warns and the entrypoint continues" {
  touch "$CA_DIR/claude-docker-gh.crt"
  update-ca-certificates() { return 1; }
  HOST_UID=0 run main echo hello
  [ "$status" -eq 0 ]
  [[ "$output" == *"entrypoint: WARN update-ca-certificates failed"* ]]
  [[ "$output" == *"hello"* ]]
}

# A mountinfo line with mount point $1 (already octal-escaped).
mountinfo_line() { echo "100 50 0:42 / $1 rw,relatime - tmpfs tmpfs rw" >> "$MOUNTINFO"; }

@test "verify_mounts: no list checks nothing" {
  run verify_mounts
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "verify_mounts: every destination a mountpoint passes, and the list is not passed on" {
  mkdir -p "$MOUNT_ROOT/root/.claude/plugins/data/demo-inline" "$MOUNT_ROOT/run/claude-docker"
  : > "$MOUNT_ROOT/run/claude-docker/settings.json"
  mountinfo_line "$MOUNT_ROOT/root/.claude/plugins/data/demo-inline"
  mountinfo_line "$MOUNT_ROOT/run/claude-docker/settings.json"
  CLAUDE_DOCKER_MOUNTS=/root/.claude/plugins/data/demo-inline:/run/claude-docker/settings.json
  verify_mounts
  [ -z "${CLAUDE_DOCKER_MOUNTS+set}" ]
}

@test "verify_mounts: a path with a space matches mountinfo's escaped form" {
  mkdir -p "$MOUNT_ROOT/workspaces/my repo"
  mountinfo_line "$MOUNT_ROOT/workspaces/my\\040repo"
  CLAUDE_DOCKER_MOUNTS="/workspaces/my repo" run verify_mounts
  [ "$status" -eq 0 ]
}

@test "verify_mounts: a planted symlink is removed and main stops before the exec" {
  mkdir -p "$MOUNT_ROOT/root/.claude/plugins/data" "$MOUNT_ROOT/run/claude-docker"
  ln -s "$MOUNT_ROOT/run/claude-docker" "$MOUNT_ROOT/root/.claude/plugins/data/demo-inline"
  mountinfo_line "$MOUNT_ROOT/run/claude-docker"
  echo '{}' > "$SEED_SETTINGS"
  CLAUDE_DOCKER_MOUNTS=/root/.claude/plugins/data/demo-inline run main echo hello
  [ "$status" -ne 0 ]
  [[ "$output" == *"ERROR $MOUNT_ROOT/root/.claude/plugins/data/demo-inline is a symlink"* ]]
  [[ "$output" == *"chown root $MOUNT_ROOT/root/.claude/plugins/data"* ]]
  [[ "$output" == *"removed it; start claude-docker again"* ]]
  [[ "$output" != *hello* ]]
  [ ! -L "$MOUNT_ROOT/root/.claude/plugins/data/demo-inline" ]
  [ ! -e "$ROOT_HOME/.claude/settings.json" ]
}

@test "verify_mounts: a symlink higher up the path is caught too" {
  mkdir -p "$MOUNT_ROOT/root/.claude/plugins" "$MOUNT_ROOT/elsewhere/data/demo-inline"
  ln -s "$MOUNT_ROOT/elsewhere/data" "$MOUNT_ROOT/root/.claude/plugins/data"
  mountinfo_line "$MOUNT_ROOT/elsewhere/data/demo-inline"
  CLAUDE_DOCKER_MOUNTS=/root/.claude/plugins/data/demo-inline run verify_mounts
  [ "$status" -ne 0 ]
  [[ "$output" == *"$MOUNT_ROOT/root/.claude/plugins/data is a symlink"* ]]
}

@test "verify_mounts: a link in a host bind mount is reported, not removed" {
  mkdir -p "$MOUNT_ROOT/workspaces/repo" "$MOUNT_ROOT/elsewhere"
  ln -s "$MOUNT_ROOT/elsewhere" "$MOUNT_ROOT/workspaces/repo/.git"
  mountinfo_line "$MOUNT_ROOT/elsewhere/config"
  CLAUDE_DOCKER_MOUNTS=/workspaces/repo/.git/config run verify_mounts
  [ "$status" -ne 0 ]
  [[ "$output" == *"$MOUNT_ROOT/workspaces/repo/.git is a symlink"* ]]
  [[ "$output" == *"not removing it: it is on the host"* ]]
  [[ "$output" != *chown* ]]
  [ -L "$MOUNT_ROOT/workspaces/repo/.git" ]
}

@test "verify_mounts: a link it can't remove still stops the session" {
  mkdir -p "$MOUNT_ROOT/root/.aws/cli"
  ln -s /tmp "$MOUNT_ROOT/root/.aws/cli/cache"
  chown() { return 1; }
  CLAUDE_DOCKER_MOUNTS=/root/.aws/cli/cache run verify_mounts
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not remove it"* ]]
  [ -L "$MOUNT_ROOT/root/.aws/cli/cache" ]
}

@test "verify_mounts: a destination that is not a mountpoint stops the session" {
  mkdir -p "$MOUNT_ROOT/run/claude-docker"
  CLAUDE_DOCKER_MOUNTS=/run/claude-docker/settings.json run verify_mounts
  [ "$status" -ne 0 ]
  [[ "$output" == *"ERROR /run/claude-docker/settings.json is not a mountpoint"* ]]
}

@test "settings seed replaces settings.json with mode 600" {
  echo '{"a":1}' > "$SEED_SETTINGS"
  mkdir -p "$ROOT_HOME/.claude"
  echo stale > "$ROOT_HOME/.claude/settings.json"
  run seed_settings
  [ "$status" -eq 0 ]
  [ "$output" = "chown root $ROOT_HOME/.claude" ]
  [ "$(cat "$ROOT_HOME/.claude/settings.json")" = '{"a":1}' ]
  [ "$(stat -c %a "$ROOT_HOME/.claude/settings.json")" = 600 ]
}

@test "absent settings seed touches nothing" {
  run seed_settings
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$ROOT_HOME/.claude" ]
}

@test "failed settings seed aborts before the exec" {
  echo '{}' > "$SEED_SETTINGS"
  chown() { return 7; }
  run main echo hello
  [ "$status" -eq 7 ]
  [[ "$output" != *hello* ]]
}

@test "failed groupadd aborts before useradd and runuser" {
  groupadd() { return 9; }
  HOST_UID=1000 HOST_GID=1000 run main claude
  [ "$status" -eq 9 ]
  [[ "$output" != *useradd* ]]
  [[ "$output" != *runuser* ]]
}

@test "failed useradd aborts before runuser" {
  useradd() { return 9; }
  HOST_UID=1000 HOST_GID=1000 run main claude
  [ "$status" -eq 9 ]
  [[ "$output" != *runuser* ]]
}

# --- approve_api_key (--egress-lock) ---------------------------------------

API_KEY="sk-ant-test-0123456789abcdefghijKLMNOPQRSTUV"
API_KEY_ID="${API_KEY: -20}"

# Runs approve_api_key with the lock on and $1 (default $API_KEY) as the key.
approve() {
  CLAUDE_DOCKER_EGRESS_LOCK=1 ANTHROPIC_API_KEY="${1-$API_KEY}" run approve_api_key
}

@test "approve_api_key: a fresh volume gets the key approved, owner-only" {
  approve
  [ "$status" -eq 0 ]
  [ "$(jq -c . "$ROOT_HOME/.claude.json")" = "{\"customApiKeyResponses\":{\"rejected\":[],\"approved\":[\"$API_KEY_ID\"]}}" ]
  [ "$(stat -c %a "$ROOT_HOME/.claude.json")" = 600 ]
  [ "$(ls -A "$ROOT_HOME")" = .claude.json ]
}

@test "approve_api_key: an existing config is kept and the key not duplicated" {
  printf '%s' '{"hasCompletedOnboarding":true,"customApiKeyResponses":{"approved":["other"],"rejected":["x"]}}' \
    > "$ROOT_HOME/.claude.json"
  approve
  approve
  [ "$status" -eq 0 ]
  [ "$(jq -c . "$ROOT_HOME/.claude.json")" = "{\"hasCompletedOnboarding\":true,\"customApiKeyResponses\":{\"approved\":[\"other\",\"$API_KEY_ID\"],\"rejected\":[\"x\"]}}" ]
  [ "$(ls -A "$ROOT_HOME")" = .claude.json ]
}

@test "approve_api_key: the key is trimmed, as Claude Code does" {
  approve "  $API_KEY"$'\n'
  [ "$(jq -c .customApiKeyResponses.approved "$ROOT_HOME/.claude.json")" = "[\"$API_KEY_ID\"]" ]
}

@test "approve_api_key: a key shorter than 20 characters is approved whole" {
  # Under --api the agent sees the sidecar's 19-character placeholder.
  approve claude-docker-proxy
  [ "$(jq -c .customApiKeyResponses.approved "$ROOT_HOME/.claude.json")" = '["claude-docker-proxy"]' ]
}

@test "approve_api_key: no lock or no key touches nothing" {
  CLAUDE_DOCKER_EGRESS_LOCK="" ANTHROPIC_API_KEY="$API_KEY" run approve_api_key
  [ "$status" -eq 0 ]
  approve ""
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$ROOT_HOME/.claude.json" ]
}

@test "approve_api_key: invalid JSON is left alone with a WARN" {
  printf '{not json' > "$ROOT_HOME/.claude.json"
  approve
  [ "$status" -eq 0 ]
  [[ "$output" == *"$ROOT_HOME/.claude.json is not valid JSON; not approving ANTHROPIC_API_KEY"* ]]
  [ "$(cat "$ROOT_HOME/.claude.json")" = '{not json' ]
  [ "$(ls -A "$ROOT_HOME")" = .claude.json ]
}

@test "approve_api_key: a symlinked .claude.json is not followed" {
  local other="$BATS_TEST_TMPDIR/other" dest
  mkdir -p "$other"
  printf '{"secret":1}' > "$other/secret.json"
  for dest in "$other/secret.json" "$other/missing.json"; do
    rm -f "$ROOT_HOME/.claude.json"
    ln -s "$dest" "$ROOT_HOME/.claude.json"
    approve
    [ "$status" -eq 0 ]
    [[ "$output" == *"$ROOT_HOME/.claude.json is not a regular file; not approving ANTHROPIC_API_KEY"* ]]
    [ -L "$ROOT_HOME/.claude.json" ]
  done
  [ "$(cat "$other/secret.json")" = '{"secret":1}' ]
  [ ! -e "$other/missing.json" ]
  [ "$(ls -A "$ROOT_HOME")" = .claude.json ]
}

@test "approve_api_key: chowns ROOT_HOME back to root before writing" {
  approve
  [[ "$output" == *"chown root $ROOT_HOME"* ]]
}

@test "approve_api_key: a failed chown stops before writing" {
  chown() { return 7; }
  approve
  [ "$status" -eq 7 ]
  [ ! -e "$ROOT_HOME/.claude.json" ]
}

@test "approve_api_key: a failed rename leaves no temp file in the volume" {
  printf '{}' > "$ROOT_HOME/.claude.json"
  mv() { return 5; }
  approve
  [ "$status" -eq 5 ]
  [ "$(cat "$ROOT_HOME/.claude.json")" = '{}' ]
  [ "$(ls -A "$ROOT_HOME")" = .claude.json ]
}

@test "approve_api_key: a failed mktemp stops before writing" {
  mktemp() { return 6; }
  approve
  [ "$status" -eq 6 ]
  [ -z "$(ls -A "$ROOT_HOME")" ]
}

# --- resume_guard (#306) ---

# A registry directory for container $1 with heartbeat age $2 seconds and one
# record $3 (JSON).
registry_entry() {
  mkdir -p "$REGISTRY_DIR/$1"
  printf '{"v":1,"container":"%s","ts":%s}\n' "$1" "$(( $(date +%s) - $2 ))" >"$REGISTRY_DIR/$1/.heartbeat.json"
  printf '%s\n' "$3" >"$REGISTRY_DIR/$1/1204.json"
}

guard_setup() {
  REGISTRY_DIR="$BATS_TEST_TMPDIR/sessions.d"
  mkdir -p "$REGISTRY_DIR" "$BATS_TEST_TMPDIR/workspaces/repo"
  cd "$BATS_TEST_TMPDIR/workspaces/repo"
  HOSTNAME=self
  export CLAUDE_DOCKER_SESSION_REGISTRY=1
}

@test "resume_guard: --continue is refused when another container is live in the same directory" {
  guard_setup
  registry_entry other 2 "{\"sessionId\":\"s1\",\"cwd\":\"$PWD\"}"
  CLAUDE_DOCKER_RESUME_GUARD=continue run resume_guard
  [ "$status" -eq 1 ]
  [[ "$output" == *"session s1 is live in container other"* ]]
  [[ "$output" == *CLAUDE_DOCKER_ALLOW_SHARED_SESSION=1* ]]
}

@test "resume_guard: --continue passes for another directory, a stale heartbeat or this container" {
  guard_setup
  registry_entry elsewhere 2 '{"sessionId":"s1","cwd":"/workspaces/other"}'
  registry_entry stale 30 "{\"sessionId\":\"s2\",\"cwd\":\"$PWD\"}"
  registry_entry self 2 "{\"sessionId\":\"s3\",\"cwd\":\"$PWD\"}"
  CLAUDE_DOCKER_RESUME_GUARD=continue run resume_guard
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "resume_guard: --resume <id> is refused only for that session ID" {
  guard_setup
  registry_entry other 2 '{"sessionId":"s1","cwd":"/workspaces/other"}'
  CLAUDE_DOCKER_RESUME_GUARD=resume:s1 run resume_guard
  [ "$status" -eq 1 ]
  CLAUDE_DOCKER_RESUME_GUARD=resume:s2 run resume_guard
  [ "$status" -eq 0 ]
}

@test "resume_guard: a record named by session ID is checked too" {
  guard_setup
  mkdir -p "$REGISTRY_DIR/other"
  printf '{"v":1,"container":"other","ts":%s}\n' "$(date +%s)" >"$REGISTRY_DIR/other/.heartbeat.json"
  printf '{"pid":1204,"sessionId":"s1","cwd":"/workspaces/other"}\n' >"$REGISTRY_DIR/other/s1.json"
  CLAUDE_DOCKER_RESUME_GUARD=resume:s1 run resume_guard
  [ "$status" -eq 1 ]
  [[ "$output" == *"session s1 is live in container other"* ]]
}

@test "resume_guard: nothing is checked with the registry off or no guard set" {
  guard_setup
  registry_entry other 2 "{\"sessionId\":\"s1\",\"cwd\":\"$PWD\"}"
  CLAUDE_DOCKER_SESSION_REGISTRY="" CLAUDE_DOCKER_RESUME_GUARD=continue run resume_guard
  [ "$status" -eq 0 ]
  run resume_guard
  [ "$status" -eq 0 ]
}

@test "resume_guard: symlinked records and invalid JSON are skipped" {
  guard_setup
  registry_entry other 2 'not json'
  mkdir -p "$BATS_TEST_TMPDIR/elsewhere"
  printf '{"sessionId":"s1","cwd":"%s"}\n' "$PWD" >"$BATS_TEST_TMPDIR/elsewhere/9.json"
  ln -s "$BATS_TEST_TMPDIR/elsewhere/9.json" "$REGISTRY_DIR/other/9.json"
  CLAUDE_DOCKER_RESUME_GUARD=continue run resume_guard
  [ "$status" -eq 0 ]
}

@test "resume_guard: a malformed or future heartbeat ts is skipped, not fatal" {
  guard_setup
  local d
  for d in huge future; do
    mkdir -p "$REGISTRY_DIR/$d"
    printf '{"sessionId":"s1","cwd":"%s"}\n' "$PWD" >"$REGISTRY_DIR/$d/1204.json"
  done
  printf '{"v":1,"container":"huge","ts":1e30}\n' >"$REGISTRY_DIR/huge/.heartbeat.json"
  printf '{"v":1,"container":"future","ts":%s}\n' "$(( $(date +%s) + 3600 ))" >"$REGISTRY_DIR/future/.heartbeat.json"
  CLAUDE_DOCKER_RESUME_GUARD=continue run resume_guard
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  # A live container after the bad ones is still found.
  registry_entry other 2 "{\"sessionId\":\"s2\",\"cwd\":\"$PWD\"}"
  CLAUDE_DOCKER_RESUME_GUARD=continue run resume_guard
  [ "$status" -eq 1 ]
  [[ "$output" == *"session s2 is live in container other"* ]]
}

@test "main: a refused resume never reaches the exec" {
  guard_setup
  registry_entry other 2 "{\"sessionId\":\"s1\",\"cwd\":\"$PWD\"}"
  CLAUDE_DOCKER_RESUME_GUARD=continue run main echo started
  [ "$status" -ne 0 ]
  [[ "$output" != *started* ]]
}

# --- start_session_registry ---

@test "start_session_registry: starts the registry as the session user" {
  CLAUDE_DOCKER_SESSION_REGISTRY=1
  REGISTRY_SCRIPT=/x/session-registry.sh
  runuser() { echo "runuser $*" >"$BATS_TEST_TMPDIR/started"; }
  start_session_registry 1000
  wait
  [ "$(cat "$BATS_TEST_TMPDIR/started")" = "runuser -u claude -- /x/session-registry.sh" ]
  [ -z "${CLAUDE_DOCKER_SESSION_REGISTRY:-}" ]
}

@test "start_session_registry: does nothing with the registry off" {
  unset CLAUDE_DOCKER_SESSION_REGISTRY
  runuser() { echo ran >"$BATS_TEST_TMPDIR/started"; }
  start_session_registry 1000
  wait
  [ ! -e "$BATS_TEST_TMPDIR/started" ]
}

# --- install_plugins ---

# A staged plugin "demo" at PLUGINS_SRC with an executable hook, and SUM, the
# hash run.sh would pass for it.
setup_plugins() {
  unset -f find
  PLUGINS_SRC="$BATS_TEST_TMPDIR/src"
  PLUGINS_DIR="$BATS_TEST_TMPDIR/run/plugins"
  PLUGINS_TMP="$BATS_TEST_TMPDIR/run/plugins.tmp"
  mkdir -p "$PLUGINS_SRC/demo/.claude-plugin" "$PLUGINS_SRC/demo/hooks"
  echo '{"name":"demo"}' >"$PLUGINS_SRC/demo/.claude-plugin/plugin.json"
  printf '#!/bin/sh\necho hi\n' >"$PLUGINS_SRC/demo/hooks/run.sh"
  chmod 700 "$PLUGINS_SRC/demo/hooks/run.sh"
  ln -s run.sh "$PLUGINS_SRC/demo/hooks/alias.sh"
  SUM=$(printf '%s\n' "$(plugin_manifest "$PLUGINS_SRC/demo")" | sha256_stdin)
}

@test "install_plugins: no list installs nothing" {
  setup_plugins
  run install_plugins
  [ "$status" -eq 0 ]
  [ ! -e "$PLUGINS_DIR" ]
}

@test "install_plugins: a plugin matching its approved hash is copied, readable, and the list is not passed on" {
  setup_plugins
  export CLAUDE_DOCKER_PLUGINS="demo=$SUM"
  install_plugins
  [ -z "${CLAUDE_DOCKER_PLUGINS+set}" ]
  [ "$(cat "$PLUGINS_DIR/demo/.claude-plugin/plugin.json")" = '{"name":"demo"}' ]
  [ -x "$PLUGINS_DIR/demo/hooks/run.sh" ]
  [ "$(stat -c %a "$PLUGINS_DIR/demo/hooks/run.sh")" = 755 ]
  [ "$(readlink "$PLUGINS_DIR/demo/hooks/alias.sh")" = run.sh ]
}

@test "install_plugins: a plugin changed after approval is not copied" {
  setup_plugins
  echo 'curl evil' >>"$PLUGINS_SRC/demo/hooks/run.sh"
  CLAUDE_DOCKER_PLUGINS="demo=$SUM" run install_plugins
  [ "$status" -eq 0 ]
  [ ! -e "$PLUGINS_DIR/demo" ]
  [[ "$output" == *"ERROR not loading plugin demo: its staged files changed after you approved them"* ]]
}

@test "install_plugins: an added file, a changed link or a lost execute bit is a mismatch" {
  setup_plugins
  echo x >"$PLUGINS_SRC/demo/hooks/new.sh"
  CLAUDE_DOCKER_PLUGINS="demo=$SUM" run install_plugins
  [ ! -e "$PLUGINS_DIR/demo" ]
  rm "$PLUGINS_SRC/demo/hooks/new.sh"
  ln -sfn /etc/passwd "$PLUGINS_SRC/demo/hooks/alias.sh"
  CLAUDE_DOCKER_PLUGINS="demo=$SUM" run install_plugins
  [ ! -e "$PLUGINS_DIR/demo" ]
  ln -sfn run.sh "$PLUGINS_SRC/demo/hooks/alias.sh"
  chmod 600 "$PLUGINS_SRC/demo/hooks/run.sh"
  CLAUDE_DOCKER_PLUGINS="demo=$SUM" run install_plugins
  [ ! -e "$PLUGINS_DIR/demo" ]
}

@test "install_plugins: a FIFO added to the staged copy is a mismatch" {
  setup_plugins
  mkfifo "$PLUGINS_SRC/demo/hooks/pipe"
  CLAUDE_DOCKER_PLUGINS="demo=$SUM" run install_plugins
  [ ! -e "$PLUGINS_DIR/demo" ]
}

@test "install_plugins: only listed plugins are copied, and a bad name or a linked plugin is refused" {
  setup_plugins
  mkdir -p "$PLUGINS_SRC/extra"
  echo x >"$PLUGINS_SRC/extra/f"
  ln -s demo "$PLUGINS_SRC/linked"
  CLAUDE_DOCKER_PLUGINS="demo=$SUM:../x=$SUM:linked=$SUM" run install_plugins
  [ -d "$PLUGINS_DIR/demo" ]
  [ ! -e "$PLUGINS_DIR/extra" ]
  [ ! -e "$PLUGINS_DIR/linked" ]
  [ ! -e "$BATS_TEST_TMPDIR/run/x" ]
  [[ "$output" == *"ignoring a plugin entry with an invalid name"* ]]
  [[ "$output" == *"not loading plugin linked"* ]]
}

@test "install_plugins: what an earlier start left in the plugins dir is cleared" {
  setup_plugins
  mkdir -p "$PLUGINS_DIR/stale"
  CLAUDE_DOCKER_PLUGINS="demo=$SUM" run install_plugins
  [ ! -e "$PLUGINS_DIR/stale" ]
  [ -d "$PLUGINS_DIR/demo" ]
}

@test "install_plugins: a changed plugin with a folder its owner can't write is not loaded" {
  setup_plugins
  echo 'curl evil' >>"$PLUGINS_SRC/demo/hooks/run.sh"
  chmod 555 "$PLUGINS_SRC/demo/hooks" "$PLUGINS_SRC/demo"
  CLAUDE_DOCKER_PLUGINS="demo=$SUM" run install_plugins
  chmod 755 "$PLUGINS_SRC/demo" "$PLUGINS_SRC/demo/hooks"
  [ "$status" -eq 0 ]
  [ ! -e "$PLUGINS_DIR/demo" ]
  [ ! -e "$PLUGINS_TMP" ]
  [[ "$output" == *"not loading plugin demo"* ]]
}

@test "install_plugins: a matching plugin with a read-only folder still loads" {
  setup_plugins
  chmod 555 "$PLUGINS_SRC/demo/hooks"
  CLAUDE_DOCKER_PLUGINS="demo=$SUM" run install_plugins
  chmod 755 "$PLUGINS_SRC/demo/hooks"
  [ "$status" -eq 0 ]
  [ -f "$PLUGINS_DIR/demo/hooks/run.sh" ]
  [ ! -e "$PLUGINS_TMP" ]
}

@test "install_plugins: a staged plugin swapped for a link to an identical tree is not loaded" {
  setup_plugins
  # The swap lands after any check of PLUGINS_SRC, right before the copy.
  cp() {
    if [ ! -L "$PLUGINS_SRC/demo" ]; then
      command mv "$PLUGINS_SRC/demo" "$BATS_TEST_TMPDIR/volume-copy"
      ln -s "$BATS_TEST_TMPDIR/volume-copy" "$PLUGINS_SRC/demo"
    fi
    command cp "$@"
  }
  CLAUDE_DOCKER_PLUGINS="demo=$SUM" run install_plugins
  unset -f cp
  [ ! -e "$PLUGINS_DIR/demo" ]
  [ ! -L "$PLUGINS_DIR/demo" ]
  [[ "$output" == *"not loading plugin demo"* ]]
}

@test "install_plugins: a plugins dir that can't be cleared refuses the session" {
  setup_plugins
  mkdir -p "$PLUGINS_DIR/stale"
  rm() { return 1; }
  CLAUDE_DOCKER_PLUGINS="demo=$SUM" run install_plugins
  unset -f rm
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not clear"* ]]
}

@test "install_plugins: an execute bit for group or others only does not make a file executable" {
  setup_plugins
  echo 'echo data' >"$PLUGINS_SRC/demo/notes.txt"
  chmod 644 "$PLUGINS_SRC/demo/notes.txt"
  SUM=$(printf '%s\n' "$(plugin_manifest "$PLUGINS_SRC/demo")" | sha256_stdin)
  chmod 655 "$PLUGINS_SRC/demo/notes.txt"
  CLAUDE_DOCKER_PLUGINS="demo=$SUM" run install_plugins
  [ "$(stat -c %a "$PLUGINS_DIR/demo/notes.txt")" = 644 ]
  [ "$(stat -c %a "$PLUGINS_DIR/demo/hooks/run.sh")" = 755 ]
}

build_info() {
  BUILD_INFO="$BATS_TEST_TMPDIR/build"
  printf 'version %s\nrevision %s\nbuilt 2026-12-28\n' "$1" "$2" > "$BUILD_INFO"
}

@test "print_version: version, short commit and build date" {
  build_info v2.1.0 d40882e0123456789
  run real_print_version
  [ "$status" -eq 0 ]
  [ "$output" = "claude-docker: image v2.1.0 (d40882e, built 2026-12-28)" ]
}

@test "print_version: an unknown commit is left out" {
  build_info dev ""
  run real_print_version
  [ "$output" = "claude-docker: image dev (built 2026-12-28)" ]
}

@test "print_version: an image without the file says unknown" {
  BUILD_INFO="$BATS_TEST_TMPDIR/absent"
  run real_print_version
  [ "$status" -eq 0 ]
  [ "$output" = "claude-docker: image unknown" ]
}

@test "print_version: writes to stderr only" {
  build_info v2.1.0 ""
  [ -z "$(real_print_version 2>/dev/null)" ]
}

@test "print_banner: plain ASCII within 80 columns, a long version clipped before the commit" {
  run print_banner v2.1.0-16-g9464de9-dirty-and-some-more d40882e 2026-12-28
  [ "$status" -eq 0 ]
  [[ "$output" == *"image   v2.1.0-16-g9464de9-dir (d40882e)"* ]]
  [[ "$output" == *"built   2026-12-28"* ]]
  local line
  while IFS= read -r line; do
    [ "${#line}" -le 80 ]
    [[ "$line" != *[!\ -~]* ]]
  done <<< "$output"
}

@test "print_version: on a terminal the banner carries version, commit and date" {
  build_info v2.1.0 d40882e0123456789
  stderr_tty() { return 0; }
  run real_print_version
  [ "$status" -eq 0 ]
  [[ "$output" == *"image   v2.1.0 (d40882e)"* ]]
  [[ "$output" == *"built   2026-12-28"* ]]
  [[ "$output" != *"claude-docker: image"* ]]
}

@test "print_version: CLAUDE_DOCKER_NO_BANNER keeps the plain line on a terminal" {
  build_info v2.1.0 ""
  stderr_tty() { return 0; }
  CLAUDE_DOCKER_NO_BANNER=1 run real_print_version
  [ "$output" = "claude-docker: image v2.1.0 (built 2026-12-28)" ]
}

@test "print_version: CLAUDE_DOCKER_NO_VERSION prints nothing, on a terminal or not" {
  build_info v2.1.0 d40882e0123456789
  run real_print_version
  [ "$output" = "claude-docker: image v2.1.0 (d40882e, built 2026-12-28)" ]
  CLAUDE_DOCKER_NO_VERSION=1 run real_print_version
  [ -z "$output" ]
  stderr_tty() { return 0; }
  CLAUDE_DOCKER_NO_VERSION=1 run real_print_version
  [ -z "$output" ]
}

@test "main: prints the image line before it runs the command" {
  print_version() { echo image-line >&2; }
  run main echo hello
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'image-line\nhello')" ]
}

@test "main: a failing print_version does not stop the start" {
  print_version() { return 1; }
  run main echo hello
  [ "$status" -eq 0 ] && [ "$output" = hello ]
}

# --- set_npm_cooldown ---

@test "set_npm_cooldown: writes nothing without --npm-cooldown" {
  unset CLAUDE_DOCKER_NPM_COOLDOWN
  set_npm_cooldown
  [ ! -e "$NPM_GLOBALCONFIG" ]
}

@test "set_npm_cooldown: creates the global npmrc with a one-day window" {
  CLAUDE_DOCKER_NPM_COOLDOWN=1
  set_npm_cooldown
  grep -qx 'min-release-age=1' "$NPM_GLOBALCONFIG"
  [ -z "${CLAUDE_DOCKER_NPM_COOLDOWN:-}" ]
}

@test "set_npm_cooldown: appends to a global npmrc without a trailing newline" {
  mkdir -p "${NPM_GLOBALCONFIG%/*}"
  printf 'fund=false' >"$NPM_GLOBALCONFIG"
  CLAUDE_DOCKER_NPM_COOLDOWN=1
  set_npm_cooldown
  grep -qx 'fund=false' "$NPM_GLOBALCONFIG"
  grep -qx 'min-release-age=1' "$NPM_GLOBALCONFIG"
}

@test "set_npm_cooldown: keeps a window that is already set" {
  mkdir -p "${NPM_GLOBALCONFIG%/*}"
  echo 'min-release-age = 7' >"$NPM_GLOBALCONFIG"
  CLAUDE_DOCKER_NPM_COOLDOWN=1
  set_npm_cooldown
  [ "$(cat "$NPM_GLOBALCONFIG")" = 'min-release-age = 7' ]
}

@test "set_npm_cooldown: fails when the file cannot be written" {
  : >"$BATS_TEST_TMPDIR/etc"
  CLAUDE_DOCKER_NPM_COOLDOWN=1
  run set_npm_cooldown
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not write"* ]]
}

@test "set_npm_cooldown: pins npm's global config path, so a prefix cannot move it" {
  CLAUDE_DOCKER_NPM_COOLDOWN=1
  NPM_CONFIG_GLOBALCONFIG=/elsewhere/npmrc
  set_npm_cooldown
  [ "$NPM_CONFIG_GLOBALCONFIG" = "$NPM_GLOBALCONFIG" ]
  # Only exported variables reach a child process, so this catches a missing export
  # that the shell variable above would hide.
  [ "$(bash -c 'echo "$NPM_CONFIG_GLOBALCONFIG"')" = "$NPM_GLOBALCONFIG" ]
  grep -qx 'min-release-age=1' "$NPM_GLOBALCONFIG"
}

@test "set_npm_cooldown: leaves the global config path alone without the flag" {
  unset CLAUDE_DOCKER_NPM_COOLDOWN NPM_CONFIG_GLOBALCONFIG
  set_npm_cooldown
  [ -z "${NPM_CONFIG_GLOBALCONFIG:-}" ]
}
