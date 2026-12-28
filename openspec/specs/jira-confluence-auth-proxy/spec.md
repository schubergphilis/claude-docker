# jira-confluence-auth-proxy Specification

## Purpose

Let a session work with Jira and Confluence without handing it the token. The token stays in the per-session auth-proxy sidecar, which sets it on the product's REST paths and applies a default request policy: no deletion, no `TRACE`, and none of the calls known to leave access behind. The agent container gets the site's URL, the account and a placeholder.

## Requirements

### Requirement: Jira and Confluence are opt-in, each by its own flag

`run.sh` SHALL recognise `--jira` and `--confluence` as wrapper flags. `--jira` SHALL read `JIRA_URL`, `JIRA_API_TOKEN` and `JIRA_EMAIL` from the host environment, and `--confluence` SHALL read `CONFLUENCE_URL`, `CONFLUENCE_API_TOKEN` and `CONFLUENCE_EMAIL`. Without its flag, `run.sh` SHALL NOT read a product's variables, SHALL NOT forward them into any container, and no such variable SHALL change the session. One flag SHALL NOT read the other product's variables. Under `--jira`, `CLAUDE_DOCKER_FLAGS` SHALL contain `jira`; under `--confluence`, `confluence`.

#### Scenario: Variables set without the flag

- **GIVEN** the host exports `JIRA_URL=https://acme.atlassian.net`, `JIRA_EMAIL=me@example.com` and `JIRA_API_TOKEN=real`
- **WHEN** the user runs `claude-docker ~/repo`
- **THEN** no auth-proxy sidecar starts
- **AND** the agent container gets no `--add-host` entry for `acme.atlassian.net` and no `JIRA_*` variable

#### Scenario: An invalid variable without the flag

- **GIVEN** the host exports `JIRA_URL='not valid'`
- **WHEN** the user runs `claude-docker ~/repo`
- **THEN** the session starts

#### Scenario: One flag leaves the other product alone

- **GIVEN** the host exports valid `JIRA_*` and `CONFLUENCE_*` variables
- **WHEN** the user runs `claude-docker --jira ~/repo`
- **THEN** neither the agent container nor the sidecar gets a `CONFLUENCE_*` variable

#### Scenario: Confluence does not fall back to Jira's variables

- **GIVEN** the host exports valid `JIRA_*` variables and no `CONFLUENCE_URL`
- **WHEN** the user runs `claude-docker --jira --confluence ~/repo`
- **THEN** `run.sh` exits 1 naming `CONFLUENCE_URL`

### Requirement: Site URL, token and account

Under `--jira`, `JIRA_URL` SHALL be `https://<host>[:port][/<path>]`: a hostname, case-insensitive, an optional port from 1 to 65535 where 443 is the same as no port, and an optional path whose segments consist of letters, digits, `_` and `-`. Trailing slashes SHALL be ignored. `JIRA_API_TOKEN` SHALL hold the token. When `JIRA_EMAIL` is set and not empty, the credential SHALL be `Basic ` followed by the base64 encoding of `<JIRA_EMAIL>:<JIRA_API_TOKEN>` on one line; otherwise it SHALL be `Bearer ` followed by the token. The same SHALL hold under `--confluence` for the `CONFLUENCE_*` variables.

#### Scenario: Atlassian Cloud

- **GIVEN** `JIRA_URL=https://Acme.atlassian.net/`, `JIRA_EMAIL=me@example.com` and `JIRA_API_TOKEN=tok`
- **WHEN** the user runs `claude-docker --jira ~/repo`
- **THEN** the sidecar serves `acme.atlassian.net`, forwards to `https://acme.atlassian.net`, and holds the credential `Basic ` + base64(`me@example.com:tok`)

#### Scenario: Data Center with a port and a context path

- **GIVEN** `JIRA_URL=https://jira.example.com:8443/jira`, `JIRA_API_TOKEN=pat` and no `JIRA_EMAIL`
- **WHEN** the user runs `claude-docker --jira ~/repo`
- **THEN** the sidecar serves `jira.example.com:8443` with the path prefix `/jira`, and holds the credential `Bearer pat`

#### Scenario: Port 443 is the default

- **GIVEN** `JIRA_URL=https://jira.example.com:443`
- **WHEN** the user runs `claude-docker --jira ~/repo`
- **THEN** the sidecar serves `jira.example.com`

### Requirement: Startup refuses a configuration it cannot serve

Under `--jira` or `--confluence`, `run.sh` SHALL exit 1 before any container resource is created, with a message that names the flag, the variable and the rule, when for that product:

- the URL variable is unset or empty, is not an `https://` URL, or carries a user, a query or a fragment;
- the URL's path has a character other than letters, digits, `_`, `-` and `/`, or an empty segment;
- the host is not a hostname, is an IP address in any spelling, is `localhost`, or is a model provider's host;
- the port is not a number from 1 to 65535, is 80, or is 8080 while `--api` is active;
- the host is one that `--gh`, `--glab` or `--api` proxies in this session;
- the token variable is unset or empty;
- the email variable contains `:`;
- both flags are given and the two URLs name the same host, port and path.

No message SHALL contain the token, also when the token was written into the URL variable.

#### Scenario: Plain HTTP

- **GIVEN** `JIRA_URL=http://jira.example.com` and `JIRA_API_TOKEN=tok`
- **WHEN** the user runs `claude-docker --jira ~/repo`
- **THEN** `run.sh` exits 1 with a message naming `JIRA_URL` and `http://`, and no container starts

#### Scenario: Port 80

- **GIVEN** `JIRA_URL=https://jira.example.com:80`
- **WHEN** the user runs `claude-docker --jira ~/repo`
- **THEN** `run.sh` exits 1 with a message naming `JIRA_URL` and port 80, and no container starts

#### Scenario: Token missing

- **GIVEN** `JIRA_URL=https://jira.example.com` and no `JIRA_API_TOKEN`
- **WHEN** the user runs `claude-docker --jira ~/repo`
- **THEN** `run.sh` exits 1 naming `JIRA_API_TOKEN`, and no container starts

#### Scenario: Token pasted into the URL

- **GIVEN** `JIRA_URL=https://me:tok-live-1234@jira.example.com`
- **WHEN** the user runs `claude-docker --jira ~/repo`
- **THEN** `run.sh` exits 1 naming `JIRA_URL`
- **AND** neither stdout nor stderr contains `tok-live-1234`

#### Scenario: Host that --glab proxies

- **GIVEN** `GITLAB_TOKEN=t`, `GITLAB_HOST=gitlab.example.com` and `JIRA_URL=https://gitlab.example.com/jira`
- **WHEN** the user runs `claude-docker --glab --jira ~/repo`
- **THEN** `run.sh` exits 1 naming `JIRA_URL` and `--glab`, and no container starts

#### Scenario: Both products on one site and path

- **GIVEN** `JIRA_URL=https://acme.atlassian.net` and `CONFLUENCE_URL=https://acme.atlassian.net/`
- **WHEN** the user runs `claude-docker --jira --confluence ~/repo`
- **THEN** `run.sh` exits 1 naming `CONFLUENCE_URL` and `JIRA_URL`, and no container starts

### Requirement: The token never reaches the agent container

The real token, and a Basic value built from it, SHALL NOT appear in the agent container's environment, on any container runtime command line, or in any file staged for a container. `run.sh` SHALL pass the credential to the sidecar as an environment variable by bare name. In the agent container the token variable SHALL hold the placeholder `claude-docker-proxy`, and the URL variable and a set email variable SHALL be forwarded as the host set them. The site's host SHALL resolve to the sidecar in the agent container, with one `--add-host` entry per distinct host, and the session CA SHALL be mounted as under `--gh`.

#### Scenario: Placeholder in the session

- **GIVEN** `--jira` with `JIRA_URL=https://acme.atlassian.net`, `JIRA_EMAIL=me@example.com` and `JIRA_API_TOKEN=tok-real`
- **WHEN** the session starts
- **THEN** the agent container's `JIRA_API_TOKEN` is `claude-docker-proxy`, and its `JIRA_URL` and `JIRA_EMAIL` are the host's
- **AND** `tok-real` appears in no `docker run` argument and in no staged file

#### Scenario: Both products on Atlassian Cloud

- **GIVEN** `--jira --confluence` with `JIRA_URL=https://acme.atlassian.net` and `CONFLUENCE_URL=https://acme.atlassian.net/wiki`
- **WHEN** the session starts
- **THEN** the agent container gets exactly one `--add-host` entry for `acme.atlassian.net`

### Requirement: The sidecar sets the token on the product's own paths only

The sidecar SHALL serve each site with a certificate from the session CA and forward to `https://<host>[:port]`. It SHALL remove the `Authorization` and `Cookie` headers the client sent from every request. It SHALL then set `Authorization` to the product's credential on requests whose path, under the URL's path prefix, starts with `/rest/` or `/secure/attachment/` for Jira, and with `/rest/`, `/api/v2/` or `/download/` for Confluence. Every other request SHALL be forwarded without a credential. The credential SHALL be set as a literal value, so no character in the token is interpreted. When both products name the same host and port, one site SHALL serve both, each with its own credential on its own paths.

#### Scenario: A Jira REST call

- **GIVEN** a `--jira` session for `https://acme.atlassian.net`
- **WHEN** a client sends `GET https://acme.atlassian.net/rest/api/3/issue/X-1` with `Authorization: Basic <email:claude-docker-proxy>`
- **THEN** the request reaches Jira with `Authorization` set to the real credential

#### Scenario: A request without a credential

- **GIVEN** the same session
- **WHEN** a client sends `GET /rest/api/3/myself` with no `Authorization` header
- **THEN** the request reaches Jira with the real credential

#### Scenario: --jira alone does not open Confluence on the same site

- **GIVEN** a `--jira` session for `https://acme.atlassian.net`
- **WHEN** a client sends `GET https://acme.atlassian.net/wiki/rest/api/content/1` with any `Authorization` header
- **THEN** the request is forwarded without an `Authorization` header

#### Scenario: Both products on one site

- **GIVEN** `--jira --confluence` for `https://acme.atlassian.net` and `https://acme.atlassian.net/wiki`, with different tokens
- **WHEN** a client sends `GET /rest/api/3/issue/X-1` and `GET /wiki/api/v2/pages/1`
- **THEN** the first carries the Jira credential and the second the Confluence credential

#### Scenario: A context path

- **GIVEN** a `--jira` session for `https://example.com/jira`
- **WHEN** a client sends `GET /jira/rest/api/2/myself` and `GET /rest/api/2/myself`
- **THEN** only the first carries the credential

#### Scenario: A token with special characters

- **GIVEN** a token that contains `$1`, `${x}`, a backslash and `{env.HOME}`
- **WHEN** a request is forwarded
- **THEN** the upstream receives the token byte for byte

### Requirement: Default request policy

On a Jira or Confluence site the sidecar SHALL answer the following requests itself, without forwarding them, with a body that names claude-docker and the reason:

- `TRACE`, on any path: 405.
- `DELETE`, on any path: 403.
- A request with a `_method` query parameter: 403.
- A `POST`, `PUT` or `PATCH` whose path contains `;`: 403.
- A `POST`, `PUT` or `PATCH` to a path known to grant access or a data feed that outlives the session: 403. For Jira, under `/rest/`: `pat`, `webhooks`, `applinks`, `applinks-oauth`, `oauth`, `oauth2`, `scim`, `usermanagement`, `auth`; under `/rest/api/<version>/`: `webhook`, `user`, `group`, `groups`, `role`, `permissionscheme`, `issuesecurityschemes`, `configuration`, `settings`, `application-properties`, `project/<key>/role`, `project/<key>/permissionscheme`, `project/<key>/issuesecuritylevelscheme`, `filter/<id>/permission`, `filter/<id>/owner`; under `/rest/servicedeskapi/`: `customer`, `organization/<id>/user`, `servicedesk/<id>/customer`, `servicedesk/<id>/organization`. For Confluence, under `/rest/`: the same first list; under `/rest/api/`: `user`, `group`, `admin`, `webhooks`, `space/<key>/permission`, `space/<key>/permissions`, `content/<id>/restriction`; under `/api/v2/`: `admin-key`, `space-roles`, `spaces/<id>/permissions`, `spaces/<id>/role-assignments`. Each entry SHALL match the path itself and every path below it.

The path match SHALL be on the percent-decoded path with repeated slashes and dot segments resolved, without regard to case. The sidecar SHALL remove the `X-HTTP-Method-Override`, `X-HTTP-Method` and `X-Method-Override` request headers. Reads (`GET`, `HEAD`) SHALL NOT be refused by path. The policy is best effort: it covers known routes only.

#### Scenario: TRACE cannot read the credential back

- **GIVEN** a `--jira` session
- **WHEN** a client sends `TRACE /rest/api/3/myself`
- **THEN** the sidecar answers 405 and the upstream receives no request

#### Scenario: Deleting an issue

- **WHEN** a client sends `DELETE /rest/api/3/issue/X-1` to the Jira site
- **THEN** the sidecar answers 403 and the upstream receives no request

#### Scenario: Purging a page

- **WHEN** a client sends `DELETE /api/v2/pages/1?purge=true` under the Confluence URL
- **THEN** the sidecar answers 403

#### Scenario: A POST dressed as a DELETE

- **WHEN** a client sends `POST /rest/api/3/issue/X-1?_method=DELETE`
- **THEN** the sidecar answers 403
- **AND** a `POST /rest/api/3/issue/X-1/comment` with `X-HTTP-Method-Override: DELETE` reaches the upstream as a `POST` without that header

#### Scenario: Creating a personal access token

- **WHEN** a client sends `POST /rest/pat/latest/tokens` to a Jira or Confluence site
- **THEN** the sidecar answers 403

#### Scenario: Adding a user to a group

- **WHEN** a client sends `POST /rest/api/3/group/user?groupId=1` to the Jira site
- **THEN** the sidecar answers 403

#### Scenario: Changing space permissions

- **WHEN** a client sends `POST /rest/api/space/X/permission` under the Confluence URL
- **THEN** the sidecar answers 403

#### Scenario: Other spellings of a blocked path

- **WHEN** a client sends a `POST` to `/rest/api/3/%75ser`, `/REST/API/3/USER`, `/rest//api/3/user/`, `/rest/api/3/./user` or `/rest/api;x=1/3/user` on the Jira site
- **THEN** the sidecar answers 403 to each

#### Scenario: Ordinary work passes

- **WHEN** a client creates an issue (`POST /rest/api/3/issue`), edits it (`PUT /rest/api/3/issue/X-1`), comments, transitions it, searches, creates a page (`POST /api/v2/pages`) and updates it (`PUT /api/v2/pages/1`)
- **THEN** each request reaches the upstream with the credential

#### Scenario: Reading a blocked resource

- **WHEN** a client sends `GET /rest/api/3/user?accountId=1` to the Jira site
- **THEN** the request reaches the upstream with the credential

### Requirement: No session cookie reaches the agent

On a Jira or Confluence site the sidecar SHALL remove every `Set-Cookie` header from the answer before it reaches the client.

#### Scenario: A Data Center server opens a session

- **GIVEN** an upstream that answers an authenticated call with `Set-Cookie: JSESSIONID=...`
- **WHEN** a client sends `GET /rest/api/2/myself` through the sidecar
- **THEN** the answer the client receives has no `Set-Cookie` header

### Requirement: Audit log without request headers

The sidecar SHALL log every request to a Jira or Confluence site, refused ones included, with host, method, URI and status, and SHALL leave request headers out of the entry.

#### Scenario: Forwarded and refused requests are logged

- **WHEN** a client sends `GET /rest/api/3/myself` with an `Authorization` header and then `DELETE /rest/api/3/issue/X-1`
- **THEN** the sidecar's log has an entry with status 200 for the first and 403 for the second
- **AND** the log contains neither the real credential nor the header the client sent
