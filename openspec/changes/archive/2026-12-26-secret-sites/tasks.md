## 1. Flag and configuration

- [x] 1.1 `--secrets` in `parse_args`, the help text and `CLAUDE_DOCKER_FLAGS`
- [x] 1.2 `parse_secret_sites`: scan `CLAUDE_DOCKER_SECRET_*`, check the grammar, the hosts and the variables; every refusal names the variable and not its value
- [x] 1.3 `check_secret_session`, after token discovery: the `--glab` host, and a `VAR` another opt-in forwards by name

## 2. Sidecar

- [x] 2.1 `stage_secret_proxy_site`: one site file per secret from a constant template
- [x] 2.2 `start_auth_sidecar`: header values by bare name, `--add-host`, placeholders, the forwarded `USERVAR`, the session CA
- [x] 2.3 `sidecar_name` covers the secret hosts, so `CLAUDE_DOCKER_ADD_HOSTS` entries for them stay off the agent container

## 3. Egress lock and allowlist

- [x] 3.1 The egress proxy resolves each secret host to the sidecar and opens its own port
- [x] 3.2 `check_allowlist_session` needs every secret host covered by an entry

## 4. Tests

- [x] 4.1 `tests/test_auth_proxy_caddyfile.py`: the template is constant; a real Caddy replaces the header per scheme, keeps keys apart and logs no header
- [x] 4.2 `tests/test_secret_sites.py`: the whole wrapper with a stub runtime; the key is in neither container's argv nor the agent's environment; every startup refusal
- [x] 4.3 `tests/bats/run.bats`: parsing, the sidecar wiring, the egress rules and the allowlist check

## 5. Docs

- [x] 5.1 `docs/auth.md`: table row, a "Secret sites" section with a Jira Cloud example and the limitations, the egress allowlist paragraphs
- [x] 5.2 `docs/security.md`, `docs/usage.md`, `docs/vision-and-scope.md`
