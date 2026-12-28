## 1. Flags and configuration

- [x] 1.1 `--jira` and `--confluence` in `parse_args`, the help text and `CLAUDE_DOCKER_FLAGS`
- [x] 1.2 `parse_atlassian_site`: check the URL, the host, the port, the token and the email; every refusal names the variable and never the token
- [x] 1.3 `check_atlassian_session`, after token discovery: the `--glab` host

## 2. Sidecar

- [x] 2.1 `stage_jira_proxy_site`, `stage_confluence_proxy_site` and the common policy file, all constant text
- [x] 2.2 One site for both products on one host and port
- [x] 2.3 `start_auth_sidecar`: credentials by bare name, `--add-host` per distinct host, placeholders, the session CA
- [x] 2.4 `sidecar_name` covers the Jira and Confluence hosts

## 3. Egress lock and allowlist

- [x] 3.1 The egress proxy resolves the hosts to the sidecar and opens their own port
- [x] 3.2 `check_allowlist_session` needs the hosts covered by an entry

## 4. Tests

- [x] 4.1 `tests/test_auth_proxy_caddyfile.py`: constant config; a real Caddy sets the credential per path, applies the policy, drops cookies and logs no header
- [x] 4.2 `tests/test_atlassian_sites.py`: the whole wrapper with a stub runtime; every startup refusal
- [x] 4.3 `tests/bats/run.bats`: parsing, the help text, the sidecar wiring, the egress rules, the allowlist check, and a squid config for the harness
- [x] 4.4 A `jira` opt-in in the smoke cells: a request through the sidecar in a real container

## 5. Docs

- [x] 5.1 `docs/auth.md`: table rows and a "Jira and Confluence" section
- [x] 5.2 `docs/security.md`, `docs/usage.md`, `README.md`
- [x] 5.3 `docs/vision-and-scope.md` and `assets/architecture.svg`
