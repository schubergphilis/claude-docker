#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Schuberg Philis

# Override via CLAUDE_DOCKER_IMAGE so child images (FROM claude-code:local) can
# reuse this wrapper's full feature set — credential opt-ins, statusline tag,
# git-identity forwarding, host-config bind-mounts — without forking it.
IMAGE="${CLAUDE_DOCKER_IMAGE:-claude-code:local}"

# Auth-proxy sidecar image (Caddy), used by --gh / --glab when a host token is
# found, by --api and by --secrets (see openspec/specs/gh-auth-proxy and
# friends).
# Digest-pinned and deliberately excluded from update_pins.py: a Caddy
# upgrade can change Caddyfile directive semantics — i.e. this
# security-critical config — so bumping it is a reviewed change (changelog +
# config-compatibility check), not a routine automated bump. run.sh cannot
# read pins/, so the pin lives here.
PROXY_IMAGE="${CLAUDE_DOCKER_PROXY_IMAGE:-caddy:2.11.4@sha256:844f60b64e4724a5aa8245e019dace0d3f199f7433ce6c57676cb30a920dbad9}"

# --egress-lock proxy image: squid on Alpine, built on the host the first time
# --egress-lock runs (ensure_egress_image), so the agent image carries no
# squid. Alpine, not Ubuntu: its squid takes upstream security fixes sooner
# (7.6, with CVE-2026-61642's fix, while Ubuntu's 7.2 had none). The base is
# digest-pinned and, like PROXY_IMAGE, bumped by hand: squid's config
# semantics are the policy. SQUID_MIN is a floor, not a pin, because Alpine
# keeps only the newest build of a package in a branch.
EGRESS_PROXY_BASE="alpine:3.24.4@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf"
EGRESS_PROXY_SQUID_MIN="7.6"
# The Alpine 3.24.4 base ships libcrypto3/libssl3 3.5.9-r0, which carry
# CVE-2026-124709 (HIGH, fixed in 3.5.9-r2) and CVE-2026-107494 (HIGH, fixed
# in 3.5.10-r0), and busybox 1.37.0-r31, which carries CVE-2026-140044 (HIGH,
# fixed in r32; busybox-binsh and ssl_client come with it). The base digest is
# fixed, so the image upgrades them past the fixes at build time. Floors, like
# SQUID_MIN.
EGRESS_PROXY_OPENSSL_MIN="3.5.10-r0"
EGRESS_PROXY_BUSYBOX_MIN="1.37.0-r32"

# Keep this in sync with the flag-parsing case statement below — adding or
# removing a wrapper flag means updating both the case branch and this heredoc
# in the same diff.
print_help() {
  cat <<'EOF'
Usage: claude-docker [OPTIONS] [WORKSPACE...] [-- CLAUDE_FLAGS...]

Hardened Docker wrapper for Claude Code. Wrapper flags and workspace paths
are parsed before `--`; anything after `--` is forwarded verbatim to the
`claude` binary inside the container.

Workspaces:
  WORKSPACE...        One or more host directories to mount at
                      /workspaces/<basename>. Defaults to $PWD when omitted.
                      First workspace becomes the container's working dir;
                      every additional workspace is passed to claude as
                      --add-dir so the agent can read/write across all of them.

Wrapper flags:
  -h, --help          Print this help and exit 0 without starting Docker.
  --yolo              Pass --dangerously-skip-permissions to claude.
  --ephemeral         Skip the claude-code-root/claude-code-home named
                      volumes. No OAuth token, gh login, shell history, or
                      session history persists across runs.
  --no-session-registry
                      Don't publish this session in the shared session
                      registry (~/.claude/sessions.d/<container-id>/ in the
                      claude-code-home volume), which lists the sessions of
                      every running container. Also turns off the check that
                      refuses -- --continue / -- --resume <id> when that
                      conversation is live in another container.
  --ro                Mount every workspace read-only (review / audit mode).
  --ro=PATH           Add PATH as a workspace mounted read-only; the others
                      keep their mode. Repeatable; counts as a workspace, so
                      pass . too to keep $PWD (`. --ro=../lib`). Not a
                      sandbox for untrusted content: the agent can still
                      write what it reads there into the writable workspaces.
  --aws               Opt in to AWS: mount ~/.aws/config + ~/.aws/sso (:ro)
                      and forward AWS_PROFILE / AWS_REGION /
                      AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY /
                      AWS_SESSION_TOKEN when set.
  --gh                Opt in to GitHub via a per-session auth-proxy sidecar:
                      gh/git reach GitHub through a proxy that injects the
                      real token in transit. The agent container never sees
                      it — GH_TOKEN / `gh auth token` return a placeholder.
                      In-container gh login state stays masked while the
                      sidecar is active. Requires a host GitHub token (env
                      or `gh auth token`); silently behaves like today's
                      --gh with no sidecar if none is found. Mutually
                      exclusive with --gh-direct. Env overrides:
                      CLAUDE_DOCKER_PROXY_IMAGE (sidecar image),
                      CLAUDE_DOCKER_GH_POLICY (Caddyfile policy snippet).
  --gh-direct         Legacy GitHub opt-in: forward GH_TOKEN / GITHUB_TOKEN
                      straight into the agent container (no sidecar, no
                      token isolation) and unmask in-container gh login
                      state. For custom-hostname GitHub (Enterprise Server /
                      *.ghe.com) or hosts that can't run the sidecar.
                      Mutually exclusive with --gh.
  --glab              Opt in to GitLab via the auth-proxy sidecar: the
                      token (GITLAB_TOKEN, else host glab's stored token for
                      GITLAB_HOST or the repo's origin host, keyring
                      included) stays in the sidecar, which injects it for
                      that one host; the agent gets GITLAB_TOKEN as a
                      placeholder. Mounts glab-cli config (:ro, tokens
                      blanked), forwards GITLAB_HOST, unmasks in-container
                      glab state. Policy: CLAUDE_DOCKER_GLAB_POLICY.
                      Mutually exclusive with --glab-direct.
  --glab-direct       Like --glab, but forward the real GITLAB_TOKEN into the
                      agent container (no sidecar). For GitLab hosts the
                      proxy can't serve: plain http, an IP address, a
                      private-CA upstream. Mutually exclusive with --glab.
  --tfe               Opt in to Terraform Cloud (app.terraform.io): mount
                      ~/.terraform.d/credentials.tfrc.json (:ro) when
                      present and forward TF_TOKEN_app_terraform_io;
                      unmask in-container `terraform login` state.
  --az                Opt in to Azure DevOps (Services or on-prem Server):
                      forward AZURE_DEVOPS_EXT_PAT (the PAT) and
                      AZURE_DEVOPS_ORG_URL (default org, and so the host) when
                      set; unmask in-container ~/.azure state. Mounts no
                      host ~/.azure file (no profile, no token caches). Covers
                      az devops / repos / boards / pipelines only.
                      Optional private CA via CLAUDE_DOCKER_AZ_CA.
  --registry          Opt in to private package registries: surface host-
                      native uv/npm/pnpm/pip config so in-container installs
                      resolve against a private feed. Mounts ~/.npmrc,
                      ~/.config/uv/uv.toml, and pip.conf (:ro) when present and
                      forwards UV_INDEX_* / npm_config_registry / PIP_* env
                      when set. Runtime only; the image build is unaffected.
                      ~/.netrc is NOT mounted (too broad); npmrc and pip.conf
                      are whole-file mounts, so scope them to the registry.
                      See docs/auth.md, "Private package registries".
  --npm-cooldown      Make npm skip releases published less than a day ago
                      (min-release-age=1 in npm's global config, so your
                      own .npmrc, env or flag still wins). Off by default.
                      See docs/security.md, "Threat model".
  --api               Opt in to a custom model endpoint (LiteLLM, gateway)
                      via the auth-proxy sidecar: ANTHROPIC_BASE_URL and the
                      ANTHROPIC_AUTH_TOKEN / ANTHROPIC_API_KEY credential stay
                      in the sidecar; the agent gets a sidecar base URL and
                      placeholders. Forwards ANTHROPIC_CUSTOM_HEADERS /
                      ANTHROPIC_MODEL / ANTHROPIC_DEFAULT_{OPUS,SONNET,HAIKU}_MODEL
                      / ANTHROPIC_SMALL_FAST_MODEL /
                      CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS /
                      CLAUDE_CODE_MAX_CONTEXT_TOKENS when set. The endpoint
                      receives all prompt content. Private CA: see
                      CLAUDE_DOCKER_API_CA. Bedrock/Vertex not covered.
                      Requires ANTHROPIC_AUTH_TOKEN or ANTHROPIC_API_KEY.
                      Mutually exclusive with --api-direct.
  --api-direct        Like --api, but forward ANTHROPIC_BASE_URL and the
                      credential straight into the agent container (no
                      sidecar). Mutually exclusive with --api.
  --secrets           Opt in to API keys for hosts you name, via the
                      auth-proxy sidecar. Each CLAUDE_DOCKER_SECRET_<NAME>
                      (see Environment) binds one key to one https host: the
                      sidecar sets the real header on every request to that
                      host, and the agent gets a placeholder. Without the
                      flag those variables are ignored. The key must travel
                      in a request header, and the client must trust the
                      session CA. See docs/auth.md, "Secret sites".
  --egress-lock       With --api or --api-direct: lock model traffic to
                      ANTHROPIC_BASE_URL (required). The container joins an
                      --internal network and goes out only via a squid sidecar
                      (HTTPS via CONNECT, no TLS interception) that refuses
                      *.anthropic.com / *.claude.ai / *.claude.com and logs
                      every connection it carries. Other hosts stay reachable
                      unless --egress-allowlist is set.
                      The log is saved on the host when the session ends.
                      Claude Code's managed settings pin the endpoint, so a
                      project's .claude/settings.json can't move it.
  --egress-allowlist[=FILE]
                      Needs --egress-lock. Refuse every host except the model
                      endpoint and the hosts in FILE (else the file named by
                      CLAUDE_DOCKER_EGRESS_ALLOWLIST): one host, or .suffix
                      for a domain and its subdomains, per line, optionally
                      with :port. Nothing else is implied, not even the hosts
                      of --gh / --tfe / --az. FILE must lie outside every
                      workspace. Docker only. See docs/auth.md.
  --iterm             Wrap claude in tmux -CC (iTerm2 control mode → native
                      panes). Equivalent to CLAUDE_DOCKER_TMUX=cc.
  --tmux              Wrap claude in plain tmux (works in any terminal).
                      Equivalent to CLAUDE_DOCKER_TMUX=1.
  --host-paths        Tell claude which host directory each workspace is
                      mounted from, so it names files by their host path
                      when it points you to one. Those paths (your username,
                      directory names) go to the model with every request.
                      Env: CLAUDE_DOCKER_HOST_PATHS=1.
  --claude-dir=PATH   Use PATH as the host Claude config dir instead of
                      ~/.claude. Affects agents, commands, skills, themes,
                      plugins.docker, CLAUDE.md, and statusline.
                      Env: CLAUDE_DOCKER_CONFIG_DIR.

Separator:
  --                  Ends wrapper-flag parsing. Everything after is passed
                      to `claude`, e.g. `claude-docker ~/repo -- --resume`.
                      Resume a past session with `-- --resume` (picker),
                      `-- --resume <session-id>` or `-- --continue` (latest).
                      Both refuse to start when that conversation is live in
                      another container (--continue: a live session in the
                      same working directory); add --fork-session, or see
                      CLAUDE_DOCKER_ALLOW_SHARED_SESSION.

Environment:
  CLAUDE_DOCKER_TMUX       1  → plain tmux wrapper (same as --tmux).
                           cc → tmux -CC iTerm2 control mode (same as
                           --iterm).
  CLAUDE_DOCKER_IMAGE      Override the image tag (default: claude-code:local).
                           Used by child images that extend this one and want to
                           reuse this wrapper.
  CLAUDE_DOCKER_NO_BANNER  1 → print the image version at startup as one line,
                           without the ASCII banner.
  CLAUDE_DOCKER_CONFIG_DIR Override the host Claude config dir (same as
                           --claude-dir=PATH).
  CLAUDE_DOCKER_HOST_PATHS 1 → same as --host-paths.
  CLAUDE_DOCKER_ALLOW_SHARED_SESSION
                           1 → start -- --continue / -- --resume <id> even
                           when that conversation is live in another
                           container. Two sessions then write one transcript.
  CLAUDE_DOCKER_RUNTIME    Container engine to invoke: docker or podman. Unset
                           (default) auto-detects, preferring docker then
                           podman. This is the canonical way to force an engine
                           and works in scripts, CI, and non-interactive shells.
  CLAUDE_DOCKER_PROXY_IMAGE Override the digest-pinned Caddy image used by the
                           --gh / --glab / --api / --secrets auth-proxy
                           sidecar.
  CLAUDE_DOCKER_EGRESS_PROXY_IMAGE
                           Use this squid image for --egress-lock instead of
                           building one on first use (e.g. without network
                           access to Alpine's mirrors). Runs as user squid.
  CLAUDE_DOCKER_GH_POLICY  Path to a Caddyfile snippet imported into the --gh
                           sidecar's api.github.com site block, to extend the
                           default request-filtering policy.
  CLAUDE_DOCKER_GLAB_POLICY Path to a Caddyfile snippet imported into the
                           --glab sidecar's GitLab site block, to extend the
                           default request-filtering policy.
  CLAUDE_DOCKER_SECRET_<NAME>
                           Under --secrets, one key for one host, as
                           '<host>[:port] <scheme> <spec>'. NAME is A-Z, 0-9
                           and _. Schemes, each naming host variables (never
                           the key itself):
                             bearer VAR             Authorization: Bearer $VAR
                             basic USERVAR:VAR      Authorization: Basic
                                                    base64($USERVAR:$VAR)
                             header=Header-Name VAR Header-Name: $VAR
                           In the session VAR is claude-docker-secret:<NAME>;
                           USERVAR is forwarded as it is. E.g.
                           CLAUDE_DOCKER_SECRET_ACME='api.example.com bearer ACME_KEY'
  CLAUDE_DOCKER_API_CA     Path to a PEM CA certificate for the --api endpoint;
                           installed into the container's trust store and
                           trusted by the sidecar for the upstream. Ignored
                           without --api / --api-direct.
  CLAUDE_DOCKER_AZ_CA      Path to a PEM CA certificate for an on-prem Azure
                           DevOps Server; installed into the container's trust
                           store, so trusted for all TLS. Ignored without --az.
  CLAUDE_DOCKER_ADD_HOSTS  Static host entries for networks without DNS, as
                           host:ip[,host:ip...], e.g.
                           gitlab.example.com:10.1.2.3. Added to the
                           container's /etc/hosts (and the auth-proxy sidecar's).
  CLAUDE_DOCKER_EGRESS_ALLOWLIST
                           Path to the --egress-allowlist file, used when the
                           flag has no =FILE. Read only under --egress-allowlist.
  XDG_STATE_HOME           --egress-lock logs are saved under
                           $XDG_STATE_HOME/claude-docker/egress (default
                           ~/.local/state/claude-docker/egress), and
                           plugin approvals under .../claude-docker/plugins.

Credentials are off by default; combine opt-ins as needed:
  claude-docker --aws --gh ~/repo

Git identity (user.name, user.email) is forwarded automatically from the
host's global git config into the container's system git config, so
in-container `git commit` works without a `-c user.email=...` override and
a repository's own identity still wins, as on the host.
Not gated: identity is already public on every commit you've ever made.
Signing, credential helpers, and hooks are NOT forwarded.

If <config-dir>/settings.docker.json exists it is copied to settings.json in
the container at startup — writable in-session, re-seeded from the host file
on every run; the regular settings.json is never forwarded automatically.

Each plugin in <config-dir>/plugins.docker/ (a directory, or one symlink to a
checkout) is copied read-only into the container and loaded with
--plugin-dir, after you approve it at a terminal prompt; a new or changed
plugin asks again. A plugin inside a writable workspace is not loaded. A
writable workspace that overlaps ~/.cache/claude-docker or claude-docker's
state folder (for example ~ itself) refuses to start: open it with --ro=PATH.
EOF
}

# Wrapper flags and workspace paths before `--`; verbatim claude flags after.
# See `print_help` above or `claude-docker --help` for the flag list.
WORKSPACES=()
# Parallel to WORKSPACES: 1 for a workspace passed as --ro=PATH. A missing
# entry reads as 0, so callers may set WORKSPACES alone.
WORKSPACES_RO=()
CLAUDE_FLAGS=()
EPHEMERAL=0
WITH_SESSION_REGISTRY=1
RO_WORKSPACES=0
WITH_HOST_PATHS=0
WITH_AWS=0
WITH_GH=0
WITH_GH_DIRECT=0
WITH_GLAB=0
WITH_GLAB_DIRECT=0
WITH_TFE=0
WITH_AZ=0
WITH_REGISTRY=0
WITH_NPM_COOLDOWN=0
WITH_API=0
WITH_API_DIRECT=0
WITH_SECRETS=0
# --secrets state (parse_secret_sites), as parallel arrays with one entry per
# CLAUDE_DOCKER_SECRET_<NAME>: the name, the hostname (lowercased), its port
# ("" for 443), the scheme (bearer, basic or header), the header it sets, the
# variable holding the key and, for basic, the one holding the user.
SECRET_NAMES=()
SECRET_HOSTS=()
SECRET_PORTS=()
SECRET_SCHEMES=()
SECRET_HEADERS=()
SECRET_VARS=()
SECRET_USERVARS=()
# Flat key/value pairs, emitted as GIT_CONFIG_* env by build_git_config.
GIT_CFG=()
WITH_EGRESS_LOCK=0
WITH_EGRESS_ALLOWLIST=0
EGRESS_ALLOWLIST_ARG=""
CLAUDE_CONFIG_DIR="${CLAUDE_DOCKER_CONFIG_DIR:-$HOME/.claude}"
# 1 once stage_plugins mounts at least one approved plugin; build_cmd then
# passes --plugin-dir.
PLUGINS_MOUNTED=0
MOUNT_ARGS=()
# 1 once stage_git_overlays mounts a read-only .git/config; add_claude_flags
# then tells the agent.
GIT_CONFIG_RO=0
# 1 once stage_git_overlays mounts a read-only .git/hooks copy (#308).
GIT_HOOKS_RO=0
# The container paths of the worktrees stage_worktree_gitdirs mounts their
# repository read-only for; add_claude_flags tells the agent.
WT_RO_PATHS=()
# COLORTERM next to TERM: without it Claude Code falls back to 256 colours in
# the container and custom theme colours render rounded (host-config-parity).
ENV_ARGS=(-e TERM -e COLORTERM)
CONTAINER_PATHS=()
SEEN_NAMES=()
SEEN_PATHS=()
# Parallel to SEEN_PATHS: 1 for a workspace build_git_trust vouched for.
GIT_VOUCHED=()
CWD=""
CMD=()
IS_MSYS=0
APPDATA_DIR=""
HOST_UID=""
HOST_GID=""
RUNTIME=""
stage=""
GLAB_SRC=""
AUTH_PROXY_NETWORK=""
AUTH_PROXY_SIDECAR=""
GH_HOST_TOKEN=""
GH_SIDECAR_ACTIVE=0
GLAB_HOST_TOKEN=""
GLAB_PROXY_HOST=""
GLAB_SIDECAR_ACTIVE=0
API_SIDECAR_ACTIVE=0
ADD_HOSTS=()
proxy_sid=""
proxy_ip=""
# --egress-lock state. EGRESS_LOG_DIR: never rotated or pruned, because the
# logs are the evidence and the flag is opt-in (egress_save_log).
# ponytail: providers are Anthropic's hosts only, because Claude Code talks to
# nothing else; add others if a tool in the image gains a model backend.
EGRESS_LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/claude-docker/egress"
EGRESS_MODEL_PROVIDERS=".anthropic.com .claude.ai .claude.com"
# Loopback is the only thing that bypasses squid (env and managed settings).
EGRESS_NO_PROXY="localhost,127.0.0.1,::1"
EGRESS_NETWORK=""
EGRESS_OUT_NETWORK=""
EGRESS_SIDECAR=""
EGRESS_PROBE_CONTROL=""
EGRESS_PROBE_CHECK=""
EGRESS_IMAGE=""
egress_api_host=""
egress_api_port=""
egress_started=""
egress_ready=""
agent_image_id=""
egress_proxy_image_id=""
# --egress-allowlist state (validate_opts): the file's symlink-resolved path,
# its SHA-256, and its entries as parallel arrays of name (".suffix" or host,
# lowercased) and port ("" for none). egress_add_hosts is the proxy's
# --add-host list, kept for the evidence (start_egress_sidecar).
egress_allowlist_file=""
egress_allowlist_sha256=""
EGRESS_ALLOW_NAMES=()
EGRESS_ALLOW_PORTS=()
egress_add_hosts=()
# Policy snippets read once under --egress-allowlist; GH_POLICY_READ /
# GLAB_POLICY_READ say whether the stage writes these bytes instead of a copy.
GH_POLICY_CONTENT=""
GH_POLICY_READ=0
GLAB_POLICY_CONTENT=""
GLAB_POLICY_READ=0
# Error codes of the probe's resolver that mean "answered without an
# address" (egress_dns_probe) on docker, the only runtime the probe is
# verified on; a timeout or refused connection is never one of them.
EGRESS_DNS_CLOSED_CODES="ENOTFOUND EREFUSED ESERVFAIL ENODATA"

parse_args() {
  local arg path saw_sep=0
  for arg in "$@"; do
    if [ "$arg" = "--" ]; then saw_sep=1; continue; fi
    if [ "$saw_sep" = "1" ]; then
      CLAUDE_FLAGS+=("$arg"); continue
    fi
    case "$arg" in
      -h|--help)      print_help; exit 0 ;;
      --yolo)         CLAUDE_FLAGS+=("--dangerously-skip-permissions") ;;
      --ephemeral)    EPHEMERAL=1 ;;
      --no-session-registry) WITH_SESSION_REGISTRY=0 ;;
      --ro)           RO_WORKSPACES=1 ;;
      --ro=*)
        path="${arg#--ro=}"
        if [ -z "$path" ]; then
          echo "claude-docker: --ro= needs a path (--ro=PATH), or use --ro for every workspace" >&2; exit 1
        fi
        # The shell does not tilde-expand after `--ro=`; same "~/" rule as CLAUDE_CONFIG_DIR below.
        # shellcheck disable=SC2088  # literal "~/" is the intended case pattern
        case "$path" in "~/"*) path="$HOME/${path#\~/}" ;; esac
        WORKSPACES+=("$path"); WORKSPACES_RO+=(1) ;;
      --host-paths)   WITH_HOST_PATHS=1 ;;
      --aws)          WITH_AWS=1 ;;
      --gh)           WITH_GH=1 ;;
      --gh-direct)    WITH_GH_DIRECT=1 ;;
      --glab)         WITH_GLAB=1 ;;
      --glab-direct)  WITH_GLAB_DIRECT=1 ;;
      --tfe)          WITH_TFE=1 ;;
      --az)           WITH_AZ=1 ;;
      --registry)     WITH_REGISTRY=1 ;;
      --npm-cooldown) WITH_NPM_COOLDOWN=1 ;;
      --api)          WITH_API=1 ;;
      --api-direct)   WITH_API_DIRECT=1 ;;
      --secrets)      WITH_SECRETS=1 ;;
      --egress-lock)  WITH_EGRESS_LOCK=1 ;;
      --egress-allowlist) WITH_EGRESS_ALLOWLIST=1 ;;
      --egress-allowlist=*) WITH_EGRESS_ALLOWLIST=1 EGRESS_ALLOWLIST_ARG="${arg#--egress-allowlist=}" ;;
      --iterm)        CLAUDE_DOCKER_TMUX=cc ;;
      --tmux)         CLAUDE_DOCKER_TMUX=1 ;;
      --claude-dir=*) CLAUDE_CONFIG_DIR="${arg#--claude-dir=}" ;;
      -*)             echo "claude-docker: unknown flag '$arg' (use -- to pass flags to claude)" >&2; exit 1 ;;
      *)              WORKSPACES+=("$arg"); WORKSPACES_RO+=(0) ;;
    esac
  done
  if [ "${#WORKSPACES[@]}" -eq 0 ]; then WORKSPACES=("$PWD"); WORKSPACES_RO=(0); fi

  # Expand a leading ~/ in CLAUDE_CONFIG_DIR — needed when set via env var, where
  # the shell does not perform tilde expansion. Pattern is "~/" not "~" so a
  # user-tilde form like "~alice/path" is not silently misresolved as "$HOME/alice/path".
  # shellcheck disable=SC2088  # literal "~/" is the intended case pattern, not a tilde-expansion target
  case "$CLAUDE_CONFIG_DIR" in "~/"*) CLAUDE_CONFIG_DIR="$HOME/${CLAUDE_CONFIG_DIR#\~/}" ;; esac
  return 0
}

# The authority ([userinfo@]host[:port]) of URL $1. RFC 3986 ends it at the
# first /, ? or #, so https://api.anthropic.com?@gw.eu is api.anthropic.com.
# The one parser for ANTHROPIC_BASE_URL: --egress-lock checks and records the
# host the --api sidecar dials (stage_api_proxy_site), not a different one.
url_authority() {
  local a="${1#*://}"
  printf '%s' "${a%%[/?#]*}"
}

# Print $1 with every symlink resolved: its own chain first (at most 40
# links, relative targets against the link's directory), then its directory
# by cd -P. bash 3.2 and macOS have neither readlink -f nor realpath. Returns
# 2 for a longer chain, 1 when the directory doesn't exist. Trailing slashes
# go first: `[ -L link/ ]` is false while `cat link/` may still follow it.
resolve_path() {
  local p="$1" n=0 t d
  while :; do
    while [ "${p%/}" != "$p" ] && [ "${p%/}" != "" ]; do p="${p%/}"; done
    [ -L "$p" ] || break
    n=$((n + 1))
    [ "$n" -gt 40 ] && return 2
    t=$(readlink -- "$p") || return 1
    case "$t" in /*) p="$t" ;; *) p="$(dirname -- "$p")/$t" ;; esac
  done
  d=$(cd -P -- "$(dirname -- "$p")" 2>/dev/null && pwd -P) || return 1
  p="${d%/}/$(basename -- "$p")"
  [ -L "$p" ] && return 1
  printf '%s' "$p"
}

# Read host-side file $1 for --egress-allowlist (label $2 names where the
# path came from) into HOST_FILE_PATH (resolved) and HOST_FILE_CONTENT, or
# exit 1. The agent can write every workspace, so a file inside one could
# widen its own list: the resolved file is compared with each resolved
# workspace on a / boundary. A workspace is resolved as build_workspace_mounts
# mounts it, `..` taken logically (cd, not cd -P), then made physical with
# pwd -P, which plain pwd isn't. Read once, so the bytes checked are the bytes used; the x keeps
# trailing newlines. bash drops NUL bytes, so the byte count is compared with
# the file's (wc opens it again, but what is hashed and parsed is this copy
# either way). Control bytes other than TAB, LF and CR are refused.
read_host_file() {
  local f="$1" label="$2" rc=0 ws wsr bytes
  # shellcheck disable=SC2088  # a literal "~/": the shell didn't expand it after =
  case "$f" in "~/"*) f="$HOME/${f#\~/}" ;; esac
  HOST_FILE_PATH=$(resolve_path "$f") || rc=$?
  if [ "$rc" = "2" ]; then
    echo "claude-docker: $label '$f' has a symlink chain longer than 40 links" >&2
    exit 1
  fi
  if [ "$rc" != "0" ] || [ ! -f "$HOST_FILE_PATH" ] || [ ! -r "$HOST_FILE_PATH" ]; then
    echo "claude-docker: $label '$f' is not a readable regular file" >&2
    exit 1
  fi
  for ws in ${WORKSPACES[@]+"${WORKSPACES[@]}"}; do
    wsr=$(cd -- "$ws" 2>/dev/null && pwd -P) || continue
    case "$HOST_FILE_PATH/" in "${wsr%/}/"*)
      echo "claude-docker: $label '$f' lies inside the workspace '$ws', where the agent can change it; keep it outside every workspace" >&2
      exit 1 ;;
    esac
  done
  # The braces carry the redirect: bash's own NUL warning is replaced by the
  # error below.
  { HOST_FILE_CONTENT=$(cat -- "$HOST_FILE_PATH" && printf x); } 2>/dev/null || {
    echo "claude-docker: $label '$f' is not a readable regular file" >&2
    exit 1
  }
  HOST_FILE_CONTENT="${HOST_FILE_CONTENT%x}"
  bytes=$(printf '%s' "$HOST_FILE_CONTENT" | wc -c)
  if [ "$((bytes))" != "$(($(wc -c <"$HOST_FILE_PATH")))" ] \
     || [ "$(printf '%s' "$HOST_FILE_CONTENT" | LC_ALL=C tr -d '\t\n\r\040-\176\200-\377' | wc -c)" -ne 0 ]; then
    echo "claude-docker: $label '$f' contains NUL or control bytes; it must be a text file" >&2
    exit 1
  fi
}

# The host grammar --egress-allowlist and --secrets share. Both write the host
# into configuration, so it is the injection defence of both: one copy, so a
# rule tightened here holds for both. Takes a lowercased hostname; on failure
# sets HOST_ERR to grammar, ip or provider and returns 1. Each caller words
# its own message, and decides when to report a model provider's host.
check_hostname() {
  local h="$1" p label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
  HOST_ERR=""
  if [ "${#h}" -gt 253 ] || ! [[ $h =~ ^($label\.)*$label$ ]]; then
    HOST_ERR=grammar; return 1
  fi
  # A last label that is a number is an IP address in some spelling
  # (10.0.0.5, 10.5, 167772165, 0x7f000001).
  if [[ ${h##*.} =~ ^([0-9]+|0x[0-9a-f]+)$ ]]; then
    HOST_ERR=ip; return 1
  fi
  for p in $EGRESS_MODEL_PROVIDERS; do
    case "$h" in "${p#.}" | *"$p") HOST_ERR=provider; return 1 ;; esac
  done
}

# Check a port as written: set PORT_NUM to it without leading zeros, or
# return 1 when it is not a number from 1 to 65535.
check_port() {
  [[ $1 =~ ^[0-9]{1,5}$ ]] && [ "$((10#$1))" -ge 1 ] && [ "$((10#$1))" -le 65535 ] || return 1
  PORT_NUM=$((10#$1))
}

# Check one --egress-allowlist entry (already trimmed and lowercased): set
# ENTRY_NAME / ENTRY_PORT, or ENTRY_ERR and return 1. Every entry is written
# into squid.conf, so the host grammar is also the injection defence: no
# whitespace, quote, newline or leading - gets through.
check_allowlist_entry() {
  local e="$1" name port="" p
  ENTRY_ERR=""
  case "$e" in
    *[[:space:]]*) ENTRY_ERR="contains whitespace"; return 1 ;;
    '*.'*) ENTRY_ERR="is a wildcard, which isn't supported; write '.${e#\*.}' for a domain and its subdomains"; return 1 ;;
  esac
  name="$e"
  case "$e" in *:*)
    name="${e%:*}" port="${e##*:}"
    check_port "$port" || { ENTRY_ERR="has an invalid port (1-65535)"; return 1; }
    port=$PORT_NUM ;;
  esac
  p="${name#.}"
  check_hostname "$p" || case "$HOST_ERR" in
    grammar) ENTRY_ERR="is not a hostname or .suffix with an optional :port"; return 1 ;;
    ip) ENTRY_ERR="is an IP address; IP entries are not supported, list the host by name"; return 1 ;;
  esac
  if [ "$name" != "$p" ] && [ "$p" = "${p#*.}" ]; then
    ENTRY_ERR="is a .suffix of one label; a .suffix needs at least two (.example.com)"; return 1
  fi
  if [ "$HOST_ERR" = provider ]; then
    ENTRY_ERR="is a model provider's host; the lock refuses model providers' hosts"; return 1
  fi
  ENTRY_NAME="$name" ENTRY_PORT="$port"
}

# Parse the allowlist in HOST_FILE_CONTENT into EGRESS_ALLOW_NAMES /
# EGRESS_ALLOW_PORTS, naming the file and line of every invalid entry. A
# trailing CR goes first, then everything from #, then surrounding blanks.
parse_allowlist() {
  local f="$1" line orig n=0 bad=0
  EGRESS_ALLOW_NAMES=() EGRESS_ALLOW_PORTS=()
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    orig="$line"
    line="${line%%#*}"
    line="${line#"${line%%[!$' \t']*}"}"
    line="${line%"${line##*[!$' \t']}"}"
    [ -n "$line" ] || continue
    line=$(printf '%s' "$line" | tr '[:upper:]' '[:lower:]')
    if check_allowlist_entry "$line"; then
      EGRESS_ALLOW_NAMES+=("$ENTRY_NAME") EGRESS_ALLOW_PORTS+=("$ENTRY_PORT")
    else
      printf "claude-docker: %s:%d: '%s' %s\n" "$f" "$n" "$orig" "$ENTRY_ERR" >&2
      bad=1
    fi
  done < <(printf '%s' "$HOST_FILE_CONTENT")
  if [ "$bad" = "1" ]; then
    echo "claude-docker: --egress-allowlist: fix the entries above in $f" >&2
    exit 1
  fi
}

# Whether host $1 is covered by an allowlist entry: an exact one, or a
# .suffix naming the host itself or a parent domain (squid's dstdomain).
allowlist_covers() {
  local h="$1" e n=${#EGRESS_ALLOW_NAMES[@]} i=0
  while [ "$i" -lt "$n" ]; do
    e="${EGRESS_ALLOW_NAMES[$i]}"
    case "$e" in
      .*) case "$h" in "${e#.}"|*"$e") return 0 ;; esac ;;
      *) [ "$h" = "$e" ] && return 0 ;;
    esac
    i=$((i + 1))
  done
  return 1
}

# --egress-allowlist: the file named by the flag, else by the env var; never
# a fixed path, which would apply silently. Under the flag the sidecar policy
# snippets get the same resolve, containment and read-once treatment.
validate_allowlist() {
  local f src ws h
  if [ "$WITH_EGRESS_LOCK" != "1" ]; then
    echo "claude-docker: --egress-allowlist needs --egress-lock (the allowlist is a mode of its proxy)" >&2
    exit 1
  fi
  for src in CLAUDE_DOCKER_GH_UPSTREAM CLAUDE_DOCKER_GLAB_UPSTREAM; do
    if [ -n "${!src:-}" ]; then
      echo "claude-docker: --egress-allowlist refuses $src: it points the auth-proxy sidecar at an upstream no allowlist entry describes" >&2
      exit 1
    fi
  done
  f="$EGRESS_ALLOWLIST_ARG" src="--egress-allowlist"
  if [ -z "$f" ]; then
    f="${CLAUDE_DOCKER_EGRESS_ALLOWLIST:-}" src="CLAUDE_DOCKER_EGRESS_ALLOWLIST"
  fi
  if [ -z "$f" ]; then
    echo "claude-docker: --egress-allowlist needs a file: pass --egress-allowlist=FILE or set CLAUDE_DOCKER_EGRESS_ALLOWLIST" >&2
    for ws in ${WORKSPACES[@]+"${WORKSPACES[@]}"}; do
      if [ -f "$ws" ]; then
        echo "claude-docker: '$ws' is a file, taken as a workspace; write --egress-allowlist=FILE, with '='" >&2
        break
      fi
    done
    exit 1
  fi
  read_host_file "$f" "$src"
  egress_allowlist_file="$HOST_FILE_PATH"
  if ! egress_allowlist_sha256=$(printf '%s' "$HOST_FILE_CONTENT" | sha256_stdin); then
    echo "claude-docker: --egress-allowlist needs sha256sum or shasum to hash the allowlist for the evidence; neither is on PATH" >&2
    exit 1
  fi
  parse_allowlist "$egress_allowlist_file"
  if [ "$WITH_GH" = "1" ] && [ -n "${CLAUDE_DOCKER_GH_POLICY:-}" ]; then
    read_host_file "$CLAUDE_DOCKER_GH_POLICY" CLAUDE_DOCKER_GH_POLICY
    GH_POLICY_CONTENT="$HOST_FILE_CONTENT" GH_POLICY_READ=1
  fi
  if [ "$WITH_GLAB" = "1" ] && [ -n "${CLAUDE_DOCKER_GLAB_POLICY:-}" ]; then
    read_host_file "$CLAUDE_DOCKER_GLAB_POLICY" CLAUDE_DOCKER_GLAB_POLICY
    GLAB_POLICY_CONTENT="$HOST_FILE_CONTENT" GLAB_POLICY_READ=1
  fi
}

# --egress-allowlist, once the runtime and the tokens are known and before
# any container resource exists. The --gh / --glab sidecar sits on the
# agent's internal network and the agent's /etc/hosts points their hosts at
# it, so a client that ignores the proxy env reaches it without squid: its
# hosts must be on the list. Same condition as start_auth_sidecar, which sets
# the *_SIDECAR_ACTIVE flags only later. The DNS probe's passing codes are
# verified on docker only (egress_dns_probe). The --secrets hosts are served
# the same way, so they must be on the list too.
check_allowlist_session() {
  local missing="" h
  [ "$WITH_EGRESS_ALLOWLIST" = "1" ] || return 0
  if [ "$RUNTIME" != "docker" ]; then
    echo "claude-docker: --egress-allowlist runs on docker only for now: its DNS check isn't verified on $RUNTIME" >&2
    exit 1
  fi
  if [ "$WITH_GH" = "1" ] && [ -n "$GH_HOST_TOKEN" ]; then
    for h in github.com api.github.com uploads.github.com; do
      allowlist_covers "$h" || missing="${missing:+$missing }$h"
    done
  fi
  if [ "$WITH_GLAB" = "1" ] && [ -n "$GLAB_HOST_TOKEN" ]; then
    h=$(printf '%s' "${GLAB_PROXY_HOST%:*}" | tr '[:upper:]' '[:lower:]')
    allowlist_covers "$h" || missing="${missing:+$missing }$h"
  fi
  for h in ${SECRET_HOSTS[@]+"${SECRET_HOSTS[@]}"}; do
    allowlist_covers "$h" || missing="${missing:+$missing }$h"
  done
  if [ -n "$missing" ]; then
    echo "claude-docker: --egress-allowlist: the --gh / --glab / --secrets auth-proxy sidecar reaches these hosts without the egress proxy, so they must be in $egress_allowlist_file: $missing" >&2
    exit 1
  fi
}

# Refuse CLAUDE_DOCKER_SECRET_$1 with reason $2. The message names the
# variable and the rule, never the value: someone who wrote the key itself
# where a variable name belongs would otherwise see it echoed.
secret_fail() {
  echo "claude-docker: --secrets: CLAUDE_DOCKER_SECRET_$1 $2" >&2
  exit 1
}

# The name of every CLAUDE_DOCKER_SECRET_* variable in the environment, sorted.
# From env, not compgen -e: bash keeps a name that is no shell identifier
# (CLAUDE_DOCKER_SECRET_MY-KEY) out of its variables, so compgen would skip
# it and the session would start without that secret, with no message.
secret_var_names() {
  local kv
  while IFS= read -r -d '' kv; do
    case "$kv" in CLAUDE_DOCKER_SECRET_*) printf '%s\n' "${kv%%=*}" ;; esac
  done < <(env -0) | LC_ALL=C sort
}

# The host environment as main() found it, one NAME=value per element, taken
# before any other code runs. Read at lookup time instead, a local of run.sh
# with the same name as an exported variable would hide its value from env.
snapshot_host_env() {
  _CD_HOST_ENV=()
  while IFS= read -r -d '' _cd_kv; do
    _CD_HOST_ENV+=("$_cd_kv")
  done < <(env -0)
}

# The value of NAME in the host environment, or nothing. Not ${!NAME}: indirect
# expansion also reads run.sh's own variables (a local named host, say), so a
# name the user never exported would pass as set.
host_env_value() {
  local kv i=0
  while [ "$i" -lt "${#_CD_HOST_ENV[@]}" ]; do
    kv="${_CD_HOST_ENV[$i]}"
    case "$kv" in "$1="*) printf '%s' "${kv#"$1="}"; return 0 ;; esac
    i=$((i + 1))
  done
  return 1
}

# --secrets: read every exported CLAUDE_DOCKER_SECRET_<NAME> into the SECRET_*
# arrays, or exit 1. The value is '<host>[:port] <scheme> <spec>':
#   bearer VAR              Authorization: Bearer $VAR
#   basic USERVAR:VAR       Authorization: Basic base64($USERVAR:$VAR)
#   header=Header-Name VAR  Header-Name: $VAR
# Host environment only, so a workspace can't bind a key to a host of its
# choosing. NAME, the host and the header name end up in the sidecar's config
# and in --add-host, so their grammars are the injection defence too. Checked
# before runtime detection: a bad value aborts with nothing to undo. A host
# --glab proxies is known only after token discovery (check_secret_session).
parse_secret_sites() {
  local var name f host port scheme header keyvar uservar i j n
  local ident='^[A-Za-z_][A-Za-z0-9_]*$'
  local want="it must be '<host>[:port] <scheme> <spec>', with bearer VAR, basic USERVAR:VAR or header=Header-Name VAR, where VAR names the variable that holds the key"
  SECRET_NAMES=() SECRET_HOSTS=() SECRET_PORTS=() SECRET_SCHEMES=() SECRET_HEADERS=() SECRET_VARS=() SECRET_USERVARS=()
  while IFS= read -r var; do
    name="${var#CLAUDE_DOCKER_SECRET_}"
    if ! [[ $name =~ ^[A-Z0-9_]+$ ]]; then
      # %q: the name is from the environment, and may hold anything but =.
      printf 'claude-docker: --secrets: %q is not a valid name; after CLAUDE_DOCKER_SECRET_ only A-Z, 0-9 and _ may follow\n' "$var" >&2
      exit 1
    fi
    # Split on blanks and newlines alike; read returns 1 at the end of input.
    f=()
    read -r -d '' -a f <<<"${!var}" || true
    [ "${#f[@]}" -eq 3 ] || secret_fail "$name" "does not have three fields; $want"
    host="${f[0]}" scheme="${f[1]}" keyvar="${f[2]}" uservar="" header=Authorization
    case "$scheme" in
      bearer) ;;
      basic)
        case "$keyvar" in
          *:*) uservar="${keyvar%%:*}" keyvar="${keyvar#*:}" ;;
          *) secret_fail "$name" "uses basic without USERVAR:VAR; $want" ;;
        esac
        [[ $uservar =~ $ident ]] || secret_fail "$name" "names a user variable that is not a variable name; $want"
        # Forwarded by bare name after the --gh / --glab / --api placeholders
        # are set, so one of their token variables here would put the real
        # token in the agent container.
        case "$uservar" in GH_TOKEN | GITHUB_TOKEN | GITLAB_TOKEN | ANTHROPIC_API_KEY | ANTHROPIC_AUTH_TOKEN)
          secret_fail "$name" "names $uservar as the user variable, which holds a credential; the user variable is forwarded into the session as it is" ;;
        esac ;;
      header=*)
        header="${scheme#header=}" scheme=header
        [[ $header =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] \
          || secret_fail "$name" "has a header name with characters other than letters, digits and -; $want" ;;
      *) secret_fail "$name" "has an unknown scheme; $want" ;;
    esac
    [[ $keyvar =~ $ident ]] || secret_fail "$name" "names a key variable that is not a variable name; $want"
    case "$host" in
      [Hh][Tt][Tt][Pp]://*) secret_fail "$name" "names an http:// URL; the auth proxy forwards over https only, so write the host as <host>[:port]" ;;
      *://* | */*) secret_fail "$name" "names a URL; write the host as <host>[:port], without a scheme or path" ;;
      *\[* | *:*:*) secret_fail "$name" "names an IP address, which the auth proxy can't intercept by name; use a hostname" ;;
    esac
    port=""
    case "$host" in *:*) port="${host##*:}" host="${host%:*}" ;; esac
    # tr, not ${,,}, for bash 3.2; after the split, so the port check below
    # sees the field as written.
    host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
    # The allowlist's grammar. A model provider's host is reported further
    # down, after the port.
    check_hostname "$host" || case "$HOST_ERR" in
      grammar) secret_fail "$name" "has a host that is not a hostname with an optional :port" ;;
      ip) secret_fail "$name" "names an IP address, which the auth proxy can't intercept by name; use a hostname" ;;
    esac
    if [ -n "$port" ] || [ "${f[0]%:}" != "${f[0]}" ]; then
      check_port "$port" || secret_fail "$name" "has an invalid port (1-65535)"
      port=$PORT_NUM
      [ "$port" = 443 ] && port=""
    fi
    # Caddy reads port 80 as plain HTTP and rejects the https upstream built
    # from it, after the network and the sidecar exist.
    [ "$port" != 80 ] || secret_fail "$name" "uses port 80, which is the plain HTTP port; the auth proxy forwards over https only, so use the API's https port"
    # The whole value has passed the grammar: from here a message may print
    # the host.
    [ "$host" != localhost ] || secret_fail "$name" "names localhost, which must keep resolving to the container itself"
    [ "$HOST_ERR" != provider ] \
      || secret_fail "$name" "names a model provider's host ($host), which would capture Claude Code's own login; use --api for a model endpoint"
    if [ "$WITH_GH" = "1" ]; then
      case "$host" in github.com | api.github.com | uploads.github.com)
        secret_fail "$name" "names $host, which --gh already proxies; drop one of the two" ;;
      esac
    fi
    if [ "$WITH_API" = "1" ]; then
      [ "$host" != claude-docker-api-proxy ] || secret_fail "$name" "names $host, which --api already proxies"
      # Caddy can't serve TLS and plain HTTP on one port.
      [ "$port" != 8080 ] || secret_fail "$name" "uses port 8080, which collides with the --api proxy port; use --api-direct, or another port"
    fi
    [ -n "$(host_env_value "$keyvar")" ] || secret_fail "$name" "names a key variable that is unset or empty (it takes the variable's name, not the key)"
    if [ "$scheme" = basic ]; then
      [ -n "$(host_env_value "$uservar")" ] || secret_fail "$name" "names a user variable that is unset or empty"
      case "$(host_env_value "$uservar")" in *:*) secret_fail "$name" "names a user variable whose value contains ':', which Basic auth can't carry" ;; esac
    fi
    SECRET_NAMES+=("$name") SECRET_HOSTS+=("$host") SECRET_PORTS+=("$port") SECRET_SCHEMES+=("$scheme")
    SECRET_HEADERS+=("$header") SECRET_VARS+=("$keyvar") SECRET_USERVARS+=("$uservar")
  done < <(secret_var_names)
  n=${#SECRET_NAMES[@]}
  if [ "$n" -eq 0 ]; then
    echo "claude-docker: --secrets: no CLAUDE_DOCKER_SECRET_<NAME> variable is set, so no key is proxied" >&2
    return 0
  fi
  # --add-host redirects a hostname as a whole, so one host takes one secret,
  # whatever the port. A user variable goes into the agent container as it
  # is, so it may not be the variable that holds any secret's key.
  i=0
  while [ "$i" -lt "$n" ]; do
    j=0
    while [ "$j" -lt "$n" ]; do
      if [ "$j" -lt "$i" ] && [ "${SECRET_HOSTS[$j]}" = "${SECRET_HOSTS[$i]}" ]; then
        secret_fail "${SECRET_NAMES[$i]}" "names ${SECRET_HOSTS[$i]}, which CLAUDE_DOCKER_SECRET_${SECRET_NAMES[$j]} already has; one host takes one secret"
      fi
      if [ -n "${SECRET_USERVARS[$i]}" ] && [ "${SECRET_USERVARS[$i]}" = "${SECRET_VARS[$j]}" ]; then
        secret_fail "${SECRET_NAMES[$i]}" "names a user variable that holds the key of CLAUDE_DOCKER_SECRET_${SECRET_NAMES[$j]}; the user variable is forwarded into the session as it is"
      fi
      j=$((j + 1))
    done
    i=$((i + 1))
  done
}

# --secrets, once the tokens are known and before any container resource
# exists: the host --glab proxies comes out of token discovery, and by now
# ENV_ARGS holds every variable another opt-in forwards by bare name. A key
# variable among those would reach the agent container next to its
# placeholder.
check_secret_session() {
  local i=0 n=${#SECRET_NAMES[@]} a glab
  [ "$n" -gt 0 ] || return 0
  glab=$(printf '%s' "${GLAB_PROXY_HOST%%:*}" | tr '[:upper:]' '[:lower:]')
  while [ "$i" -lt "$n" ]; do
    if [ "$WITH_GLAB" = "1" ] && [ -n "$GLAB_HOST_TOKEN" ] && [ "${SECRET_HOSTS[$i]}" = "$glab" ]; then
      secret_fail "${SECRET_NAMES[$i]}" "names ${SECRET_HOSTS[$i]}, which --glab already proxies; drop one of the two"
    fi
    for a in ${ENV_ARGS[@]+"${ENV_ARGS[@]}"}; do
      if [ "$a" = "${SECRET_VARS[$i]}" ]; then
        secret_fail "${SECRET_NAMES[$i]}" "names a key variable that another flag forwards into the session ($a); drop that flag, or keep the key in a variable of its own"
      fi
    done
    i=$((i + 1))
  done
  return 0
}

validate_opts() {
  # --gh (auth-proxy sidecar) and --gh-direct (legacy forwarding) are mutually
  # exclusive strategies for the same credential — picking one silently would
  # hide the other's risk profile from the user, so reject the combination
  # outright (same exit style as the unknown-flag case above).
  if [ "$WITH_GH" = "1" ] && [ "$WITH_GH_DIRECT" = "1" ]; then
    echo "claude-docker: --gh and --gh-direct are mutually exclusive — pick the auth-proxy sidecar (--gh) or legacy token forwarding (--gh-direct)" >&2
    exit 1
  fi
  if [ "$WITH_GLAB" = "1" ] && [ "$WITH_GLAB_DIRECT" = "1" ]; then
    echo "claude-docker: --glab and --glab-direct are mutually exclusive — pick the auth-proxy sidecar (--glab) or direct token forwarding (--glab-direct)" >&2
    exit 1
  fi
  if [ "$WITH_API" = "1" ] && [ "$WITH_API_DIRECT" = "1" ]; then
    echo "claude-docker: --api and --api-direct are mutually exclusive — pick the auth-proxy sidecar (--api) or direct forwarding (--api-direct)" >&2
    exit 1
  fi

  case "${CLAUDE_DOCKER_WORKTREE_GITDIR:-ask}" in
    ask | ro | off) ;;
    *)
      echo "claude-docker: CLAUDE_DOCKER_WORKTREE_GITDIR must be ask, ro or off, not '$CLAUDE_DOCKER_WORKTREE_GITDIR'" >&2
      exit 1 ;;
  esac

  # --api without a gateway token would let Claude Code send the volume's claude.ai
  # OAuth token to ANTHROPIC_BASE_URL as its bearer. Empty counts as unset, so a
  # failed `$(helper)` / `op read` stops here too.
  if { [ "$WITH_API" = "1" ] || [ "$WITH_API_DIRECT" = "1" ]; } \
     && [ -z "${ANTHROPIC_AUTH_TOKEN:-}" ] && [ -z "${ANTHROPIC_API_KEY:-}" ]; then
    echo "claude-docker: --api needs ANTHROPIC_AUTH_TOKEN or ANTHROPIC_API_KEY set (non-empty); without one, Claude Code sends your claude.ai OAuth token to the gateway" >&2
    exit 1
  fi

  # --az private CA, e.g. for an on-prem Azure DevOps Server. Its own variable, not
  # the host's REQUESTS_CA_BUNDLE, since that is often set for unrelated reasons
  # and this CA ends up trusted for all TLS in the container. It is mounted and
  # installed below rather than forwarded. A set-but-missing path is fatal:
  # skipping it would fail later at the first TLS handshake.
  if [ "$WITH_AZ" = "1" ] && [ -n "${CLAUDE_DOCKER_AZ_CA:-}" ] && [ ! -f "$CLAUDE_DOCKER_AZ_CA" ]; then
    echo "claude-docker: CLAUDE_DOCKER_AZ_CA '$CLAUDE_DOCKER_AZ_CA' is not a file" >&2
    exit 1
  fi

  # --gh sidecar policy. A set-but-unreadable path is fatal, like the CA paths:
  # staging an empty policy instead would run the sidecar without the
  # restrictions the user asked for.
  if [ "$WITH_GH" = "1" ] && [ -n "${CLAUDE_DOCKER_GH_POLICY:-}" ] \
     && { [ ! -f "$CLAUDE_DOCKER_GH_POLICY" ] || [ ! -r "$CLAUDE_DOCKER_GH_POLICY" ]; }; then
    echo "claude-docker: CLAUDE_DOCKER_GH_POLICY '$CLAUDE_DOCKER_GH_POLICY' is not a readable file" >&2
    exit 1
  fi
  if [ "$WITH_GLAB" = "1" ] && [ -n "${CLAUDE_DOCKER_GLAB_POLICY:-}" ] \
     && { [ ! -f "$CLAUDE_DOCKER_GLAB_POLICY" ] || [ ! -r "$CLAUDE_DOCKER_GLAB_POLICY" ]; }; then
    echo "claude-docker: CLAUDE_DOCKER_GLAB_POLICY '$CLAUDE_DOCKER_GLAB_POLICY' is not a readable file" >&2
    exit 1
  fi

  # --api proxies to ANTHROPIC_BASE_URL, so it has to be a URL the sidecar can
  # split into origin and path prefix.
  if [ "$WITH_API" = "1" ] && [ -n "${ANTHROPIC_BASE_URL:-}" ]; then
    case "$ANTHROPIC_BASE_URL" in
      http://?* | https://?*) ;;
      *) echo "claude-docker: --api: ANTHROPIC_BASE_URL '$ANTHROPIC_BASE_URL' must start with http:// or https://" >&2; exit 1 ;;
    esac
  fi

  # Static host:ip entries for networks without DNS for the forges: the runtime
  # regenerates /etc/hosts at start, so --add-host is the only way in. Checked
  # here so a typo fails now, not as a resolution error mid-session.
  local entry
  IFS=, read -ra ADD_HOSTS <<<"${CLAUDE_DOCKER_ADD_HOSTS:-}"
  for entry in ${ADD_HOSTS[@]+"${ADD_HOSTS[@]}"}; do
    if ! [[ "$entry" =~ ^[A-Za-z0-9.-]+:[0-9A-Fa-f.:]+$ ]]; then
      echo "claude-docker: CLAUDE_DOCKER_ADD_HOSTS entry '$entry' is not host:ip" >&2
      exit 1
    fi
  done
  # --egress-lock: every connection goes through a logging squid sidecar,
  # except requests to the auth-proxy sidecar's fixed upstreams that skip the
  # proxy env (see api-egress-policy), and model traffic may reach only the
  # configured endpoint. Its own opt-in, not part of --api, because most
  # gateway users don't need the sidecar or a log of every connection; it needs
  # --api or --api-direct for the endpoint and token forwarding. Under --api
  # the model traffic goes agent → squid → auth-proxy sidecar → endpoint, so
  # the endpoint below is the sidecar's upstream. Everything else stays open:
  # only model traffic has to stay in the EU, and an allowlist of every
  # git/npm/pypi host would be a list each user maintains. Teams that need a
  # deny-all list opt in to it separately (--egress-allowlist, below), so a
  # file appearing on disk never changes what --egress-lock does. The endpoint must be
  # set: unset, Claude Code talks to api.anthropic.com, which the lock refuses.
  # Checked before runtime detection, so a bad value aborts with nothing to
  # undo.
  if [ "$WITH_EGRESS_LOCK" = "1" ] && [ "$WITH_API" != "1" ] && [ "$WITH_API_DIRECT" != "1" ]; then
    echo "claude-docker: --egress-lock needs --api or --api-direct (it locks model traffic to the --api endpoint)" >&2
    exit 1
  fi
  if [ "$WITH_EGRESS_LOCK" = "1" ]; then
    local p
    if [ -z "${ANTHROPIC_BASE_URL:-}" ]; then
      echo "claude-docker: --egress-lock needs ANTHROPIC_BASE_URL (your model gateway); without it Claude Code calls api.anthropic.com, which --egress-lock blocks" >&2
      exit 1
    fi
    # ANTHROPIC_BASE_URL is scheme://[userinfo@]host[:port][/path][?query].
    # The host and port are written into the squid config, so both must pass
    # a validator first. No port means the scheme's default. A newline the
    # command substitution strips is refused by the URL check below.
    egress_api_host=$(url_authority "$ANTHROPIC_BASE_URL")
    egress_api_host="${egress_api_host##*@}"
    egress_api_port=""
    case "$egress_api_host" in *:*) egress_api_port="${egress_api_host##*:}" ;; esac
    egress_api_host="${egress_api_host%:*}"
    if [ "${#egress_api_host}" -gt 253 ] || ! [[ $egress_api_host =~ ^([A-Za-z0-9-]+\.)*[A-Za-z0-9-]+$ ]]; then
      printf 'claude-docker: ANTHROPIC_BASE_URL host %q is not a valid hostname or IPv4 address\n' "$egress_api_host" >&2
      exit 1
    fi
    if [ -z "$egress_api_port" ]; then
      case "$ANTHROPIC_BASE_URL" in [Hh][Tt][Tt][Pp]://*) egress_api_port=80 ;; *) egress_api_port=443 ;; esac
    fi
    if ! [[ $egress_api_port =~ ^[0-9]{1,5}$ ]] || [ "$((10#$egress_api_port))" -lt 1 ] || [ "$((10#$egress_api_port))" -gt 65535 ]; then
      printf 'claude-docker: ANTHROPIC_BASE_URL port %q is not a port number (1-65535)\n' "$egress_api_port" >&2
      exit 1
    fi
    egress_api_port=$((10#$egress_api_port))
    # Hostnames are case-insensitive, and so is squid's dstdomain: without
    # this, Api.Anthropic.com passes the check below and the endpoint allow
    # then admits provider traffic. After the validator, so the command
    # substitution can't strip a newline out of an invalid value; tr, not
    # ${,,}, for bash 3.2.
    egress_api_host=$(printf '%s' "$egress_api_host" | tr '[:upper:]' '[:lower:]')
    for p in $EGRESS_MODEL_PROVIDERS; do
      case "$egress_api_host" in "${p#.}"|*"$p")
        echo "claude-docker: --egress-lock blocks model providers' own hosts, and ANTHROPIC_BASE_URL points at one ('$egress_api_host') — set it to your gateway" >&2
        exit 1 ;;
      esac
    done
    # The whole URL is written into the container's managed settings (JSON):
    # RFC 3986 characters only (no IPv6 brackets: the host check above
    # refuses those already), so no quote, backslash or control character
    # needs escaping. In a variable: a quoted regex would match literally.
    p='^[A-Za-z0-9._~:/?#@!$&()*+,;=%-]+$'
    if ! [[ $ANTHROPIC_BASE_URL =~ $p ]]; then
      printf 'claude-docker: ANTHROPIC_BASE_URL %q has characters a URL may not contain\n' "$ANTHROPIC_BASE_URL" >&2
      exit 1
    fi
  fi
  if [ "$WITH_EGRESS_ALLOWLIST" = "1" ]; then
    validate_allowlist
  fi
  if [ "$WITH_SECRETS" = "1" ]; then
    parse_secret_sites
  fi
}

select_runtime() {
  # Select the container runtime AFTER flag parsing: `-h`/`--help` is handled in
  # the loop above and has already exited 0 by now, so this never blocks help on
  # an engine-less host; and a real run on such a host fails here — before any
  # mktemp/cp staging below. CLAUDE_DOCKER_RUNTIME is the canonical override (works
  # in scripts/CI/editors/non-interactive shells); empty means auto-detect.
  RUNTIME="${CLAUDE_DOCKER_RUNTIME:-}"
  # Allowlist the override — it names the binary invoked as `"$RUNTIME" run` at the
  # end of this script, so we must never hand `run …` to an arbitrary on-PATH
  # binary. Empty is allowed and means "auto-detect".
  case "$RUNTIME" in
    ""|docker|podman) ;;
    *) echo "claude-docker: CLAUDE_DOCKER_RUNTIME must be 'docker' or 'podman', got '$RUNTIME'" >&2; exit 1 ;;
  esac
  if [ -z "$RUNTIME" ]; then
    if   command -v docker >/dev/null 2>&1; then RUNTIME=docker
    elif command -v podman >/dev/null 2>&1; then RUNTIME=podman
    else echo "claude-docker: no container runtime found — install docker or podman, or set CLAUDE_DOCKER_RUNTIME" >&2; exit 1
    fi
  elif ! command -v "$RUNTIME" >/dev/null 2>&1; then
    echo "claude-docker: requested runtime '$RUNTIME' not found on PATH" >&2; exit 1
  fi
}

# Seconds a running sidecar from another host (or PID namespace) must be old
# before the prune may treat it as orphaned (see reap_orphaned_sidecars).
ORPHAN_GRACE=1800

# Which PID space this shell's $$ lives in, so a PID check is only trusted
# from the same one. Same host name doesn't mean same PIDs: WSL2 distros and
# Git Bash on one Windows machine all report the Windows host name. Linux
# (WSL included): the PID namespace inode. Git Bash / MSYS / Cygwin: a hash of
# the installation root, since each installation keeps its own PID table.
# Elsewhere (macOS) one PID space per host: 0.
pid_ns() {
  local ns
  ns=$(readlink "/proc/$$/ns/pid" 2>/dev/null) || ns=""
  # cygpath, not a `uname -s` match: MSYS2 names that after $MSYSTEM
  # (UCRT64_NT-…, CLANGARM64_NT-…), and only MSYS and Cygwin ship cygpath.
  if [ -z "$ns" ] && command -v cygpath >/dev/null 2>&1; then
    ns=$(cygpath -m / 2>/dev/null | cksum) || ns=""
  fi
  ns=${ns//[!0-9]/}
  printf '%s' "${ns:-0}"
}

prune_stale_auth_proxy() {
  local stale_prefix stale_cid stale_nid
  # Best-effort prune of auth-proxy resources stranded by a prior run.sh that
  # died before its EXIT trap could run — the trap installed below (right after
  # this session's own stage dir exists) is the primary teardown path; this is
  # only insurance. Containers: stopped ones (exited/created/dead) go once no
  # agent is attached (remove_stopped_sidecar); running ones only when
  # reap_orphaned_sidecars can tell their session is gone. Networks: removal of an in-use network fails and is
  # swallowed, so live sessions are safe; an empty network belonging to a
  # session inside its create→sidecar-run window can race and lose, which fails
  # that session closed with a clear error — rare, safe, retry succeeds. Every
  # failure here is swallowed: a stale resource that resists removal must never
  # abort this run.
  # claude-gh-* is the pre-rename prefix (the sidecar served only --gh then);
  # swept too so strays from an older version still get cleaned up. The
  # --egress-lock proxy (claude-egress-proxy-*, claude-egress-* networks)
  # follows the same rules.
  for stale_prefix in claude-auth claude-gh claude-egress; do
    "$RUNTIME" ps -aq --filter "name=^$stale_prefix-proxy-" \
        --filter "status=exited" --filter "status=created" --filter "status=dead" \
        2>/dev/null | while IFS= read -r stale_cid; do
      [ -z "$stale_cid" ] && continue
      remove_stopped_sidecar "$stale_cid" || true
    done || true
    reap_orphaned_sidecars "$stale_prefix" || true
    "$RUNTIME" network ls -q --filter "name=^$stale_prefix-" 2>/dev/null | while IFS= read -r stale_nid; do
      [ -z "$stale_nid" ] && continue
      "$RUNTIME" network rm "$stale_nid" >/dev/null 2>&1 || true
    done || true
  done
}

# Succeed when a container other than a session sidecar is attached to one of
# networks $@, or when that can't be told: either way the session may be live.
sidecar_in_use() {
  local net names n
  for net in "$@"; do
    names=$("$RUNTIME" ps -a --filter "network=$net" --format '{{.Names}}' 2>/dev/null) || return 0
    for n in $names; do
      case "$n" in
        claude-auth-proxy-*|claude-gh-proxy-*|claude-egress-proxy-*) ;;
        *) return 0 ;;
      esac
    done
  done
  return 1
}

# Inspect sidecar $1 as name|started|owner|log label|networks. |-separated: a
# missing label leaves its field empty instead of shifting the rest.
# shellcheck disable=SC2016  # Go template, not shell
sidecar_info() {
  "$RUNTIME" inspect --format '{{.Name}}|{{index .Config.Labels "claude-docker.started"}}|{{index .Config.Labels "claude-docker.owner"}}|{{index .Config.Labels "claude-docker.log"}}|{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$1" 2>/dev/null
}

# Remove stopped sidecar $1 unless its session may still be open (#317 review).
# A sidecar that crashed mid-session is stopped while its agent is still
# attached; removing it would lose the crash report and, for an egress proxy,
# the session's log. The owner PID is not used: a stopped container outlives
# reboots, after which PIDs are reused. A labelled egress proxy's log is saved
# first, as for a running orphan; one whose log can't be saved is kept.
remove_stopped_sidecar() {
  local cid="$1" info name started owner log nets
  info=$(sidecar_info "$cid") || return 0
  IFS='|' read -r name started owner log nets <<<"$info"
  name=${name#/}
  # shellcheck disable=SC2086  # nets is a space-separated list
  [ -z "$nets" ] || ! sidecar_in_use $nets || return 0
  case "$name" in
    claude-egress-proxy-*) [ -z "$log" ] || save_orphan_egress_log "$cid" "$name" "$log" || return 0 ;;
  esac
  "$RUNTIME" rm -f "$cid" >/dev/null 2>&1 || true
}

# Remove running <prefix>-proxy-* sidecars whose session is gone (#9). A
# hard-killed run.sh never runs its EXIT trap, and its auth-proxy sidecar
# would otherwise hold the real credentials indefinitely. Age alone is no
# signal (sessions run for days), and neither is attachment alone: the agent
# joins the network last, after image pulls and the egress image build. So a
# sidecar goes only when
#   - nothing but session sidecars is attached to any of its networks, and
#   - the run.sh that started it (claude-docker.owner=<host>:<pid ns>:<pid>)
#     shares this host and PID namespace and is no longer running, or, owned
#     from elsewhere, it started (claude-docker.started) over ORPHAN_GRACE ago.
# Unlabelled sidecars (older versions) are left alone. Any lookup that fails
# keeps the sidecar: a wrong removal cuts a live session off mid-flight. An
# egress proxy's log is the session's evidence: it is saved first
# (save_orphan_egress_log), and a proxy whose log can't be saved is kept.
reap_orphaned_sidecars() {
  local prefix="$1" cid info name started owner log nets now here pid
  now=$(date +%s)
  here="$(uname -n 2>/dev/null):$(pid_ns)"
  "$RUNTIME" ps -q --filter "name=^$prefix-proxy-" --filter "status=running" 2>/dev/null |
    while IFS= read -r cid; do
      [ -n "$cid" ] || continue
      # Docker prefixes .Name with /, podman doesn't.
      info=$(sidecar_info "$cid") || continue
      IFS='|' read -r name started owner log nets <<<"$info"
      name=${name#/}
      [[ $started =~ ^[0-9]{1,10}$ ]] || continue
      [[ $owner =~ ^[^:[:space:]]+:[0-9]+:[0-9]+$ ]] || continue
      [ -n "$nets" ] || continue
      # shellcheck disable=SC2086  # nets is a space-separated list
      ! sidecar_in_use $nets || continue
      pid="${owner##*:}"
      if [ "${owner%:*}" = "$here" ]; then
        # kill -0 fails with EPERM for another user's live process; ps -p
        # still sees it.
        if kill -0 "$pid" 2>/dev/null || ps -p "$pid" >/dev/null 2>&1; then continue; fi
      else
        [ $((now - started)) -gt "$ORPHAN_GRACE" ] || continue
      fi
      case "$name" in
        claude-egress-proxy-*) save_orphan_egress_log "$cid" "$name" "$log" || continue ;;
      esac
      if "$RUNTIME" rm -f "$cid" >/dev/null 2>&1; then
        echo "claude-docker: removed ${name:-$cid}, left running by a session whose run.sh was killed" >&2
      fi
    done
}

# Save the log of orphaned egress proxy $1 ($2 its name) as
# $EGRESS_LOG_DIR/<$3>.log, the base name its session would have used
# (claude-docker.log label; beside the .conf under --egress-allowlist). Same
# format as egress_save_log: stdout only, squid's access log. There is no
# .meta, which only the EXIT trap writes; an existing .log is kept and this one
# becomes .orphan.log. Written to a temp file and renamed, so a failed copy
# leaves nothing under the session's name. Fails, so the proxy is kept, when
# the label is unusable or the copy fails: losing the evidence is worse than a
# proxy that holds no secret staying up.
save_orphan_egress_log() {
  local cid="$1" name="$2" base="$3" old_umask tmp="" rc=0
  [[ $base =~ ^[0-9]{8}T[0-9]{6}Z-[A-Za-z0-9]+$ ]] || return 1
  base="$EGRESS_LOG_DIR/$base"
  [ ! -e "$base.log" ] || base="$base.orphan"
  old_umask=$(umask)
  umask 077
  { mkdir -p "$EGRESS_LOG_DIR" && chmod 700 "$EGRESS_LOG_DIR" \
    && tmp=$(mktemp "$EGRESS_LOG_DIR/.orphan.XXXXXX") \
    && "$RUNTIME" logs "$cid" >"$tmp" 2>/dev/null \
    && mv -f "$tmp" "$base.log"; } 2>/dev/null || rc=1
  umask "$old_umask"
  if [ "$rc" != 0 ]; then
    [ -z "$tmp" ] || rm -f "$tmp"
    echo "claude-docker: kept ${name:-$cid}, left by a session that ended without cleanup: its egress log could not be saved to $base.log" >&2
    return 1
  fi
  echo "claude-docker: saved the egress log of ${name:-$cid} (its session ended without cleanup) to $base.log" >&2
}

detect_msys() {
  # Git Bash / MSYS / Cygwin on Windows rewrites POSIX-looking argv into Windows
  # paths before the native docker.exe/podman.exe sees them, corrupting the
  # container-side paths we pass verbatim (/workspaces/<name>, -w, --add-dir,
  # /root/..., /run/...) into e.g. "\Program Files\Git\workspaces\...". Disable
  # that argv conversion; the host bind-mount *sources* that legitimately need
  # Windows form are translated by hostpath() below, since the shell no longer will.
  IS_MSYS=0
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) IS_MSYS=1 ;;
  esac
  if [ "$IS_MSYS" = "1" ]; then
    export MSYS2_ARG_CONV_EXCL='*'   # MSYS2 / newer Git Bash
    export MSYS_NO_PATHCONV=1        # older Git-for-Windows
  fi

  # Windows keeps per-user app config under %APPDATA% (e.g. terraform.d, pip,
  # uv, glab-cli), not ~/.config. APPDATA arrives in Windows form
  # (C:\Users\...\AppData\Roaming); convert it to the POSIX form the shell's own
  # [ -f ] / [ -d ] tests expect. Empty off-MSYS, so every %APPDATA% lookup
  # is skipped on Linux/macOS.
  APPDATA_DIR=""
  if [ "$IS_MSYS" = "1" ] && [ -n "${APPDATA:-}" ] && command -v cygpath >/dev/null 2>&1; then
    APPDATA_DIR=$(cygpath -u "$APPDATA")
  fi

  # Identity the entrypoint drops to. On Windows there is no POSIX ownership to
  # preserve: Git Bash's id -u/-g are synthetic SID-derived values (e.g. 197609)
  # that fall outside rootless podman's 65536-ID subordinate range, and NTFS bind
  # mounts show every file as container root anyway. Use the conventional first
  # user UID instead — still non-root, so the privilege drop is unchanged.
  if [ "$IS_MSYS" = "1" ]; then
    HOST_UID=1000
    HOST_GID=1000
    # Those same root-owned NTFS mounts would trip git's ownership check;
    # build_git_trust has the entrypoint trust every workspace on Windows.
  else
    HOST_UID=$(id -u)
    HOST_GID=$(id -g)
  fi
}

# Translate a host path to the form the native engine accepts as a bind-mount
# source. Under MSYS, cygpath -m turns /c/Users/foo into C:/Users/foo (drive
# letter + forward slashes, which docker/podman parse correctly). Off-MSYS (or
# if cygpath is somehow absent) it is the identity function, so the Linux/macOS
# argv is byte-for-byte unchanged from the hardcoded-docker behaviour.
hostpath() {
  if [ "$IS_MSYS" = "1" ] && command -v cygpath >/dev/null 2>&1; then
    cygpath -m "$1"
  else
    printf '%s' "$1"
  fi
}

# Reading host files a session can write. Every workspace is writable from the
# container, so a session can plant a symlink there, or swap one in while a
# later launch runs, to make that launch copy another host file (an SSH key, a
# cloud credential) into its container. [ -L ] then cp is not enough: the link
# can appear between the two. Below a starting directory the caller trusts,
# the helpers follow no link, and pin what they checked: each directory is
# entered and then checked to be the inode lstat named, so the shell's cwd
# holds it; each file is opened and then checked to be the inode lstat names.
# lstat of a link is the link's own inode, never its target's, so a swap at any
# point fails the check. Hard links are no way round it: the session can't name
# a host file outside its workspaces to link to. The starting directory and its
# parents are resolved normally; docs/security.md states what that leaves open.

# dev:inode of $1, following links (GNU stat, else BSD/macOS stat).
file_id() { stat -L -c '%d:%i' "$1" 2>/dev/null || stat -L -f '%d:%i' "$1" 2>/dev/null; }
# dev:inode of $1 itself (lstat).
link_id() { stat -c '%d:%i' "$1" 2>/dev/null || stat -f '%d:%i' "$1" 2>/dev/null; }
# macOS reports /dev/fd/N on the fdesc device with the file's inode, so there the
# open file is matched by inode alone; elsewhere by dev:inode. Set by init_shell.
FD_INODE_ONLY=0

# Process-wide settings, before anything else in main.
init_shell() {
  # An exported CDPATH makes `cd` to a relative directory print that directory
  # on stdout, which would land in the files staged from `( cd dir && cat … )`.
  unset CDPATH
  [ "$(uname -s 2>/dev/null)" = Darwin ] && FD_INODE_ONLY=1
  return 0
}

# Print ./$1, in the current directory, if it is a regular file and, once open,
# still the file lstat names. Opens it on fd 9 of the calling shell. A FIFO
# swapped in between the -f test and the open would block that open: a hang,
# not a leak, and bash has no portable non-blocking open.
cat_checked() {
  local fd id
  [ -f "./$1" ] && [ ! -L "./$1" ] || return 1
  exec 9<"./$1" || return 1
  if fd=$(file_id /dev/fd/9) && id=$(link_id "./$1") \
     && { [ "$fd" = "$id" ] || { [ "$FD_INODE_ONLY" = 1 ] && [ "${fd#*:}" = "${id#*:}" ]; }; }; then
    cat <&9
    fd=$?
  else
    fd=1
  fi
  exec 9<&-
  return "$fd"
}

# Print file $2, a relative path under directory $1, following no symlink in $2.
# $1 itself is resolved normally. Prints nothing and fails on any mismatch.
cat_nofollow() {
  (
    cd -- "$1" || exit 1
    rest=$2
    while :; do
      case $rest in
        */*)
          comp=${rest%%/*}
          rest=${rest#*/}
          id=$(link_id "./$comp") && cd "./$comp" && [ "$(file_id .)" = "$id" ] || exit 1
          ;;
        *) break ;;
      esac
    done
    cat_checked "$rest"
  ) 2>/dev/null
}

# Resolve one symlink hop the user made: print $1's target when $1 is a link
# whose target exists and is not itself a link, or $1 when it is no link.
# Further hops are refused, because the next link may sit in a workspace.
# Trailing slashes are stripped first ([ -L dir/ ] looks through a link), and a
# target ending in . or .. is refused.
one_hop() {
  local p=$1 t
  if [ -L "$p" ]; then
    t=$(readlink "$p") || return 1
    case $t in /*) ;; *) t="$(dirname "$p")/$t" ;; esac
    while :; do
      case $t in
        / | *[!/]) break ;;
        *) t=${t%/} ;;
      esac
    done
    case /$t in */. | */..) return 1 ;; esac
    [ -L "$t" ] && return 1
    p=$t
  fi
  [ -e "$p" ] || return 1
  printf '%s\n' "$p"
}

# True when symlink target $1, in a directory $2 levels below a copy root,
# resolves inside that root: relative, leading ../ only (at most $2 of them),
# then plain names. A .. after a name could climb out through another link.
link_stays_inside() {
  local l=$1 up=$2
  case $l in /* | '') return 1 ;; esac
  while :; do
    case $l in
      ../*) [ "$up" -gt 0 ] || return 1; up=$((up - 1)); l=${l#../} ;;
      ..) [ "$up" -gt 0 ]; return ;;
      *) break ;;
    esac
  done
  case "/$l/" in */../* | */./*) return 1 ;; esac
  return 0
}

# Copy directory $1 to $2 (absolute) without following links inside it. $3=1:
# links directly in $1 are the user's own (skills/foo -> ~/repos/x/skills/foo)
# and get one hop, into a fresh copy root. Otherwise a link is kept as a link
# only if it stays inside its copy root ($4 = depth below it); any other link
# is skipped with a warning. With $5 and $6 set, an absolute link to a path
# under host directory $5 is kept too, rewritten to the same path under $6
# (where $5 is mounted in the container). Relative $1 is entered from the
# current directory, which keeps the walk on the directories already checked.
# A directory that fails its identity check is skipped with a warning, never
# fatal: if a platform reports inodes differently, launch loses that item, not
# the session. A write error in $2 (disk full, EACCES) returns 2, so a caller
# can stop the launch rather than mount a partial copy; other failures return 1.
copy_tree_nofollow() {
  local src=$1 dest=$2 hop=$3 depth=$4 host_root=${5:-} ctr_root=${6:-} shown=$1 rc
  case $src in /*) ;; *) shown="$PWD/${src#./}" ;; esac
  mkdir -p "$dest" || return 2
  (
    if ! id=$(link_id "$src") || ! cd "$src" || [ "$(file_id .)" != "$id" ]; then
      echo "claude-docker: skipping $shown: it is a link now, or changed while being copied" >&2
      exit 1
    fi
    for e in ./* ./.[!.]* ./..?*; do
      [ -e "$e" ] || [ -L "$e" ] || continue
      n=${e#./}
      # A skill linked from a repo root would otherwise carry its whole .git,
      # thousands of files at a few processes each, for nothing in the container.
      [ "$n" = .git ] && continue
      if [ -L "$e" ] && [ "$hop" = 1 ]; then
        if ! t=$(one_hop "$PWD/$n"); then
          echo "claude-docker: skipping $PWD/$n: a symlink to a symlink, or to nothing" >&2
        elif [ -d "$t" ]; then
          copy_tree_nofollow "$t" "$dest/$n" 0 0 || { [ $? -ne 2 ] || exit 2; }
        elif ! { : >"$dest/$n" || exit 2; } \
             || ! cat_nofollow "$(dirname "$t")" "$(basename "$t")" >>"$dest/$n"; then
          rm -f "$dest/$n"
          echo "claude-docker: skipping $PWD/$n: its target changed while being read" >&2
        else
          [ ! -x "$t" ] || chmod +x "$dest/$n"
        fi
      elif [ -L "$e" ]; then
        if ! l=$(readlink "$e"); then
          echo "claude-docker: skipping $PWD/$n: it changed while being copied" >&2
        elif link_stays_inside "$l" "$depth"; then
          # -- : a relative target may start with -, which ln would read as
          # an option and fail on, dropping the whole directory.
          ln -s -- "$l" "$dest/$n" || exit 2
        elif [ -n "$host_root" ] && abs_link_under "$l" "$host_root"; then
          ln -s -- "$ctr_root/${l#"$host_root"/}" "$dest/$n" || exit 2
        else
          echo "claude-docker: skipping $PWD/$n: a symlink to $l, outside the copied directory" >&2
        fi
      elif [ -d "$e" ]; then
        copy_tree_nofollow "./$n" "$dest/$n" 0 $((depth + 1)) "$host_root" "$ctr_root" \
          || { [ $? -ne 2 ] || exit 2; }
      elif [ -f "$e" ]; then
        # The stage file is created first, so a write error there exits 2,
        # and only a refused read reaches the warning (as stage_git_overlays
        # does for .git/config).
        : >"$dest/$n" || exit 2
        if cat_checked "$n" >>"$dest/$n" 2>/dev/null; then
          [ ! -x "$e" ] || chmod +x "$dest/$n"
        else
          rm -f "$dest/$n"
          echo "claude-docker: skipping $PWD/$n: it changed while being read" >&2
        fi
      fi
    done
  ) || { rc=$?; rm -rf "$dest"; return "$rc"; }
}

# True when absolute symlink target $1 names a path under directory $2 with
# plain names only: a . or .. could climb out through another link.
abs_link_under() {
  local l=$1 root=$2 rest
  case $l in "$root"/?*) ;; *) return 1 ;; esac
  rest=${l#"$root"/}
  case "/$rest/" in */../* | */./*) return 1 ;; esac
  return 0
}

# Stage host config file $CLAUDE_CONFIG_DIR/$1 (one hop allowed) as $2. Fails
# quietly when the file is absent; warns when a link or a swap is refused.
stage_config_file() {
  local src="$CLAUDE_CONFIG_DIR/$1" t
  [ -e "$src" ] || [ -L "$src" ] || return 1
  if t=$(one_hop "$src") && [ -f "$t" ] \
     && cat_nofollow "$(dirname "$t")" "$(basename "$t")" >"$2"; then
    [ ! -x "$t" ] || chmod +x "$2"
    return 0
  fi
  rm -f "$2"
  echo "claude-docker: skipping $src: not a regular file reached by at most one symlink" >&2
  return 1
}


# Whether the proxied --glab host carries an explicit port, which squid then
# allows for that host only. The host:port goes into the squid config, so it
# must be a plain name; anything else gets no rule and stays refused.
egress_glab_port_rule() {
  [ "$GLAB_SIDECAR_ACTIVE" = "1" ] && [[ $GLAB_PROXY_HOST =~ ^[A-Za-z0-9.-]+:[0-9]{1,5}$ ]]
}

# The names on the --egress-allowlist effective allowlist, one per line: the
# endpoint, the --api sidecar's name, then the file's entries. squid warns
# about and drops one of two overlapping dstdomain values, so exact
# duplicates and names a listed .suffix covers are left out here.
egress_allowed_names() {
  local names=() n i j e c keep
  names=("$egress_api_host")
  [ "$API_SIDECAR_ACTIVE" = "1" ] && names+=("claude-docker-api-proxy")
  names+=(${EGRESS_ALLOW_NAMES[@]+"${EGRESS_ALLOW_NAMES[@]}"})
  n=${#names[@]}
  i=0
  while [ "$i" -lt "$n" ]; do
    e="${names[$i]}" keep=1 j=0
    while [ "$j" -lt "$n" ]; do
      c="${names[$j]}"
      if [ "$j" != "$i" ]; then
        # An earlier exact duplicate, or another .suffix covering this name.
        if [ "$c" = "$e" ]; then
          [ "$j" -lt "$i" ] && keep=0
        else
          case "$c" in .*) case "$e" in "${c#.}"|*"$c") keep=0 ;; esac ;; esac
        fi
      fi
      j=$((j + 1))
    done
    [ "$keep" = "1" ] && printf '%s\n' "$e"
    i=$((i + 1))
  done
  return 0
}

# Emit the --egress-lock squid config to stdout (see
# openspec/specs/api-egress-policy). A template, unlike the gh Caddyfile: squid
# has no env substitution for ACL values. Its variable inputs are
# egress_api_host and egress_api_port, which have passed the hostname and port
# validators in validate_opts, the --glab host and port (discover_tokens'
# validator), the --secrets hosts and ports (parse_secret_sites), and under
# --egress-allowlist the file's entries (check_allowlist_entry), so no
# whitespace, quote, or newline can reach this file.
# Rule order is the security property:
#  - the cache manager is refused first (CVE-2024-23638's workaround): the port
#    rules below would refuse it too, but only by accident.
#  - metadata/link-local and loopback are refused next, above every allow.
#  - the model endpoint's own port is allowed for the endpoint only, above the
#    80/443 port rules, so a gateway on e.g. :8443 or LiteLLM's :4000 works
#    while every other host stays on 80/443.
#  - the model endpoint is allowed BEFORE the provider deny, then every other
#    host is allowed: only model traffic is restricted.
#  - `-n` stops a reverse lookup, so a PTR record can't turn an IP-literal
#    request into an allowed name.
# Under --egress-allowlist (design D6 of the egress-allowlist change):
#  - a name-only deny of everything off the list comes before any dst rule.
#    A dst ACL makes squid resolve the name, so without it
#    CONNECT <secret>.attacker.example would leak <secret> through DNS even
#    though it is refused. IP-literal requests stop there too.
#  - the provider deny moves above every allow, port pairs included, so no
#    entry re-opens a provider; the address denies are above them too.
#  - each entry with a :port gets its own port pair, above the port denies;
#    the list's names are allowed on 80/443, and the last rule is deny all.
#  - egress_allowed_names takes one line per name: a long acl line could pass
#    squid's config line limit.
# ponytail: a CONNECT to a provider's raw IP isn't matched by the dstdomain
# deny. Claude Code never does that, and it would still show up in the log;
# add the providers' published ranges if that's not enough.
gen_egress_squid_conf() {
  local name n i=0 k=0 s=0
  cat <<'EOF'
http_port 3128
visible_hostname claude-docker-egress
pid_filename none
coredump_dir none
cache deny all
access_log stdio:/dev/stdout
cache_log /dev/stderr
logfile_rotate 0
shutdown_lifetime 1 seconds
forwarded_for delete
via off
httpd_suppress_version_string on

acl CONNECT method CONNECT
acl egress_ports port 80 443
acl egress_tls_port port 443
acl egress_metadata_names dstdomain -n metadata.google.internal metadata.azure.internal
acl egress_metadata_addrs dst 100.100.100.200/32 fd00:ec2::254/128
acl egress_linklocal dst 169.254.0.0/16 fe80::/10
acl egress_loopback dst 127.0.0.0/8 0.0.0.0/8 ::1
EOF
  printf 'acl egress_model_endpoint dstdomain -n %s\n' "$egress_api_host"
  printf 'acl egress_model_port port %s\n' "$egress_api_port"
  printf 'acl egress_model_providers dstdomain -n %s\n' "$EGRESS_MODEL_PROVIDERS"
  # Names the auth-proxy sidecar answers on a port the generic rules refuse:
  # the --api proxy (plain HTTP on 8080), and a --glab host on a port other
  # than 443. Both resolve to the sidecar on the internal network.
  if [ "$API_SIDECAR_ACTIVE" = "1" ]; then
    printf 'acl egress_auth_proxy_api dstdomain -n claude-docker-api-proxy\n'
    printf 'acl egress_auth_proxy_api_port port 8080\n'
  fi
  if egress_glab_port_rule; then
    printf 'acl egress_auth_proxy_glab dstdomain -n %s\n' "${GLAB_PROXY_HOST%:*}"
    printf 'acl egress_auth_proxy_glab_port port %s\n' "${GLAB_PROXY_HOST##*:}"
  fi
  # A --secrets host on a port of its own, like the --glab one.
  while [ "$s" -lt "${#SECRET_HOSTS[@]}" ]; do
    if [ -n "${SECRET_PORTS[$s]}" ]; then
      printf 'acl egress_auth_proxy_secret_%d dstdomain -n %s\n' "$s" "${SECRET_HOSTS[$s]}"
      printf 'acl egress_auth_proxy_secret_%d_port port %s\n' "$s" "${SECRET_PORTS[$s]}"
    fi
    s=$((s + 1))
  done
  if [ "$WITH_EGRESS_ALLOWLIST" != "1" ]; then
    cat <<'EOF'

http_access deny manager
http_access deny egress_metadata_names
http_access deny egress_metadata_addrs
http_access deny egress_linklocal
http_access deny egress_loopback
http_access allow egress_model_endpoint egress_model_port
EOF
    egress_sidecar_port_rules
    cat <<'EOF'
http_access deny !egress_ports
http_access deny CONNECT !egress_tls_port
http_access allow egress_model_endpoint
http_access deny egress_model_providers
http_access allow all
EOF
    return 0
  fi
  egress_allowed_names | while IFS= read -r name; do
    printf 'acl egress_allowed_names dstdomain -n %s\n' "$name"
  done
  n=${#EGRESS_ALLOW_NAMES[@]}
  while [ "$i" -lt "$n" ]; do
    if [ -n "${EGRESS_ALLOW_PORTS[$i]}" ]; then
      k=$((k + 1))
      printf 'acl egress_allow_%d dstdomain -n %s\n' "$k" "${EGRESS_ALLOW_NAMES[$i]}"
      printf 'acl egress_allow_%d_port port %s\n' "$k" "${EGRESS_ALLOW_PORTS[$i]}"
    fi
    i=$((i + 1))
  done
  cat <<'EOF'

http_access deny manager
http_access deny egress_metadata_names
http_access deny !egress_allowed_names
http_access deny egress_metadata_addrs
http_access deny egress_linklocal
http_access deny egress_loopback
http_access deny egress_model_providers
http_access allow egress_model_endpoint egress_model_port
EOF
  egress_sidecar_port_rules
  i=1
  while [ "$i" -le "$k" ]; do
    printf 'http_access allow egress_allow_%d egress_allow_%d_port\n' "$i" "$i"
    i=$((i + 1))
  done
  cat <<'EOF'
http_access deny !egress_ports
http_access deny CONNECT !egress_tls_port
http_access allow egress_allowed_names
http_access deny all
EOF
}

# The allows for the auth-proxy sidecar's own ports (gen_egress_squid_conf).
egress_sidecar_port_rules() {
  local s=0
  if [ "$API_SIDECAR_ACTIVE" = "1" ]; then
    printf 'http_access allow egress_auth_proxy_api egress_auth_proxy_api_port\n'
  fi
  if egress_glab_port_rule; then
    printf 'http_access allow egress_auth_proxy_glab egress_auth_proxy_glab_port\n'
  fi
  while [ "$s" -lt "${#SECRET_HOSTS[@]}" ]; do
    if [ -n "${SECRET_PORTS[$s]}" ]; then
      printf 'http_access allow egress_auth_proxy_secret_%d egress_auth_proxy_secret_%d_port\n' "$s" "$s"
    fi
    s=$((s + 1))
  done
  return 0
}

# Emit the --egress-lock managed settings for Claude Code to stdout. Managed
# settings beat the environment, the project's .claude/settings.json and
# settings.local.json, and --settings, so a workspace can't move Claude Code's
# model traffic off the endpoint. The URL alone isn't enough: a project that
# switches on another backend sends the traffic to that backend's own base
# URL, so every backend switch is pinned off, in Claude Code's selection
# order. CLAUDE_CODE_USE_GATEWAY_AUTH (new in 2.1.355, undocumented) picks no
# backend on its own; it is pinned off too, since a project has no reason to
# set it. tests/integration/managed-settings-precedence.sh fails when a Claude
# Code release adds one this list lacks. Mounted read-only; the agent
# can't replace it, and /etc/claude-code is root's. ANTHROPIC_BASE_URL has
# passed validate_opts' URL character check, so it needs no JSON escaping.
# $1 is squid's URL. The proxy env is pinned along with the endpoint: a
# project that sets NO_PROXY=claude-docker-api-proxy, or an empty
# HTTPS_PROXY, would send the model requests straight to the auth-proxy
# sidecar, still to the endpoint but missing from the saved squid log.
gen_egress_managed_settings() {
  local url="$ANTHROPIC_BASE_URL" proxy="$1" var
  # Under --api Claude Code talks to the auth-proxy sidecar, which holds the
  # real endpoint; pinning that here would skip the sidecar and send the
  # placeholder credential to the gateway.
  [ "$API_SIDECAR_ACTIVE" = "1" ] && url="http://claude-docker-api-proxy:8080"
  printf '{\n  "env": {\n'
  printf '    "ANTHROPIC_BASE_URL": "%s",\n' "$url"
  for var in http_proxy https_proxy HTTP_PROXY HTTPS_PROXY; do
    printf '    "%s": "%s",\n' "$var" "$proxy"
  done
  printf '    "no_proxy": "%s",\n' "$EGRESS_NO_PROXY"
  printf '    "NO_PROXY": "%s",\n' "$EGRESS_NO_PROXY"
  printf '    "CLAUDE_CODE_USE_GATEWAY": "0",\n'
  printf '    "CLAUDE_CODE_USE_GATEWAY_AUTH": "0",\n'
  printf '    "CLAUDE_CODE_USE_BEDROCK": "0",\n'
  printf '    "CLAUDE_CODE_USE_FOUNDRY": "0",\n'
  printf '    "CLAUDE_CODE_USE_ANTHROPIC_AWS": "0",\n'
  printf '    "CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD": "0",\n'
  printf '    "CLAUDE_CODE_USE_MANTLE": "0",\n'
  printf '    "CLAUDE_CODE_USE_VERTEX": "0"\n'
  printf '  }\n}\n'
}

# Emit the --egress-lock proxy image's Containerfile to stdout. Its checksum
# names the image, so a change here builds a new one instead of reusing a
# stale tag. The squid package creates the unprivileged `squid` user.
gen_egress_proxy_containerfile() {
  printf 'FROM %s\n' "$EGRESS_PROXY_BASE"
  printf "RUN apk add --no-cache 'squid>=%s' 'libcrypto3>=%s' 'libssl3>=%s' 'busybox>=%s' && squid -v | head -1\n" \
    "$EGRESS_PROXY_SQUID_MIN" "$EGRESS_PROXY_OPENSSL_MIN" "$EGRESS_PROXY_OPENSSL_MIN" "$EGRESS_PROXY_BUSYBOX_MIN"
  printf 'USER squid\n'
}

# Set EGRESS_IMAGE, building it if the engine doesn't have it yet. Fail-closed
# like the sidecar start: no image, no session.
ensure_egress_image() {
  if [ -n "${CLAUDE_DOCKER_EGRESS_PROXY_IMAGE:-}" ]; then
    EGRESS_IMAGE="$CLAUDE_DOCKER_EGRESS_PROXY_IMAGE"
    return 0
  fi
  EGRESS_IMAGE="claude-docker-egress-proxy:$(gen_egress_proxy_containerfile | cksum | cut -d' ' -f1)"
  "$RUNTIME" image inspect "$EGRESS_IMAGE" >/dev/null 2>&1 && return 0
  mkdir -p "$stage/egress-proxy" || exit 1
  gen_egress_proxy_containerfile >"$stage/egress-proxy/Containerfile" || exit 1
  echo "claude-docker: building the --egress-lock proxy image $EGRESS_IMAGE (squid on Alpine, first use only)" >&2
  if ! "$RUNTIME" build -q -t "$EGRESS_IMAGE" -f "$(hostpath "$stage/egress-proxy/Containerfile")" \
       "$(hostpath "$stage/egress-proxy")" >/dev/null; then
    echo "claude-docker: failed to build the --egress-lock proxy image — aborting (the agent container was never started)" >&2
    exit 1
  fi
}

# Save the proxy's access log, the session's evidence, to the host before the
# sidecar is removed, and summarise what it refused. Called from the EXIT
# trap; it does nothing unless the sidecar was started (egress_started set).
# The log dir is never mounted into the agent container. It and the files are
# owner-only: the log lists every host the session contacted and the full URL
# of plain-HTTP requests. squid's default format on stdout: field 4 is the
# result/status, field 7 the URL (host:port for CONNECT). The copy is checked:
# a failed `logs`, or a proxy that was ready (egress_ready) whose startup line
# is gone because the log driver rotated or dropped it, is reported as missing
# or incomplete evidence instead of "saved". squid's startup lines are on
# stderr, but an engine that merges the streams puts them in the .log, so both
# are searched.
# A SIGKILLed run.sh never runs the trap; the next start saves the log of its
# proxy, running or stopped (save_orphan_egress_log), without the .meta. A
# proxy that is gone by then took its log with it; bind-mount squid's access_log to the
# host if that matters.
egress_save_log() {
  [ -n "${egress_started:-}" ] || return 0
  local base="$EGRESS_LOG_DIR/$egress_started-$proxy_sid" denied old_umask errs reason copy_rc=0
  if ! { mkdir -p "$EGRESS_LOG_DIR" && chmod 700 "$EGRESS_LOG_DIR"; }; then
    echo "claude-docker: could not create $EGRESS_LOG_DIR; the egress log was not saved" >&2
    return 0
  fi
  old_umask=$(umask)
  umask 077
  errs=$("$RUNTIME" logs "$EGRESS_SIDECAR" 2>&1 >"$base.log") || copy_rc=$?
  # `|| echo`, not `if ! { … } >file`: bash skips the then-branch when the
  # redirect of a negated group fails.
  {
    printf 'start=%s\nend=%s\nuser=%s\nhost=%s\nworkspace=%s\nimage=%s\nimage_id=%s\nproxy_image=%s\nproxy_image_id=%s\nendpoint=%s\n' \
      "$egress_started" "$(date -u +%Y%m%dT%H%M%SZ)" "$(id -un)" "$(uname -n)" \
      "${WORKSPACES[*]}" "$IMAGE" "$agent_image_id" "$EGRESS_IMAGE" "$egress_proxy_image_id" \
      "$egress_api_host"
    # --add-host decides where a listed name connects, and isn't in squid.conf.
    if [ "$WITH_EGRESS_ALLOWLIST" = "1" ]; then
      printf 'allowlist_file=%s\nallowlist_sha256=%s\nallowlist_add_hosts=%s\n' \
        "$egress_allowlist_file" "$egress_allowlist_sha256" "${egress_add_hosts[*]+${egress_add_hosts[*]}}"
    fi
  } 2>/dev/null >"$base.meta" || echo "claude-docker: could not write $base.meta" >&2
  umask "$old_umask"
  # Keep a non-default port: "example.com" for a refused example.com:8443
  # reads as "the endpoint is blocked".
  denied=$(awk '$4 ~ /^TCP_DENIED\// {print $7}' "$base.log" \
    | sed -e 's#^[A-Za-z]*://##' -e 's#[/?].*##' -e 's#:443$##' -e 's#:80$##' \
    | sort -u | tr '\n' ' ') || true
  [ -n "$denied" ] && echo "claude-docker: egress proxy blocked: ${denied}" >&2
  if [ "$copy_rc" != "0" ]; then
    # errs holds squid's own stderr too; docker's and podman's errors start
    # with "Error", squid's lines with a timestamp.
    reason=$(printf '%s\n' "$errs" | grep '^Error' | tail -1) || true
    [ -n "$reason" ] || reason=${errs##*$'\n'}
    echo "claude-docker: the egress log in $base.log is missing or incomplete: '$RUNTIME logs' failed (exit $copy_rc): $reason" >&2
  elif [ -n "$egress_ready" ] && [[ "$errs" != *'Accepting HTTP Socket connections'* ]] \
       && ! grep -q 'Accepting HTTP Socket connections' "$base.log"; then
    echo "claude-docker: the egress log in $base.log is incomplete: squid's startup line is gone, so the engine's log driver rotated or dropped the start of the session (check its max-size)" >&2
  else
    echo "claude-docker: egress log saved to $base.log" >&2
  fi
  return 0
}

# Poll sidecar <name> for up to 15s until `<ready-cmd...>` succeeds. Returns 0
# when ready, 2 as soon as the container has exited (so a config error is
# reported as itself instead of waiting out the budget), 1 on timeout.
wait_sidecar() {
  local name="$1" i=0
  shift
  while [ "$i" -lt 15 ]; do
    "$@" >/dev/null 2>&1 && return 0
    [ -z "$("$RUNTIME" ps -q --filter "name=^$name$" 2>/dev/null)" ] && return 2
    sleep 1
    i=$((i + 1))
  done
  return 1
}

build_workspace_mounts() {
  local ws_suffix ws abs shown link name n i j k=0

  # Parallel arrays (not associative) so macOS system bash 3.2 works.
  # Counter-based iteration avoids ${!arr[@]} which trips set -u on empty arrays.
  SEEN_NAMES=()
  SEEN_PATHS=()
  SEEN_RO=()
  SEEN_SHOWN=()
  for ws in "${WORKSPACES[@]}"; do
    # Checked up front so a typo gets a claude-docker: message, not bash's bare `cd:` error.
    if [ ! -d "$ws" ]; then
      echo "claude-docker: workspace '$ws' is not a directory" >&2
      exit 1
    fi
    # Physical path (pwd -P): the engine follows symlinks in a mount source, so
    # mount what it would really get and name it after that directory. A
    # workspace that is itself a symlink is announced: a session whose
    # workspace holds that link could have pointed it somewhere else. Links
    # higher up (a symlinked /home or /tmp) are common and not announced.
    # Messages name the workspace as given ($shown), symlinks unresolved.
    abs=$(cd -P "$ws" && pwd -P) || exit 1
    shown=$(cd "$ws" && pwd) || exit 1
    # Every trailing slash goes first: `[ -L link/ ]` looks through the link.
    link=$ws
    while [ "${link%/}" != "$link" ] && [ "${link%/}" != "" ]; do link=${link%/}; done
    if [ -L "$link" ]; then
      echo "claude-docker: workspace '$ws' is a symlink; mounting '$abs'" >&2
    fi
    ws_suffix=""
    { [ "$RO_WORKSPACES" = "1" ] || [ "${WORKSPACES_RO[$k]:-0}" = "1" ]; } && ws_suffix=":ro"
    k=$((k + 1))
    name=$(basename "$abs")
    # Safe: -v/-w/--add-dir all receive the path as a single quoted argv element; only : and empty break docker -v parsing.
    # `/` (or `//`) has basename `/`, which would mount at /workspaces//.
    case "$name" in
      /)   echo "claude-docker: workspace '$abs' is the filesystem root; pick a directory below it" >&2; exit 1 ;;
      "")  echo "claude-docker: workspace basename is empty; cannot mount at /workspaces/" >&2; exit 1 ;;
      *:*) echo "claude-docker: workspace basename '$name' cannot contain ':' (breaks docker -v parsing)" >&2; exit 1 ;;
    esac
    n=${#SEEN_NAMES[@]}
    i=0
    while [ "$i" -lt "$n" ]; do
      # The same directory twice, as the same path or through a symlink: mounts
      # are of the physical path, so both would be one mount. Read-write and
      # read-only at once gets its own message (the :ro would protect nothing).
      if [ "${SEEN_PATHS[$i]}" = "$abs" ]; then
        if [ "${SEEN_SHOWN[$i]}" = "$shown" ]; then
          echo "claude-docker: workspace '$shown' is given more than once; pass it once, as PATH (read-write) or --ro=PATH (read-only)" >&2
        elif [ "${SEEN_RO[$i]}" != "${ws_suffix:+1}" ]; then
          echo "claude-docker: workspaces '${SEEN_SHOWN[$i]}' and '$shown' are the same directory, one read-write and one read-only; pass it once" >&2
        else
          echo "claude-docker: workspaces '${SEEN_SHOWN[$i]}' and '$shown' are the same directory; pass it once" >&2
        fi
        exit 1
      fi
      if [ "${SEEN_NAMES[$i]}" = "$name" ]; then
        echo "claude-docker: workspace basename collision — '$abs' and '${SEEN_PATHS[$i]}' both map to /workspaces/$name" >&2
        exit 1
      fi
      i=$((i + 1))
    done
    SEEN_NAMES+=("$name")
    SEEN_PATHS+=("$abs")
    SEEN_SHOWN+=("$shown")
    SEEN_RO+=("${ws_suffix:+1}")
    MOUNT_ARGS+=("-v" "$(hostpath "$abs"):/workspaces/$name$ws_suffix")
    CONTAINER_PATHS+=("/workspaces/$name")
  done

  # A read-only workspace inside a writable one stays writable through the
  # writable mount; say so rather than let ro-partial overstate the protection.
  # SEEN_PATHS are physical, so this sees through symlinks.
  n=${#SEEN_PATHS[@]}
  i=0
  while [ "$i" -lt "$n" ]; do
    j=0
    while [ -n "${SEEN_RO[$i]}" ] && [ "$j" -lt "$n" ]; do
      case "${SEEN_PATHS[$i]}" in
        "${SEEN_PATHS[$j]}"/*)
          [ -z "${SEEN_RO[$j]}" ] && echo "claude-docker: warning: read-only workspace '${SEEN_SHOWN[$i]}' is inside writable workspace '${SEEN_SHOWN[$j]}', so it stays writable under ${CONTAINER_PATHS[$j]}" >&2 ;;
      esac
      j=$((j + 1))
    done
    i=$((i + 1))
  done
  CWD="${CONTAINER_PATHS[0]}"
}

# Whether host path $1 belongs to the user running claude-docker. A function
# so the tests can stand in for an owner they can't create.
owned_by_me() { [ -O "$1" ]; }

# Whether git's own directories for workspace $1 are yours: there are none (not
# a repo), or .git is a directory you own, or a pointer file (worktree,
# submodule) you own whose gitdir, and that gitdir's commondir, you own too.
# Host git checks the gitdir as well, but safe.directory in the container is
# matched against the workspace path alone, so the check happens here. A .git
# symlink is refused, as stage_git_overlays refuses it.
git_dirs_owned() {
  local ws="$1" gd cd
  [ -L "$ws/.git" ] && return 1
  [ -e "$ws/.git" ] || return 0
  owned_by_me "$ws/.git" || return 1
  [ -f "$ws/.git" ] || return 0
  gd=$(pointer_gitdir "$ws") || return 1
  case "$gd" in /*) ;; *) gd="$ws/$gd" ;; esac
  owned_by_me "$gd" || return 1
  [ -f "$gd/commondir" ] || return 0
  cd=$(gitdir_commondir "$gd") || return 1
  owned_by_me "$cd"
}

# The gitdir the .git pointer file of workspace $1 names, as written there.
# Fails when it names none. git_dirs_owned and worktree_common_dir share it, so
# the ownership check and the mount read the same pointer.
pointer_gitdir() {
  local gd
  gd=$(sed -n 's/^gitdir: //p' "$1/.git" 2>/dev/null | head -1)
  [ -n "$gd" ] || return 1
  printf '%s\n' "$gd"
}

# The commondir of gitdir $1, joined to $1 when relative. Fails when $1 has no
# commondir file or an empty one.
gitdir_commondir() {
  local cd
  [ -f "$1/commondir" ] || return 1
  cd=$(head -1 "$1/commondir" 2>/dev/null)
  case "$cd" in "") return 1 ;; /*) ;; *) cd="$1/$cd" ;; esac
  printf '%s\n' "$cd"
}

# Which mounted workspaces git in the container may trust despite an owner
# mismatch (its safe.directory check). Git refuses a repository whose owner
# differs from the user running it, so that another user's planted hooks or
# core.fsmonitor never run in your session. Inside the container that check
# misfires: Windows NTFS mounts show every file as root's, and Docker Desktop
# on macOS has been seen to report a mismatch for a workspace you own. So the
# host decides: a workspace you own, along with its git directory
# (git_dirs_owned), is passed to the entrypoint, which trusts it in the
# container's system git config, out of the session's reach. A workspace
# another host user owns gets no entry, and git refuses it as it would on the
# host. On Windows ownership means nothing, so every workspace is trusted.
build_git_trust() {
  GIT_VOUCHED=()
  local n=${#SEEN_PATHS[@]} i j ws trusted="" parent
  i=0
  while [ "$i" -lt "$n" ]; do
    ws="${SEEN_PATHS[$i]}"
    GIT_VOUCHED[i]=""
    if [ "$IS_MSYS" = "1" ] || { owned_by_me "$ws" && git_dirs_owned "$ws"; }; then
      GIT_VOUCHED[i]=1
      trusted="${trusted:+$trusted:}${CONTAINER_PATHS[$i]}"
    fi
    i=$((i + 1))
  done
  # A workspace left out is still trusted through a vouched-for one it sits
  # in (<parent>/* covers it), so say which applies. SEEN_PATHS are physical
  # paths, so this sees through symlinks.
  i=0
  while [ "$i" -lt "$n" ]; do
    if [ -z "${GIT_VOUCHED[$i]}" ]; then
      parent=""
      j=0
      while [ "$j" -lt "$n" ]; do
        case "${SEEN_PATHS[$i]}" in
          "${SEEN_PATHS[$j]}"/*) [ -n "${GIT_VOUCHED[$j]}" ] && parent="${SEEN_PATHS[$j]}" ;;
        esac
        j=$((j + 1))
      done
      if [ -n "$parent" ]; then
        echo "claude-docker: warning: '${SEEN_PATHS[$i]}' or its git directory belongs to another user, but it sits inside '$parent', so git in the container trusts it anyway; pass it on its own, or leave it out" >&2
      else
        echo "claude-docker: '${SEEN_PATHS[$i]}' or its git directory belongs to another user, so git in the container won't trust it (its ownership check); mount only repos whose git directory you own" >&2
      fi
    fi
    i=$((i + 1))
  done
  ENV_ARGS+=("-e" "CLAUDE_DOCKER_TRUSTED_WORKSPACES=$trusted")
}

# Absolute path $1 with . and .. resolved as text, symlinks left alone.
normalize_path() {
  local IFS=/ part out="" parts=()
  read -ra parts <<<"$1"
  for part in "${parts[@]}"; do
    case "$part" in
      '' | .) ;;
      ..) out=${out%/*} ;;
      *) out="$out/$part" ;;
    esac
  done
  printf '%s\n' "${out:-/}"
}

# The repository git directory that worktree $1's .git file leads to, as the
# path git in the container looks up: the gitdir it names joined with that
# gitdir's commondir, normalized but not physical. Fails when $1 is no
# worktree; when the .git file names a relative path, which in the container
# resolves against /workspaces/<name> rather than the host directory; and for
# a submodule (no commondir), whose gitdir names its host working tree.
# The workspace is writable from the container, so its .git file may have been
# planted to lead anywhere. The result must therefore be a git directory laid
# out as git lays it out: the gitdir is <common>/worktrees/<name> both as text
# and on disk (no symlink or .. between them, so the pointer resolves the same
# in the container), <common> has HEAD, objects and refs, and the gitdir's own
# gitdir file, outside the workspace, names this workspace's .git back.
worktree_common_dir() {
  local ws="$1" gd common name back
  [ -f "$ws/.git" ] && [ ! -L "$ws/.git" ] || return 1
  gd=$(pointer_gitdir "$ws") || return 1
  case "$gd" in /?*) ;; *) return 1 ;; esac
  [ "$(normalize_path "$gd")" = "$gd" ] || return 1
  common=$(gitdir_commondir "$gd") || return 1
  common=$(normalize_path "$common")
  name=${gd##*/}
  [ "$gd" = "$common/worktrees/$name" ] || return 1
  [ "$(cd -P "$gd" 2>/dev/null && pwd -P)" \
    = "$(cd -P "$common" 2>/dev/null && pwd -P)/worktrees/$name" ] || return 1
  [ -f "$common/HEAD" ] && [ -d "$common/objects" ] && [ -d "$common/refs" ] || return 1
  [ -f "$gd/gitdir" ] || return 1
  back=$(head -1 "$gd/gitdir" 2>/dev/null)
  case "$back" in "") return 1 ;; /*) ;; *) back="$gd/$back" ;; esac
  [ "${back##*/}" = .git ] || return 1
  [ "$(cd -P "${back%/*}/" 2>/dev/null && pwd -P)" = "$(cd -P "$ws" 2>/dev/null && pwd -P)" ] || return 1
  printf '%s\n' "$common"
}

# Whether the user sees this session's output on a terminal. A function so the
# tests can stand in for it.
host_tty() { [ -t 1 ] && [ -t 2 ]; }

# Whether the user can be asked a question. A function so the tests can stand
# in for a terminal.
can_ask() { [ -t 0 ] && [ -t 2 ]; }

# Whether $1 can go into a -v argument unchanged, and onto the terminal: no
# : or , (which split the argument) and no control character (an escape
# sequence would rewrite what the question shows).
mount_safe() {
  case "$1" in *:* | *,* | *[[:cntrl:]]*) return 1 ;; esac
}

# A workspace that is a worktree of a repository not passed with it has a .git
# file naming a host path that isn't there in the container, so git fails in
# it. Offer to mount what git reads from that repository's git directory,
# read-only at the same path, so the pointer resolves unchanged: git can then
# show status, history and diffs, but not commit (that needs the main
# repository passed as a workspace, and `git worktree repair`). Asked once per
# repository; CLAUDE_DOCKER_WORKTREE_GITDIR=ro mounts without asking and off
# never does, and with no terminal to ask on nothing is mounted. Only for a
# workspace vouched for (build_git_trust): git would refuse another user's
# repository anyway. No new safe.directory entry is needed, since git matches
# it against the worktree. This only asks, and records the answer in WT_*;
# stage_worktree_gitdirs checks again and mounts, just before the container
# starts. The host git is needed to read the repository's config.
build_worktree_gitdirs() {
  local n=${#SEEN_PATHS[@]} i j k common src gd skip answer asked=""
  # Per repository accepted: its git directory as named, its physical path,
  # and that path's dev:inode. Per worktree of one: its SEEN_PATHS index and
  # the repository's index.
  WT_COMMON=(); WT_SRC=(); WT_ID=(); WT_WS=(); WT_REPO=()
  [ "$IS_MSYS" = "1" ] && return 0
  command -v git >/dev/null 2>&1 || return 0
  i=0
  while [ "$i" -lt "$n" ]; do
    if [ -n "${GIT_VOUCHED[$i]:-}" ] \
       && common=$(worktree_common_dir "${SEEN_PATHS[$i]}") \
       && src=$(cd -P "$common" 2>/dev/null && pwd -P) \
       && gd=$(pointer_gitdir "${SEEN_PATHS[$i]}"); then
      # A repository inside a mounted workspace is the `git worktree repair`
      # route; mounting its .git a second time would only confuse that.
      skip=""
      j=0
      while [ "$j" -lt "$n" ]; do
        case "$src" in "${SEEN_PATHS[$j]}" | "${SEEN_PATHS[$j]}"/*) skip=1 ;; esac
        j=$((j + 1))
      done
      # Paths the container needs for itself.
      case "$common" in
        / | /workspaces | /workspaces/* | /root | /root/* | /proc | /proc/* \
          | /sys | /sys/* | /dev | /dev/* | /etc | /etc/* | /usr | /usr/* \
          | /bin | /bin/* | /sbin | /sbin/* | /lib | /lib/* | /lib64 | /lib64/* \
          | /run | /run/* | /boot | /boot/*) skip=1 ;;
      esac
      mount_safe "$common" && mount_safe "$src" && mount_safe "${gd##*/}" || skip=1
      k=0
      while [ "$k" -lt "${#WT_COMMON[@]}" ] && [ "${WT_COMMON[$k]}" != "$common" ]; do
        k=$((k + 1))
      done
      if [ -n "$skip" ]; then
        :
      elif [ "$k" -lt "${#WT_COMMON[@]}" ]; then
        WT_WS+=("$i"); WT_REPO+=("$k")
      else
        # A repository asked about before and not in WT_COMMON was declined:
        # warn for this worktree of it too.
        case "$asked" in
          *"|$common|"*)
            echo "claude-docker: warning: git won't work in '${SEEN_SHOWN[$i]}': its repository isn't mounted (pass it too, or set CLAUDE_DOCKER_WORKTREE_GITDIR=ro)" >&2 ;;
          *)
            asked="$asked|$common|"
            answer=""
            case "${CLAUDE_DOCKER_WORKTREE_GITDIR:-ask}" in
              ro) answer=y ;;
              ask)
                if can_ask; then
                  printf "claude-docker: '%s' is a git worktree. Mount its repository's .git (%s) read-only? [Y/n] " "${SEEN_SHOWN[$i]}" "$common" >&2
                  IFS= read -r answer || answer=n
                  answer=${answer:-y}
                fi ;;
            esac
            case "$answer" in
              [Yy] | [Yy][Ee][Ss])
                WT_COMMON+=("$common"); WT_SRC+=("$src"); WT_ID+=("$(file_id "$src")")
                WT_WS+=("$i"); WT_REPO+=("$k") ;;
              *)
                echo "claude-docker: warning: git won't work in '${SEEN_SHOWN[$i]}': its repository isn't mounted (pass it too, or set CLAUDE_DOCKER_WORKTREE_GITDIR=ro)" >&2 ;;
            esac ;;
        esac
      fi
    fi
    i=$((i + 1))
  done
}

# Print, as a git config file, only the entries of the config file $2 in
# directory $1 whose name matches extended regexp $3; a missing file gives an
# empty one. $2 is read without following a symlink (cat_nofollow), and with
# git's include.* not followed (--file leaves includes off). An entry with a
# subsection, or a value other than a plain word, is dropped: what is kept are
# format settings, never a path, URL or command.
scrub_git_config() {
  local raw="$stage/scrub-git-config" entry key val
  if [ -e "$1/$2" ] || [ -L "$1/$2" ]; then
    cat_nofollow "$1" "$2" >"$raw" || return 1
  else
    : >"$raw" || return 1
  fi
  # 1 is git config's "nothing matched". -C /: the working directory may be a
  # worktree whose gitdir is missing, and git dies on that even for --file.
  git -C / config --file "$raw" -z --get-regexp "$3" >"$raw.out" || [ $? -eq 1 ] || return 1
  while IFS= read -r -d '' entry; do
    key=${entry%%$'\n'*}
    case "$entry" in *$'\n'*) val=${entry#*$'\n'} ;; *) val=true ;; esac
    case "$key" in *.*.* | .* | *. | *[!a-z0-9.-]*) continue ;; esac
    case "$val" in '' | *[!A-Za-z0-9._-]*) continue ;; esac
    printf '[%s]\n\t%s = %s\n' "${key%%.*}" "${key#*.}" "$val"
  done <"$raw.out"
  rm -f "$raw" "$raw.out"
}

# Mount what git reads in a worktree from each repository build_worktree_gitdirs
# was told to mount, and no more, read-only at the path the .git file names:
# HEAD, objects, refs, and packed-refs, reftable and shallow when there; each
# passed worktree's own worktrees/<name> entry; and a copy of the config with
# only core.repositoryformatversion and extensions.*, which git needs to read
# the object and ref formats (a config.worktree in the entry gets the same,
# keeping only the sparse-checkout settings). Not the remotes, credentials,
# hooks, fsmonitor or any other config; not the other worktrees' entries,
# reflogs, modules or lfs. Nothing run.sh mounts here makes git run anything.
# The repository may sit in a workspace another session can write, which could
# have swapped it for a link to elsewhere since the question: so this runs just
# before the container starts, and checks again that each worktree's pointer
# still leads to the repository asked about, that it is still the same
# directory (physical path and dev:inode), and that nothing mounted is a
# symlink. The runtime resolves each source once more as the container starts;
# a swap in that moment is not caught (docs/security.md).
stage_worktree_gitdirs() {
  local n=${#WT_WS[@]} m i k common src gd name entry args mounted="" part
  m=0
  while [ "$m" -lt "$n" ]; do
    i=${WT_WS[$m]}; k=${WT_REPO[$m]}
    common=${WT_COMMON[$k]}; src=${WT_SRC[$k]}
    args=()
    if [ "$(worktree_common_dir "${SEEN_PATHS[$i]}")" = "$common" ] \
       && [ "$(cd -P "$common" 2>/dev/null && pwd -P)" = "$src" ] \
       && [ "$(file_id "$src")" = "${WT_ID[$k]}" ] \
       && gd=$(pointer_gitdir "${SEEN_PATHS[$i]}") && name=${gd##*/} && mount_safe "$name" \
       && [ ! -L "$src/worktrees" ] && [ -d "$src/worktrees/$name" ] && [ ! -L "$src/worktrees/$name" ]; then
      entry="$src/worktrees/$name"
      args=("-v" "$(hostpath "$entry"):$common/worktrees/$name:ro")
      if [ -e "$entry/config.worktree" ] || [ -L "$entry/config.worktree" ]; then
        if scrub_git_config "$entry" config.worktree '^core\.sparsecheckout(cone)?$' \
             >"$stage/worktree-config-$k-$m"; then
          args+=("-v" "$(hostpath "$stage/worktree-config-$k-$m"):$common/worktrees/$name/config.worktree:ro")
        else
          args=()
        fi
      fi
      [ "${#args[@]}" -gt 0 ] && case "$mounted" in
        *"|$k|"*) ;;
        *)
          for part in HEAD objects refs packed-refs reftable shallow; do
            if [ -L "$src/$part" ]; then
              args=()
            elif [ -e "$src/$part" ]; then
              args+=("-v" "$(hostpath "$src/$part"):$common/$part:ro")
            else
              case "$part" in HEAD | objects | refs) args=() ;; esac
            fi
            [ "${#args[@]}" -gt 0 ] || break
          done
          if [ "${#args[@]}" -gt 0 ]; then
            if scrub_git_config "$src" config '^(core\.repositoryformatversion|extensions\..*)$' \
                 >"$stage/worktree-config-$k"; then
              args+=("-v" "$(hostpath "$stage/worktree-config-$k"):$common/config:ro")
              mounted="$mounted|$k|"
            else
              args=()
            fi
          fi ;;
      esac
    fi
    if [ "${#args[@]}" -gt 0 ]; then
      MOUNT_ARGS+=("${args[@]}")
      # A path with a control character stays out of the note for claude.
      case "${CONTAINER_PATHS[$i]}" in
        *[[:cntrl:]]*) ;;
        *) WT_RO_PATHS+=("${CONTAINER_PATHS[$i]}") ;;
      esac
      echo "claude-docker: mounting '$common' read-only for ${CONTAINER_PATHS[$i]}: git status, log and diff work there; commit on the host" >&2
    else
      echo "claude-docker: warning: could not prepare the read-only mount of '$common' (it changed since startup, holds a symlink, or its config couldn't be read), so git won't work in ${CONTAINER_PATHS[$i]}" >&2
    fi
    m=$((m + 1))
  done
}

build_cred_mounts() {
  local tfe_src npmrc_src uv_toml pip_conf
  # File-based host creds. gh uses macOS Keychain → log in inside the container once; persists via claude-code-root.
  # glab on macOS lives under ~/Library/Application Support/glab-cli (not XDG), on Windows under %APPDATA%\glab-cli;
  # fall back to ~/.config/glab-cli (Linux, and older glab releases on Windows).
  if [ "$WITH_GLAB" = "1" ] || [ "$WITH_GLAB_DIRECT" = "1" ]; then
    if [ -d "$HOME/Library/Application Support/glab-cli" ]; then
      GLAB_SRC="$HOME/Library/Application Support/glab-cli"
    elif [ -n "$APPDATA_DIR" ] && [ -d "$APPDATA_DIR/glab-cli" ]; then
      GLAB_SRC="$APPDATA_DIR/glab-cli"
    elif [ -d "$HOME/.config/glab-cli" ]; then
      GLAB_SRC="$HOME/.config/glab-cli"
    fi
    # Mounted by stage_glab_config, as a staged copy.
  fi

  # Scoped AWS mount: only non-secret config + short-lived SSO bearer cache.
  # Excludes ~/.aws/credentials (long-lived access keys) and ~/.aws/cli/cache
  # (cached assume-role STS). Env-var flow (AWS_ACCESS_KEY_ID/...) still forwards
  # below for users who flatten creds with `aws configure export-credentials`.
  if [ "$WITH_AWS" = "1" ]; then
    [ -f "$HOME/.aws/config" ] && MOUNT_ARGS+=("-v" "$(hostpath "$HOME/.aws/config"):/root/.aws/config:ro")
    [ -d "$HOME/.aws/sso" ]    && MOUNT_ARGS+=("-v" "$(hostpath "$HOME/.aws/sso"):/root/.aws/sso:ro")
  fi

  # Terraform Cloud credentials file written by `terraform login`: at
  # ~/.terraform.d/credentials.tfrc.json on Linux/macOS, and at
  # %APPDATA%\terraform.d\credentials.tfrc.json on Windows. Only
  # app.terraform.io is in scope here; the file format supports other hosts
  # but mounting them is intentional and out of scope for --tfe.
  if [ "$WITH_TFE" = "1" ]; then
    tfe_src=""
    if [ -n "$APPDATA_DIR" ] && [ -f "$APPDATA_DIR/terraform.d/credentials.tfrc.json" ]; then
      tfe_src="$APPDATA_DIR/terraform.d/credentials.tfrc.json"
    elif [ -f "$HOME/.terraform.d/credentials.tfrc.json" ]; then
      tfe_src="$HOME/.terraform.d/credentials.tfrc.json"
    fi
    [ -n "$tfe_src" ] && MOUNT_ARGS+=("-v" "$(hostpath "$tfe_src"):/root/.terraform.d/credentials.tfrc.json:ro")
  fi

  # Azure DevOps: no host ~/.azure file is mounted. Auth is the PAT in
  # AZURE_DEVOPS_EXT_PAT and the host is whatever AZURE_DEVOPS_ORG_URL names
  # (Services or an on-prem Server); azureProfile.json would only carry tenant /
  # subscription IDs and the account name in, and the AAD token caches never are.
  if [ "$WITH_AZ" = "1" ]; then
    # Installed by the entrypoint's update-ca-certificates step (claude-docker-*.crt),
    # so git/curl trust it too; the az wrapper points requests at the system bundle.
    [ -n "${CLAUDE_DOCKER_AZ_CA:-}" ] && MOUNT_ARGS+=("-v" "$(hostpath "$CLAUDE_DOCKER_AZ_CA"):/usr/local/share/ca-certificates/claude-docker-az.crt:ro")
  fi

  # Private package registries: surface the host's native uv/npm/pnpm/pip registry
  # config read-only so in-container installs resolve against a private feed
  # (CodeArtifact / Artifactory / Nexus / …). Each mount is a silent no-op when the
  # host file is absent. The pip user config dir is platform-specific (macOS keeps
  # it under Application Support, Linux under XDG ~/.config); both map to the
  # container's Linux path /root/.config/pip/pip.conf. Read-only, like every other
  # cred mount. NOTE: ~/.netrc is deliberately NOT mounted — it is a machine-keyed
  # store that routinely holds credentials for hosts unrelated to the registry, so
  # forwarding the whole file into a full-egress container is too broad. Use
  # registry auth that lives in npmrc/pip.conf, the URL, or UV_INDEX_*_PASSWORD.
  if [ "$WITH_REGISTRY" = "1" ]; then
    # npm/pnpm read ~/.npmrc by default, but honour a relocated userconfig
    # (npm_config_userconfig / NPM_CONFIG_USERCONFIG) so a host that moved its
    # npmrc doesn't silently fall through to the public registry. Whatever the
    # host source, mount it at the container's default /root/.npmrc — and we do
    # NOT forward npm_config_userconfig, so the in-container npm keeps that path.
    npmrc_src="${npm_config_userconfig:-${NPM_CONFIG_USERCONFIG:-$HOME/.npmrc}}"
    [ -f "$npmrc_src" ]               && MOUNT_ARGS+=("-v" "$(hostpath "$npmrc_src"):/root/.npmrc:ro")
    # uv and pip keep their Windows user config under %APPDATA% (pip names the
    # file pip.ini there — same INI format, so it lands at the same pip.conf path).
    uv_toml=""
    if [ -n "$APPDATA_DIR" ] && [ -f "$APPDATA_DIR/uv/uv.toml" ]; then
      uv_toml="$APPDATA_DIR/uv/uv.toml"
    elif [ -f "$HOME/.config/uv/uv.toml" ]; then
      uv_toml="$HOME/.config/uv/uv.toml"
    fi
    [ -n "$uv_toml" ] && MOUNT_ARGS+=("-v" "$(hostpath "$uv_toml"):/root/.config/uv/uv.toml:ro")
    pip_conf=""
    if [ -f "$HOME/Library/Application Support/pip/pip.conf" ]; then
      pip_conf="$HOME/Library/Application Support/pip/pip.conf"
    elif [ -n "$APPDATA_DIR" ] && [ -f "$APPDATA_DIR/pip/pip.ini" ]; then
      pip_conf="$APPDATA_DIR/pip/pip.ini"
    elif [ -f "$HOME/.config/pip/pip.conf" ]; then
      pip_conf="$HOME/.config/pip/pip.conf"
    fi
    [ -n "$pip_conf" ] && MOUNT_ARGS+=("-v" "$(hostpath "$pip_conf"):/root/.config/pip/pip.conf:ro")
  fi

  # --api private CA: mounted where the entrypoint's update-ca-certificates step
  # (shared with the auth-proxy sidecar CA) picks it up. Claude Code's native binary
  # reads the OS trust store, so no NODE_EXTRA_CA_CERTS is needed. A set-but-
  # missing path is fatal: skipping it would fail later at the first request.
  if { [ "$WITH_API" = "1" ] || [ "$WITH_API_DIRECT" = "1" ]; } && [ -n "${CLAUDE_DOCKER_API_CA:-}" ]; then
    if [ ! -f "$CLAUDE_DOCKER_API_CA" ]; then
      echo "claude-docker: CLAUDE_DOCKER_API_CA '$CLAUDE_DOCKER_API_CA' is not a file" >&2
      exit 1
    fi
    MOUNT_ARGS+=("-v" "$(hostpath "$CLAUDE_DOCKER_API_CA"):/usr/local/share/ca-certificates/claude-docker-api.crt:ro")
  fi
}

build_env_args() {
  local v _name
  ENV_VARS=()
  # GH_TOKEN/GITHUB_TOKEN are forwarded verbatim only under --gh-direct: under
  # --gh the token instead goes to the auth-proxy sidecar (see below), never
  # into the agent container.
  [ "$WITH_GH_DIRECT" = "1" ] && ENV_VARS+=(GH_TOKEN GITHUB_TOKEN)
  # GITLAB_TOKEN likewise only under --glab-direct; --glab hands it to the sidecar.
  [ "$WITH_GLAB_DIRECT" = "1" ] && ENV_VARS+=(GITLAB_TOKEN GITLAB_HOST)
  [ "$WITH_GLAB" = "1" ] && ENV_VARS+=(GITLAB_HOST)
  [ "$WITH_AWS" = "1" ]  && ENV_VARS+=(AWS_PROFILE AWS_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN)
  [ "$WITH_TFE" = "1" ]  && ENV_VARS+=(TF_TOKEN_app_terraform_io)
  [ "$WITH_AZ" = "1" ]   && ENV_VARS+=(AZURE_DEVOPS_EXT_PAT AZURE_DEVOPS_ORG_URL)
  # --registry: forward the native registry-config env vars uv/npm/pnpm/pip read.
  # Static, fixed-name vars here; uv's dynamic per-index credential vars (whose
  # names embed a user-chosen index name) are handled by the scan below.
  # UV_NETRC is intentionally omitted: it points uv at a netrc file we no longer
  # mount, so forwarding it would dangle at a host path absent in the container.
  [ "$WITH_REGISTRY" = "1" ] && ENV_VARS+=(npm_config_registry NPM_CONFIG_REGISTRY NODE_AUTH_TOKEN NPM_TOKEN UV_INDEX_URL UV_DEFAULT_INDEX UV_EXTRA_INDEX_URL UV_INDEX UV_KEYRING_PROVIDER PIP_INDEX_URL PIP_EXTRA_INDEX_URL PIP_TRUSTED_HOST PIPENV_PYPI_MIRROR)
  # --api: Claude Code endpoint vars (code.claude.com/docs/en/env-vars). Bedrock/
  # Vertex/Foundry (CLAUDE_CODE_USE_*) are deliberately out of scope for now.
  # DISABLE_EXPERIMENTAL_BETAS: gateways to non-Anthropic models often reject
  # anthropic-beta headers. MAX_CONTEXT_TOKENS: gateway model IDs are unknown to
  # Claude Code, so it can't infer their context window for auto-compact.
  # The endpoint and its credentials are forwarded only under --api-direct;
  # under --api they go to the sidecar and the agent gets placeholders.
  [ "$WITH_API_DIRECT" = "1" ] && ENV_VARS+=(ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY)
  { [ "$WITH_API" = "1" ] || [ "$WITH_API_DIRECT" = "1" ]; } && ENV_VARS+=(ANTHROPIC_CUSTOM_HEADERS ANTHROPIC_MODEL ANTHROPIC_DEFAULT_OPUS_MODEL ANTHROPIC_DEFAULT_SONNET_MODEL ANTHROPIC_DEFAULT_HAIKU_MODEL ANTHROPIC_SMALL_FAST_MODEL CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS CLAUDE_CODE_MAX_CONTEXT_TOKENS)
  # Guarded: bash 3.2 under `set -u` errors on empty-array expansion.
  if [ "${#ENV_VARS[@]}" -gt 0 ]; then
    for v in "${ENV_VARS[@]}"; do
      [ -n "${!v:-}" ] && ENV_ARGS+=("-e" "$v")
    done
  fi
  # uv's per-index credentials are UV_INDEX_<NAME>_USERNAME / _PASSWORD, where
  # <NAME> is a user-chosen index name — a fixed list can't enumerate them. Scan
  # the exported host vars and forward matches, scoped STRICTLY to those two
  # suffixes: a blanket UV_* would drag in path-valued vars like UV_CACHE_DIR that
  # point at host paths absent in the container. Safe under set -u (read assigns).
  if [ "$WITH_REGISTRY" = "1" ]; then
    while IFS= read -r _name; do
      case "$_name" in
        UV_INDEX_*_USERNAME|UV_INDEX_*_PASSWORD)
          [ -n "${!_name:-}" ] && ENV_ARGS+=("-e" "$_name") ;;
      esac
    done < <(compgen -e)
  fi
  return 0
}

discover_tokens() {
  local _ws0 _glab_cfg _glab_remote _glab_default _glab_tried _glab_host _glab_from _glab_discovered=0
  local _glab_origin _glab_unbound _glab_flag=--glab
  [ "$WITH_GLAB_DIRECT" = "1" ] && _glab_flag=--glab-direct
  # GitHub token discovery — shared, unchanged, by --gh and --gh-direct: host
  # env (GH_TOKEN/GITHUB_TOKEN) wins; else fall back to the gh CLI's active
  # token so users authenticated via `gh auth login` don't have to export
  # anything manually; else silent skip (gh absent or not logged in). What
  # differs is disposition: --gh-direct forwards the result into the agent
  # container (below, mirroring the legacy --gh behavior this preserves);
  # --gh instead hands it only to the auth-proxy sidecar, further down.
  GH_DISCOVERED_TOKEN=""
  if { [ "$WITH_GH" = "1" ] || [ "$WITH_GH_DIRECT" = "1" ]; } \
     && [ -z "${GH_TOKEN:-}" ] && [ -z "${GITHUB_TOKEN:-}" ] \
     && command -v gh >/dev/null 2>&1; then
    GH_DISCOVERED_TOKEN=$(gh auth token 2>/dev/null) || true
  fi
  if [ "$WITH_GH_DIRECT" = "1" ] && [ -n "$GH_DISCOVERED_TOKEN" ]; then
    GH_TOKEN="$GH_DISCOVERED_TOKEN"
    export GH_TOKEN
    ENV_ARGS+=("-e" "GH_TOKEN")
  fi
  # Token handed to the --gh auth-proxy sidecar setup below, mirroring the
  # discovery precedence above (host env wins over the gh-CLI fallback). Empty
  # when no token was found either way; set from an exported GH_TOKEN /
  # GITHUB_TOKEN even without --gh, so its users check WITH_GH too.
  GH_HOST_TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-$GH_DISCOVERED_TOKEN}}"
  # GitLab token discovery for --glab, same shape as gh's: host GITLAB_TOKEN
  # wins; else ask host glab for a token, trying GITLAB_HOST alone when set,
  # otherwise the first workspace's origin host and then glab's default host
  # (config.yml's `host`, else gitlab.com). Without a token the in-container
  # glab calls the API unauthenticated, which public projects mask (#126); its
  # config.yml has the keyring off (stage_glab_config). `glab config get token
  # --host` reads the OS keyring, which the read-only config mount can't carry;
  # without --host it never looks at per-host tokens. The origin URL is read as a
  # plain file (no includes) from the repo's common git dir, so worktree and
  # submodule workspaces (.git is a pointer file) resolve to the main repo /
  # module config; symlinked .git or config is skipped, as in the git-config
  # overlay below. Under --glab-direct a discovered token is forwarded by bare
  # name, never on argv; under --glab it goes to the auth-proxy sidecar only.
  # Warn when nothing is found.
  # Explicit GITLAB_TOKEN under --glab-direct needs no host at all (it is
  # forwarded with the other opt-in vars, and the in-container glab picks its
  # host as before); every other case needs the candidate list.
  if { [ "$WITH_GLAB" = "1" ] || [ "$WITH_GLAB_DIRECT" = "1" ]; } \
     && { [ -z "${GITLAB_TOKEN:-}" ] || [ "$WITH_GLAB" = "1" ]; }; then
    _glab_hosts=()
    _glab_origin=""
    if [ -n "${GITLAB_HOST:-}" ]; then
      _glab_hosts=("$GITLAB_HOST")
    else
      _ws0="${SEEN_PATHS[0]}"
      if [ -e "$_ws0/.git" ] && [ ! -L "$_ws0/.git" ]; then
        # git.exe is native under Git Bash and argv conversion is off, so -C
        # needs hostpath(), as for the core.autocrlf lookup in stage_git_overlays.
        _glab_cfg=$(git -C "$(hostpath "$_ws0")" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || true
        if [ -n "$_glab_cfg" ] && [ -f "$_glab_cfg/config" ] && [ ! -L "$_glab_cfg/config" ]; then
          # Read through cat_nofollow so a config swapped for a link mid-launch
          # is refused too; git parses the verified bytes from stdin.
          _glab_remote=$(cat_nofollow "$_glab_cfg" config | git config --file - --get remote.origin.url 2>/dev/null) || true
          # The port of an ssh:// or scp-style (user@host:path) remote is the SSH
          # port, not GitLab's: reduce those to the bare host here. http(s) URLs
          # keep theirs and are trimmed with the other candidates below.
          case "$_glab_remote" in
            http://* | https://*) ;;
            *://*)
              _glab_remote=${_glab_remote#*://}
              _glab_remote=${_glab_remote%%/*}
              _glab_remote=${_glab_remote##*@}
              _glab_remote=${_glab_remote%%:*}
              ;;
            *)
              _glab_remote=${_glab_remote%%:*}
              _glab_remote=${_glab_remote##*@}
              ;;
          esac
          if [ -n "$_glab_remote" ]; then
            _glab_hosts+=("$_glab_remote")
            _glab_origin=$(glab_host_of "$_glab_remote")
          fi
        fi
      fi
      if command -v glab >/dev/null 2>&1; then
        _glab_default=$(GLAB_CHECK_UPDATE=false glab config get host 2>/dev/null) || true
        _glab_hosts+=("${_glab_default:-gitlab.com}")
      else
        # No glab on the host (--glab or --glab-direct, token or not), so no
        # configured default to ask for: use glab's built-in one, gitlab.com.
        # An exported GITLAB_TOKEN then belongs to it; without one nothing
        # below can look a token up, and discovery comes back empty.
        _glab_hosts+=("gitlab.com")
      fi
    fi
    _glab_tried=""
    _glab_host=""
    # The candidate as given, scheme included, for the plain-http check below.
    _glab_from=""
    if [ -n "${GITLAB_TOKEN:-}" ]; then
      # Explicit token (--glab): no lookup ties it to a host, so it belongs to
      # GITLAB_HOST when set, else glab's default host, the last candidate.
      # Never the origin: it may not be a GitLab host at all, and the proxy
      # would then send the token there.
      _glab_from="${_glab_hosts[${#_glab_hosts[@]}-1]}"
      _glab_host=$(glab_host_of "$_glab_from")
    elif command -v glab >/dev/null 2>&1; then
      # `glab config get token --host` answers GITLAB_ACCESS_TOKEN, OAUTH_TOKEN
      # or a legacy root-level `token:` for any host. Such a token is no proof
      # that the origin is a GitLab host, and the origin comes from a writable
      # .git/config: ask for a host that can't exist, and when the origin's
      # answer is that same unbound token, skip the origin. The token then
      # belongs to the default host, as an explicit GITLAB_TOKEN does.
      _glab_unbound=""
      if [ -n "$_glab_origin" ]; then
        _glab_unbound=$(GLAB_CHECK_UPDATE=false glab config get token --host claude-docker.invalid 2>/dev/null) || true
      fi
      # Non-empty whenever glab is on PATH (default host always appended), so
      # the expansion is safe under bash 3.2's set -u.
      for _glab_from in "${_glab_hosts[@]}"; do
        _glab_host=$(glab_host_of "$_glab_from")
        [ -n "$_glab_host" ] || continue
        case ", $_glab_tried, " in *", $_glab_host, "*) continue ;; esac
        GITLAB_TOKEN=$(GLAB_CHECK_UPDATE=false glab config get token --host "$_glab_host" 2>/dev/null) || true
        # Not added to _glab_tried: the default host may be the same one, and
        # there the unbound token is accepted.
        if [ -n "$GITLAB_TOKEN" ] && [ "$GITLAB_TOKEN" = "$_glab_unbound" ] \
           && [ "$_glab_from" = "${_glab_hosts[0]}" ] && [ "$_glab_host" = "$_glab_origin" ]; then
          GITLAB_TOKEN=""
          continue
        fi
        _glab_tried="${_glab_tried:+$_glab_tried, }$_glab_host"
        [ -n "$GITLAB_TOKEN" ] && { _glab_discovered=1; break; }
      done
    fi
    if [ -n "${GITLAB_TOKEN:-}" ]; then
      if [ "$WITH_GLAB" = "1" ]; then
        # Proxied: the token goes to the auth-proxy sidecar only (it is not in
        # ENV_VARS under --glab, so nothing forwards it), which needs a host it
        # can intercept by name over TLS.
        case "$_glab_from" in
          http://*)
            echo "claude-docker: --glab: GitLab host '$_glab_from' is plain http, which the auth proxy can't serve; use --glab-direct" >&2
            exit 1 ;;
        esac
        # IPv4 (only digits and dots before the port) or IPv6 (brackets or
        # more than one colon).
        if [[ "${_glab_host%:*}" != *[!0-9.]* || "$_glab_host" == *\[* || "$_glab_host" == *:*:* ]]; then
          echo "claude-docker: --glab: GitLab host '$_glab_host' is an IP address, which the auth proxy can't intercept by name; use --glab-direct" >&2
          exit 1
        fi
        # The host lands in the Caddyfile as the site address and in
        # --add-host: allow only a hostname with an optional port.
        if ! [[ "$_glab_host" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]]; then
          echo "claude-docker: --glab: GitLab host '$_glab_host' is not a valid host[:port]" >&2
          exit 1
        fi
        GLAB_HOST_TOKEN="$GITLAB_TOKEN"
        GLAB_PROXY_HOST="$_glab_host"
      elif [ "$_glab_discovered" = "1" ]; then
        export GITLAB_TOKEN
        ENV_ARGS+=("-e" "GITLAB_TOKEN")
      fi
      # The token belongs to the host it was found for. Without GITLAB_HOST the
      # in-container glab targets gitlab.com, so pass that host along (a set
      # GITLAB_HOST is already forwarded with the other opt-in vars).
      if [ -z "${GITLAB_HOST:-}" ]; then
        export GITLAB_HOST="$_glab_host"
        ENV_ARGS+=("-e" "GITLAB_HOST")
      fi
    elif command -v glab >/dev/null 2>&1; then
      echo "claude-docker: $_glab_flag: no GitLab token found for ${_glab_tried:-any host}; set GITLAB_HOST=<host> (after host 'glab auth login') or export GITLAB_TOKEN" >&2
    else
      echo "claude-docker: $_glab_flag: glab not on host PATH, no GitLab token to forward; export GITLAB_TOKEN" >&2
    fi
  fi
}

# host[:port] from https://user@host:port/path or a bare host[:port]. Path
# first, so an @ in the path or password can't move the cut.
glab_host_of() {
  local h="$1"
  h=${h#*://}
  h=${h%%/*}
  h=${h##*@}
  printf '%s' "$h"
}

# Scope a credential helper to one host[:port]. git matches credential.<url>
# keys by URL, and an empty host (from e.g. AZURE_DEVOPS_ORG_URL=https://)
# matches every host, while a * glob widens to every host it covers. Anything
# but a plain hostname gets no helper, so the token is never offered beyond
# its forge.
add_cred_helper() {
  local flag=$1 var=$2 host=$3 helper=$4
  if [[ ! "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]+)?$ ]]; then
    echo "claude-docker: $flag: $var has no usable host ('$host'); git over HTTPS gets no credential helper" >&2
    return 0
  fi
  GIT_CFG+=("credential.https://$host.helper" "$helper")
}

# The forwarded forge tokens reach the CLIs but not git: over HTTPS, git has no
# credential helper and fails with "could not read Username". Give it one per
# opted-in forge, each scoped to that forge's host so git never offers a token
# anywhere else. Under --gh and --glab the sidecar injects auth for the forge's
# host, so only --gh-direct and --glab-direct need one. GIT_CONFIG_* env is
# command-line scope: nothing lands in the persistent ~/.gitconfig. SSH remotes
# are left alone (no key or agent in the container); docs/auth.md#ssh-remotes
# covers switching them to HTTPS.
build_git_config() {
  local host i=0
  [ "$WITH_GH_DIRECT" = "1" ] && GIT_CFG+=(credential.https://github.com.helper "!gh auth git-credential")
  if [ "$WITH_GLAB_DIRECT" = "1" ]; then
    # discover_tokens has set GITLAB_HOST to the token's host when it found one.
    host=${GITLAB_HOST:-gitlab.com}
    host=${host#*://}; host=${host%%/*}
    add_cred_helper --glab-direct GITLAB_HOST "$host" "!glab auth git-credential"
  fi
  if [ "$WITH_AZ" = "1" ]; then
    host=${AZURE_DEVOPS_ORG_URL:-https://dev.azure.com}
    host=${host#*://}; host=${host%%/*}
    # \$ stays literal: the PAT is read from env when git runs the helper, so it
    # is never on argv or in the helper string.
    add_cred_helper --az AZURE_DEVOPS_ORG_URL "$host" "!f() { test \"\$1\" = get && echo username=pat && echo \"password=\$AZURE_DEVOPS_EXT_PAT\"; }; f"
  fi
  while [ "$i" -lt "${#GIT_CFG[@]}" ]; do
    ENV_ARGS+=("-e" "GIT_CONFIG_KEY_$((i / 2))=${GIT_CFG[i]}" "-e" "GIT_CONFIG_VALUE_$((i / 2))=${GIT_CFG[i + 1]}")
    i=$((i + 2))
  done
  [ "$i" -gt 0 ] && ENV_ARGS+=("-e" "GIT_CONFIG_COUNT=$((i / 2))")
  return 0
}

forward_git_identity() {
  local git_name git_email
  # Forward host git identity so in-container `git commit` works without a
  # per-invocation `-c user.email=...` dance. Non-opt-in: user.name/user.email
  # are already on every public commit the user has ever made, so there is no
  # credential to gate. The entrypoint writes them to the container's system
  # git config (set_git_identity), not GIT_AUTHOR_* / GIT_COMMITTER_* env:
  # those override every config file, so a repository that sets its own
  # user.email (a work address) would commit under the global one (#1,
  # "your current settings apply"). We deliberately skip signing and other
  # host-specific settings (credential helpers, hooks) that wouldn't work in
  # the container anyway.
  if command -v git >/dev/null 2>&1; then
    if git_name=$(git config --global --get user.name 2>/dev/null) && [ -n "$git_name" ]; then
      ENV_ARGS+=("-e" "CLAUDE_DOCKER_GIT_USER_NAME=$git_name")
    fi
    if git_email=$(git config --global --get user.email 2>/dev/null) && [ -n "$git_email" ]; then
      ENV_ARGS+=("-e" "CLAUDE_DOCKER_GIT_USER_EMAIL=$git_email")
    fi
  fi
}

build_flags_env() {
  local old_ifs DOCKER_FLAGS_CSV ro_count=0 k=0
  # Surface active opt-ins in-container via CLAUDE_DOCKER_FLAGS so the statusline
  # wrapper (below) can tag the session with what was actually granted. Order
  # mirrors the Credential opt-in table in docs/auth.md so the tag reads
  # predictably.
  # --yolo is omitted intentionally: Claude Code already shows the permission
  # mode in its UI, so duplicating it here would just be noise.
  DOCKER_FLAGS=()
  [ "$WITH_AWS" = "1" ]      && DOCKER_FLAGS+=("aws")
  [ "$WITH_GH" = "1" ]       && DOCKER_FLAGS+=("gh")
  [ "$WITH_GH_DIRECT" = "1" ] && DOCKER_FLAGS+=("gh-direct")
  [ "$WITH_GLAB" = "1" ]     && DOCKER_FLAGS+=("glab")
  [ "$WITH_GLAB_DIRECT" = "1" ] && DOCKER_FLAGS+=("glab-direct")
  [ "$WITH_TFE" = "1" ]      && DOCKER_FLAGS+=("tfe")
  [ "$WITH_AZ" = "1" ]       && DOCKER_FLAGS+=("az")
  [ "$WITH_REGISTRY" = "1" ] && DOCKER_FLAGS+=("registry")
  [ "$WITH_NPM_COOLDOWN" = "1" ] && DOCKER_FLAGS+=("npm-cooldown")
  [ "$WITH_API" = "1" ]      && DOCKER_FLAGS+=("api")
  [ "$WITH_API_DIRECT" = "1" ] && DOCKER_FLAGS+=("api-direct")
  [ "$WITH_SECRETS" = "1" ]  && DOCKER_FLAGS+=("secrets")
  [ "$WITH_EGRESS_LOCK" = "1" ] && DOCKER_FLAGS+=("egress-lock")
  [ "$EPHEMERAL" = "1" ]     && DOCKER_FLAGS+=("ephemeral")
  while [ "$k" -lt "${#WORKSPACES[@]}" ]; do
    [ "${WORKSPACES_RO[$k]:-0}" = "1" ] && ro_count=$((ro_count + 1))
    k=$((k + 1))
  done
  if [ "$RO_WORKSPACES" = "1" ] || { [ "$ro_count" -gt 0 ] && [ "$ro_count" -eq "${#WORKSPACES[@]}" ]; }; then
    DOCKER_FLAGS+=("ro")
  elif [ "$ro_count" -gt 0 ]; then
    DOCKER_FLAGS+=("ro-partial")
  fi
  if [ "${#DOCKER_FLAGS[@]}" -gt 0 ]; then
    old_ifs=$IFS; IFS=','; DOCKER_FLAGS_CSV="${DOCKER_FLAGS[*]}"; IFS=$old_ifs
    ENV_ARGS+=("-e" "CLAUDE_DOCKER_FLAGS=$DOCKER_FLAGS_CSV")
  fi
  # The entrypoint writes npm's global config from this (set_npm_cooldown).
  if [ "$WITH_NPM_COOLDOWN" = "1" ]; then ENV_ARGS+=("-e" "CLAUDE_DOCKER_NPM_COOLDOWN=1"); fi
}

# Refuse to start when a host folder that other sessions rely on, $1 and on,
# is within reach of this session: the stage root (each session's staged
# config, plugins and proxy configs, mounted from there) and claude-docker's
# state dir (plugin approvals, egress evidence). A session whose writable
# workspace contains one, or lies inside one, could change what another
# session loads, or approve a plugin for it; read-only stops only this
# session's own mount from writing, not another one's. Compared by device and
# inode (ws_overlap), so a symlink or a different letter case doesn't hide
# it. Each folder must also be a real directory owned by the user: a link an
# earlier session planted there would move every later stage.
guard_host_dirs() {
  local d ws rc
  for d in "$@"; do
    if [ -L "$d" ] || { [ -e "$d" ] && { [ ! -d "$d" ] || [ ! -O "$d" ]; }; }; then
      echo "claude-docker: not starting: $d must be a directory owned by you, not a symlink; remove it and start again" >&2
      exit 1
    fi
    # One that can't be created holds nothing to protect, and no session
    # running as the user can create it either; whatever needs it says so.
    mkdir -p "$d" 2>/dev/null || continue
    rc=0
    ws=$(ws_overlap "$d") || rc=$?
    case $rc in
      0)
        echo "claude-docker: not starting: writable workspace $ws overlaps $d, which other claude-docker sessions load from or keep plugin approvals in, so this session could change what they run. Open a narrower folder, or open this one read-only with --ro=PATH" >&2
        exit 1 ;;
      2)
        echo "claude-docker: not starting: can't resolve $d to check it against the workspaces" >&2
        exit 1 ;;
    esac
  done
}

create_stage() {
  local stage_root
  # Host Claude config parity: mount host config items read-only into the container.
  # Directories: resolve the top-level symlink so Docker gets a real path under
  # /Users (which is the only host path Colima shares into its VM by default;
  # Docker Desktop also shares it). The statusline wrapper is generated content
  # so it still needs a real stage dir — stage that under $HOME for the same
  # reason: /tmp and $TMPDIR are NOT shared by Colima's default mount config,
  # so any bind-mount from those paths silently yields an empty mountpoint in
  # the container. $TMPDIR on macOS is /var/folders/... (not shared by either
  # runtime); /tmp is shared by Docker Desktop only.
  stage_root="$HOME/.cache/claude-docker"
  guard_host_dirs "$stage_root"
  case ${XDG_STATE_HOME:-$HOME/.local/state} in
    /*) guard_host_dirs "${XDG_STATE_HOME:-$HOME/.local/state}/claude-docker" ;;
  esac
  stage=$(mktemp -d "$stage_root/host.XXXXXX") || exit 1

  # Auth-proxy sidecar session identity, derived from the stage-dir
  # suffix so it's already unique (mktemp did the work) with no extra
  # bookkeeping. Named here — immediately after the stage dir exists but
  # before ANY docker resource is created — purely so the EXIT trap below can
  # be extended before there is anything for it to clean up. Actual sidecar
  # creation (gated on a proxied opt-in having a credential) happens further down.
  proxy_sid="${stage##*.}"
  AUTH_PROXY_NETWORK="claude-auth-$proxy_sid"
  AUTH_PROXY_SIDECAR="claude-auth-proxy-$proxy_sid"
  # --egress-lock resources, named the same way for the same reason.
  EGRESS_NETWORK="claude-egress-$proxy_sid"
  EGRESS_OUT_NETWORK="claude-egress-out-$proxy_sid"
  EGRESS_SIDECAR="claude-egress-proxy-$proxy_sid"
  # Under the prune's claude-egress-proxy- prefix; unlabelled, so only a stopped
  # one is removed there (they run with --rm anyway).
  EGRESS_PROBE_CONTROL="$EGRESS_SIDECAR-probe-control"
  EGRESS_PROBE_CHECK="$EGRESS_SIDECAR-probe-check"

  # `case` instead of `[[ ]]` for bash 3.2 friendliness inside the trap string.
  # $HOME/$RUNTIME/$AUTH_PROXY_* are expanded at trap execution time, * is a glob
  # wildcard. The sidecar/network removals are unconditional and tolerate
  # not-yet-existing resources (`|| true`): trap-before-create closes the
  # window where a failure between creating a resource and re-trapping would
  # leak it, so this must be in place before the network/sidecar are created.
  # Egress teardown order matters: egress_save_log reads the proxy's logs,
  # so it runs before the proxy is removed. The egress networks are
  # removed last, because the auth-proxy sidecar may be attached to the internal one.
  # egress_save_log only warns, but `|| true` keeps a failure in it from
  # skipping the removals under set -e. The --egress-allowlist DNS probes run
  # with --rm, so removing them is normally a no-op.
  # The bash 3.2 on macOS prints a "Terminated: 15" line with the source of each
  # killed watcher. `wait` makes that happen while stderr is silenced; kill and
  # wait share one redirect because the line can come right after the kill.
  SIDECAR_WATCHERS=() SESSION_STARTED=0 AUTH_PROXY_SERVICES=""
  trap '
  if [ "${#SIDECAR_WATCHERS[@]}" != 0 ]; then
    { kill "${SIDECAR_WATCHERS[@]}"; wait "${SIDECAR_WATCHERS[@]}"; } 2>/dev/null || true
  fi
  report_sidecar_exit "$AUTH_PROXY_SIDECAR" "auth-proxy sidecar" || true
  [ "$WITH_EGRESS_LOCK" = "1" ] && { report_sidecar_exit "$EGRESS_SIDECAR" "--egress-lock proxy" || true; }
  case "$stage" in "$HOME/.cache/claude-docker/host."*) rm -rf "$stage" ;; esac
  egress_save_log || true
  if [ "$WITH_EGRESS_ALLOWLIST" = "1" ]; then
    "$RUNTIME" rm -f "$EGRESS_PROBE_CONTROL" "$EGRESS_PROBE_CHECK" >/dev/null 2>&1 || true
  fi
  "$RUNTIME" rm -f "$EGRESS_SIDECAR" >/dev/null 2>&1 || true
  "$RUNTIME" rm -f "$AUTH_PROXY_SIDECAR" >/dev/null 2>&1 || true
  "$RUNTIME" network rm "$AUTH_PROXY_NETWORK" >/dev/null 2>&1 || true
  "$RUNTIME" network rm "$EGRESS_NETWORK" "$EGRESS_OUT_NETWORK" >/dev/null 2>&1 || true
  ' EXIT
}

create_egress_networks() {
  # --egress-lock networks, created before the auth-proxy sidecar so that it can join
  # the internal one. The agent's network is --internal: it has no gateway, so
  # a client that ignores the proxy env has no route off the host.
  # The proxy's outbound side gets its own per-session network rather than the
  # engine default. Rootless podman's default (pasta) can't be multi-attached,
  # and a dedicated network keeps other containers away from the proxy port.
  if [ "$WITH_EGRESS_LOCK" = "1" ]; then
    if ! "$RUNTIME" network create --internal "$EGRESS_NETWORK" >/dev/null \
       || ! "$RUNTIME" network create "$EGRESS_OUT_NETWORK" >/dev/null; then
      echo "claude-docker: failed to create the --egress-lock networks — aborting (no container was started)" >&2
      exit 1
    fi
  fi
}


# Auth-proxy sidecar config. Every file below is a constant — quoted heredoc
# delimiters keep the shell out of them, and tests/test_auth_proxy_caddyfile.py
# pins that. Per-run differences reach Caddy only as env ({$VAR} substituted at
# config load, {env.VAR} per request: that is how the credentials get in, so
# they never touch disk) or as *which* files are staged. The root Caddyfile
# imports every staged site snippet; each proxied opt-in contributes one.
stage_proxy_root() {
  mkdir -p "$1/sites" || exit 1
  cat <<'CADDY' >"$1/Caddyfile" || exit 1
{
	admin off
	local_certs
	skip_install_trust
	log {
		output stdout
		format filter {
			wrap json
			request>headers delete
		}
	}
}

import /etc/caddy/sites/*.caddy
CADDY
}

# --gh: github.com / api.github.com / uploads.github.com. api.github.com and
# uploads.github.com take a Bearer token; github.com (git smart-HTTP) takes
# Basic x-access-token:<token> — see the gh-auth-proxy-sidecar design.md.
# header_up REPLACES any client-supplied Authorization, so the placeholder
# GH_TOKEN gh/git send is discarded, never forwarded. The single exception is
# release-asset HEAD probes on github.com, where the header is deleted
# instead of replaced (see the block itself). The policy file is ALWAYS
# staged — the user's snippet when CLAUDE_DOCKER_GH_POLICY is set, an empty
# file otherwise — so the import needs no conditional (validate_opts has
# already rejected a set-but-unreadable path).
# The default policy on api.github.com blocks repository deletion and the REST
# calls that leave access or a data feed behind once the session ends: SSH,
# GPG and signing keys, account emails (a verified one can receive a password
# reset), deploy keys, collaborators, organization invitations and members,
# team members, repository and organization webhooks (added or repointed),
# self-hosted runner registrations, and repository transfers. A PATCH on a
# bare repository or organization path changes its settings, visibility
# included, and Caddy can't read the body to tell those apart, so it is
# refused as a whole. Every route is also matched under its numeric-id alias
# (/repositories/{id}, /organizations/{id}). GitHub's router doesn't decode
# percent-escapes, merge slashes or fold case in these paths (checked against
# api.github.com), and path_regexp sees the decoded, cleaned path, so the
# matches cover every spelling GitHub routes. Best effort: GraphQL and git push
# aren't filtered, and token scope is the real limit.
stage_gh_proxy_site() {
  if [ "$GH_POLICY_READ" = "1" ]; then
    # --egress-allowlist: the bytes validate_allowlist checked, not the path.
    printf '%s' "$GH_POLICY_CONTENT" >"$1/policy.caddy" || exit 1
  elif [ -n "${CLAUDE_DOCKER_GH_POLICY:-}" ]; then
    cp "$CLAUDE_DOCKER_GH_POLICY" "$1/policy.caddy" || exit 1
  else
    : > "$1/policy.caddy" || exit 1
  fi
  cat <<'CADDY' >"$1/sites/gh.caddy" || exit 1
github.com {
	tls internal
	log {
		output stdout
		format json
	}

	# Release-asset HEAD probes go out anonymous. GitHub routes a HEAD that
	# carries *any* Authorization header to a legacy
	# objects.githubusercontent.com pre-signed URL that then answers 401 to
	# every method, while an anonymous HEAD gets the working
	# release-assets.githubusercontent.com CDN — so uv, which probes with HEAD
	# before GET, cannot install from a release-asset URL (issue #22). The
	# credential buys nothing on this endpoint: github.com's web
	# /releases/download/ path does not accept token auth at all, so a private
	# asset 404s with or without it (the supported route for those is the API
	# asset endpoint, i.e. `gh release download`). Scoped to method+path so
	# every request that works today keeps its credential and its route:
	# authenticated GET is untouched (it already redirects to the working CDN),
	# as are git smart-HTTP, /archive/ and /raw/, none of which change route
	# under auth. -Authorization *deletes* rather than replaces, because the
	# placeholder GH_TOKEN gh/git send would trigger the same legacy routing.
	@gh_release_asset_head {
		method HEAD
		path_regexp ^/[^/]+/[^/]+/releases/download/.+
	}
	handle @gh_release_asset_head {
		reverse_proxy {$GH_PROXY_UPSTREAM_GITHUB} {
			header_up -Authorization
		}
	}

	handle {
		reverse_proxy {$GH_PROXY_UPSTREAM_GITHUB} {
			header_up Authorization "{env.GH_PROXY_BASIC}"
		}
	}
}

api.github.com {
	tls internal
	log {
		output stdout
		format json
	}

	# Both routes GitHub serves a repo on: /repos/{owner}/{repo} and the
	# numeric-id alias /repositories/{id} (the form its Link headers use).
	@gh_proxy_repo_delete {
		method DELETE
		path_regexp ^/(repos/[^/]+/[^/]+|repositories/[0-9]+)/?$
	}
	respond @gh_proxy_repo_delete "claude-docker gh-proxy policy: repository deletion is blocked by default. Extend policy via CLAUDE_DOCKER_GH_POLICY, or bypass the proxy entirely with --gh-direct." 403
	@gh_proxy_grant_post {
		method POST
		path_regexp ^/(user/(keys|gpg_keys|ssh_signing_keys|emails)|(repos/[^/]+/[^/]+|repositories/[0-9]+)/(keys|hooks|transfer|actions/runners/(registration-token|generate-jitconfig))|(orgs/[^/]+|organizations/[0-9]+)/(hooks|invitations|teams|actions/runners/(registration-token|generate-jitconfig)))/?$
	}
	respond @gh_proxy_grant_post "claude-docker gh-proxy policy: adding SSH, GPG or signing keys, account emails, deploy keys, webhooks, organization invitations, teams or self-hosted runners, and transferring a repository are blocked by default, since they grant access or a data feed that outlives the session. Extend policy via CLAUDE_DOCKER_GH_POLICY, or bypass the proxy entirely with --gh-direct." 403
	# Teams by numeric id are /organizations/{id}/team/{id}, singular; teams?
	# takes both spellings.
	@gh_proxy_grant_put {
		method PUT
		path_regexp ^/((repos/[^/]+/[^/]+|repositories/[0-9]+)/collaborators/[^/]+|(orgs/[^/]+|organizations/[0-9]+)/(memberships/[^/]+|teams?/[^/]+/(memberships/[^/]+|repos/[^/]+/[^/]+)|organization-roles/(users|teams)/[^/]+/[^/]+|security-managers/teams/[^/]+)|teams/[0-9]+/(memberships/[^/]+|repos/[^/]+/[^/]+))/?$
	}
	respond @gh_proxy_grant_put "claude-docker gh-proxy policy: adding collaborators, organization members or team members, giving a team access to a repository, and assigning organization roles are blocked by default, since they grant access that outlives the session. Extend policy via CLAUDE_DOCKER_GH_POLICY, or bypass the proxy entirely with --gh-direct." 403
	# A team's settings include its parent team, whose repository access the
	# team then inherits.
	@gh_proxy_grant_patch {
		method PATCH
		path_regexp ^/((repos/[^/]+/[^/]+|repositories/[0-9]+|orgs/[^/]+|organizations/[0-9]+)/hooks/[^/]+(/config)?|(repos/[^/]+/[^/]+|repositories/[0-9]+)/invitations/[^/]+|(orgs/[^/]+|organizations/[0-9]+)/teams?/[^/]+|teams/[0-9]+)/?$
	}
	respond @gh_proxy_grant_patch "claude-docker gh-proxy policy: changing a webhook, a pending repository invitation or a team is blocked by default, since it can point a data feed elsewhere or widen access that outlives the session. Extend policy via CLAUDE_DOCKER_GH_POLICY, or bypass the proxy entirely with --gh-direct." 403
	@gh_proxy_settings {
		method PATCH
		path_regexp ^/(repos/[^/]+/[^/]+|repositories/[0-9]+|orgs/[^/]+|organizations/[0-9]+)/?$
	}
	respond @gh_proxy_settings "claude-docker gh-proxy policy: changing a repository's or organization's settings is blocked by default, since visibility and access settings can open access that outlives the session. Bypass the proxy with --gh-direct to change them." 403
	import /etc/caddy/policy.caddy

	reverse_proxy {$GH_PROXY_UPSTREAM_API} {
		header_up Authorization "{env.GH_PROXY_BEARER}"
	}
}

uploads.github.com {
	tls internal
	log {
		output stdout
		format json
	}
	reverse_proxy {$GH_PROXY_UPSTREAM_UPLOADS} {
		header_up Authorization "{env.GH_PROXY_BEARER}"
	}
}
CADDY
}

# --glab: the one GitLab host the token belongs to ({$GLAB_PROXY_SITE},
# host[:port]). Everything sits in `route` so it runs in the written order —
# Caddy otherwise sorts directives, and would run a top-level `respond` (the
# policy, or a user snippet) only after proxying. Client credentials are
# stripped first; then the real one is injected per path class: Bearer on
# /api/ (REST and GraphQL take PATs and OAuth tokens alike), Basic oauth2:<token>
# on git smart-HTTP, nothing anywhere else (web UI paths don't serve glab or
# git). Not on LFS either: the batch response echoes a usable credential back
# to the client (actions.*.header.Authorization). The default policy blocks
# project/group deletion and the REST calls that grant access that outlives
# the session: tokens, SSH/GPG/deploy keys, runner, trigger and cluster-agent
# tokens, project/group members (added, imported or approved), invitations,
# LDAP/SAML group links, shares, transfers, webhooks, integrations, push and
# pull mirrors, pipeline schedules and access-request approvals, plus the admin
# calls that create or edit users and OAuth applications or change instance
# settings. Adding an email is blocked too: a verified secondary address can
# receive a password reset, which hands over the whole account. A PUT on a bare project or group
# path (its settings, visibility included) is refused too: Caddy can't read
# the body to tell a visibility change apart. Best effort: GraphQL is not
# filtered, and token scope is the real limit. Both match the raw request
# URI: path_regexp sees the decoded path, so a URL-encoded project path
# (group%2Fproject) would slip past it. A raw match
# can be dodged by percent-encoding a letter (/api/v4/%70rojects/1), which
# GitLab's router decodes, so a write (DELETE/POST/PUT, what the policy
# checks) that escapes an unreserved character is refused; reads pass, since
# GitLab's own docs encode dots in file paths. Deletion also matches POST:
# Rack::MethodOverride turns a POST carrying _method=delete or
# X-HTTP-Method-Override: DELETE into a DELETE. The only POSTs on a bare
# project or group path are the imports, which are let through. Request
# {http.request.uri} is the origin-form path and query even for an
# absolute-form request line (DELETE https://host/api/...), so the anchored
# matches cover that too. Request headers are dropped from the access log.
stage_glab_proxy_site() {
  if [ "$GLAB_POLICY_READ" = "1" ]; then
    printf '%s' "$GLAB_POLICY_CONTENT" >"$1/glab-policy.caddy" || exit 1
  elif [ -n "${CLAUDE_DOCKER_GLAB_POLICY:-}" ]; then
    cp "$CLAUDE_DOCKER_GLAB_POLICY" "$1/glab-policy.caddy" || exit 1
  else
    : > "$1/glab-policy.caddy" || exit 1
  fi
  cat <<'CADDY' >"$1/sites/glab.caddy" || exit 1
{$GLAB_PROXY_SITE} {
	tls internal
	log {
		output stdout
		format filter {
			wrap json
			request>headers delete
		}
	}

	route {
		request_header -Authorization
		request_header -PRIVATE-TOKEN
		request_header -JOB-TOKEN

		@glab_proxy_api path /api/*
		request_header @glab_proxy_api Authorization "{env.GLAB_PROXY_BEARER}"
		@glab_proxy_git path_regexp (/info/refs|/git-upload-pack|/git-receive-pack)$
		request_header @glab_proxy_git Authorization "{env.GLAB_PROXY_BASIC}"

		@glab_proxy_escaped {
			method DELETE POST PUT
			vars_regexp {http.request.uri} ^[^?]*%(2[DEde]|3[0-9]|4[1-9A-Fa-f]|5[0-9AFaf]|6[1-9A-Fa-f]|7[0-9AEae])
		}
		respond @glab_proxy_escaped "claude-docker glab-proxy policy: a percent-encoded letter, digit or -._~ in the path is refused, since it could hide a blocked call. Send it unencoded, or bypass the proxy entirely with --glab-direct." 403
		@glab_proxy_delete {
			method DELETE POST
			vars_regexp {http.request.uri} ^/+api/+v4/+(projects|groups)/+[^/?]+/*(\?.*)?$
			not {
				method POST
				vars_regexp {http.request.uri} ^/+api/+v4/+(projects|groups)/+(import|remote-import|remote-import-s3)(\.json)?/*(\?.*)?$
			}
		}
		respond @glab_proxy_delete "claude-docker glab-proxy policy: project and group deletion is blocked by default. Extend policy via CLAUDE_DOCKER_GLAB_POLICY, or bypass the proxy entirely with --glab-direct." 403
		@glab_proxy_settings {
			method PUT
			vars_regexp {http.request.uri} ^/+api/+v4/+(projects|groups)/+[^/?]+/*(\?.*)?$
		}
		respond @glab_proxy_settings "claude-docker glab-proxy policy: changing a project's or group's settings is blocked by default, since visibility and access settings can open access that outlives the session. Bypass the proxy with --glab-direct to change them." 403
		@glab_proxy_mint {
			method POST PUT
			vars_regexp {http.request.uri} ^/+api/+v4/+(personal_access_tokens/+[^/?]+/+rotate|user/+personal_access_tokens|users/+[^/?]+/+(personal_access_tokens|impersonation_tokens)|(projects|groups)/+[^/?]+/+(access_tokens|deploy_tokens)(/+[^/?]+/+rotate)?|groups/+[^/?]+/+service_accounts/+[^/?]+/+personal_access_tokens(/+[^/?]+/+rotate)?|deploy_tokens|user/+(keys|gpg_keys|runners|emails)|users/+[^/?]+/+(keys|gpg_keys|emails)|(projects|groups)/+[^/?]+/+deploy_keys(/+[^/?]+/+enable)?|projects/+[^/?]+/+triggers|runners(/+[^/?]+/+reset_authentication_token|/+reset_registration_token)?|(projects|groups)/+[^/?]+/+runners/+reset_registration_token|(projects|groups)/+[^/?]+/+(members|invitations)(/+[^/?]+)?|projects/+[^/?]+/+cluster_agents/+[^/?]+/+tokens|deploy_keys|(projects|groups)/+[^/?]+/+(share|transfer|hooks(/+[^/?]+)?|access_requests/+[^/?]+/+approve)|projects/+[^/?]+/+remote_mirrors(/+[^/?]+)?|projects/+[^/?]+/+mirror/+pull|hooks|projects/+[^/?]+/+import_project_members/+[^/?]+|(projects|groups)/+[^/?]+/+members/+[^/?]+/+approve|groups/+[^/?]+/+(ldap|saml)_group_links(/+[^/?]+)?|(projects|groups)/+[^/?]+/+(integrations|services)(/+[^/?]+)?|projects/+[^/?]+/+pipeline_schedules(/+[^/?]+(/+take_ownership)?)?|users(/+[^/?]+)?|applications|application/+settings)(\.json)?/*(\?.*)?$
		}
		respond @glab_proxy_mint "claude-docker glab-proxy policy: creating or rotating tokens, adding keys, emails, members, group links, shares, webhooks, integrations, push or pull mirrors, approving access requests or members, pipeline schedules, transfers, and the admin calls that create users, OAuth applications or change instance settings are blocked by default, since they grant access or a data feed that outlives the session. Extend policy via CLAUDE_DOCKER_GLAB_POLICY, or bypass the proxy entirely with --glab-direct." 403
		import /etc/caddy/glab-policy.caddy

		reverse_proxy {$GLAB_PROXY_UPSTREAM}
	}
}
CADDY
}

# --api: Claude Code reaches this over the session network as
# ANTHROPIC_BASE_URL=http://claude-docker-api-proxy:8080 — a rewritten base URL,
# not TLS interception, so nothing new has to be trusted for the model
# connection. The upstream is the host's ANTHROPIC_BASE_URL, split into origin
# and path prefix. Host is set to the upstream's (the client's is the sidecar
# name). Port 8080 keeps clear of Caddy's automatic :80 HTTP->HTTPS redirect
# for the gh/glab sites. The credential lines are constants too; which one is
# staged depends on which variable the host set, and a header the host gave no
# value for is removed, so a claude.ai OAuth bearer from the volume never
# reaches the gateway. CLAUDE_DOCKER_API_CA joins the public roots (not
# replaces them) for an https upstream connection.
stage_api_proxy_site() {
  local api_base api_rest
  api_base="${ANTHROPIC_BASE_URL:-https://api.anthropic.com}"
  api_base="${api_base%%[?#]*}"
  while [ "${api_base%/}" != "$api_base" ]; do api_base="${api_base%/}"; done
  api_rest="${api_base#*://}"
  API_PROXY_UPSTREAM="${api_base%%://*}://$(url_authority "$api_base")"
  API_PROXY_PREFIX=""
  case "$api_rest" in */*) API_PROXY_PREFIX="/${api_rest#*/}" ;; esac
  export API_PROXY_UPSTREAM API_PROXY_PREFIX

  : > "$1/api-cred.caddy" || exit 1
  if [ -n "${ANTHROPIC_API_KEY:-}" ]; then
    API_PROXY_KEY="$ANTHROPIC_API_KEY"
    export API_PROXY_KEY
    echo 'request_header x-api-key "{env.API_PROXY_KEY}"' >>"$1/api-cred.caddy" || exit 1
  else
    echo 'request_header -x-api-key' >>"$1/api-cred.caddy" || exit 1
  fi
  if [ -n "${ANTHROPIC_AUTH_TOKEN:-}" ]; then
    API_PROXY_BEARER="Bearer $ANTHROPIC_AUTH_TOKEN"
    export API_PROXY_BEARER
    echo 'request_header Authorization "{env.API_PROXY_BEARER}"' >>"$1/api-cred.caddy" || exit 1
  else
    echo 'request_header -Authorization' >>"$1/api-cred.caddy" || exit 1
  fi

  # Caddy rejects TLS transport settings on an http:// upstream, and a CA has
  # nothing to verify there.
  if [ -n "${CLAUDE_DOCKER_API_CA:-}" ] && [ "${API_PROXY_UPSTREAM%%://*}" = "https" ]; then
    cp "$CLAUDE_DOCKER_API_CA" "$1/api-ca.pem" || exit 1
    cat <<'CADDY' >"$1/api-transport.caddy" || exit 1
transport http {
	tls_trust_pool file /etc/ssl/certs/ca-certificates.crt /etc/caddy/api-ca.pem
}
CADDY
  else
    : > "$1/api-transport.caddy" || exit 1
  fi

  cat <<'CADDY' >"$1/sites/api.caddy" || exit 1
http://claude-docker-api-proxy:8080 {
	log {
		output stdout
		format filter {
			wrap json
			request>headers delete
		}
	}

	route {
		import /etc/caddy/api-cred.caddy
		rewrite * {$API_PROXY_PREFIX}{uri}
		reverse_proxy {$API_PROXY_UPSTREAM} {
			header_up Host {upstream_hostport}
			import /etc/caddy/api-transport.caddy
		}
	}
}
CADDY
}

# --secrets: one site per CLAUDE_DOCKER_SECRET_<NAME>, for the host the user
# bound the key to. $2 is the name, which has passed ^[A-Z0-9_]+$
# (parse_secret_sites) and is the one thing written into the text: the
# heredoc is a constant, and sed puts the name where @NAME@ stands. The site
# address, the upstream and the header name reach Caddy at config load, the
# header value per request, all as environment variables named after the
# secret. Any Authorization header and any header of the configured name the
# client sent are dropped, then the configured header is set to the real
# value, on every request: the whole header is replaced, with no pattern, so
# no byte in the key needs escaping. Request headers are dropped from the
# access log. No policy on what a request may do: the sidecar knows nothing
# about the API behind the host, so the key's own scope is the limit. Two
# rules keep the session from leaving with a credential, whatever the API:
# TRACE is refused before the header is set, since a server that answers it
# sends the request back, key included; and Set-Cookie is dropped from the
# headers of the final response, since a server may answer an authenticated
# call with a session cookie that works without the proxy. The method is
# matched in any case, and with TRACK, which some servers treat as TRACE.
stage_secret_proxy_site() {
  sed "s/@NAME@/$2/g" <<'CADDY' >"$1/sites/secret-$2.caddy" || exit 1
{$SECRET_PROXY_@NAME@_SITE} {
	tls internal
	log {
		output stdout
		format filter {
			wrap json
			request>headers delete
		}
	}

	route {
		@secret_proxy_trace vars_regexp {http.request.method} (?i)^(trace|track)$
		respond @secret_proxy_trace "claude-docker auth-proxy policy: TRACE is refused, since a server that answers it sends the credential back." 405

		request_header -Authorization
		request_header -{$SECRET_PROXY_@NAME@_HEADER}
		request_header {$SECRET_PROXY_@NAME@_HEADER} "{env.SECRET_PROXY_@NAME@_VALUE}"

		reverse_proxy {$SECRET_PROXY_@NAME@_UPSTREAM} {
			header_down -Set-Cookie
		}
	}
}
CADDY
}

# The labels reap_orphaned_sidecars decides by, in SIDECAR_LABELS: when the
# sidecar started and which run.sh (host name, PID namespace and PID) owns it.
set_sidecar_labels() {
  SIDECAR_LABELS=(
    --label "claude-docker.started=$(date +%s)"
    --label "claude-docker.owner=$(uname -n 2>/dev/null || echo unknown):$(pid_ns):$$"
  )
}

start_auth_sidecar() {
  local proxy_dir caddy_dir cfg_loaded ca_ready proxy_exited proxy_logs i entry agent_network
  local tls_active=0 services="" direct_hint="" sidecar_env sidecar_hosts
  local s=0 secret_name secret_site secret_value secret_var secret_user
  # One sidecar per session serves every proxied opt-in that has a credential.
  # --gh / --glab without a host token keep their no-token fallback and add no
  # site; --api always has one (validate_opts), and so does every --secrets
  # entry (parse_secret_sites). --*-direct never reach here.
  if [ "$WITH_GH" = "1" ] && [ -n "$GH_HOST_TOKEN" ]; then
    GH_SIDECAR_ACTIVE=1 tls_active=1
    services="gh" direct_hint="--gh-direct"
  fi
  if [ "$WITH_GLAB" = "1" ] && [ -n "$GLAB_HOST_TOKEN" ]; then
    GLAB_SIDECAR_ACTIVE=1 tls_active=1
    services="${services:+$services, }glab" direct_hint="${direct_hint:+$direct_hint / }--glab-direct"
  fi
  if [ "$WITH_API" = "1" ]; then
    API_SIDECAR_ACTIVE=1
    services="${services:+$services, }api" direct_hint="${direct_hint:+$direct_hint / }--api-direct"
  fi
  if [ "${#SECRET_NAMES[@]}" -gt 0 ]; then
    tls_active=1
    services="${services:+$services, }secrets"
  fi
  [ -n "$services" ] || return 0
  # Only the flags with a -direct form have a way around the proxy.
  [ -z "$direct_hint" ] || direct_hint=", or bypass the proxy with $direct_hint"

  proxy_dir="$stage/auth-proxy"
  caddy_dir="$proxy_dir/caddy"
  stage_proxy_root "$caddy_dir"
  sidecar_env=()
  if [ "$GH_SIDECAR_ACTIVE" = "1" ]; then
    # Real GitHub by default; the test-only CLAUDE_DOCKER_GH_UPSTREAM hook
    # repoints all three at a single mock upstream (undocumented — for the
    # tests/ integration harness only).
    GH_PROXY_UPSTREAM_GITHUB="${CLAUDE_DOCKER_GH_UPSTREAM:-https://github.com}"
    GH_PROXY_UPSTREAM_API="${CLAUDE_DOCKER_GH_UPSTREAM:-https://api.github.com}"
    GH_PROXY_UPSTREAM_UPLOADS="${CLAUDE_DOCKER_GH_UPSTREAM:-https://uploads.github.com}"
    # Complete header values, scheme prefix included, computed host-side. tr -d
    # '\n' is required: GNU base64 wraps at 76 columns (the encoded credential
    # exceeds that), BSD base64 does not.
    GH_PROXY_BASIC="Basic $(printf '%s' "x-access-token:$GH_HOST_TOKEN" | base64 | tr -d '\n')" || exit 1
    GH_PROXY_BEARER="Bearer $GH_HOST_TOKEN"
    export GH_PROXY_UPSTREAM_GITHUB GH_PROXY_UPSTREAM_API GH_PROXY_UPSTREAM_UPLOADS GH_PROXY_BASIC GH_PROXY_BEARER
    stage_gh_proxy_site "$caddy_dir"
    sidecar_env+=(-e GH_PROXY_BEARER -e GH_PROXY_BASIC -e GH_PROXY_UPSTREAM_GITHUB -e GH_PROXY_UPSTREAM_API -e GH_PROXY_UPSTREAM_UPLOADS)
  fi
  if [ "$GLAB_SIDECAR_ACTIVE" = "1" ]; then
    # Caddy can't serve TLS and plain HTTP on one port.
    if [ "$API_SIDECAR_ACTIVE" = "1" ] && [ "${GLAB_PROXY_HOST##*:}" = "8080" ]; then
      echo "claude-docker: --glab on port 8080 collides with the --api proxy port; use --glab-direct or --api-direct" >&2
      exit 1
    fi
    GLAB_PROXY_SITE="$GLAB_PROXY_HOST"
    # Test-only hook, like CLAUDE_DOCKER_GH_UPSTREAM.
    GLAB_PROXY_UPSTREAM="${CLAUDE_DOCKER_GLAB_UPSTREAM:-https://$GLAB_PROXY_HOST}"
    GLAB_PROXY_BEARER="Bearer $GLAB_HOST_TOKEN"
    GLAB_PROXY_BASIC="Basic $(printf '%s' "oauth2:$GLAB_HOST_TOKEN" | base64 | tr -d '\n')" || exit 1
    export GLAB_PROXY_SITE GLAB_PROXY_UPSTREAM GLAB_PROXY_BEARER GLAB_PROXY_BASIC
    stage_glab_proxy_site "$caddy_dir"
    sidecar_env+=(-e GLAB_PROXY_SITE -e GLAB_PROXY_UPSTREAM -e GLAB_PROXY_BEARER -e GLAB_PROXY_BASIC)
  fi
  if [ "$API_SIDECAR_ACTIVE" = "1" ]; then
    stage_api_proxy_site "$caddy_dir"
    sidecar_env+=(-e API_PROXY_UPSTREAM -e API_PROXY_PREFIX)
    [ -n "${ANTHROPIC_API_KEY:-}" ] && sidecar_env+=(-e API_PROXY_KEY)
    [ -n "${ANTHROPIC_AUTH_TOKEN:-}" ] && sidecar_env+=(-e API_PROXY_BEARER)
  fi
  while [ "$s" -lt "${#SECRET_NAMES[@]}" ]; do
    secret_name="${SECRET_NAMES[$s]}"
    secret_site="${SECRET_HOSTS[$s]}${SECRET_PORTS[$s]:+:${SECRET_PORTS[$s]}}"
    # The complete header value, computed host-side like the gh and glab ones.
    secret_var="${SECRET_VARS[$s]}" secret_user="${SECRET_USERVARS[$s]}"
    case "${SECRET_SCHEMES[$s]}" in
      bearer) secret_value="Bearer $(host_env_value "$secret_var")" ;;
      basic) secret_value="Basic $(printf '%s' "$(host_env_value "$secret_user"):$(host_env_value "$secret_var")" | base64 | tr -d '\n')" || exit 1 ;;
      *) secret_value="$(host_env_value "$secret_var")" ;;
    esac
    export "SECRET_PROXY_${secret_name}_SITE=$secret_site" \
      "SECRET_PROXY_${secret_name}_UPSTREAM=https://$secret_site" \
      "SECRET_PROXY_${secret_name}_HEADER=${SECRET_HEADERS[$s]}" \
      "SECRET_PROXY_${secret_name}_VALUE=$secret_value"
    stage_secret_proxy_site "$caddy_dir" "$secret_name"
    sidecar_env+=(-e "SECRET_PROXY_${secret_name}_SITE" -e "SECRET_PROXY_${secret_name}_UPSTREAM"
      -e "SECRET_PROXY_${secret_name}_HEADER" -e "SECRET_PROXY_${secret_name}_VALUE")
    s=$((s + 1))
  done
  secret_value=""

  if ! "$RUNTIME" network create "$AUTH_PROXY_NETWORK" >/dev/null; then
    echo "claude-docker: failed to create network '$AUTH_PROXY_NETWORK' for the auth-proxy sidecar — aborting (no credential was forwarded)" >&2
    exit 1
  fi

  # No published ports: the sidecar is reachable only from the agent
  # container, over the session-private network created above. Capabilities
  # dropped to the one Caddy needs (binding <1024 as non-root). Credentials go
  # in by bare name (-e NAME, no value) so they never appear in the docker
  # CLI's argv: /proc/<pid>/cmdline is world-readable on Linux, while environ
  # is owner-only. Deliberately NOT --rm: `run -d` reports success as soon as
  # the container *starts*, so a Caddy that exits immediately (most often an
  # invalid policy snippet) needs its logs to diagnose — with --rm the
  # container, and its logs, would already be gone by the time we notice. The
  # EXIT trap removes it on session end; a stray from a hard-killed run.sh is
  # swept by the next start's prune (set_sidecar_labels says how it knows).
  # The sidecar dials the upstreams itself, so it needs the static entries too.
  sidecar_hosts=()
  for entry in ${ADD_HOSTS[@]+"${ADD_HOSTS[@]}"}; do
    sidecar_hosts+=("--add-host" "$entry")
  done
  set_sidecar_labels
  if ! "$RUNTIME" run -d \
      --name "$AUTH_PROXY_SIDECAR" \
      --network "$AUTH_PROXY_NETWORK" \
      --cap-drop ALL --cap-add NET_BIND_SERVICE \
      --security-opt no-new-privileges \
      "${SIDECAR_LABELS[@]}" \
      "${sidecar_env[@]}" \
      ${sidecar_hosts[@]+"${sidecar_hosts[@]}"} \
      -v "$(hostpath "$caddy_dir"):/etc/caddy:ro" \
      "$PROXY_IMAGE" >/dev/null; then
    echo "claude-docker: failed to start the auth-proxy sidecar ($PROXY_IMAGE) — aborting; no credential was forwarded into any container. Try '$RUNTIME pull $PROXY_IMAGE'$direct_hint." >&2
    exit 1
  fi

  # Ready once Caddy reports its config loaded and, when a TLS site is staged,
  # its local CA root is copyable (Caddy materializes it at config load, not on
  # first handshake — so this is a startup-race guard). ~15s budget, short
  # retries. An --api-only sidecar has no TLS site and so no CA.
  cfg_loaded=0
  ca_ready=0
  proxy_exited=0
  i=0
  while [ "$i" -lt 15 ]; do
    # Logs captured first: grep -q on a pipe exits at the match, and under
    # pipefail the SIGPIPE'd logs call would fail the whole check.
    if [ "$cfg_loaded" = "0" ]; then
      proxy_logs=$("$RUNTIME" logs "$AUTH_PROXY_SIDECAR" 2>&1) || true
      case "$proxy_logs" in *'serving initial configuration'*) cfg_loaded=1 ;; esac
    fi
    if [ "$cfg_loaded" = "1" ]; then
      [ "$tls_active" = "0" ] && { ca_ready=1; break; }
      # The destination is a host path handed to the native engine, so it needs
      # hostpath() like every bind-mount source — MSYS argv conversion is off.
      if "$RUNTIME" cp "$AUTH_PROXY_SIDECAR:/data/caddy/pki/authorities/local/root.crt" "$(hostpath "$proxy_dir/root.crt")" >/dev/null 2>&1; then
        ca_ready=1
        break
      fi
    fi
    # Distinguish "still starting" from "already dead" so a config error is
    # reported as itself instead of waiting out the budget.
    if [ -z "$("$RUNTIME" ps -q --filter "name=^$AUTH_PROXY_SIDECAR$" 2>/dev/null)" ]; then
      proxy_exited=1
      break
    fi
    sleep 1
    i=$((i + 1))
  done
  if [ "$proxy_exited" = "1" ]; then
    echo "claude-docker: the auth-proxy sidecar exited during startup — aborting; no credential was forwarded into any container. Caddy's own error follows (an invalid CLAUDE_DOCKER_GH_POLICY / CLAUDE_DOCKER_GLAB_POLICY snippet is the usual cause):" >&2
    "$RUNTIME" logs "$AUTH_PROXY_SIDECAR" 2>&1 | tail -15 | sed 's/^/  | /' >&2
    exit 1
  fi
  if [ "$ca_ready" != "1" ]; then
    if [ "$cfg_loaded" = "1" ]; then
      echo "claude-docker: auth-proxy sidecar did not produce a CA certificate within 15s — aborting; no credential was forwarded into any container. The sidecar is still running; inspect it with '$RUNTIME logs $AUTH_PROXY_SIDECAR' (it is removed when this command exits)." >&2
    else
      echo "claude-docker: auth-proxy sidecar did not load its config within 15s — aborting; no credential was forwarded into any container. The sidecar is still running; inspect it with '$RUNTIME logs $AUTH_PROXY_SIDECAR' (it is removed when this command exits)." >&2
    fi
    exit 1
  fi

  # Under --egress-lock the agent sits only on the internal egress network, so
  # the sidecar joins that too (keeping claude-auth-<id> for its own route to
  # the upstreams), and every address below is the one on the egress network.
  # The egress proxy resolves the same names to it (see start_egress_sidecar).
  agent_network="$AUTH_PROXY_NETWORK"
  if [ "$WITH_EGRESS_LOCK" = "1" ]; then
    agent_network="$EGRESS_NETWORK"
    if ! "$RUNTIME" network connect "$EGRESS_NETWORK" "$AUTH_PROXY_SIDECAR" >/dev/null; then
      echo "claude-docker: failed to attach the auth-proxy sidecar to '$EGRESS_NETWORK' — aborting; no credential was forwarded into any container." >&2
      exit 1
    fi
  fi

  proxy_ip=$("$RUNTIME" inspect --format "{{(index .NetworkSettings.Networks \"$agent_network\").IPAddress}}" "$AUTH_PROXY_SIDECAR" 2>/dev/null) || true
  if [ -z "$proxy_ip" ]; then
    echo "claude-docker: could not determine the auth-proxy sidecar's network address — aborting; no credential was forwarded into any container." >&2
    exit 1
  fi

  # Wire the agent container: redirect only the hostnames that need a
  # credential to the sidecar (--add-host rewrites resolution inside the agent
  # container only — see the gh-auth-proxy-sidecar design.md on why this beats
  # a network alias), and hand each CLI a placeholder that satisfies its "am I
  # authenticated" check without being a usable credential.
  # start_egress_sidecar adds --network itself.
  [ "$WITH_EGRESS_LOCK" = "1" ] || MOUNT_ARGS+=("--network" "$AUTH_PROXY_NETWORK")
  if [ "$GH_SIDECAR_ACTIVE" = "1" ]; then
    MOUNT_ARGS+=(
      "--add-host" "github.com:$proxy_ip"
      "--add-host" "api.github.com:$proxy_ip"
      "--add-host" "uploads.github.com:$proxy_ip"
    )
    ENV_ARGS+=("-e" "GH_TOKEN=claude-docker-proxy")
  fi
  if [ "$GLAB_SIDECAR_ACTIVE" = "1" ]; then
    MOUNT_ARGS+=("--add-host" "${GLAB_PROXY_HOST%%:*}:$proxy_ip")
    ENV_ARGS+=("-e" "GITLAB_TOKEN=claude-docker-proxy")
  fi
  if [ "$API_SIDECAR_ACTIVE" = "1" ]; then
    MOUNT_ARGS+=("--add-host" "claude-docker-api-proxy:$proxy_ip")
    ENV_ARGS+=("-e" "ANTHROPIC_BASE_URL=http://claude-docker-api-proxy:8080")
    [ -n "${ANTHROPIC_API_KEY:-}" ] && ENV_ARGS+=("-e" "ANTHROPIC_API_KEY=claude-docker-proxy")
    [ -n "${ANTHROPIC_AUTH_TOKEN:-}" ] && ENV_ARGS+=("-e" "ANTHROPIC_AUTH_TOKEN=claude-docker-proxy")
  fi
  # --secrets: the key's variable holds a placeholder that names the secret,
  # so a script that checks it is set keeps working. A basic user is not a
  # secret and goes in by name (parse_secret_sites made sure it is no key).
  s=0
  while [ "$s" -lt "${#SECRET_NAMES[@]}" ]; do
    MOUNT_ARGS+=("--add-host" "${SECRET_HOSTS[$s]}:$proxy_ip")
    ENV_ARGS+=("-e" "${SECRET_VARS[$s]}=claude-docker-secret:${SECRET_NAMES[$s]}")
    [ -z "${SECRET_USERVARS[$s]}" ] || ENV_ARGS+=("-e" "${SECRET_USERVARS[$s]}")
    s=$((s + 1))
  done
  # The session CA, for the TLS-intercepted sites only. UV_SYSTEM_CERTS makes uv
  # read the OS trust store instead of the webpki roots bundled into its rustls
  # client — without it uv is the one shipped tool that trusts neither the
  # system bundle nor NODE_EXTRA_CA_CERTS, so every intercepted fetch fails
  # "invalid peer certificate: UnknownIssuer" while git, gh and curl work (issue
  # #22). Full verification is preserved: uv verifies against the same
  # entrypoint-installed session root. (Env name over the deprecated
  # UV_NATIVE_TLS; both are honoured by the pinned uv, only the new one is
  # warning-free.)
  if [ "$tls_active" = "1" ]; then
    MOUNT_ARGS+=("-v" "$(hostpath "$proxy_dir/root.crt"):/usr/local/share/ca-certificates/claude-docker-auth-proxy.crt:ro")
    ENV_ARGS+=(
      "-e" "NODE_EXTRA_CA_CERTS=/usr/local/share/ca-certificates/claude-docker-auth-proxy.crt"
      "-e" "UV_SYSTEM_CERTS=1"
    )
  fi
  AUTH_PROXY_SERVICES="$services"
  echo "claude-docker: auth-proxy sidecar '$AUTH_PROXY_SIDECAR' is active for $services — view the audit log with: $RUNTIME logs $AUTH_PROXY_SIDECAR" >&2
}

# Whether $1 (case-insensitive) is a name the active auth-proxy sidecar
# answers for, so it must keep resolving to the sidecar.
sidecar_name() {
  local name h
  name=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  for h in ${SECRET_HOSTS[@]+"${SECRET_HOSTS[@]}"}; do
    [ "$name" = "$h" ] && return 0
  done
  case "$name" in
    github.com|api.github.com|uploads.github.com) [ "$GH_SIDECAR_ACTIVE" = "1" ] && return 0 ;;
    claude-docker-api-proxy) [ "$API_SIDECAR_ACTIVE" = "1" ] && return 0 ;;
  esac
  [ "$GLAB_SIDECAR_ACTIVE" = "1" ] \
    && [ "$name" = "$(printf '%s' "${GLAB_PROXY_HOST%%:*}" | tr '[:upper:]' '[:lower:]')" ]
}

# CLAUDE_DOCKER_ADD_HOSTS entries for the agent container. The hosts the
# sidecar intercepts are skipped: they must keep resolving to the sidecar.
build_host_args() {
  local entry
  for entry in ${ADD_HOSTS[@]+"${ADD_HOSTS[@]}"}; do
    if sidecar_name "${entry%%:*}"; then
      echo "claude-docker: CLAUDE_DOCKER_ADD_HOSTS entry '$entry' skipped for the agent container: it resolves to the auth-proxy sidecar" >&2
      continue
    fi
    MOUNT_ARGS+=("--add-host" "$entry")
  done
}

# --egress-allowlist: save the squid config the proxy runs with next to the
# session's log, before the proxy starts. The EXIT trap removes the stage
# before it saves the log, so the stage copy is gone by then. Fatal, unlike
# the log copy at teardown: without it the evidence can't show the rules.
egress_save_conf() {
  local conf="$EGRESS_LOG_DIR/$1-$proxy_sid.conf" old_umask rc=0
  [ "$WITH_EGRESS_ALLOWLIST" = "1" ] || return 0
  old_umask=$(umask)
  umask 077
  { mkdir -p "$EGRESS_LOG_DIR" && chmod 700 "$EGRESS_LOG_DIR" \
    && cp "$stage/egress-squid.conf" "$conf" && chmod 600 "$conf"; } 2>/dev/null || rc=1
  umask "$old_umask"
  if [ "$rc" != "0" ]; then
    echo "claude-docker: could not save the --egress-allowlist squid config to $conf — aborting (the proxy was never started)" >&2
    exit 1
  fi
}

# --egress-allowlist: DNS must be closed on the agent's internal network.
# Docker before 26 still forwards external names from an internal network,
# which would let the agent leak data in a name squid never sees. Two probes
# from the agent image, before any sidecar starts, so a failure leaves none
# running: the control, on the proxy's outbound network, must resolve
# example.org (otherwise DNS is down and the check proves nothing); the
# check, on the internal network, must get an answer without an address.
# A timeout or a refused connection fails, so the result doesn't depend on
# timing. node, not getent (which can't tell a timeout from not-found); the
# 3s timeout is in the script, as macOS has no `timeout`.
egress_probe() {
  local name="$1" network="$2"
  "$RUNTIME" run --rm --name "$name" --network "$network" \
    --user "$HOST_UID:$HOST_GID" --cap-drop ALL --security-opt no-new-privileges \
    --entrypoint node "$IMAGE" -e \
    'new (require("dns").promises.Resolver)({timeout:3000,tries:1}).resolve4("example.org").then(a=>console.log("ADDR "+a[0]),e=>console.log("ERR "+e.code))' \
    2>/dev/null | tail -1
}

egress_dns_probe() {
  local out code
  [ "$WITH_EGRESS_ALLOWLIST" = "1" ] || return 0
  out=$(egress_probe "$EGRESS_PROBE_CONTROL" "$EGRESS_OUT_NETWORK") || true
  case "$out" in
    "ADDR "*) ;;
    *) echo "claude-docker: --egress-allowlist: the DNS check is inconclusive: example.org did not resolve from the proxy's network (${out:-no result}) — aborting (no container was started)" >&2
       exit 1 ;;
  esac
  out=$(egress_probe "$EGRESS_PROBE_CHECK" "$EGRESS_NETWORK") || true
  case "$out" in
    "ADDR "*)
      echo "claude-docker: --egress-allowlist: DNS is open on the agent's internal network ($RUNTIME resolved example.org there; Docker 26 or later doesn't) — aborting (no container was started)" >&2
      exit 1 ;;
    "ERR "*)
      for code in $EGRESS_DNS_CLOSED_CODES; do
        [ "$out" = "ERR $code" ] && return 0
      done ;;
  esac
  echo "claude-docker: --egress-allowlist: the DNS check on the agent's internal network failed (${out:-no result}); its resolver must answer without an address — aborting (no container was started)" >&2
  exit 1
}

egress_listening() { "$RUNTIME" logs "$EGRESS_SIDECAR" 2>&1 | grep -q 'Accepting HTTP Socket connections'; }

start_egress_sidecar() {
  local egress_wait egress_ip egress_url started entry via EGRESS_SIDECAR_ARGS
  # --egress-lock proxy sidecar: squid from its own image (ensure_egress_image;
  # see openspec/specs/api-egress-policy).
  # The lifecycle mirrors the auth-proxy sidecar: `run -d` without --rm so a crash
  # leaves logs to diagnose, exited-during-startup detection, and a fail-closed
  # abort on every path. The agent container is never started without the proxy.
  if [ "$WITH_EGRESS_LOCK" = "1" ]; then
    EGRESS_SIDECAR_ARGS=()
    # squid's hosts_file is /etc/hosts, so a proxied name lands on the
    # auth-proxy sidecar, which still terminates TLS and injects the credential.
    if [ "$GH_SIDECAR_ACTIVE" = "1" ]; then
      EGRESS_SIDECAR_ARGS+=(
        "--add-host" "github.com:$proxy_ip"
        "--add-host" "api.github.com:$proxy_ip"
        "--add-host" "uploads.github.com:$proxy_ip"
      )
    fi
    if [ "$GLAB_SIDECAR_ACTIVE" = "1" ]; then
      EGRESS_SIDECAR_ARGS+=("--add-host" "${GLAB_PROXY_HOST%%:*}:$proxy_ip")
    fi
    if [ "$API_SIDECAR_ACTIVE" = "1" ]; then
      EGRESS_SIDECAR_ARGS+=("--add-host" "claude-docker-api-proxy:$proxy_ip")
    fi
    for entry in ${SECRET_HOSTS[@]+"${SECRET_HOSTS[@]}"}; do
      EGRESS_SIDECAR_ARGS+=("--add-host" "$entry:$proxy_ip")
    done
    # squid resolves every name the agent connects to, so it needs the
    # CLAUDE_DOCKER_ADD_HOSTS entries too: the agent's own /etc/hosts is never
    # consulted for a proxied connection. Names served by the auth-proxy
    # sidecar stay on it (build_host_args warns about those).
    for entry in ${ADD_HOSTS[@]+"${ADD_HOSTS[@]}"}; do
      sidecar_name "${entry%%:*}" && continue
      EGRESS_SIDECAR_ARGS+=("--add-host" "$entry")
    done
    # For the evidence (egress_save_log): set before the proxy starts, so
    # every later exit leaves the trap a defined value.
    egress_add_hosts=()
    for entry in ${EGRESS_SIDECAR_ARGS[@]+"${EGRESS_SIDECAR_ARGS[@]}"}; do
      [ "$entry" = "--add-host" ] || egress_add_hosts+=("$entry")
    done
    ensure_egress_image
    started=$(date -u +%Y%m%dT%H%M%SZ)
    gen_egress_squid_conf >"$stage/egress-squid.conf" || exit 1
    egress_save_conf "$started"
    agent_image_id=$("$RUNTIME" image inspect --format '{{.Id}}' "$IMAGE" 2>/dev/null || echo unknown)
    egress_proxy_image_id=$("$RUNTIME" image inspect --format '{{.Id}}' "$EGRESS_IMAGE" 2>/dev/null || echo unknown)

    # Runs as squid's own unprivileged user with no capabilities: port 3128
    # needs none, and the proxy holds no secret. egress_started, which makes
    # the EXIT trap save a log, is set only once the container exists: a proxy
    # that never started has no log to save.
    # Plus the base name of this session's evidence files, so the prune can
    # save the log of a proxy whose run.sh was killed under the same name.
    set_sidecar_labels
    SIDECAR_LABELS+=(--label "claude-docker.log=$started-$proxy_sid")
    if ! "$RUNTIME" run -d \
        --name "$EGRESS_SIDECAR" \
        --network "$EGRESS_OUT_NETWORK" \
        --user squid \
        --cap-drop ALL \
        --security-opt no-new-privileges \
        "${SIDECAR_LABELS[@]}" \
        ${EGRESS_SIDECAR_ARGS[@]+"${EGRESS_SIDECAR_ARGS[@]}"} \
        -v "$(hostpath "$stage/egress-squid.conf"):/etc/squid/squid.conf:ro" \
        --entrypoint /usr/sbin/squid \
        "$EGRESS_IMAGE" -N >/dev/null; then
      echo "claude-docker: failed to start the --egress-lock proxy ($EGRESS_IMAGE) — aborting (the agent container was never started)" >&2
      exit 1
    fi
    egress_started="$started"
    if ! "$RUNTIME" network connect "$EGRESS_NETWORK" "$EGRESS_SIDECAR" >/dev/null; then
      echo "claude-docker: failed to join the --egress-lock proxy to network $EGRESS_NETWORK — aborting (the agent container was never started)" >&2
      exit 1
    fi

    egress_wait=0
    wait_sidecar "$EGRESS_SIDECAR" egress_listening || egress_wait=$?
    [ "$egress_wait" = "0" ] && egress_ready=1
    if [ "$egress_wait" != "0" ]; then
      if [ "$egress_wait" = "2" ]; then
        echo "claude-docker: the --egress-lock proxy exited during startup — aborting (the agent container was never started). squid's own error follows:" >&2
      else
        echo "claude-docker: the --egress-lock proxy was not accepting connections within 15s — aborting (the agent container was never started). Its log follows:" >&2
      fi
      "$RUNTIME" logs "$EGRESS_SIDECAR" 2>&1 | tail -15 | sed 's/^/  | /' >&2
      exit 1
    fi

    egress_ip=$("$RUNTIME" inspect --format "{{(index .NetworkSettings.Networks \"$EGRESS_NETWORK\").IPAddress}}" "$EGRESS_SIDECAR" 2>/dev/null) || true
    if [ -z "$egress_ip" ]; then
      echo "claude-docker: could not determine the --egress-lock proxy's address — aborting (the agent container was never started)" >&2
      exit 1
    fi

    # Both spellings: curl reads only lowercase http_proxy, while other tools
    # prefer the uppercase names. Loopback is the only thing that bypasses the
    # proxy. GitHub deliberately does NOT bypass it under --gh: no_proxy=github.com
    # would also match codeload.github.com, which has no direct route.
    egress_url="http://$egress_ip:3128"
    gen_egress_managed_settings "$egress_url" >"$stage/egress-managed-settings.json" || exit 1
    MOUNT_ARGS+=("--network" "$EGRESS_NETWORK"
      "-v" "$(hostpath "$stage/egress-managed-settings.json"):/etc/claude-code/managed-settings.json:ro")
    ENV_ARGS+=(
      "-e" "http_proxy=$egress_url" "-e" "https_proxy=$egress_url"
      "-e" "HTTP_PROXY=$egress_url" "-e" "HTTPS_PROXY=$egress_url"
      "-e" "no_proxy=$EGRESS_NO_PROXY" "-e" "NO_PROXY=$EGRESS_NO_PROXY"
      # Telemetry, error reports and the updater: Anthropic hosts the proxy
      # refuses anyway. Off, so they don't fill the log with denied requests.
      "-e" "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"
      # The official plugin marketplace's auto-install, which that switch
      # doesn't cover: downloads.claude.ai on every start, then github.com.
      "-e" "CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL=1"
      # Tells entrypoint.sh to approve ANTHROPIC_API_KEY up front, so Claude
      # Code's first-run connectivity check (api.anthropic.com) is skipped.
      "-e" "CLAUDE_DOCKER_EGRESS_LOCK=1"
    )
    via=""
    [ "$API_SIDECAR_ACTIVE" = "1" ] && via=" (via the auth-proxy sidecar)"
    echo "claude-docker: egress proxy '$EGRESS_SIDECAR' is active; model traffic goes only to $egress_api_host$via, connections through it are logged to $EGRESS_LOG_DIR" >&2
  fi
}

# --- Forwarded plugins (<config-dir>/plugins.docker/) ---
#
# A plugin's hooks, MCP, LSP and monitor processes start without a permission
# prompt and see every credential the session's opt-ins expose. A plugin whose
# files a session could change would let that session run code in every later
# one, --ephemeral included. So a plugin is loaded only when (1) neither it,
# its git dirs, the plugins.docker folder, the config dir nor the approval
# store overlaps a writable workspace of this session, and (2) its staged copy
# matches what the user last approved on the host. (1) protects the session
# that has the checkout open; (2) covers sessions that had it earlier.
# The stage dir is on the host, so the staged copy is mounted read-only at
# PLUGINS_SRC only for the entrypoint, which copies each approved plugin into
# the container's own filesystem at PLUGINS_MOUNT and keeps it only when the
# copy's manifest hash matches the approved one run.sh passes in
# CLAUDE_DOCKER_PLUGINS. claude loads that copy, which nothing outside the
# container can change. PLUGINS_MOUNT is outside /root, so nothing a plugin
# resolves by walking up parent directories (Node's node_modules lookup) lands
# on a volume a session writes.
PLUGINS_MOUNT=/run/claude-docker/plugins
PLUGINS_SRC=/run/claude-docker/plugins.src
# Most files the approval prompt lists one by one; the rest are counted.
PLUGINS_LIST_MAX=40

# Whether a terminal is there to ask on. A function so the tests can stand in.
plugin_tty() { [ -t 0 ] && [ -t 2 ]; }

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

# Where approvals for the current config dir live: one manifest per plugin,
# keyed by the config dir's physical path so --claude-dir profiles don't share
# approvals. On the host only, never mounted. A relative XDG_STATE_HOME is
# refused (the XDG spec says to ignore one): it would put approvals wherever
# claude-docker happens to be started.
plugin_state_dir() {
  local base="${XDG_STATE_HOME:-$HOME/.local/state}" cfg key
  case $base in /*) ;; *) return 1 ;; esac
  cfg=$(cd -P "$CLAUDE_CONFIG_DIR" 2>/dev/null && pwd -P) || return 1
  key=$(printf '%s' "$cfg" | sha256_stdin) || return 1
  printf '%s\n' "$base/claude-docker/plugins/$key"
}

# Manifest of staged plugin dir $1: one line per entry, sorted by path,
# tab-separated type, executable bit, SHA-256 of contents or link target,
# relative path. run.sh hashes the staged copy for the approval; the
# entrypoint hashes its own copy inside the container again and loads the
# plugin only when the two match, so a change to the stage dir after approval
# (another session can reach it through a workspace) is never loaded. The
# entrypoint keeps an identical copy of this function and of sha256_cmd and
# sha256_stdin (a bats test compares them). Files are hashed in batches (one
# process per few thousand files, not per file). Fails on a name with anything
# but printable ASCII (an escape sequence, a C1 control or a bidi override in a
# name could redraw or reorder the approval prompt) or a backslash (sha256sum
# escapes those in its output), on an entry that is not a file, folder or
# link, and on any read error.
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

# The entries that differ between approved manifest $1 (may be missing) and
# new manifest $2. Prints a summary line, then one
# "added|removed|changed<TAB>path" line per entry (a folder with a trailing /),
# those that may run code first and marked " (may run code)", at most
# PLUGINS_LIST_MAX of them. Every file may run code except a non-executable
# image and one named exactly README, LICENSE, LICENCE, COPYING, NOTICE or
# CHANGELOG, bare or with .md or .txt: a plugin.json can point hooks, MCP, LSP
# and monitor config at any path, a hook can run any file with an interpreter
# (so hooks/README.sh is code, whatever its name starts with), a SKILL.md can
# declare hooks and commands, and a hook can print any file into the session's
# context.
plugin_changes() {
  local old=$1
  [ -f "$old" ] || old=/dev/null
  awk -F '\t' -v max="$PLUGINS_LIST_MAX" '
    function code(t, x, p) {
      if (t == "d") return 0
      return x == "x" || p !~ /(^|\/)(README|LICEN[CS]E|COPYING|NOTICE|CHANGELOG)(\.(md|txt))?$|\.(png|jpe?g|gif|webp|ico)$/
    }
    function add(what, t, x, p) {
      n++
      if (t == "d") p = p "/"
      if (code(t, x, p)) { nc++; c[nc] = what "\t" p " (may run code)" }
      else { ni++; o[ni] = what "\t" p }
    }
    # FILENAME, not FNR == NR: with no approval yet the old file is empty and
    # FNR == NR would hold for the new one too.
    FILENAME == ARGV[1] { old[$4] = $1 FS $2 FS $3; ox[$4] = $2; ot[$4] = $1; next }
    { seen[$4] = 1
      if (!($4 in old)) add("added", $1, $2, $4)
      else if (old[$4] != $1 FS $2 FS $3) add("changed", $1, $2, $4) }
    END {
      for (p in old) if (!(p in seen)) add("removed", ot[p], ox[p], p)
      printf "%d file(s) or folder(s) differ, %d of them may run code:\n", n, nc
      shown = 0
      for (i = 1; i <= nc && shown < max; i++) { print c[i]; shown++ }
      for (i = 1; i <= ni && shown < max; i++) { print o[i]; shown++ }
      if (n > shown) printf "... and %d more\n", n - shown
    }
  ' "$old" "$2"
}

# Whether directory $1 overlaps a writable workspace of the session: is one,
# lies inside one, or contains one. By device and inode, so case and symlink
# aliases of a path don't slip past. Prints the workspace as given. Returns 0
# on overlap, 1 on none, 2 when $1 can't be resolved. Relies on SEEN_PATHS,
# SEEN_RO and SEEN_SHOWN from build_workspace_mounts.
ws_overlap() {
  local target tid wid id p i n
  target=$(cd -P "$1" 2>/dev/null && pwd -P) || return 2
  tid=$(file_id "$target") || return 2
  n=${#SEEN_PATHS[@]}
  i=0
  while [ "$i" -lt "$n" ]; do
    if [ -z "${SEEN_RO[$i]}" ] && wid=$(file_id "${SEEN_PATHS[$i]}"); then
      # The workspace is $1 or above it.
      p=$target
      while id=$(file_id "$p"); do
        if [ "$id" = "$wid" ]; then printf "'%s'\n" "${SEEN_SHOWN[$i]}"; return 0; fi
        [ "$p" != / ] || break
        p=$(dirname "$p")
      done
      # The workspace is below $1.
      p=$(cd -P "${SEEN_PATHS[$i]}" 2>/dev/null && pwd -P) || p=/
      while [ "$p" != / ] && id=$(file_id "$p"); do
        if [ "$id" = "$tid" ]; then printf "'%s'\n" "${SEEN_SHOWN[$i]}"; return 0; fi
        p=$(dirname "$p")
      done
    fi
    i=$((i + 1))
  done
  return 1
}

# Like ws_overlap, for plugin dir $1 and the git dirs it uses: a .git pointer
# file's gitdir and that gitdir's commondir (a worktree of a repo open as a
# workspace), or a .git link's target. A .git directory lies inside $1 and is
# covered by checking $1. Fails closed: a .git that can't be resolved counts as
# an overlap, with the reason printed in place of a workspace.
plugin_overlap() {
  local d=$1 gd cd ws rc
  if ws=$(ws_overlap "$d"); then printf '%s\n' "$ws"; return 0; fi
  if [ -L "$d/.git" ]; then
    rc=0; ws=$(ws_overlap "$d/.git") || rc=$?
    case $rc in 0) printf '%s\n' "$ws"; return 0 ;; 2) echo "(its .git link can't be resolved)"; return 0 ;; esac
  elif [ -f "$d/.git" ]; then
    gd=$(sed -n 's/^gitdir: //p' "$d/.git" 2>/dev/null | tr -d '\r' | head -1)
    if [ -z "$gd" ]; then echo "(its .git file can't be read)"; return 0; fi
    case "$gd" in /*) ;; *) gd="$d/$gd" ;; esac
    rc=0; ws=$(ws_overlap "$gd") || rc=$?
    case $rc in 0) printf '%s\n' "$ws"; return 0 ;; 2) echo "(its git dir $gd can't be resolved)"; return 0 ;; esac
    if [ -f "$gd/commondir" ]; then
      cd=$(head -1 "$gd/commondir" 2>/dev/null | tr -d '\r')
      case "$cd" in /*) ;; *) cd="$gd/$cd" ;; esac
      rc=0; ws=$(ws_overlap "$cd") || rc=$?
      case $rc in 0) printf '%s\n' "$ws"; return 0 ;; 2) echo "(its git dir $cd can't be resolved)"; return 0 ;; esac
    fi
  fi
  return 1
}

# The top-level "name" in staged dir $1/.claude-plugin/plugin.json, read
# without jq (the host may lack it): a small scanner that tracks nesting, so a
# nested "author": {"name": …} is never taken for it. Exactly one top-level
# "name" whose value is a plain plugin name (no JSON escapes) is required, and
# no top-level key may hold an escape: "na\u006de" is "name" to Claude Code.
plugin_name() {
  local f="$1/.claude-plugin/plugin.json" n
  [ -f "$f" ] || return 1
  n=$(LC_ALL=C awk '
    BEGIN { RS = "\001" }
    { s = s $0 }
    END {
      L = length(s); d = 0; key = ""; want = 0; cnt = 0
      for (i = 1; i <= L; i++) {
        ch = substr(s, i, 1)
        if (ch == "\"") {
          str = ""
          for (j = i + 1; j <= L; j++) {
            c = substr(s, j, 1)
            if (c == "\\") { str = str c substr(s, j + 1, 1); j++; continue }
            if (c == "\"") break
            str = str c
          }
          if (d == 1 && want) { if (key == "name") { cnt++; val = str }; want = 0; key = "" }
          else if (d == 1) { key = str; if (index(str, "\\")) esc = 1 }
          i = j
        } else if (ch == ":") { if (d == 1 && key != "") want = 1 }
        else if (ch == "{" || ch == "[") { d++; want = 0 }
        else if (ch == "}" || ch == "]") d--
        else if (ch == ",") { if (d == 1) { key = ""; want = 0 } }
      }
      if (cnt != 1 || esc) exit 1
      print val
    }' "$f") || return 1
  printf '%s\n' "$n" | grep -Eq '^[a-z0-9][a-z0-9._-]*$' || return 1
  printf '%s\n' "$n"
}

# The data dir Claude Code gives --plugin-dir plugin $1: ~/.claude/plugins/
# data/<name>-inline, with every character other than a letter, digit, _ or
# - replaced by - (checked against Claude Code 2.1.322: "my.plug_x" gets
# my-plug_x-inline).
plugin_data_dir() {
  printf '/root/.claude/plugins/data/%s-inline\n' "${1//[!A-Za-z0-9_-]/-}"
}

# Ask on the terminal whether to load plugin $1 whose changes are in file $2
# and whose staged copy is $3: that copy, not the checkout, is what gets
# loaded (a running session may change the checkout back afterwards). Default
# no.
plugin_ask() {
  local ans
  {
    echo "claude-docker: plugin '$1' in $CLAUDE_CONFIG_DIR/plugins.docker is new or changed since you last approved it."
    sed 's/^/  /' "$2"
    echo "claude-docker: to review exactly what would be loaded, look in $3"
    echo "claude-docker: approval covers these files, not code they fetch or run from elsewhere (npx, uvx, a script on a volume or in a workspace)."
    printf 'claude-docker: its hooks, MCP, LSP and monitor processes run without asking, with this session'"'"'s credentials. Load it? [y/N] '
  } >&2
  read -r ans || ans=""
  case $ans in y | Y | yes | YES | Yes) return 0 ;; esac
  return 1
}

# Stage, check and approve the plugins in $CLAUDE_CONFIG_DIR/plugins.docker.
# Mounts the approved ones read-only at $PLUGINS_SRC with their hashes in
# CLAUDE_DOCKER_PLUGINS (the entrypoint copies them to $PLUGINS_MOUNT), gives
# each a tmpfs data dir, and sets PLUGINS_MOUNTED=1 for build_cmd. main runs it before any
# sidecar starts, so a prompt left waiting holds up nothing but the launch.
stage_plugins() {
  local item="$CLAUDE_CONFIG_DIR/plugins.docker" src hop e n t dest name data ws state man chg rc sum
  local datas=() mounted=0 i dup sums=""
  PLUGINS_MOUNTED=0
  [ -e "$item" ] || [ -L "$item" ] || return 0
  if ! src=$(one_hop "$item") || [ ! -d "$src" ]; then
    echo "claude-docker: skipping $item: not a directory reached by at most one symlink" >&2
    return 0
  fi
  if ! state=$(plugin_state_dir) || ! mkdir -p "$state"; then
    echo "claude-docker: not loading plugins from $item: no sha256sum or shasum to check them with, or no usable state dir (XDG_STATE_HOME must be an absolute path)" >&2
    return 0
  fi
  for t in "$CLAUDE_CONFIG_DIR" "$src" "$state"; do
    if ws=$(ws_overlap "$t"); then
      echo "claude-docker: not loading plugins from $item: $t overlaps writable workspace $ws, so a session could change them or their approvals. Keep them outside your workspaces, or open that workspace with --ro=PATH, not inside another writable one" >&2
      return 0
    fi
  done
  hop=1
  [ -L "$item" ] && hop=0
  for e in "$src"/* "$src"/.[!.]* "$src"/..?*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    n=${e##*/}
    case $n in
      *[!A-Za-z0-9._-]*)
        echo "claude-docker: skipping plugin $e: name has characters other than letters, digits, '.', '_' and '-'" >&2
        continue ;;
    esac
    if [ -L "$e" ]; then
      if [ "$hop" = 0 ]; then
        echo "claude-docker: skipping plugin $e: a symlink inside a linked plugins.docker" >&2
        continue
      fi
      if ! t=$(one_hop "$e") || [ ! -d "$t" ]; then
        echo "claude-docker: skipping plugin $e: not a directory reached by one symlink" >&2
        continue
      fi
    elif [ -d "$e" ]; then
      t=$e
    else
      continue
    fi
    if ws=$(plugin_overlap "$t"); then
      echo "claude-docker: not loading plugin '$n': $t overlaps writable workspace $ws, so a session could change it. To work on it, load the live copy with: -- --plugin-dir /workspaces/<name>" >&2
      continue
    fi
    dest="$stage/plugins.docker/$n"
    # A failed copy may be partial; --plugin-dir loads every child of the
    # mounted folder, so it must not stay there.
    rc=0
    copy_tree_nofollow "$t" "$dest" 0 0 || rc=$?
    if [ "$rc" != 0 ]; then
      plugin_drop "$dest"
      if [ "$rc" = 2 ]; then
        echo "claude-docker: could not copy plugin '$n' into $stage (disk full, or no permission); stopping" >&2
        exit 2
      fi
      echo "claude-docker: skipping plugin '$n': it could not be copied" >&2
      continue
    fi
    if ! name=$(plugin_name "$dest"); then
      echo "claude-docker: skipping plugin '$n': .claude-plugin/plugin.json needs exactly one top-level \"name\" of letters a-z, digits, '.', '_' and '-', and no escapes in its top-level keys" >&2
      plugin_drop "$dest"
      continue
    fi
    # Two entries with one name (a checkout and a worktree of it) would share
    # a data dir, and docker refuses two mounts at one path.
    data=$(plugin_data_dir "$name")
    dup=""
    i=0
    while [ "$i" -lt "${#datas[@]}" ]; do
      [ "${datas[$i]}" != "$data" ] || dup=1
      i=$((i + 1))
    done
    if [ -n "$dup" ]; then
      echo "claude-docker: skipping plugin '$n': another plugin in $item has the same name ('$name')" >&2
      plugin_drop "$dest"
      continue
    fi
    if ! man=$(plugin_manifest "$dest") || ! sum=$(printf '%s\n' "$man" | sha256_stdin); then
      echo "claude-docker: skipping plugin '$n': a file name has a character other than printable ASCII, or a backslash, in it, or a file could not be read" >&2
      plugin_drop "$dest"
      continue
    fi
    if [ "$man" != "$(cat "$state/$n.manifest" 2>/dev/null)" ]; then
      chg="$stage/plugins.docker.$n.changes"
      printf '%s\n' "$man" >"$stage/plugins.docker.$n.manifest"
      plugin_changes "$state/$n.manifest" "$stage/plugins.docker.$n.manifest" >"$chg"
      if ! plugin_tty; then
        echo "claude-docker: not loading plugin '$n': it is new or changed since you last approved it; run claude-docker at a terminal to review and approve it" >&2
        plugin_drop "$dest"
        continue
      fi
      if ! plugin_ask "$n" "$chg" "$dest"; then
        echo "claude-docker: not loading plugin '$n' this time" >&2
        plugin_drop "$dest"
        continue
      fi
      if ! { printf '%s\n' "$man" >"$state/$n.manifest.tmp" && mv -f "$state/$n.manifest.tmp" "$state/$n.manifest"; }; then
        echo "claude-docker: warning: could not record approval of plugin '$n' in $state; you will be asked again" >&2
      fi
    fi
    mounted=1
    datas+=("$data")
    # The hash of what was approved, computed before the prompt: the
    # entrypoint loads the plugin only if its own copy hashes the same.
    sums="$sums${sums:+:}$n=$sum"
  done
  [ "$mounted" = 1 ] || return 0
  MOUNT_ARGS+=("-v" "$(hostpath "$stage/plugins.docker"):$PLUGINS_SRC:ro")
  ENV_ARGS+=("-e" "CLAUDE_DOCKER_PLUGINS=$sums")
  # Claude Code keeps a --plugin-dir plugin's data (${CLAUDE_PLUGIN_DATA}) on
  # the volume a session can write: a fresh tmpfs per session keeps it from
  # carrying anything forward.
  for data in "${datas[@]}"; do
    MOUNT_ARGS+=("--tmpfs" "$data")
  done
  PLUGINS_MOUNTED=1
}

# Remove staged plugin copy $1, which is never mounted then. Only a path in
# this launch's stage dir.
plugin_drop() {
  case $1 in "$stage"/plugins.docker/?*) rm -r -f -- "$1" ;; esac
}

stage_host_config() {
  local item src hop
  # Everything here is copied into the stage dir and the copy is mounted, never
  # the host path: a directory you also open as a workspace (a dotfiles or
  # shared-config repo your links point into) can be rewritten by a session, and
  # a bind mount or cp -RL would follow whatever link it left there. So each
  # item, or else each entry directly in it, may be one symlink you made; inside
  # what that reaches, a link is kept only if it stays within the copy (see
  # copy_tree_nofollow). Anything else is skipped with a warning.
  for item in agents commands skills themes; do
    [ -e "$CLAUDE_CONFIG_DIR/$item" ] || [ -L "$CLAUDE_CONFIG_DIR/$item" ] || continue
    if ! src=$(one_hop "$CLAUDE_CONFIG_DIR/$item") || [ ! -d "$src" ]; then
      echo "claude-docker: skipping $CLAUDE_CONFIG_DIR/$item: not a directory reached by at most one symlink" >&2
      continue
    fi
    # An item that is itself a link (skills -> ~/dotfiles/claude/skills) points
    # into a directory a session may be able to write, so links directly in it
    # are no longer the user's own: they get no hop.
    hop=1
    [ -L "$CLAUDE_CONFIG_DIR/$item" ] && hop=0
    copy_tree_nofollow "$src" "$stage/$item" "$hop" 0 || continue
    MOUNT_ARGS+=("-v" "$(hostpath "$stage/$item"):/root/.claude/$item:ro")
  done
  if stage_config_file CLAUDE.md "$stage/CLAUDE.md"; then
    MOUNT_ARGS+=("-v" "$(hostpath "$stage/CLAUDE.md"):/root/.claude/CLAUDE.md:ro")
  fi

  # Statusline: mount a copy of the host script, plus a thin wrapper at the canonical
  # path that prefixes a `docker:<flags>` tag when CLAUDE_DOCKER_FLAGS is set.
  # The wrapper is a no-op passthrough when unset so non-claude-docker runs of
  # the same file would behave identically.
  # The host script is exec'd directly so its shebang picks the interpreter, as
  # it does on the host. Never `sh script`: /bin/sh is dash in the image, and a
  # bash statusline dies there with "Bad substitution". The exec result, not
  # `[ -x ]`, decides the fallback: on Docker Desktop's virtiofs mounts `-x`
  # reports true for a 0644 file whose exec then fails. Exit 126 (not
  # executable) or 127 (shebang interpreter missing, e.g. #!/opt/homebrew/...)
  # re-runs it under bash, which also runs POSIX sh scripts. Any other exit
  # status keeps the script's output and does not re-run it.
  if stage_config_file statusline-command.sh "$stage/statusline-command.original.sh"; then
    cat >"$stage/statusline-command.sh" <<'WRAP' || exit 1
#!/bin/sh
# claude-docker wrapper — prepends active opt-in flag tag to host statusline.
orig=/root/.claude/statusline-command.original.sh
input=$(cat)
body=$(printf '%s' "$input" | "$orig" 2>/dev/null); rc=$?
if [ "$rc" -eq 126 ] || [ "$rc" -eq 127 ]; then
  body=$(printf '%s' "$input" | bash "$orig")
fi
if [ -n "${CLAUDE_DOCKER_FLAGS:-}" ]; then
  printf '\033[33mdocker:%s\033[0m %s' "$CLAUDE_DOCKER_FLAGS" "$body"
else
  printf '%s' "$body"
fi
WRAP
    chmod +x "$stage/statusline-command.sh" || exit 1
    MOUNT_ARGS+=(
      "-v" "$(hostpath "$stage/statusline-command.original.sh"):/root/.claude/statusline-command.original.sh:ro"
      "-v" "$(hostpath "$stage/statusline-command.sh"):/root/.claude/statusline-command.sh:ro"
    )
  fi
  # Settings are forwarded via a seed path + entrypoint copy, NOT bind-mounted
  # at /root/.claude/settings.json directly: Claude Code persists settings by
  # renaming a tmp file over settings.json, and rename() over a mountpoint fails
  # with EBUSY (regardless of :ro), so a direct mount breaks every in-session
  # settings change (effort, model, theme). The entrypoint copies the seed onto
  # the container filesystem so those writes work; changes last for the run and
  # are overwritten from the host file on the next start — never written back.
  # The seed itself is a staged copy, like the files above.
  if stage_config_file settings.docker.json "$stage/settings.docker.json"; then
    MOUNT_ARGS+=("-v" "$(hostpath "$stage/settings.docker.json"):/run/claude-docker/settings.json:ro")
  fi
  return 0
}

stage_git_overlays() {
  local n i ws_abs ws_name ws_autocrlf hooks_rc
  # Container-only .git/config overlay: enable relative-path worktrees inside the
  # container without touching the host's on-disk repo config. The host file
  # stays unmodified, so host tools that bundle an old libgit2 (notably
  # gitstatusd → Powerlevel10k) keep opening the repo fine; only the container's
  # view of .git/config declares extensions.relativeWorktrees, so git inside the
  # container writes relative paths into worktree link files. Those link files
  # live in the shared on-disk tree and are readable by both ends.
  # Bumping core.repositoryformatversion to 1 in the overlay is required — git
  # refuses an extensions entry on a v0 repo ("v1-only extension found").
  # The overlay is mounted :ro (#1). git saves config by renaming config.lock
  # over it, and a rename over a mountpoint fails (EBUSY) whether the mount is
  # read-only or not, so git's own config writes fail either way. :ro also
  # fails a tool that writes the file in place, which would otherwise succeed
  # and vanish at exit. The session is told at start (stderr, and the agent
  # through add_claude_flags); the image sets branch.autoSetupMerge=false so
  # creating a branch doesn't try that write. See docs/usage.md.
  # Counter loop for bash 3.2 (no "${!arr[@]}" on indexed arrays).
  n=${#SEEN_NAMES[@]}
  i=0
  while [ "$i" -lt "$n" ]; do
    ws_abs="${SEEN_PATHS[$i]}"
    ws_name="${SEEN_NAMES[$i]}"
    # Skip workspaces where .git is a worktree/submodule pointer file rather
    # than a directory — only the main repo's .git/config needs the overlay,
    # and the worktree resolves through the main repo's mount anyway.
    # Symlinks are refused at both levels, including one swapped in while this
    # runs (cat_nofollow, #211): the workspace is writable from the container,
    # so a planted .git or .git/config link would otherwise copy an arbitrary
    # host file into the container.
    # The stage file is created first, so a write error there (disk full,
    # EACCES) stops the launch, and only a refused read reaches the warning.
    if [ -d "$ws_abs/.git" ] && [ ! -L "$ws_abs/.git" ] \
       && { : >"$stage/git-config-$ws_name" || exit 1; } \
       && cat_nofollow "$ws_abs" .git/config >>"$stage/git-config-$ws_name"; then
      cat >>"$stage/git-config-$ws_name" <<'EOF' || exit 1

[core]
	repositoryformatversion = 1
[extensions]
	relativeWorktrees = true
[worktree]
	useRelativePaths = true
EOF
      # Git for Windows keeps core.autocrlf=true in its *system* config, which the
      # container never sees — without it every CRLF-checked-out file reads as
      # modified in-container. Carry the host's effective value for this repo.
      # git.exe is native and argv conversion is off, so -C needs hostpath().
      if [ "$IS_MSYS" = "1" ] \
         && ws_autocrlf=$(git -C "$(hostpath "$ws_abs")" config --get core.autocrlf 2>/dev/null) \
         && case $ws_autocrlf in true | false | input) ;; *) false ;; esac; then
        printf '[core]\n\tautocrlf = %s\n' "$ws_autocrlf" >>"$stage/git-config-$ws_name" || exit 1
      fi
      MOUNT_ARGS+=("-v" "$(hostpath "$stage/git-config-$ws_name"):/workspaces/$ws_name/.git/config:ro")
      GIT_CONFIG_RO=1
    else
      rm -f "$stage/git-config-$ws_name"
      # Quiet for a workspace with no repo, or a worktree/submodule pointer.
      if [ -d "$ws_abs/.git" ] && [ ! -L "$ws_abs/.git" ] \
         && { [ -e "$ws_abs/.git/config" ] || [ -L "$ws_abs/.git/config" ]; }; then
        echo "claude-docker: no .git/config overlay for $ws_abs: it is a symlink, or changed while being read; git in the container uses the host file" >&2
      fi
    fi
    # Read-only .git/hooks (#308): a hook a session plants there runs on the
    # host the next time the owner runs git, with the owner's keys and agent.
    # A read-only workspace is protected already. A write error in the stage
    # dir (disk full, EACCES; copy_git_hooks returns 2) stops the launch, as
    # above, rather than mount a copy missing some hooks.
    if [ -d "$ws_abs/.git" ] && [ ! -L "$ws_abs/.git" ] && [ "${SEEN_RO[$i]:-}" != "1" ]; then
      hooks_rc=1
      if [ ! -L "$ws_abs/.git/hooks" ]; then
        { rm -rf "$stage/git-hooks-$ws_name" && mkdir "$stage/git-hooks-$ws_name"; } || exit 1
        hooks_rc=0
        copy_git_hooks "$ws_abs" "$stage/git-hooks-$ws_name" "/workspaces/$ws_name" || hooks_rc=$?
        [ "$hooks_rc" -ne 2 ] || exit 1
      fi
      if [ "$hooks_rc" -eq 0 ]; then
        MOUNT_ARGS+=("-v" "$(hostpath "$stage/git-hooks-$ws_name"):/workspaces/$ws_name/.git/hooks:ro")
        GIT_HOOKS_RO=1
      else
        rm -rf "$stage/git-hooks-$ws_name"
        echo "claude-docker: no read-only .git/hooks for $ws_abs: could not copy it; hooks there stay writable in the container" >&2
      fi
    fi
    i=$((i + 1))
  done
  if [ "$GIT_CONFIG_RO" = "1" ]; then
    echo "claude-docker: repo config (.git/config) is read-only in the container; push with 'git push origin HEAD' (-u can't save tracking) and change repo config on the host" >&2
  fi
  if [ "$GIT_HOOKS_RO" = "1" ]; then
    echo "claude-docker: repo hooks (.git/hooks) are read-only in the container; install or change hooks on the host" >&2
  fi
}

# Copy workspace $1's .git/hooks to $2 (absolute) without following a link:
# enter .git and check it is the directory lstat named, as cat_nofollow does,
# then copy hooks from there with copy_tree_nofollow, which checks hooks the
# same way. A missing hooks dir is created first, as the user: the engine
# would otherwise create the mount point itself, owned by root on a Linux host.
# Links in hooks are copied as links, never read through: the workspace is
# writable from a session, so a link there may have been planted to pull a
# host file into the container. A link that stays inside the workspace is kept
# and resolves in the container, where $3 is the workspace's mount: a relative
# one as it is (depth 2 lets it climb out of .git/hooks to the workspace root,
# and .. from the hooks mount climbs past it), an absolute one rewritten from
# $1 to $3. A link leaving the workspace names nothing in the container, and
# is skipped with a warning. Returns 2 on a write error in $2.
copy_git_hooks() {
  (
    cd -- "$1" 2>/dev/null || exit 1
    id=$(link_id ./.git) && cd ./.git && [ "$(file_id .)" = "$id" ] || exit 1
    if [ ! -e ./hooks ] && [ ! -L ./hooks ]; then
      mkdir ./hooks || exit 1
    fi
    [ -d ./hooks ] && [ ! -L ./hooks ] || exit 1
    copy_tree_nofollow ./hooks "$2" 0 2 "$1" "$3"
  )
}

# Stage the host's glab config folder and mount the copy read-only as
# /root/.config/glab-cli: one mount, with no file mount nested inside it. A
# config.yml that is a link (into a dotfiles repo, say) gets one hop, like an
# entry of skills/; mounted live, it would be a link to a host path the
# container doesn't have, which the entrypoint's mount check refuses.
# In the copy, config.yml has the keyring off: the in-container glab reads
# job_token through the OS keyring whenever use_keyring is true, even with
# GITLAB_TOKEN set (no env var covers job_token), and that read fails hard
# without D-Bus. The token itself arrives as GITLAB_TOKEN. Under --glab,
# proxied or not (no token found), every *token value is blanked too (token,
# job_token, oauth2_refresh_token, for every host, since tokens for other hosts
# have no business in the container either); the placeholder GITLAB_TOKEN env
# wins over config in glab, so nothing reads them. glab refuses a config.yml
# that others can read, so the copy is made under umask 077 (#168).
stage_glab_config() {
  local token_expr api_host rc=0 dir="$stage/glab-cli"
  [ -n "$GLAB_SRC" ] || return 0
  (umask 077 && copy_tree_nofollow "$GLAB_SRC" "$dir" 1 0) || rc=$?
  [ "$rc" != 2 ] || exit 2
  if [ "$rc" != 0 ]; then
    rm -r -f -- "$dir"
    echo "claude-docker: not mounting glab config from $GLAB_SRC: it could not be copied" >&2
    return 0
  fi
  if [ -f "$dir/config.yml" ]; then
    token_expr='s/x/x/'
    [ "$WITH_GLAB" = "1" ] && token_expr='s/^\([[:space:]]*[A-Za-z0-9_]*token:\).*/\1 ""/'
    { (umask 077 && sed -e 's/^\([[:space:]]*use_keyring:\).*/\1 false/' -e "$token_expr" "$dir/config.yml" >"$dir/config.yml.new") \
      && mv -f "$dir/config.yml.new" "$dir/config.yml"; } || exit 1
  fi
  MOUNT_ARGS+=("-v" "$(hostpath "$dir"):/root/.config/glab-cli:ro")
  [ -f "$dir/config.yml" ] || return 0
  # glab sends API calls to the host's api_host, not the host itself. A
  # different api_host is not intercepted, so those calls would carry only the
  # placeholder and fail 401. Host keys sit at the indent of the first line
  # under hosts: (glab writes four spaces; hand-written configs often use two).
  if [ "$GLAB_SIDECAR_ACTIVE" = "1" ]; then
    api_host=$(awk -v h="$GLAB_PROXY_HOST" '
      /^[[:space:]]*(#|$)/ { next }
      /^[^[:space:]]/ { in_hosts = ($0 ~ /^hosts:/); in_host = 0; ind = ""; next }
      in_hosts {
        match($0, /^[[:space:]]+/); cur = substr($0, 1, RLENGTH)
        if (ind == "") ind = cur
        if (cur == ind) { k = $1; sub(/:$/, "", k); gsub(/["'"'"']/, "", k); in_host = (k == h); next }
      }
      in_host && $1 == "api_host:" { v = $2; gsub(/["'"'"']/, "", v); print v; exit }
    ' "$dir/config.yml" 2>/dev/null) || true
    if [ -n "$api_host" ] && [ "$api_host" != "$GLAB_PROXY_HOST" ] && [ "$api_host" != "${GLAB_PROXY_HOST%%:*}" ] \
       && [ "$api_host" != "$GLAB_PROXY_HOST:443" ]; then
      echo "claude-docker: --glab: glab's api_host for $GLAB_PROXY_HOST is '$api_host', which the auth proxy does not intercept; API calls will fail. Use --glab-direct, or drop api_host from host glab's config" >&2
    fi
  fi
}

# Append the user's claude flags (after `--`) to CMD; CLAUDE_FLAGS itself is
# left as parsed.
#
# --host-paths: also tell claude which host directory each /workspaces/<name>
# is mounted from, so it can name files by the path the user sees. Labels
# only: nothing more is mounted, and the host paths don't exist in the
# container. claude keeps only the last --append-system-prompt it is given
# (likewise --append-system-prompt-file; one of each is combined; Claude Code
# 2.1.319). So the map can't be a flag of its own next to the user's: every
# --append-system-prompt is left out, and the last one's text (the one claude
# would have used) follows the map in a single flag.
# --append-system-prompt-file stays the user's.
#
# A read-only .git/config overlay (GIT_CONFIG_RO, #1): tell claude, so it
# doesn't spend turns on the failed config writes. The text quotes git's
# message (tests/smoke/assert-in-container.sh checks git still prints it).
# Read-only .git/hooks (GIT_HOOKS_RO, #308): likewise, so a failed hook
# install isn't debugged.
# A worktree whose repository stage_worktree_gitdirs mounts read-only
# (WT_RO_PATHS): tell claude git only reads there, so it doesn't spend turns
# on failed commits.
# All notes, when present, share the one flag.
add_claude_flags() {
  local n i a p map="" notes="" user_text="" have_user=0 flags=()
  if [ "$WITH_HOST_PATHS" = "1" ] || [ "${CLAUDE_DOCKER_HOST_PATHS:-0}" = "1" ]; then
    map=$(host_path_map) || return 1
  fi
  if [ -n "$map" ]; then
    notes="# Host paths (claude-docker)
This session runs in a container. Each workspace is mounted from a directory on the user's host:
${map}
Read and write files only through the /workspaces paths: the host paths do not exist in this container.
When you name a file for the user to open, give its host path."
  fi
  if [ "$GIT_CONFIG_RO" = "1" ]; then
    [ -z "$notes" ] || notes+=$'\n\n'
    notes+="# Repository config (claude-docker)
Each repository's .git/config under /workspaces is read-only in this session, so git can't change it. A git command that tries prints \"could not write config file .git/config\". That is expected and needs no fixing: in a push, branch or worktree command the rest of the command still ran.
- Push with \`git push origin HEAD\`, not \`git push -u\`: -u pushes but can't record the upstream branch, and git's advice to run \`git branch --set-upstream-to\` fails the same way.
- New branches don't track a remote branch; name the remote and branch when you push or pull.
- Leave changes to remotes and other repository settings to the user, on the host."
  fi
  if [ "$GIT_HOOKS_RO" = "1" ]; then
    [ -z "$notes" ] || notes+=$'\n\n'
    notes+="# Repository hooks (claude-docker)
Each repository's .git/hooks under /workspaces is read-only in this session. Hook installers such as \`pre-commit install\` fail; that is expected and needs no fixing. Existing hooks still run. Leave installing hooks to the user, on the host."
  fi
  if [ "${#WT_RO_PATHS[@]}" -gt 0 ]; then
    [ -z "$notes" ] || notes+=$'\n\n'
    notes+="# Read-only worktrees (claude-docker)
These workspaces are git worktrees whose repository is mounted read-only in this session:"
    for p in "${WT_RO_PATHS[@]}"; do
      notes+=$'\n'"- $p"
    done
    notes+="
Reading git works there: status, log, diff, show, blame. Anything that writes to the repository (add, commit, switch, checkout -b, stash, fetch, pull) fails with \"Read-only file system\". That is expected and needs no fixing.
- Editing the files in these worktrees works as usual.
- Leave staging, commits and branch changes there to the user, on the host."
  fi
  if [ -z "$notes" ]; then
    [ "${#CLAUDE_FLAGS[@]}" -eq 0 ] || CMD+=("${CLAUDE_FLAGS[@]}")
    return 0
  fi

  # A trailing bare --append-system-prompt has no value; it stays, for claude
  # to report.
  n=${#CLAUDE_FLAGS[@]}
  i=0
  while [ "$i" -lt "$n" ]; do
    a=${CLAUDE_FLAGS[$i]}
    case "$a" in
      --append-system-prompt)
        if [ $((i + 1)) -lt "$n" ]; then
          user_text=${CLAUDE_FLAGS[$((i + 1))]}; have_user=1; i=$((i + 2)); continue
        fi ;;
      --append-system-prompt=*)
        user_text=${a#--append-system-prompt=}; have_user=1; i=$((i + 1)); continue ;;
    esac
    flags+=("$a")
    i=$((i + 1))
  done

  a=$notes
  [ "$have_user" = "0" ] || a+=$'\n\n'"$user_text"
  CMD+=("--append-system-prompt" "$a")
  [ "${#flags[@]}" -eq 0 ] || CMD+=("${flags[@]}")
  return 0
}

# One line per workspace, for --host-paths; empty when every path is left out.
host_path_map() {
  local n i shown
  n=${#CONTAINER_PATHS[@]}
  i=0
  while [ "$i" -lt "$n" ]; do
    shown=${SEEN_SHOWN[$i]}
    if [ "${IS_MSYS:-0}" = "1" ] && command -v cygpath >/dev/null 2>&1; then
      shown=$(cygpath -w "$shown") || shown=${SEEN_SHOWN[$i]}
    fi
    # A newline could start a line of its own in the prompt: a workspace whose
    # host or container path has any control character is left out rather
    # than escaped. The container path is the basename of the resolved host
    # path, so a symlink can carry one the typed path doesn't. %q keeps the
    # warning on one line.
    case "${CONTAINER_PATHS[$i]}$shown" in
      *[[:cntrl:]]*)
        printf 'claude-docker: --host-paths: leaving out the host path of %q: a path contains a control character\n' "${CONTAINER_PATHS[$i]}" >&2 ;;
      *)
        printf -- '- %s is %s on the host%s\n' "${CONTAINER_PATHS[$i]}" "$shown" "${SEEN_RO[$i]:+ (read-only)}" ;;
    esac
    i=$((i + 1))
  done
}

build_cmd() {
  local n i HOLD_ON_ERR
  CMD=(claude)
  # Grant claude read/write access to every mounted workspace, not just cwd.
  # Index 0 is already cwd, so skip it. Repeat --add-dir is allowed; we don't
  # dedupe against any user-supplied --add-dir after `--`.
  n=${#CONTAINER_PATHS[@]}
  i=1
  while [ "$i" -lt "$n" ]; do
    CMD+=("--add-dir" "${CONTAINER_PATHS[$i]}")
    i=$((i + 1))
  done
  # Approved plugins from <config-dir>/plugins.docker (stage_plugins). Before
  # the user's flags, so their own --plugin-dir ones still follow.
  [ "${PLUGINS_MOUNTED:-0}" != 1 ] || CMD+=("--plugin-dir" "$PLUGINS_MOUNT")
  add_claude_flags
  # Test-only hook for the run.sh-driven integration harness (tests/): replace
  # the agent container's command entirely so the harness can run assertions
  # in-container instead of claude. Undocumented — not a supported user-facing
  # override.
  if [ -n "${CLAUDE_DOCKER_TEST_ENTRY:-}" ]; then
    CMD=(sh -c "$CLAUDE_DOCKER_TEST_ENTRY")
  fi
  # CLAUDE_DOCKER_TMUX=1   → plain tmux (works in any terminal)
  # CLAUDE_DOCKER_TMUX=cc  → tmux -CC, iTerm2 control mode (native panes on macOS).
  #                          Host must NOT already be inside tmux -CC — nesting
  #                          collapses the inner server to plain splits.
  # Wrap claude so a fast non-zero exit (e.g. `claude -w` from a non-git dir)
  # stays readable: tmux tears the pane down the moment its command exits AND
  # always returns 0 itself, so without this hold the user sees neither the
  # error message nor a non-zero status — the wrapper just appears to no-op.
  HOLD_ON_ERR='"$@"; rc=$?; if [ $rc -ne 0 ]; then printf "\n[%s exited %d — press Enter to close] " "$1" "$rc" >&2; read -r _; fi; exit $rc'
  case "${CLAUDE_DOCKER_TMUX:-0}" in
    cc|CC) CMD=(tmux -u -CC new-session -A -s claude sh -c "$HOLD_ON_ERR" _ "${CMD[@]}") ;;
    1)     CMD=(tmux -u     new-session -A -s claude sh -c "$HOLD_ON_ERR" _ "${CMD[@]}") ;;
  esac
}

build_volume_mounts() {
  local gh_config_unmask
  # Persistent named volumes carry OAuth tokens, gh login, conversation history.
  # --ephemeral skips them for one-shot untrusted sessions. Prepend to MOUNT_ARGS
  # so the docker run line has no conditionally-empty array (bash 3.2 set -u).
  if [ "$EPHEMERAL" = "0" ]; then
    # Mask persisted in-container auth state when the opt-in flag is off, so a
    # prior `gh`/`glab`/`terraform` auth login stored under claude-code-root
    # doesn't leak into a session the user didn't ask to grant those creds to.
    # gh is the exception with three states, not two: masked whenever --gh is
    # absent OR the sidecar is active (the placeholder env token makes
    # persisted login state unnecessary, and leaving it accessible would
    # reintroduce a persisted in-container secret) — unmasked only for --gh
    # with no host token found (in-container login is the remaining auth
    # path, unchanged from before this sidecar existed) and for --gh-direct.
    gh_config_unmask=0
    [ "$WITH_GH_DIRECT" = "1" ] && gh_config_unmask=1
    [ "$WITH_GH" = "1" ] && [ "$GH_SIDECAR_ACTIVE" = "0" ] && gh_config_unmask=1
    [ "$gh_config_unmask" = "0" ] && MOUNT_ARGS+=("--tmpfs" "/root/.config/gh")
    [ "$WITH_GLAB" = "0" ] && [ "$WITH_GLAB_DIRECT" = "0" ] && MOUNT_ARGS+=("--tmpfs" "/root/.config/glab-cli")
    [ "$WITH_TFE" = "0" ]  && MOUNT_ARGS+=("--tmpfs" "/root/.terraform.d")
    [ "$WITH_AZ" = "0" ]   && MOUNT_ARGS+=("--tmpfs" "/root/.azure")
    # AWS has no in-container `login` step to preserve, so unlike gh it needs no
    # unmask state — the mask is on in both directions, only its scope changes.
    # Without --aws the whole directory is masked. With it, just the credential
    # cache, so the :ro host mounts at /root/.aws/config and /root/.aws/sso stay
    # visible to the session that asked for them. That cache is the point: the
    # scoped host mount above deliberately refuses to import ~/.aws/cli/cache
    # because it holds assume-role STS, and the CLI writes the same material to
    # the container's own copy — which, unmasked, persists on claude-code-root
    # and reintroduces it by the back door.
    if [ "$WITH_AWS" = "0" ]; then
      MOUNT_ARGS+=("--tmpfs" "/root/.aws")
    else
      MOUNT_ARGS+=("--tmpfs" "/root/.aws/cli/cache")
    fi
    MOUNT_ARGS=(-v claude-code-root:/root -v claude-code-home:/root/.claude "${MOUNT_ARGS[@]}")
  fi
  # Claude Code's per-session records, <pid>.json and the .key peer-messaging
  # tokens beside them, stay in the container (#306). PIDs come from each
  # container's own PID namespace, so in the shared volume two live sessions
  # would share a file and one's exit would delete the other's record. The
  # entrypoint's session-registry.sh publishes copies of the records to the
  # volume instead (build_session_env). Under --ephemeral too: it costs
  # nothing, and keeps the layout the same.
  MOUNT_ARGS+=("--tmpfs" "/root/.claude/sessions:mode=0700")
}

# The session registry and the resume guard (entrypoint.sh resume_guard,
# session-registry.sh). Off under --ephemeral: there is no volume to share.
# The guard checks what the claude flags resume: --continue (a live session in
# the same working directory) or --resume <session-id>. --resume without an ID,
# or with a search term, opens the picker, which can't be checked here.
# --fork-session starts a new conversation, so it needs no check. Flags are
# scanned left to right; the last resume flag wins, as a single value would.
build_session_env() {
  local n i a mode="" fork=0 uuid='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
  [ "$EPHEMERAL" = "0" ] && [ "$WITH_SESSION_REGISTRY" = "1" ] || return 0
  ENV_ARGS+=("-e" "CLAUDE_DOCKER_SESSION_REGISTRY=1")
  [ "${CLAUDE_DOCKER_ALLOW_SHARED_SESSION:-}" = "1" ] && return 0
  n=${#CLAUDE_FLAGS[@]}
  i=0
  while [ "$i" -lt "$n" ]; do
    a=${CLAUDE_FLAGS[$i]}
    case "$a" in
      --continue|-c) mode="continue" ;;
      --resume|-r)
        mode=""
        if [ $((i + 1)) -lt "$n" ] && [[ ${CLAUDE_FLAGS[$((i + 1))]} =~ $uuid ]]; then
          mode="resume:${CLAUDE_FLAGS[$((i + 1))]}"; i=$((i + 1))
        fi ;;
      --resume=*)
        mode=""
        [[ ${a#--resume=} =~ $uuid ]] && mode="resume:${a#--resume=}" ;;
      --fork-session) fork=1 ;;
    esac
    i=$((i + 1))
  done
  [ -n "$mode" ] && [ "$fork" = "0" ] || return 0
  ENV_ARGS+=("-e" "CLAUDE_DOCKER_RESUME_GUARD=$mode")
}

# The container paths MOUNT_ARGS mounts at (-v and --tmpfs), colon-separated,
# for the entrypoint to check (CLAUDE_DOCKER_MOUNTS). The runtime follows a
# symlink at a mount's destination, and much of /root is on volumes a session
# writes: a link planted there by an earlier session moves the mount elsewhere
# in the container (a tmpfs over /run/claude-docker hides the settings seed).
# The entrypoint refuses to start the session when that has happened.
mount_dests() {
  local i=0 n=${#MOUNT_ARGS[@]} a d out=""
  while [ "$i" -lt "$n" ]; do
    a=${MOUNT_ARGS[$i]}
    i=$((i + 1))
    case $a in -v | --tmpfs) ;; *) continue ;; esac
    [ "$i" -lt "$n" ] || break
    d=${MOUNT_ARGS[$i]}
    i=$((i + 1))
    if [ "$a" = -v ]; then
      # source:dest[:options]; a Windows source has its own colon, the
      # destination none.
      case ${d##*:} in /*) d=${d##*:} ;; *) d=${d%:*}; d=${d##*:} ;; esac
    else
      # dest[:options], e.g. /root/.claude/sessions:mode=0700.
      d=${d%%:*}
    fi
    case $d in /*) out="$out${out:+:}$d" ;; esac
  done
  printf '%s\n' "$out"
}

run_container() {
  # CHOWN/SETUID/SETGID are needed by entrypoint.sh to chown /root and then
  # exec runuser. DAC_READ_SEARCH lets the chown step traverse HOST_UID-owned,
  # mode-0700 directories under /root — narrower than DAC_OVERRIDE since we
  # only need search/read, not write override. All four caps are
  # cleared from the effective/permitted/ambient sets when runuser
  # transitions UID 0 → host UID; the bounding set keeps them but is inert
  # under no-new-privileges, so claude itself runs with no usable caps.
  # A host user of root (HOST_UID=0) gets none of them: the entrypoint then
  # execs claude as root without a drop, so an added cap would stay effective
  # for the whole session (DAC_READ_SEARCH is what open_by_handle_at needs to
  # read host files outside the workspace), and root has nothing to chown or
  # switch to.
  # --init wraps the process tree under tini so claude's bash/MCP children
  # get reaped — runuser would otherwise be PID 1 and wouldn't reap zombies.
  local uid="${HOST_UID:-$(id -u)}" opts=(--cap-drop ALL) dests
  if [ "$uid" != 0 ]; then
    opts+=(--cap-add CHOWN --cap-add SETUID --cap-add SETGID --cap-add DAC_READ_SEARCH)
  fi
  # Rootless podman on a Linux host (WSL2 included) maps the host user to
  # container root, so every host-owned bind mount shows as root-owned and the
  # dropped session can't read the 0600 staged files (glab config.yml, the
  # proxy CA) or write the workspace. keep-id maps the host UID to itself
  # instead; --user 0:0 keeps the entrypoint starting as root, which keep-id
  # would otherwise replace with the host UID. Not on macOS or Windows: there
  # podman runs in a VM whose file sharing already presents host files as the
  # session's own.
  if [ "$RUNTIME" = podman ] && [ "$uid" != 0 ] && [ "$(uname -s 2>/dev/null)" = Linux ]; then
    local rootless
    if rootless=$("$RUNTIME" info --format '{{.Host.Security.Rootless}}' 2>/dev/null); then
      [ "$rootless" = true ] && opts+=(--userns=keep-id --user 0:0)
    else
      echo "claude-docker: warning: 'podman info' failed, so the host UID is not kept; bind mounts may show as root-owned and give permission errors" >&2
    fi
  fi
  dests=$(mount_dests)
  [ -z "$dests" ] || opts+=(-e "CLAUDE_DOCKER_MOUNTS=$dests")
  # The container's stderr is the -t terminal even when the host redirects, so
  # only this side can tell the entrypoint to stay quiet. A redirected host
  # gets no version line either: it would end up in the file.
  if ! host_tty; then
    ENV_ARGS+=(-e CLAUDE_DOCKER_NO_BANNER=1 -e CLAUDE_DOCKER_NO_VERSION=1)
  elif [ -n "${CLAUDE_DOCKER_NO_BANNER:-}" ]; then
    ENV_ARGS+=(-e CLAUDE_DOCKER_NO_BANNER=1)
  fi
  "$RUNTIME" run --rm -it --init \
    --security-opt no-new-privileges \
    "${opts[@]}" \
    -e "HOST_UID=${uid}" -e "HOST_GID=${HOST_GID:-$(id -g)}" \
    "${MOUNT_ARGS[@]}" \
    "${ENV_ARGS[@]}" \
    -w "$CWD" \
    "$IMAGE" \
    "${CMD[@]}"
}

# While the agent runs, report a sidecar that exits (#9): without this a crash
# shows up only as `connection refused` from gh, glab, git or Claude Code,
# because --add-host still points at the dead address. No --restart policy: a
# restarted container is not guaranteed its old address on the network, so the
# agent's --add-host entries could point nowhere. One background `wait` per
# sidecar; stdin is /dev/null so it never competes with the agent's -it
# terminal. The EXIT trap kills the watchers before teardown removes the
# sidecars, so a normal exit prints nothing.
watch_sidecars() {
  SESSION_STARTED=1
  if [ -n "$AUTH_PROXY_SERVICES" ]; then
    watch_sidecar "$AUTH_PROXY_SIDECAR" "auth-proxy sidecar" "$AUTH_PROXY_SERVICES access through it fails from here on"
  fi
  if [ "$WITH_EGRESS_LOCK" = "1" ]; then
    watch_sidecar "$EGRESS_SIDECAR" "--egress-lock proxy" "outbound connections fail from here on"
  fi
}

watch_sidecar() {
  local name="$1" what="$2" effect="$3"
  (
    code=$("$RUNTIME" wait "$name" 2>/dev/null) || exit 0
    printf '\r\nclaude-docker: the %s %s stopped (exit code %s); %s. Its log follows when this session ends.\r\n' \
      "$what" "$name" "${code:-unknown}" "$effect" >&2
  ) </dev/null &
  SIDECAR_WATCHERS+=("$!")
}

# From the EXIT trap, before the sidecar is removed: if the session ran and
# sidecar $1 is no longer running, print its exit code and last log lines.
report_sidecar_exit() {
  local name="$1" what="$2" state
  [ "${SESSION_STARTED:-0}" = 1 ] || return 0
  state=$("$RUNTIME" inspect --format '{{.State.Status}} {{.State.ExitCode}}' "$name" 2>/dev/null) || return 0
  case "$state" in ''|running*) return 0 ;; esac
  echo "claude-docker: the $what $name stopped during the session (${state%% *}, exit code ${state#* }). Its last log lines:" >&2
  "$RUNTIME" logs "$name" 2>&1 | tail -15 | sed 's/^/  | /' >&2 || true
}

main() {
  set -euo pipefail
  snapshot_host_env
  init_shell
  parse_args "$@"
  validate_opts
  select_runtime
  prune_stale_auth_proxy
  detect_msys
  build_workspace_mounts
  build_git_trust
  build_worktree_gitdirs
  build_cred_mounts
  build_env_args
  discover_tokens
  check_secret_session
  check_allowlist_session
  build_git_config
  forward_git_identity
  build_flags_env
  create_stage
  stage_plugins
  create_egress_networks
  egress_dns_probe
  start_auth_sidecar
  build_host_args
  start_egress_sidecar
  stage_host_config
  stage_git_overlays
  stage_glab_config
  stage_worktree_gitdirs
  build_cmd
  build_volume_mounts
  build_session_env
  watch_sidecars
  run_container
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
