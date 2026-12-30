#!/usr/bin/env bats
# Unit tests for tests/smoke/assert-in-container.sh; /proc, /root and the CA paths
# point at fixtures under $BATS_TEST_TMPDIR.

setup() {
  # shellcheck source=../smoke/assert-in-container.sh
  source "${BATS_TEST_DIRNAME}/../smoke/assert-in-container.sh"
  ROOT_HOME="${BATS_TEST_TMPDIR}/root"
  PROC_STATUS="${BATS_TEST_TMPDIR}/status"
  PROC_MOUNTS="${BATS_TEST_TMPDIR}/mounts"
  PROC_MOUNTINFO="${BATS_TEST_TMPDIR}/mountinfo"
  API_CA="${BATS_TEST_TMPDIR}/api.crt"
  AUTH_PROXY_CA="${BATS_TEST_TMPDIR}/auth-proxy.crt"
  CA_BUNDLE="${BATS_TEST_TMPDIR}/bundle.crt"
  SEED_SETTINGS="${BATS_TEST_TMPDIR}/seed.json"
  PLUGINS_DIR="${BATS_TEST_TMPDIR}/plugins"
  mkdir -p "$ROOT_HOME"
  unset EXPECT_OPTINS EXPECT_EPHEMERAL AWS_PROFILE GITLAB_TOKEN TF_TOKEN_app_terraform_io \
    AZURE_DEVOPS_EXT_PAT ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY EXPECT_SETTINGS EXPECT_SETTINGS_SENTINEL \
    EXPECT_PLUGIN EXPECT_PLUGIN_NAME
  # A writable fixture can't produce EROFS; that check needs a real :ro mount.
  assert_write_fails_ro() { pass "$1: stubbed"; }
}

# --- pass / fail / assert_eq -------------------------------------------------

@test "pass and fail bump their counters" {
  pass a >/dev/null
  pass b >/dev/null
  fail c >/dev/null
  [ "$PASS_COUNT" -eq 2 ]
  [ "$FAIL_COUNT" -eq 1 ]
}

@test "assert_eq passes on equal values" {
  assert_eq lbl x x >/dev/null
  [ "$PASS_COUNT" -eq 1 ] && [ "$FAIL_COUNT" -eq 0 ]
  run assert_eq lbl x x
  [ "$output" = "PASS: lbl: got 'x'" ]
}

@test "assert_eq fails on different values" {
  assert_eq lbl x y >/dev/null
  [ "$PASS_COUNT" -eq 0 ] && [ "$FAIL_COUNT" -eq 1 ]
  run assert_eq lbl x y
  [ "$output" = "FAIL: lbl: expected 'y', got 'x'" ]
}

# --- path_index / assert_path_before -----------------------------------------

@test "path_index finds an entry" {
  PATH=/a:/b:/c run path_index /b
  [ "$output" = 1 ]
}

@test "path_index returns -1 when absent" {
  PATH=/a:/b run path_index /z
  [ "$output" = -1 ]
}

@test "path_index does not match a prefix" {
  PATH=/root/.local/bin/foo:/usr/bin run path_index /root/.local/bin
  [ "$output" = -1 ]
}

@test "assert_path_before: first missing" {
  PATH=/b run assert_path_before /a /b
  [[ "$output" == "FAIL: path-order: /a is not on PATH"* ]]
}

@test "assert_path_before: second missing" {
  PATH=/a run assert_path_before /a /b
  [[ "$output" == "FAIL: path-order: /b is not on PATH"* ]]
}

@test "assert_path_before: correct order" {
  PATH=/a:/b run assert_path_before /a /b
  [ "$output" = "PASS: path-order: /a (#0) precedes /b (#1)" ]
}

@test "assert_path_before: wrong order" {
  PATH=/b:/a run assert_path_before /a /b
  [[ "$output" == "FAIL: path-order: expected /a before /b"* ]]
}

# --- optin_config_path -------------------------------------------------------

@test "optin_config_path maps every opt-in" {
  [ "$(optin_config_path aws)" = "${ROOT_HOME}/.aws/config:AWS_PROFILE" ]
  [ "$(optin_config_path glab)" = "${ROOT_HOME}/.config/glab-cli:GITLAB_TOKEN" ]
  [ "$(optin_config_path tfe)" = "${ROOT_HOME}/.terraform.d/credentials.tfrc.json:TF_TOKEN_app_terraform_io" ]
  [ "$(optin_config_path az)" = "${ROOT_HOME}/.azure:AZURE_DEVOPS_EXT_PAT" ]
}

@test "optin_config_path is empty for an unknown name" {
  [ -z "$(optin_config_path nope)" ]
}

# --- check_credentials -------------------------------------------------------

@test "check_credentials: nothing granted, nothing present" {
  run check_credentials
  [[ "$output" != *FAIL* ]]
  [[ "$output" == *"PASS: masked-glab: config path absent"* ]]
  [[ "$output" == *"PASS: leak-glab: GITLAB_TOKEN not forwarded"* ]]
}

@test "check_credentials: granted opt-in with fixture and env passes" {
  mkdir -p "${ROOT_HOME}/.config/glab-cli"
  echo SMOKE-SENTINEL > "${ROOT_HOME}/.config/glab-cli/config.yml"
  : > "$AUTH_PROXY_CA"
  EXPECT_OPTINS=glab,az GITLAB_TOKEN=claude-docker-proxy AZURE_DEVOPS_EXT_PAT=SMOKE-SENTINEL-pat \
    run check_credentials
  [[ "$output" != *FAIL* ]]
  [[ "$output" == *"PASS: optin-glab-content"* ]]
  [[ "$output" == *"PASS: optin-glab-env"* ]]
  [[ "$output" == *"PASS: optin-glab-proxy:"* ]]
  [[ "$output" == *"PASS: optin-glab-proxy-ca"* ]]
  [[ "$output" == *"PASS: optin-az-env"* ]]
}

@test "check_credentials: --glab with the real token or no session CA fails" {
  mkdir -p "${ROOT_HOME}/.config/glab-cli"
  echo SMOKE-SENTINEL > "${ROOT_HOME}/.config/glab-cli/config.yml"
  EXPECT_OPTINS=glab GITLAB_TOKEN=glpat-real run check_credentials
  [[ "$output" == *"FAIL: optin-glab-proxy:"* ]]
  [[ "$output" == *"FAIL: optin-glab-proxy-ca"* ]]
}

@test "check_credentials: granted opt-in without fixture or env fails" {
  EXPECT_OPTINS=tfe run check_credentials
  [[ "$output" == *"FAIL: optin-tfe: config path missing"* ]]
  [[ "$output" == *"FAIL: optin-tfe-content"* ]]
  [[ "$output" == *"FAIL: optin-tfe-env"* ]]
}

@test "check_credentials: populated config without its opt-in fails" {
  mkdir -p "${ROOT_HOME}/.azure"
  touch "${ROOT_HOME}/.azure/x"
  run check_credentials
  [[ "$output" == *"FAIL: masked-az: config path unexpectedly populated"* ]]
}

@test "check_credentials: env var leaked without its opt-in fails" {
  GITLAB_TOKEN=leak run check_credentials
  [[ "$output" == *"FAIL: leak-glab: GITLAB_TOKEN is set"* ]]
  [[ "$output" == *"PASS: leak-tfe"* ]]
}

@test "check_credentials leaves IFS alone" {
  EXPECT_OPTINS=aws,glab check_credentials >/dev/null
  [ "$IFS" = $' \t\n' ]
}

# --- check_security ----------------------------------------------------------

status_fixture() {
  printf '%s\n' "CapPrm:	0000000000000000" "CapEff:	0000000000000000" \
    "CapBnd:	00000000000000c5" "NoNewPrivs:	1" "$@" > "$PROC_STATUS"
}

@test "check_security: dropped posture passes" {
  status_fixture "CapAmb:	0000000000000000"
  find() { :; }  # skip the setuid walk over the runner's whole filesystem
  EXPECT_UID=1000 run check_security
  [[ "$output" != *"FAIL: Cap"* ]] && [[ "$output" != *"FAIL: NoNewPrivs"* ]]
  [[ "$output" == *"PASS: CapAmb=0"* ]]
  [[ "$output" == *"PASS: CapBnd+NoNewPrivs"* ]]
}

@test "check_security: root runs with no capabilities at all (#210)" {
  printf '%s\n' "CapPrm:	0000000000000000" "CapEff:	0000000000000000" "CapAmb:	0000000000000000" \
    "CapBnd:	0000000000000000" "NoNewPrivs:	1" > "$PROC_STATUS"
  find() { :; }
  EXPECT_UID=0 run check_security
  [[ "$output" != *"FAIL: root:"* ]] && [[ "$output" != *"FAIL: NoNewPrivs"* ]]
  [[ "$output" == *"PASS: root: CapEff=0"* ]]
  [[ "$output" == *"PASS: root: CapBnd=0"* ]]
}

@test "check_security: root holding the setup caps fails (#210)" {
  printf '%s\n' "CapPrm:	00000000000000c5" "CapEff:	00000000000000c5" "CapAmb:	0000000000000000" \
    "CapBnd:	00000000000000c5" "NoNewPrivs:	1" > "$PROC_STATUS"
  find() { :; }
  EXPECT_UID=0 run check_security
  [[ "$output" == *"FAIL: root: CapEff=0"* ]]
  [[ "$output" == *"FAIL: root: CapBnd=0"* ]]
}

@test "check_security: a missing Cap field fails instead of aborting" {
  status_fixture
  EXPECT_UID=1000 run bash -c 'set -euo pipefail; source "$1"; PROC_STATUS=$2; find() { :; }; check_security; echo done' _ \
    "${BATS_TEST_DIRNAME}/../smoke/assert-in-container.sh" "$PROC_STATUS"
  [[ "$output" == *"FAIL: CapAmb=0: expected '0000000000000000', got ''"* ]]
  [[ "$output" == *done* ]]
}

# --- check_git_stat ----------------------------------------------------------

@test "check_git_stat: passes on minimal and fails on anything else" {
  git() { echo minimal; }
  run check_git_stat
  [[ "$output" == *"PASS: git-check-stat-system: got 'minimal'"* ]]
  git() { :; }
  run check_git_stat
  [[ "$output" == *"FAIL: git-check-stat-system: expected 'minimal', got ''"* ]]
}

# --- check_git_trust ---------------------------------------------------------

# git stands in for the system config and `git init`; git_opens answers per
# path: OUTSIDE for a repo outside the workspace, INSIDE for one under it.
git_trust_stubs() {
  WORKSPACE="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$WORKSPACE"
  SYSTEM_TRUST="$WORKSPACE"$'\n'"$WORKSPACE/*"
  OUTSIDE="fatal: detected dubious ownership in repository at '/tmp/x'"
  INSIDE=ok
  INIT_FAILS=""
  git() {
    case "$1" in
      config) printf '%s\n' "$SYSTEM_TRUST" ;;
      init) [ -z "$INIT_FAILS" ] && mkdir -p "$3" ;;
    esac
  }
  git_opens() {
    case "$1" in "$WORKSPACE"/*) echo "$INSIDE" ;; *) echo "$OUTSIDE" ;; esac
  }
}

@test "check_git_trust: the vouched-for workspace is trusted and a foreign repo refused" {
  git_trust_stubs
  run check_git_trust
  [[ "$output" == *"PASS: git-safe-directory-system: got '$WORKSPACE,$WORKSPACE/*'"* ]]
  [[ "$output" == *"PASS: git-trust: foreign-owned repo outside /workspaces refused"* ]]
  [[ "$output" == *"PASS: git-trust: foreign-owned repo under a trusted workspace opens"* ]]
  [[ "$output" == *"PASS: git-trust: survives an exported GIT_CONFIG_* set"* ]]
  [[ "$output" != *FAIL* ]]
}

@test "check_git_trust: a wider system entry fails" {
  git_trust_stubs
  SYSTEM_TRUST='/workspaces/*'
  run check_git_trust
  [[ "$output" == *"FAIL: git-safe-directory-system"* ]]
}

@test "check_git_trust: a foreign repo outside /workspaces that opens fails" {
  git_trust_stubs
  OUTSIDE=ok
  run check_git_trust
  [[ "$output" == *"FAIL: git-trust: foreign-owned repo outside /workspaces was not refused"* ]]
}

@test "check_git_trust: under EXPECT_RO=1 the workspace repo is skipped" {
  git_trust_stubs
  EXPECT_RO=1 run check_git_trust
  [[ "$output" == *"PASS: git-trust-workspace: skipped (EXPECT_RO=1"* ]]
  [[ "$output" != *"under a trusted workspace"* ]]
}

@test "check_git_trust: a failed git init is a FAIL, not an abort, and leaves no repo" {
  git_trust_stubs
  INIT_FAILS=1
  run bash -c 'set -euo pipefail; source "$1"; '"$(declare -f git_trust_stubs)"'; git_trust_stubs; INIT_FAILS=1; WORKSPACE=$2; check_git_trust; echo done' _ \
    "${BATS_TEST_DIRNAME}/../smoke/assert-in-container.sh" "$WORKSPACE"
  [[ "$output" == *"FAIL: git-trust: could not create a repo outside /workspaces"* ]]
  [[ "$output" == *"FAIL: git-trust: could not create a repo under $WORKSPACE"* ]]
  [[ "$output" == *done* ]]
  [ -z "$(ls -A "$WORKSPACE")" ]
}

# --- check_mask_set ----------------------------------------------------------

# One tmpfs line per mountpoint, plus a non-tmpfs mount under /root to ignore.
write_mounts() {
  : > "$PROC_MOUNTS"
  local m
  for m in "$@"; do echo "tmpfs $m tmpfs rw 0 0" >> "$PROC_MOUNTS"; done
  echo "/dev/vda1 /root/.claude ext4 rw 0 0" >> "$PROC_MOUNTS"
}

@test "check_mask_set: no opt-ins expects every mask" {
  write_mounts /root/.claude/sessions /root/.config/gh /root/.config/glab-cli /root/.terraform.d /root/.azure /root/.aws
  run check_mask_set
  [[ "$output" == "PASS: mask-set:"* ]]
}

@test "check_mask_set: a forwarded plugin adds its data dir mask" {
  export EXPECT_PLUGIN=1
  write_mounts /root/.claude/sessions /root/.config/gh /root/.config/glab-cli /root/.terraform.d /root/.azure /root/.aws \
    /root/.claude/plugins/data/smoke-plugin-inline
  run check_mask_set
  [[ "$output" == "PASS: mask-set:"* ]]
  write_mounts /root/.claude/sessions /root/.config/gh /root/.config/glab-cli /root/.terraform.d /root/.azure /root/.aws
  run check_mask_set
  [[ "$output" == "FAIL: mask-set:"* ]]
}

# --- check_plugin --------------------------------------------------------------

@test "check_plugin: off unless EXPECT_PLUGIN=1" {
  run check_plugin
  [ -z "$output" ]
}

@test "check_plugin: mounted plugin with a tmpfs data dir passes" {
  export EXPECT_PLUGIN=1
  mkdir -p "$PLUGINS_DIR/smoke-plugin/.claude-plugin" \
    "$ROOT_HOME/.claude/plugins/data/smoke-plugin-inline"
  echo '{}' >"$PLUGINS_DIR/smoke-plugin/.claude-plugin/plugin.json"
  echo "tmpfs $ROOT_HOME/.claude/plugins/data/smoke-plugin-inline tmpfs rw 0 0" >"$PROC_MOUNTS"
  id() { echo 1000; }
  touch() { case "$1" in "$PLUGINS_DIR"/*) return 1 ;; esac; command touch "$@"; }
  run check_plugin
  [[ "$output" == *"PASS: plugin-present"* ]]
  [[ "$output" == *"PASS: plugin-copy"* ]]
  [[ "$output" == *"PASS: plugin-ro: the session can't write"* ]]
  [[ "$output" == *"PASS: plugin-data:"* ]]
  [[ "$output" == *"PASS: plugin-data-write"* ]]
  [[ "$output" != *FAIL* ]]
}

@test "check_plugin: a plugin dir that is a mount, or writable by the session, fails" {
  export EXPECT_PLUGIN=1
  mkdir -p "$PLUGINS_DIR/smoke-plugin/.claude-plugin" \
    "$ROOT_HOME/.claude/plugins/data/smoke-plugin-inline"
  echo '{}' >"$PLUGINS_DIR/smoke-plugin/.claude-plugin/plugin.json"
  printf '%s\n' "/dev/x $PLUGINS_DIR ext4 ro 0 0" \
    "tmpfs $ROOT_HOME/.claude/plugins/data/smoke-plugin-inline tmpfs rw 0 0" >"$PROC_MOUNTS"
  id() { echo 1000; }
  run check_plugin
  [[ "$output" == *"FAIL: plugin-copy"* ]]
  [[ "$output" == *"FAIL: plugin-ro: the session can write"* ]]
  [ ! -e "$PLUGINS_DIR/smoke-plugin/__smoke_write_test" ]
}

@test "check_plugin: a missing plugin or a data dir on the volume fails" {
  export EXPECT_PLUGIN=1
  : >"$PROC_MOUNTS"
  run check_plugin
  [[ "$output" == *"FAIL: plugin-present"* ]]
  mkdir -p "$PLUGINS_DIR/smoke-plugin/.claude-plugin" \
    "$ROOT_HOME/.claude/plugins/data/smoke-plugin-inline"
  echo '{}' >"$PLUGINS_DIR/smoke-plugin/.claude-plugin/plugin.json"
  run check_plugin
  [[ "$output" == *"FAIL: plugin-data:"*"not a tmpfs"* ]]
}

@test "check_mask_set: aws narrows its mask to the cli cache" {
  export EXPECT_OPTINS=aws,glab
  write_mounts /root/.claude/sessions /root/.config/gh /root/.terraform.d /root/.azure /root/.aws/cli/cache
  run check_mask_set
  [[ "$output" == "PASS: mask-set:"* ]]
}

@test "check_mask_set: a dropped mask fails" {
  write_mounts /root/.config/gh /root/.terraform.d /root/.azure /root/.aws
  run check_mask_set
  [[ "$output" == "FAIL: mask-set:"* ]]
}

@test "check_mask_set: an extra mask fails" {
  export EXPECT_EPHEMERAL=1
  write_mounts /root/.aws
  run check_mask_set
  [[ "$output" == "FAIL: mask-set:"* ]]
}

@test "check_mask_set: a mountpoint that only regex-matches is not a mask" {
  EXPECT_EPHEMERAL=1
  # '.' would match any char as an ERE.
  write_mounts /root/.claude/sessions /rootxaws
  run check_mask_set
  [[ "$output" == "PASS: mask-set:"* ]]
}

@test "check_mask_set: a missing sessions tmpfs fails, --ephemeral too" {
  EXPECT_EPHEMERAL=1
  write_mounts
  run check_mask_set
  [[ "$output" == "FAIL: mask-set:"* ]]
}

# --- check_aws_state_masking -------------------------------------------------

@test "check_aws_state_masking: ephemeral with no cache passes" {
  EXPECT_EPHEMERAL=1 run check_aws_state_masking
  [[ "$output" == "PASS: ephemeral-aws:"* ]]
}

@test "check_aws_state_masking: ephemeral with a populated cache fails" {
  mkdir -p "${ROOT_HOME}/.aws/cli/cache"
  touch "${ROOT_HOME}/.aws/cli/cache/sts.json"
  EXPECT_EPHEMERAL=1 run check_aws_state_masking
  [[ "$output" == "FAIL: ephemeral-aws:"* ]]
}

@test "check_aws_state_masking: not granted, empty .aws mask passes" {
  mkdir -p "${ROOT_HOME}/.aws"
  run check_aws_state_masking
  [[ "$output" == "PASS: masked-aws-dir:"* ]]
  [[ "$output" != *FAIL* ]]
}

@test "check_aws_state_masking: not granted, populated .aws fails" {
  mkdir -p "${ROOT_HOME}/.aws"
  touch "${ROOT_HOME}/.aws/credentials"
  run check_aws_state_masking
  [[ "$output" == "FAIL: masked-aws-dir: ${ROOT_HOME}/.aws unexpectedly populated (1 entries)" ]]
}

@test "check_aws_state_masking: a missing mask path fails" {
  run check_aws_state_masking
  [[ "$output" == "FAIL: masked-aws-dir: ${ROOT_HOME}/.aws does not exist"* ]]
}

@test "check_aws_state_masking: --aws with an empty, writable cache and config passes" {
  mkdir -p "${ROOT_HOME}/.aws/cli/cache"
  touch "${ROOT_HOME}/.aws/config"
  EXPECT_OPTINS=aws run check_aws_state_masking
  [[ "$output" == *"PASS: aws-cache-masked:"* ]]
  [[ "$output" == *"PASS: aws-cache-masked-scope:"* ]]
  [[ "$output" == *"PASS: aws-cache-writable:"* ]]
  [[ "$output" != *FAIL* ]]
  [ ! -e "${ROOT_HOME}/.aws/cli/cache/__smoke_write_test" ]
}

@test "check_aws_state_masking: --aws with the config hidden fails the scope check" {
  mkdir -p "${ROOT_HOME}/.aws/cli/cache"
  EXPECT_OPTINS=aws run check_aws_state_masking
  [[ "$output" == *"FAIL: aws-cache-masked-scope:"* ]]
}

# --- check_api ---------------------------------------------------------------

@test "check_api: CA present in the bundle passes" {
  printf '%s\n' "-----BEGIN CERTIFICATE-----" "MIIUNIQUE" > "$API_CA"
  printf '%s\n' other MIIUNIQUE > "$CA_BUNDLE"
  EXPECT_OPTINS=api ANTHROPIC_BASE_URL=https://x run check_api
  [[ "$output" == *"PASS: optin-api-ca"* ]]
}

@test "check_api: empty CA line 2 does not match any bundle" {
  printf '%s\n' "-----BEGIN CERTIFICATE-----" "" > "$API_CA"
  echo anything > "$CA_BUNDLE"
  EXPECT_OPTINS=api ANTHROPIC_BASE_URL=https://x run check_api
  [[ "$output" == *"FAIL: optin-api-ca"* ]]
}

@test "check_api: CA line starting with a dash is matched literally" {
  printf '%s\n' "-----BEGIN CERTIFICATE-----" "-v" > "$API_CA"
  echo "-v" > "$CA_BUNDLE"
  EXPECT_OPTINS=api ANTHROPIC_BASE_URL=https://x run check_api
  [[ "$output" == *"PASS: optin-api-ca"* ]]
}

@test "check_api: sidecar base URL and placeholder token pass" {
  EXPECT_OPTINS=api ANTHROPIC_BASE_URL=http://claude-docker-api-proxy:8080 \
    ANTHROPIC_AUTH_TOKEN=claude-docker-proxy run check_api
  [[ "$output" == *"PASS: optin-api-env"* ]]
  [[ "$output" == *"PASS: optin-api-proxy"* ]]
}

@test "check_api: the real base URL and token fail" {
  EXPECT_OPTINS=api ANTHROPIC_BASE_URL=https://gw.example.com ANTHROPIC_AUTH_TOKEN=sk-real run check_api
  [[ "$output" == *"FAIL: optin-api-env: ANTHROPIC_BASE_URL is 'https://gw.example.com', not the sidecar"* ]]
  [[ "$output" == *"FAIL: optin-api-proxy"* ]]
}

# --- check_secrets -----------------------------------------------------------

@test "check_secrets: the placeholder and the sidecar's 405 pass" {
  curl() { printf 405; }
  EXPECT_OPTINS=az,secrets SMOKE_SECRET_KEY=claude-docker-secret:SMOKE run check_secrets
  [[ "$output" == *"PASS: optin-secrets-proxy"* ]]
  [[ "$output" == *"PASS: optin-secrets-site"* ]]
}

@test "check_secrets: the real key or an unreachable sidecar fails" {
  curl() { printf 000; return 6; }
  EXPECT_OPTINS=secrets SMOKE_SECRET_KEY=SMOKE-SENTINEL-SECRETS run check_secrets
  [[ "$output" == *"FAIL: optin-secrets-proxy"* ]]
  [[ "$output" == *"FAIL: optin-secrets-site: TRACE on the secret host got HTTP 000"* ]]
}

@test "check_secrets: a secret variable without the opt-in is a leak" {
  EXPECT_OPTINS=glab run check_secrets
  [[ "$output" == *"PASS: leak-secrets"* ]]
  EXPECT_OPTINS=glab SMOKE_SECRET_KEY=x run check_secrets
  [[ "$output" == *"FAIL: leak-secrets"* ]]
}

# --- check_settings ----------------------------------------------------------

@test "check_egress_api_key: the short --api placeholder is matched whole" {
  ANTHROPIC_API_KEY=claude-docker-proxy
  printf '{"customApiKeyResponses":{"approved":["claude-docker-proxy"]}}' >"$ROOT_HOME/.claude.json"
  check_egress_api_key >/dev/null
  [ "$PASS_COUNT" -eq 1 ] && [ "$FAIL_COUNT" -eq 0 ]
}

@test "check_egress_api_key: a long key is matched on its last 20 characters" {
  ANTHROPIC_API_KEY=sk-fake-egress-smoke-api-key-0123456789
  printf '{"customApiKeyResponses":{"approved":["-api-key-0123456789"]}}' >"$ROOT_HOME/.claude.json"
  check_egress_api_key >/dev/null
  [ "$PASS_COUNT" -eq 0 ] && [ "$FAIL_COUNT" -eq 1 ]
  printf '{"customApiKeyResponses":{"approved":["e-api-key-0123456789"]}}' >"$ROOT_HOME/.claude.json"
  check_egress_api_key >/dev/null
  [ "$PASS_COUNT" -eq 1 ]
}

@test "check_egress_api_key: no approval fails" {
  ANTHROPIC_API_KEY=claude-docker-proxy
  printf '{}' >"$ROOT_HOME/.claude.json"
  run check_egress_api_key
  [[ "$output" == "FAIL: egress-api-key: ANTHROPIC_API_KEY not approved in ~/.claude.json" ]]
}

@test "check_settings: sentinel mismatch reports size, not content" {
  mkdir -p "${ROOT_HOME}/.claude"
  echo '{"token":"secret"}' > "${ROOT_HOME}/.claude/settings.json"
  EXPECT_SETTINGS=1 EXPECT_SETTINGS_SENTINEL=want run check_settings
  [[ "$output" == *"FAIL: settings-content"*"19 bytes"* ]]
  [[ "$output" != *secret* ]]
}

@test "check_settings: sentinel starting with a dash is matched literally" {
  mkdir -p "${ROOT_HOME}/.claude"
  echo '{"x":"-v"}' > "${ROOT_HOME}/.claude/settings.json"
  EXPECT_SETTINGS=1 EXPECT_SETTINGS_SENTINEL=-v run check_settings
  [[ "$output" == *"PASS: settings-content"* ]]
  [[ "$output" == *"PASS: settings-rename"* ]]
}

@test "check_settings: no seed on fresh volumes passes when nothing was seeded" {
  EXPECT_SETTINGS=0 run check_settings
  [ "$output" = "PASS: settings-absent: no settings file without a seed" ]
}

@test "check_settings: no seed but a settings file fails" {
  mkdir -p "${ROOT_HOME}/.claude"
  echo '{}' > "${ROOT_HOME}/.claude/settings.json"
  EXPECT_SETTINGS=0 run check_settings
  [[ "$output" == "FAIL: settings-absent:"* ]]
}

@test "check_settings: keep passes on a persisted file with no seed" {
  mkdir -p "${ROOT_HOME}/.claude"
  echo '{"env":{"S":"V2"}}' > "${ROOT_HOME}/.claude/settings.json"
  EXPECT_SETTINGS=keep EXPECT_SETTINGS_SENTINEL=V2 run check_settings
  [[ "$output" == *"PASS: settings-keep: no seed mounted this run"* ]]
  [[ "$output" == *"PASS: settings-content:"* ]]
  [[ "$output" != *FAIL* ]]
}

@test "check_settings: keep fails when a seed is mounted" {
  mkdir -p "${ROOT_HOME}/.claude"
  echo '{"env":{"S":"V2"}}' > "${ROOT_HOME}/.claude/settings.json"
  echo '{}' > "$SEED_SETTINGS"
  EXPECT_SETTINGS=keep EXPECT_SETTINGS_SENTINEL=V2 run check_settings
  [[ "$output" == *"FAIL: settings-keep: seed present at ${SEED_SETTINGS}"* ]]
}

@test "check_settings: keep fails when the persisted file is gone" {
  EXPECT_SETTINGS=keep EXPECT_SETTINGS_SENTINEL=V2 run check_settings
  [[ "$output" == *"FAIL: settings-present:"* ]]
}

# --- check_git_config_ro -------------------------------------------------------

# A mountinfo line for the overlay with MOUNT_OPTS, and git standing in for the
# system setting (AUTOSETUP) and the refused write (GIT_MSG). The overlay file
# is mode 0444, so the in-place write fails as a :ro mount would (not as root).
git_config_ro_stubs() {
  WORKSPACE="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$WORKSPACE/.git"
  echo '[core]' >"$WORKSPACE/.git/config"
  chmod 444 "$WORKSPACE/.git/config"
  MOUNT_OPTS=ro AUTOSETUP=false GIT_MSG="error: could not write config file .git/config: Device or resource busy"
  printf '335 325 0:45 /stage/git-config-ws %s %s,nosuid - fakeowner /run rw\n' \
    "$WORKSPACE/.git/config" "$MOUNT_OPTS" >"$PROC_MOUNTINFO"
  git() {
    case "$*" in
      "config --system --get branch.autoSetupMerge") echo "$AUTOSETUP" ;;
      "-C $WORKSPACE config --local"*) echo "$GIT_MSG" >&2; return 255 ;;
      *) return 1 ;;
    esac
  }
}

@test "check_git_config_ro: a read-only overlay, the setting and git's message pass" {
  [ "$(id -u)" != 0 ] || skip "root writes a mode-0444 file"
  git_config_ro_stubs
  run check_git_config_ro
  [[ "$output" == *"PASS: git-config-ro: overlay mounted read-only: got 'ro'"* ]]
  [[ "$output" == *"PASS: git-config-ro: image sets branch.autoSetupMerge=false"* ]]
  [[ "$output" == *"PASS: git-config-ro: git config --local refused (error: could not write config file"* ]]
  [[ "$output" == *"PASS: git-config-ro: an in-place write to .git/config refused"* ]]
  [[ "$output" != *FAIL* ]]
}

@test "check_git_config_ro: a writable overlay or a missing setting fails" {
  git_config_ro_stubs
  sed -i 's/ ro,nosuid / rw,nosuid /' "$PROC_MOUNTINFO"
  AUTOSETUP=""
  run check_git_config_ro
  [[ "$output" == *"FAIL: git-config-ro: overlay mounted read-only: expected 'ro', got 'rw'"* ]]
  [[ "$output" == *"FAIL: git-config-ro: image sets branch.autoSetupMerge=false"* ]]
}

@test "check_git_config_ro: under EXPECT_RO=1 git's lock message is expected instead" {
  git_config_ro_stubs
  EXPECT_RO=1 run check_git_config_ro
  [[ "$output" == *"FAIL: git-config-ro: git config --local failed without 'could not lock config file'"* ]]
  GIT_MSG="error: could not lock config file .git/config: Read-only file system"
  EXPECT_RO=1 run check_git_config_ro
  [[ "$output" == *"PASS: git-config-ro: git config --local refused (error: could not lock config file"* ]]
}

# --- check_git_hooks_ro --------------------------------------------------------

# A mountinfo line for the hooks copy with MOUNT_OPTS. The hooks dir is mode
# 0555, so the write fails as a :ro mount would (not as root).
git_hooks_ro_stubs() {
  WORKSPACE="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$WORKSPACE/.git/hooks"
  chmod 555 "$WORKSPACE/.git/hooks"
  printf '336 325 0:45 /stage/git-hooks-ws %s %s,nosuid - fakeowner /run rw\n' \
    "$WORKSPACE/.git/hooks" "${1:-ro}" >"$PROC_MOUNTINFO"
}

@test "check_git_hooks_ro: a read-only hooks mount that refuses a write passes" {
  [ "$(id -u)" != 0 ] || skip "root writes a mode-0555 directory"
  git_hooks_ro_stubs ro
  run check_git_hooks_ro
  [[ "$output" == *"PASS: git-hooks-ro: hooks mounted read-only: got 'ro'"* ]]
  [[ "$output" == *"PASS: git-hooks-ro: writing a hook refused"* ]]
  [[ "$output" != *FAIL* ]]
}

@test "check_git_hooks_ro: a writable hooks dir fails, and the planted hook is removed" {
  git_hooks_ro_stubs rw
  chmod 755 "$WORKSPACE/.git/hooks"
  run check_git_hooks_ro
  [[ "$output" == *"FAIL: git-hooks-ro: hooks mounted read-only: expected 'ro', got 'rw'"* ]]
  [[ "$output" == *"FAIL: git-hooks-ro: writing a hook succeeded"* ]]
  [ ! -e "$WORKSPACE/.git/hooks/post-checkout" ]
}

@test "check_git_hooks_ro: under EXPECT_RO=1 only the write is checked" {
  [ "$(id -u)" != 0 ] || skip "root writes a mode-0555 directory"
  git_hooks_ro_stubs ro
  : >"$PROC_MOUNTINFO"
  EXPECT_RO=1 run check_git_hooks_ro
  [[ "$output" == *"PASS: git-hooks-ro: no hooks mount check (EXPECT_RO=1"* ]]
  [[ "$output" == *"PASS: git-hooks-ro: writing a hook refused"* ]]
  [[ "$output" != *FAIL* ]]
}

# --- check_package_managers --------------------------------------------------

# `run` turns errexit off, so an abort under main's `set -e` only shows in a
# fresh shell. $1 is setup that runs after the stubs.
run_package_managers_errexit() {
  run bash -c 'set -euo pipefail; source "$1"; '"$(declare -f package_manager_stubs)"'
    package_manager_stubs; '"$1"'; check_package_managers; echo done' _ \
    "${BATS_TEST_DIRNAME}/../smoke/assert-in-container.sh"
}

# npm, uv, stat and id are stubbed; the defaults are the passing case.
package_manager_stubs() {
  NPMRC="${BATS_TEST_TMPDIR}/npmrc"
  : >"$NPMRC"
  NPM_AGE=1 NPM_CI_RC=0 OWNER=root FAKE_UID=0 UV_CUTOFF=None UV_SYNC_RC=0 UV_REWRITES=0
  NPM_GLOBALCONFIG_RC=0 NPM_LOCK_RC=0 NPM_PROJECT_AGE=""
  npm() {
    case "$*" in
      "config get globalconfig")
        [ "$NPM_GLOBALCONFIG_RC" = 0 ] || return "$NPM_GLOBALCONFIG_RC"
        echo "$NPMRC" ;;
      "config get min-release-age")
        if [ ! -f .npmrc ]; then echo "$NPM_AGE"
        elif [ -n "$NPM_PROJECT_AGE" ]; then echo "$NPM_PROJECT_AGE"
        else sed -n 's/^min-release-age=//p' .npmrc; fi ;;
      install*) return "$NPM_LOCK_RC" ;;
      ci*) return "$NPM_CI_RC" ;;
    esac
  }
  uv() {
    case "$1" in
      pip) printf 'exclude_newer: ExcludeNewer {\n    global: %s,\n' "$UV_CUTOFF" ;;
      lock) echo locked >uv.lock ;;
      sync)
        [ "$UV_REWRITES" = 0 ] || echo rewritten >uv.lock
        return "$UV_SYNC_RC" ;;
    esac
  }
  stat() { echo "$OWNER"; }
  id() { echo "$FAKE_UID"; }
}

@test "check_package_managers: the image defaults pass" {
  package_manager_stubs
  run check_package_managers
  [[ "$output" != *"FAIL:"* ]]
  [[ "$output" == *"PASS: npm-min-release-age-default"* ]]
  [[ "$output" == *"skipped, session runs as root"* ]]
  [[ "$output" == *"PASS: npm-project-npmrc-overrides"* ]]
  [[ "$output" == *"PASS: npm-ci-lockfile"* ]]
  [[ "$output" == *"PASS: uv-no-global-exclude-newer"* ]]
  [[ "$output" == *"PASS: uv-sync-locked"* ]]
}

@test "check_package_managers: a wrong npm default and owner fail" {
  package_manager_stubs
  NPM_AGE=null OWNER=coder
  run check_package_managers
  [[ "$output" == *"FAIL: npm-min-release-age-default"* ]]
  [[ "$output" == *"FAIL: npm-globalconfig-owner"* ]]
}

@test "check_package_managers: a missing global npmrc fails" {
  package_manager_stubs
  rm "$NPMRC"
  run check_package_managers
  [[ "$output" == *"FAIL: npm-globalconfig-readonly: $NPMRC does not exist"* ]]
}

@test "check_package_managers: a global npmrc the user can write fails" {
  package_manager_stubs
  FAKE_UID=1000
  run check_package_managers
  [[ "$output" == *"FAIL: npm-globalconfig-readonly: $NPMRC is writable"* ]]
}

@test "check_package_managers: a read-only global npmrc passes" {
  [ "$(command id -u)" != 0 ] || skip "root can write any file"
  package_manager_stubs
  FAKE_UID=1000
  chmod 0444 "$NPMRC"
  run check_package_managers
  [[ "$output" == *"PASS: npm-globalconfig-readonly: $NPMRC is not writable"* ]]
}

@test "check_package_managers: an ignored project npmrc fails" {
  package_manager_stubs
  NPM_PROJECT_AGE=1
  run check_package_managers
  [[ "$output" == *"FAIL: npm-project-npmrc-overrides"* ]]
}

@test "check_package_managers: a failing globalconfig lookup is a FAIL, not an abort" {
  run_package_managers_errexit 'NPM_GLOBALCONFIG_RC=1'
  [ "$status" -eq 0 ]
  [[ "$output" == *done ]]
  [[ "$output" == *"FAIL: npm-globalconfig-readonly:"*"does not exist"* ]]
}

@test "check_package_managers: a failing lockfile creation fails" {
  package_manager_stubs
  NPM_LOCK_RC=1
  run check_package_managers
  [[ "$output" == *"FAIL: npm-ci-lockfile"* ]]
}

@test "check_package_managers: a failing npm ci fails" {
  package_manager_stubs
  NPM_CI_RC=1
  run check_package_managers
  [[ "$output" == *"FAIL: npm-ci-lockfile"* ]]
}

@test "check_package_managers: a global uv cutoff fails" {
  package_manager_stubs
  UV_CUTOFF=2026-01-01
  run check_package_managers
  [[ "$output" == *"FAIL: uv-no-global-exclude-newer"* ]]
}

@test "check_package_managers: a failing uv sync fails" {
  package_manager_stubs
  UV_SYNC_RC=1
  run check_package_managers
  [[ "$output" == *"FAIL: uv-sync-locked"* ]]
}

@test "check_package_managers: a rewritten uv.lock fails" {
  package_manager_stubs
  UV_REWRITES=1
  run check_package_managers
  [[ "$output" == *"FAIL: uv-sync-locked"* ]]
}

@test "check_package_managers: a failed mktemp is a FAIL, not an abort" {
  run_package_managers_errexit 'mktemp() { return 1; }'
  [ "$status" -eq 0 ]
  [[ "$output" == *done ]]
  [[ "$output" == *"FAIL: package-managers: could not create a scratch dir"* ]]
}

@test "check_package_managers: unwritable fixtures fail and are cleaned up" {
  package_manager_stubs
  SCRATCH="${BATS_TEST_TMPDIR}/scratch"
  mktemp() { : >"$SCRATCH"; echo "$SCRATCH"; }
  run check_package_managers
  [ "$status" -eq 0 ]
  [[ "$output" == *"FAIL: package-managers: could not write the fixtures"* ]]
  [ ! -e "$SCRATCH" ]
}

# --- main --------------------------------------------------------------------

@test "main: an interrupted run removes the scratch dir" {
  mkdir "${BATS_TEST_TMPDIR}/scratch"
  DIR="${BATS_TEST_TMPDIR}/scratch" run bash -c 'source "$1"
    check_entrypoint_reached() { SCRATCH_DIR="$DIR"; kill -TERM $$; }
    main' _ "${BATS_TEST_DIRNAME}/../smoke/assert-in-container.sh"
  [ "$status" -ne 0 ]
  [ ! -e "${BATS_TEST_TMPDIR}/scratch" ]
}

# Stub every check but check_settings with a passing one.
stub_checks() {
  check_entrypoint_reached() { pass c1; }
  check_identity() { pass c2; }
  check_security() { pass c3; }
  check_path_order() { pass c4; }
  check_package_managers() { pass c4a; }
  check_git_trust() { pass c4b; }
  check_git_config_ro() { pass c4c; }
  check_git_hooks_ro() { pass c4d; }
  check_git_stat() { pass c4e; }
  check_workspace_write() { pass c5; }
  check_credentials() { pass c6; }
  check_aws_state_masking() { pass c7; }
  check_api() { pass c8; }
  check_secrets() { pass c8b; }
  check_mask_set() { pass c9; }
}

@test "main exits 1 with RESULT: FAIL when any check fails" {
  stub_checks
  check_settings() { fail settings; }
  run main
  [ "$status" -eq 1 ]
  [[ "$output" == *"Results: 15 passed, 1 failed"* ]]
  [[ "$output" == *"RESULT: FAIL" ]]
  [[ "$output" != *"RESULT: PASS"* ]]
}

@test "main exits 0 with RESULT: PASS when every check passes" {
  stub_checks
  check_settings() { pass settings; }
  run main
  [ "$status" -eq 0 ]
  [[ "$output" == *"RESULT: PASS" ]]
}
