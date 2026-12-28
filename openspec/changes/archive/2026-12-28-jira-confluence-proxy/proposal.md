# Jira and Confluence through the auth-proxy sidecar

## Why

A session often needs the ticket or the page behind the code: read an issue, add a comment, update a page. Today the only way to give it access is to put the Atlassian token in the container, where the agent can read it and take it out of the session.

An earlier draft of this change (`--secrets`, PR #330) held a key for any host the user names. Review found that it changed the project's scope without a maintainers' decision, and that the sidecar could apply no request policy to an API it knows nothing about. The suggestion that followed was the narrower route: named integrations for Jira and Confluence, with a policy, like `--gh` and `--glab`. This change takes it.

## What Changes

- **New opt-in flags `--jira` and `--confluence`.** Each reads three host variables: `<NAME>_URL` (the site), `<NAME>_API_TOKEN` and `<NAME>_EMAIL` (Basic auth when set, as Atlassian Cloud expects; Bearer when unset, as Data Center expects). Without its flag a product's variables are ignored.
- **The token stays in the session's auth-proxy sidecar.** The site's host resolves to the sidecar in the agent container. The sidecar sets the credential on the product's REST and download paths only, and forwards over `https`. The agent container gets the URL, the account and the placeholder `claude-docker-proxy`.
- **A default request policy**, fixed: no `DELETE`, no `TRACE`, no method overrides, no write with `;` in the path, and none of the writes known to leave access or a data feed behind (personal access tokens, webhooks, application links, users and groups, roles, permission schemes, space permissions, content restrictions, global settings).
- **`Set-Cookie` is dropped** from every answer, so a session cookie never reaches the agent.
- **One site serves both products** when they share a host and port, as on Atlassian Cloud, where Confluence lives under `/wiki`.
- **Fail-closed startup.** A URL that is not `https://`, an IP address, port 80, a host another proxied service has, a missing token and the same URL for both products each stop the session before any container exists, with a message that never prints the token.
- **`--egress-lock` and `--egress-allowlist`** treat the Jira and Confluence hosts like the `--glab` host.
- **Statusline tags** `jira` and `confluence`.
- **Scope.** `docs/vision-and-scope.md` adds issue trackers and wikis to the integrations, and the architecture picture shows Jira and Confluence.

## Capabilities

### New Capabilities

- `jira-confluence-auth-proxy`: the two opt-in flags, their variables and startup refusals, token isolation from the agent container, the sidecar site and where it sets the credential, the default request policy, cookie stripping and audit logging.

### Modified Capabilities

- `api-egress-policy`:
  - "Composes with the --gh auth-proxy sidecar": the Jira and Confluence hosts join the names the sidecar serves, and their own port is opened.
  - "Allowlist ports": a Jira or Confluence host is reachable on its own port.
  - "--gh and --glab need their sidecar's hosts in the file": the same holds for the Jira and Confluence hosts.
- `cli-help`: "Help output enumerates every wrapper flag" lists `--jira`, `--confluence` and their six variables.

## Non-goals

- A key for a host the user names (`--secrets`). Dropped; see Why.
- Token sources (#290, route 2).
- A Jira or Confluence client in the image. The agent uses `curl` or a script.
- OAuth 2.0 (3LO), the Atlassian remote MCP server, and browser sign-in.
- A policy snippet to extend the default policy, as `--gh` and `--glab` have. Not needed yet.
- A site with a private-CA certificate, plain `http://`, or an IP address.
- Setting `REQUESTS_CA_BUNDLE` / `SSL_CERT_FILE` in the session. The docs say which clients need them.

## Impact

- `run.sh`: the two flags and help text, parsing and validation, the sidecar sites, the agent container's `--add-host` entries and variables, the egress proxy's host entries and port rules, the allowlist check, the statusline tags.
- `entrypoint.sh`, the image and the pins: no change.
- Tests: `tests/test_atlassian_sites.py` (new), `tests/test_auth_proxy_caddyfile.py`, `tests/bats/run.bats`, a `jira` opt-in in the smoke cells, a squid config for the harness.
- Docs: `docs/auth.md`, `docs/security.md`, `docs/usage.md`, `docs/vision-and-scope.md`, `README.md`, `assets/architecture.svg`.
