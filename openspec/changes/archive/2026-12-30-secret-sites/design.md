# Design

## Context

See proposal.md for the motivation. Relevant current state:

- `start_auth_sidecar` in `run.sh` runs one Caddy sidecar per session. `--gh`, `--glab` and `--api` each stage a site file under `sites/`, which the root Caddyfile imports. Credentials reach Caddy as environment variables passed by bare name (`-e NAME`), so they are never on a command line or in a staged file.
- The staged files are constants: quoted heredocs, pinned by `tests/test_auth_proxy_caddyfile.py`. Per-run values are `{$VAR}` (config load) or `{env.VAR}` (per request).
- The `--glab` site is the closest model: one host, known only at launch, `tls internal`, `request_header` to drop and set credentials, request headers left out of the access log, and `--add-host` in the agent container.
- Under `--egress-lock` the egress proxy gets the same `--add-host` entries and a port rule for a `--glab` host with a port. Under `--egress-allowlist` the `--glab` host must be covered by an entry (`check_allowlist_session`).

## Goals / Non-Goals

**Goals:**

- A key for a host the user names is usable in the session and absent from the agent container: its environment, the runtime's command line and every mounted file.
- A secret's header goes to its own host only.
- A configuration mistake stops the session before any container resource exists.

**Non-Goals:** see proposal.md.

## Decisions

### D1. Environment variables, read only under `--secrets`

`CLAUDE_DOCKER_SECRET_<NAME>='<host>[:port] <scheme> <spec>'`, one per secret, found by scanning the exported variables as `--registry` does for `UV_INDEX_*`. A host config file was the alternative (#290, open question 1). Environment variables need no new file format or path rule, can't lie inside a workspace, and combine with `op run --env-file`. The cost is that the binding sits next to the launch command instead of in one reviewed file.

The spec holds variable names, never values, so it is safe in a shell profile or an env file.

### D2. Replace the whole header instead of substituting a placeholder

#290 sketched `header_up <field> <placeholder> {env.KEY}`: the agent writes the request with a placeholder and the sidecar substitutes the key inside credential headers. That substitution is a regular expression, so a `$` in the key must be escaped, and it can't build Basic auth, where the key is inside a base64 value.

This change gives each secret one header and one scheme, set by the user: the site drops the client's `Authorization` and the configured header, then sets the configured header to a value computed on the host (`Bearer <key>`, `Basic <base64>`, or the bare key). `request_header` sets a literal value with no pattern, so any byte in the key is safe. The cost: the user has to know the header shape, and the header is added to every request to that host, with or without a placeholder in it.

Both headers are dropped on every site, also under `header=`: a client `Authorization` on a `header=` site is at best the placeholder.

### D3. One site file per secret, from one constant template

The site text is a quoted heredoc, like the other sites, with `@NAME@` where the secret's name goes; `sed` fills it in. The name has passed `^[A-Z0-9_]+$`, so it can't carry Caddyfile syntax. Everything else reaches Caddy as environment variables named after the secret: `SECRET_PROXY_<NAME>_SITE`, `_UPSTREAM` and `_HEADER` at config load, `SECRET_PROXY_<NAME>_VALUE` per request. The header name is restricted to letters, digits and `-`.

A Caddy snippet with arguments was the alternative. It would need `{env.…}` passed through import arguments, which is harder to read and to pin in a test than a template with one substituted token.

### D4. Hosts

The host is a hostname with an optional port, lowercased. Refused: a URL (with its own message for `http://`), an IP address in any spelling (the allowlist's check), `localhost`, and the model providers' hosts, which would capture Claude Code's own login. A port of 443 is dropped.

Two secrets on one hostname are refused even with different ports: `--add-host` redirects the hostname as a whole, and one key per host is the rule that keeps "which key went where" easy to answer. A secret host that `--gh` (its three hosts), `--glab` (the proxied host) or `--api` (`claude-docker-api-proxy`) serves is refused too. The `--glab` host is known only after token discovery, so that check runs then, still before any container resource exists.

### D5. What the agent container gets

`VAR=claude-docker-secret:<NAME>`, so a script that checks the variable is set keeps working. A basic `USERVAR` is forwarded by name. Two leaks follow from that and are refused: a `USERVAR` that is also some secret's `VAR`, and a `VAR` that another opt-in forwards by name (`NPM_TOKEN` under `--registry`).

### D6. Error messages name the variable, not its content

A user who writes the key itself where the variable's name belongs would otherwise see it echoed. Messages say which `CLAUDE_DOCKER_SECRET_<NAME>` is wrong and which rule it broke. A host is printed only once the whole spec has passed the grammar.

### D7. Egress lock and allowlist

Same treatment as the `--glab` host: an `--add-host` entry on the egress proxy, an `http_access allow` for a secret host's own port, and, under `--egress-allowlist`, a startup error unless an entry covers the host. The sidecar forwards to its upstream without the egress proxy, so a host off the list would be a hole in it.

## Risks / Trade-offs

- **Live capability.** A compromised session can use the key through the sidecar while it runs, on every method and path. There is no default policy as for `--gh` and `--glab`: the sidecar knows nothing about the API. The key's scope is the limit, and the docs say so.
- **A server that sends the credential back.** Two ways exist on any HTTP server, whatever the API, so the site acts on both: `TRACE` gets 405 before the header is set, as does `TRACK`, in any letter case, and `Set-Cookie` is dropped from the headers of the final response, since a session cookie from an authenticated call works without the proxy. A `Set-Cookie` in a `101` or `103` answer or in a trailer still gets through. The cost is that an API that needs its own cookie does not work. An endpoint of the API itself that echoes request headers still hands the key back. The user picks the host; the docs name the risk.
- **Caddy's own log entries.** The reverse proxy logs the outgoing request, real header set, when an answer breaks off midway. It redacts `Authorization` but not a custom header. So the sidecar's global log drops request headers, as the access logs do. That holds for the `--gh`, `--glab` and `--api` sites too, and closes the same leak for the `--api` `x-api-key`.
- **Port 80.** Caddy reads `:80` as plain HTTP and rejects the `https` upstream built from it, after the network and the sidecar exist. So port 80 is refused at startup, with the variable named.
- **Clients with their own CA bundle** (Python `requests` / `httpx`) fail TLS until `REQUESTS_CA_BUNDLE` or `SSL_CERT_FILE` points at the system bundle. Documented, not set: changing those for the whole session can break clients that work today.
- **A key in a request body or query string** is out of reach; such services stay on plain environment forwarding outside this feature.
