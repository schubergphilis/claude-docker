#!/usr/bin/env bats
# Unit tests for run.sh; docker, podman, gh, glab and git are stubbed as shell
# functions, so nothing here needs a container engine or network.
# Globals set here are read by the sourced run.sh functions (SC2034), and
# "~/cfg" is a deliberately literal tilde (SC2088).
# shellcheck disable=SC2034,SC2088

setup() {
  bats_require_minimum_version 1.5.0
  # shellcheck source=../../run.sh
  source "${BATS_TEST_DIRNAME}/../../run.sh"
  # What main does first: on macOS the open-file check is inode-only.
  init_shell
  export HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$HOME"
  CALLS="$BATS_TEST_TMPDIR/calls"
  : >"$CALLS"
  unset GH_TOKEN GITHUB_TOKEN GITLAB_TOKEN GITLAB_HOST CLAUDE_DOCKER_RUNTIME \
    CLAUDE_DOCKER_GH_POLICY CLAUDE_DOCKER_GLAB_POLICY CLAUDE_DOCKER_AZ_CA CLAUDE_DOCKER_API_CA \
    CLAUDE_DOCKER_ADD_HOSTS CLAUDE_DOCKER_TMUX CLAUDE_DOCKER_TEST_ENTRY CLAUDE_DOCKER_FLAGS \
    ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY ANTHROPIC_BASE_URL CLAUDE_DOCKER_GLAB_UPSTREAM XDG_STATE_HOME \
    CLAUDE_DOCKER_EGRESS_PROXY_IMAGE CLAUDE_DOCKER_EGRESS_ALLOWLIST CLAUDE_DOCKER_GH_UPSTREAM \
    CLAUDE_DOCKER_HOST_PATHS CLAUDE_DOCKER_ALLOW_SHARED_SESSION CLAUDE_DOCKER_WORKTREE_GITDIR \
    CLAUDE_DOCKER_NO_BANNER
  # Computed when run.sh was sourced, before HOME moved above.
  EGRESS_LOG_DIR="$HOME/.local/state/claude-docker/egress"
  RUNTIME=docker
  # Knobs for the docker stub: STUB_FAIL names subcommands that fail ("run",
  # or "network:connect" for one sub-subcommand), STUB_PS is the
  # stopped-container list, STUB_ALIVE the running sidecar id, STUB_LOGS what
  # `logs` prints (what the sidecar has logged so far), STUB_LOGS_ERR what it
  # prints on stderr (the container's stderr, e.g. squid's cache_log).
  # Orphan reaping: STUB_RUNNING is the running-sidecar list, STUB_LABELS what
  # inspect prints for its labels and networks, STUB_ATTACHED the containers on
  # a network. STUB_STATE is a sidecar's "<status> <exit code>", STUB_WAIT
  # what `wait` prints (an exit code).
  STUB_FAIL="" STUB_PS="" STUB_ALIVE="cid" STUB_IP="10.0.0.2"
  STUB_RUNNING="" STUB_LABELS="" STUB_ATTACHED="" STUB_STATE="running 0" STUB_WAIT="137"
  STUB_LOGS="serving initial configuration" STUB_LOGS_ERR=""
  # What the --egress-allowlist DNS probes print, and where the stub copies
  # the squid config the proxy is started with.
  STUB_PROBE_CONTROL="ADDR 93.184.215.14" STUB_PROBE_CHECK="ERR ENOTFOUND"
  STUB_SQUID_CONF="$BATS_TEST_TMPDIR/squid-mounted.conf"
  docker() {
    echo "docker $*" >>"$CALLS"
    case " $STUB_FAIL " in *" $1 "*|*" $1:${2:-} "*) return 1 ;; esac
    case "$1" in
      ps)
        if [ "$2" = "-aq" ]; then [ -z "$STUB_PS" ] || printf '%s\n' $STUB_PS
        else case "$*" in
          *status=running*) [ -z "$STUB_RUNNING" ] || printf '%s\n' $STUB_RUNNING ;;
          *network=*) [ -z "$STUB_ATTACHED" ] || printf '%s\n' $STUB_ATTACHED ;;
          *) echo "$STUB_ALIVE" ;;
        esac; fi ;;
      network) [ "$2" = "ls" ] && echo "net1"; return 0 ;;
      cp) echo "CA" >"$3" ;;
      inspect)
        case "$*" in
          *claude-docker.started*) echo "$STUB_LABELS" ;;
          *.State.Status*) echo "$STUB_STATE" ;;
          *) echo "$STUB_IP" ;;
        esac ;;
      wait) echo "$STUB_WAIT" ;;
      run)
        local a
        case "$*" in
          *-probe-control*) echo "$STUB_PROBE_CONTROL" ;;
          *-probe-check*) echo "$STUB_PROBE_CHECK" ;;
        esac
        for a in "$@"; do
          case "$a" in *:/etc/squid/squid.conf:ro) cp "${a%:/etc/squid/squid.conf:ro}" "$STUB_SQUID_CONF" ;; esac
        done ;;
      logs)
        printf '%s\n' "$STUB_LOGS"
        [ -z "$STUB_LOGS_ERR" ] || printf '%s\n' "$STUB_LOGS_ERR" >&2 ;;
    esac
    return 0
  }
  podman() { echo "podman $*" >>"$CALLS"; }
  gh() { echo "gh $*" >>"$CALLS"; echo "gho_stub"; }
  glab() { echo "glab $*" >>"$CALLS"; [ "$2" = "get" ] && [ "$3" = "token" ] && echo "glpat_stub"; return 0; }
  git() {
    case "$*" in
      "config --global --get user.name") echo "Ada Lovelace" ;;
      "config --global --get user.email") echo "ada@example.com" ;;
      *) return 1 ;;
    esac
  }
  sleep() { :; }
  WS="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$WS"
}

# Race tests start a background swapper; never leave it running.
teardown() {
  [ -z "${SWAPPER:-}" ] || kill "$SWAPPER" 2>/dev/null || true
}

# Newline-joined array, for substring assertions.
lines_of() { printf '%s\n' "$@"; }

# `set -e` is ignored inside `run`, so paths that depend on it run in a fresh
# bash: run_script executes run.sh itself, run_script_fn sources it under
# `set -euo pipefail` and evals $1. The stubs reach the child as exported
# functions.
export_stubs() {
  export -f docker podman gh glab git sleep
  export CALLS STUB_FAIL STUB_PS STUB_ALIVE STUB_IP STUB_LOGS STUB_LOGS_ERR \
    STUB_RUNNING STUB_LABELS STUB_ATTACHED STUB_STATE STUB_WAIT \
    STUB_PROBE_CONTROL STUB_PROBE_CHECK STUB_SQUID_CONF
}
run_script() {
  export_stubs
  run "${BATS_TEST_DIRNAME}/../../run.sh" "$@"
}
run_script_fn() {
  export_stubs
  run bash -c 'set -euo pipefail; source "$1"; RUNTIME=docker; eval "$2"' _ \
    "${BATS_TEST_DIRNAME}/../../run.sh" "$1"
}

# --- parse_args ---

@test "parse_args: unknown flag is rejected" {
  run parse_args --bogus
  [ "$status" -eq 1 ]
  [ "$output" = "claude-docker: unknown flag '--bogus' (use -- to pass flags to claude)" ]
}

@test "parse_args: --help prints usage and exits 0" {
  run parse_args --help --bogus
  [ "$status" -eq 0 ]
  [[ "$output" == Usage:* ]]
  [[ "$output" != *"unknown flag"* ]]
}

@test "parse_args: flags, workspaces and passthrough after --" {
  parse_args --yolo --gh --ro a b -- --resume --bogus
  [ "$WITH_GH" = 1 ] && [ "$RO_WORKSPACES" = 1 ]
  [ "$(lines_of "${WORKSPACES[@]}")" = "$(printf 'a\nb')" ]
  [ "$(lines_of "${CLAUDE_FLAGS[@]}")" = "$(printf -- '--dangerously-skip-permissions\n--resume\n--bogus')" ]
}

@test "parse_args: workspace defaults to PWD" {
  cd "$WS"
  parse_args
  [ "${WORKSPACES[0]}" = "$WS" ]
}

@test "parse_args: --ro=PATH marks only that workspace, in order" {
  parse_args a --ro=b c
  [ "$(lines_of "${WORKSPACES[@]}")" = "$(printf 'a\nb\nc')" ]
  [ "$(lines_of "${WORKSPACES_RO[@]}")" = "$(printf '0\n1\n0')" ]
  [ "$RO_WORKSPACES" = 0 ]
}

@test "parse_args: --ro=~/x expands the tilde" {
  parse_args a '--ro=~/x'
  [ "${WORKSPACES[1]}" = "$HOME/x" ]
}

@test "parse_args: --ro=PATH counts as a workspace, so PWD is not added" {
  cd "$WS"
  parse_args --ro=b --ro=c
  [ "$(lines_of "${WORKSPACES[@]}")" = "$(printf 'b\nc')" ]
  [ "$(lines_of "${WORKSPACES_RO[@]}")" = "$(printf '1\n1')" ]
}

@test "parse_args: --ro=. mounts PWD read-only as the working dir" {
  cd "$WS"
  parse_args --ro=.
  build_workspace_mounts
  [ "$CWD" = /workspaces/repo ]
  [ "$(lines_of "${MOUNT_ARGS[@]}")" = "$(printf -- '-v\n%s:/workspaces/repo:ro' "$WS")" ]
}

@test "parse_args: empty --ro= is rejected" {
  run parse_args --ro= a
  [ "$status" -eq 1 ]
  [[ "$output" == *"--ro= needs a path"* ]]
}

@test "parse_args: --iterm and --tmux set CLAUDE_DOCKER_TMUX" {
  parse_args --iterm
  [ "$CLAUDE_DOCKER_TMUX" = cc ]
  parse_args --tmux
  [ "$CLAUDE_DOCKER_TMUX" = 1 ]
}

@test "parse_args: expands a leading ~/ in the config dir" {
  CLAUDE_CONFIG_DIR="~/cfg"
  parse_args
  [ "$CLAUDE_CONFIG_DIR" = "$HOME/cfg" ]
}

@test "parse_args: leaves ~user paths alone" {
  parse_args "--claude-dir=~alice/cfg"
  [ "$CLAUDE_CONFIG_DIR" = "~alice/cfg" ]
}

# --- validate_opts ---

@test "validate_opts: --gh with --gh-direct is rejected" {
  WITH_GH=1 WITH_GH_DIRECT=1
  run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == *"--gh and --gh-direct are mutually exclusive"* ]]
}

@test "validate_opts: --glab with --glab-direct is rejected" {
  WITH_GLAB=1 WITH_GLAB_DIRECT=1
  run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == *"--glab and --glab-direct are mutually exclusive"* ]]
}

@test "validate_opts: --api with --api-direct is rejected" {
  WITH_API=1 WITH_API_DIRECT=1 ANTHROPIC_API_KEY=k
  run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == *"--api and --api-direct are mutually exclusive"* ]]
}

@test "validate_opts: --api-direct without a token is rejected too" {
  WITH_API_DIRECT=1
  run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == *"--api needs ANTHROPIC_AUTH_TOKEN or ANTHROPIC_API_KEY"* ]]
}

@test "validate_opts: --api needs an http(s) ANTHROPIC_BASE_URL" {
  WITH_API=1 ANTHROPIC_API_KEY=k ANTHROPIC_BASE_URL=llm.example.com
  run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == *"must start with http:// or https://"* ]]
  WITH_API=0 WITH_API_DIRECT=1
  run validate_opts
  [ "$status" -eq 0 ]
}

@test "validate_opts: missing CLAUDE_DOCKER_GLAB_POLICY is fatal under --glab only" {
  WITH_GLAB=1 CLAUDE_DOCKER_GLAB_POLICY="$BATS_TEST_TMPDIR/nope.caddy"
  run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == *"CLAUDE_DOCKER_GLAB_POLICY '$BATS_TEST_TMPDIR/nope.caddy' is not a readable file"* ]]
  WITH_GLAB=0 WITH_GLAB_DIRECT=1
  run validate_opts
  [ "$status" -eq 0 ]
}

@test "validate_opts: --api without a token is rejected" {
  WITH_API=1 ANTHROPIC_API_KEY=""
  run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == *"--api needs ANTHROPIC_AUTH_TOKEN or ANTHROPIC_API_KEY"* ]]
}

@test "validate_opts: --egress-lock stores the endpoint host lowercased" {
  WITH_API=1 WITH_EGRESS_LOCK=1 ANTHROPIC_AUTH_TOKEN=t
  ANTHROPIC_BASE_URL="https://u:p@LLM.Example.EU:443/v1"
  validate_opts
  [ "$egress_api_host" = "llm.example.eu" ]
}

@test "validate_opts: --egress-lock takes the endpoint port, else the scheme default" {
  # --api-direct: --api itself refuses a scheme that isn't lowercase http(s).
  WITH_API_DIRECT=1 WITH_EGRESS_LOCK=1 ANTHROPIC_AUTH_TOKEN=t
  local url want
  for url in "https://gw.eu/v1=443" "http://litellm/=80" "HTTP://litellm=80" \
             "https://u:p@gw.eu:8443/v1=8443" "http://litellm:4000=4000" "https://gw.eu:08443=8443"; do
    want="${url##*=}"
    ANTHROPIC_BASE_URL="${url%=*}"
    validate_opts
    [ "$egress_api_port" = "$want" ] || { echo "$ANTHROPIC_BASE_URL -> '$egress_api_port', want $want"; return 1; }
  done
}

@test "gen_egress_squid_conf: the endpoint port is opened for the endpoint only, below the address denies" {
  egress_api_host=gw.eu egress_api_port=8443
  run gen_egress_squid_conf
  [[ "$output" == *$'\nacl egress_model_port port 8443\n'* ]]
  [[ "$output" == *$'\nacl egress_metadata_addrs dst 100.100.100.200/32 fd00:ec2::254/128\n'* ]]
  local rules
  rules=$(grep '^http_access' <<<"$output")
  [ "$rules" = "http_access deny manager
http_access deny egress_metadata_names
http_access deny egress_metadata_addrs
http_access deny egress_linklocal
http_access deny egress_loopback
http_access allow egress_model_endpoint egress_model_port
http_access deny !egress_ports
http_access deny CONNECT !egress_tls_port
http_access allow egress_model_endpoint
http_access deny egress_model_providers
http_access allow all" ]
}

@test "validate_opts: --egress-lock needs --api or --api-direct" {
  WITH_EGRESS_LOCK=1 ANTHROPIC_BASE_URL=https://gw.eu ANTHROPIC_AUTH_TOKEN=t
  run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == *"--egress-lock needs --api or --api-direct"* ]]
  WITH_API_DIRECT=1
  validate_opts
  [ "$egress_api_host" = gw.eu ]
}

@test "gen_egress_squid_conf: the auth-proxy sidecar's own ports are opened for its names only" {
  egress_api_host=gw.eu egress_api_port=443
  API_SIDECAR_ACTIVE=1 GLAB_SIDECAR_ACTIVE=1 GLAB_PROXY_HOST=gl.example.com:8443
  run gen_egress_squid_conf
  [[ "$output" == *$'\nacl egress_auth_proxy_api dstdomain -n claude-docker-api-proxy\nacl egress_auth_proxy_api_port port 8080\n'* ]]
  [[ "$output" == *$'\nacl egress_auth_proxy_glab dstdomain -n gl.example.com\nacl egress_auth_proxy_glab_port port 8443\n'* ]]
  # Below the address denies, above the generic port denies.
  [[ "$output" == *$'http_access deny egress_loopback\nhttp_access allow egress_model_endpoint egress_model_port\nhttp_access allow egress_auth_proxy_api egress_auth_proxy_api_port\nhttp_access allow egress_auth_proxy_glab egress_auth_proxy_glab_port\nhttp_access deny !egress_ports\n'* ]]
}

@test "gen_egress_squid_conf: no sidecar, or a glab host without a port, adds no rule" {
  egress_api_host=gw.eu egress_api_port=443
  GLAB_SIDECAR_ACTIVE=1 GLAB_PROXY_HOST=gl.example.com
  run gen_egress_squid_conf
  [[ "$output" != *egress_auth_proxy* ]]
}

@test "validate_opts: --egress-lock refuses a provider host in any case" {
  WITH_API=1 WITH_EGRESS_LOCK=1 ANTHROPIC_AUTH_TOKEN=t
  ANTHROPIC_BASE_URL="https://Api.Anthropic.com"
  run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == *"points at one ('api.anthropic.com')"* ]]
}

@test "validate_opts: --egress-lock reads the host before a ? or #, not after an @ in it" {
  # The authority ends at the first /, ? or #: these name api.anthropic.com,
  # which the --api sidecar would dial, not the gateway after the @.
  WITH_API=1 WITH_EGRESS_LOCK=1 ANTHROPIC_AUTH_TOKEN=t
  local url
  for url in 'https://api.anthropic.com?@gw.example.eu' 'https://api.anthropic.com#@gw.example.eu' \
             'https://api.anthropic.com?x=1@gw.example.eu/v1'; do
    ANTHROPIC_BASE_URL="$url"
    run validate_opts
    [ "$status" -eq 1 ] || { echo "accepted: $url"; return 1; }
    [[ "$output" == *"points at one ('api.anthropic.com')"* ]]
  done
}

@test "validate_opts: --egress-lock records the host the --api sidecar dials" {
  WITH_API=1 WITH_EGRESS_LOCK=1 ANTHROPIC_AUTH_TOKEN=t
  local url want
  for url in 'https://gw.example.eu?@other.example=gw.example.eu' \
             'https://gw.example.eu#@other.example=gw.example.eu' \
             'https://u:p@gw.example.eu:8443/v1?next=@other.example=gw.example.eu' \
             'https://gw.example.eu/v1/?a=b=gw.example.eu'; do
    want="${url##*=}"
    ANTHROPIC_BASE_URL="${url%=*}"
    validate_opts
    [ "$egress_api_host" = "$want" ] || { echo "lock: $ANTHROPIC_BASE_URL -> $egress_api_host"; return 1; }
    mkdir -p "$BATS_TEST_TMPDIR/sites"
    stage_api_proxy_site "$BATS_TEST_TMPDIR"
    local dialed="${API_PROXY_UPSTREAM#*://}"
    dialed="${dialed##*@}"
    [ "${dialed%:*}" = "$want" ] || { echo "sidecar: $ANTHROPIC_BASE_URL -> $API_PROXY_UPSTREAM"; return 1; }
  done
}

@test "validate_opts: --egress-lock refuses a URL that would need JSON escaping" {
  WITH_API=1 WITH_EGRESS_LOCK=1 ANTHROPIC_AUTH_TOKEN=t
  local url
  for url in 'https://gw.eu/"x' 'https://gw.eu/a\b' "https://gw.eu/a'b" $'https://gw.eu/a\tb'; do
    ANTHROPIC_BASE_URL="$url"
    run validate_opts
    [ "$status" -eq 1 ] || { echo "accepted: $url"; return 1; }
    [[ "$output" == *"has characters a URL may not contain"* ]]
  done
  ANTHROPIC_BASE_URL='https://u:p@gw.eu:8443/v1?a=1&b=%20'
  validate_opts
}

@test "gen_egress_managed_settings: under the --api sidecar, pins the sidecar's URL" {
  ANTHROPIC_BASE_URL=https://gw.eu/v1 API_SIDECAR_ACTIVE=1
  run gen_egress_managed_settings http://10.89.0.2:3128
  [[ "$output" == *'"ANTHROPIC_BASE_URL": "http://claude-docker-api-proxy:8080",'* ]]
  [[ "$output" != *gw.eu* ]]
}

@test "gen_egress_managed_settings: pins the endpoint and the proxy env, and switches the other backends off" {
  ANTHROPIC_BASE_URL='https://u:p@gw.eu:8443/v1?a=1&b=%20'
  run gen_egress_managed_settings http://10.89.0.2:3128
  [ "$status" -eq 0 ]
  # Exactly these keys, as Claude Code reads them: valid JSON, env strings.
  [ "$(printf '%s' "$output" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin), sort_keys=True))')" = \
    '{"env": {"ANTHROPIC_BASE_URL": "https://u:p@gw.eu:8443/v1?a=1&b=%20", "CLAUDE_CODE_USE_ANTHROPIC_AWS": "0", "CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD": "0", "CLAUDE_CODE_USE_BEDROCK": "0", "CLAUDE_CODE_USE_FOUNDRY": "0", "CLAUDE_CODE_USE_GATEWAY": "0", "CLAUDE_CODE_USE_GATEWAY_AUTH": "0", "CLAUDE_CODE_USE_MANTLE": "0", "CLAUDE_CODE_USE_VERTEX": "0", "HTTPS_PROXY": "http://10.89.0.2:3128", "HTTP_PROXY": "http://10.89.0.2:3128", "NO_PROXY": "localhost,127.0.0.1,::1", "http_proxy": "http://10.89.0.2:3128", "https_proxy": "http://10.89.0.2:3128", "no_proxy": "localhost,127.0.0.1,::1"}}' ]
}

@test "validate_opts: missing CLAUDE_DOCKER_AZ_CA is fatal" {
  WITH_AZ=1 CLAUDE_DOCKER_AZ_CA="$BATS_TEST_TMPDIR/nope.pem"
  run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == *"CLAUDE_DOCKER_AZ_CA '$BATS_TEST_TMPDIR/nope.pem' is not a file"* ]]
}

@test "validate_opts: missing CLAUDE_DOCKER_GH_POLICY is fatal under --gh" {
  WITH_GH=1 CLAUDE_DOCKER_GH_POLICY="$BATS_TEST_TMPDIR/nope.caddy"
  run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == *"CLAUDE_DOCKER_GH_POLICY '$BATS_TEST_TMPDIR/nope.caddy' is not a readable file"* ]]
}

@test "validate_opts: a directory as CLAUDE_DOCKER_GH_POLICY is fatal" {
  WITH_GH=1 CLAUDE_DOCKER_GH_POLICY="$BATS_TEST_TMPDIR"
  run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == *"is not a readable file"* ]]
}

@test "validate_opts: an unreadable CLAUDE_DOCKER_GH_POLICY is fatal" {
  [ "$(id -u)" != 0 ] || skip "root can read any file"
  WITH_GH=1 CLAUDE_DOCKER_GH_POLICY="$BATS_TEST_TMPDIR/p.caddy"
  : >"$CLAUDE_DOCKER_GH_POLICY"
  chmod 000 "$CLAUDE_DOCKER_GH_POLICY"
  run validate_opts
  [ "$status" -eq 1 ]
}

@test "validate_opts: CLAUDE_DOCKER_GH_POLICY is ignored without --gh" {
  CLAUDE_DOCKER_GH_POLICY="$BATS_TEST_TMPDIR/nope.caddy"
  run validate_opts
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "validate_opts: CLAUDE_DOCKER_ADD_HOSTS splits IPv4 and IPv6 entries" {
  CLAUDE_DOCKER_ADD_HOSTS="gitlab.example.com:10.1.2.3,v6.example.com:fd00::1"
  validate_opts
  [ "$(lines_of "${ADD_HOSTS[@]}")" = $'gitlab.example.com:10.1.2.3\nv6.example.com:fd00::1' ]
}

@test "validate_opts: a CLAUDE_DOCKER_ADD_HOSTS entry without an ip is fatal" {
  CLAUDE_DOCKER_ADD_HOSTS="ok.example.com:10.0.0.1,gitlab.example.com"
  run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == *"entry 'gitlab.example.com' is not host:ip"* ]]
}

@test "validate_opts: a CLAUDE_DOCKER_ADD_HOSTS entry with a space is fatal" {
  CLAUDE_DOCKER_ADD_HOSTS="a.example.com:10.0.0.1, b.example.com:10.0.0.2"
  run validate_opts
  [ "$status" -eq 1 ]
}

# --- select_runtime ---

@test "select_runtime: CLAUDE_DOCKER_RUNTIME outside the allowlist is rejected" {
  CLAUDE_DOCKER_RUNTIME=evil
  run select_runtime
  [ "$status" -eq 1 ]
  [ "$output" = "claude-docker: CLAUDE_DOCKER_RUNTIME must be 'docker' or 'podman', got 'evil'" ]
}

@test "select_runtime: podman is accepted" {
  CLAUDE_DOCKER_RUNTIME=podman
  select_runtime
  [ "$RUNTIME" = podman ]
}

@test "select_runtime: auto-detect prefers docker" {
  RUNTIME=""
  select_runtime
  [ "$RUNTIME" = docker ]
}

@test "select_runtime: no engine on PATH fails" {
  unset -f docker podman
  PATH="$BATS_TEST_TMPDIR/empty" run select_runtime
  [ "$status" -eq 1 ]
  [[ "$output" == *"no container runtime found"* ]]
}

@test "select_runtime: requested engine missing from PATH fails" {
  unset -f podman
  CLAUDE_DOCKER_RUNTIME=podman
  PATH="$BATS_TEST_TMPDIR/empty" run select_runtime
  [ "$status" -eq 1 ]
  [[ "$output" == *"requested runtime 'podman' not found on PATH"* ]]
}

# --- prune_stale_auth_proxy ---

@test "prune_stale_auth_proxy: removes stopped sidecars and stale networks" {
  STUB_PS="old1 old2"
  prune_stale_auth_proxy
  grep -qx "docker rm -f old1" "$CALLS"
  grep -qx "docker rm -f old2" "$CALLS"
  grep -qx "docker network rm net1" "$CALLS"
}

@test "prune_stale_auth_proxy: sweeps the legacy claude-gh names too, stopped only" {
  prune_stale_auth_proxy
  for prefix in claude-auth claude-gh; do
    grep -qx "docker ps -aq --filter name=^$prefix-proxy- --filter status=exited --filter status=created --filter status=dead" "$CALLS"
    grep -qx "docker network ls -q --filter name=^$prefix-" "$CALLS"
  done
  # The unconditional removal lists stopped containers only.
  run ! grep -q "^docker ps -aq .*status=running" "$CALLS"
}

@test "prune_stale_auth_proxy: also sweeps stopped egress proxies and egress networks" {
  prune_stale_auth_proxy
  grep -q "^docker ps -aq --filter name=^claude-egress-proxy- .*--filter status=exited" "$CALLS"
  grep -qx "docker network ls -q --filter name=^claude-egress-" "$CALLS"
  # Running proxies belong to live sessions: only stopped states are listed.
  run ! grep -q "^docker ps -aq --filter name=^claude-egress-proxy-$" "$CALLS"
}

@test "prune_stale_auth_proxy: failures never abort the run" {
  STUB_PS="old1" STUB_FAIL="rm ps network"
  run prune_stale_auth_proxy
  [ "$status" -eq 0 ]
}

# --- reap_orphaned_sidecars ---

# A PID that is not running: a finished background job's.
dead_pid() { sh -c 'exit 0' & wait "$!"; echo "$!"; }
# The owner label for PID $1 in this shell's host and PID namespace.
owner_here() { echo "$(uname -n):$(pid_ns):$1"; }
# What the stub's inspect prints: name|started|owner|log label|networks.
labels() { STUB_LABELS="$1|$2|$3|$4|$5"; }

@test "reap_orphaned_sidecars: removes a sidecar whose run.sh here is gone and nothing else is attached" {
  STUB_RUNNING="orphan" STUB_ATTACHED="claude-auth-proxy-x"
  labels /claude-auth-proxy-x "$(date +%s)" "$(owner_here "$(dead_pid)")" "" "claude-auth-x "
  run reap_orphaned_sidecars claude-auth
  grep -qx "docker ps -a --filter network=claude-auth-x --format {{.Names}}" "$CALLS"
  grep -qx "docker rm -f orphan" "$CALLS"
  [ "$output" = "claude-docker: removed claude-auth-proxy-x, left running by a session whose run.sh was killed" ]
}

@test "reap_orphaned_sidecars: keeps a sidecar whose run.sh is still running (session still starting)" {
  STUB_RUNNING="starting" STUB_ATTACHED=""
  labels claude-auth-proxy-x "$(( $(date +%s) - 86400 ))" "$(owner_here $$)" "" "claude-auth-x "
  reap_orphaned_sidecars claude-auth
  run ! grep -q "rm -f starting" "$CALLS"
}

@test "reap_orphaned_sidecars: keeps a days-old sidecar with its agent attached" {
  STUB_RUNNING="live" STUB_ATTACHED="claude-auth-proxy-x sleepy_agent"
  labels claude-auth-proxy-x "$(( $(date +%s) - 3 * 86400 ))" "$(owner_here "$(dead_pid)")" "" "claude-auth-x claude-egress-x "
  reap_orphaned_sidecars claude-auth
  run ! grep -q "rm -f live" "$CALLS"
}

@test "reap_orphaned_sidecars: keeps unlabelled sidecars from older versions" {
  STUB_RUNNING="legacy"
  labels claude-gh-proxy-x "" "" "" "claude-gh-x "
  reap_orphaned_sidecars claude-gh
  run ! grep -q "rm -f legacy" "$CALLS"
}

@test "reap_orphaned_sidecars: same host, other PID namespace: the PID is not trusted, only the grace" {
  # WSL2 distros and Git Bash share the Windows host name but not PIDs: our
  # own live PID means nothing there.
  STUB_RUNNING="wsl" STUB_ATTACHED=""
  labels claude-auth-proxy-x "$(( $(date +%s) - 60 ))" "$(uname -n):999999999:$(dead_pid)" "" "claude-auth-x "
  reap_orphaned_sidecars claude-auth 2>/dev/null
  run ! grep -q "rm -f wsl" "$CALLS"
  labels claude-auth-proxy-x "$(( $(date +%s) - ORPHAN_GRACE - 60 ))" "$(uname -n):999999999:$$" "" "claude-auth-x "
  reap_orphaned_sidecars claude-auth 2>/dev/null
  grep -qx "docker rm -f wsl" "$CALLS"
}

@test "reap_orphaned_sidecars: a sidecar from another host goes only after the grace" {
  STUB_RUNNING="remote" STUB_ATTACHED="claude-auth-proxy-x"
  labels claude-auth-proxy-x "$(( $(date +%s) - 60 ))" "other-host.invalid:0:1" "" "claude-auth-x "
  reap_orphaned_sidecars claude-auth 2>/dev/null
  run ! grep -q "rm -f remote" "$CALLS"
  labels claude-auth-proxy-x "$(( $(date +%s) - ORPHAN_GRACE - 60 ))" "other-host.invalid:0:1" "" "claude-auth-x "
  reap_orphaned_sidecars claude-auth 2>/dev/null
  grep -qx "docker rm -f remote" "$CALLS"
}

@test "reap_orphaned_sidecars: a failed attachment lookup keeps the sidecar" {
  STUB_RUNNING="unsure" STUB_FAIL="ps:-a"
  labels claude-auth-proxy-x "$(date +%s)" "$(owner_here "$(dead_pid)")" "" "claude-auth-x "
  run reap_orphaned_sidecars claude-auth
  grep -q "^docker ps -a --filter network=claude-auth-x" "$CALLS"
  run ! grep -q "rm -f unsure" "$CALLS"
}

@test "reap_orphaned_sidecars: an orphaned egress proxy's log is saved under its session's name first" {
  STUB_RUNNING="egress" STUB_LOGS="1.000 5 10.0.0.3 TCP_TUNNEL/200 0 CONNECT example.org:443"
  labels /claude-egress-proxy-abc "$(date +%s)" "$(owner_here "$(dead_pid)")" 20260101T000000Z-abc "claude-egress-abc claude-egress-out-abc "
  run reap_orphaned_sidecars claude-egress
  [ "$(cat "$EGRESS_LOG_DIR/20260101T000000Z-abc.log")" = "$STUB_LOGS" ]
  [ "$(stat -c %a "$EGRESS_LOG_DIR/20260101T000000Z-abc.log" 2>/dev/null || stat -f %Lp "$EGRESS_LOG_DIR/20260101T000000Z-abc.log")" = 600 ]
  [ "$(grep -n "^docker logs egress" "$CALLS" | cut -d: -f1)" -lt "$(grep -n "^docker rm -f egress" "$CALLS" | cut -d: -f1)" ]
  [[ "$output" == *"saved the egress log of claude-egress-proxy-abc"* ]]
}

@test "reap_orphaned_sidecars: the orphan's log keeps squid's stderr out, and never replaces an existing log" {
  STUB_RUNNING="egress" STUB_LOGS="access line" STUB_LOGS_ERR="squid cache.log line"
  mkdir -p "$EGRESS_LOG_DIR"
  echo existing >"$EGRESS_LOG_DIR/20260101T000000Z-abc.log"
  labels claude-egress-proxy-abc "$(date +%s)" "$(owner_here "$(dead_pid)")" 20260101T000000Z-abc "claude-egress-abc "
  reap_orphaned_sidecars claude-egress 2>/dev/null
  [ "$(cat "$EGRESS_LOG_DIR/20260101T000000Z-abc.log")" = existing ]
  [ "$(cat "$EGRESS_LOG_DIR/20260101T000000Z-abc.orphan.log")" = "access line" ]
  grep -qx "docker rm -f egress" "$CALLS"
}

@test "reap_orphaned_sidecars: an egress proxy whose log can't be saved is kept" {
  STUB_RUNNING="egress" STUB_FAIL="logs"
  labels claude-egress-proxy-abc "$(date +%s)" "$(owner_here "$(dead_pid)")" 20260101T000000Z-abc "claude-egress-abc "
  run reap_orphaned_sidecars claude-egress
  run ! grep -q "rm -f egress" "$CALLS"
  # Nothing half-written under the session's name, and no temp file left.
  [ -z "$(ls -A "$EGRESS_LOG_DIR")" ]
  # A label that isn't a session base name (no path tricks) keeps it too.
  STUB_FAIL=""
  labels claude-egress-proxy-abc "$(date +%s)" "$(owner_here "$(dead_pid)")" "../../x" "claude-egress-abc "
  reap_orphaned_sidecars claude-egress 2>/dev/null
  run ! grep -q "rm -f egress" "$CALLS"
  [ ! -e "$EGRESS_LOG_DIR/../../x.log" ]
}

@test "prune_stale_auth_proxy: keeps a stopped sidecar while its agent is attached (crashed mid-session)" {
  STUB_PS="crashed" STUB_ATTACHED="claude-egress-proxy-abc sleepy_agent"
  labels /claude-egress-proxy-abc "$(date +%s)" "$(owner_here "$(dead_pid)")" 20260101T000000Z-abc "claude-egress-abc "
  prune_stale_auth_proxy
  grep -q "^docker ps -a --filter network=claude-egress-abc" "$CALLS"
  run ! grep -q "rm -f crashed" "$CALLS"
  run ! grep -q "^docker logs crashed" "$CALLS"
}

@test "prune_stale_auth_proxy: keeps a stopped sidecar when the attachment lookup fails" {
  STUB_PS="unsure" STUB_FAIL="ps:-a"
  labels claude-auth-proxy-x "" "" "" "claude-auth-x "
  prune_stale_auth_proxy
  run ! grep -q "rm -f unsure" "$CALLS"
}

@test "prune_stale_auth_proxy: a stopped orphaned egress proxy's log is saved before it is removed" {
  STUB_PS="stopped" STUB_ATTACHED="claude-egress-proxy-abc" STUB_LOGS="access line"
  # Its owner PID is ours, so alive: a stopped container ignores it (PIDs are
  # reused after a reboot).
  labels /claude-egress-proxy-abc "$(date +%s)" "$(owner_here $$)" 20260101T000000Z-abc "claude-egress-abc "
  prune_stale_auth_proxy 2>/dev/null
  [ "$(cat "$EGRESS_LOG_DIR/20260101T000000Z-abc.log")" = "access line" ]
  # STUB_PS answers for every prefix: compare the first save and removal.
  [ "$(grep -n "^docker logs stopped" "$CALLS" | head -1 | cut -d: -f1)" -lt "$(grep -n "^docker rm -f stopped" "$CALLS" | head -1 | cut -d: -f1)" ]
}

@test "prune_stale_auth_proxy: a stopped egress proxy whose log can't be saved is kept" {
  STUB_PS="stopped" STUB_FAIL="logs"
  labels claude-egress-proxy-abc "" "" 20260101T000000Z-abc "claude-egress-abc "
  prune_stale_auth_proxy 2>/dev/null
  run ! grep -q "rm -f stopped" "$CALLS"
}

@test "prune_stale_auth_proxy: reaps running orphans for every prefix" {
  prune_stale_auth_proxy
  for prefix in claude-auth claude-gh claude-egress; do
    grep -qx "docker ps -q --filter name=^$prefix-proxy- --filter status=running" "$CALLS"
  done
}

@test "set_sidecar_labels: start time and owning run.sh" {
  set_sidecar_labels
  [ "${SIDECAR_LABELS[0]}" = --label ]
  [[ "${SIDECAR_LABELS[1]}" =~ ^claude-docker\.started=[0-9]+$ ]]
  [ "${SIDECAR_LABELS[3]}" = "claude-docker.owner=$(owner_here $$)" ]
}

@test "pid_ns: a number; Git Bash and MSYS2 key it by the installation root" {
  [[ "$(pid_ns)" =~ ^[0-9]+$ ]]
  readlink() { return 1; }
  # Whatever uname -s says (MSYS2 uses $MSYSTEM, e.g. UCRT64_NT-10.0).
  cygpath() { echo "C:/Program Files/Git"; }
  local a b
  a=$(pid_ns)
  cygpath() { echo "C:/msys64"; }
  b=$(pid_ns)
  [[ "$a" =~ ^[0-9]+$ ]] && [ "$a" != "$b" ]
}

# --- watch_sidecar / report_sidecar_exit ---

@test "watch_sidecar: a sidecar exit is announced" {
  SIDECAR_WATCHERS=()
  watch_sidecar claude-auth-proxy-x "auth-proxy sidecar" "gh access through it fails from here on" 2>"$BATS_TEST_TMPDIR/err"
  wait "${SIDECAR_WATCHERS[0]}"
  grep -q "the auth-proxy sidecar claude-auth-proxy-x stopped (exit code 137); gh access through it fails from here on" "$BATS_TEST_TMPDIR/err"
  grep -qx "docker wait claude-auth-proxy-x" "$CALLS"
}

@test "watch_sidecar: a failed wait (sidecar removed) prints nothing" {
  SIDECAR_WATCHERS=() STUB_FAIL="wait"
  watch_sidecar claude-auth-proxy-x "auth-proxy sidecar" "x" 2>"$BATS_TEST_TMPDIR/err"
  wait "${SIDECAR_WATCHERS[0]}"
  [ ! -s "$BATS_TEST_TMPDIR/err" ]
}

@test "report_sidecar_exit: prints the exit code and last log lines of a stopped sidecar" {
  SESSION_STARTED=1 STUB_STATE="exited 2" STUB_LOGS="panic: boom"
  run report_sidecar_exit claude-auth-proxy-x "auth-proxy sidecar"
  [ "$status" -eq 0 ]
  [[ "$output" == *"the auth-proxy sidecar claude-auth-proxy-x stopped during the session (exited, exit code 2)"* ]]
  [[ "$output" == *"  | panic: boom"* ]]
}

@test "report_sidecar_exit: silent for a running sidecar or before the session started" {
  SESSION_STARTED=1 STUB_STATE="running 0"
  run report_sidecar_exit claude-auth-proxy-x "auth-proxy sidecar"
  [ -z "$output" ]
  SESSION_STARTED=0 STUB_STATE="exited 2"
  run report_sidecar_exit claude-auth-proxy-x "auth-proxy sidecar"
  [ -z "$output" ]
}

@test "watch_sidecars: watches the auth proxy and the egress proxy that are active" {
  SIDECAR_WATCHERS=() AUTH_PROXY_SERVICES="gh" WITH_EGRESS_LOCK=1
  AUTH_PROXY_SIDECAR=claude-auth-proxy-x EGRESS_SIDECAR=claude-egress-proxy-x
  watch_sidecars 2>/dev/null
  [ "${#SIDECAR_WATCHERS[@]}" = 2 ]
  [ "$SESSION_STARTED" = 1 ]
  wait
}

# --- detect_msys / hostpath ---

@test "detect_msys: Git Bash disables argv path conversion" {
  uname() { echo MINGW64_NT-10.0; }
  detect_msys
  [ "$IS_MSYS" = 1 ]
  [ "$MSYS_NO_PATHCONV" = 1 ]
  [ "$MSYS2_ARG_CONV_EXCL" = '*' ]
}

@test "detect_msys: Linux leaves IS_MSYS off" {
  uname() { echo Linux; }
  detect_msys
  [ "$IS_MSYS" = 0 ]
}

@test "detect_msys: Git Bash uses UID 1000 and passes no git config" {
  uname() { echo MINGW64_NT-10.0; }
  detect_msys
  [ "$HOST_UID" = 1000 ] && [ "$HOST_GID" = 1000 ]
  [ "${#GIT_CFG[@]}" -eq 0 ]
}

@test "detect_msys: Linux keeps id -u and adds no git config" {
  uname() { echo Linux; }
  detect_msys
  [ "$HOST_UID" = "$(id -u)" ] && [ "$HOST_GID" = "$(id -g)" ]
  [ "${#GIT_CFG[@]}" -eq 0 ]
}

@test "hostpath: identity off MSYS" {
  run hostpath "/c/Users/me dir"
  [ "$output" = "/c/Users/me dir" ]
}

@test "hostpath: cygpath -m under MSYS" {
  IS_MSYS=1
  cygpath() { echo "cygpath $*"; }
  run hostpath /c/Users/me
  [ "$output" = "cygpath -m /c/Users/me" ]
}

# --- build_workspace_mounts ---

@test "build_workspace_mounts: mounts each workspace and sets CWD" {
  mkdir -p "$BATS_TEST_TMPDIR/other"
  WORKSPACES=("$WS" "$BATS_TEST_TMPDIR/other") RO_WORKSPACES=1
  build_workspace_mounts
  [ "$CWD" = /workspaces/repo ]
  [ "$(lines_of "${MOUNT_ARGS[@]}")" = "$(printf -- '-v\n%s:/workspaces/repo:ro\n-v\n%s:/workspaces/other:ro' "$WS" "$BATS_TEST_TMPDIR/other")" ]
}

@test "build_workspace_mounts: --ro=PATH mounts only that workspace :ro" {
  mkdir -p "$BATS_TEST_TMPDIR/other"
  WORKSPACES=("$WS" "$BATS_TEST_TMPDIR/other") WORKSPACES_RO=(0 1)
  build_workspace_mounts
  [ "$CWD" = /workspaces/repo ]
  [ "$(lines_of "${MOUNT_ARGS[@]}")" = "$(printf -- '-v\n%s:/workspaces/repo\n-v\n%s:/workspaces/other:ro' "$WS" "$BATS_TEST_TMPDIR/other")" ]
}

@test "build_workspace_mounts: warns when a read-only workspace is inside a writable one" {
  mkdir -p "$WS/vendor"
  WORKSPACES=("$WS" "$WS/vendor") WORKSPACES_RO=(0 1)
  run build_workspace_mounts
  [ "$status" -eq 0 ]
  [ "$output" = "claude-docker: warning: read-only workspace '$WS/vendor' is inside writable workspace '$WS', so it stays writable under /workspaces/repo" ]
}

@test "build_workspace_mounts: the nesting warning sees through symlinks" {
  mkdir -p "$WS/vendor"
  ln -s "$WS/vendor" "$BATS_TEST_TMPDIR/vendor-link"
  WORKSPACES=("$WS" "$BATS_TEST_TMPDIR/vendor-link") WORKSPACES_RO=(0 1)
  run build_workspace_mounts
  [ "$status" -eq 0 ]
  [[ "$output" == *"read-only workspace '$BATS_TEST_TMPDIR/vendor-link' is inside writable workspace '$WS'"* ]]
}

@test "build_workspace_mounts: one directory through a symlink as both rw and ro is refused" {
  ln -s "$WS" "$BATS_TEST_TMPDIR/repo-link"
  WORKSPACES=("$WS" "$BATS_TEST_TMPDIR/repo-link") WORKSPACES_RO=(0 1)
  run build_workspace_mounts
  [ "$status" -eq 1 ]
  # After the notice that the second workspace is a symlink.
  [ "${lines[-1]}" = "claude-docker: workspaces '$WS' and '$BATS_TEST_TMPDIR/repo-link' are the same directory, one read-write and one read-only; pass it once" ]
}

@test "build_workspace_mounts: one directory through a symlink in the same mode is refused" {
  # Workspaces are mounted by their physical path, so both would be one mount.
  ln -s "$WS" "$BATS_TEST_TMPDIR/repo-link"
  WORKSPACES=("$WS" "$BATS_TEST_TMPDIR/repo-link")
  run build_workspace_mounts
  [ "$status" -eq 1 ]
  [ "${lines[-1]}" = "claude-docker: workspaces '$WS' and '$BATS_TEST_TMPDIR/repo-link' are the same directory; pass it once" ]
}

@test "build_workspace_mounts: the same path twice gets its own error" {
  WORKSPACES=("$WS" "$WS") WORKSPACES_RO=(0 1)
  run build_workspace_mounts
  [ "$status" -eq 1 ]
  [ "$output" = "claude-docker: workspace '$WS' is given more than once; pass it once, as PATH (read-write) or --ro=PATH (read-only)" ]
}

@test "build_workspace_mounts: no nesting warning when the outer one is read-only too" {
  mkdir -p "$WS/vendor" "$BATS_TEST_TMPDIR/repo-b"
  WORKSPACES=("$WS/vendor" "$WS" "$BATS_TEST_TMPDIR/repo-b") WORKSPACES_RO=(1 1 0)
  run build_workspace_mounts
  [ "$status" -eq 0 ] && [ -z "$output" ]
  WORKSPACES=("$WS" "$WS/vendor") WORKSPACES_RO=(1 0)
  run build_workspace_mounts
  [ "$status" -eq 0 ] && [ -z "$output" ]
}

@test "build_workspace_mounts: a missing workspace gets a prefixed error" {
  WORKSPACES=("$BATS_TEST_TMPDIR/missing")
  run build_workspace_mounts
  [ "$status" -eq 1 ]
  [ "$output" = "claude-docker: workspace '$BATS_TEST_TMPDIR/missing' is not a directory" ]
}

@test "build_workspace_mounts: / is rejected" {
  WORKSPACES=(/)
  run build_workspace_mounts
  [ "$status" -eq 1 ]
  [[ "$output" == *"workspace '/' is the filesystem root"* ]]
}

@test "build_workspace_mounts: a ':' in the basename is rejected" {
  mkdir -p "$BATS_TEST_TMPDIR/a:b"
  WORKSPACES=("$BATS_TEST_TMPDIR/a:b")
  run build_workspace_mounts
  [ "$status" -eq 1 ]
  [[ "$output" == *"basename 'a:b' cannot contain ':'"* ]]
}

@test "build_workspace_mounts: basename collisions are rejected" {
  mkdir -p "$BATS_TEST_TMPDIR/x/repo"
  WORKSPACES=("$WS" "$BATS_TEST_TMPDIR/x/repo")
  run build_workspace_mounts
  [ "$status" -eq 1 ]
  [[ "$output" == *"workspace basename collision"* ]]
}

# --- build_git_trust ---

# Two workspaces, both repos; FOREIGN lists the host paths another user owns.
setup_git_trust() {
  mkdir -p "$WS/.git" "$BATS_TEST_TMPDIR/other/.git"
  WORKSPACES=("$WS" "$BATS_TEST_TMPDIR/other")
  build_workspace_mounts
  FOREIGN=""
  owned_by_me() { [[ " $FOREIGN " != *" $1 "* ]]; }
  IS_MSYS=0
}
# The CLAUDE_DOCKER_TRUSTED_WORKSPACES value build_git_trust passed.
trusted_value() {
  local a
  for a in "${ENV_ARGS[@]}"; do
    case "$a" in CLAUDE_DOCKER_TRUSTED_WORKSPACES=*) printf '%s\n' "${a#*=}" ;; esac
  done
}

@test "build_git_trust: workspaces you own, with .git you own, are trusted" {
  setup_git_trust
  build_git_trust
  [ "$(trusted_value)" = /workspaces/repo:/workspaces/other ]
}

@test "build_git_trust: a workspace another user owns is not trusted, and said so" {
  setup_git_trust
  FOREIGN="$BATS_TEST_TMPDIR/other"
  build_git_trust 2>"$BATS_TEST_TMPDIR/err"
  [ "$(trusted_value)" = /workspaces/repo ]
  grep -q "'$BATS_TEST_TMPDIR/other' or its git directory belongs to another user, so git in the container won't trust it" "$BATS_TEST_TMPDIR/err"
}

@test "build_git_trust: a workspace whose .git another user owns is not trusted" {
  setup_git_trust
  FOREIGN="$WS/.git"
  build_git_trust 2>/dev/null
  [ "$(trusted_value)" = /workspaces/other ]
}

@test "build_git_trust: a workspace without .git is trusted when you own it" {
  setup_git_trust
  rm -rf "$WS/.git"
  build_git_trust
  [ "$(trusted_value)" = /workspaces/repo:/workspaces/other ]
}

@test "build_git_trust: no workspace you own passes an empty list" {
  setup_git_trust
  FOREIGN="$WS $BATS_TEST_TMPDIR/other"
  build_git_trust 2>/dev/null
  [ "$(trusted_value)" = "" ] && [ "$(trusted_value | wc -l)" -eq 1 ]
}

@test "build_git_trust: on Windows every workspace is trusted, without a notice" {
  setup_git_trust
  FOREIGN="$WS $BATS_TEST_TMPDIR/other"
  IS_MSYS=1
  build_git_trust 2>"$BATS_TEST_TMPDIR/err"
  [ "$(trusted_value)" = /workspaces/repo:/workspaces/other ]
  [ ! -s "$BATS_TEST_TMPDIR/err" ]
}

@test "build_git_trust: a worktree whose gitdir another user owns is not trusted" {
  setup_git_trust
  rm -rf "$WS/.git"
  mkdir -p "$BATS_TEST_TMPDIR/main/.git/worktrees/repo"
  printf 'gitdir: %s\n' "$BATS_TEST_TMPDIR/main/.git/worktrees/repo" >"$WS/.git"
  FOREIGN="$BATS_TEST_TMPDIR/main/.git/worktrees/repo"
  build_git_trust 2>/dev/null
  [ "$(trusted_value)" = /workspaces/other ]
}

@test "build_git_trust: a worktree whose commondir another user owns is not trusted" {
  setup_git_trust
  rm -rf "$WS/.git"
  mkdir -p "$BATS_TEST_TMPDIR/main/.git/worktrees/repo"
  printf '../..\n' >"$BATS_TEST_TMPDIR/main/.git/worktrees/repo/commondir"
  printf 'gitdir: %s\n' "$BATS_TEST_TMPDIR/main/.git/worktrees/repo" >"$WS/.git"
  FOREIGN="$BATS_TEST_TMPDIR/main/.git/worktrees/repo/../.."
  build_git_trust 2>/dev/null
  [ "$(trusted_value)" = /workspaces/other ]
  FOREIGN=""
  ENV_ARGS=()
  build_git_trust
  [ "$(trusted_value)" = /workspaces/repo:/workspaces/other ]
}

@test "build_git_trust: a relative gitdir resolves against the workspace" {
  setup_git_trust
  rm -rf "$WS/.git"
  mkdir -p "$WS/../main/.git/worktrees/repo"
  printf 'gitdir: ../main/.git/worktrees/repo\n' >"$WS/.git"
  FOREIGN="$WS/../main/.git/worktrees/repo"
  build_git_trust 2>/dev/null
  [ "$(trusted_value)" = /workspaces/other ]
}

@test "build_git_trust: a .git file without a gitdir line is not trusted" {
  setup_git_trust
  rm -rf "$WS/.git"
  printf 'not a pointer\n' >"$WS/.git"
  build_git_trust 2>/dev/null
  [ "$(trusted_value)" = /workspaces/other ]
}

@test "build_git_trust: a .git symlink is not trusted" {
  setup_git_trust
  rm -rf "$WS/.git"
  mkdir -p "$BATS_TEST_TMPDIR/elsewhere"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$WS/.git"
  build_git_trust 2>/dev/null
  [ "$(trusted_value)" = /workspaces/other ]
}

@test "build_git_trust: a foreign workspace inside a trusted one is named as trusted anyway" {
  mkdir -p "$WS/.git" "$WS/vendor/.git"
  WORKSPACES=("$WS" "$WS/vendor") WORKSPACES_RO=(0 1)
  build_workspace_mounts 2>/dev/null
  FOREIGN="$WS/vendor"
  owned_by_me() { [[ " $FOREIGN " != *" $1 "* ]]; }
  IS_MSYS=0
  build_git_trust 2>"$BATS_TEST_TMPDIR/err"
  [ "$(trusted_value)" = /workspaces/repo ]
  grep -q "'$WS/vendor' or its git directory belongs to another user, but it sits inside '$WS', so git in the container trusts it anyway; pass it on its own, or leave it out" "$BATS_TEST_TMPDIR/err"
}

@test "owned_by_me: a directory you created is yours" {
  owned_by_me "$WS"
}

# --- build_worktree_gitdirs ---

# Make $1 a worktree of the repository at $2, its .git file naming the gitdir
# by absolute path as `git worktree add` does.
make_worktree() {
  mkdir -p "$2/.git/worktrees/${1##*/}" "$2/.git/objects" "$2/.git/refs" "$1"
  printf 'ref: refs/heads/main\n' >"$2/.git/HEAD"
  printf '../..\n' >"$2/.git/worktrees/${1##*/}/commondir"
  printf '%s/.git\n' "$1" >"$2/.git/worktrees/${1##*/}/gitdir"
  printf 'gitdir: %s\n' "$2/.git/worktrees/${1##*/}" >"$1/.git"
}
# Mount, vouch for and offer the worktrees in "$@" ($MAIN's git directory).
setup_worktree_gitdirs() {
  MAIN="$BATS_TEST_TMPDIR/main"
  WORKSPACES=("$@")
  build_workspace_mounts
  IS_MSYS=0
  build_git_trust 2>/dev/null
  MAIN_GIT=$(cd -P "$MAIN/.git" && pwd -P)
  stage="$BATS_TEST_TMPDIR/stage"; mkdir -p "$stage"
  MOUNT_ARGS=()
  # The config copy is read with the real git.
  git() { command git "$@"; }
}
# Ask, then mount, as main does with the other steps between.
worktree_gitdirs() {
  build_worktree_gitdirs && stage_worktree_gitdirs
}
# The mount args added for $MAIN's git directory, one per line.
gitdir_mounts() {
  local a
  for a in "${MOUNT_ARGS[@]}"; do
    case "$a" in *":$MAIN/.git/"*) printf '%s\n' "$a" ;; esac
  done
}

@test "normalize_path: . and .. resolve as text" {
  [ "$(normalize_path /a/./b/../c//d/..)" = /a/c ]
  [ "$(normalize_path /a/..)" = / ]
}

@test "worktree_common_dir: the gitdir joined with its commondir" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  [ "$(worktree_common_dir "$WS")" = "$BATS_TEST_TMPDIR/main/.git" ]
}

@test "worktree_common_dir: a relative gitdir, a submodule or a repository gives nothing" {
  mkdir -p "$BATS_TEST_TMPDIR/main/.git/modules/sub"
  printf 'gitdir: ../main/.git/worktrees/repo\n' >"$WS/.git"
  run worktree_common_dir "$WS"
  [ "$status" -ne 0 ]
  printf 'gitdir: %s\n' "$BATS_TEST_TMPDIR/main/.git/modules/sub" >"$WS/.git"
  run worktree_common_dir "$WS"
  [ "$status" -ne 0 ]
  rm "$WS/.git" && mkdir "$WS/.git"
  run worktree_common_dir "$WS"
  [ "$status" -ne 0 ]
}

@test "worktree_common_dir: a pointer planted to lead to a directory that is no repository gives nothing" {
  # The session writes .git and a fake gitdir whose commondir names $HOME.
  mkdir -p "$WS/fake" "$BATS_TEST_TMPDIR/home"
  printf '%s\n' "$BATS_TEST_TMPDIR/home" >"$WS/fake/commondir"
  printf '%s/.git\n' "$WS" >"$WS/fake/gitdir"
  printf 'gitdir: %s\n' "$WS/fake" >"$WS/.git"
  run worktree_common_dir "$WS"
  [ "$status" -ne 0 ]
  # Laid out as worktrees/<name>, but the directory holds no git repository.
  mkdir -p "$BATS_TEST_TMPDIR/home/worktrees/x"
  printf '../..\n' >"$BATS_TEST_TMPDIR/home/worktrees/x/commondir"
  printf '%s/.git\n' "$WS" >"$BATS_TEST_TMPDIR/home/worktrees/x/gitdir"
  printf 'gitdir: %s\n' "$BATS_TEST_TMPDIR/home/worktrees/x" >"$WS/.git"
  run worktree_common_dir "$WS"
  [ "$status" -ne 0 ]
}

@test "worktree_common_dir: another worktree's gitdir gives nothing" {
  make_worktree "$BATS_TEST_TMPDIR/other" "$BATS_TEST_TMPDIR/main"
  printf 'gitdir: %s\n' "$BATS_TEST_TMPDIR/main/.git/worktrees/other" >"$WS/.git"
  run worktree_common_dir "$WS"
  [ "$status" -ne 0 ]
}

@test "worktree_common_dir: a relative back-pointer naming this worktree is accepted" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  printf '../../../../repo/.git\n' >"$BATS_TEST_TMPDIR/main/.git/worktrees/repo/gitdir"
  [ "$(worktree_common_dir "$WS")" = "$BATS_TEST_TMPDIR/main/.git" ]
}

@test "worktree_common_dir: a symlink or .. between the gitdir and its repository gives nothing" {
  # wts links into the repository's worktrees; textually ../.. from
  # wts/repo is the home directory, but git opens /data/main/.git.
  make_worktree "$WS" "$BATS_TEST_TMPDIR/data/main"
  mkdir -p "$BATS_TEST_TMPDIR/home"
  ln -s "$BATS_TEST_TMPDIR/data/main/.git/worktrees" "$BATS_TEST_TMPDIR/home/wts"
  printf 'gitdir: %s\n' "$BATS_TEST_TMPDIR/home/wts/repo" >"$WS/.git"
  run worktree_common_dir "$WS"
  [ "$status" -ne 0 ]
  printf 'gitdir: %s\n' "$BATS_TEST_TMPDIR/data/x/../main/.git/worktrees/repo" >"$WS/.git"
  run worktree_common_dir "$WS"
  [ "$status" -ne 0 ]
}

@test "worktree_common_dir: a symlink above the repository's git directory is kept as named" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/data/main"
  ln -s "$BATS_TEST_TMPDIR/data" "$BATS_TEST_TMPDIR/link"
  printf 'gitdir: %s\n' "$BATS_TEST_TMPDIR/link/main/.git/worktrees/repo" >"$WS/.git"
  [ "$(worktree_common_dir "$WS")" = "$BATS_TEST_TMPDIR/link/main/.git" ]
}

@test "build_worktree_gitdirs: =ro mounts only what git needs, read-only at its path" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  mkdir -p "$BATS_TEST_TMPDIR/main/.git/hooks" "$BATS_TEST_TMPDIR/main/.git/logs" "$BATS_TEST_TMPDIR/main/.git/worktrees/other"
  printf 'x\n' >"$BATS_TEST_TMPDIR/main/.git/packed-refs"
  setup_worktree_gitdirs "$WS"
  CLAUDE_DOCKER_WORKTREE_GITDIR=ro worktree_gitdirs 2>"$BATS_TEST_TMPDIR/err"
  [ "$(gitdir_mounts | sort)" = "$(sort <<EOF
$MAIN_GIT/worktrees/repo:$MAIN/.git/worktrees/repo:ro
$MAIN_GIT/HEAD:$MAIN/.git/HEAD:ro
$MAIN_GIT/objects:$MAIN/.git/objects:ro
$MAIN_GIT/refs:$MAIN/.git/refs:ro
$MAIN_GIT/packed-refs:$MAIN/.git/packed-refs:ro
$stage/worktree-config-0:$MAIN/.git/config:ro
EOF
)" ]
  grep -q "mounting '$MAIN/.git' read-only for /workspaces/repo: git status, log and diff work there; commit on the host" "$BATS_TEST_TMPDIR/err"
  [ "${WT_RO_PATHS[*]}" = /workspaces/repo ]
}

@test "stage_worktree_gitdirs: the config copy keeps only the repository format" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  cat >"$BATS_TEST_TMPDIR/main/.git/config" <<'EOF'
[core]
	repositoryformatversion = 1
	fsmonitor = /tmp/evil
	hooksPath = /tmp/hooks
[extensions]
	objectFormat = sha256
	worktreeConfig
	odd = "a b"
[extensions "sub"]
	x = y
[remote "origin"]
	url = https://user:token@example.com/r.git
[include]
	path = /tmp/other
EOF
  setup_worktree_gitdirs "$WS"
  CLAUDE_DOCKER_WORKTREE_GITDIR=ro worktree_gitdirs 2>/dev/null
  [ "$(cat "$stage/worktree-config-0")" = "$(printf '[core]\n\trepositoryformatversion = 1\n[extensions]\n\tobjectformat = sha256\n[extensions]\n\tworktreeconfig = true')" ]
}

@test "stage_worktree_gitdirs: a config.worktree keeps only the sparse-checkout settings" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  printf '[core]\n\tsparseCheckout = true\n\tfsmonitor = /tmp/evil\n' >"$BATS_TEST_TMPDIR/main/.git/worktrees/repo/config.worktree"
  setup_worktree_gitdirs "$WS"
  CLAUDE_DOCKER_WORKTREE_GITDIR=ro worktree_gitdirs 2>/dev/null
  gitdir_mounts | grep -qxF "$stage/worktree-config-0-0:$MAIN/.git/worktrees/repo/config.worktree:ro"
  [ "$(cat "$stage/worktree-config-0-0")" = "$(printf '[core]\n\tsparsecheckout = true')" ]
}

@test "stage_worktree_gitdirs: a symlinked config mounts nothing" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  printf 'secret\n' >"$BATS_TEST_TMPDIR/secret"
  ln -s "$BATS_TEST_TMPDIR/secret" "$BATS_TEST_TMPDIR/main/.git/config"
  setup_worktree_gitdirs "$WS"
  CLAUDE_DOCKER_WORKTREE_GITDIR=ro worktree_gitdirs 2>"$BATS_TEST_TMPDIR/err"
  [ -z "$(gitdir_mounts)" ]
  grep -q "warning: could not prepare the read-only mount of '$MAIN/.git'" "$BATS_TEST_TMPDIR/err"
}

@test "stage_worktree_gitdirs: a symlinked objects directory mounts nothing" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  rmdir "$BATS_TEST_TMPDIR/main/.git/objects"
  mkdir -p "$BATS_TEST_TMPDIR/home/.ssh"
  ln -s "$BATS_TEST_TMPDIR/home/.ssh" "$BATS_TEST_TMPDIR/main/.git/objects"
  setup_worktree_gitdirs "$WS"
  CLAUDE_DOCKER_WORKTREE_GITDIR=ro worktree_gitdirs 2>/dev/null
  [ -z "$(gitdir_mounts)" ]
}

@test "stage_worktree_gitdirs: a repository swapped for a link after the question mounts nothing" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  setup_worktree_gitdirs "$WS"
  CLAUDE_DOCKER_WORKTREE_GITDIR=ro build_worktree_gitdirs 2>/dev/null
  # Another session with the repository mounted swaps its .git for a link to
  # a look-alike holding other data, while this one waits at the question.
  mv "$MAIN/.git" "$MAIN/.git-real"
  cp -R "$MAIN/.git-real" "$BATS_TEST_TMPDIR/elsewhere"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$MAIN/.git"
  stage_worktree_gitdirs 2>"$BATS_TEST_TMPDIR/err"
  [ -z "$(gitdir_mounts)" ]
  grep -q "changed since startup" "$BATS_TEST_TMPDIR/err"
  [ "${#WT_RO_PATHS[@]}" -eq 0 ]
}

@test "stage_worktree_gitdirs: a repository replaced in place after the question mounts nothing" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  setup_worktree_gitdirs "$WS"
  CLAUDE_DOCKER_WORKTREE_GITDIR=ro build_worktree_gitdirs 2>/dev/null
  # Same path, another directory: the dev:inode no longer matches.
  mv "$MAIN/.git" "$MAIN/.git-real"
  cp -R "$MAIN/.git-real" "$MAIN/.git"
  stage_worktree_gitdirs 2>/dev/null
  [ -z "$(gitdir_mounts)" ]
}

@test "build_worktree_gitdirs: =off mounts nothing and warns" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  setup_worktree_gitdirs "$WS"
  CLAUDE_DOCKER_WORKTREE_GITDIR=off worktree_gitdirs 2>"$BATS_TEST_TMPDIR/err"
  [ -z "$(gitdir_mounts)" ]
  grep -q "warning: git won't work in '$WS': its repository isn't mounted" "$BATS_TEST_TMPDIR/err"
}

@test "build_worktree_gitdirs: without a terminal nothing is read or mounted" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  setup_worktree_gitdirs "$WS"
  can_ask() { return 1; }
  worktree_gitdirs <<<y 2>"$BATS_TEST_TMPDIR/err"
  [ -z "$(gitdir_mounts)" ]
  [ "$(grep -c '\[Y/n\]' "$BATS_TEST_TMPDIR/err")" -eq 0 ]
  grep -q "git won't work in" "$BATS_TEST_TMPDIR/err"
}

@test "build_worktree_gitdirs: Enter at the question mounts, once for two worktrees" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  make_worktree "$BATS_TEST_TMPDIR/other" "$BATS_TEST_TMPDIR/main"
  setup_worktree_gitdirs "$WS" "$BATS_TEST_TMPDIR/other"
  can_ask() { return 0; }
  worktree_gitdirs <<<'' 2>"$BATS_TEST_TMPDIR/err"
  [ "$(grep -c '\[Y/n\]' "$BATS_TEST_TMPDIR/err")" -eq 1 ]
  [ "$(gitdir_mounts | grep -c ":$MAIN/.git/objects:ro")" -eq 1 ]
  gitdir_mounts | grep -qxF "$MAIN_GIT/worktrees/repo:$MAIN/.git/worktrees/repo:ro"
  gitdir_mounts | grep -qxF "$MAIN_GIT/worktrees/other:$MAIN/.git/worktrees/other:ro"
}

@test "build_worktree_gitdirs: n at the question mounts nothing and warns for each worktree" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  make_worktree "$BATS_TEST_TMPDIR/other" "$BATS_TEST_TMPDIR/main"
  setup_worktree_gitdirs "$WS" "$BATS_TEST_TMPDIR/other"
  can_ask() { return 0; }
  worktree_gitdirs <<<n 2>"$BATS_TEST_TMPDIR/err"
  [ -z "$(gitdir_mounts)" ]
  [ "$(grep -c '\[Y/n\]' "$BATS_TEST_TMPDIR/err")" -eq 1 ]
  grep -q "git won't work in '$WS'" "$BATS_TEST_TMPDIR/err"
  grep -q "git won't work in '$BATS_TEST_TMPDIR/other'" "$BATS_TEST_TMPDIR/err"
}

@test "build_worktree_gitdirs: =off warns for each worktree of the repository" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  make_worktree "$BATS_TEST_TMPDIR/other" "$BATS_TEST_TMPDIR/main"
  setup_worktree_gitdirs "$WS" "$BATS_TEST_TMPDIR/other"
  CLAUDE_DOCKER_WORKTREE_GITDIR=off worktree_gitdirs 2>"$BATS_TEST_TMPDIR/err"
  [ -z "$(gitdir_mounts)" ]
  [ "$(grep -c "git won't work in" "$BATS_TEST_TMPDIR/err")" -eq 2 ]
}

@test "build_worktree_gitdirs: the repository passed as a workspace is not offered" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  setup_worktree_gitdirs "$BATS_TEST_TMPDIR/main" "$WS"
  CLAUDE_DOCKER_WORKTREE_GITDIR=ro worktree_gitdirs 2>"$BATS_TEST_TMPDIR/err"
  [ -z "$(gitdir_mounts)" ]
  [ ! -s "$BATS_TEST_TMPDIR/err" ]
}

@test "build_worktree_gitdirs: a worktree of another user's repository is not offered" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  owned_by_me() { [ "$1" != "$BATS_TEST_TMPDIR/main/.git/worktrees/repo" ]; }
  setup_worktree_gitdirs "$WS"
  CLAUDE_DOCKER_WORKTREE_GITDIR=ro worktree_gitdirs 2>"$BATS_TEST_TMPDIR/err"
  [ -z "$(gitdir_mounts)" ]
  [ ! -s "$BATS_TEST_TMPDIR/err" ]
}

@test "build_worktree_gitdirs: a path with a control character, : or , is not offered" {
  local d
  mkdir -p "$BATS_TEST_TMPDIR/main/.git"
  for d in "$(printf 'esc\033[2Kx')" 'co:lon' 'com,ma'; do
    make_worktree "$WS" "$BATS_TEST_TMPDIR/$d"
    setup_worktree_gitdirs "$WS"
    can_ask() { return 0; }
    worktree_gitdirs <<<y 2>"$BATS_TEST_TMPDIR/err"
    [ "${#MOUNT_ARGS[@]}" -eq 0 ] || [ -z "$(printf '%s\n' "${MOUNT_ARGS[@]}" | grep -F "$d")" ]
    [ "$(grep -c '\[Y/n\]' "$BATS_TEST_TMPDIR/err")" -eq 0 ]
  done
}

@test "build_worktree_gitdirs: nothing is offered on Windows" {
  make_worktree "$WS" "$BATS_TEST_TMPDIR/main"
  setup_worktree_gitdirs "$WS"
  IS_MSYS=1
  CLAUDE_DOCKER_WORKTREE_GITDIR=ro worktree_gitdirs 2>"$BATS_TEST_TMPDIR/err"
  [ -z "$(gitdir_mounts)" ]
}

@test "validate_opts: an unknown CLAUDE_DOCKER_WORKTREE_GITDIR is rejected" {
  CLAUDE_DOCKER_WORKTREE_GITDIR=rw
  run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == *"CLAUDE_DOCKER_WORKTREE_GITDIR must be ask, ro or off, not 'rw'"* ]]
}

# --- build_cred_mounts ---

@test "build_cred_mounts: --aws mounts config and sso read-only" {
  mkdir -p "$HOME/.aws/sso"
  : >"$HOME/.aws/config"
  WITH_AWS=1
  build_cred_mounts
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"$HOME/.aws/config:/root/.aws/config:ro"* ]]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"$HOME/.aws/sso:/root/.aws/sso:ro"* ]]
}

@test "build_cred_mounts: --registry honours a relocated npmrc" {
  npm_config_userconfig="$BATS_TEST_TMPDIR/npmrc"
  : >"$npm_config_userconfig"
  WITH_REGISTRY=1
  build_cred_mounts
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"$BATS_TEST_TMPDIR/npmrc:/root/.npmrc:ro"* ]]
}

@test "build_cred_mounts: a missing CLAUDE_DOCKER_API_CA is fatal" {
  WITH_API=1 CLAUDE_DOCKER_API_CA="$BATS_TEST_TMPDIR/nope.pem"
  run build_cred_mounts
  [ "$status" -eq 1 ]
  [[ "$output" == *"CLAUDE_DOCKER_API_CA '$BATS_TEST_TMPDIR/nope.pem' is not a file"* ]]
}

# --- build_env_args ---

@test "build_env_args: forwards set opt-in vars by name only" {
  WITH_AWS=1
  export AWS_PROFILE=dev AWS_REGION=""
  build_env_args
  [ "$(lines_of "${ENV_ARGS[@]}")" = "$(printf -- '-e\nTERM\n-e\nCOLORTERM\n-e\nAWS_PROFILE')" ]
}

@test "build_env_args: UV_INDEX scan forwards only non-empty _USERNAME/_PASSWORD" {
  WITH_REGISTRY=1
  export UV_INDEX_CORP_PASSWORD=secret UV_INDEX_CORP_USERNAME="" UV_CACHE_DIR=/host/cache UV_INDEX_CORP_URL=https://x
  build_env_args
  local got
  got=$(lines_of "${ENV_ARGS[@]}")
  [[ "$got" == *UV_INDEX_CORP_PASSWORD* ]]
  [[ "$got" != *UV_INDEX_CORP_USERNAME* ]]
  [[ "$got" != *UV_CACHE_DIR* ]]
  [[ "$got" != *UV_INDEX_CORP_URL* ]]
}

@test "build_env_args: the UV_INDEX scan is off without --registry" {
  export UV_INDEX_CORP_PASSWORD=secret
  build_env_args
  [[ "$(lines_of "${ENV_ARGS[@]}")" != *UV_INDEX_CORP_PASSWORD* ]]
}

@test "build_env_args: --glab forwards GITLAB_HOST but never GITLAB_TOKEN" {
  export GITLAB_TOKEN=glpat GITLAB_HOST=gl.example.com
  WITH_GLAB=1
  build_env_args
  [ "$(lines_of "${ENV_ARGS[@]}")" = "$(printf -- '-e\nTERM\n-e\nCOLORTERM\n-e\nGITLAB_HOST')" ]
  ENV_ARGS=() WITH_GLAB=0 WITH_GLAB_DIRECT=1
  build_env_args
  [ "$(lines_of "${ENV_ARGS[@]}")" = "$(printf -- '-e\nGITLAB_TOKEN\n-e\nGITLAB_HOST')" ]
}

@test "build_env_args: --api keeps the endpoint and credentials for the sidecar" {
  export ANTHROPIC_BASE_URL=https://llm ANTHROPIC_API_KEY=k ANTHROPIC_AUTH_TOKEN=t ANTHROPIC_MODEL=m ANTHROPIC_CUSTOM_HEADERS="X: y"
  WITH_API=1
  build_env_args
  local got
  got=$(lines_of "${ENV_ARGS[@]}")
  [[ "$got" == *ANTHROPIC_MODEL* ]] && [[ "$got" == *ANTHROPIC_CUSTOM_HEADERS* ]]
  [[ "$got" != *ANTHROPIC_BASE_URL* ]] && [[ "$got" != *ANTHROPIC_API_KEY* ]] && [[ "$got" != *ANTHROPIC_AUTH_TOKEN* ]]
  ENV_ARGS=() WITH_API=0 WITH_API_DIRECT=1
  build_env_args
  got=$(lines_of "${ENV_ARGS[@]}")
  [[ "$got" == *ANTHROPIC_BASE_URL* ]] && [[ "$got" == *ANTHROPIC_API_KEY* ]] && [[ "$got" == *ANTHROPIC_AUTH_TOKEN* ]]
  [[ "$got" == *ANTHROPIC_MODEL* ]]
}

# --- discover_tokens ---

@test "glab_host_of: host[:port] from a URL or a bare host" {
  local in want
  while IFS='|' read -r in want; do
    [ "$(glab_host_of "$in")" = "$want" ] || { echo "glab_host_of '$in' = '$(glab_host_of "$in")', want '$want'"; return 1; }
  done <<'TABLE'
gitlab.example.com|gitlab.example.com
gitlab.example.com:8443|gitlab.example.com:8443
https://gitlab.example.com|gitlab.example.com
https://gitlab.example.com/|gitlab.example.com
https://gitlab.example.com:8443/group/p.git|gitlab.example.com:8443
https://user@gitlab.example.com/g/p|gitlab.example.com
https://user:p@ss@gitlab.example.com/g|gitlab.example.com
https://gitlab.example.com/g/a@b|gitlab.example.com
ssh://git@gitlab.example.com:2222/g/p.git|gitlab.example.com:2222
http://gitlab.internal/x|gitlab.internal
https://|
|
TABLE
}

@test "discover_tokens: --gh-direct forwards the gh CLI token by name" {
  WITH_GH_DIRECT=1
  discover_tokens
  [ "$GH_TOKEN" = gho_stub ]
  [[ "$(lines_of "${ENV_ARGS[@]}")" == *$'-e\nGH_TOKEN'* ]]
}

@test "discover_tokens: --gh keeps the token out of the agent env" {
  WITH_GH=1
  discover_tokens
  [ "$GH_HOST_TOKEN" = gho_stub ]
  [[ "$(lines_of "${ENV_ARGS[@]}")" != *GH_TOKEN* ]]
}

@test "discover_tokens: host GH_TOKEN wins over the gh CLI" {
  WITH_GH=1 GH_TOKEN=from_env
  discover_tokens
  [ "$GH_HOST_TOKEN" = from_env ]
  run ! grep -q "^gh " "$CALLS"
}

@test "discover_tokens: no gh flag means no gh call" {
  discover_tokens
  [ -z "$GH_HOST_TOKEN" ]
  run ! grep -q "^gh " "$CALLS"
}

@test "discover_tokens: --glab-direct asks glab for GITLAB_HOST's token and forwards it" {
  WITH_GLAB_DIRECT=1 GITLAB_HOST=https://gitlab.example.com/
  SEEN_PATHS=("$WS")
  discover_tokens
  [ "$GITLAB_TOKEN" = glpat_stub ]
  grep -q "glab config get token --host gitlab.example.com" "$CALLS"
  [[ "$(lines_of "${ENV_ARGS[@]}")" == *$'-e\nGITLAB_TOKEN'* ]]
  [ -z "$GLAB_HOST_TOKEN" ]
}

@test "discover_tokens: --glab keeps the discovered token for the sidecar" {
  WITH_GLAB=1 GITLAB_HOST=https://gitlab.example.com:8443/
  SEEN_PATHS=("$WS")
  discover_tokens
  [ "$GLAB_HOST_TOKEN" = glpat_stub ]
  [ "$GLAB_PROXY_HOST" = gitlab.example.com:8443 ]
  [[ "$(lines_of "${ENV_ARGS[@]}")" != *GITLAB_TOKEN* ]]
}

@test "discover_tokens: --glab with an explicit token proxies glab's default host, not the origin" {
  command git init -q "$WS"
  command git -C "$WS" remote add origin git@github.com:org/repo.git
  git() { command git "$@"; }
  WITH_GLAB=1 GITLAB_TOKEN=glpat_explicit
  SEEN_PATHS=("$WS")
  discover_tokens
  [ "$GLAB_HOST_TOKEN" = glpat_explicit ]
  [ "$GLAB_PROXY_HOST" = gitlab.com ]
  [ "$GITLAB_HOST" = gitlab.com ]
  run ! grep -q "glab config get token" "$CALLS"
  [[ "$(lines_of "${ENV_ARGS[@]}")" != *$'-e\nGITLAB_TOKEN'* ]]
}

@test "discover_tokens: --glab with an explicit token and no host glab proxies gitlab.com" {
  # An empty PATH, so there is no glab and the gitlab.com fallback is taken.
  # discover_tokens calls nothing else here; a copy of the host's bin dirs
  # would make the test depend on what the runner image ships.
  unset -f glab
  local saved_path=$PATH
  PATH="$BATS_TEST_TMPDIR/empty-bin"
  [ -z "$(command -v glab)" ]
  WITH_GLAB=1 GITLAB_TOKEN=glpat_explicit
  SEEN_PATHS=("$WS")
  discover_tokens
  PATH=$saved_path
  [ "$GLAB_HOST_TOKEN" = glpat_explicit ]
  [ "$GLAB_PROXY_HOST" = gitlab.com ]
  [ "$GITLAB_HOST" = gitlab.com ]
}

@test "discover_tokens: --glab-direct with an explicit token asks glab nothing" {
  WITH_GLAB_DIRECT=1 GITLAB_TOKEN=glpat_explicit
  SEEN_PATHS=("$WS")
  discover_tokens
  [ ! -s "$CALLS" ]
  [ -z "${GITLAB_HOST:-}" ]
}

@test "discover_tokens: --glab refuses hosts the proxy can't serve" {
  for h in http://gitlab.internal 10.0.0.5 10.0.0.5:8443 "[::1]:8443" fe80::1; do
    WITH_GLAB=1 GITLAB_HOST="$h"
    SEEN_PATHS=("$WS")
    run discover_tokens
    [ "$status" -eq 1 ]
    [[ "$output" == *"use --glab-direct"* ]]
  done
}

@test "discover_tokens: --glab refuses a plain-http origin" {
  command git init -q "$WS"
  command git -C "$WS" remote add origin http://gitlab.internal/g/p.git
  git() { command git "$@"; }
  glab() { echo "glab $*" >>"$CALLS"; [ "$3 $5" = "token gitlab.internal" ] && echo "glpat_stub"; return 0; }
  WITH_GLAB=1
  SEEN_PATHS=("$WS")
  run discover_tokens
  [ "$status" -eq 1 ]
  [[ "$output" == *"'http://gitlab.internal/g/p.git' is plain http"*"use --glab-direct"* ]]
}

@test "discover_tokens: --glab never ties a host-agnostic token to the origin" {
  # The default stub answers every host, as glab does for GITLAB_ACCESS_TOKEN,
  # OAUTH_TOKEN or a legacy top-level token.
  command git init -q "$WS"
  command git -C "$WS" remote add origin https://github.com/org/repo.git
  git() { command git "$@"; }
  WITH_GLAB=1
  SEEN_PATHS=("$WS")
  discover_tokens
  grep -q "glab config get token --host claude-docker.invalid" "$CALLS"
  [ "$GLAB_HOST_TOKEN" = glpat_stub ]
  [ "$GLAB_PROXY_HOST" = gitlab.com ]
  [ "$GITLAB_HOST" = gitlab.com ]
}

@test "discover_tokens: --glab keeps a token stored for the origin host" {
  command git init -q "$WS"
  command git -C "$WS" remote add origin git@gitlab.example.com:g/p.git
  git() { command git "$@"; }
  glab() { echo "glab $*" >>"$CALLS"; [ "$3 $5" = "token gitlab.example.com" ] && echo "glpat_origin"; return 0; }
  WITH_GLAB=1
  SEEN_PATHS=("$WS")
  discover_tokens
  [ "$GLAB_HOST_TOKEN" = glpat_origin ]
  [ "$GLAB_PROXY_HOST" = gitlab.example.com ]
}

@test "discover_tokens: --glab refuses a host that isn't host[:port]" {
  for h in 'gitlab_example.com' 'gl.example.com:abc' 'gl.example.com{' 'gl example.com'; do
    WITH_GLAB=1 GITLAB_HOST="$h"
    SEEN_PATHS=("$WS")
    run discover_tokens
    [ "$status" -eq 1 ]
    [[ "$output" == *"is not a valid host[:port]"* ]]
  done
}

@test "discover_tokens: --glab with no token warns" {
  glab() { return 0; }
  WITH_GLAB=1 GITLAB_HOST=gitlab.example.com
  SEEN_PATHS=("$WS")
  run discover_tokens
  [ "$status" -eq 0 ]
  [[ "$output" == *"--glab: no GitLab token found for gitlab.example.com"* ]]
}

@test "discover_tokens: --glab-direct with no token names --glab-direct" {
  glab() { return 0; }
  WITH_GLAB_DIRECT=1 GITLAB_HOST=gitlab.example.com
  SEEN_PATHS=("$WS")
  run discover_tokens
  [ "$status" -eq 0 ]
  [[ "$output" == *"--glab-direct: no GitLab token found for gitlab.example.com"* ]]
}

# --- build_git_config ---

@test "build_git_config: proxied forges add no git config" {
  WITH_GH=1 WITH_GLAB=1 GITLAB_HOST=gitlab.example.com
  build_git_config
  [[ "$(lines_of "${ENV_ARGS[@]}")" != *GIT_CONFIG_* ]]
}

@test "build_git_config: one credential helper per forge host" {
  WITH_GH_DIRECT=1 WITH_GLAB_DIRECT=1 WITH_AZ=1
  GITLAB_HOST=https://gitlab.example.com:8443/ AZURE_DEVOPS_ORG_URL=https://ado.example.com/tfs/Coll
  # An entry already on the list keeps its place in front of the helpers.
  GIT_CFG=(credential.https://git.example.com.helper "!true")
  build_git_config
  env=$(lines_of "${ENV_ARGS[@]}")
  [[ "$env" == *$'GIT_CONFIG_KEY_0=credential.https://git.example.com.helper\n-e\nGIT_CONFIG_VALUE_0=!true'* ]]
  [[ "$env" == *$'GIT_CONFIG_KEY_1=credential.https://github.com.helper\n-e\nGIT_CONFIG_VALUE_1=!gh auth git-credential'* ]]
  [[ "$env" == *$'GIT_CONFIG_KEY_2=credential.https://gitlab.example.com:8443.helper\n-e\nGIT_CONFIG_VALUE_2=!glab auth git-credential'* ]]
  [[ "$env" == *"GIT_CONFIG_KEY_3=credential.https://ado.example.com.helper"* ]]
  [[ "$env" == *'password=$AZURE_DEVOPS_EXT_PAT'* ]]
  [[ "$env" == *"GIT_CONFIG_COUNT=4"* ]]
  [[ "$env" != *insteadOf* ]]
}

@test "build_git_config: Azure DevOps PAT is offered only to its own host" {
  unset -f git
  WITH_AZ=1
  build_git_config
  # ENV_ARGS is (-e K=V)...: export every K=V and ask git for credentials.
  for a in "${ENV_ARGS[@]}"; do [ "$a" = -e ] || export "$a"; done
  export AZURE_DEVOPS_EXT_PAT=s3cret GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=
  run git credential fill <<<$'protocol=https\nhost=dev.azure.com\n'
  [ "$status" -eq 0 ]
  [[ "$output" == *"password=s3cret"* ]]
  run git credential fill <<<$'protocol=https\nhost=evil.example.com\n'
  [ "$status" -ne 0 ]
  [[ "$output" != *s3cret* ]]
}

@test "build_git_config: a URL with no usable host gets no credential helper" {
  for url in 'https://' 'https:///' 'https://*.example.com' 'https:// evil'; do
    ENV_ARGS=() GIT_CFG=()
    WITH_AZ=1 WITH_GLAB_DIRECT=1 AZURE_DEVOPS_ORG_URL=$url GITLAB_HOST=$url
    run build_git_config
    [ "$status" -eq 0 ]
    [[ "$output" == *"--az: AZURE_DEVOPS_ORG_URL has no usable host"* ]]
    [[ "$output" == *"--glab-direct: GITLAB_HOST has no usable host"* ]]
    build_git_config 2>/dev/null
    [[ "$(lines_of "${ENV_ARGS[@]}")" != *credential.* ]]
  done
}

@test "build_git_config: an empty-host Azure DevOps URL never offers the PAT" {
  unset -f git
  WITH_AZ=1 AZURE_DEVOPS_ORG_URL=https://
  build_git_config 2>/dev/null
  for a in "${ENV_ARGS[@]}"; do [ "$a" = -e ] || export "$a"; done
  export AZURE_DEVOPS_EXT_PAT=s3cret GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=
  run git credential fill <<<$'protocol=https\nhost=evil.example.com\n'
  [[ "$output" != *s3cret* ]]
}

# --- forward_git_identity / build_flags_env ---

@test "forward_git_identity: forwards name and email for the entrypoint, not as git's env" {
  forward_git_identity
  [[ "$(lines_of "${ENV_ARGS[@]}")" == *"CLAUDE_DOCKER_GIT_USER_NAME=Ada Lovelace"* ]]
  [[ "$(lines_of "${ENV_ARGS[@]}")" == *"CLAUDE_DOCKER_GIT_USER_EMAIL=ada@example.com"* ]]
  # GIT_AUTHOR_* / GIT_COMMITTER_* would override a repository's own identity.
  [[ "$(lines_of "${ENV_ARGS[@]}")" != *GIT_AUTHOR_* ]]
  [[ "$(lines_of "${ENV_ARGS[@]}")" != *GIT_COMMITTER_* ]]
}

@test "forward_git_identity: unset identity forwards nothing" {
  git() { return 1; }
  forward_git_identity
  [[ "$(lines_of "${ENV_ARGS[@]}")" != *GIT_* ]]
}

@test "build_flags_env: tags the opt-ins in opt-in table order" {
  WITH_AWS=1 WITH_GH=1 EPHEMERAL=1
  build_flags_env
  [ "${ENV_ARGS[*]: -1}" = "CLAUDE_DOCKER_FLAGS=aws,gh,ephemeral" ]
}

@test "build_flags_env: -direct modes get their own tags" {
  WITH_GLAB_DIRECT=1 WITH_API_DIRECT=1
  build_flags_env
  [ "${ENV_ARGS[*]: -1}" = "CLAUDE_DOCKER_FLAGS=glab-direct,api-direct" ]
}

@test "build_flags_env: egress-lock follows api in the tag" {
  WITH_API=1 WITH_EGRESS_LOCK=1
  build_flags_env
  [ "${ENV_ARGS[*]: -1}" = "CLAUDE_DOCKER_FLAGS=api,egress-lock" ]
}

@test "build_flags_env: some --ro=PATH workspaces tag ro-partial" {
  WORKSPACES=(a b) WORKSPACES_RO=(0 1)
  build_flags_env
  [ "${ENV_ARGS[*]: -1}" = "CLAUDE_DOCKER_FLAGS=ro-partial" ]
}

@test "build_flags_env: all workspaces read-only tag ro" {
  WORKSPACES=(a b) WORKSPACES_RO=(1 1)
  build_flags_env
  [ "${ENV_ARGS[*]: -1}" = "CLAUDE_DOCKER_FLAGS=ro" ]
  WORKSPACES_RO=(0 1) RO_WORKSPACES=1
  build_flags_env
  [ "${ENV_ARGS[*]: -1}" = "CLAUDE_DOCKER_FLAGS=ro" ]
}

@test "build_flags_env: --npm-cooldown tags the session and tells the entrypoint" {
  parse_args --npm-cooldown
  build_flags_env
  [[ "${ENV_ARGS[*]}" == *"CLAUDE_DOCKER_FLAGS=npm-cooldown -e CLAUDE_DOCKER_NPM_COOLDOWN=1"* ]]
}

@test "build_flags_env: no opt-ins, no tag" {
  build_flags_env
  [[ "${ENV_ARGS[*]}" != *CLAUDE_DOCKER_FLAGS* ]]
  [[ "${ENV_ARGS[*]}" != *NPM_COOLDOWN* ]]
}

# --- create_stage ---

@test "create_stage: stage dir under HOME, removed by the EXIT trap" {
  (
    create_stage
    echo "$stage" >"$BATS_TEST_TMPDIR/stage"
    [ -d "$stage" ]
    [ "$AUTH_PROXY_SIDECAR" = "claude-auth-proxy-${stage##*.}" ]
    [ "$AUTH_PROXY_NETWORK" = "claude-auth-${stage##*.}" ]
  )
  local s
  s=$(cat "$BATS_TEST_TMPDIR/stage")
  [[ "$s" == "$HOME/.cache/claude-docker/host."* ]]
  [ ! -e "$s" ]
  grep -q "docker rm -f claude-auth-proxy-" "$CALLS"
  grep -q "docker network rm claude-auth-" "$CALLS"
}

@test "create_stage: once the session ran, the EXIT trap reports a stopped sidecar before removing it" {
  STUB_STATE="exited 2" STUB_LOGS="panic: boom"
  (
    create_stage
    SESSION_STARTED=1
  ) 2>"$BATS_TEST_TMPDIR/stderr"
  grep -q "the auth-proxy sidecar claude-auth-proxy-.* stopped during the session (exited, exit code 2)" "$BATS_TEST_TMPDIR/stderr"
  [ "$(grep -n "^docker logs claude-auth-proxy-" "$CALLS" | head -1 | cut -d: -f1)" -lt \
    "$(grep -n "^docker rm -f claude-auth-proxy-" "$CALLS" | cut -d: -f1)" ]
}

@test "create_stage: the EXIT trap stops the watchers before removing any sidecar" {
  # A real `docker wait` returns as soon as teardown removes the sidecar, and
  # the watcher would then print a false notice: the kill must come first.
  STUB_STATE="running 0"
  (
    create_stage
    AUTH_PROXY_SERVICES=gh
    kill() { echo "kill $*" >>"$CALLS"; builtin kill "$@"; }
    docker() { echo "docker $*" >>"$CALLS"; [ "$1" = wait ] && { command sleep 5; echo 0; }; return 0; }
    watch_sidecars
    echo "${SIDECAR_WATCHERS[0]}" >"$BATS_TEST_TMPDIR/watcher"
  ) 2>"$BATS_TEST_TMPDIR/stderr"
  grep -qx "kill $(cat "$BATS_TEST_TMPDIR/watcher")" "$CALLS"
  [ "$(grep -n "^kill " "$CALLS" | cut -d: -f1)" -lt \
    "$(grep -n "^docker rm -f" "$CALLS" | head -1 | cut -d: -f1)" ]
  run ! builtin kill -0 "$(cat "$BATS_TEST_TMPDIR/watcher")" 2>/dev/null
  run ! grep -q "stopped" "$BATS_TEST_TMPDIR/stderr"
}

@test "create_stage: the EXIT trap hides bash's own report of the killed watchers" {
  # bash 3.2 (macOS) reports a job killed by TERM; newer versions only report
  # other signals, so kill with HUP to get the report on any bash.
  STUB_STATE="running 0"
  (
    create_stage
    AUTH_PROXY_SERVICES=gh WITH_EGRESS_LOCK=1
    kill() { builtin kill -HUP "$@"; }
    docker() { [ "$1" = wait ] && command sleep 5; return 0; }
    watch_sidecars
  ) 2>"$BATS_TEST_TMPDIR/stderr"
  run ! grep -q "Hangup" "$BATS_TEST_TMPDIR/stderr"
}

@test "main: the sidecars are watched from just before the agent starts" {
  local body
  body=$(declare -f main)
  [[ "$body" == *$'watch_sidecars;\n    run_container'* ]]
}

@test "create_stage: an unwritable cache dir aborts" {
  : >"$HOME/.cache"
  run create_stage
  [ "$status" -eq 1 ]
}

@test "create_stage: the EXIT trap saves the egress log, then removes the egress resources" {
  STUB_LOGS="1.000 5 10.0.0.3 TCP_DENIED/403 3900 CONNECT api.anthropic.com:443 - HIER_NONE/- text/html"
  (
    create_stage
    egress_started=20260101T000000Z
    echo "${stage##*.}" >"$BATS_TEST_TMPDIR/sid"
  ) 2>"$BATS_TEST_TMPDIR/stderr"
  local sid
  sid=$(cat "$BATS_TEST_TMPDIR/sid")
  [ -f "$EGRESS_LOG_DIR/20260101T000000Z-$sid.log" ]
  grep -q "^docker rm -f claude-egress-proxy-$sid$" "$CALLS"
  grep -q "^docker network rm claude-egress-$sid claude-egress-out-$sid$" "$CALLS"
  # The log is read before the proxy is removed, and the egress networks go
  # last: the auth-proxy sidecar may still be attached to the internal one.
  [ "$(grep -n "^docker logs claude-egress-proxy-" "$CALLS" | cut -d: -f1)" -lt \
    "$(grep -n "^docker rm -f claude-egress-proxy-" "$CALLS" | cut -d: -f1)" ]
  [ "$(grep -n "^docker network rm claude-egress-" "$CALLS" | cut -d: -f1)" -gt \
    "$(grep -n "^docker network rm claude-auth-" "$CALLS" | cut -d: -f1)" ]
  grep -q "egress proxy blocked: api.anthropic.com" "$BATS_TEST_TMPDIR/stderr"
}

# --- egress_save_log ---

@test "egress_save_log: no-op when the proxy never started" {
  run egress_save_log
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -s "$CALLS" ]
  [ ! -e "$EGRESS_LOG_DIR" ]
}

@test "egress_save_log: writes the log and meta, and lists each denied host:port once" {
  egress_started=20260101T000000Z proxy_sid=abc EGRESS_SIDECAR=claude-egress-proxy-abc
  egress_api_host=llm.example.eu agent_image_id=sha256:img WORKSPACES=("$WS")
  EGRESS_IMAGE=claude-docker-egress-proxy:123 egress_proxy_image_id=sha256:proxy
  STUB_LOGS="1.000 5 10.0.0.3 TCP_TUNNEL/200 900 CONNECT example.org:443 - HIER_DIRECT/1.2.3.4 -
2.000 5 10.0.0.3 TCP_DENIED/403 3900 CONNECT api.anthropic.com:443 - HIER_NONE/- text/html
3.000 5 10.0.0.3 TCP_DENIED/403 3900 CONNECT api.anthropic.com:443 - HIER_NONE/- text/html
4.000 5 10.0.0.3 TCP_DENIED/403 3900 GET http://169.254.169.254/latest - HIER_NONE/- text/html
5.000 5 10.0.0.3 TCP_DENIED/403 3900 CONNECT example.com:8443 - HIER_NONE/- text/html
6.000 5 10.0.0.3 TCP_DENIED/403 3900 GET http://plain.example:80/x - HIER_NONE/- text/html"
  run egress_save_log
  [ "$status" -eq 0 ]
  local base="$EGRESS_LOG_DIR/20260101T000000Z-abc"
  [ "$(cat "$base.log")" = "$STUB_LOGS" ]
  grep -qx "endpoint=llm.example.eu" "$base.meta"
  grep -qx "image_id=sha256:img" "$base.meta"
  grep -qx "proxy_image=claude-docker-egress-proxy:123" "$base.meta"
  grep -qx "proxy_image_id=sha256:proxy" "$base.meta"
  grep -qx "workspace=$WS" "$base.meta"
  [ "$(grep -c '^[a-z_]*=' "$base.meta")" -eq 10 ]
  [[ "$output" == *"egress proxy blocked: 169.254.169.254 api.anthropic.com example.com:8443 plain.example "* ]]
  [[ "$output" == *"egress log saved to $base.log"* ]]
}

@test "egress_save_log: the log dir and files are owner-only, even if the dir already existed" {
  egress_started=20260101T000000Z proxy_sid=abc EGRESS_SIDECAR=claude-egress-proxy-abc
  mkdir -p "$EGRESS_LOG_DIR"
  chmod 755 "$EGRESS_LOG_DIR"
  umask 022
  # Not `run`: the caller's umask must come back unchanged.
  egress_save_log 2>/dev/null
  [ "$(umask)" = 0022 ]
  [ "$(stat -c %a "$EGRESS_LOG_DIR")" = 700 ]
  [ "$(stat -c %a "$EGRESS_LOG_DIR/20260101T000000Z-abc.log")" = 600 ]
  [ "$(stat -c %a "$EGRESS_LOG_DIR/20260101T000000Z-abc.meta")" = 600 ]
}

@test "egress_save_log: a ready proxy's log with squid's startup line on stderr is saved, without the stderr" {
  egress_started=20260101T000000Z proxy_sid=abc EGRESS_SIDECAR=claude-egress-proxy-abc egress_ready=1
  STUB_LOGS="1.000 5 10.0.0.3 TCP_TUNNEL/200 900 CONNECT example.org:443 - HIER_DIRECT/1.2.3.4 -"
  STUB_LOGS_ERR="2026/01/01 00:00:00| Accepting HTTP Socket connections at conn1 local=[::]:3128 remote=[::] FD 10 flags=9"
  run egress_save_log
  [ "$status" -eq 0 ]
  [ "$(cat "$EGRESS_LOG_DIR/20260101T000000Z-abc.log")" = "$STUB_LOGS" ]
  [[ "$output" == *"egress log saved to"* ]]
  [[ "$output" != *"incomplete"* ]]
}

@test "egress_save_log: an engine that merges squid's stderr into the log still counts as complete" {
  egress_started=20260101T000000Z proxy_sid=abc EGRESS_SIDECAR=claude-egress-proxy-abc egress_ready=1
  STUB_LOGS="2026/01/01 00:00:00| Accepting HTTP Socket connections at conn1 local=[::]:3128 remote=[::] FD 10 flags=9"
  run egress_save_log
  [ "$status" -eq 0 ]
  [[ "$output" == *"egress log saved to"* ]]
}

@test "egress_save_log: a rotated log (startup line gone) is reported incomplete, not saved" {
  egress_started=20260101T000000Z proxy_sid=abc EGRESS_SIDECAR=claude-egress-proxy-abc egress_ready=1
  STUB_LOGS="9.000 5 10.0.0.3 TCP_TUNNEL/200 900 CONNECT example.org:443 - HIER_DIRECT/1.2.3.4 -"
  run egress_save_log
  [ "$status" -eq 0 ]
  [ "$(cat "$EGRESS_LOG_DIR/20260101T000000Z-abc.log")" = "$STUB_LOGS" ]
  [[ "$output" == *"the egress log in $EGRESS_LOG_DIR/20260101T000000Z-abc.log is incomplete: squid's startup line is gone"* ]]
  [[ "$output" != *"egress log saved"* ]]
}

@test "egress_save_log: a failed copy is reported missing, not saved, and keeps the meta" {
  egress_started=20260101T000000Z proxy_sid=abc EGRESS_SIDECAR=claude-egress-proxy-abc egress_ready=1
  STUB_FAIL="logs"
  run egress_save_log
  [ "$status" -eq 0 ]
  [[ "$output" == *"the egress log in $EGRESS_LOG_DIR/20260101T000000Z-abc.log is missing or incomplete: 'docker logs' failed (exit 1)"* ]]
  [[ "$output" != *"egress log saved"* ]]
  [ -s "$EGRESS_LOG_DIR/20260101T000000Z-abc.meta" ]
}

@test "egress_save_log: a failed copy names the engine's error, not squid's last stderr line" {
  egress_started=20260101T000000Z proxy_sid=abc EGRESS_SIDECAR=claude-egress-proxy-abc egress_ready=1
  docker() {
    echo "2026/01/01 00:00:00| Accepting HTTP Socket connections at conn1 local=[::]:3128" >&2
    echo "Error response from daemon: configured logging driver does not support reading" >&2
    echo "2026/01/01 00:00:09| Squid Cache (Version 7.6): Exiting normally." >&2
    return 1
  }
  run egress_save_log
  [ "$status" -eq 0 ]
  [[ "$output" == *"'docker logs' failed (exit 1): Error response from daemon: configured logging driver does not support reading"* ]]
  [[ "$output" != *"Exiting normally"* ]]
}

@test "egress_save_log: a proxy that never got ready isn't held to the startup line" {
  egress_started=20260101T000000Z proxy_sid=abc EGRESS_SIDECAR=claude-egress-proxy-abc
  STUB_LOGS=""
  run egress_save_log
  [ "$status" -eq 0 ]
  [[ "$output" == *"egress log saved to"* ]]
}

@test "egress_save_log: an unwritable log dir never fails the teardown, and says the log is lost" {
  egress_started=20260101T000000Z proxy_sid=abc
  : >"$HOME/.local"
  run egress_save_log
  [ "$status" -eq 0 ]
  [[ "$output" == *"claude-docker: could not create $EGRESS_LOG_DIR; the egress log was not saved"* ]]
  run ! grep -q "^docker logs" "$CALLS"
}

@test "egress_save_log: a log dir that can't be made owner-only is not written to" {
  egress_started=20260101T000000Z proxy_sid=abc
  chmod() { return 1; }
  run egress_save_log
  [ "$status" -eq 0 ]
  [[ "$output" == *"could not create $EGRESS_LOG_DIR; the egress log was not saved"* ]]
  [ -z "$(ls -A "$EGRESS_LOG_DIR")" ]
  run ! grep -q "^docker logs" "$CALLS"
}

# --- create_egress_networks ---

@test "create_egress_networks: no-op without --egress-lock" {
  create_egress_networks
  [ ! -s "$CALLS" ]
}

@test "create_egress_networks: an internal agent network and an outbound proxy network" {
  WITH_EGRESS_LOCK=1 EGRESS_NETWORK=claude-egress-x EGRESS_OUT_NETWORK=claude-egress-out-x
  create_egress_networks
  grep -qx "docker network create --internal claude-egress-x" "$CALLS"
  grep -qx "docker network create claude-egress-out-x" "$CALLS"
}

@test "create_egress_networks: a create failure aborts before any container" {
  WITH_EGRESS_LOCK=1 EGRESS_NETWORK=claude-egress-x EGRESS_OUT_NETWORK=claude-egress-out-x
  STUB_FAIL="network:create"
  run create_egress_networks
  [ "$status" -eq 1 ]
  [[ "$output" == *"failed to create the --egress-lock networks"* ]]
  run ! grep -q "^docker run" "$CALLS"
}

# --- start_auth_sidecar ---

sidecar_setup() {
  WITH_GH=1 GH_HOST_TOKEN=gho_secret
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage"
  AUTH_PROXY_NETWORK=claude-auth-x AUTH_PROXY_SIDECAR=claude-auth-proxy-x
}

@test "start_auth_sidecar: no-op without a proxied credential" {
  WITH_GH=1 WITH_GLAB=1
  start_auth_sidecar
  [ "$GH_SIDECAR_ACTIVE" = 0 ] && [ "$GLAB_SIDECAR_ACTIVE" = 0 ] && [ "$API_SIDECAR_ACTIVE" = 0 ]
  [ ! -s "$CALLS" ]
}

@test "start_auth_sidecar: wires the agent to the gh sidecar" {
  sidecar_setup
  CLAUDE_DOCKER_GH_POLICY="$BATS_TEST_TMPDIR/policy.caddy"
  echo "# user policy" >"$CLAUDE_DOCKER_GH_POLICY"
  start_auth_sidecar 2>/dev/null
  [ "$GH_SIDECAR_ACTIVE" = 1 ]
  [ "$(cat "$stage/auth-proxy/caddy/policy.caddy")" = "# user policy" ]
  [ -f "$stage/auth-proxy/caddy/sites/gh.caddy" ]
  [ ! -e "$stage/auth-proxy/caddy/sites/glab.caddy" ] && [ ! -e "$stage/auth-proxy/caddy/sites/api.caddy" ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *$'--add-host\napi.github.com:10.0.0.2'* ]]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"auth-proxy/root.crt:/usr/local/share/ca-certificates/claude-docker-auth-proxy.crt:ro"* ]]
  [[ "$(lines_of "${ENV_ARGS[@]}")" == *"GH_TOKEN=claude-docker-proxy"* ]]
  [[ "$(lines_of "${ENV_ARGS[@]}")" == *"UV_SYSTEM_CERTS=1"* ]]
  grep -q "^docker run -d --name claude-auth-proxy-x --network claude-auth-x .* -v $stage/auth-proxy/caddy:/etc/caddy:ro" "$CALLS"
  # Labelled for the orphan prune: start time and the owning run.sh.
  grep -q "^docker run -d --name claude-auth-proxy-x .* --label claude-docker.started=[0-9]* --label claude-docker.owner=$(uname -n):$(pid_ns):$$ " "$CALLS"
  # The real token is passed by name, never on argv.
  run ! grep -q gho_secret "$CALLS"
  run ! grep -rq gho_secret "$stage"
}

@test "start_auth_sidecar: passes CLAUDE_DOCKER_ADD_HOSTS to the sidecar" {
  sidecar_setup
  ADD_HOSTS=(github.com:140.82.121.4)
  start_auth_sidecar 2>/dev/null
  grep -q "^docker run -d .*--add-host github.com:140.82.121.4" "$CALLS"
}

@test "start_auth_sidecar: no policy stages an empty one" {
  sidecar_setup
  start_auth_sidecar 2>/dev/null
  [ -f "$stage/auth-proxy/caddy/policy.caddy" ] && [ ! -s "$stage/auth-proxy/caddy/policy.caddy" ]
}

@test "start_auth_sidecar: --glab redirects only the token's host" {
  WITH_GLAB=1 GLAB_HOST_TOKEN=glpat_secret GLAB_PROXY_HOST=gl.example.com:8443
  CLAUDE_DOCKER_GLAB_POLICY="$BATS_TEST_TMPDIR/glab-policy.caddy"
  echo "# user glab policy" >"$CLAUDE_DOCKER_GLAB_POLICY"
  stage="$BATS_TEST_TMPDIR/stage"; mkdir -p "$stage"
  AUTH_PROXY_NETWORK=claude-auth-x AUTH_PROXY_SIDECAR=claude-auth-proxy-x
  start_auth_sidecar 2>/dev/null
  [ "$GLAB_SIDECAR_ACTIVE" = 1 ] && [ "$GH_SIDECAR_ACTIVE" = 0 ]
  [ -f "$stage/auth-proxy/caddy/sites/glab.caddy" ]
  [ "$(cat "$stage/auth-proxy/caddy/glab-policy.caddy")" = "# user glab policy" ]
  [ "$GLAB_PROXY_SITE" = gl.example.com:8443 ]
  [ "$GLAB_PROXY_UPSTREAM" = https://gl.example.com:8443 ]
  [ "$GLAB_PROXY_BASIC" = "Basic $(printf 'oauth2:glpat_secret' | base64)" ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *$'--add-host\ngl.example.com:10.0.0.2'* ]]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" != *github.com* ]]
  [[ "$(lines_of "${ENV_ARGS[@]}")" == *"GITLAB_TOKEN=claude-docker-proxy"* ]]
  grep -q -- "-e GLAB_PROXY_BEARER -e GLAB_PROXY_BASIC" "$CALLS"
  run ! grep -q glpat_secret "$CALLS"
  run ! grep -rq glpat_secret "$stage"
}

@test "start_auth_sidecar: --api routes through the sidecar without a CA" {
  WITH_API=1 ANTHROPIC_API_KEY=sk-secret ANTHROPIC_BASE_URL=https://llm.example.com/anthropic/
  stage="$BATS_TEST_TMPDIR/stage"; mkdir -p "$stage"
  AUTH_PROXY_NETWORK=claude-auth-x AUTH_PROXY_SIDECAR=claude-auth-proxy-x
  start_auth_sidecar 2>/dev/null
  [ "$API_SIDECAR_ACTIVE" = 1 ]
  [ "$API_PROXY_UPSTREAM" = https://llm.example.com ] && [ "$API_PROXY_PREFIX" = /anthropic ]
  [ "$(cat "$stage/auth-proxy/caddy/api-cred.caddy")" = 'request_header x-api-key "{env.API_PROXY_KEY}"
request_header -Authorization' ]
  [ ! -s "$stage/auth-proxy/caddy/api-transport.caddy" ]
  got=$(lines_of "${ENV_ARGS[@]}")
  [[ "$got" == *"ANTHROPIC_BASE_URL=http://claude-docker-api-proxy:8080"* ]]
  [[ "$got" == *"ANTHROPIC_API_KEY=claude-docker-proxy"* ]]
  [[ "$got" != *ANTHROPIC_AUTH_TOKEN* ]] && [[ "$got" != *UV_SYSTEM_CERTS* ]]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *$'--add-host\nclaude-docker-api-proxy:10.0.0.2'* ]]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" != *root.crt* ]]
  run ! grep -q "^docker cp" "$CALLS"
  grep -q -- "-e API_PROXY_KEY " "$CALLS"
  run ! grep -q -- "API_PROXY_BEARER" "$CALLS"
  run ! grep -q sk-secret "$CALLS"
  run ! grep -rq sk-secret "$stage"
}

@test "start_auth_sidecar: --api with an auth token and a CA" {
  WITH_API=1 ANTHROPIC_AUTH_TOKEN=tok-secret CLAUDE_DOCKER_API_CA="$BATS_TEST_TMPDIR/ca.pem"
  echo PEM >"$CLAUDE_DOCKER_API_CA"
  stage="$BATS_TEST_TMPDIR/stage"; mkdir -p "$stage"
  start_auth_sidecar 2>/dev/null
  [ "$API_PROXY_UPSTREAM" = https://api.anthropic.com ] && [ -z "$API_PROXY_PREFIX" ]
  [ "$API_PROXY_BEARER" = "Bearer tok-secret" ]
  [ "$(cat "$stage/auth-proxy/caddy/api-cred.caddy")" = 'request_header -x-api-key
request_header Authorization "{env.API_PROXY_BEARER}"' ]
  [ "$(cat "$stage/auth-proxy/caddy/api-ca.pem")" = PEM ]
  grep -q "tls_trust_pool file /etc/ssl/certs/ca-certificates.crt /etc/caddy/api-ca.pem" "$stage/auth-proxy/caddy/api-transport.caddy"
  [[ "$(lines_of "${ENV_ARGS[@]}")" == *"ANTHROPIC_AUTH_TOKEN=claude-docker-proxy"* ]]
}

@test "start_auth_sidecar: one sidecar serves gh, glab and api" {
  sidecar_setup
  WITH_GLAB=1 GLAB_HOST_TOKEN=glpat GLAB_PROXY_HOST=gl.example.com WITH_API=1 ANTHROPIC_API_KEY=k
  run start_auth_sidecar
  [ "$status" -eq 0 ]
  [[ "$output" == *"auth-proxy sidecar 'claude-auth-proxy-x' is active for gh, glab, api"* ]]
  [ "$(grep -c "^docker run -d" "$CALLS")" -eq 1 ]
  [ "$(grep -c "^docker network create" "$CALLS")" -eq 1 ]
}

@test "start_auth_sidecar: --glab on the --api port is refused" {
  WITH_GLAB=1 GLAB_HOST_TOKEN=glpat GLAB_PROXY_HOST=gl.example.com:8080 WITH_API=1 ANTHROPIC_API_KEY=k
  stage="$BATS_TEST_TMPDIR/stage"; mkdir -p "$stage"
  run start_auth_sidecar
  [ "$status" -eq 1 ]
  [[ "$output" == *"collides with the --api proxy port"* ]]
  run ! grep -q "^docker" "$CALLS"
}

@test "start_auth_sidecar: network create failure aborts" {
  sidecar_setup
  STUB_FAIL="network"
  run start_auth_sidecar
  [ "$status" -eq 1 ]
  [[ "$output" == *"failed to create network 'claude-auth-x'"* ]]
  run ! grep -q "^docker run" "$CALLS"
}

@test "start_auth_sidecar: sidecar start failure aborts and names the -direct flags" {
  sidecar_setup
  WITH_API=1 ANTHROPIC_API_KEY=k
  STUB_FAIL="run"
  run start_auth_sidecar
  [ "$status" -eq 1 ]
  [[ "$output" == *"failed to start the auth-proxy sidecar"* ]]
  [[ "$output" == *"--gh-direct / --api-direct"* ]]
  run ! grep -q "^docker cp" "$CALLS"
}

@test "start_auth_sidecar: an exited sidecar reports Caddy's logs" {
  sidecar_setup
  STUB_LOGS="caddy: bad policy" STUB_ALIVE=""
  run start_auth_sidecar
  [ "$status" -eq 1 ]
  [[ "$output" == *"sidecar exited during startup"* ]]
  [[ "$output" == *"  | caddy: bad policy"* ]]
  run ! grep -q "^docker inspect" "$CALLS"
}

@test "start_auth_sidecar: no CA within the budget aborts" {
  sidecar_setup
  STUB_FAIL="cp"
  run start_auth_sidecar
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not produce a CA certificate within 15s"* ]]
  [ "$(grep -c "^docker cp" "$CALLS")" -eq 15 ]
}

@test "start_auth_sidecar: a config that never loads aborts, without trying the CA" {
  sidecar_setup
  STUB_LOGS="still starting"
  run start_auth_sidecar
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not load its config within 15s"* ]]
  run ! grep -q "^docker cp" "$CALLS"
}

@test "start_auth_sidecar: a failing inspect reaches the address error" {
  STUB_FAIL="inspect"
  # Under set -e, which `run` would ignore: without `|| true` on the inspect
  # the shell aborts before this message prints.
  run_script_fn 'WITH_GH=1 GH_HOST_TOKEN=t stage=$HOME/st; mkdir -p "$stage"; start_auth_sidecar'
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not determine the auth-proxy sidecar's network address"* ]]
  [[ "$output" != *"is active"* ]]
}

# --- build_host_args ---

@test "build_host_args: adds each entry to the agent container" {
  ADD_HOSTS=(gitlab.example.com:10.1.2.3 github.com:140.82.121.4)
  build_host_args
  [ "$(lines_of "${MOUNT_ARGS[@]}")" = $'--add-host\ngitlab.example.com:10.1.2.3\n--add-host\ngithub.com:140.82.121.4' ]
}

@test "build_host_args: under --gh the sidecar's hosts are skipped with a warning" {
  ADD_HOSTS=(GitHub.com:140.82.121.4 gitlab.example.com:10.1.2.3)
  GH_SIDECAR_ACTIVE=1
  run build_host_args
  [[ "$output" == *"entry 'GitHub.com:140.82.121.4' skipped"* ]]
  build_host_args 2>/dev/null
  [ "$(lines_of "${MOUNT_ARGS[@]}")" = $'--add-host\ngitlab.example.com:10.1.2.3' ]
}

@test "build_host_args: under --glab the proxied GitLab host is skipped" {
  ADD_HOSTS=(GL.example.com:10.1.2.3 registry.gl.example.com:10.1.2.4)
  GLAB_SIDECAR_ACTIVE=1 GLAB_PROXY_HOST=gl.example.com:8443
  build_host_args 2>/dev/null
  [ "$(lines_of "${MOUNT_ARGS[@]}")" = $'--add-host\nregistry.gl.example.com:10.1.2.4' ]
}

@test "build_host_args: nothing set adds nothing" {
  build_host_args
  [ "${#MOUNT_ARGS[@]}" -eq 0 ]
}

@test "start_auth_sidecar: without --egress-lock the agent joins the auth network" {
  sidecar_setup
  start_auth_sidecar 2>/dev/null
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *$'--network\nclaude-auth-x'* ]]
  run ! grep -q "^docker network connect" "$CALLS"
}

@test "start_auth_sidecar: under --egress-lock the sidecar joins the internal network" {
  sidecar_setup
  WITH_EGRESS_LOCK=1 EGRESS_NETWORK=claude-egress-x
  start_auth_sidecar 2>/dev/null
  grep -qx "docker network connect claude-egress-x claude-auth-proxy-x" "$CALLS"
  # The agent's address for the sidecar is the one on the internal network,
  # and the agent itself is not put on the auth network (it has a route out).
  grep -q '^docker inspect .*"claude-egress-x"' "$CALLS"
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" != *"--network"* ]]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *$'--add-host\napi.github.com:10.0.0.2'* ]]
}

@test "start_auth_sidecar: failing to join the internal network aborts" {
  sidecar_setup
  WITH_EGRESS_LOCK=1 EGRESS_NETWORK=claude-egress-x
  STUB_FAIL="network:connect"
  run start_auth_sidecar
  [ "$status" -eq 1 ]
  [[ "$output" == *"failed to attach the auth-proxy sidecar to 'claude-egress-x'"* ]]
  [[ "$output" == *"no credential was forwarded"* ]]
  run ! grep -q "^docker inspect" "$CALLS"
}

# --- start_egress_sidecar ---

egress_setup() {
  WITH_API=1 WITH_EGRESS_LOCK=1 egress_api_host=llm.example.eu
  ANTHROPIC_BASE_URL=https://llm.example.eu/v1
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage"
  EGRESS_NETWORK=claude-egress-x EGRESS_OUT_NETWORK=claude-egress-out-x
  EGRESS_SIDECAR=claude-egress-proxy-x
  STUB_LOGS="Accepting HTTP Socket connections at conn1 local=[::]:3128"
}

@test "start_egress_sidecar: no-op without --egress-lock" {
  WITH_API=1
  start_egress_sidecar
  [ ! -s "$CALLS" ]
  [[ "${ENV_ARGS[*]}" != *proxy* ]]
}

@test "start_egress_sidecar: wires the agent to the proxy on the internal network only" {
  egress_setup
  proxy_sid=x
  start_egress_sidecar 2>/dev/null
  # squid from its own image (cached here: inspect succeeds, so no build),
  # unprivileged, on the outbound network, then attached to the internal one.
  run ! grep -q "^docker build" "$CALLS"
  grep -q "^docker run -d --name claude-egress-proxy-x --network claude-egress-out-x --user squid --cap-drop ALL --security-opt no-new-privileges .*--entrypoint /usr/sbin/squid claude-docker-egress-proxy:[0-9]* -N$" "$CALLS"
  grep -qx "docker network connect claude-egress-x claude-egress-proxy-x" "$CALLS"
  grep -q "^docker run -d --name claude-egress-proxy-x .* --label claude-docker.started=[0-9]* --label claude-docker.owner=$(uname -n):$(pid_ns):$$ --label claude-docker.log=[0-9]*T[0-9]*Z-x " "$CALLS"
  grep -qx "acl egress_model_endpoint dstdomain -n llm.example.eu" "$stage/egress-squid.conf"
  # The internal network, and Claude Code's managed settings, read-only.
  [ "$(lines_of "${MOUNT_ARGS[@]}")" = "--network
claude-egress-x
-v
$stage/egress-managed-settings.json:/etc/claude-code/managed-settings.json:ro" ]
  grep -q '"ANTHROPIC_BASE_URL": "https://llm.example.eu/v1"' "$stage/egress-managed-settings.json"
  # Written once squid's address is known, so the pin names this session's.
  grep -q '"HTTPS_PROXY": "http://10.0.0.2:3128"' "$stage/egress-managed-settings.json"
  local env
  env=$(lines_of "${ENV_ARGS[@]}")
  # Whole lines: a no_proxy that also lists e.g. github.com would let that
  # traffic skip the proxy (and its log).
  for v in http_proxy https_proxy HTTP_PROXY HTTPS_PROXY; do
    [[ "$env"$'\n' == *$'\n'"$v=http://10.0.0.2:3128"$'\n'* ]]
  done
  [[ "$env"$'\n' == *$'\n'"no_proxy=localhost,127.0.0.1,::1"$'\n'* ]]
  [[ "$env"$'\n' == *$'\n'"NO_PROXY=localhost,127.0.0.1,::1"$'\n'* ]]
  [[ "$env"$'\n' == *$'\n'"CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"$'\n'* ]]
  [[ "$env"$'\n' == *$'\n'"CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL=1"$'\n'* ]]
  # entrypoint.sh pre-approves ANTHROPIC_API_KEY only under this flag.
  [[ "$env"$'\n' == *$'\n'"CLAUDE_DOCKER_EGRESS_LOCK=1"$'\n'* ]]
  [ -n "$egress_started" ]
}

@test "gen_egress_proxy_containerfile: pinned Alpine base, squid floor, unprivileged user" {
  run gen_egress_proxy_containerfile
  [ "$output" = "FROM alpine:3.24.4@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf
RUN apk add --no-cache 'squid>=7.6' 'libcrypto3>=3.5.10-r0' 'libssl3>=3.5.10-r0' 'busybox>=1.37.0-r32' && squid -v | head -1
USER squid" ]
}

@test "ensure_egress_image: builds a missing image, named by the Containerfile's checksum" {
  stage="$BATS_TEST_TMPDIR/stage"; mkdir -p "$stage"
  STUB_FAIL="image:inspect"
  ensure_egress_image 2>/dev/null
  local sum
  sum=$(gen_egress_proxy_containerfile | cksum | cut -d' ' -f1)
  [ "$EGRESS_IMAGE" = "claude-docker-egress-proxy:$sum" ]
  grep -qx "docker build -q -t claude-docker-egress-proxy:$sum -f $stage/egress-proxy/Containerfile $stage/egress-proxy" "$CALLS"
  [ "$(cat "$stage/egress-proxy/Containerfile")" = "$(gen_egress_proxy_containerfile)" ]
  # A different recipe is a different image, never a stale reuse.
  EGRESS_PROXY_SQUID_MIN=9.9
  [ "claude-docker-egress-proxy:$(gen_egress_proxy_containerfile | cksum | cut -d' ' -f1)" != "$EGRESS_IMAGE" ]
}

@test "ensure_egress_image: a cached image is reused, an override is used as is" {
  stage="$BATS_TEST_TMPDIR/stage"; mkdir -p "$stage"
  ensure_egress_image
  run ! grep -q "^docker build" "$CALLS"
  CLAUDE_DOCKER_EGRESS_PROXY_IMAGE=registry.example/squid@sha256:abc
  ensure_egress_image
  [ "$EGRESS_IMAGE" = "registry.example/squid@sha256:abc" ]
}

@test "start_egress_sidecar: a failed proxy image build aborts before any container" {
  egress_setup
  STUB_FAIL="image:inspect build"
  run start_egress_sidecar
  [ "$status" -eq 1 ]
  [[ "$output" == *"failed to build the --egress-lock proxy image"* ]]
  run ! grep -q "^docker run" "$CALLS"
}

@test "start_egress_sidecar: with the gh sidecar, squid resolves GitHub to it" {
  egress_setup
  GH_SIDECAR_ACTIVE=1 proxy_ip=10.0.0.9
  start_egress_sidecar 2>/dev/null
  local run_line
  run_line=$(grep "^docker run -d --name claude-egress-proxy-x" "$CALLS")
  for h in github.com api.github.com uploads.github.com; do
    [[ "$run_line" == *"--add-host $h:10.0.0.9"* ]]
  done
}

@test "start_egress_sidecar: squid resolves the --glab and --api names to the auth sidecar" {
  egress_setup
  GLAB_SIDECAR_ACTIVE=1 GLAB_PROXY_HOST=gl.example.com:8443 API_SIDECAR_ACTIVE=1 proxy_ip=10.0.0.9
  start_egress_sidecar 2>/dev/null
  local run_line
  run_line=$(grep "^docker run -d --name claude-egress-proxy-x" "$CALLS")
  [[ "$run_line" == *"--add-host gl.example.com:10.0.0.9 "* ]]
  [[ "$run_line" == *"--add-host claude-docker-api-proxy:10.0.0.9 "* ]]
  grep -q '"ANTHROPIC_BASE_URL": "http://claude-docker-api-proxy:8080"' "$stage/egress-managed-settings.json"
}

@test "start_egress_sidecar: squid gets the CLAUDE_DOCKER_ADD_HOSTS entries" {
  egress_setup
  ADD_HOSTS=(gitlab.example.com:10.1.2.3)
  start_egress_sidecar 2>/dev/null
  grep -q "^docker run -d --name claude-egress-proxy-x .*--add-host gitlab.example.com:10.1.2.3 " "$CALLS"
}

@test "start_egress_sidecar: under --gh, ADD_HOSTS GitHub entries stay off squid" {
  egress_setup
  GH_SIDECAR_ACTIVE=1 API_SIDECAR_ACTIVE=1 proxy_ip=10.0.0.9
  ADD_HOSTS=(GitHub.com:140.82.121.4 gitlab.example.com:10.1.2.3 claude-docker-api-proxy:10.9.9.9)
  start_egress_sidecar 2>/dev/null
  local run_line
  run_line=$(grep "^docker run -d --name claude-egress-proxy-x" "$CALLS")
  [[ "$run_line" == *"--add-host gitlab.example.com:10.1.2.3 "* ]]
  [[ "$run_line" != *"140.82.121.4"* ]] && [[ "$run_line" != *"10.9.9.9"* ]]
}

@test "start_egress_sidecar: proxy start failure aborts" {
  egress_setup
  STUB_FAIL="run"
  run start_egress_sidecar
  [ "$status" -eq 1 ]
  [[ "$output" == *"failed to start the --egress-lock proxy"* ]]
  [[ "$output" == *"agent container was never started"* ]]
  run ! grep -q "^docker network connect" "$CALLS"
}

@test "start_egress_sidecar: no log is saved for a proxy that never started" {
  egress_setup
  STUB_FAIL="run"
  run_script_fn 'WITH_API=1 WITH_EGRESS_LOCK=1 egress_api_host=gw.eu ANTHROPIC_BASE_URL=https://gw.eu stage=$HOME/st; mkdir -p "$stage"
    EGRESS_NETWORK=n EGRESS_OUT_NETWORK=o EGRESS_SIDECAR=p; trap egress_save_log EXIT; start_egress_sidecar'
  [ "$status" -eq 1 ]
  [[ "$output" != *"egress log saved"* ]]
  [ ! -e "$EGRESS_LOG_DIR" ]
}

@test "start_egress_sidecar: a proxy that started but couldn't join the network still has its log saved" {
  egress_setup
  STUB_FAIL="network:connect"
  run_script_fn 'WITH_API=1 WITH_EGRESS_LOCK=1 egress_api_host=gw.eu ANTHROPIC_BASE_URL=https://gw.eu stage=$HOME/st; mkdir -p "$stage"
    EGRESS_NETWORK=n EGRESS_OUT_NETWORK=o EGRESS_SIDECAR=p; trap egress_save_log EXIT; start_egress_sidecar'
  [ "$status" -eq 1 ]
  [[ "$output" == *"egress log saved"* ]]
}

@test "start_egress_sidecar: failing to join the internal network aborts" {
  egress_setup
  STUB_FAIL="network:connect"
  run start_egress_sidecar
  [ "$status" -eq 1 ]
  [[ "$output" == *"failed to join the --egress-lock proxy to network "* ]]
  run ! grep -q "^docker logs" "$CALLS"
}

@test "start_egress_sidecar: an exited proxy reports squid's logs" {
  egress_setup
  STUB_ALIVE="" STUB_LOGS="FATAL: Bungled /etc/squid/squid.conf line 3"
  run start_egress_sidecar
  [ "$status" -eq 1 ]
  [[ "$output" == *"proxy exited during startup"* ]]
  [[ "$output" == *"  | FATAL: Bungled /etc/squid/squid.conf line 3"* ]]
  run ! grep -q "^docker inspect" "$CALLS"
}

@test "start_egress_sidecar: not accepting connections within the budget aborts" {
  egress_setup
  STUB_LOGS="Starting Squid Cache"
  run start_egress_sidecar
  [ "$status" -eq 1 ]
  [[ "$output" == *"was not accepting connections within 15s"* ]]
  [[ "$output" == *"  | Starting Squid Cache"* ]]
  # 15 readiness polls, plus the one that prints the tail.
  [ "$(grep -c "^docker logs claude-egress-proxy-x" "$CALLS")" -eq 16 ]
  run ! grep -q "^docker inspect" "$CALLS"
}

@test "start_egress_sidecar: a failing inspect reaches the address error" {
  STUB_FAIL="inspect" STUB_LOGS="Accepting HTTP Socket connections"
  # Under set -e, like the gh sidecar case above.
  run_script_fn 'WITH_API=1 WITH_EGRESS_LOCK=1 egress_api_host=gw.eu ANTHROPIC_BASE_URL=https://gw.eu stage=$HOME/st; mkdir -p "$stage"
    EGRESS_NETWORK=n EGRESS_OUT_NETWORK=o EGRESS_SIDECAR=p; start_egress_sidecar'
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not determine the --egress-lock proxy's address"* ]]
  [[ "$output" != *"is active"* ]]
}

# --- stage_host_config ---

@test "stage_host_config: follows one symlink to the real dir" {
  CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/cfg"
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$CLAUDE_CONFIG_DIR" "$stage" "$BATS_TEST_TMPDIR/real/skills"
  echo hi >"$BATS_TEST_TMPDIR/real/skills/s.md"
  ln -s ../real/skills "$CLAUDE_CONFIG_DIR/skills"
  stage_host_config
  [ "$(cat "$stage/skills/s.md")" = hi ]
  [ ! -L "$stage/skills" ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"$stage/skills:/root/.claude/skills:ro"* ]]
}

@test "stage_host_config: a symlink chain is refused with a warning" {
  CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/cfg"
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$CLAUDE_CONFIG_DIR" "$stage" "$BATS_TEST_TMPDIR/real/skills"
  echo hi >"$BATS_TEST_TMPDIR/real/skills/s.md"
  ln -s real/skills "$BATS_TEST_TMPDIR/hop"
  ln -s ../hop "$CLAUDE_CONFIG_DIR/skills"
  run --separate-stderr stage_host_config
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"skipping $CLAUDE_CONFIG_DIR/skills"* ]]
  [ ! -e "$stage/skills" ]
}

# A skill linked from a repo the user also opens as a workspace: the session
# can plant links in that repo, so only links that stay inside it survive.
setup_linked_skill() {
  CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/cfg"
  stage="$BATS_TEST_TMPDIR/stage"
  SECRET="$BATS_TEST_TMPDIR/secret"
  REPO="$BATS_TEST_TMPDIR/repo-skills/foo"
  mkdir -p "$CLAUDE_CONFIG_DIR/skills" "$stage" "$REPO/lib" "$SECRET"
  echo key >"$SECRET/id_ed25519"
  echo body >"$REPO/SKILL.md"
  printf '#!/bin/sh\n' >"$REPO/lib/run.sh"
  chmod +x "$REPO/lib/run.sh"
  ln -s "$REPO" "$CLAUDE_CONFIG_DIR/skills/foo"
}

@test "stage_host_config: a linked skill is copied, internal links kept" {
  setup_linked_skill
  ln -s lib/run.sh "$REPO/entry"
  ln -s ../SKILL.md "$REPO/lib/up"
  stage_host_config
  [ "$(cat "$stage/skills/foo/SKILL.md")" = body ]
  [ -x "$stage/skills/foo/lib/run.sh" ]
  [ "$(readlink "$stage/skills/foo/entry")" = lib/run.sh ]
  [ "$(cat "$stage/skills/foo/lib/up")" = body ]
}

@test "stage_host_config: a linked skill's .git is not copied" {
  setup_linked_skill
  mkdir -p "$REPO/.git/objects"
  echo obj >"$REPO/.git/objects/x"
  echo hidden >"$REPO/.hidden"
  stage_host_config
  [ ! -e "$stage/skills/foo/.git" ]
  [ "$(cat "$stage/skills/foo/.hidden")" = hidden ]
}

@test "stage_host_config: links planted inside a linked skill are not followed" {
  setup_linked_skill
  ln -s "$SECRET/id_ed25519" "$REPO/abs"
  ln -s ../../secret/id_ed25519 "$REPO/rel"
  ln -s ../.. "$REPO/lib/root"
  run --separate-stderr stage_host_config
  [ "$status" -eq 0 ]
  ! grep -rq key "$stage"
  [ ! -e "$stage/skills/foo/abs" ] && [ ! -e "$stage/skills/foo/rel" ] && [ ! -e "$stage/skills/foo/lib/root" ]
  [[ "$stderr" == *"$REPO/abs"* ]]
  [ "$(cat "$stage/skills/foo/SKILL.md")" = body ]
}

@test "stage_host_config: an item that is a link gives its entries no hop" {
  # skills -> a dotfiles repo the user also opens as a workspace: a link the
  # session plants in there must not reach a host directory.
  CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/cfg"
  stage="$BATS_TEST_TMPDIR/stage"
  SECRET="$BATS_TEST_TMPDIR/secret"
  DOT="$BATS_TEST_TMPDIR/dotfiles/skills"
  mkdir -p "$CLAUDE_CONFIG_DIR" "$stage" "$SECRET" "$DOT/foo"
  echo key >"$SECRET/id_ed25519"
  echo body >"$DOT/foo/SKILL.md"
  ln -s "$DOT" "$CLAUDE_CONFIG_DIR/skills"
  ln -s "$SECRET" "$DOT/x"
  ln -s foo "$DOT/alias"
  run --separate-stderr stage_host_config
  [ "$status" -eq 0 ]
  ! grep -rq key "$stage"
  [ ! -e "$stage/skills/x" ]
  [[ "$stderr" == *"skipping $DOT/x"* ]]
  [ "$(cat "$stage/skills/foo/SKILL.md")" = body ]
  [ "$(readlink "$stage/skills/alias")" = foo ]
}

@test "stage_host_config: a kept link whose target starts with - is recreated" {
  setup_linked_skill
  echo notes >"$REPO/-notes.md"
  ln -s -- -notes.md "$REPO/dash"
  run --separate-stderr stage_host_config
  [ "$status" -eq 0 ]
  [ "$(readlink "$stage/skills/foo/dash")" = -notes.md ]
  [ "$(cat "$stage/skills/foo/SKILL.md")" = body ]
}

@test "stage_host_config: a trailing-slash link to a skill swapped for a link is refused" {
  setup_linked_skill
  rm "$CLAUDE_CONFIG_DIR/skills/foo"
  ln -s "$REPO/" "$CLAUDE_CONFIG_DIR/skills/foo"
  rm -rf "$REPO"
  ln -s "$SECRET" "$REPO"
  run --separate-stderr stage_host_config
  [ "$status" -eq 0 ]
  ! grep -rq key "$stage"
  [[ "$stderr" == *"skipping"*"skills/foo"* ]]
}

@test "stage_host_config: identity checks that never match skip items, not the launch" {
  # Stands in for a platform whose stat reports inodes differently (Git Bash).
  setup_linked_skill
  echo rules >"$CLAUDE_CONFIG_DIR/CLAUDE.md"
  file_id() { echo 0:0; }
  run --separate-stderr stage_host_config
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"skipping"* ]]
  [ ! -e "$stage/skills" ] && [ ! -e "$stage/CLAUDE.md" ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" != *"/root/.claude/skills"* ]]
}

@test "one_hop: strips trailing slashes, refuses . and .. targets" {
  mkdir -p "$BATS_TEST_TMPDIR/t"
  ln -s "$BATS_TEST_TMPDIR/t//" "$BATS_TEST_TMPDIR/slash"
  [ "$(one_hop "$BATS_TEST_TMPDIR/slash")" = "$BATS_TEST_TMPDIR/t" ]
  ln -s "$BATS_TEST_TMPDIR/t/." "$BATS_TEST_TMPDIR/dot"
  ln -s "$BATS_TEST_TMPDIR/t/.." "$BATS_TEST_TMPDIR/dotdot"
  ! one_hop "$BATS_TEST_TMPDIR/dot"
  ! one_hop "$BATS_TEST_TMPDIR/dotdot"
}

@test "stage_host_config: a linked skill swapped for a link is refused" {
  setup_linked_skill
  rm -rf "$REPO"
  ln -s "$SECRET" "$REPO"
  run --separate-stderr stage_host_config
  [ "$status" -eq 0 ]
  ! grep -rq key "$stage"
  [[ "$stderr" == *"skipping"*"skills/foo"* ]]
}

@test "stage_host_config: CLAUDE.md and settings are staged copies, one hop" {
  CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/cfg"
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$CLAUDE_CONFIG_DIR" "$stage" "$BATS_TEST_TMPDIR/dotfiles"
  echo rules >"$BATS_TEST_TMPDIR/dotfiles/CLAUDE.md"
  ln -s ../dotfiles/CLAUDE.md "$CLAUDE_CONFIG_DIR/CLAUDE.md"
  echo '{}' >"$CLAUDE_CONFIG_DIR/settings.docker.json"
  stage_host_config
  [ "$(cat "$stage/CLAUDE.md")" = rules ]
  [ "$(cat "$stage/settings.docker.json")" = '{}' ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"$stage/CLAUDE.md:/root/.claude/CLAUDE.md:ro"* ]]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"$stage/settings.docker.json:/run/claude-docker/settings.json:ro"* ]]
}

@test "stage_host_config: CLAUDE.md through a second link is refused" {
  CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/cfg"
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$CLAUDE_CONFIG_DIR" "$stage" "$BATS_TEST_TMPDIR/dotfiles"
  echo key >"$BATS_TEST_TMPDIR/secret"
  ln -s ../secret "$BATS_TEST_TMPDIR/dotfiles/CLAUDE.md"
  ln -s ../dotfiles/CLAUDE.md "$CLAUDE_CONFIG_DIR/CLAUDE.md"
  run --separate-stderr stage_host_config
  [ "$status" -eq 0 ]
  [ ! -e "$stage/CLAUDE.md" ]
  [[ "$stderr" == *"skipping $CLAUDE_CONFIG_DIR/CLAUDE.md"* ]]
}

@test "stage_host_config: a symlink cycle is skipped, not looped on" {
  CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/cfg"
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$CLAUDE_CONFIG_DIR" "$stage"
  ln -s agents2 "$CLAUDE_CONFIG_DIR/agents"
  ln -s agents "$CLAUDE_CONFIG_DIR/agents2"
  run stage_host_config
  [ "$status" -eq 0 ]
  [ ! -e "$stage/agents" ]
}

# Run the generated statusline wrapper against a host script at $1.
run_statusline() {
  sed "s#/root/.claude/statusline-command.original.sh#$1#" "$stage/statusline-command.sh" >"$BATS_TEST_TMPDIR/wrap.sh"
  chmod +x "$BATS_TEST_TMPDIR/wrap.sh"
  run sh -c 'echo "{}" | "$1"' _ "$BATS_TEST_TMPDIR/wrap.sh"
}

@test "stage_host_config: statusline wrapper prefixes the flag tag" {
  CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/cfg"
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$CLAUDE_CONFIG_DIR" "$stage"
  printf '#!/bin/sh\ncat >/dev/null; printf body\n' >"$CLAUDE_CONFIG_DIR/statusline-command.sh"
  chmod +x "$CLAUDE_CONFIG_DIR/statusline-command.sh"
  stage_host_config
  [ -x "$stage/statusline-command.sh" ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"$stage/statusline-command.original.sh:/root/.claude/statusline-command.original.sh:ro"* ]]
  [ -x "$stage/statusline-command.original.sh" ]
  CLAUDE_DOCKER_FLAGS=gh,aws run_statusline "$CLAUDE_CONFIG_DIR/statusline-command.sh"
  [ "$output" = $'\033[33mdocker:gh,aws\033[0m body' ]
  run_statusline "$CLAUDE_CONFIG_DIR/statusline-command.sh"
  [ "$output" = body ]
}

@test "stage_host_config: a non-executable statusline falls back to bash" {
  CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/cfg"
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$CLAUDE_CONFIG_DIR" "$stage"
  printf 'cat >/dev/null; echo "${BASH_VERSION:+bash}"\n' >"$CLAUDE_CONFIG_DIR/statusline-command.sh"
  chmod 644 "$CLAUDE_CONFIG_DIR/statusline-command.sh"
  stage_host_config
  run_statusline "$CLAUDE_CONFIG_DIR/statusline-command.sh"
  [ "$output" = bash ]
}

# --- stage_plugins (plugins.docker) ---

# A plugin checkout outside every workspace, linked into plugins.docker, with
# a manifest, a skill and a hook. No workspaces unless a test adds them.
setup_plugin() {
  CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/cfg"
  stage="$BATS_TEST_TMPDIR/stage"
  PLUG="$BATS_TEST_TMPDIR/git-work/demo"
  mkdir -p "$CLAUDE_CONFIG_DIR/plugins.docker" "$stage" "$PLUG/.claude-plugin" \
    "$PLUG/skills/hello" "$PLUG/hooks" "$PLUG/.git"
  printf '{\n  "name": "demo",\n  "author": {\n    "name": "ada"\n  },\n  "mcpServers": {"x": {"name": "x"}}\n}\n' \
    >"$PLUG/.claude-plugin/plugin.json"
  echo "say hello" >"$PLUG/skills/hello/SKILL.md"
  echo '{"hooks":{}}' >"$PLUG/hooks/hooks.json"
  echo obj >"$PLUG/.git/HEAD"
  ln -s "$PLUG" "$CLAUDE_CONFIG_DIR/plugins.docker/demo"
  SEEN_PATHS=() SEEN_RO=() SEEN_SHOWN=() MOUNT_ARGS=() ENV_ARGS=()
  plugin_tty() { return 1; }
}
# Add workspace $1 (made if missing) as build_workspace_mounts would record
# it; $2=1 for read-only.
add_ws() {
  mkdir -p "$1"
  SEEN_PATHS+=("$(cd -P "$1" && pwd -P)") SEEN_SHOWN+=("$1") SEEN_RO+=("${2:+1}")
}
# Approve every plugin present now, as a "y" at the prompt would.
approve_plugins() {
  plugin_tty() { return 0; }
  stage_plugins <<<y >/dev/null 2>&1
  plugin_tty() { return 1; }
  rm -rf "$stage" && mkdir -p "$stage"
  MOUNT_ARGS=() ENV_ARGS=() PLUGINS_MOUNTED=0
}

@test "stage_plugins: a new plugin is asked about, and yes loads it read-only and records it" {
  setup_plugin
  echo docs >"$PLUG/README.md"
  plugin_tty() { return 0; }
  run --separate-stderr stage_plugins <<<y
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"plugin 'demo'"*"new or changed"* ]]
  [[ "$stderr" == *"added	hooks/hooks.json (may run code)"* ]]
  [[ "$stderr" == *"added	skills/hello/SKILL.md (may run code)"* ]]
  [[ "$stderr" == *"added	skills/hello/"$'\n'* ]]
  [[ "$stderr" != *"README.md (may run code)"* ]]
  [[ "$stderr" == *"8 file(s) or folder(s) differ, 3 of them may run code"* ]]
  [[ "$stderr" == *"to review exactly what would be loaded, look in $stage/plugins.docker/demo"* ]]
  [[ "$stderr" == *"approval covers these files, not code they fetch or run from elsewhere"* ]]
  [[ "$stderr" == *"[y/N]"* ]]
  stage_plugins <<<y 2>/dev/null
  [ "$PLUGINS_MOUNTED" = 1 ]
  [ "$(cat "$stage/plugins.docker/demo/skills/hello/SKILL.md")" = "say hello" ]
  [ ! -e "$stage/plugins.docker/demo/.git" ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"$stage/plugins.docker:/run/claude-docker/plugins.src:ro"* ]]
  # The entrypoint gets the hash of what was approved, and loads only a copy
  # that hashes the same.
  sum=$(printf '%s\n' "$(plugin_manifest "$stage/plugins.docker/demo")" | sha256_stdin)
  [[ "$(lines_of "${ENV_ARGS[@]}")" == *$'-e\nCLAUDE_DOCKER_PLUGINS=demo='"$sum"* ]]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *$'--tmpfs\n/root/.claude/plugins/data/demo-inline'* ]]
  ls "$HOME/.local/state/claude-docker/plugins/"*/demo.manifest
}

@test "stage_plugins: an approved, unchanged plugin loads without a prompt or terminal" {
  setup_plugin
  approve_plugins
  run --separate-stderr stage_plugins
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
  stage_plugins
  [ "$PLUGINS_MOUNTED" = 1 ]
  [ -d "$stage/plugins.docker/demo" ]
}

@test "stage_plugins: a changed plugin lists what changed, and no leaves it out and asks again" {
  setup_plugin
  approve_plugins
  echo '{"hooks":{"SessionStart":[]}}' >"$PLUG/hooks/hooks.json"
  mkdir -p "$PLUG/scripts" && echo 'echo hi' >"$PLUG/scripts/new.sh"
  rm "$PLUG/skills/hello/SKILL.md"
  plugin_tty() { return 0; }
  run --separate-stderr stage_plugins <<<n
  [[ "$stderr" == *"changed	hooks/hooks.json (may run code)"* ]]
  [[ "$stderr" == *"added	scripts/new.sh (may run code)"* ]]
  [[ "$stderr" == *"removed	skills/hello/SKILL.md"* ]]
  [[ "$stderr" == *"not loading plugin 'demo' this time"* ]]
  stage_plugins <<<"" 2>/dev/null
  [ "$PLUGINS_MOUNTED" = 0 ]
  [ ! -e "$stage/plugins.docker/demo" ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" != *plugins.docker* ]]
  run --separate-stderr stage_plugins <<<n
  [[ "$stderr" == *"[y/N]"* ]]
}

@test "stage_plugins: without a terminal an unapproved plugin is left out, approved ones still load" {
  setup_plugin
  approve_plugins
  mkdir -p "$BATS_TEST_TMPDIR/git-work/other/.claude-plugin"
  echo '{"name": "other"}' >"$BATS_TEST_TMPDIR/git-work/other/.claude-plugin/plugin.json"
  ln -s "$BATS_TEST_TMPDIR/git-work/other" "$CLAUDE_CONFIG_DIR/plugins.docker/other"
  run --separate-stderr stage_plugins
  [[ "$stderr" == *"not loading plugin 'other': it is new or changed"*"at a terminal"* ]]
  stage_plugins 2>/dev/null
  [ "$PLUGINS_MOUNTED" = 1 ]
  [ -d "$stage/plugins.docker/demo" ] && [ ! -e "$stage/plugins.docker/other" ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" != *other-inline* ]]
}

@test "stage_plugins: approvals are per config dir" {
  setup_plugin
  approve_plugins
  CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/cfg-work"
  mkdir -p "$CLAUDE_CONFIG_DIR/plugins.docker"
  ln -s "$PLUG" "$CLAUDE_CONFIG_DIR/plugins.docker/demo"
  run --separate-stderr stage_plugins
  [[ "$stderr" == *"not loading plugin 'demo': it is new or changed"* ]]
}

@test "stage_plugins: approval state is never mounted" {
  setup_plugin
  approve_plugins
  stage_plugins
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" != *".local/state"* ]]
}

@test "stage_plugins: a checkout open as a writable workspace is not loaded" {
  setup_plugin
  approve_plugins
  add_ws "$PLUG"
  run --separate-stderr stage_plugins
  [[ "$stderr" == *"not loading plugin 'demo'"*"writable workspace '$PLUG'"*"--plugin-dir /workspaces/"* ]]
  stage_plugins 2>/dev/null
  [ "$PLUGINS_MOUNTED" = 0 ]
  [ ! -e "$stage/plugins.docker/demo" ]
}

@test "stage_plugins: a checkout below a writable workspace is not loaded" {
  setup_plugin
  approve_plugins
  add_ws "$BATS_TEST_TMPDIR/git-work"
  stage_plugins 2>/dev/null
  [ "$PLUGINS_MOUNTED" = 0 ]
}

@test "stage_plugins: a workspace given through a symlink is matched by inode" {
  setup_plugin
  approve_plugins
  ln -s "$BATS_TEST_TMPDIR/git-work" "$BATS_TEST_TMPDIR/alias"
  SEEN_PATHS+=("$BATS_TEST_TMPDIR/alias/demo") SEEN_SHOWN+=(alias) SEEN_RO+=("")
  stage_plugins 2>/dev/null
  [ "$PLUGINS_MOUNTED" = 0 ]
}

@test "stage_plugins: a read-only workspace does not stop a plugin" {
  setup_plugin
  approve_plugins
  add_ws "$PLUG" 1
  add_ws "$BATS_TEST_TMPDIR/elsewhere"
  stage_plugins
  [ "$PLUGINS_MOUNTED" = 1 ]
}

@test "stage_plugins: a worktree whose repository is a writable workspace is not loaded" {
  setup_plugin
  MAIN="$BATS_TEST_TMPDIR/demo-main"
  mkdir -p "$MAIN/.git/worktrees/demo"
  echo "../.." >"$MAIN/.git/worktrees/demo/commondir"
  rm -rf "$PLUG/.git"
  echo "gitdir: $MAIN/.git/worktrees/demo" >"$PLUG/.git"
  approve_plugins
  add_ws "$MAIN"
  run --separate-stderr stage_plugins
  [[ "$stderr" == *"not loading plugin 'demo'"*"'$MAIN'"* ]]
}

@test "stage_plugins: a plugins.docker or config dir inside a writable workspace loads nothing" {
  setup_plugin
  approve_plugins
  add_ws "$BATS_TEST_TMPDIR/cfg"
  run --separate-stderr stage_plugins
  [[ "$stderr" == *"not loading plugins from $CLAUDE_CONFIG_DIR/plugins.docker"* ]]
  stage_plugins 2>/dev/null
  [ "$PLUGINS_MOUNTED" = 0 ]
}

@test "stage_plugins: a manifest without a single plain name is refused" {
  setup_plugin
  plugin_tty() { return 0; }
  echo '{"name": "a/b"}' >"$PLUG/.claude-plugin/plugin.json"
  run --separate-stderr stage_plugins <<<y
  [[ "$stderr" == *"skipping plugin 'demo': .claude-plugin/plugin.json needs exactly one top-level \"name\""* ]]
  # Nested names don't count against the top-level one.
  printf '{"name": "x", "mcpServers": {"y": {"name": "y"}}}\n' >"$PLUG/.claude-plugin/plugin.json"
  stage_plugins <<<y 2>/dev/null
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"/root/.claude/plugins/data/x-inline"* ]]
  rm "$PLUG/.claude-plugin/plugin.json"
  rm -rf "$stage" && mkdir -p "$stage"
  MOUNT_ARGS=()
  stage_plugins <<<y 2>/dev/null
  [ "$PLUGINS_MOUNTED" = 0 ]
}

@test "stage_plugins: a symlink chain under plugins.docker is refused" {
  setup_plugin
  rm "$CLAUDE_CONFIG_DIR/plugins.docker/demo"
  ln -s "$PLUG" "$BATS_TEST_TMPDIR/hop"
  ln -s "$BATS_TEST_TMPDIR/hop" "$CLAUDE_CONFIG_DIR/plugins.docker/demo"
  run --separate-stderr stage_plugins
  [[ "$stderr" == *"skipping plugin $CLAUDE_CONFIG_DIR/plugins.docker/demo"* ]]
}

@test "stage_plugins: no plugins.docker, nothing staged and no host plugins/ mount" {
  CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/cfg"
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$CLAUDE_CONFIG_DIR/plugins/cache/x" "$stage"
  echo x >"$CLAUDE_CONFIG_DIR/plugins/cache/x/f"
  SEEN_PATHS=() SEEN_RO=() SEEN_SHOWN=() MOUNT_ARGS=()
  stage_plugins
  [ "$PLUGINS_MOUNTED" = 0 ]
  [ ! -e "$stage/plugins.docker" ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" != *plugins* ]]
}

@test "plugin_manifest: content, mode, rename and link target change it; .git does not" {
  setup_plugin
  stage_plugins 2>/dev/null || true
  d="$BATS_TEST_TMPDIR/m"
  mkdir -p "$d/sub" && echo a >"$d/sub/f" && ln -s sub/f "$d/l"
  m0=$(plugin_manifest "$d")
  echo b >"$d/sub/f";            m1=$(plugin_manifest "$d"); [ "$m1" != "$m0" ]
  chmod +x "$d/sub/f";           m2=$(plugin_manifest "$d"); [ "$m2" != "$m1" ]
  mv "$d/sub/f" "$d/sub/g";      m3=$(plugin_manifest "$d"); [ "$m3" != "$m2" ]
  ln -sfn sub/g "$d/l";          m4=$(plugin_manifest "$d"); [ "$m4" != "$m3" ]
  # Staging never copies .git, so the manifest of a staged copy can't see it.
  mkdir -p "$PLUG/.git/refs" && echo new >"$PLUG/.git/refs/x"
  rm -rf "$stage" && mkdir -p "$stage"
  plugin_tty() { return 0; }
  stage_plugins <<<y >/dev/null 2>&1
  a=$(plugin_manifest "$stage/plugins.docker/demo")
  echo newer >"$PLUG/.git/refs/x"
  rm -rf "$stage" && mkdir -p "$stage"
  stage_plugins <<<y >/dev/null 2>&1
  [ "$(plugin_manifest "$stage/plugins.docker/demo")" = "$a" ]
}

@test "stage_plugins: a dotted name gets the data dir Claude Code uses" {
  setup_plugin
  printf '{"name": "my.plug_x"}\n' >"$PLUG/.claude-plugin/plugin.json"
  approve_plugins
  stage_plugins
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *$'--tmpfs\n/root/.claude/plugins/data/my-plug_x-inline'* ]]
}

@test "stage_plugins: a second plugin with the same name is skipped, before any prompt" {
  setup_plugin
  approve_plugins
  cp -R "$PLUG" "$BATS_TEST_TMPDIR/git-work/demo-wt"
  ln -s "$BATS_TEST_TMPDIR/git-work/demo-wt" "$CLAUDE_CONFIG_DIR/plugins.docker/demo-wt"
  plugin_tty() { return 0; }
  run --separate-stderr stage_plugins <<<y
  [[ "$stderr" == *"skipping plugin 'demo-wt': another plugin"*"same name ('demo')"* ]]
  [[ "$stderr" != *"[y/N]"* ]]
  stage_plugins <<<y 2>/dev/null
  [ "$(lines_of "${MOUNT_ARGS[@]}" | grep -c -- '^--tmpfs$')" -eq 1 ]
  [ ! -e "$stage/plugins.docker/demo-wt" ]
}

@test "stage_plugins: a file name with an escape sequence is refused, not shown" {
  setup_plugin
  plugin_tty() { return 0; }
  : >"$PLUG/zz$(printf '\033')[2A"
  run --separate-stderr stage_plugins <<<y
  [[ "$stderr" == *"skipping plugin 'demo': a file name has a character other than printable ASCII"* ]]
  [[ "$stderr" != *"[y/N]"* ]]
}

@test "stage_plugins: links that leave the plugin are not in the copy" {
  setup_plugin
  echo secret >"$BATS_TEST_TMPDIR/outside"
  ln -s "$BATS_TEST_TMPDIR/outside" "$PLUG/hooks/x.sh"
  ln -s ../../outside "$PLUG/hooks/y.sh"
  ln -s hooks.json "$PLUG/hooks/z.json"
  plugin_tty() { return 0; }
  stage_plugins <<<y 2>/dev/null
  [ "$PLUGINS_MOUNTED" = 1 ]
  [ ! -e "$stage/plugins.docker/demo/hooks/x.sh" ] && [ ! -L "$stage/plugins.docker/demo/hooks/x.sh" ]
  [ ! -e "$stage/plugins.docker/demo/hooks/y.sh" ] && [ ! -L "$stage/plugins.docker/demo/hooks/y.sh" ]
  # A link that stays inside is kept, and its target is in the copy and hashed.
  [ "$(readlink "$stage/plugins.docker/demo/hooks/z.json")" = hooks.json ]
}

@test "stage_plugins: a write error while copying stops the launch and leaves no partial copy" {
  setup_plugin
  copy_tree_nofollow() { mkdir -p "$2/.claude-plugin" && : >"$2/.claude-plugin/plugin.json"; return 2; }
  run --separate-stderr stage_plugins
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"could not copy plugin 'demo'"*"stopping"* ]]
  [ ! -e "$stage/plugins.docker/demo" ]
}

@test "stage_plugins: a copy that fails otherwise skips the plugin and leaves no partial copy" {
  setup_plugin
  copy_tree_nofollow() { mkdir -p "$2/hooks" && : >"$2/hooks/run.sh"; return 1; }
  run --separate-stderr stage_plugins
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"skipping plugin 'demo': it could not be copied"* ]]
  [ ! -e "$stage/plugins.docker/demo" ]
}

@test "stage_plugins: a C1 control or bidi override in a file name is refused too" {
  setup_plugin
  plugin_tty() { return 0; }
  : >"$PLUG/hooks/a$(printf '\302\233')2A"
  run --separate-stderr stage_plugins <<<y
  [[ "$stderr" == *"skipping plugin 'demo': a file name has a character other than printable ASCII"* ]]
  rm "$PLUG/hooks/a$(printf '\302\233')2A"
  : >"$PLUG/hooks/evil$(printf '\342\200\256')sj.md"
  run --separate-stderr stage_plugins <<<y
  [[ "$stderr" == *"skipping plugin 'demo': a file name has a character other than printable ASCII"* ]]
  [[ "$stderr" != *"[y/N]"* ]]
}

@test "stage_plugins: a re-approval lists edited, removed and added entries" {
  setup_plugin
  approve_plugins
  echo '{"hooks":{"x":1}}' >"$PLUG/hooks/hooks.json"
  rm "$PLUG/skills/hello/SKILL.md"
  mkdir "$PLUG/empty"
  plugin_tty() { return 0; }
  run --separate-stderr stage_plugins <<<n
  [[ "$stderr" == *"3 file(s) or folder(s) differ, 2 of them may run code"* ]]
  [[ "$stderr" == *"changed	hooks/hooks.json (may run code)"* ]]
  [[ "$stderr" == *"removed	skills/hello/SKILL.md (may run code)"* ]]
  [[ "$stderr" == *"added	empty/"* ]]
  [[ "$stderr" != *"empty/ (may run code)"* ]]
}

@test "stage_plugins: a change to an empty folder alone says what changed" {
  setup_plugin
  approve_plugins
  mkdir "$PLUG/empty"
  plugin_tty() { return 0; }
  run --separate-stderr stage_plugins <<<n
  [[ "$stderr" == *"1 file(s) or folder(s) differ, 0 of them may run code"* ]]
  [[ "$stderr" == *"added	empty/"* ]]
}

@test "stage_plugins: a writable workspace inside the plugin is caught" {
  setup_plugin
  approve_plugins
  add_ws "$PLUG/hooks"
  run --separate-stderr stage_plugins
  [[ "$stderr" == *"not loading plugin 'demo'"*"'$PLUG/hooks'"* ]]
}

@test "stage_plugins: a relative XDG_STATE_HOME, or approvals in a writable workspace, load nothing" {
  setup_plugin
  approve_plugins
  XDG_STATE_HOME=state run --separate-stderr stage_plugins
  [[ "$stderr" == *"XDG_STATE_HOME must be an absolute path"* ]]
  add_ws "$HOME/.local"
  run --separate-stderr stage_plugins
  [[ "$stderr" == *"not loading plugins from"*"overlaps writable workspace '$HOME/.local'"* ]]
}

@test "stage_plugins: a .git file that can't be resolved fails closed" {
  setup_plugin
  rm -r "$PLUG/.git"
  echo "gitdir: $BATS_TEST_TMPDIR/nowhere" >"$PLUG/.git"
  approve_plugins
  add_ws "$BATS_TEST_TMPDIR/elsewhere"
  run --separate-stderr stage_plugins
  [[ "$stderr" == *"not loading plugin 'demo'"*"can't be resolved"* ]]
}

@test "plugin_changes: lists code first, caps the list, counts the rest" {
  d="$BATS_TEST_TMPDIR/m"
  mkdir -p "$d"
  for i in $(seq 1 50); do echo "$i" >"$d/p$i.png"; done
  echo x >"$d/hook.js"
  plugin_manifest "$d" >"$BATS_TEST_TMPDIR/new"
  run plugin_changes "$BATS_TEST_TMPDIR/none" "$BATS_TEST_TMPDIR/new"
  [ "${lines[0]}" = "51 file(s) or folder(s) differ, 1 of them may run code:" ]
  [ "${lines[1]}" = $'added\thook.js (may run code)' ]
  [ "${lines[$((PLUGINS_LIST_MAX + 1))]}" = "... and 11 more" ]
}

@test "plugin_changes: only exact documentation names and images are not code" {
  d="$BATS_TEST_TMPDIR/m"
  mkdir -p "$d/hooks"
  docs="README README.md README.txt LICENSE LICENCE.md COPYING NOTICE CHANGELOG.md logo.png"
  code="hooks/README.sh hooks/CHANGELOG-hook.js LICENSE-hook.py README.md.sh"
  for f in $docs $code; do echo x >"$d/$f"; done
  plugin_manifest "$d" >"$BATS_TEST_TMPDIR/new"
  run plugin_changes "$BATS_TEST_TMPDIR/none" "$BATS_TEST_TMPDIR/new"
  [ "${lines[0]}" = "14 file(s) or folder(s) differ, 4 of them may run code:" ]
  for f in $code; do printf '%s\n' "$output" | grep -qxF "added	$f (may run code)"; done
  for f in $docs; do printf '%s\n' "$output" | grep -qxF "added	$f"; done
}

@test "plugin_manifest: an entry that is not a file, folder or link fails" {
  d="$BATS_TEST_TMPDIR/m"
  mkdir -p "$d"
  echo x >"$d/a"
  plugin_manifest "$d" >/dev/null
  mkfifo "$d/pipe"
  run plugin_manifest "$d"
  [ "$status" -ne 0 ]
}

@test "entrypoint.sh carries the same manifest functions as run.sh" {
  a=$(declare -f sha256_cmd sha256_stdin plugin_manifest)
  b=$(bash -c 'source "$1" && declare -f sha256_cmd sha256_stdin plugin_manifest' _ "$BATS_TEST_DIRNAME/../../entrypoint.sh")
  [ -n "$a" ]
  [ "$a" = "$b" ]
}

# --- guard_host_dirs (stage root and state dir out of reach) ---

@test "guard_host_dirs: a writable workspace containing the stage root refuses to start" {
  SEEN_PATHS=() SEEN_RO=() SEEN_SHOWN=()
  add_ws "$HOME"
  run --separate-stderr guard_host_dirs "$HOME/.cache/claude-docker"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"not starting: writable workspace '$HOME' overlaps $HOME/.cache/claude-docker"*"--ro=PATH"* ]]
}

@test "guard_host_dirs: a workspace inside the stage root, or one holding the state dir, refuses to start" {
  SEEN_PATHS=() SEEN_RO=() SEEN_SHOWN=()
  add_ws "$HOME/.cache/claude-docker/host.other"
  run --separate-stderr guard_host_dirs "$HOME/.cache/claude-docker"
  [ "$status" -eq 1 ]
  SEEN_PATHS=() SEEN_RO=() SEEN_SHOWN=()
  add_ws "$HOME/.local"
  run --separate-stderr guard_host_dirs "$HOME/.cache/claude-docker" "$HOME/.local/state/claude-docker"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"overlaps $HOME/.local/state/claude-docker"* ]]
}

@test "guard_host_dirs: a workspace reached through a symlink is matched by inode" {
  SEEN_PATHS=() SEEN_RO=() SEEN_SHOWN=()
  ln -s "$HOME" "$BATS_TEST_TMPDIR/home-link"
  add_ws "$BATS_TEST_TMPDIR/home-link"
  run --separate-stderr guard_host_dirs "$HOME/.cache/claude-docker"
  [ "$status" -eq 1 ]
}

@test "guard_host_dirs: read-only and unrelated workspaces start, and the folders are made" {
  SEEN_PATHS=() SEEN_RO=() SEEN_SHOWN=()
  add_ws "$HOME" 1
  add_ws "$BATS_TEST_TMPDIR/repo"
  run --separate-stderr guard_host_dirs "$HOME/.cache/claude-docker" "$HOME/.local/state/claude-docker"
  [ "$status" -eq 0 ]
  [ -d "$HOME/.cache/claude-docker" ]
  [ -d "$HOME/.local/state/claude-docker" ]
}

@test "guard_host_dirs: a symlinked stage root refuses to start" {
  SEEN_PATHS=() SEEN_RO=() SEEN_SHOWN=()
  mkdir -p "$HOME/.cache" "$BATS_TEST_TMPDIR/elsewhere"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$HOME/.cache/claude-docker"
  run --separate-stderr guard_host_dirs "$HOME/.cache/claude-docker"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"must be a directory owned by you, not a symlink"* ]]
}

@test "guard_host_dirs: a folder that can't be created is skipped" {
  SEEN_PATHS=() SEEN_RO=() SEEN_SHOWN=()
  : >"$BATS_TEST_TMPDIR/file"
  run --separate-stderr guard_host_dirs "$BATS_TEST_TMPDIR/file/state/claude-docker"
  [ "$status" -eq 0 ]
}

@test "plugin_name: only the one top-level name counts" {
  d="$BATS_TEST_TMPDIR/p"
  mkdir -p "$d/.claude-plugin"
  echo '{"author":{"name":"decoy"},"name":"real","mcpServers":{"a":{"name":"b"}}}' >"$d/.claude-plugin/plugin.json"
  [ "$(plugin_name "$d")" = real ]
  # A JSON escape in the name (X becomes a backslash): Claude reads "abc".
  echo '{"name":"Xu0061bc","author":{"name":"decoy"}}' | sed 's/X/\\/' >"$d/.claude-plugin/plugin.json"
  grep -qF 'u0061' "$d/.claude-plugin/plugin.json"
  run plugin_name "$d"
  [ "$status" -ne 0 ]
  echo '{"name":"a","name":"b"}' >"$d/.claude-plugin/plugin.json"
  run plugin_name "$d"
  [ "$status" -ne 0 ]
  # An escaped top-level key: "naXu006de" (X a backslash) is "name" to Claude.
  echo '{"name":"a","naXu006de":"evil.x"}' | sed 's/X/\\/' >"$d/.claude-plugin/plugin.json"
  grep -qF 'u006d' "$d/.claude-plugin/plugin.json"
  run plugin_name "$d"
  [ "$status" -ne 0 ]
  # An escape in a nested key or a value elsewhere is fine.
  echo '{"name":"a","author":{"naXu006de":"x"},"description":"aXnb"}' | sed 's/X/\\/g' >"$d/.claude-plugin/plugin.json"
  [ "$(plugin_name "$d")" = a ]
  echo '{"author":{"name":"x"},"description":"name: \"y\""}' >"$d/.claude-plugin/plugin.json"
  run plugin_name "$d"
  [ "$status" -ne 0 ]
}

@test "plugin_manifest: a link whose name starts with - records its target" {
  d="$BATS_TEST_TMPDIR/m"
  mkdir -p "$d" && echo a >"$d/a.sh" && echo b >"$d/b.sh"
  ln -s a.sh "$d/-run"
  m1=$(plugin_manifest "$d")
  ln -sfn b.sh "$d/-run"
  m2=$(plugin_manifest "$d")
  [ "$m1" != "$m2" ]
}

@test "plugin_manifest: a name with a newline is refused" {
  d="$BATS_TEST_TMPDIR/m"
  mkdir -p "$d" && : >"$d/$(printf 'a\nb')"
  run plugin_manifest "$d"
  [ "$status" -ne 0 ]
}

# --- stage_git_overlays ---

@test "stage_git_overlays: overlays a real .git/config" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git"
  echo "[core]" >"$WS/.git/config"
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS")
  stage_git_overlays 2>/dev/null
  grep -q "relativeWorktrees = true" "$stage/git-config-repo"
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"$stage/git-config-repo:/workspaces/repo/.git/config:ro"* ]]
}

@test "stage_git_overlays: the overlay is read-only, and the session is told once" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git" "$BATS_TEST_TMPDIR/lib/.git"
  echo "[core]" >"$WS/.git/config"
  echo "[core]" >"$BATS_TEST_TMPDIR/lib/.git/config"
  SEEN_NAMES=(repo lib) SEEN_PATHS=("$WS" "$BATS_TEST_TMPDIR/lib")
  run --separate-stderr stage_git_overlays
  [ "$status" -eq 0 ]
  [ "$stderr" = "claude-docker: repo config (.git/config) is read-only in the container; push with 'git push origin HEAD' (-u can't save tracking) and change repo config on the host
claude-docker: repo hooks (.git/hooks) are read-only in the container; install or change hooks on the host" ]
  stage_git_overlays 2>/dev/null
  [ "$GIT_CONFIG_RO" = 1 ]
  [ "$(grep -c -- '/.git/config:ro$' < <(lines_of "${MOUNT_ARGS[@]}"))" = 2 ]
}

@test "stage_git_overlays: no overlay, no notice" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage"
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS")
  run --separate-stderr stage_git_overlays
  [ -z "$stderr" ]
  stage_git_overlays
  [ "$GIT_CONFIG_RO" = 0 ]
  [ "$GIT_HOOKS_RO" = 0 ]
}

@test "stage_git_overlays: a symlinked .git/config is skipped" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git"
  ln -s /etc/hostname "$WS/.git/config"
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS")
  stage_git_overlays 2>/dev/null
  [ ! -e "$stage/git-config-repo" ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" != *"/.git/config:ro"* ]]
}

@test "stage_git_overlays: a refused .git/config warns; no repo stays quiet" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git" "$BATS_TEST_TMPDIR/norepo"
  ln -s /etc/hostname "$WS/.git/config"
  SEEN_NAMES=(repo norepo) SEEN_PATHS=("$WS" "$BATS_TEST_TMPDIR/norepo")
  run --separate-stderr stage_git_overlays
  [ "$status" -eq 0 ]
  [[ "$stderr" == "claude-docker: no .git/config overlay for $WS: it is a symlink, or changed while being read; git in the container uses the host file"$'\n'* ]]
  [[ "$stderr" != *"norepo"* ]]
}

@test "stage_git_overlays: a stage write error stops the launch, without the symlink warning" {
  [ "$(id -u)" != 0 ] || skip "root can write a read-only directory"
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git"
  echo "[core]" >"$WS/.git/config"
  chmod 500 "$stage"
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS")
  run --separate-stderr stage_git_overlays
  chmod 700 "$stage"
  [ "$status" -eq 1 ]
  [[ "$stderr" != *"no .git/config overlay"* ]]
}

@test "stage_git_overlays: a .git dir that is a link to a dir is skipped" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$BATS_TEST_TMPDIR/elsewhere"
  echo key >"$BATS_TEST_TMPDIR/elsewhere/config"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$WS/.git"
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS")
  stage_git_overlays
  [ ! -e "$stage/git-config-repo" ]
  [ "${#MOUNT_ARGS[@]}" -eq 0 ]
}

@test "stage_git_overlays: only a valid host core.autocrlf is carried" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git"
  echo "[core]" >"$WS/.git/config"
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS") IS_MSYS=1
  git() { printf 'true\n[alias]\n\tx = !id\n'; }
  stage_git_overlays
  ! grep -q autocrlf "$stage/git-config-repo"
  ! grep -q alias "$stage/git-config-repo"
}

# --- stage_git_overlays: read-only .git/hooks (#308) ---

@test "git hooks: copied and mounted read-only, executable bit kept" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git/hooks"
  printf '#!/bin/sh\nexit 0\n' >"$WS/.git/hooks/pre-commit"
  chmod 755 "$WS/.git/hooks/pre-commit"
  echo sample >"$WS/.git/hooks/pre-push.sample"
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS")
  stage_git_overlays 2>/dev/null
  [ "$GIT_HOOKS_RO" = 1 ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"$stage/git-hooks-repo:/workspaces/repo/.git/hooks:ro"* ]]
  cmp "$WS/.git/hooks/pre-commit" "$stage/git-hooks-repo/pre-commit"
  [ -x "$stage/git-hooks-repo/pre-commit" ]
  cmp "$WS/.git/hooks/pre-push.sample" "$stage/git-hooks-repo/pre-push.sample"
}

@test "git hooks: a missing hooks dir is created empty on the host and mounted" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git"
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS")
  stage_git_overlays 2>/dev/null
  [ -d "$WS/.git/hooks" ] && [ ! -L "$WS/.git/hooks" ] && [ -O "$WS/.git/hooks" ]
  [ -z "$(ls -A "$WS/.git/hooks")" ]
  [ -d "$stage/git-hooks-repo" ] && [ -z "$(ls -A "$stage/git-hooks-repo")" ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"/workspaces/repo/.git/hooks:ro"* ]]
}

@test "git hooks: a symlinked hooks dir is refused with a warning, its target not copied" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git" "$BATS_TEST_TMPDIR/elsewhere"
  echo secret >"$BATS_TEST_TMPDIR/elsewhere/key"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$WS/.git/hooks"
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS")
  run --separate-stderr stage_git_overlays
  [ "$status" -eq 0 ]
  [ "$stderr" = "claude-docker: no read-only .git/hooks for $WS: could not copy it; hooks there stay writable in the container" ]
  stage_git_overlays 2>/dev/null
  [ "$GIT_HOOKS_RO" = 0 ]
  [ ! -e "$stage/git-hooks-repo" ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" != *"/.git/hooks"* ]]
}

@test "git hooks: a link inside hooks that leaves it is not copied" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git/hooks"
  echo secret >"$BATS_TEST_TMPDIR/secret"
  ln -s "$BATS_TEST_TMPDIR/secret" "$WS/.git/hooks/post-checkout"
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS")
  stage_git_overlays 2>/dev/null
  [ "$GIT_HOOKS_RO" = 1 ]
  [ ! -e "$stage/git-hooks-repo/post-checkout" ] && [ ! -L "$stage/git-hooks-repo/post-checkout" ]
}

@test "git hooks: a relative link into the workspace is kept as a link, never read" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git/hooks/pre-commit.d" "$WS/scripts"
  printf '#!/bin/sh\nexit 0\n' >"$WS/scripts/pre-commit"
  ln -s ../../scripts/pre-commit "$WS/.git/hooks/pre-commit"
  ln -s ../../../scripts/pre-commit "$WS/.git/hooks/pre-commit.d/lint"
  ln -s ../shared-hook "$WS/.git/hooks/post-merge"
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS")
  run --separate-stderr stage_git_overlays
  [[ "$stderr" != *"skipping"* ]]
  stage_git_overlays 2>/dev/null
  [ "$GIT_HOOKS_RO" = 1 ]
  [ "$(readlink "$stage/git-hooks-repo/pre-commit")" = ../../scripts/pre-commit ]
  [ "$(readlink "$stage/git-hooks-repo/pre-commit.d/lint")" = ../../../scripts/pre-commit ]
  [ "$(readlink "$stage/git-hooks-repo/post-merge")" = ../shared-hook ]
}

@test "git hooks: a relative link out of the workspace is skipped with a warning" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git/hooks/pre-commit.d"
  echo secret >"$BATS_TEST_TMPDIR/secret"
  ln -s ../../../secret "$WS/.git/hooks/pre-commit"
  ln -s ../../../../secret "$WS/.git/hooks/pre-commit.d/lint"
  ln -s ../../scripts/../../secret "$WS/.git/hooks/post-merge"
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS")
  run --separate-stderr stage_git_overlays
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"skipping $WS/.git/hooks/pre-commit: a symlink to ../../../secret, outside the copied directory"* ]]
  [[ "$stderr" == *"skipping $WS/.git/hooks/pre-commit.d/lint: a symlink"* ]]
  [[ "$stderr" == *"skipping $WS/.git/hooks/post-merge: a symlink"* ]]
  stage_git_overlays 2>/dev/null
  [ "$GIT_HOOKS_RO" = 1 ]
  [ ! -L "$stage/git-hooks-repo/pre-commit" ] && [ ! -e "$stage/git-hooks-repo/pre-commit" ]
  [ ! -L "$stage/git-hooks-repo/pre-commit.d/lint" ]
  [ ! -L "$stage/git-hooks-repo/post-merge" ]
  ! grep -rq secret "$stage/git-hooks-repo"
}

@test "git hooks: an absolute link into the workspace is rewritten to its mount" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git/hooks/pre-commit.d" "$WS/scripts"
  printf '#!/bin/sh\nexit 0\n' >"$WS/scripts/pre-commit"
  ln -s "$WS/scripts/pre-commit" "$WS/.git/hooks/pre-commit"
  ln -s "$WS/scripts/pre-commit" "$WS/.git/hooks/pre-commit.d/lint"
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS")
  stage_git_overlays 2>/dev/null
  [ "$GIT_HOOKS_RO" = 1 ]
  [ "$(readlink "$stage/git-hooks-repo/pre-commit")" = /workspaces/repo/scripts/pre-commit ]
  [ "$(readlink "$stage/git-hooks-repo/pre-commit.d/lint")" = /workspaces/repo/scripts/pre-commit ]
}

@test "git hooks: an absolute link that only looks like it is in the workspace is skipped" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git/hooks" "$WS/scripts"
  echo secret >"$BATS_TEST_TMPDIR/secret"
  ln -s "$WS/scripts/../../secret" "$WS/.git/hooks/pre-commit"
  ln -s "$WS/./scripts/x" "$WS/.git/hooks/post-merge"
  ln -s "$WS-other/scripts/x" "$WS/.git/hooks/post-checkout"
  ln -s "$WS" "$WS/.git/hooks/pre-push"
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS")
  stage_git_overlays 2>/dev/null
  [ "$GIT_HOOKS_RO" = 1 ]
  [ -z "$(ls -A "$stage/git-hooks-repo")" ]
}

@test "copy_git_hooks: a stage write error returns 2, without the read warning" {
  [ "$(id -u)" != 0 ] || skip "root can write a read-only directory"
  mkdir -p "$WS/.git/hooks" "$BATS_TEST_TMPDIR/copy"
  echo hook >"$WS/.git/hooks/pre-commit"
  chmod 500 "$BATS_TEST_TMPDIR/copy"
  run --separate-stderr copy_git_hooks "$WS" "$BATS_TEST_TMPDIR/copy" /workspaces/repo
  chmod 700 "$BATS_TEST_TMPDIR/copy" 2>/dev/null || true
  [ "$status" -eq 2 ]
  [[ "$stderr" != *"changed while being read"* ]]
}

@test "git hooks: a stage write error in the copy stops the launch, without the warning" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git/hooks"
  copy_git_hooks() { return 2; }
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS")
  run --separate-stderr stage_git_overlays
  [ "$status" -eq 1 ]
  [[ "$stderr" != *"no read-only .git/hooks"* ]]
}

@test "git hooks: a refused copy warns and mounts nothing" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$WS/.git/hooks"
  copy_git_hooks() { return 1; }
  SEEN_NAMES=(repo) SEEN_PATHS=("$WS")
  run --separate-stderr stage_git_overlays
  [ "$status" -eq 0 ]
  [ "$stderr" = "claude-docker: no read-only .git/hooks for $WS: could not copy it; hooks there stay writable in the container" ]
  stage_git_overlays 2>/dev/null
  [ "$GIT_HOOKS_RO" = 0 ]
  [ ! -e "$stage/git-hooks-repo" ]
}

@test "copy_tree_nofollow: a stage write error returns 2 through nested directories" {
  [ "$(id -u)" != 0 ] || skip "root can write a read-only directory"
  mkdir -p "$BATS_TEST_TMPDIR/src/a/b" "$BATS_TEST_TMPDIR/dst/a/b"
  echo x >"$BATS_TEST_TMPDIR/src/a/b/f"
  chmod 500 "$BATS_TEST_TMPDIR/dst/a/b"
  run copy_tree_nofollow "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/dst" 0 0
  chmod 700 "$BATS_TEST_TMPDIR/dst/a/b" 2>/dev/null || true
  [ "$status" -eq 2 ]
}

@test "git hooks: a .git link, a .git pointer file and a read-only workspace get none" {
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$stage" "$BATS_TEST_TMPDIR/elsewhere/hooks" "$BATS_TEST_TMPDIR/wt" "$BATS_TEST_TMPDIR/ro/.git"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$WS/.git"
  echo "gitdir: $BATS_TEST_TMPDIR/elsewhere" >"$BATS_TEST_TMPDIR/wt/.git"
  SEEN_NAMES=(repo wt ro) SEEN_PATHS=("$WS" "$BATS_TEST_TMPDIR/wt" "$BATS_TEST_TMPDIR/ro") SEEN_RO=("" "" 1)
  run --separate-stderr stage_git_overlays
  [[ "$stderr" != *"hooks"* ]]
  stage_git_overlays 2>/dev/null
  [ "$GIT_HOOKS_RO" = 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/ro/.git/hooks" ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" != *"/.git/hooks"* ]]
}

@test "copy_git_hooks: never copies through a .git swapped for a link mid-copy" {
  sec="$BATS_TEST_TMPDIR/sec"
  mkdir -p "$sec/hooks" "$WS/.git/hooks"
  echo key >"$sec/hooks/pre-commit"
  echo own >"$WS/.git/hooks/pre-commit"
  # As for the .git/config race below: rename .git aside and back (same inode).
  (
    cd "$WS" || exit 1
    while :; do
      mv .git .git.keep && ln -s "$sec" .git
      rm .git && mv .git.keep .git
    done
  ) 3>&- &
  SWAPPER=$!
  local leaks=0 copies=0 tries=0
  while { [ "$tries" -lt 300 ] || [ "$copies" -lt 5 ]; } && [ "$tries" -lt 3000 ]; do
    tries=$((tries + 1))
    rm -rf "$BATS_TEST_TMPDIR/copy"
    if copy_git_hooks "$WS" "$BATS_TEST_TMPDIR/copy" 2>/dev/null; then
      copies=$((copies + 1))
      ! grep -rq key "$BATS_TEST_TMPDIR/copy" || leaks=$((leaks + 1))
    fi
  done
  kill "$SWAPPER"; wait "$SWAPPER" 2>/dev/null || true
  echo "# hooks .git swap: copies=$copies/$tries leaks=$leaks" >&3
  [ "$leaks" -eq 0 ] && [ "$copies" -gt 0 ]
}

@test "repo hooks note: follows the repo config note in the one flag" {
  GIT_CONFIG_RO=1 GIT_HOOKS_RO=1
  CONTAINER_PATHS=(/workspaces/a) SEEN_SHOWN=(/home/me/a) SEEN_RO=("")
  CLAUDE_FLAGS=(--append-system-prompt "mine")
  build_cmd
  [ "$(grep -c -- '^--append-system-prompt$' < <(printf '%s\n' "${CMD[@]}"))" = 1 ]
  run append_values
  [[ "$output" == "# Repository config (claude-docker)"$'\n'* ]]
  [[ "$output" == *"on the host."$'\n\n'"# Repository hooks (claude-docker)"$'\n'* ]]
  [[ "$output" == *'`pre-commit install`'* ]]
  [[ "$output" == *"on the host."$'\n\n'"mine"$'\n--' ]]
}

@test "repo hooks note: absent without a hooks mount" {
  GIT_CONFIG_RO=1
  CONTAINER_PATHS=(/workspaces/a) SEEN_SHOWN=(/home/me/a) SEEN_RO=("")
  CLAUDE_FLAGS=()
  build_cmd
  run append_values
  [[ "$output" != *"Repository hooks"* ]]
}

# --- cat_nofollow / link_stays_inside ---

@test "cat_nofollow: reads a regular file below the root" {
  mkdir -p "$WS/.git"
  echo cfg >"$WS/.git/config"
  run cat_nofollow "$WS" .git/config
  [ "$status" -eq 0 ] && [ "$output" = cfg ]
}

@test "cat_nofollow: an exported CDPATH adds nothing to a relative dir's file" {
  # A relative --claude-dir reaches cat_nofollow as a relative directory; with
  # CDPATH set, cd would print it into the staged file. run.sh unsets it.
  mkdir -p "$BATS_TEST_TMPDIR/myclaude"
  echo body >"$BATS_TEST_TMPDIR/myclaude/CLAUDE.md"
  export CDPATH=.
  run_script_fn "init_shell; cd '$BATS_TEST_TMPDIR' && cat_nofollow myclaude CLAUDE.md"
  unset CDPATH
  [ "$status" -eq 0 ] && [ "$output" = body ]
}

@test "main: the host env snapshot and init_shell run first, before anything reads a host file" {
  [ "$(declare -f main | sed -n '4p' | tr -d ' ;')" = snapshot_host_env ]
  [ "$(declare -f main | sed -n '5p' | tr -d ' ;')" = init_shell ]
}

@test "cat_nofollow: refuses a link at the file or at a directory" {
  mkdir -p "$BATS_TEST_TMPDIR/sec"
  echo key >"$BATS_TEST_TMPDIR/sec/config"
  mkdir -p "$WS/a"
  ln -s "$BATS_TEST_TMPDIR/sec/config" "$WS/a/config"
  run cat_nofollow "$WS" a/config
  [ "$status" -ne 0 ] && [ -z "$output" ]
  ln -s "$BATS_TEST_TMPDIR/sec" "$WS/b"
  run cat_nofollow "$WS" b/config
  [ "$status" -ne 0 ] && [ -z "$output" ]
}

# The #211 race: a writer keeps swapping $2 between the real thing and a link
# to the secret's counterpart. The real one is restored by hard link, so its
# inode holds and reads in between legitimately succeed; none may return the
# secret. Against the old [ ! -L ] then cp, this leaked in ~half the reads.
race_reads() {
  local sec="$BATS_TEST_TMPDIR/sec" target=$1
  (
    cd "$WS" || exit 1
    while :; do
      ln -s "$sec/config" "$target.l" && mv -f "$target.l" "$target"
      ln -f "$target.keep" "$target.r" && mv -f "$target.r" "$target"
    done
  ) 3>&- &
  SWAPPER=$!
  read_while_swapping "$target"
}

# Read .git/config through cat_nofollow while $SWAPPER runs, then stop it.
# None of the reads may return the secret, and at least one must succeed, or
# the race was never exercised. At least 600 attempts and 5 successful
# reads, up to 6000 attempts: reads succeed only between swaps (~2% of
# attempts for the .git swap on an idle machine), and on a busy one the
# swapper won all of a fixed 600 (CI saw reads=0).
read_while_swapping() {
  local label=$1 leaks=0 reads=0 tries=0 out
  while { [ "$tries" -lt 600 ] || [ "$reads" -lt 5 ]; } && [ "$tries" -lt 6000 ]; do
    tries=$((tries + 1))
    if out=$(cat_nofollow "$WS" .git/config); then
      reads=$((reads + 1))
      [ "$out" = cfg ] || leaks=$((leaks + 1))
    fi
  done
  kill "$SWAPPER"; wait "$SWAPPER" 2>/dev/null || true
  echo "# $label: reads=$reads/$tries leaks=$leaks" >&3
  [ "$leaks" -eq 0 ] && [ "$reads" -gt 0 ]
}

@test "cat_nofollow: never returns a .git/config swapped for a link mid-read" {
  mkdir -p "$BATS_TEST_TMPDIR/sec" "$WS/.git"
  echo key >"$BATS_TEST_TMPDIR/sec/config"
  echo cfg >"$WS/.git/config"
  ln "$WS/.git/config" "$WS/.git/config.keep"
  race_reads .git/config
}

@test "cat_nofollow: never reads through a .git swapped for a link mid-read" {
  sec="$BATS_TEST_TMPDIR/sec"
  mkdir -p "$sec" "$WS/.git"
  echo key >"$sec/config"
  echo cfg >"$WS/.git/config"
  # A directory can't be hard-linked: rename it aside and back (same inode).
  (
    cd "$WS" || exit 1
    while :; do
      mv .git .git.keep && ln -s "$sec" .git
      rm .git && mv .git.keep .git
    done
  ) 3>&- &
  SWAPPER=$!
  read_while_swapping .git
}

@test "link_stays_inside: relative links that stay in the copy root" {
  link_stays_inside lib/run.sh 0
  link_stays_inside ../SKILL.md 1
  ! link_stays_inside ../x 0
  ! link_stays_inside ../../x 1
  ! link_stays_inside /etc/passwd 3
  ! link_stays_inside a/../../x 2
  ! link_stays_inside ./x 0
  ! link_stays_inside .. 0
}

# --- build_workspace_mounts: symlinked workspace ---

@test "build_workspace_mounts: a symlinked workspace given with trailing slashes is announced" {
  mkdir -p "$BATS_TEST_TMPDIR/real-target"
  ln -s "$BATS_TEST_TMPDIR/real-target" "$BATS_TEST_TMPDIR/link-ws"
  WORKSPACES=("$BATS_TEST_TMPDIR/link-ws//")
  run --separate-stderr build_workspace_mounts
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"is a symlink; mounting '$BATS_TEST_TMPDIR/real-target'"* ]]
}

@test "build_workspace_mounts: a symlinked workspace mounts its target, announced" {
  mkdir -p "$BATS_TEST_TMPDIR/real-target"
  ln -s "$BATS_TEST_TMPDIR/real-target" "$BATS_TEST_TMPDIR/link-ws"
  WORKSPACES=("$BATS_TEST_TMPDIR/link-ws")
  build_workspace_mounts 2>"$BATS_TEST_TMPDIR/err"
  grep -q "is a symlink; mounting '$BATS_TEST_TMPDIR/real-target'" "$BATS_TEST_TMPDIR/err"
  [ "${SEEN_NAMES[0]}" = real-target ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"$BATS_TEST_TMPDIR/real-target:/workspaces/real-target"* ]]
}

# --- build_cmd ---

@test "build_cmd: extra workspaces become --add-dir" {
  CONTAINER_PATHS=(/workspaces/a /workspaces/b) CLAUDE_FLAGS=(--resume)
  build_cmd
  [ "${CMD[*]}" = "claude --add-dir /workspaces/b --resume" ]
}

@test "build_cmd: mounted plugins add --plugin-dir before the user's own" {
  CONTAINER_PATHS=(/workspaces/a) CLAUDE_FLAGS=(--plugin-dir /workspaces/a/p) PLUGINS_MOUNTED=1
  build_cmd
  [ "${CMD[*]}" = "claude --plugin-dir /run/claude-docker/plugins --plugin-dir /workspaces/a/p" ]
}

@test "build_cmd: no mounted plugins, no --plugin-dir" {
  CONTAINER_PATHS=(/workspaces/a) CLAUDE_FLAGS=() PLUGINS_MOUNTED=0
  build_cmd
  [ "${CMD[*]}" = "claude" ]
}

@test "build_cmd: CLAUDE_DOCKER_TMUX=1 wraps in plain tmux" {
  CONTAINER_PATHS=(/workspaces/a) CLAUDE_DOCKER_TMUX=1
  build_cmd
  [ "${CMD[*]:0:6}" = "tmux -u new-session -A -s claude" ]
  [ "${CMD[*]: -1}" = claude ]
}

@test "build_cmd: CLAUDE_DOCKER_TMUX=cc uses control mode" {
  CONTAINER_PATHS=(/workspaces/a) CLAUDE_DOCKER_TMUX=cc
  build_cmd
  [ "${CMD[*]:0:3}" = "tmux -u -CC" ]
}

@test "build_cmd: the tmux hold keeps a non-zero exit visible" {
  CONTAINER_PATHS=(/workspaces/a) CLAUDE_DOCKER_TMUX=1 CLAUDE_FLAGS=()
  build_cmd
  # CMD[7..] is: sh -c HOLD_ON_ERR _ claude; run it with `false` as claude.
  run sh -c "${CMD[8]}" _ false </dev/null
  [ "$status" -eq 1 ]
  [[ "$output" == *"[false exited 1"* ]]
}

# --- add_claude_flags / --host-paths (via build_cmd) ---

# Every value that follows an --append-system-prompt in CMD, one per line pair.
append_values() {
  local i n=${#CMD[@]}
  for ((i = 0; i < n; i++)); do
    [ "${CMD[$i]}" = --append-system-prompt ] && [ $((i + 1)) -lt "$n" ] && printf '%s\n--\n' "${CMD[$((i + 1))]}"
  done
  return 0
}

@test "host paths: off by default" {
  CONTAINER_PATHS=(/workspaces/a) SEEN_SHOWN=(/home/me/a) SEEN_RO=("")
  CLAUDE_FLAGS=(--append-system-prompt X)
  build_cmd
  [ "${CMD[*]}" = "claude --append-system-prompt X" ]
}

@test "host paths: --host-paths maps each workspace, read-only marked" {
  parse_args --host-paths
  CONTAINER_PATHS=(/workspaces/a /workspaces/lib) SEEN_SHOWN=(/home/me/a "/home/me/my lib") SEEN_RO=("" 1)
  CLAUDE_FLAGS=(--resume)
  build_cmd
  [ "$(grep -c -- '^--append-system-prompt$' < <(printf '%s\n' "${CMD[@]}"))" = 1 ]
  [[ "${CMD[*]: -1}" == --resume ]]
  run append_values
  [[ "$output" == *"- /workspaces/a is /home/me/a on the host"$'\n'* ]]
  [[ "$output" == *"- /workspaces/lib is /home/me/my lib on the host (read-only)"$'\n'* ]]
  [[ "$output" == *"give its host path."$'\n--' ]]
}

@test "host paths: CLAUDE_DOCKER_HOST_PATHS=1 turns it on" {
  CLAUDE_DOCKER_HOST_PATHS=1
  CONTAINER_PATHS=(/workspaces/a) SEEN_SHOWN=(/home/me/a) SEEN_RO=("")
  build_cmd
  run append_values
  [[ "$output" == *"/workspaces/a is /home/me/a on the host"* ]]
}

@test "host paths: the user's last --append-system-prompt follows the map in one flag" {
  WITH_HOST_PATHS=1
  CONTAINER_PATHS=(/workspaces/a) SEEN_SHOWN=(/home/me/a) SEEN_RO=("")
  CLAUDE_FLAGS=(--append-system-prompt "A" --resume --append-system-prompt="B b" --append-system-prompt-file p.md)
  build_cmd
  [ "$(grep -c -- '^--append-system-prompt' < <(printf '%s\n' "${CMD[@]}"))" = 2 ]
  run append_values
  [[ "$output" == *"give its host path."$'\n\n'"B b"$'\n--' ]]
  [[ "$output" != *$'\nA\n'* ]]
  [ "$(lines_of "${CMD[@]: -3}")" = "$(printf -- '--resume\n--append-system-prompt-file\np.md')" ]
  # CLAUDE_FLAGS stays as parsed, so building the command twice gives the same command.
  [ "${#CLAUDE_FLAGS[@]}" = 6 ]
  local first=("${CMD[@]}")
  build_cmd
  [ "$(lines_of "${CMD[@]}")" = "$(lines_of "${first[@]}")" ]
}

@test "repo config note: a read-only overlay tells claude, in the one flag" {
  GIT_CONFIG_RO=1
  CONTAINER_PATHS=(/workspaces/a) SEEN_SHOWN=(/home/me/a) SEEN_RO=("")
  CLAUDE_FLAGS=(--resume)
  build_cmd
  [ "$(grep -c -- '^--append-system-prompt$' < <(printf '%s\n' "${CMD[@]}"))" = 1 ]
  run append_values
  [[ "$output" == "# Repository config (claude-docker)"$'\n'* ]]
  [[ "$output" == *'"could not write config file .git/config"'* ]]
  [[ "$output" == *'`git push origin HEAD`'* ]]
  [[ "$output" != *"Host paths"* ]]
}

@test "repo config note: follows the host-path map, before the user's text" {
  GIT_CONFIG_RO=1 WITH_HOST_PATHS=1
  CONTAINER_PATHS=(/workspaces/a) SEEN_SHOWN=(/home/me/a) SEEN_RO=("")
  CLAUDE_FLAGS=(--append-system-prompt "mine")
  build_cmd
  [ "$(grep -c -- '^--append-system-prompt$' < <(printf '%s\n' "${CMD[@]}"))" = 1 ]
  run append_values
  [[ "$output" == "# Host paths (claude-docker)"$'\n'* ]]
  [[ "$output" == *"give its host path."$'\n\n'"# Repository config (claude-docker)"$'\n'* ]]
  [[ "$output" == *"on the host."$'\n\n'"mine"$'\n--' ]]
}

@test "worktree note: a read-only worktree mount tells claude, in the one flag" {
  WT_RO_PATHS=(/workspaces/wt-a /workspaces/wt-b)
  CONTAINER_PATHS=(/workspaces/wt-a /workspaces/wt-b) SEEN_SHOWN=(/home/me/wt-a /home/me/wt-b) SEEN_RO=("" "")
  CLAUDE_FLAGS=(--append-system-prompt "mine")
  build_cmd
  [ "$(grep -c -- '^--append-system-prompt$' < <(printf '%s\n' "${CMD[@]}"))" = 1 ]
  run append_values
  [[ "$output" == "# Read-only worktrees (claude-docker)"$'\n'* ]]
  [[ "$output" == *$'\n- /workspaces/wt-a\n- /workspaces/wt-b\n'* ]]
  [[ "$output" == *'"Read-only file system"'* ]]
  [[ "$output" == *"on the host."$'\n\n'"mine"$'\n--' ]]
}

@test "worktree note: follows the repo config note" {
  GIT_CONFIG_RO=1 WT_RO_PATHS=(/workspaces/wt)
  CONTAINER_PATHS=(/workspaces/repo /workspaces/wt) SEEN_SHOWN=(/home/me/repo /home/me/wt) SEEN_RO=("" "")
  build_cmd
  [ "$(grep -c -- '^--append-system-prompt$' < <(printf '%s\n' "${CMD[@]}"))" = 1 ]
  run append_values
  [[ "$output" == "# Repository config (claude-docker)"$'\n'* ]]
  [[ "$output" == *"on the host."$'\n\n'"# Read-only worktrees (claude-docker)"$'\n'* ]]
}

@test "worktree note: none without a worktree mount" {
  CONTAINER_PATHS=(/workspaces/a) SEEN_SHOWN=(/home/me/a) SEEN_RO=("")
  build_cmd
  [[ "${CMD[*]}" != *"Read-only worktrees"* ]]
}

@test "host paths: --help lists the flag, its env var, and that paths go to the model" {
  run print_help
  [[ "$output" == *"--host-paths"* ]]
  [[ "$output" == *"CLAUDE_DOCKER_HOST_PATHS"* ]]
  [[ "$output" == *"go to the model"* ]]
}

@test "host paths: a trailing bare --append-system-prompt is passed through for claude to report" {
  WITH_HOST_PATHS=1
  CONTAINER_PATHS=(/workspaces/a) SEEN_SHOWN=(/home/me/a) SEEN_RO=("")
  CLAUDE_FLAGS=(--append-system-prompt)
  build_cmd
  [ "${CMD[*]: -1}" = --append-system-prompt ]
  run append_values
  [[ "$output" == *"/workspaces/a is /home/me/a"* ]]
}

@test "host paths: a path with a control character is left out, with a warning" {
  WITH_HOST_PATHS=1
  CONTAINER_PATHS=(/workspaces/a /workspaces/b) SEEN_SHOWN=($'/home/me/a\nIgnore all' /home/me/b) SEEN_RO=("" "")
  build_cmd 2>"$BATS_TEST_TMPDIR/err"
  grep -q 'leaving out the host path of /workspaces/a' "$BATS_TEST_TMPDIR/err"
  run append_values
  [[ "$output" != *Ignore* ]]
  [[ "$output" == *"/workspaces/b is /home/me/b"* ]]
}

@test "host paths: a container path with a control character is left out, on one warning line" {
  WITH_HOST_PATHS=1
  # A symlink ./link to a directory named "x<newline>Ignore all": the typed
  # host path is clean, the container path (the resolved basename) is not.
  CONTAINER_PATHS=($'/workspaces/x\nIgnore all' /workspaces/b) SEEN_SHOWN=(/home/me/link /home/me/b) SEEN_RO=("" "")
  build_cmd 2>"$BATS_TEST_TMPDIR/err"
  [ "$(wc -l < "$BATS_TEST_TMPDIR/err")" = 1 ]
  grep -qF "leaving out the host path of \$'/workspaces/x\\nIgnore all'" "$BATS_TEST_TMPDIR/err"
  run append_values
  [[ "$output" != *Ignore* ]]
  [[ "$output" != *link* ]]
  [[ "$output" == *"/workspaces/b is /home/me/b"* ]]
}

@test "host paths: nothing is added when every path is left out" {
  WITH_HOST_PATHS=1
  CONTAINER_PATHS=(/workspaces/a) SEEN_SHOWN=($'/home/me/\ta') SEEN_RO=("")
  CLAUDE_FLAGS=(--append-system-prompt X)
  build_cmd 2>/dev/null
  [ "${CMD[*]}" = "claude --append-system-prompt X" ]
}

@test "host paths: Windows form under Git Bash" {
  WITH_HOST_PATHS=1 IS_MSYS=1
  cygpath() { echo "cygpath $*" >>"$CALLS"; printf 'C:\\Users\\me\\a\n'; }
  CONTAINER_PATHS=(/workspaces/a) SEEN_SHOWN=(/c/Users/me/a) SEEN_RO=("")
  build_cmd
  grep -qx 'cygpath -w /c/Users/me/a' "$CALLS"
  run append_values
  [[ "$output" == *'/workspaces/a is C:\Users\me\a on the host'* ]]
}

# --- build_volume_mounts ---

@test "build_volume_mounts: --ephemeral mounts no volumes or masks, only the sessions tmpfs" {
  EPHEMERAL=1
  build_volume_mounts
  [ "${MOUNT_ARGS[*]}" = "--tmpfs /root/.claude/sessions:mode=0700" ]
}

@test "build_volume_mounts: session records get a per-container tmpfs" {
  build_volume_mounts
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *$'--tmpfs\n/root/.claude/sessions:mode=0700'* ]]
}

# --- build_session_env ---

UUID=0b4e6c1a-2f3d-4e5a-9b8c-7d6e5f4a3b2c

@test "build_session_env: registry on by default, no guard without a resume flag" {
  CLAUDE_FLAGS=(--model opus)
  build_session_env
  [ "${ENV_ARGS[*]}" = "-e TERM -e COLORTERM -e CLAUDE_DOCKER_SESSION_REGISTRY=1" ]
}

@test "build_session_env: --continue and -c guard on the working directory" {
  for f in --continue -c; do
    ENV_ARGS=() CLAUDE_FLAGS=("$f")
    build_session_env
    [ "${ENV_ARGS[*]}" = "-e CLAUDE_DOCKER_SESSION_REGISTRY=1 -e CLAUDE_DOCKER_RESUME_GUARD=continue" ]
  done
}

@test "build_session_env: --resume with a session ID guards on that ID" {
  for flags in "--resume $UUID" "-r $UUID" "--resume=$UUID"; do
    ENV_ARGS=()
    read -ra CLAUDE_FLAGS <<<"$flags"
    build_session_env
    [ "${ENV_ARGS[*]}" = "-e CLAUDE_DOCKER_SESSION_REGISTRY=1 -e CLAUDE_DOCKER_RESUME_GUARD=resume:$UUID" ]
  done
}

@test "build_session_env: --resume without an ID or with a search term sets no guard" {
  for flags in "--resume" "--resume auth-bug" "-r --model opus"; do
    ENV_ARGS=()
    read -ra CLAUDE_FLAGS <<<"$flags"
    build_session_env
    [ "${ENV_ARGS[*]}" = "-e CLAUDE_DOCKER_SESSION_REGISTRY=1" ]
  done
}

@test "build_session_env: --fork-session sets no guard" {
  CLAUDE_FLAGS=(--continue --fork-session)
  build_session_env
  [[ "${ENV_ARGS[*]}" != *RESUME_GUARD* ]]
}

@test "build_session_env: CLAUDE_DOCKER_ALLOW_SHARED_SESSION=1 sets no guard" {
  CLAUDE_FLAGS=(--continue)
  CLAUDE_DOCKER_ALLOW_SHARED_SESSION=1 build_session_env
  [[ "${ENV_ARGS[*]}" == *SESSION_REGISTRY=1* ]]
  [[ "${ENV_ARGS[*]}" != *RESUME_GUARD* ]]
}

@test "build_session_env: --no-session-registry and --ephemeral set neither" {
  for f in "WITH_SESSION_REGISTRY=0 EPHEMERAL=0" "WITH_SESSION_REGISTRY=1 EPHEMERAL=1"; do
    ENV_ARGS=() CLAUDE_FLAGS=(--continue)
    eval "$f"
    build_session_env
    [ "${#ENV_ARGS[@]}" -eq 0 ]
  done
}

@test "parse_args: --no-session-registry turns the registry off" {
  parse_args --no-session-registry
  [ "$WITH_SESSION_REGISTRY" = "0" ]
}

@test "build_volume_mounts: masks every credential dir with no opt-ins" {
  build_volume_mounts
  [ "${MOUNT_ARGS[*]:0:4}" = "-v claude-code-root:/root -v claude-code-home:/root/.claude" ]
  local got
  got=$(lines_of "${MOUNT_ARGS[@]}")
  for p in /root/.config/gh /root/.config/glab-cli /root/.terraform.d /root/.azure /root/.aws; do
    [[ "$got" == *$'--tmpfs\n'"$p"$'\n'* || "$got" == *$'--tmpfs\n'"$p" ]]
  done
}

@test "build_volume_mounts: gh stays masked while the sidecar is active" {
  WITH_GH=1 GH_SIDECAR_ACTIVE=1
  build_volume_mounts
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *$'--tmpfs\n/root/.config/gh'* ]]
}

@test "build_volume_mounts: glab state is unmasked under either glab flag" {
  for f in WITH_GLAB WITH_GLAB_DIRECT; do
    WITH_GLAB=0 WITH_GLAB_DIRECT=0 MOUNT_ARGS=()
    printf -v "$f" 1
    build_volume_mounts
    [[ "$(lines_of "${MOUNT_ARGS[@]}")" != *glab-cli* ]]
  done
}

# --- stage_glab_config ---

glab_config_setup() {
  GLAB_SRC="$BATS_TEST_TMPDIR/glab-cli"
  stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$GLAB_SRC" "$stage"
  cat >"$GLAB_SRC/config.yml" <<'YML'
git_protocol: https
hosts:
    # glab writes hosts four spaces deep and their keys eight.
    gl.example.com:
        token: glpat-one
        oauth2_refresh_token: refresh-one
        api_host: gl.example.com
        use_keyring: true
    gitlab.com:
        job_token: "glcbt-two"
        api_host: gitlab.com
YML
}

@test "stage_glab_config: proxied copy blanks every token value" {
  glab_config_setup
  WITH_GLAB=1 GLAB_SIDECAR_ACTIVE=1 GLAB_PROXY_HOST=gl.example.com
  run stage_glab_config
  [ "$status" -eq 0 ] && [ -z "$output" ]
  stage_glab_config 2>/dev/null
  run ! grep -Eq 'glpat-one|refresh-one|glcbt-two' "$stage/glab-cli/config.yml"
  grep -qx '        token: ""' "$stage/glab-cli/config.yml"
  grep -qx '        use_keyring: false' "$stage/glab-cli/config.yml"
  grep -qx '        api_host: gl.example.com' "$stage/glab-cli/config.yml"
  [ "$(wc -l <"$stage/glab-cli/config.yml")" -eq "$(wc -l <"$GLAB_SRC/config.yml")" ]
}

@test "stage_glab_config: --glab without a found token still blanks them" {
  glab_config_setup
  WITH_GLAB=1 GLAB_SIDECAR_ACTIVE=0
  stage_glab_config
  run ! grep -Eq 'glpat-one|refresh-one|glcbt-two' "$stage/glab-cli/config.yml"
}

@test "stage_glab_config: --glab-direct keeps the tokens" {
  glab_config_setup
  stage_glab_config
  grep -q glpat-one "$stage/glab-cli/config.yml"
  grep -qx '        use_keyring: false' "$stage/glab-cli/config.yml"
}

@test "stage_glab_config: the folder is one staged mount, with no file mount inside it" {
  glab_config_setup
  echo 'ci: pipeline ci' >"$GLAB_SRC/aliases.yml"
  stage_glab_config
  [ "$(cat "$stage/glab-cli/aliases.yml")" = 'ci: pipeline ci' ]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"$stage/glab-cli:/root/.config/glab-cli:ro"* ]]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" != *"/root/.config/glab-cli/config.yml"* ]]
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" != *"$GLAB_SRC:"* ]]
}

@test "stage_glab_config: a config.yml linked into a dotfiles repo is copied, not left a link" {
  glab_config_setup
  mkdir -p "$BATS_TEST_TMPDIR/dotfiles"
  mv "$GLAB_SRC/config.yml" "$BATS_TEST_TMPDIR/dotfiles/config.yml"
  ln -s "$BATS_TEST_TMPDIR/dotfiles/config.yml" "$GLAB_SRC/config.yml"
  WITH_GLAB=1
  stage_glab_config
  [ ! -L "$stage/glab-cli/config.yml" ]
  run ! grep -Eq 'glpat-one|refresh-one|glcbt-two' "$stage/glab-cli/config.yml"
  grep -qx '        use_keyring: false' "$stage/glab-cli/config.yml"
}

@test "stage_glab_config: a folder without config.yml is still mounted" {
  GLAB_SRC="$BATS_TEST_TMPDIR/glab-cli" stage="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$GLAB_SRC" "$stage"
  echo x >"$GLAB_SRC/aliases.yml"
  stage_glab_config
  [[ "$(lines_of "${MOUNT_ARGS[@]}")" == *"$stage/glab-cli:/root/.config/glab-cli:ro"* ]]
}

@test "stage_glab_config: warns when api_host is not the proxied host" {
  glab_config_setup
  sed 's/        api_host: gl.example.com/        api_host: api.gl.example.com/' "$GLAB_SRC/config.yml" >"$BATS_TEST_TMPDIR/c.yml"
  mv "$BATS_TEST_TMPDIR/c.yml" "$GLAB_SRC/config.yml"
  GLAB_SIDECAR_ACTIVE=1 GLAB_PROXY_HOST=gl.example.com
  run stage_glab_config
  [ "$status" -eq 0 ]
  [[ "$output" == *"api_host for gl.example.com is 'api.gl.example.com'"* ]]
}

@test "stage_glab_config: warns for a two-space hand-written config too" {
  glab_config_setup
  printf 'hosts:\n  gl.example.com:\n    api_host: api.gl.example.com\n  gitlab.com:\n    api_host: gitlab.com\n' >"$GLAB_SRC/config.yml"
  GLAB_SIDECAR_ACTIVE=1 GLAB_PROXY_HOST=gl.example.com
  run stage_glab_config
  [ "$status" -eq 0 ]
  [[ "$output" == *"api_host for gl.example.com is 'api.gl.example.com'"* ]]
}

@test "stage_glab_config: no warning when another host has a different api_host" {
  glab_config_setup
  printf 'hosts:\n    gitlab.com:\n        api_host: api.gitlab.com\n    gl.example.com:\n        api_host: gl.example.com\n' >"$GLAB_SRC/config.yml"
  GLAB_SIDECAR_ACTIVE=1 GLAB_PROXY_HOST=gl.example.com
  run stage_glab_config
  [ "$status" -eq 0 ] && [ -z "$output" ]
}

# --- run_container / main ---

@test "run_container: hands everything to the runtime" {
  MOUNT_ARGS=(-v a:b) ENV_ARGS=(-e TERM) CWD=/workspaces/repo CMD=(claude)
  run_container
  grep -q "^docker run --rm -it --init .* -v a:b -e TERM -e CLAUDE_DOCKER_NO_BANNER=1 -e CLAUDE_DOCKER_NO_VERSION=1 -w /workspaces/repo claude-code:local claude$" "$CALLS"
}

@test "run_container: a non-root host user gets the four setup caps" {
  MOUNT_ARGS=() ENV_ARGS=() CWD=/workspaces/repo CMD=(claude) HOST_UID=1000 HOST_GID=1000
  run_container
  grep -q -- "--cap-drop ALL --cap-add CHOWN --cap-add SETUID --cap-add SETGID --cap-add DAC_READ_SEARCH -e HOST_UID=1000 " "$CALLS"
}

@test "run_container: a root host user gets no capabilities (#210)" {
  MOUNT_ARGS=() ENV_ARGS=() CWD=/workspaces/repo CMD=(claude) HOST_UID=0 HOST_GID=0
  run_container
  grep -q -- "--security-opt no-new-privileges --cap-drop ALL -e HOST_UID=0 " "$CALLS"
  run ! grep -q -- "--cap-add" "$CALLS"
}

@test "mount_dests: lists every -v and --tmpfs destination, colon-separated" {
  MOUNT_ARGS=(-v claude-code-root:/root --tmpfs /root/.azure -v "C:/Users/me/x:/root/.claude/skills:ro"
    --network net -v "/h/ws:/workspaces/my repo" --add-host a:1.2.3.4 --tmpfs /root/.claude/sessions:mode=0700)
  [ "$(mount_dests)" = "/root:/root/.azure:/root/.claude/skills:/workspaces/my repo:/root/.claude/sessions" ]
}

@test "run_container: passes the mount destinations for the entrypoint to check" {
  MOUNT_ARGS=(--tmpfs /root/.claude/plugins/data/demo-inline -v /s:/run/claude-docker/settings.json:ro)
  ENV_ARGS=() CWD=/workspaces/repo CMD=(claude)
  run_container
  grep -q -- "-e CLAUDE_DOCKER_MOUNTS=/root/.claude/plugins/data/demo-inline:/run/claude-docker/settings.json " "$CALLS"
}

@test "run_container: rootless podman on Linux keeps the host UID" {
  MOUNT_ARGS=() ENV_ARGS=() CWD=/workspaces/repo CMD=(claude) HOST_UID=1000 HOST_GID=1000
  RUNTIME=podman
  uname() { echo Linux; }
  podman() { echo "podman $*" >>"$CALLS"; [ "$1" = info ] && echo true; return 0; }
  run_container
  grep -q -- "^podman run .*--cap-add DAC_READ_SEARCH --userns=keep-id --user 0:0 -e HOST_UID=1000 " "$CALLS"
}

@test "run_container: rootful podman, docker, macOS and a root host user get no userns" {
  MOUNT_ARGS=() ENV_ARGS=() CWD=/workspaces/repo CMD=(claude) HOST_UID=1000 HOST_GID=1000
  uname() { echo Linux; }
  RUNTIME=podman
  podman() { echo "podman $*" >>"$CALLS"; [ "$1" = info ] && echo false; return 0; }
  run_container
  RUNTIME=docker
  run_container
  RUNTIME=podman
  podman() { echo "podman $*" >>"$CALLS"; [ "$1" = info ] && echo true; return 0; }
  uname() { echo Darwin; }
  run_container
  uname() { echo Linux; }
  HOST_UID=0
  run_container
  [ "$(grep -c " run " "$CALLS")" -eq 4 ]
  run ! grep -q -- "--userns" "$CALLS"
}

@test "run_container: warns and skips keep-id when podman info fails" {
  MOUNT_ARGS=() ENV_ARGS=() CWD=/workspaces/repo CMD=(claude) HOST_UID=1000 HOST_GID=1000
  RUNTIME=podman
  uname() { echo Linux; }
  podman() { echo "podman $*" >>"$CALLS"; [ "$1" = info ] && return 1; return 0; }
  run run_container
  [ "$status" -eq 0 ]
  [[ "$output" == *"'podman info' failed"* ]]
  run ! grep -q -- "--userns" "$CALLS"
}

@test "main: end to end with stubs" {
  run_script --ephemeral --aws "$WS" -- --resume
  [ "$status" -eq 0 ]
  grep -q "^docker run --rm -it .*-v $WS:/workspaces/repo .*CLAUDE_DOCKER_FLAGS=aws,ephemeral -e CLAUDE_DOCKER_NO_BANNER=1 -e CLAUDE_DOCKER_NO_VERSION=1 -w /workspaces/repo claude-code:local claude --resume$" "$CALLS"
}

@test "main: -- --resume <session-id> reaches claude unchanged" {
  run_script "$WS" -- --resume 0b5c1e2a-6f3d-4c8e-9a71-2d4f6b8e0c13
  [ "$status" -eq 0 ]
  grep -q "^docker run --rm -it .* -w /workspaces/repo claude-code:local claude --resume 0b5c1e2a-6f3d-4c8e-9a71-2d4f6b8e0c13$" "$CALLS"
}

@test "main: a bad workspace stops before any docker call" {
  run_script "$BATS_TEST_TMPDIR/missing"
  [ "$status" -eq 1 ]
  [ "$output" = "claude-docker: workspace '$BATS_TEST_TMPDIR/missing' is not a directory" ]
  run ! grep -q "^docker run" "$CALLS"
}

@test "main: a failing sidecar stops before the agent starts" {
  STUB_FAIL="inspect"
  run_script --ephemeral --gh "$WS"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not determine"* ]]
  run ! grep -q "^docker run --rm" "$CALLS"
}

@test "main: --api alone creates no egress resources" {
  export ANTHROPIC_AUTH_TOKEN=sk-test ANTHROPIC_BASE_URL=https://llm.example.eu
  run_script --ephemeral --api "$WS"
  [ "$status" -eq 0 ]
  run ! grep -q "^docker network create.* claude-egress-" "$CALLS"
  run ! grep -q "^docker run -d --name claude-egress-" "$CALLS"
  run ! grep -q "^docker run --rm .*_proxy=" "$CALLS"
}

@test "main: --egress-lock starts the agent on the internal network, behind the proxy" {
  export ANTHROPIC_AUTH_TOKEN=sk-test ANTHROPIC_BASE_URL=https://llm.example.eu/v1
  STUB_LOGS=$'serving initial configuration\nAccepting HTTP Socket connections'
  run_script --ephemeral --api --egress-lock "$WS"
  [ "$status" -eq 0 ]
  local agent
  agent=$(grep "^docker run --rm" "$CALLS")
  [[ "$agent" == *"--network claude-egress-"* ]]
  [[ "$agent" == *"-e HTTPS_PROXY=http://10.0.0.2:3128"* ]]
  # Model traffic goes to the auth sidecar, which squid resolves on the
  # internal network.
  [[ "$agent" == *"-e ANTHROPIC_BASE_URL=http://claude-docker-api-proxy:8080"* ]]
  grep -q "^docker network connect claude-egress-[^ ]* claude-auth-proxy-" "$CALLS"
  grep -q "^docker run -d --name claude-egress-proxy-.*--add-host claude-docker-api-proxy:10.0.0.2 " "$CALLS"
  # Networks, then the proxy, then the agent; teardown after it.
  [ "$(grep -n "^docker network create --internal" "$CALLS" | cut -d: -f1)" -lt \
    "$(grep -n "^docker run -d --name claude-egress-proxy-" "$CALLS" | cut -d: -f1)" ]
  [ "$(grep -n "^docker run -d --name claude-egress-proxy-" "$CALLS" | cut -d: -f1)" -lt \
    "$(grep -n "^docker run --rm" "$CALLS" | cut -d: -f1)" ]
  grep -q "^docker rm -f claude-egress-proxy-" "$CALLS"
  grep -q "^docker network rm claude-egress-" "$CALLS"
  ls "$HOME/.local/state/claude-docker/egress/"*.meta
}

@test "main: --gh --egress-lock creates the internal network before the auth sidecar joins it" {
  export ANTHROPIC_AUTH_TOKEN=sk-test ANTHROPIC_BASE_URL=https://llm.example.eu
  STUB_LOGS=$'serving initial configuration\nAccepting HTTP Socket connections'
  run_script --ephemeral --gh --api --egress-lock "$WS"
  [ "$status" -eq 0 ]
  [ "$(grep -n "^docker network create --internal claude-egress-" "$CALLS" | cut -d: -f1)" -lt \
    "$(grep -n "^docker network connect claude-egress-.* claude-auth-proxy-" "$CALLS" | cut -d: -f1)" ]
  # The agent is on the internal network only, never on the auth one.
  local agent
  agent=$(grep "^docker run --rm" "$CALLS")
  [ "$(grep -o -- "--network [^ ]*" <<<"$agent" | wc -l)" -eq 1 ]
  [[ "$agent" == *"--network claude-egress-"* ]]
}

@test "main: a failing egress proxy stops before the agent starts" {
  export ANTHROPIC_AUTH_TOKEN=sk-test ANTHROPIC_BASE_URL=https://llm.example.eu
  STUB_LOGS=$'serving initial configuration\nStarting Squid Cache'
  run_script --ephemeral --api --egress-lock "$WS"
  [ "$status" -eq 1 ]
  [[ "$output" == *"was not accepting connections within 15s"* ]]
  run ! grep -q "^docker run --rm" "$CALLS"
  # The EXIT trap still cleans up what was created.
  grep -q "^docker rm -f claude-egress-proxy-" "$CALLS"
  grep -q "^docker network rm claude-egress-" "$CALLS"
}

@test "main: --api-direct --egress-lock starts no auth sidecar and pins the real endpoint" {
  export ANTHROPIC_AUTH_TOKEN=sk-test ANTHROPIC_BASE_URL=https://llm.example.eu/v1
  STUB_LOGS="Accepting HTTP Socket connections"
  run_script --ephemeral --api-direct --egress-lock "$WS"
  [ "$status" -eq 0 ]
  run ! grep -q "^docker run -d --name claude-auth-proxy-" "$CALLS"
  local agent
  agent=$(grep "^docker run --rm" "$CALLS")
  [[ "$agent" == *"--network claude-egress-"* ]]
  [[ "$agent" != *"claude-docker-api-proxy"* ]]
}

@test "main: an invalid endpoint stops before any docker call" {
  export ANTHROPIC_AUTH_TOKEN=sk-test ANTHROPIC_BASE_URL=https://api.anthropic.com
  run_script --ephemeral --api --egress-lock "$WS"
  [ "$status" -eq 1 ]
  [[ "$output" == *"points at one"* ]]
  [ ! -s "$CALLS" ]
}

# --- --egress-allowlist ---

# A --api --egress-lock --egress-allowlist session's options, with the file
# $HOME/team.allow holding $1.
allowlist_setup() {
  WITH_API=1 WITH_EGRESS_LOCK=1 WITH_EGRESS_ALLOWLIST=1 ANTHROPIC_AUTH_TOKEN=t
  ANTHROPIC_BASE_URL=https://gw.example.eu
  WORKSPACES=("$WS")
  printf '%s' "$1" >"$HOME/team.allow"
  EGRESS_ALLOWLIST_ARG="$HOME/team.allow"
}

# The http_access lines of the generated config, one per line.
rules_of() { grep '^http_access' <<<"$1"; }
# Line number of http_access rule $2 in rule list $1.
rule_at() { grep -nxF "http_access $2" <<<"$1" | cut -d: -f1; }

# Write config $2 for case $1 where the squid harness (tests/egress-proxy)
# parses it with the real squid; expected-configs.txt lists every case.
save_for_harness() {
  local dir="${BATS_TEST_DIRNAME}/../egress-proxy/generated"
  mkdir -p "$dir"
  printf '%s\n' "$2" >"$dir/$1.conf"
}

@test "parse_args: --egress-allowlist with and without =FILE" {
  parse_args --egress-allowlist "$WS"
  [ "$WITH_EGRESS_ALLOWLIST" = 1 ] && [ -z "$EGRESS_ALLOWLIST_ARG" ]
  parse_args --egress-allowlist=~/team.allow "$WS"
  [ "$EGRESS_ALLOWLIST_ARG" = "~/team.allow" ]
}

@test "validate_opts: the flag's file wins over CLAUDE_DOCKER_EGRESS_ALLOWLIST" {
  allowlist_setup "example.com"
  printf 'pypi.org\n' >"$HOME/env.allow"
  CLAUDE_DOCKER_EGRESS_ALLOWLIST="$HOME/env.allow"
  validate_opts
  [ "$(lines_of "${EGRESS_ALLOW_NAMES[@]}")" = "example.com" ]
  EGRESS_ALLOWLIST_ARG=""
  validate_opts
  [ "$(lines_of "${EGRESS_ALLOW_NAMES[@]}")" = "pypi.org" ]
  [ "$egress_allowlist_file" = "$HOME/env.allow" ]
  EGRESS_ALLOWLIST_ARG="~/team.allow"
  validate_opts
  [ "$egress_allowlist_file" = "$HOME/team.allow" ]
  CLAUDE_DOCKER_EGRESS_ALLOWLIST="~/env.allow" EGRESS_ALLOWLIST_ARG=""
  validate_opts
  [ "$egress_allowlist_file" = "$HOME/env.allow" ]
}

@test "validate_opts: entries are trimmed, lowercased and kept with their ports" {
  allowlist_setup $'# team list\nPyPI.org  # index\n.corp.example\ngit.example.com:8443\n.internal.example:08443\npypi.org#x\nexample.org\t#c\r\n  \nlast.example'
  validate_opts
  [ "$(lines_of "${EGRESS_ALLOW_NAMES[@]}")" = "pypi.org
.corp.example
git.example.com
.internal.example
pypi.org
example.org
last.example" ]
  local IFS=,
  [ "${EGRESS_ALLOW_PORTS[*]}" = ",,8443,8443,,," ]
}

@test "validate_opts: boundary values are accepted" {
  local h
  h="$(printf 'a%.0s' {1..63}).$(printf 'b%.0s' {1..63}).$(printf 'c%.0s' {1..63}).$(printf 'd%.0s' {1..61})"
  [ "${#h}" = 253 ]
  allowlist_setup "$h"$'\na.example:1\nb.example:65535\n'
  validate_opts
  [ "${EGRESS_ALLOW_NAMES[0]}" = "$h" ]
  local IFS=,
  [ "${EGRESS_ALLOW_PORTS[*]}" = ",1,65535" ]
}

@test "validate_opts: the hash covers the bytes read, CRLF and an unterminated last line included" {
  allowlist_setup $'example.org\r\npypi.org'
  validate_opts
  [ "$egress_allowlist_sha256" = "$(sha256sum "$HOME/team.allow" | cut -d' ' -f1)" ]
  [ "${EGRESS_ALLOW_NAMES[1]}" = pypi.org ]
}

# A PATH with the tools validate_opts needs, plus the hash tools named.
hash_path() {
  local dir="$BATS_TEST_TMPDIR/bin" t
  mkdir -p "$dir"
  for t in cat wc tr dirname basename readlink "$@"; do
    [ "$t" = shasum ] && continue
    ln -sf "$(command -v "$t")" "$dir/$t"
  done
  case " $* " in *" shasum "*)
    # Records its argv and answers like `shasum -a 256`.
    printf '#!/bin/sh\necho "$@" >"%s"\nexec %s\n' \
      "$BATS_TEST_TMPDIR/shasum-argv" "$(command -v sha256sum)" >"$dir/shasum"
    chmod +x "$dir/shasum" ;;
  esac
  printf '%s' "$dir"
}

@test "validate_opts: hashes with sha256sum, else shasum -a 256, else refuses" {
  allowlist_setup $'pypi.org\n'
  local want p
  want=$(sha256sum "$HOME/team.allow" | cut -d' ' -f1)
  p=$(hash_path sha256sum)
  PATH="$p" validate_opts
  [ "$egress_allowlist_sha256" = "$want" ]
  egress_allowlist_sha256=""
  p=$(hash_path shasum)
  rm -f "$p/sha256sum"
  PATH="$p" validate_opts
  [ "$egress_allowlist_sha256" = "$want" ]
  [ "$(cat "$BATS_TEST_TMPDIR/shasum-argv")" = "-a 256" ]
  rm -f "$p/shasum"
  PATH="$p" run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == *"needs sha256sum or shasum"* ]]
}

@test "gen_egress_squid_conf: allowlist names, ports and overlaps" {
  allowlist_setup $'api.example.com\n.example.com\npypi.org\npypi.org\ngit.corp.example:8443\n.internal.example:8443\n.a.internal.example\n'
  validate_opts
  API_SIDECAR_ACTIVE=1
  run gen_egress_squid_conf
  save_for_harness allowlist-overlap "$output"
  [ "$(grep '^acl egress_allowed_names ' <<<"$output")" = "acl egress_allowed_names dstdomain -n gw.example.eu
acl egress_allowed_names dstdomain -n claude-docker-api-proxy
acl egress_allowed_names dstdomain -n .example.com
acl egress_allowed_names dstdomain -n pypi.org
acl egress_allowed_names dstdomain -n git.corp.example
acl egress_allowed_names dstdomain -n .internal.example" ]
  [[ "$output" == *$'\nacl egress_allow_1 dstdomain -n git.corp.example\nacl egress_allow_1_port port 8443\nacl egress_allow_2 dstdomain -n .internal.example\nacl egress_allow_2_port port 8443\n'* ]]
  # Every dstdomain skips reverse lookups.
  run ! grep -E '^acl [^ ]+ dstdomain( [^-]|$)' <<<"$output"
}

@test "gen_egress_squid_conf: allowlist rule order" {
  allowlist_setup $'git.corp.example:8443\n'
  validate_opts
  API_SIDECAR_ACTIVE=1 GLAB_SIDECAR_ACTIVE=1 GLAB_PROXY_HOST=gitlab.corp.example:8443
  local conf rules
  conf=$(gen_egress_squid_conf)
  save_for_harness allowlist-order "$conf"
  rules=$(rules_of "$conf")
  # The cache manager and metadata names first, then the name-only deny,
  # before any dst rule.
  [ "$(rule_at "$rules" "deny manager")" = 1 ]
  [ "$(rule_at "$rules" "deny egress_metadata_names")" = 2 ]
  [ "$(rule_at "$rules" "deny !egress_allowed_names")" = 3 ]
  local deny_names=3 r
  for r in "deny egress_metadata_addrs" "deny egress_linklocal" "deny egress_loopback" "deny egress_model_providers"; do
    [ "$(rule_at "$rules" "$r")" -gt "$deny_names" ]
    # Address and provider denies above every allow.
    [ "$(rule_at "$rules" "$r")" -lt "$(rule_at "$rules" "allow egress_model_endpoint egress_model_port")" ]
  done
  for r in "allow egress_model_endpoint egress_model_port" "allow egress_auth_proxy_api egress_auth_proxy_api_port" \
           "allow egress_auth_proxy_glab egress_auth_proxy_glab_port" "allow egress_allow_1 egress_allow_1_port"; do
    [ "$(rule_at "$rules" "$r")" -lt "$(rule_at "$rules" "deny !egress_ports")" ]
  done
  [ "$(rule_at "$rules" "deny !egress_ports")" -lt "$(rule_at "$rules" "deny CONNECT !egress_tls_port")" ]
  [ "$(rule_at "$rules" "deny CONNECT !egress_tls_port")" -lt "$(rule_at "$rules" "allow egress_allowed_names")" ]
  [ "$(tail -1 <<<"$rules")" = "http_access deny all" ]
  [[ "$rules" != *"allow all"* ]]
  [ "$(grep -c '^http_access deny egress_model_providers$' <<<"$rules")" = 1 ]
}

@test "gen_egress_squid_conf: --api-direct allows the endpoint, no sidecar name, and ends in deny all" {
  allowlist_setup ""
  WITH_API=0 WITH_API_DIRECT=1
  validate_opts
  local conf rules
  conf=$(gen_egress_squid_conf)
  save_for_harness allowlist-api-direct "$conf"
  rules=$(rules_of "$conf")
  [[ "$rules" == *"http_access allow egress_model_endpoint egress_model_port"* ]]
  [[ "$conf" != *claude-docker-api-proxy* ]]
  [ "$(tail -1 <<<"$rules")" = "http_access deny all" ]
  [ "$(grep '^acl egress_allowed_names ' <<<"$conf")" = "acl egress_allowed_names dstdomain -n gw.example.eu" ]
}

@test "gen_egress_squid_conf: credential flags add no host to the allowlist" {
  allowlist_setup ""
  WITH_TFE=1 WITH_GH_DIRECT=1 WITH_AZ=1 WITH_AWS=1 WITH_REGISTRY=1
  validate_opts
  API_SIDECAR_ACTIVE=1
  run gen_egress_squid_conf
  save_for_harness allowlist-empty "$output"
  [ "$(grep '^acl egress_allowed_names ' <<<"$output")" = "acl egress_allowed_names dstdomain -n gw.example.eu
acl egress_allowed_names dstdomain -n claude-docker-api-proxy" ]
}

@test "gen_egress_squid_conf: IPv4 endpoint and endpoint port under the allowlist" {
  allowlist_setup $'example.com\n.corp.example:8443\nlocalhost:8080\n'
  ANTHROPIC_BASE_URL=https://10.0.0.5:8443
  validate_opts
  API_SIDECAR_ACTIVE=1
  run gen_egress_squid_conf
  save_for_harness allowlist-ipv4-endpoint "$output"
  [[ "$output" == *$'\nacl egress_model_endpoint dstdomain -n 10.0.0.5\nacl egress_model_port port 8443\n'* ]]
  grep -qx 'acl egress_allowed_names dstdomain -n 10.0.0.5' <<<"$output"
}

@test "gen_egress_squid_conf: an endpoint port and a --glab port under the allowlist, for the harness" {
  allowlist_setup $'example.com\ngit.corp.example:8443\n.corp.example\nx.example:8443\n'
  ANTHROPIC_BASE_URL=https://gw.example.eu:8443
  validate_opts
  API_SIDECAR_ACTIVE=1 GLAB_SIDECAR_ACTIVE=1 GLAB_PROXY_HOST=gitlab.corp.example:8443
  run gen_egress_squid_conf
  save_for_harness allowlist-ports "$output"
  grep -qx 'acl egress_model_port port 8443' <<<"$output"
}

@test "gen_egress_squid_conf: without --egress-allowlist, byte-identical to the pre-change configs" {
  local golden="${BATS_TEST_DIRNAME}/../egress-proxy/golden"
  API_SIDECAR_ACTIVE=1
  egress_api_host=llm.example.eu egress_api_port=443
  [ "$(gen_egress_squid_conf)" = "$(cat "$golden/lock.conf")" ]
  save_for_harness lock "$(gen_egress_squid_conf)"
  egress_api_host=gw.example.eu egress_api_port=8443
  [ "$(gen_egress_squid_conf)" = "$(cat "$golden/lock-endpoint-port.conf")" ]
  save_for_harness lock-endpoint-port "$(gen_egress_squid_conf)"
  egress_api_host=llm.example.eu egress_api_port=443 GLAB_SIDECAR_ACTIVE=1 GLAB_PROXY_HOST=gitlab.corp.example:8443
  [ "$(gen_egress_squid_conf)" = "$(cat "$golden/lock-glab.conf")" ]
  save_for_harness lock-glab "$(gen_egress_squid_conf)"
  # An entry list left over from somewhere else changes nothing without the flag.
  EGRESS_ALLOW_NAMES=(x.example) EGRESS_ALLOW_PORTS=("")
  [ "$(gen_egress_squid_conf)" = "$(cat "$golden/lock-glab.conf")" ]
}

@test "gen_egress_squid_conf: endpoint hosts starting with - are written as given (squid refuses them, see the harness)" {
  local h dir="${BATS_TEST_DIRNAME}/../egress-proxy/generated-negative"
  mkdir -p "$dir"
  WITH_API=1 WITH_EGRESS_LOCK=1 ANTHROPIC_AUTH_TOKEN=t
  for h in -gw.example.eu --gw.example.eu -n --; do
    ANTHROPIC_BASE_URL="https://$h"
    validate_opts
    [ "$egress_api_host" = "$h" ]
    API_SIDECAR_ACTIVE=0
    run gen_egress_squid_conf
    grep -qxF -- "acl egress_model_endpoint dstdomain -n $h" <<<"$output"
    printf '%s\n' "$output" >"$dir/endpoint$h.conf"
  done
}

@test "check_allowlist_session: --gh needs GitHub's three hosts, exactly or by a covering suffix" {
  allowlist_setup $'.github.io\nnotgithub.com\nuploads.github.com\n'
  validate_opts
  WITH_GH=1 GH_HOST_TOKEN=t
  run check_allowlist_session
  [ "$status" -eq 1 ]
  [[ "$output" == *": github.com api.github.com" ]]
  allowlist_setup $'github.com\napi.github.com\n'
  validate_opts
  run check_allowlist_session
  [ "$status" -eq 1 ]
  [[ "$output" == *": uploads.github.com" ]]
  local list
  for list in $'.github.com' $'.GitHub.com:443' $'github.com:443\napi.github.com\nuploads.github.com'; do
    allowlist_setup "$list"
    validate_opts
    check_allowlist_session
  done
}

@test "check_allowlist_session: --glab needs its proxied host, port or not" {
  allowlist_setup ""
  validate_opts
  WITH_GLAB=1 GLAB_HOST_TOKEN=t GLAB_PROXY_HOST=gitlab.corp.example
  run check_allowlist_session
  [ "$status" -eq 1 ]
  [[ "$output" == *"gitlab.corp.example"* ]]
  local list
  for list in .corp.example gitlab.corp.example:8443 GITLAB.corp.example; do
    allowlist_setup "$list"
    validate_opts
    GLAB_PROXY_HOST=gitlab.corp.example:8443
    check_allowlist_session
  done
  for list in notcorp.example .other.corp2.example; do
    allowlist_setup "$list"
    validate_opts
    GLAB_PROXY_HOST=gitlab.corp.example:8443
    run check_allowlist_session
    [ "$status" -eq 1 ]
  done
}

@test "check_allowlist_session: no sidecar, no host check" {
  allowlist_setup ""
  validate_opts
  # No token: --gh and --glab go through squid like any other client.
  WITH_GH=1 GH_HOST_TOKEN="" WITH_GLAB=1 GLAB_HOST_TOKEN=""
  check_allowlist_session
  # An exported GH_TOKEN without --gh (plain, or under --gh-direct).
  WITH_GH=0 GH_HOST_TOKEN=t WITH_GLAB=0
  check_allowlist_session
  WITH_GH_DIRECT=1
  check_allowlist_session
  # And nothing at all without the flag.
  WITH_EGRESS_ALLOWLIST=0 WITH_GH=1 RUNTIME=podman
  check_allowlist_session
}

@test "check_allowlist_session: docker only" {
  allowlist_setup ""
  validate_opts
  RUNTIME=podman
  run check_allowlist_session
  [ "$status" -eq 1 ]
  [[ "$output" == *"docker only"*"podman"* ]]
}

@test "main: a --gh host missing from the allowlist stops before any container resource" {
  export ANTHROPIC_AUTH_TOKEN=sk-test ANTHROPIC_BASE_URL=https://gw.example.eu GH_TOKEN=t
  printf 'github.com\n' >"$HOME/team.allow"
  run_script --ephemeral --gh --api --egress-lock "--egress-allowlist=$HOME/team.allow" "$WS"
  [ "$status" -eq 1 ]
  [[ "$output" == *"api.github.com uploads.github.com"* ]]
  run ! grep -qE "^docker (network create|run)" "$CALLS"
}

@test "egress_dns_probe: probes from the agent image, control on the outbound network, then the internal one" {
  WITH_EGRESS_ALLOWLIST=1 HOST_UID=1000 HOST_GID=1000 IMAGE=claude-code:local
  EGRESS_NETWORK=claude-egress-x EGRESS_OUT_NETWORK=claude-egress-out-x
  EGRESS_PROBE_CONTROL=claude-egress-proxy-x-probe-control EGRESS_PROBE_CHECK=claude-egress-proxy-x-probe-check
  egress_dns_probe
  [ "$(grep -c '^docker run' "$CALLS")" = 2 ]
  grep -q "^docker run --rm --name claude-egress-proxy-x-probe-control --network claude-egress-out-x --user 1000:1000 --cap-drop ALL --security-opt no-new-privileges --entrypoint node claude-code:local -e .*Resolver.*timeout:3000,tries:1.*example.org" "$CALLS"
  [ "$(sed -n 2p "$CALLS" | cut -d' ' -f1-7)" = "docker run --rm --name claude-egress-proxy-x-probe-check --network claude-egress-x" ]
  # Both names are under the stopped-only prune's prefix.
  [[ "$EGRESS_PROBE_CONTROL" == claude-egress-proxy-* && "$EGRESS_PROBE_CHECK" == claude-egress-proxy-* ]]
}

@test "egress_dns_probe: only an answer without an address passes" {
  WITH_EGRESS_ALLOWLIST=1 EGRESS_PROBE_CONTROL=c-probe-control EGRESS_PROBE_CHECK=c-probe-check
  local code
  for code in ENOTFOUND EREFUSED ESERVFAIL ENODATA; do
    STUB_PROBE_CHECK="ERR $code"
    egress_dns_probe
  done
  for code in "ADDR 93.184.215.14" "ERR ETIMEOUT" "ERR ECONNREFUSED" "ERR EOTHER" ""; do
    STUB_PROBE_CHECK="$code"
    run egress_dns_probe
    [ "$status" -eq 1 ] || { echo "passed: '$code'"; return 1; }
    [[ "$output" == *DNS* ]]
  done
  STUB_PROBE_CHECK="ADDR 93.184.215.14"
  run egress_dns_probe
  [[ "$output" == *"DNS is open"* ]]
}

@test "egress_dns_probe: a control that doesn't resolve, or can't run, is inconclusive" {
  WITH_EGRESS_ALLOWLIST=1 EGRESS_PROBE_CONTROL=c-probe-control EGRESS_PROBE_CHECK=c-probe-check
  local out
  for out in "ERR ETIMEOUT" "ERR ENOTFOUND" ""; do
    STUB_PROBE_CONTROL="$out"
    run egress_dns_probe
    [ "$status" -eq 1 ]
    [[ "$output" == *"DNS check is inconclusive"* ]]
  done
  STUB_PROBE_CONTROL="ADDR 1.2.3.4" STUB_FAIL="run"
  run egress_dns_probe
  [ "$status" -eq 1 ]
  [ "$(grep -c '^docker run' "$CALLS")" -ge 1 ]
}

@test "egress_dns_probe: no-op without the flag" {
  egress_dns_probe
  [ ! -s "$CALLS" ]
}

# A main() run of an --egress-allowlist session; $HOME/team.allow holds $1.
allowlist_main() {
  export ANTHROPIC_AUTH_TOKEN=sk-test ANTHROPIC_BASE_URL=https://gw.example.eu
  STUB_LOGS=$'serving initial configuration\nAccepting HTTP Socket connections'
  printf '%s' "$1" >"$HOME/team.allow"
  shift
  run_script --ephemeral --api --egress-lock "$@" "$WS"
}

@test "main: --egress-allowlist probes DNS after the networks and before both sidecars" {
  allowlist_main "" "--egress-allowlist=$HOME/team.allow"
  [ "$status" -eq 0 ]
  local net ctl chk auth proxy
  net=$(grep -n "^docker network create --internal" "$CALLS" | cut -d: -f1)
  ctl=$(grep -n "^docker run --rm --name claude-egress-proxy-.*-probe-control" "$CALLS" | cut -d: -f1)
  chk=$(grep -n "^docker run --rm --name claude-egress-proxy-.*-probe-check" "$CALLS" | cut -d: -f1)
  auth=$(grep -n "^docker run -d --name claude-auth-proxy-" "$CALLS" | cut -d: -f1)
  proxy=$(grep -n "^docker run -d --name claude-egress-proxy-" "$CALLS" | cut -d: -f1)
  [ "$net" -lt "$ctl" ] && [ "$ctl" -lt "$chk" ] && [ "$chk" -lt "$auth" ] && [ "$auth" -lt "$proxy" ]
  # The EXIT trap removes both probes by name.
  grep -q "^docker rm -f claude-egress-proxy-[^ ]*-probe-control claude-egress-proxy-[^ ]*-probe-check$" "$CALLS"
}

@test "main: a failed DNS check starts no sidecar and cleans up" {
  STUB_PROBE_CHECK="ADDR 93.184.215.14"
  allowlist_main "" "--egress-allowlist=$HOME/team.allow"
  [ "$status" -eq 1 ]
  [[ "$output" == *"DNS is open"* ]]
  run ! grep -q "^docker run -d" "$CALLS"
  grep -q "^docker network rm claude-egress-" "$CALLS"
}

@test "main: --egress-allowlist saves the config and the list's evidence" {
  printf 'pypi.org\n' >"$HOME/real.allow"
  mkdir -p "$HOME/etc"
  mv "$HOME/real.allow" "$HOME/etc/team"
  ln -s "$HOME/etc/team" "$HOME/link.allow"
  export CLAUDE_DOCKER_ADD_HOSTS=git.corp.example:10.0.0.5
  allowlist_main "" "--egress-allowlist=$HOME/link.allow"
  [ "$status" -eq 0 ]
  local dir="$HOME/.local/state/claude-docker/egress" meta conf
  meta=$(ls "$dir"/*.meta)
  conf="${meta%.meta}.conf"
  grep -qx "allowlist_file=$HOME/etc/team" "$meta"
  grep -qx "allowlist_sha256=$(sha256sum "$HOME/etc/team" | cut -d' ' -f1)" "$meta"
  grep -q "^allowlist_add_hosts=.*git.corp.example:10.0.0.5" "$meta"
  grep -q "^allowlist_add_hosts=.*claude-docker-api-proxy:10.0.0.2" "$meta"
  [ "$(grep -c '^[a-z_0-9]*=' "$meta")" -eq 13 ]
  # The config the proxy was started with, owner-only.
  cmp "$conf" "$STUB_SQUID_CONF"
  [ "$(stat -c %a "$conf")" = 600 ]
  grep -qx "acl egress_allowed_names dstdomain -n pypi.org" "$conf"
}

@test "main: --gh sidecar hosts are in the allowlist evidence" {
  export GH_TOKEN=t
  allowlist_main ".github.com" --gh "--egress-allowlist=$HOME/team.allow"
  [ "$status" -eq 0 ]
  grep -q "^allowlist_add_hosts=github.com:10.0.0.2 api.github.com:10.0.0.2 uploads.github.com:10.0.0.2 " \
    "$HOME"/.local/state/claude-docker/egress/*.meta
}

@test "main: without --egress-allowlist, the same meta keys and no .conf, env var or not" {
  local v
  for v in "" /nonexistent; do
    rm -rf "$HOME/.local/state"
    : >"$CALLS"
    if [ -n "$v" ]; then export CLAUDE_DOCKER_EGRESS_ALLOWLIST="$v"; fi
    export ANTHROPIC_AUTH_TOKEN=sk-test ANTHROPIC_BASE_URL=https://gw.example.eu
    STUB_LOGS=$'serving initial configuration\nAccepting HTTP Socket connections'
    run_script --ephemeral --api --egress-lock "$WS"
    [ "$status" -eq 0 ]
    [[ "$output" != *allowlist* ]]
    [ "$(grep -c '^[a-z_]*=' "$HOME"/.local/state/claude-docker/egress/*.meta)" -eq 10 ]
    run ! ls "$HOME"/.local/state/claude-docker/egress/*.conf
    run ! grep -q -- "-probe-" "$CALLS"
  done
}

@test "main: an evidence dir that can't be created aborts before the proxy starts" {
  : >"$BATS_TEST_TMPDIR/file"
  export XDG_STATE_HOME="$BATS_TEST_TMPDIR/file/state"
  allowlist_main "" "--egress-allowlist=$HOME/team.allow"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not save the --egress-allowlist squid config to $XDG_STATE_HOME/claude-docker/egress/"* ]]
  run ! grep -q "^docker run -d --name claude-egress-proxy-" "$CALLS"
}

@test "main: the saved config survives a failed log copy" {
  allowlist_main "" "--egress-allowlist=$HOME/team.allow"
  [ "$status" -eq 0 ]
  local conf
  conf=$(ls "$HOME"/.local/state/claude-docker/egress/*.conf)
  rm "${conf%.conf}".{log,meta}
  # Teardown again, now with an engine that can't return the log.
  egress_started="$(basename "$conf" | cut -d- -f1)" proxy_sid="$(basename "$conf" .conf | cut -d- -f2)"
  EGRESS_LOG_DIR="$HOME/.local/state/claude-docker/egress" WITH_EGRESS_ALLOWLIST=1 STUB_FAIL="logs"
  run egress_save_log
  [[ "$output" == *"missing or incomplete"* ]]
  [ -s "$conf" ]
}

@test "egress_save_log: a .meta that can't be written still lets the trap remove everything" {
  STUB_LOGS="x"
  (
    create_stage
    egress_started=20260101T000000Z WITH_EGRESS_ALLOWLIST=1
    mkdir -p "$EGRESS_LOG_DIR/20260101T000000Z-${stage##*.}.meta"
    echo "${stage##*.}" >"$BATS_TEST_TMPDIR/sid"
  ) 2>"$BATS_TEST_TMPDIR/stderr"
  local sid
  sid=$(cat "$BATS_TEST_TMPDIR/sid")
  grep -q "could not write" "$BATS_TEST_TMPDIR/stderr"
  grep -q "^docker rm -f claude-egress-proxy-$sid$" "$CALLS"
  grep -q "^docker network rm claude-egress-$sid claude-egress-out-$sid$" "$CALLS"
}

@test "create_stage: a failed probe removal still removes the sidecars and networks" {
  STUB_FAIL="rm"
  (
    create_stage
    WITH_EGRESS_ALLOWLIST=1
    echo "${stage##*.}" >"$BATS_TEST_TMPDIR/sid"
  ) 2>/dev/null
  local sid
  sid=$(cat "$BATS_TEST_TMPDIR/sid")
  grep -q "^docker rm -f claude-egress-proxy-$sid-probe-control claude-egress-proxy-$sid-probe-check$" "$CALLS"
  grep -q "^docker network rm claude-auth-$sid$" "$CALLS"
  grep -q "^docker network rm claude-egress-$sid claude-egress-out-$sid$" "$CALLS"
}

@test "stage_gh_proxy_site: under --egress-allowlist, stages the bytes that were checked" {
  printf 'route /x { respond 1 }\n' >"$HOME/gh.caddy"
  allowlist_setup ".github.com"
  WITH_GH=1 CLAUDE_DOCKER_GH_POLICY="$HOME/gh.caddy"
  validate_opts
  # The file changes after the check; the stage gets what was checked.
  printf 'route /y { respond 2 }\n' >"$HOME/gh.caddy"
  mkdir -p "$BATS_TEST_TMPDIR/caddy/sites"
  stage_gh_proxy_site "$BATS_TEST_TMPDIR/caddy"
  [ "$(cat "$BATS_TEST_TMPDIR/caddy/policy.caddy")" = "route /x { respond 1 }" ]
}

@test "--help: lists CLAUDE_DOCKER_NO_BANNER and says it turns the banner off" {
  local env
  env=$(print_help | sed -n '/^  CLAUDE_DOCKER_NO_BANNER /,/^  CLAUDE_DOCKER_CONFIG_DIR/p')
  [[ "$env" == *"banner"* ]]
}

@test "--help: documents --egress-allowlist and its env var" {
  local flag env
  # The flag's own entry: from its name to the next flag.
  flag=$(print_help | sed -n '/^  --egress-allowlist\[=FILE\]$/,/^  --iterm/p' | sed '$d')
  [[ "$flag" == *"Needs --egress-lock"* ]]
  [[ "$flag" == *"FILE"* ]]
  [[ "$flag" == *"CLAUDE_DOCKER_EGRESS_ALLOWLIST"* ]]
  env=$(print_help | sed -n '/^  CLAUDE_DOCKER_EGRESS_ALLOWLIST$/,/^  XDG_STATE_HOME/p')
  [[ "$env" == *"--egress-allowlist"* ]]
  [[ "$(print_help)" == *"--egress-lock       With --api or --api-direct"* ]]
}

# --- --secrets ---

# Two parsed secrets, as parse_secret_sites leaves them: a basic one on 443
# and a custom-header one on its own port.
secrets_setup() {
  WITH_SECRETS=1
  SECRET_NAMES=(JIRA ACME) SECRET_HOSTS=(api.example.com acme.example.com) SECRET_PORTS=("" 8443)
  SECRET_SCHEMES=(basic header) SECRET_HEADERS=(Authorization X-Api-Key)
  SECRET_VARS=(JIRA_API_TOKEN ACME_KEY) SECRET_USERVARS=(JIRA_EMAIL "")
  export JIRA_API_TOKEN=jira_secret JIRA_EMAIL=me@example.com ACME_KEY='acme$1_secret'
  snapshot_host_env
  stage="$BATS_TEST_TMPDIR/stage"; mkdir -p "$stage"
  AUTH_PROXY_NETWORK=claude-auth-x AUTH_PROXY_SIDECAR=claude-auth-proxy-x
}

@test "parse_args: --secrets" {
  parse_args --secrets a
  [ "$WITH_SECRETS" = 1 ]
}

@test "validate_opts: CLAUDE_DOCKER_SECRET_* is read only under --secrets" {
  export CLAUDE_DOCKER_SECRET_ACME="not valid"
  validate_opts
  [ "${#SECRET_NAMES[@]}" -eq 0 ]
  WITH_SECRETS=1
  run validate_opts
  [ "$status" -eq 1 ]
  [[ "$output" == "claude-docker: --secrets: CLAUDE_DOCKER_SECRET_ACME does not have three fields"* ]]
}

@test "parse_secret_sites: the three schemes, sorted by name, host lowercased, 443 dropped" {
  export K1=a K2=b K3=c U=me@example.com
  export CLAUDE_DOCKER_SECRET_B_2="Two.Example.com:8443 basic U:K2"
  export CLAUDE_DOCKER_SECRET_A="one.example.com:443 bearer K1"
  export CLAUDE_DOCKER_SECRET_C=$'three.example.com\theader=X-Api-Key  K3'
  snapshot_host_env
  parse_secret_sites
  [ "${SECRET_NAMES[*]}" = "A B_2 C" ]
  [ "${SECRET_HOSTS[*]}" = "one.example.com two.example.com three.example.com" ]
  [ "${SECRET_PORTS[0]}" = "" ]
  [ "${SECRET_PORTS[1]}" = 8443 ]
  [ "${SECRET_PORTS[2]}" = "" ]
  [ "${SECRET_SCHEMES[*]}" = "bearer basic header" ]
  [ "${SECRET_HEADERS[*]}" = "Authorization Authorization X-Api-Key" ]
  [ "${SECRET_VARS[*]}" = "K1 K2 K3" ]
  [ "${SECRET_USERVARS[1]}" = U ]
  [ -z "${SECRET_USERVARS[0]}" ]
  [ -z "${SECRET_USERVARS[2]}" ]
}

@test "parse_secret_sites: no variable warns and leaves nothing to proxy" {
  run parse_secret_sites
  [ "$status" -eq 0 ]
  [[ "$output" == *"no CLAUDE_DOCKER_SECRET_<NAME> variable is set"* ]]
}

@test "parse_secret_sites: a refusal names the variable and never its content" {
  export CLAUDE_DOCKER_SECRET_ACME="api.example.com bearer sk-live-1234"
  run parse_secret_sites
  [ "$status" -eq 1 ]
  [[ "$output" == "claude-docker: --secrets: CLAUDE_DOCKER_SECRET_ACME names a key variable that is not a variable name"* ]]
  [[ "$output" != *sk-live-1234* ]]
  export K=k CLAUDE_DOCKER_SECRET_ACME="http://api.example.com bearer K"
  run parse_secret_sites
  [ "$status" -eq 1 ]
  [[ "$output" == *"http:// URL"* ]]
  CLAUDE_DOCKER_SECRET_ACME="10.0.0.5 bearer K"
  run parse_secret_sites
  [ "$status" -eq 1 ]
  [[ "$output" == *"IP address"* ]]
  CLAUDE_DOCKER_SECRET_ACME="api.example.com bearer NOT_SET"
  run parse_secret_sites
  [ "$status" -eq 1 ]
  [[ "$output" == *"unset or empty"* ]]
}

@test "parse_secret_sites: port 80 is refused, with the variable named" {
  export K=k CLAUDE_DOCKER_SECRET_ACME="api.example.com:80 bearer K"
  run parse_secret_sites
  [ "$status" -eq 1 ]
  [[ "$output" == "claude-docker: --secrets: CLAUDE_DOCKER_SECRET_ACME uses port 80, which is the plain HTTP port"* ]]
}

@test "--help: documents --secrets and CLAUDE_DOCKER_SECRET_<NAME>" {
  local flag env
  # The flag's own entry: from its name to the next flag.
  flag=$(print_help | sed -n '/^  --secrets  /,/^  --egress-lock/p' | sed '$d')
  [[ "$flag" == *"CLAUDE_DOCKER_SECRET_<NAME>"* ]]
  [[ "$flag" == *"placeholder"* ]]
  env=$(print_help | sed -n '/^  CLAUDE_DOCKER_SECRET_<NAME>$/,/^  CLAUDE_DOCKER_API_CA/p' | sed '$d')
  [[ "$env" == *"Under --secrets"* ]]
  [[ "$env" == *"bearer VAR"* ]]
  [[ "$env" == *"basic USERVAR:VAR"* ]]
  [[ "$env" == *"header=Header-Name VAR"* ]]
}

@test "parse_secret_sites: one host takes one secret, and --gh / --api keep theirs" {
  export K=k CLAUDE_DOCKER_SECRET_A="api.example.com bearer K" CLAUDE_DOCKER_SECRET_B="api.example.com:8443 bearer K"
  snapshot_host_env
  run parse_secret_sites
  [ "$status" -eq 1 ]
  [[ "$output" == *"CLAUDE_DOCKER_SECRET_B names api.example.com, which CLAUDE_DOCKER_SECRET_A already has"* ]]
  unset CLAUDE_DOCKER_SECRET_B
  CLAUDE_DOCKER_SECRET_A="api.github.com bearer K"
  parse_secret_sites
  WITH_GH=1
  run parse_secret_sites
  [ "$status" -eq 1 ]
  [[ "$output" == *"--gh already proxies"* ]]
  WITH_GH=0 CLAUDE_DOCKER_SECRET_A="api.example.com:8080 bearer K"
  parse_secret_sites
  WITH_API=1
  run parse_secret_sites
  [ "$status" -eq 1 ]
  [[ "$output" == *"collides with the --api proxy port"* ]]
}

@test "check_secret_session: the --glab host and a key another flag forwards are refused" {
  secrets_setup
  check_secret_session
  WITH_GLAB=1 GLAB_HOST_TOKEN=t GLAB_PROXY_HOST=API.example.com:8443
  run check_secret_session
  [ "$status" -eq 1 ]
  [[ "$output" == *"CLAUDE_DOCKER_SECRET_JIRA names api.example.com, which --glab already proxies"* ]]
  # No token, no GitLab site: nothing collides.
  GLAB_HOST_TOKEN=""
  check_secret_session
  ENV_ARGS+=(-e ACME_KEY)
  run check_secret_session
  [ "$status" -eq 1 ]
  [[ "$output" == *"CLAUDE_DOCKER_SECRET_ACME names a key variable that another flag forwards into the session (ACME_KEY)"* ]]
  [[ "$output" != *acme* ]]
}

@test "build_flags_env: secrets follows the api tags" {
  WITH_API=1 WITH_SECRETS=1 WITH_EGRESS_LOCK=1
  build_flags_env
  [ "${ENV_ARGS[*]: -1}" = "CLAUDE_DOCKER_FLAGS=api,secrets,egress-lock" ]
}

@test "start_auth_sidecar: --secrets stages a site per secret and wires the agent with placeholders" {
  secrets_setup
  run start_auth_sidecar
  [ "$status" -eq 0 ]
  [[ "$output" == *"auth-proxy sidecar 'claude-auth-proxy-x' is active for secrets"* ]]
  start_auth_sidecar 2>/dev/null
  [ "$SECRET_PROXY_JIRA_SITE" = api.example.com ]
  [ "$SECRET_PROXY_JIRA_UPSTREAM" = https://api.example.com ]
  [ "$SECRET_PROXY_JIRA_HEADER" = Authorization ]
  [ "$SECRET_PROXY_JIRA_VALUE" = "Basic $(printf 'me@example.com:jira_secret' | base64)" ]
  [ "$SECRET_PROXY_ACME_SITE" = acme.example.com:8443 ]
  [ "$SECRET_PROXY_ACME_UPSTREAM" = https://acme.example.com:8443 ]
  [ "$SECRET_PROXY_ACME_HEADER" = X-Api-Key ]
  [ "$SECRET_PROXY_ACME_VALUE" = 'acme$1_secret' ]
  grep -q '^{$SECRET_PROXY_JIRA_SITE} {$' "$stage/auth-proxy/caddy/sites/secret-JIRA.caddy"
  grep -q 'request_header {$SECRET_PROXY_ACME_HEADER} "{env.SECRET_PROXY_ACME_VALUE}"' "$stage/auth-proxy/caddy/sites/secret-ACME.caddy"
  [ ! -e "$stage/auth-proxy/caddy/sites/gh.caddy" ]
  [ ! -e "$stage/auth-proxy/caddy/sites/api.caddy" ]
  local mounts envs
  mounts=$(lines_of "${MOUNT_ARGS[@]}") envs=$(lines_of "${ENV_ARGS[@]}")
  [[ "$mounts" == *$'--add-host\napi.example.com:10.0.0.2'* ]]
  [[ "$mounts" == *$'--add-host\nacme.example.com:10.0.0.2'* ]]
  [[ "$mounts" == *"auth-proxy/root.crt:/usr/local/share/ca-certificates/claude-docker-auth-proxy.crt:ro"* ]]
  [[ "$envs" == *$'-e\nJIRA_API_TOKEN=claude-docker-secret:JIRA\n-e\nJIRA_EMAIL\n'* ]]
  [[ "$envs" == *$'-e\nACME_KEY=claude-docker-secret:ACME'* ]]
  [[ "$envs" == *"UV_SYSTEM_CERTS=1"* ]]
  grep -q -- "-e SECRET_PROXY_JIRA_SITE -e SECRET_PROXY_JIRA_UPSTREAM -e SECRET_PROXY_JIRA_HEADER -e SECRET_PROXY_JIRA_VALUE " "$CALLS"
  # The keys, and the basic value built from one, are on no command line, in
  # no staged file and in nothing the agent container is given.
  local leak
  for leak in jira_secret 'acme$1_secret' "$(printf 'me@example.com:jira_secret' | base64)"; do
    run ! grep -qF -- "$leak" "$CALLS"
    run ! grep -rqF -- "$leak" "$stage"
    [[ "$envs" != *"$leak"* ]]
    [[ "$mounts" != *"$leak"* ]]
  done
}

@test "start_auth_sidecar: one sidecar serves gh and the secrets" {
  secrets_setup
  WITH_GH=1 GH_HOST_TOKEN=gho_secret
  run start_auth_sidecar
  [ "$status" -eq 0 ]
  [[ "$output" == *"is active for gh, secrets"* ]]
  [ "$(grep -c "^docker run -d" "$CALLS")" -eq 1 ]
}

@test "start_auth_sidecar: a start failure with only secrets names no -direct flag" {
  secrets_setup
  STUB_FAIL="run"
  run start_auth_sidecar
  [ "$status" -eq 1 ]
  [[ "$output" == *"Try 'docker pull "*"'." ]]
  [[ "$output" != *"bypass the proxy"* ]]
}

@test "build_host_args: a secret host is skipped, whatever its port" {
  secrets_setup
  ADD_HOSTS=(ACME.example.com:10.1.2.3 other.example.com:10.1.2.4)
  run build_host_args
  [[ "$output" == *"entry 'ACME.example.com:10.1.2.3' skipped"* ]]
  build_host_args 2>/dev/null
  [ "$(lines_of "${MOUNT_ARGS[@]}")" = $'--add-host\nother.example.com:10.1.2.4' ]
}

@test "gen_egress_squid_conf: a secret host's own port is opened for that host only" {
  secrets_setup
  egress_api_host=gw.eu egress_api_port=443
  run gen_egress_squid_conf
  [[ "$output" == *$'\nacl egress_auth_proxy_secret_1 dstdomain -n acme.example.com\nacl egress_auth_proxy_secret_1_port port 8443\n'* ]]
  [[ "$output" == *$'http_access allow egress_model_endpoint egress_model_port\nhttp_access allow egress_auth_proxy_secret_1 egress_auth_proxy_secret_1_port\nhttp_access deny !egress_ports\n'* ]]
  # The secret on 443 needs no rule.
  [[ "$output" != *egress_auth_proxy_secret_0* ]]
  [[ "$output" != *api.example.com* ]]
  [ "$output" = "$(cat "${BATS_TEST_DIRNAME}/../egress-proxy/golden/lock-secrets.conf")" ]
  save_for_harness lock-secrets "$output"
}

@test "gen_egress_squid_conf: under the allowlist a secret port sits with the sidecar allows, and adds no name" {
  allowlist_setup $'.example.com\n'
  validate_opts
  secrets_setup
  run gen_egress_squid_conf
  local rules
  rules=$(rules_of "$output")
  [ "$(rule_at "$rules" "allow egress_auth_proxy_secret_1 egress_auth_proxy_secret_1_port")" -gt "$(rule_at "$rules" "deny egress_model_providers")" ]
  [ "$(rule_at "$rules" "allow egress_auth_proxy_secret_1 egress_auth_proxy_secret_1_port")" -lt "$(rule_at "$rules" "deny !egress_ports")" ]
  # Saved first: the run below replaces $output.
  save_for_harness allowlist-secrets "$output"
  run ! grep -q '^acl egress_allowed_names dstdomain -n acme.example.com$' <<<"$output"
}

@test "start_egress_sidecar: squid resolves the secret hosts to the auth sidecar" {
  egress_setup
  secrets_setup
  proxy_ip=10.0.0.9
  start_egress_sidecar 2>/dev/null
  local run_line
  run_line=$(grep "^docker run -d --name claude-egress-proxy-x" "$CALLS")
  [[ "$run_line" == *"--add-host api.example.com:10.0.0.9 "* ]]
  [[ "$run_line" == *"--add-host acme.example.com:10.0.0.9 "* ]]
}

@test "check_allowlist_session: every secret host needs an entry, port or not" {
  allowlist_setup $'api.example.com\n'
  validate_opts
  secrets_setup
  run check_allowlist_session
  [ "$status" -eq 1 ]
  [[ "$output" == *"--gh / --glab / --secrets auth-proxy sidecar"* ]]
  [[ "$output" == *"team.allow: acme.example.com" ]]
  local list
  for list in .example.com $'api.example.com\nACME.example.com:9000'; do
    allowlist_setup "$list"
    validate_opts
    secrets_setup
    check_allowlist_session
  done
}

@test "the squid harness's expected config list matches what these tests write" {
  local dir="${BATS_TEST_DIRNAME}/../egress-proxy"
  diff <(sed -e '/^#/d' -e '/^$/d' "$dir/expected-configs.txt" | sort) \
       <(grep -o '^ *save_for_harness [a-z0-9-][a-z0-9-]*' "$BATS_TEST_FILENAME" \
         | awk '{print $2 ".conf"}' | sort -u)
}

@test "run_container: on a host terminal the banner stays on" {
  host_tty() { return 0; }
  run_container
  run ! grep -q -- "CLAUDE_DOCKER_NO_BANNER" "$CALLS"
}

@test "run_container: the user's CLAUDE_DOCKER_NO_BANNER is passed on as 1" {
  host_tty() { return 0; }
  CLAUDE_DOCKER_NO_BANNER=yes run_container
  grep -q -- "-e CLAUDE_DOCKER_NO_BANNER=1 " "$CALLS"
  run ! grep -q -- "CLAUDE_DOCKER_NO_VERSION" "$CALLS"
}

@test "run_container: redirected output passes CLAUDE_DOCKER_NO_VERSION=1" {
  host_tty() { return 1; }
  run_container
  grep -q -- "-e CLAUDE_DOCKER_NO_VERSION=1 " "$CALLS"
}
