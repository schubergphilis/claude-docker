## 1. Flag and configuration

- [x] 1.1 `--secrets` in `parse_args`, the help text and `CLAUDE_DOCKER_FLAGS`
- [x] 1.2 `parse_secret_sites`: scan `CLAUDE_DOCKER_SECRET_*`, check the grammar, the hosts and the variables; every refusal names the variable and not its value
- [x] 1.3 `check_secret_session`, after token discovery: the `--glab` host, and a `VAR` another opt-in forwards by name

## 2. Sidecar

- [x] 2.1 `stage_secret_proxy_site`: one site file per secret from a constant template
- [x] 2.2 `start_auth_sidecar`: header values by bare name, `--add-host`, placeholders, the forwarded `USERVAR`, the session CA
- [x] 2.3 `sidecar_name` covers the secret hosts, so `CLAUDE_DOCKER_ADD_HOSTS` entries for them stay off the agent container
- [x] 2.4 The site answers `TRACE` and `TRACK`, in any letter case, with 405 before the header is set, and drops `Set-Cookie` from the headers of the final response
- [x] 2.5 `parse_secret_sites` refuses port 80
- [x] 2.6 The sidecar's global log drops request headers
- [x] 2.7 Variable names come from `env`, so a name that is no shell identifier is refused; a token variable of `--gh`, `--glab` or `--api` is refused as the Basic user

## 3. Egress lock and allowlist

- [x] 3.1 The egress proxy resolves each secret host to the sidecar and opens its own port
- [x] 3.2 `check_allowlist_session` needs every secret host covered by an entry

## 4. Tests

- [x] 4.1 `tests/test_auth_proxy_caddyfile.py`: the template is constant; a real Caddy replaces the header per scheme, keeps keys apart and logs no header
- [x] 4.2 `tests/test_secret_sites.py`: the whole wrapper with a stub runtime; the key is in neither container's argv nor the agent's environment; every startup refusal
- [x] 4.3 `tests/bats/run.bats`: parsing, the sidecar wiring, the egress rules and the allowlist check
- [x] 4.4 `TRACE` and `Set-Cookie` against a real Caddy; port 80 in `test_host` and bats
- [x] 4.5 `print_help` assertion for `--secrets` and `CLAUDE_DOCKER_SECRET_<NAME>`
- [x] 4.6 The squid harness parses the secret port rules: `lock-secrets` (with a golden file) and `allowlist-secrets`
- [x] 4.7 A `secrets` opt-in in the smoke cells and the combined CI cell: the placeholder, and a `TRACE` that only the sidecar answers with 405

## 5. Docs

- [x] 5.1 `docs/auth.md`: table row, a "Secret sites" section with a Jira Cloud example and the limitations, the egress allowlist paragraphs
- [x] 5.2 `docs/security.md`, `docs/usage.md`, `docs/maintenance.md`, `CONTRIBUTING.md`
