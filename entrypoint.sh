#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Schuberg Philis
#
# Drop from container root to the host user's UID/GID before exec'ing claude
# so that files written through bind-mounts match host ownership. With
# HOST_UID unset or 0, falls through to the legacy "run as root" behavior so
# the image still works in environments that don't forward the host UID.

# Fixed paths. Plain globals, not env, so the container environment can't
# redirect them; the BATS suite reassigns them after sourcing.
SEED_SETTINGS=/run/claude-docker/settings.json
ROOT_HOME=/root
CA_DIR=/usr/local/share/ca-certificates
GIT_SYSTEM_CONFIG=/etc/gitconfig
BUILD_INFO=/etc/claude-docker-build
NPM_GLOBALCONFIG=/usr/etc/npmrc
REGISTRY_DIR=/root/.claude/sessions.d
REGISTRY_SCRIPT=/usr/local/bin/session-registry.sh
REGISTRY_LIVE_AGE=10
REGISTRY_CLOCK_SKEW=5
# Prefix for the mount paths verify_mounts checks; empty in the container.
MOUNT_ROOT=
MOUNTINFO=/proc/self/mountinfo

# Refuse to start when a mount run.sh asked for didn't land where it should.
# run.sh lists the destinations in CLAUDE_DOCKER_MOUNTS (colon-separated).
# Much of /root is on volumes a session can write, and the runtime follows a
# symlink at a mount's destination: a link an earlier session planted there
# moves the mount elsewhere in the container, e.g. a plugin data tmpfs over
# /run/claude-docker, hiding the settings seed so that session's settings.json
# hooks survive. So each destination must have no symlink in its path and be a
# mountpoint. The session is refused either way: the misplaced mount is
# already in place. A planted link under /root, on the volumes, is removed (its
# parent taken over first, as in seed_settings; the chown walk of the next
# start hands it back), so starting again works. A link anywhere else is in a
# host bind mount, such as a workspace's .git: it is reported and left alone,
# since changing it would change the user's host files. Host binds under /root
# (~/.aws/config, ~/.npmrc and the like) are all read-only, so a link inside
# one only fails to be removed.
verify_mounts() {
  local list="${CLAUDE_DOCKER_MOUNTS:-}" d p q c rest esc bad=0 dests=()
  unset CLAUDE_DOCKER_MOUNTS
  [ -n "$list" ] || return 0
  IFS=: read -ra dests <<<"$list"
  for d in "${dests[@]}"; do
    case $d in /*) ;; *) continue ;; esac
    q=$MOUNT_ROOT
    rest=${d#/}
    while [ -n "$rest" ]; do
      c=${rest%%/*}
      [ "$c" = "$rest" ] && rest="" || rest=${rest#*/}
      [ -n "$c" ] || continue
      q="$q/$c"
      [ -L "$q" ] || continue
      printf 'entrypoint: ERROR %s is a symlink, so the mount for %s landed elsewhere; an earlier session may have planted it.\n' "$q" "$d" >&2
      case ${q#"$MOUNT_ROOT"} in
        /root/*) ;;
        *)
          printf 'entrypoint: not removing it: it is on the host, not on a volume; check it there before starting again.\n' >&2
          bad=1
          continue 2 ;;
      esac
      if chown root "${q%/*}" && rm -f "$q"; then
        printf 'entrypoint: removed it; start claude-docker again.\n' >&2
      else
        printf 'entrypoint: could not remove it (read-only, or not on a volume); remove it where it lives before starting again.\n' >&2
      fi
      bad=1
      continue 2
    done
    # mountinfo escapes space, tab, newline and backslash in octal.
    p="$MOUNT_ROOT$d"
    esc=${p//\\/\\134}; esc=${esc// /\\040}
    esc=${esc//$'\t'/\\011}; esc=${esc//$'\n'/\\012}
    [ -r "$MOUNTINFO" ] || continue
    # ENVIRON, not -v: awk would undo the octal escapes in a -v value.
    if ! P=$esc awk '$5 == ENVIRON["P"] { f = 1 } END { exit !f }' "$MOUNTINFO"; then
      printf 'entrypoint: ERROR %s is not a mountpoint; the mount run.sh asked for is missing.\n' "$d" >&2
      bad=1
    fi
  done
  [ "$bad" = 0 ]
}

# Forwarded plugins (run.sh's stage_plugins). The host's staged copy is
# mounted read-only at PLUGINS_SRC, and CLAUDE_DOCKER_PLUGINS lists each
# approved plugin as <name>=<SHA-256 of its manifest>, colon-separated. The
# stage dir is on the host, where another session's workspace may reach it,
# so claude never loads from it: each listed plugin is copied to PLUGINS_TMP,
# on the container's own filesystem and owned by root, and moved to
# PLUGINS_DIR, the folder claude loads, only if the copy is a real folder
# whose manifest hashes to what was approved. Nothing else in PLUGINS_SRC is
# copied. A plugin that doesn't match is left out with an error and the
# session starts without it. sha256_cmd, sha256_stdin and plugin_manifest are
# copies of run.sh's; a bats test keeps them identical.
PLUGINS_SRC=/run/claude-docker/plugins.src
PLUGINS_DIR=/run/claude-docker/plugins
PLUGINS_TMP=/run/claude-docker/plugins.tmp

# The SHA-256 command: sha256sum (Linux, Git Bash) or shasum (macOS).
sha256_cmd() {
  if command -v sha256sum >/dev/null 2>&1; then echo sha256sum
  elif command -v shasum >/dev/null 2>&1; then echo "shasum -a 256"
  else return 1
  fi
}

# SHA-256 of stdin as bare hex.
sha256_stdin() {
  local cmd out
  cmd=$(sha256_cmd) || return 1
  # shellcheck disable=SC2086  # "shasum -a 256" is meant to split
  out=$($cmd) || return 1
  printf '%s\n' "${out%% *}"
}

plugin_manifest() {
  (
    set -o pipefail
    cd -- "$1" || exit 1
    cmd=$(sha256_cmd) || exit 1
    tab=$(printf '\t')
    bad=$(LC_ALL=C find . -mindepth 1 \( -name '*[! -~]*' -o -name '*\\*' -o \( ! -type f ! -type d ! -type l \) \) -print -quit) || exit 1
    [ -z "$bad" ] || exit 1
    {
      LC_ALL=C find . -mindepth 1 -type d -print | sed 's|^\./||' | awk '{ print "d\t-\t-\t" $0 }' || exit 1
      LC_ALL=C find . -type l -print | while IFS= read -r p; do
        # ./-prefixed, so a name starting with - is not read as an option.
        t=$(readlink "$p") || exit 1
        printf 'l\t-\t%s\t%s\n' "$(printf '%s' "$t" | sha256_stdin)" "${p#./}"
      done || exit 1
      # shellcheck disable=SC2086  # "shasum -a 256" is meant to split
      LC_ALL=C awk '
        FILENAME == ARGV[1] { x[$0] = 1; next }
        { h = $1; p = substr($0, length(h) + 2)
          # sha256sum -b and Git Bash mark binary mode with "*".
          if (substr(p, 1, 1) == " " || substr(p, 1, 1) == "*") p = substr(p, 2)
          print "f\t" ((p in x) ? "x" : "-") "\t" h "\t" substr(p, 3) }
      ' <(LC_ALL=C find . -type f -perm -100 -print) <(LC_ALL=C find . -type f -exec $cmd {} +) || exit 1
    } | LC_ALL=C sort -t "$tab" -k4
  )
}

install_plugins() {
  local list="${CLAUDE_DOCKER_PLUGINS:-}" e n want got man t entries=()
  unset CLAUDE_DOCKER_PLUGINS
  [ -n "$list" ] || return 0
  plugin_scrap "$PLUGINS_TMP"
  plugin_scrap "$PLUGINS_DIR"
  # A folder that couldn't be cleared may hold something claude would load.
  if [ -e "$PLUGINS_DIR" ] || [ -L "$PLUGINS_DIR" ] || [ -e "$PLUGINS_TMP" ] || [ -L "$PLUGINS_TMP" ]; then
    printf 'entrypoint: ERROR could not clear %s or %s.\n' "$PLUGINS_DIR" "$PLUGINS_TMP" >&2
    return 1
  fi
  { mkdir -p -- "$PLUGINS_DIR" "$PLUGINS_TMP" && chmod 755 "$PLUGINS_DIR" && chmod 700 "$PLUGINS_TMP"; } || return
  IFS=: read -ra entries <<<"$list"
  for e in "${entries[@]}"; do
    n=${e%%=*}
    want=${e#*=}
    case $n in
      "" | . | .. | *[!A-Za-z0-9._-]*)
        printf 'entrypoint: ERROR ignoring a plugin entry with an invalid name.\n' >&2
        continue ;;
    esac
    # Copied and checked in PLUGINS_TMP, which claude never loads, and moved
    # into PLUGINS_DIR only once it matches: a copy that fails is never in
    # PLUGINS_DIR, even if it can't be deleted (container root has no
    # CAP_DAC_OVERRIDE, so a 0555 folder from the stage resists rm). The
    # checks are on the copy, which nothing outside the container can change,
    # not on PLUGINS_SRC, which another session may swap for a link between a
    # check and the cp. The manifest records only the owner execute bit, so
    # chmod first drops group and other write and execute (go-wx): a+X then
    # makes a file executable only if its owner bit, which was hashed, is set.
    t="$PLUGINS_TMP/$n"
    if cp -RP -- "$PLUGINS_SRC/$n" "$t" \
       && [ ! -L "$t" ] && [ -d "$t" ] \
       && man=$(plugin_manifest "$t") \
       && got=$(printf '%s\n' "$man" | sha256_stdin) \
       && [ "$got" = "$want" ] \
       && chmod -R u+w,go-wx,a+rX -- "$t" \
       && mv -T -- "$t" "$PLUGINS_DIR/$n"; then
      continue
    fi
    printf 'entrypoint: ERROR not loading plugin %s: its staged files changed after you approved them, or could not be copied; start claude-docker again to review it.\n' "$n" >&2
  done
  plugin_scrap "$PLUGINS_TMP"
  return 0
}

# Remove $1, including folders its owner can't write (cp keeps a 0555 mode
# from the stage, and root without CAP_DAC_OVERRIDE can't empty those). A
# link at $1 is removed, never followed.
plugin_scrap() {
  if [ -d "$1" ] && [ ! -L "$1" ]; then
    chmod -R u+rwX -- "$1" 2>/dev/null
  fi
  rm -r -f -- "$1" 2>/dev/null
  return 0
}

# Seed /root/.claude/settings.json from the host settings.docker.json that
# run.sh forwards at the seed path. A copy, not a bind mount at the real path:
# Claude Code persists settings by renaming a tmp file over settings.json, and
# rename() over a mountpoint fails with EBUSY — a direct single-file mount
# breaks every in-session settings change. The copy lives on the container
# filesystem, so those writes work; they last for this run only and are
# overwritten from the host file on the next start.
# Ownership dance: on a warm volume the dir/file are HOST_UID-owned from a
# prior run's chown walk, and container root has no CAP_DAC_OVERRIDE — take
# ownership (CAP_CHOWN) before writing; the chown walk below hands everything
# back to HOST_UID. rm+cp instead of cp -f for the same reason: overwriting a
# HOST_UID-owned 0600 file in place would be denied.
seed_settings() {
  [ -f "$SEED_SETTINGS" ] || return 0
  mkdir -p "$ROOT_HOME/.claude" || return
  chown root "$ROOT_HOME/.claude" || return
  rm -f "$ROOT_HOME/.claude/settings.json" || return
  cp "$SEED_SETTINGS" "$ROOT_HOME/.claude/settings.json" || return
  chmod 600 "$ROOT_HOME/.claude/settings.json"
}

# GitHub auth-proxy sidecar CA (run.sh --gh with a sidecar active): install
# it into the system trust store so git (libcurl) and gh (Go) trust the
# sidecar's TLS termination for the redirected GitHub hostnames. Must run
# as root, before the UID drop below — update-ca-certificates writes under
# /etc/ssl/certs. Silent when the file is absent (no --gh, --gh-direct, or
# the no-token fallback); a refresh failure is a warning, not fatal, so it
# doesn't block the session over a CA problem the user can't fix here.
# The same step installs the --api private CA (CLAUDE_DOCKER_API_CA), which
# Claude Code's native binary then trusts via the OS store.
install_cas() {
  compgen -G "$CA_DIR/claude-docker-*.crt" >/dev/null || return 0
  update-ca-certificates >/dev/null 2>&1 \
    || printf 'entrypoint: WARN update-ca-certificates failed for a claude-docker CA\n' >&2
}

# --egress-lock with ANTHROPIC_API_KEY: approve the key in ~/.claude.json the
# way Claude Code's own "use this API key?" prompt does (its last 20
# characters in customApiKeyResponses.approved). Until it is approved, Claude
# Code treats claude.ai login as possible, and onboarding then starts with a
# connectivity check against api.anthropic.com and platform.claude.com — hosts
# the lock refuses, so the session exits before the prompt is reached. That
# happens on every fresh claude-code-root volume and every --ephemeral run.
# ANTHROPIC_AUTH_TOKEN needs no approval and skips the check by itself.
# The key comes from the environment, not argv, so it never shows in ps. The
# file is opened once and only used if that open didn't follow a symlink: a
# concurrent session's agent shares the volume and could swap one in. Invalid
# JSON is left alone. A new file replaces the old by rename; the chown walk
# below hands it back to HOST_UID.
approve_api_key() {
  [ "${CLAUDE_DOCKER_EGRESS_LOCK:-}" = 1 ] && [ -n "${ANTHROPIC_API_KEY:-}" ] || return 0
  local cfg="$ROOT_HOME/.claude.json" cfg_tmp rc
  if [ -e "$cfg" ] || [ -L "$cfg" ]; then
    if ! exec 3<"$cfg" || [ "$(readlink /proc/self/fd/3)" != "$cfg" ]; then
      exec 3<&-
      printf 'entrypoint: WARN %s is not a regular file; not approving ANTHROPIC_API_KEY\n' "$cfg" >&2
      return 0
    fi
  else
    exec 3<<<'{}'
  fi
  # Every early return closes fd 3, and one after mktemp removes the temp file:
  # it sits in the persistent volume.
  chown root "$ROOT_HOME" || { rc=$?; exec 3<&-; return "$rc"; }
  cfg_tmp=$(mktemp "$cfg.XXXXXX") || { rc=$?; exec 3<&-; return "$rc"; }
  if jq '(env.ANTHROPIC_API_KEY | gsub("^\\s+|\\s+$"; "") | .[-20:]) as $id
         | .customApiKeyResponses.rejected //= []
         | .customApiKeyResponses.approved //= []
         | if (.customApiKeyResponses.approved | index([$id])) then .
           else .customApiKeyResponses.approved += [$id] end' <&3 >"$cfg_tmp" 2>/dev/null; then
    mv -f "$cfg_tmp" "$cfg" || { rc=$?; rm -f "$cfg_tmp"; exec 3<&-; return "$rc"; }
  else
    rm -f "$cfg_tmp"
    printf 'entrypoint: WARN %s is not valid JSON; not approving ANTHROPIC_API_KEY\n' "$cfg" >&2
  fi
  exec 3<&-
}

# Synthesize a passwd entry so getpwuid / $HOME / shell expansions resolve
# cleanly inside the container. Guarded on the `claude` name, not on
# HOST_UID: a HOST_UID that collides with a baked-in Ubuntu system user
# still needs a `claude` entry for `runuser -u claude`, and -o
# (--non-unique) lets useradd create it with the duplicate UID. HOME=/root
# is deliberate — keeps the existing /root/.claude, /root/.aws, /root/.config
# mount paths intact instead of forcing a layout migration.
# -K UID_MIN=1 overrides the login.defs floor per-call so macOS UIDs (≥501,
# below Ubuntu's default 1000) don't trigger a warning.
# An existing `claude` (e.g. one a child image added) must already have
# HOST_UID: otherwise the session would run as that UID — wrong owner on the
# workspace mounts, and no privilege drop at all if it is 0 — so refuse.
ensure_user() {
  local uid=$1 gid=$2 existing
  if getent passwd claude >/dev/null 2>&1; then
    existing="$(id -u claude)" || return
    [ "$existing" = "$uid" ] && return 0
    printf 'entrypoint: ERROR existing claude user has UID %s, expected HOST_UID %s\n' \
      "$existing" "$uid" >&2
    return 1
  fi
  getent group "$gid" >/dev/null 2>&1 \
    || groupadd -o -g "$gid" claude \
    || return
  useradd -o -K UID_MIN=1 -u "$uid" -g "$gid" -d /root -s /bin/bash -M -N claude
}

# Chown the persistent /root volumes (claude-code-root, claude-code-home)
# so the dropped-privilege user can write its own HOME. -xdev prunes the
# :ro credential and config bind-mounts under /root on Linux (they have
# distinct st_dev), but Docker Desktop's virtiofs on macOS collapses
# st_dev across bind mounts so the walk descends into them anyway. chown
# on a :ro mount returns EROFS, which would abort the entrypoint under
# set -e — so we capture stderr, drop the expected EROFS lines, and
# surface anything else as a warning. Pruning by /proc/self/mountinfo
# would also skip the *writable* tmpfs masks (which we do want to chown),
# so the post-hoc filter is the simpler-correct option. Two start points
# because /root and /root/.claude are separate volumes. Requires
# CAP_CHOWN to chown to a different UID, and CAP_DAC_READ_SEARCH so
# container root can traverse HOST_UID-owned, mode-0700 directories
# under /root. stderr is captured for the whole pipeline, so a failing
# find warns too; LC_ALL=C pins the EROFS message the filter matches.
chown_volumes() {
  local uid=$1 gid=$2 chown_errs roots=("$ROOT_HOME")
  # /root/.claude is its own volume, absent under --ephemeral until something
  # (a seeded settings.json) creates it.
  [ -d "$ROOT_HOME/.claude" ] && roots+=("$ROOT_HOME/.claude")
  chown_errs="$( { find "${roots[@]}" -xdev -print0 \
    | xargs -0 --no-run-if-empty chown -h "$uid:$gid"; } 2>&1 >/dev/null || true)"
  chown_errs="$(grep -v 'Read-only file system' <<<"$chown_errs" || true)"
  if [ -n "$chown_errs" ]; then
    printf 'entrypoint: WARN chown: %s\n' "$chown_errs" >&2
  fi
}

# Trust the workspaces run.sh vouched for (CLAUDE_DOCKER_TRUSTED_WORKSPACES,
# colon-separated container paths; see build_git_trust) in git's system
# config, so git's ownership check accepts them, and the worktrees nested in
# them, whatever owner the mount reports. System scope, written as root before
# the drop: the session can't edit it, and a GIT_CONFIG_* export or a cleaned
# environment doesn't remove it. Only a /workspaces/<name> path is written;
# anything else, a * included (git reads "*" as "trust every repository"), is
# refused with a WARN. git runs from / so it never looks at the working
# directory: a workspace that is a worktree of a repo left unmounted has a .git
# pointer to a missing gitdir, and git dies on that even for --file.
trust_workspaces() {
  local p list="${CLAUDE_DOCKER_TRUSTED_WORKSPACES:-}" paths=()
  [ -n "$list" ] || return 0
  # read -a, not an unquoted $list: the shell would expand a * in an entry
  # against the filesystem before the check below could refuse it.
  IFS=: read -ra paths <<<"$list"
  for p in "${paths[@]}"; do
    case "$p" in
      '') continue ;;
      /workspaces/*/* | */. | */.. | *'*'* | *'?'* | *'['* ) ;;
      /workspaces/?*)
        git -C / config --file "$GIT_SYSTEM_CONFIG" --add safe.directory "$p" \
          && git -C / config --file "$GIT_SYSTEM_CONFIG" --add safe.directory "$p/*" \
          || { printf 'entrypoint: ERROR could not trust %s for git\n' "$p" >&2; return 1; }
        continue ;;
    esac
    printf 'entrypoint: WARN not trusting %s for git: not a /workspaces/<name> path\n' "$p" >&2
  done
}

# The host's global identity (run.sh forward_git_identity) as the container's
# system user.name / user.email: the lowest scope, so a repository's own
# identity, or one set in the container's ~/.gitconfig, still wins, as on the
# host (#1). Env would override them all. -C /: the working directory may be a
# worktree whose gitdir isn't in the container, and git dies on that even for
# --file. Not fatal: without it git still works, it only asks for an identity.
# The container's ~/.gitconfig persists on the claude-code-root volume, where an
# earlier session may have set an identity; say so when it differs, since it now
# wins. A symlink there is skipped rather than followed.
set_git_identity() {
  local key var val own
  for key in name email; do
    var="CLAUDE_DOCKER_GIT_USER_$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')"
    val=${!var:-}
    [ -n "$val" ] || continue
    git -C / config --file "$GIT_SYSTEM_CONFIG" "user.$key" "$val" \
      || printf 'entrypoint: WARN could not set git user.%s\n' "$key" >&2
    if [ -f "$ROOT_HOME/.gitconfig" ] && [ ! -L "$ROOT_HOME/.gitconfig" ] \
       && own=$(git -C / config --file "$ROOT_HOME/.gitconfig" --get "user.$key" 2>/dev/null) \
       && [ "$own" != "$val" ]; then
      printf "entrypoint: WARN the container's ~/.gitconfig sets user.%s to '%s', which wins over your host's '%s'; remove it with: git config --global --unset user.%s\n" \
        "$key" "$own" "$val" "$key" >&2
    fi
  done
  unset CLAUDE_DOCKER_GIT_USER_NAME CLAUDE_DOCKER_GIT_USER_EMAIL
}

# Refuse to resume a conversation that is live in another container (#306).
# ~/.claude/sessions is a per-container tmpfs, so Claude Code can't see other
# containers' sessions and would happily pick one of them for --continue; two
# writers then corrupt the transcript. run.sh passes what to check, from the
# claude flags: "continue" (match the working directory, since which
# conversation --continue picks is Claude's choice) or "resume:<session-id>".
# Records come from session-registry.sh in the other containers; a directory
# whose heartbeat is older than REGISTRY_LIVE_AGE counts as gone. Symlinks are
# skipped: another session can write this directory, and this runs as root.
# Each read is under a timeout: a file swapped for a FIFO after the -f check
# would otherwise block the start for good. A heartbeat ts that isn't a plain
# integer no later than now plus a little clock skew is skipped: 1e30 would
# abort the arithmetic and with it the start, and a future ts would never age. Two containers starting at the
# same moment can both pass; that's accepted.
resume_guard() {
  local mode="${CLAUDE_DOCKER_RESUME_GUARD:-}" own="${HOSTNAME:-}" now d ts f hit
  unset CLAUDE_DOCKER_RESUME_GUARD
  [ -n "$mode" ] && [ "${CLAUDE_DOCKER_SESSION_REGISTRY:-}" = 1 ] || return 0
  case "$mode" in continue | resume:?*) ;; *) return 0 ;; esac
  now=$(date +%s)
  for d in "$REGISTRY_DIR"/*/; do
    d=${d%/}
    [ -d "$d" ] && [ ! -L "$d" ] && [ "${d##*/}" != "$own" ] || continue
    [ -f "$d/.heartbeat.json" ] && [ ! -L "$d/.heartbeat.json" ] || continue
    ts=$(timeout 2 jq -r 'select(type == "object") | .ts | numbers | floor' "$d/.heartbeat.json" 2>/dev/null) || continue
    [[ $ts =~ ^[0-9]{1,10}$ ]] && [ "$ts" -le $((now + REGISTRY_CLOCK_SKEW)) ] || continue
    [ $((now - ts)) -le "$REGISTRY_LIVE_AGE" ] || continue
    # Any record name, not just <pid>.json (see record_pid in
    # session-registry.sh); the glob skips .heartbeat.json.
    for f in "$d"/*.json; do
      [ -f "$f" ] && [ ! -L "$f" ] || continue
      if [ "$mode" = continue ]; then
        hit=$(timeout 2 jq -r --arg v "$PWD" 'select(type == "object" and .cwd == $v) | .sessionId // "?"' "$f" 2>/dev/null) || hit=""
      else
        hit=$(timeout 2 jq -r --arg v "${mode#resume:}" 'select(type == "object" and .sessionId == $v) | .sessionId' "$f" 2>/dev/null) || hit=""
      fi
      [ -n "$hit" ] || continue
      printf 'claude-docker: session %q is live in container %q; resuming it here would give its transcript two writers.\n' \
        "${hit%%$'\n'*}" "${d##*/}" >&2
      printf 'claude-docker: switch to that session, add --fork-session, or set CLAUDE_DOCKER_ALLOW_SHARED_SESSION=1 to start anyway.\n' >&2
      return 1
    done
  done
}

# Start session-registry.sh in the background as the session user ($1 is its
# UID; 0 runs it as root, as claude itself then runs). Its output goes to
# /dev/null so it never draws over claude's screen. It dies with the
# container: tini exits when claude does.
start_session_registry() {
  local uid=$1
  [ "${CLAUDE_DOCKER_SESSION_REGISTRY:-}" = 1 ] || return 0
  unset CLAUDE_DOCKER_SESSION_REGISTRY
  if [ "$uid" = 0 ]; then
    "$REGISTRY_SCRIPT" </dev/null >/dev/null 2>&1 &
  else
    runuser -u claude -- "$REGISTRY_SCRIPT" </dev/null >/dev/null 2>&1 &
  fi
}

# Compare only mtime and ctime in whole seconds, size and mode when git checks
# whether a file changed (ctime because core.trustCtime stays at its default,
# true). On a virtualised bind mount (Docker Desktop on macOS) the other stat
# fields can differ between two reads of an untouched file, so git sees files
# it has just written as locally modified, and rebase and cherry-pick abort on
# a clean tree (#229). System scope, like trust_workspaces: a GIT_CONFIG_*
# export or a cleaned environment doesn't remove it, and the repo's own
# .git/config, which the host's git shares, is left alone. Not fatal: without
# it git still works, only less reliably.
relax_git_stat() {
  git -C / config --file "$GIT_SYSTEM_CONFIG" core.checkStat minimal \
    || printf 'entrypoint: WARN could not set core.checkStat=minimal for git\n' >&2
}

# Whether stderr is a terminal. A function so the tests can stand in for it.
stderr_tty() { [ -t 2 ]; }

# Say which image this is (#337), from the file the Dockerfile writes. On a
# terminal the banner carries it; CLAUDE_DOCKER_NO_BANNER (the user's, or set
# by run.sh when the host side is redirected) leaves the plain line.
# CLAUDE_DOCKER_NO_VERSION, set by run.sh only when the host's stdout or stderr
# is redirected, prints nothing: with -t the line would land in the redirected
# file. Never fails: an image without the file still starts.
print_version() {
  local key value version="" revision="" built="" details=""
  [ -z "${CLAUDE_DOCKER_NO_VERSION:-}" ] || return 0
  if [ -r "$BUILD_INFO" ]; then
    while read -r key value; do
      case $key in
        version) version=$value ;;
        revision) revision=${value:0:7} ;;
        built) built=$value ;;
      esac
    done < "$BUILD_INFO"
  fi
  version=${version:-unknown}
  if stderr_tty && [ -z "${CLAUDE_DOCKER_NO_BANNER:-}" ]; then
    print_banner "$version" "$revision" "${built:-unknown}" >&2
    return 0
  fi
  details=$revision
  [ -z "$built" ] || details="${details:+$details, }built $built"
  printf 'claude-docker: image %s%s\n' "$version" "${details:+ ($details)}" >&2
}

# The logo in ASCII, with the text to its right. At most 80 columns: the art is
# padded to 40, which leaves 32 for a value behind its 8-column label. A long
# version is clipped; the commit behind it stays whole.
print_banner() {
  local i=0 line text rev=${2:+ ($2)}
  while IFS= read -r line; do
    case $i in
      2) text="claude-docker" ;;
      3) text="Hardened container for Claude Code" ;;
      5) printf -v text 'image   %.*s%s' "$((32 - ${#rev}))" "$1" "$rev" ;;
      6) printf -v text 'built   %.32s' "$3" ;;
      *) text="" ;;
    esac
    if [ -n "$text" ]; then
      printf '%-40s%s\n' "$line" "$text"
    else
      printf '%s\n' "$line"
    fi
    i=$((i + 1))
  done <<'ART'
  .--o-------o-------o-------o--.
  |            \ | /            |
  |          '-.\|/.-'          |
  |        ----- * -----        |
  |          .-'/|\'-.          |
  |            / | \            |
  |          [=][=][=]          |
  o       [=][=][=][=][=]       o
  |  |\   .~~~~~~~~~~~~~~~~~.   |
  |  | '-'               o  \ .--.
   \ '.                  __.'/    \
    '. '-..____________..-' [======]
      '-.                 .-[  ()  ]
         '-.           .-'  [======]
            '-..___..-'
ART
}

# --npm-cooldown: npm skips releases published less than a day ago. Written to
# npm's global config, the lowest-precedence layer, so a user or project
# .npmrc, npm_config_* env or a flag still wins; env would override a
# project's own window. A value already there (a child image's) is kept.
# Fatal on failure: the user asked for the window.
set_npm_cooldown() {
  [ "${CLAUDE_DOCKER_NPM_COOLDOWN:-}" = 1 ] || return 0
  unset CLAUDE_DOCKER_NPM_COOLDOWN
  # npm derives its global config path from `prefix`, so a prefix set in a
  # user ~/.npmrc (or an earlier `npm config set prefix`) would send npm to
  # another file and drop the window. Pin the path for the session.
  export NPM_CONFIG_GLOBALCONFIG=$NPM_GLOBALCONFIG
  grep -qs '^[[:space:]]*min-release-age[[:space:]]*=' "$NPM_GLOBALCONFIG" && return 0
  # The leading newline covers a file whose last line has none.
  if ! { mkdir -p "${NPM_GLOBALCONFIG%/*}" \
    && printf '\nmin-release-age=1\n' >>"$NPM_GLOBALCONFIG" \
    && chmod 0644 "$NPM_GLOBALCONFIG"; }; then
    printf 'entrypoint: ERROR --npm-cooldown: could not write %s\n' "$NPM_GLOBALCONFIG" >&2
    return 1
  fi
}

main() {
  set -euo pipefail
  local uid="${HOST_UID:-0}" gid="${HOST_GID:-0}"
  print_version || true
  # Explicit || return on every step: set -e is ignored when main runs in
  # an ||/if context or under bats `run`, and a failed step must not
  # fall through to the exec.
  verify_mounts || return
  install_plugins || return
  seed_settings || return
  install_cas || return
  trust_workspaces || return
  set_git_identity
  relax_git_stat
  set_npm_cooldown || return
  approve_api_key || return
  resume_guard || return
  # A root host user: claude runs as root, so run.sh grants this container no
  # capabilities at all (#210). The steps above need none while the volumes
  # are root-owned: chown to the owner a file already has is allowed. A volume
  # a non-root run has chowned fails at the first chown above; root couldn't
  # write it without CAP_DAC_OVERRIDE anyway.
  if [ "$uid" = 0 ]; then
    start_session_registry 0
    exec "$@"
  fi
  ensure_user "$uid" "$gid" || return
  # Scoped to the walk: the session itself keeps the caller's locale.
  LC_ALL=C chown_volumes "$uid" "$gid" || return
  start_session_registry "$uid"
  # runuser uses setresuid()/setresgid() — needs CAP_SETUID and CAP_SETGID
  # at this point (we're still UID 0). The kernel clears effective,
  # permitted, and ambient caps on the UID→non-zero transition; the bounding
  # set retains the setup caps but is inert under `no-new-privileges`. So
  # claude itself runs with no usable capabilities downstream — a stricter
  # posture than the previous "root + DAC_OVERRIDE for the entire session"
  # model where claude held DAC_OVERRIDE for its whole lifetime.
  exec runuser -u claude -- "$@"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
