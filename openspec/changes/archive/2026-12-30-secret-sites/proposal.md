# Secret sites: API keys for hosts the user names

## Why

A session sometimes needs an API key for a service that is not one of the built-in providers (`--gh`, `--glab`, `--api`): a script in the container that reads tickets from an issue tracker with a scoped API token, for example. Today the only way to get such a key into a session is to put the plaintext in the container, where the agent can read it and take it out of the session. Issue #290 describes two routes to avoid that. This change is route 1, static keys: the key stays in the auth-proxy sidecar and the agent container sees a placeholder, as under `--glab`.

It follows two principles of `docs/vision-and-scope.md`: keep credentials out of the agent, and connect through standards, not a flag per product. A service outside the built-in categories gets no flag of its own, so keeping its credential out of the agent is built once, for any service. An earlier version of this change added `--jira` and `--confluence` instead; those flags are dropped.

## What Changes

- **New opt-in flag `--secrets`.** Credentials are off by default, so without the flag every `CLAUDE_DOCKER_SECRET_*` variable is ignored.
- **Host-side config, one environment variable per secret:** `CLAUDE_DOCKER_SECRET_<NAME>='<host>[:port] <scheme> <spec>'`, with `NAME` in `[A-Z0-9_]`. It is never read from a workspace. Environment variables work with `op run`, which answers open question 1 of #290. Schemes:
  - `bearer <VAR>`: `Authorization: Bearer $VAR`
  - `basic <USERVAR>:<VAR>`: `Authorization: Basic base64($USERVAR:$VAR)`
  - `header=<Header-Name> <VAR>`: `<Header-Name>: $VAR`
- **One TLS site per secret host in the session's sidecar** (`tls internal`, the session CA `--gh` and `--glab` use). The site removes the `Authorization` header and the configured header the client sent, sets the real header on every request, and forwards to `https://<host>`. The host resolves to the sidecar in the agent container through `--add-host`.
- **The whole header is replaced, per host.** #290 proposed substituting a placeholder inside credential headers. Replacing the header instead makes Basic auth work, and a `$` in the key is safe because no regular expression is involved.
- **In the agent container** `VAR` is the placeholder `claude-docker-secret:<NAME>`. A basic `USERVAR` is not a secret (an email address, say) and is forwarded by name.
- **The site does not send the credential back.** `TRACE` gets 405 before the header is set, as does `TRACK`, in any letter case, and `Set-Cookie` is dropped from the headers of the final response. A `Set-Cookie` in a `101` or `103` answer or in a trailer still gets through.
- **Fail-closed startup.** A bad name or syntax, an unknown scheme, an unset or empty variable, an `http://` URL or an IP address as host, a host another proxied service or secret already has, port 80, and port 8080 next to `--api` each stop the session with a message that names the variable, never its value.
- **`--egress-lock` and `--egress-allowlist`** treat a secret host like the `--glab` host: the egress proxy resolves it to the sidecar and opens its port, and under the allowlist the host must be covered by an entry.
- **Statusline tag** `secrets` in `CLAUDE_DOCKER_FLAGS`.

## Capabilities

### New Capabilities

- `secret-sites`: the `--secrets` opt-in, the `CLAUDE_DOCKER_SECRET_<NAME>` grammar and its startup refusals, key isolation from the agent container, the per-host sidecar site and its header replacement, the refusal of `TRACE` and the dropped `Set-Cookie`, and audit logging.

### Modified Capabilities

- `api-egress-policy`:
  - "Composes with the --gh auth-proxy sidecar": the secret hosts join the names the sidecar serves, and a secret host's own port is opened for that host.
  - "Allowlist ports": a secret host is reachable on its own port.
  - "--gh and --glab need their sidecar's hosts in the file": the same holds for every secret host.
- `cli-help`:
  - "Help output enumerates every wrapper flag": `--secrets` and `CLAUDE_DOCKER_SECRET_<NAME>` join the list.

## Non-goals

- Route 2 of #290 (token sources: a host command that mints a short-lived token). It stays in #290.
- Placeholder substitution inside a header, a key in the query string or the request body, and request signing (SigV4, HMAC). The key must travel in one request header.
- A request policy per secret host, or per product. The sidecar forwards every method but `TRACE` and `TRACK`, and every path; the key's own scope is the limit.
- A cookie-based API. `Set-Cookie` is dropped, so an API that needs the cookie it sets does not work through a secret site.
- Upstreams over plain `http://`, by IP address, or with a private-CA certificate.
- Setting `REQUESTS_CA_BUNDLE` / `SSL_CERT_FILE` in the session. The docs say which clients need them.

## Impact

- `run.sh`: the `--secrets` flag and help text, parsing and validation of `CLAUDE_DOCKER_SECRET_*`, a site per secret in the sidecar, the agent container's `--add-host` entries and placeholders, the egress proxy's host entries and port rules, the allowlist check, and the statusline tag.
- `entrypoint.sh`, the image and the pins: no change. The session CA is already installed through the `claude-docker-*.crt` glob.
- Tests: `tests/test_secret_sites.py` (new), `tests/test_auth_proxy_caddyfile.py`, `tests/bats/run.bats`, a `secrets` opt-in in the smoke cells (`tests/smoke/`, `.github/workflows/ci.yml`), and two cases for the squid harness (`tests/egress-proxy/`).
- Docs: `docs/auth.md` (table row and a section with a Jira Cloud example), `docs/security.md`, `docs/usage.md`, `docs/maintenance.md`, `CONTRIBUTING.md`. `docs/vision-and-scope.md` is unchanged: its principles already cover this route.
