#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Schuberg Philis
#
# smoke.sh — parameterized smoke-test driver for claude-docker. Each invocation
# exercises one cell of the test matrix by running the real run.sh, with the
# in-container assertions as the container command (CLAUDE_DOCKER_TEST_ENTRY).
#
# Parameters (flags or env vars):
#   --uid=N         HOST_UID to pass into the container (default: $(id -u))
#   --gid=N         HOST_GID to pass into the container (default: $(id -g))
#   --optins=CSV    comma-separated credential opt-ins: aws,glab,tfe,api,az,secrets (default: "")
#   --volstate=S    cold|warm — cold=fresh volume, warm=run twice reusing a volume
#   --ro=0|1        1 = pass --ro (workspace mounted :ro; robustness cell)
#   --ephemeral=0|1 1 = pass --ephemeral (no named volumes)
#   --settings=0|1  1 = give run.sh a settings.docker.json fixture to forward
#                   (entrypoint copies it to /root/.claude/settings.json);
#                   0 = no seed, asserts the entrypoint copes without one
#                   (default: 1). With --volstate=warm, the warm pass reruns
#                   against a rewritten fixture (V2 sentinel) to prove the
#                   entrypoint re-seeds, then a final no-seed pass proves a
#                   persisted settings.json is left as-is.
#   --image=TAG     Docker image to run (default: claude-code:local)
#   IMAGE=TAG       env var override for --image (checked if --image absent)
#   HOST_UID=N      env var default for --uid (checked if --uid absent)
#   HOST_GID=N      env var default for --gid (checked if --gid absent)
#
# Exit codes: 0 = cell passed, non-zero = cell failed.

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

log() { echo "[smoke] $*"; }

die() { echo "[smoke] FAIL: $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
# Values are checked, not just captured: a typo such as --ro=yes or
# --volstate=wram would otherwise run a weaker cell and still report PASS.
parse_args() {
  local arg
  HOST_UID_ARG="${HOST_UID:-$(id -u)}"
  HOST_GID_ARG="${HOST_GID:-$(id -g)}"
  OPTINS=""
  VOLSTATE="cold"
  RO="0"
  EPHEMERAL="0"
  SETTINGS="1"
  IMAGE="${IMAGE:-claude-code:local}"
  for arg in "$@"; do
    case "$arg" in
      --uid=*)       HOST_UID_ARG="${arg#--uid=}" ;;
      --gid=*)       HOST_GID_ARG="${arg#--gid=}" ;;
      --optins=*)    OPTINS="${arg#--optins=}" ;;
      --volstate=*)  VOLSTATE="${arg#--volstate=}" ;;
      --ro=*)        RO="${arg#--ro=}" ;;
      --ephemeral=*) EPHEMERAL="${arg#--ephemeral=}" ;;
      --settings=*)  SETTINGS="${arg#--settings=}" ;;
      --image=*)     IMAGE="${arg#--image=}" ;;
      *) die "unknown argument '$arg'" ;;
    esac
  done
  [[ "$HOST_UID_ARG" =~ ^[0-9]+$ ]] || die "--uid must be numeric, got '$HOST_UID_ARG'"
  [[ "$HOST_GID_ARG" =~ ^[0-9]+$ ]] || die "--gid must be numeric, got '$HOST_GID_ARG'"
  case "$VOLSTATE" in cold|warm) ;; *) die "--volstate must be cold or warm, got '$VOLSTATE'" ;; esac
  case "$RO" in 0|1) ;; *) die "--ro must be 0 or 1, got '$RO'" ;; esac
  case "$EPHEMERAL" in 0|1) ;; *) die "--ephemeral must be 0 or 1, got '$EPHEMERAL'" ;; esac
  case "$SETTINGS" in 0|1) ;; *) die "--settings must be 0 or 1, got '$SETTINGS'" ;; esac
}

# ---------------------------------------------------------------------------
# Temp workspace + cleanup
# ---------------------------------------------------------------------------

cleanup() {
  if [ -n "${VOL_NAME:-}" ]; then
    docker volume rm "${VOL_NAME}-root" >/dev/null 2>&1 || true
    docker volume rm "${VOL_NAME}-home" >/dev/null 2>&1 || true
  fi
  if [ -n "${TMPROOT:-}" ]; then
    rm -rf "${TMPROOT}"
  fi
}

# Staged under $HOME, not the mktemp default: everything under TMPROOT is
# bind-mounted into containers, and macOS docker VMs don't share the default
# location (Colima shares only $HOME; /var/folders is invisible to it), so
# sources there arrive as empty dirs in-container. macOS mktemp ignores even
# an explicit TMPDIR override for no-template invocations, hence the explicit
# template. Same rationale as run.sh's stage_root.
setup_workspace() {
  local smoke_stage_root="${HOME}/.cache/claude-docker-tests" script_dir assert_script
  # Under $HOME for Colima, but not in run.sh's stage root ~/.cache/claude-docker:
  # run.sh refuses a writable workspace there.
  mkdir -p "${smoke_stage_root}" || die "cannot create ${smoke_stage_root}"
  TMPROOT=$(mktemp -d "${smoke_stage_root}/smoke.XXXXXX") || die "mktemp failed"
  # Per-cell named volumes, substituted for run.sh's claude-code-root/-home by
  # the docker shim. Empty for --ephemeral (run.sh mounts none).
  VOL_NAME=""
  if [ "${EPHEMERAL}" = "0" ]; then
    VOL_NAME="smoke-test-$$"
  fi
  # Right after mktemp, so a failing mkdir or cp below can't leak the dir.
  trap cleanup EXIT
  # run.sh mounts each workspace at /workspaces/<basename>, so the dir is named
  # "smoke" to land at the path assert-in-container.sh expects.
  WORKSPACE_HOST="${TMPROOT}/smoke"
  # run.sh reads host credentials and Claude config from $HOME; point it at a
  # fake home so a cell only ever sees the fixtures below, never the real ones.
  FAKE_HOME="${TMPROOT}/home"
  SHIM_DIR="${TMPROOT}/bin"
  CONTAINER_STDERR="${TMPROOT}/container_stderr.txt"
  mkdir -p "${WORKSPACE_HOST}" "${FAKE_HOME}/.claude" "${SHIM_DIR}" || die "cannot create the temp workspace"
  # Make the workspace world-writable so a container running as a synthetic
  # HOST_UID (e.g. 501) that differs from the CI runner's UID can write into it —
  # in production the workspace is the user's own repo, owned by HOST_UID and
  # writable. Without this, the runner-owned (0755) dir blocks the non-runner UID
  # cells. Files the container creates are owned by HOST_UID; the host-side
  # ownership assertion reads that ownership back.
  chmod 0777 "${WORKSPACE_HOST}" || die "cannot chmod ${WORKSPACE_HOST}"
  # A repo, so run.sh mounts its read-only .git/config overlay (#1). .git is
  # world-writable for the same reason: git takes config.lock next to the file,
  # and a lock it can't create would fail before the write the cell checks.
  # The copy lets assert_host check the host file is left as it was. run.sh
  # now also checks the runner owns .git before trusting it, which it does.
  git init -q "${WORKSPACE_HOST}" && chmod -R a+rwX "${WORKSPACE_HOST}/.git" \
    && cp "${WORKSPACE_HOST}/.git/config" "${TMPROOT}/git-config.before" \
    || die "cannot set up the workspace repo"

  # Copy assert-in-container.sh into the workspace so the entrypoint can exec
  # it. Resolve this script's dir portably — `realpath` is GNU coreutils and
  # is not on stock macOS (where the Phase 2b job runs smoke.sh on the host
  # directly).
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  assert_script="${script_dir}/assert-in-container.sh"
  RUN_SH="$(cd "${script_dir}/../.." && pwd)/run.sh"
  [ -f "${assert_script}" ] || die "assert-in-container.sh not found at: ${assert_script}"
  [ -f "${RUN_SH}" ] || die "run.sh not found at: ${RUN_SH}"
  cp "${assert_script}" "${WORKSPACE_HOST}/assert-in-container.sh" || die "cannot copy ${assert_script}"
  chmod +x "${WORKSPACE_HOST}/assert-in-container.sh"
}

# ---------------------------------------------------------------------------
# docker shim. The cell drives the real run.sh, so every security flag, mount
# and tmpfs mask on the agent `docker run` is run.sh's own. The shim rewrites
# only what a cell must control and run.sh does not expose:
#   - HOST_UID / HOST_GID (run.sh always passes the caller's `id -u/-g`)
#   - the named volumes, so a cell never touches the user's real
#     claude-code-root / claude-code-home and every cell starts cold
#   - `-it`, since CI has no TTY
#   - for a uid=0 cell, the `--cap-add`s, as run.sh leaves them out for root
# Only the agent run (the one carrying $IMAGE) is rewritten; sidecar runs such
# as --gh's proxy pass through untouched. It fails closed if the agent run no
# longer carries those args, so a rename in run.sh cannot silently point a cell
# at the real volumes.
# ---------------------------------------------------------------------------
write_docker_shim() {
  SMOKE_REAL_DOCKER=$(command -v docker) || die "docker not found on PATH"
  cat > "${SHIM_DIR}/docker" <<'SHIM'
#!/usr/bin/env bash
[ "${1:-}" = "run" ] || exec "$SMOKE_REAL_DOCKER" "$@"
agent=0
for a in "$@"; do [ "$a" = "$SMOKE_IMAGE" ] && agent=1; done
[ "$agent" = 1 ] || exec "$SMOKE_REAL_DOCKER" "$@"
args=()
ids=0
vols=0
skip=0
for a in "$@"; do
  # run.sh adds no capabilities for a root host user, but it decides that from
  # the runner's own UID; a uid=0 cell drops them here to match.
  if [ "$skip" = 1 ]; then skip=0; continue; fi
  case "$a" in
    -it) continue ;;
    --cap-add) [ "$HOST_UID_ARG" = 0 ] && { skip=1; continue; } ;;
    HOST_UID=*) a="HOST_UID=$HOST_UID_ARG"; ids=$((ids + 1)) ;;
    HOST_GID=*) a="HOST_GID=$HOST_GID_ARG"; ids=$((ids + 1)) ;;
    claude-code-root:/root) a="$VOL_NAME-root:/root"; vols=$((vols + 1)) ;;
    claude-code-home:/root/.claude) a="$VOL_NAME-home:/root/.claude"; vols=$((vols + 1)) ;;
  esac
  args+=("$a")
done
want_vols=2
[ -z "$VOL_NAME" ] && want_vols=0
if [ "$ids" != 2 ] || [ "$vols" != "$want_vols" ]; then
  echo "[smoke] FAIL: docker shim: run.sh's docker run no longer matches (HOST_UID/GID rewrites=$ids, volume rewrites=$vols, want 2/$want_vols) — update the shim in smoke.sh" >&2
  exit 1
fi
exec "$SMOKE_REAL_DOCKER" "${args[@]}"
SHIM
  chmod +x "${SHIM_DIR}/docker"
  DOCKER_ENV=("DOCKER_CONFIG=${DOCKER_CONFIG:-${HOME}/.docker}")
  if [ -n "${DOCKER_HOST:-}" ]; then
    DOCKER_ENV+=("DOCKER_HOST=${DOCKER_HOST}")
  fi
  if [ -n "${DOCKER_CONTEXT:-}" ]; then
    DOCKER_ENV+=("DOCKER_CONTEXT=${DOCKER_CONTEXT}")
  fi
}

# ---------------------------------------------------------------------------
# run.sh flags + fixtures
# ---------------------------------------------------------------------------

# Settings fixture — the host-side settings.docker.json run.sh forwards to the
# seed path; the entrypoint copies it to /root/.claude/settings.json.
# The sentinel proves the seeded copy came from OUR fixture; the in-container
# check also renames a tmp file over the copy — the regression that motivated
# the seed-copy design (rename() over a single-file bind mount → EBUSY).
# The fixture and these two are mutable across warm-cell passes (see
# run_cell), so run_container reads the current values.
setup_settings() {
  SETTINGS_FIXTURE="${FAKE_HOME}/.claude/settings.docker.json"
  SETTINGS_SENTINEL="SMOKE-SENTINEL-SETTINGS"
  EXPECT_SETTINGS_MODE="${SETTINGS}"
  if [ "${SETTINGS}" = "1" ]; then
    printf '{"env":{"SMOKE_SENTINEL":"%s"}}\n' "${SETTINGS_SENTINEL}" > "${SETTINGS_FIXTURE}"
  fi
}

# Forwarded plugin fixture: a minimal plugin in the fake config dir's
# plugins.docker/, approved ahead of time with run.sh's own functions, since a
# cell has no terminal to approve it at. The fake home is outside the
# workspace, so the writable-workspace check lets it through.
setup_plugin() {
  local dir="${FAKE_HOME}/.claude/plugins.docker/smoke-plugin" state fns
  # The repo's run.sh for its functions, not $RUN_SH: tests swap that for a
  # fake. In a real cell both are the same file.
  fns="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/run.sh"
  mkdir -p "${dir}/.claude-plugin" "${dir}/skills/smoke" || die "cannot create the plugin fixture"
  printf '{"name": "smoke-plugin"}\n' > "${dir}/.claude-plugin/plugin.json"
  printf -- '---\nname: smoke\ndescription: smoke fixture\n---\nsmoke\n' > "${dir}/skills/smoke/SKILL.md"
  # shellcheck disable=SC2016  # $1, $2 and $HOME are the inner bash's
  state=$(env -i HOME="${FAKE_HOME}" PATH="${PATH}" bash -c \
    'source "$1"; CLAUDE_CONFIG_DIR="$HOME/.claude"; d=$(plugin_state_dir) && mkdir -p "$d" && plugin_manifest "$2" > "$d/smoke-plugin.manifest" && echo "$d"' \
    _ "${fns}" "${dir}") || die "cannot pre-approve the plugin fixture"
  [ -s "${state}/smoke-plugin.manifest" ] || die "plugin fixture approval is empty"
}

# Fake credentials at the host paths run.sh reads, under the fake $HOME.
# Each fake cred embeds the literal SMOKE-SENTINEL string. The in-container
# assertion greps the mounted path for it, proving the EXPECTED fixture was
# mounted (not some other host file a regression might bind in its place).
setup_fake_aws() {
  mkdir -p "${FAKE_HOME}/.aws/sso"
  printf '[default]\nregion = us-east-1\n# SMOKE-SENTINEL-AWS\n' > "${FAKE_HOME}/.aws/config"
  RUN_FLAGS+=("--aws")
  OPTIN_ENV+=("AWS_PROFILE=default")
}

setup_fake_glab() {
  mkdir -p "${FAKE_HOME}/.config/glab-cli"
  printf 'token = SMOKE-SENTINEL-GLAB\n' > "${FAKE_HOME}/.config/glab-cli/config.yml"
  RUN_FLAGS+=("--glab")
  OPTIN_ENV+=("GITLAB_TOKEN=fake-gitlab-token")
}

setup_fake_tfe() {
  mkdir -p "${FAKE_HOME}/.terraform.d"
  printf '{"credentials":{"app.terraform.io":{"token":"SMOKE-SENTINEL-TFE"}}}\n' \
    > "${FAKE_HOME}/.terraform.d/credentials.tfrc.json"
  RUN_FLAGS+=("--tfe")
  OPTIN_ENV+=("TF_TOKEN_app_terraform_io=fake-tfe-token")
}

# --api: a throwaway self-signed CA handed to run.sh as CLAUDE_DOCKER_API_CA,
# so the entrypoint's update-ca-certificates step is exercised.
setup_fake_api() {
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=claude-docker smoke CA" \
    -keyout "${FAKE_HOME}/api-ca.key" -out "${FAKE_HOME}/api-ca.crt" >/dev/null 2>&1 \
    || die "openssl could not generate the --api smoke CA"
  chmod 0644 "${FAKE_HOME}/api-ca.crt"
  RUN_FLAGS+=("--api")
  # run.sh refuses --api without a gateway token.
  OPTIN_ENV+=("ANTHROPIC_BASE_URL=https://llm.smoke.invalid" "ANTHROPIC_AUTH_TOKEN=fake-api-token" "CLAUDE_DOCKER_API_CA=${FAKE_HOME}/api-ca.crt")
}

# --az mounts no host file; the PAT is the whole credential, so it carries the
# sentinel instead.
setup_fake_az() {
  RUN_FLAGS+=("--az")
  OPTIN_ENV+=("AZURE_DEVOPS_EXT_PAT=SMOKE-SENTINEL-AZ")
}

# --secrets mounts no host file either: the key stays in the auth-proxy
# sidecar, so the sentinel must not show up in the container at all.
setup_fake_secrets() {
  RUN_FLAGS+=("--secrets")
  OPTIN_ENV+=("SMOKE_SECRET_KEY=SMOKE-SENTINEL-SECRETS"
    "CLAUDE_DOCKER_SECRET_SMOKE=secrets.smoke.invalid bearer SMOKE_SECRET_KEY")
}

# Turn --ro/--ephemeral and each opt-in into run.sh flags, env and fixtures.
parse_optins() {
  local optin optins=()
  RUN_FLAGS=()
  OPTIN_ENV=()
  if [ "${RO}" = "1" ]; then
    RUN_FLAGS+=("--ro")
  fi
  if [ "${EPHEMERAL}" = "1" ]; then
    RUN_FLAGS+=("--ephemeral")
  fi
  IFS=, read -ra optins <<< "${OPTINS}"
  for optin in "${optins[@]+"${optins[@]}"}"; do
    case "$optin" in
      aws)  setup_fake_aws  ;;
      glab) setup_fake_glab ;;
      tfe)  setup_fake_tfe  ;;
      api)  setup_fake_api  ;;
      az)   setup_fake_az   ;;
      secrets) setup_fake_secrets ;;
      npm-cooldown) RUN_FLAGS+=("--npm-cooldown") ;;
      *)    die "unknown opt-in: '$optin'" ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# Single-run helper
# ---------------------------------------------------------------------------
run_container() {
  # Expectations reach the assert script through CLAUDE_DOCKER_TEST_ENTRY (the
  # command run.sh runs in place of claude), since run.sh forwards no
  # arbitrary env. Values are digits, validated opt-in names and sentinels.
  local entry rc
  entry="export EXPECT_UID=${HOST_UID_ARG} EXPECT_GID=${HOST_GID_ARG} EXPECT_OPTINS=${OPTINS}"
  entry+=" EXPECT_RO=${RO} EXPECT_EPHEMERAL=${EPHEMERAL} WORKSPACE=/workspaces/smoke"
  entry+=" EXPECT_SETTINGS=${EXPECT_SETTINGS_MODE} EXPECT_SETTINGS_SENTINEL=${SETTINGS_SENTINEL}"
  entry+=" EXPECT_PLUGIN=1 EXPECT_PLUGIN_NAME=smoke-plugin;"
  entry+=" exec /workspaces/smoke/assert-in-container.sh"
  # Capture stderr to a file for the host-side WARN assertion, and also
  # forward it to the terminal so CI logs show container output.
  # "${arr[@]+"${arr[@]}"}" is the set -u-safe empty-array expansion idiom
  # (bash 3.2 on macOS errors on a plain empty "${arr[@]}").
  # env -i: the cell sees only this allowlist, never the developer's own
  # AWS_*/GH_TOKEN/CLAUDE_DOCKER_* env. The DOCKER_* vars keep the docker CLI
  # on the caller's daemon despite the fake $HOME.
  env -i HOME="${FAKE_HOME}" PATH="${SHIM_DIR}:${PATH}" \
    "${DOCKER_ENV[@]}" \
    SMOKE_REAL_DOCKER="${SMOKE_REAL_DOCKER}" SMOKE_IMAGE="${IMAGE}" VOL_NAME="${VOL_NAME}" \
    HOST_UID_ARG="${HOST_UID_ARG}" HOST_GID_ARG="${HOST_GID_ARG}" \
    CLAUDE_DOCKER_RUNTIME=docker CLAUDE_DOCKER_IMAGE="${IMAGE}" \
    CLAUDE_DOCKER_TEST_ENTRY="${entry}" \
    "${OPTIN_ENV[@]+"${OPTIN_ENV[@]}"}" \
    bash "${RUN_SH}" "${RUN_FLAGS[@]+"${RUN_FLAGS[@]}"}" "${WORKSPACE_HOST}" \
    </dev/null 2>"${CONTAINER_STDERR}" || rc=$?
  # Forward captured stderr to the terminal so CI logs are readable.
  cat "${CONTAINER_STDERR}" >&2 || true
  return "${rc:-0}"
}

# ---------------------------------------------------------------------------
# Execute
# ---------------------------------------------------------------------------

run_cell() {
  if [ "${VOLSTATE}" != "warm" ]; then
    run_container
    return
  fi
  # First run: cold — populates the named volume.
  log "Warm cell: running cold pass first..."
  run_container
  if [ "${SETTINGS}" = "1" ]; then
    # Rewrite the fixture with a second sentinel. The warm pass must find V2,
    # proving the entrypoint RE-SEEDED — overwrote the copy pass 1 left in the
    # volume — which is the spec's "next container start re-seeds
    # settings.json from the host file" contract. Rerunning with the same
    # content would let a `[ -f ] || cp` re-implementation pass on pass 1's
    # leftovers.
    SETTINGS_SENTINEL="SMOKE-SENTINEL-SETTINGS-V2"
    printf '{"env":{"SMOKE_SENTINEL":"%s"}}\n' "${SETTINGS_SENTINEL}" > "${SETTINGS_FIXTURE}"
  fi
  log "Warm cell: cold pass done; running warm pass..."
  run_container
  if [ "${SETTINGS}" = "1" ]; then
    # Final pass with NO seed on the host: a warm volume holding a previously
    # persisted settings.json must be left as-is (spec: "No settings file" —
    # "whatever a previous run persisted in the home volume"). The V2
    # sentinel from the warm pass must survive untouched.
    rm -f "${SETTINGS_FIXTURE}"
    EXPECT_SETTINGS_MODE="keep"
    log "Warm cell: warm pass done; running no-seed pass (persisted settings kept)..."
    run_container
  fi
}

# ---------------------------------------------------------------------------
# Host-side assertions
# ---------------------------------------------------------------------------

assert_host() {
  local probe_file="${WORKSPACE_HOST}/smoke-probe.txt" probe_owner

  # 1 & 2. Probe file checks — skipped when RO=1 (workspace is :ro, container
  #         cannot write to it; the RO cell tests entrypoint EROFS robustness only).
  if [ "${RO}" = "0" ]; then
    # 1. The container wrote the probe file and it is non-empty.
    if [ ! -f "${probe_file}" ]; then
      die "host-side: probe file not created by container: ${probe_file}"
    fi
    if [ ! -s "${probe_file}" ]; then
      die "host-side: probe file is empty: ${probe_file}"
    fi
    log "host-side PASS: probe file exists and non-empty"

    # 2. Probe file owned by HOST_UID on the host. Bind mounts pass UIDs through
    #    numerically, so a file the container wrote as HOST_UID is owned by that
    #    same UID on the host — `stat` reads it back regardless of the runner's own
    #    UID (so this covers the uid=501 cell too). Skipped only for HOST_UID=0,
    #    where the file is root-owned and ownership round-trip is not the point.
    if [ "${HOST_UID_ARG}" != "0" ]; then
      probe_owner=$(stat -c '%u' "${probe_file}" 2>/dev/null || stat -f '%u' "${probe_file}" 2>/dev/null) \
        || die "host-side: cannot stat probe file: ${probe_file}"
      if [ "${probe_owner}" = "${HOST_UID_ARG}" ]; then
        log "host-side PASS: probe file owned by ${HOST_UID_ARG}"
      else
        die "host-side: probe file owned by ${probe_owner}, expected ${HOST_UID_ARG}"
      fi
    fi
  fi

  # The container's config writes all failed, so the host's .git/config is
  # byte-for-byte what it was before the cell.
  if cmp -s "${TMPROOT}/git-config.before" "${WORKSPACE_HOST}/.git/config"; then
    log "host-side PASS: workspace .git/config unchanged"
  else
    die "host-side: the container changed the workspace's .git/config"
  fi

  # 3. Robustness: no spurious 'entrypoint: WARN' on stderr — asserted for EVERY
  #    cell, not just RO. The entrypoint only chowns /root + /root/.claude
  #    (entrypoint.sh chown_volumes), so the :ro *workspace* mount never trips the chown→EROFS
  #    filter; the mounts that DO sit under /root are the credential opt-in mounts
  #    (--aws/--glab/--tfe/--az), so the opt-in cells are what actually pin the
  #    WARN-suppression filter (entrypoint.sh chown_volumes). Checking every cell ensures a
  #    triggering condition is covered. NOTE: CONTAINER_STDERR is overwritten per
  #    run_container(), so for a warm cell this reflects only the last pass —
  #    acceptable here since the passes differ only in the settings seed mount
  #    at /run, which the chown walk (the WARN source) never touches.
  if grep -q 'entrypoint: WARN' "${CONTAINER_STDERR}" 2>/dev/null; then
    die "host-side: unexpected 'entrypoint: WARN' on container stderr"
  fi
  log "host-side PASS: no spurious entrypoint WARN on stderr"
}

main() {
  set -euo pipefail
  parse_args "$@"
  setup_workspace
  write_docker_shim
  setup_settings
  setup_plugin
  parse_optins
  CELL_DESC="uid=${HOST_UID_ARG} gid=${HOST_GID_ARG} optins='${OPTINS}' volstate=${VOLSTATE} ro=${RO} ephemeral=${EPHEMERAL} settings=${SETTINGS}"
  log "Cell: ${CELL_DESC}"
  log "Image: ${IMAGE}"
  run_cell
  assert_host
  log "Cell PASS: ${CELL_DESC}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
