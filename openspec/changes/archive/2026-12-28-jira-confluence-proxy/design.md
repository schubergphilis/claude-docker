# Design

## Context

See proposal.md for the motivation. Relevant current state:

- `start_auth_sidecar` in `run.sh` runs one Caddy sidecar per session. `--gh`, `--glab` and `--api` each stage a site file under `sites/`, which the root Caddyfile imports. Credentials reach Caddy as environment variables passed by bare name (`-e NAME`), so they are never on a command line or in a staged file.
- The staged files are constants: quoted heredocs, pinned by `tests/test_auth_proxy_caddyfile.py`. Per-run values are `{$VAR}` (config load) or `{env.VAR}` (per request).
- The `--glab` site is the closest model: one host known only at launch, `tls internal`, `request_header` to drop and set credentials inside a `route`, a default policy, request headers left out of the access log, and `--add-host` in the agent container.

## Goals / Non-Goals

**Goals:**

- The token is usable in the session and absent from the agent container.
- The session can do everyday work (read, create, edit, comment) and cannot delete, read the credential back, or leave access behind through a known route.
- A configuration mistake stops the session before any container resource exists.

**Non-Goals:** see proposal.md.

## Decisions

### D1. Two flags, three variables each

`JIRA_URL`, `JIRA_API_TOKEN`, `JIRA_EMAIL`, and the same with `CONFLUENCE_`. The names follow what Atlassian's own examples and common tools use, so a script written from the documentation runs unchanged in the session. They are read from the host environment only, which works with `op run` and can't lie inside a workspace.

The email decides the scheme: set means Basic (Cloud API token), unset means Bearer (Data Center personal access token). A separate scheme variable was the alternative; the two deployments map onto the two schemes, so it would only add a way to get it wrong.

`--confluence` does not fall back to the Jira variables, although on Cloud the token is the same. A flag that silently reads another flag's credential is harder to reason about than two exports.

### D2. The credential goes on the product's paths, not on the host

On Cloud one token opens Jira and Confluence on one host. If the site set the credential on every request, `--jira` would open Confluence too. So the credential is set under the URL's path prefix on `/rest/` and `/secure/attachment/` (Jira) and on `/rest/`, `/api/v2/` and `/download/` (Confluence). Every other path is forwarded without one.

The path prefix comes from the URL (`/wiki` on Cloud, a context path on Data Center, `/ex/jira/<cloud-id>` for a scoped token on `api.atlassian.com`). It is limited to letters, digits, `_` and `-` per segment, so it is literal inside a Caddy path matcher and a regular expression.

### D3. One site per host and port

Caddy takes a site address once. When both products name the same host and port, the Jira site imports the Confluence routes (`jira-shared.caddy` holds the import line, or is empty) and no Confluence site is staged. The Confluence routes are a file of their own for that reason. All staged text stays constant; `run.sh` chooses only which constant files to write.

### D4. A fixed default policy

- **`DELETE` is refused as a whole.** Jira deletes an issue for good, and a method match needs no path list to keep up. The cost: the session can't remove a comment or an attachment either. A person can.
- **`TRACE` is refused** before any credential is set: an upstream that answers it echoes the request (review finding 2 on #330).
- **Writes that leave access behind are refused by path**, as under `--gh` and `--glab`. The list is in the spec.
- **Method overrides.** The override headers are dropped and a `_method` query parameter is refused, in case a server version honours them. Unverified against a live server; harmless when it does not.
- **`;` in the path of a write is refused.** Tomcat, which Data Center runs on, drops a `;parameter` from a path segment before routing, so `/rest/api;x/2/user` would pass a path match and still reach the user endpoint.

The match is Caddy's `path_regexp`, on the decoded and cleaned path, case-insensitive. A broader match than the server's routing refuses more, never less.

No policy snippet (`CLAUDE_DOCKER_JIRA_POLICY`) in this change: nobody asked for one, and it would add a host file that `--egress-allowlist` has to validate.

The list was written from Atlassian's REST documentation. It has not been run against a live Jira or Confluence. The docs and the threat model say so.

### D5. `Set-Cookie` is dropped

A Data Center server answers an authenticated call with a session cookie. That cookie works from anywhere until it times out, outside the sidecar and its policy. The sites drop `Set-Cookie` from every answer, and `Cookie` from every request.

### D6. Whole-header replacement

`request_header Authorization "{env.JIRA_PROXY_AUTH}"` sets a literal. No pattern is involved, so no character in the token needs escaping. Kept from the earlier draft.

## Risks / Trade-offs

- **The policy is best effort.** An unknown route, a new API version or a server quirk can get past it. The token's own permissions are the real limit, and the docs say so.
- **Reads are not filtered.** The session can read whatever the token can.
- **Not run against a live site yet.** The sidecar behaviour is tested with a real Caddy and a mock upstream, and a smoke cell sends a request through the sidecar in a real container. A session against a real Jira and Confluence is a manual step in the PR.
