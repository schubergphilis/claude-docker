# secret-sites Specification

## Purpose

Let a session use an API key for a service that is not a built-in integration, without handing it the key. The key stays in the per-session auth-proxy sidecar, which sets it on every request to the one host the user bound it to. The agent container gets a placeholder. It is one mechanism for any service, with no flag per product.

## Requirements

### Requirement: Secret sites are opt-in

`run.sh` SHALL recognise `--secrets` as a wrapper flag. Without it, `run.sh` SHALL NOT read any `CLAUDE_DOCKER_SECRET_*` environment variable, and no such variable SHALL change the session. Under `--secrets` with no `CLAUDE_DOCKER_SECRET_*` variable set, `run.sh` SHALL print a warning and start the session without a secret site. Under `--secrets`, `CLAUDE_DOCKER_FLAGS` SHALL contain `secrets`. `CLAUDE_DOCKER_SECRET_*` variables SHALL be read from the host environment only and SHALL NOT be forwarded into any container.

#### Scenario: Variable set without the flag

- **GIVEN** the host exports `JIRA_API_TOKEN=real` and `CLAUDE_DOCKER_SECRET_JIRA='api.example.com bearer JIRA_API_TOKEN'`
- **WHEN** the user runs `claude-docker ~/repo`
- **THEN** no auth-proxy sidecar starts
- **AND** the agent container gets no `--add-host` entry for `api.example.com` and no `JIRA_API_TOKEN`

#### Scenario: An invalid variable without the flag

- **GIVEN** the host exports `CLAUDE_DOCKER_SECRET_JIRA='not valid'`
- **WHEN** the user runs `claude-docker ~/repo`
- **THEN** the session starts

#### Scenario: Flag without a variable

- **WHEN** the user runs `claude-docker --secrets ~/repo` with no `CLAUDE_DOCKER_SECRET_*` variable set
- **THEN** stderr carries a warning naming `CLAUDE_DOCKER_SECRET_<NAME>`, and the session starts

### Requirement: Secret configuration grammar

Under `--secrets`, each exported `CLAUDE_DOCKER_SECRET_<NAME>` SHALL define one secret. `NAME` SHALL match `[A-Z0-9_]+`. The value SHALL be three whitespace-separated fields, `<host>[:port] <scheme> <spec>`:

- `<host>[:port]`: a hostname, case-insensitive, with an optional port from 1 to 65535. A port of 443 SHALL be the same as no port.
- `bearer <VAR>`: the header is `Authorization` and its value `Bearer ` followed by the value of the host variable `VAR`.
- `basic <USERVAR>:<VAR>`: the header is `Authorization` and its value `Basic ` followed by the base64 encoding of `<value of USERVAR>:<value of VAR>`, on one line.
- `header=<Header-Name> <VAR>`: the header is `Header-Name`, which SHALL consist of letters, digits and `-` and start with a letter or digit, and its value the value of `VAR`.

`VAR` and `USERVAR` SHALL be shell variable names. The value SHALL hold variable names only, never a key.

#### Scenario: Bearer

- **GIVEN** `ACME_KEY=k1` and `CLAUDE_DOCKER_SECRET_ACME='API.example.com bearer ACME_KEY'`
- **WHEN** the user runs `claude-docker --secrets ~/repo`
- **THEN** the sidecar serves `api.example.com` and sets `Authorization: Bearer k1` on requests to it

#### Scenario: Basic

- **GIVEN** `JIRA_EMAIL=me@example.com`, `JIRA_API_TOKEN=k2` and `CLAUDE_DOCKER_SECRET_JIRA='api.example.com basic JIRA_EMAIL:JIRA_API_TOKEN'`
- **WHEN** the user runs `claude-docker --secrets ~/repo`
- **THEN** the sidecar sets `Authorization: Basic bWVAZXhhbXBsZS5jb206azI=` on requests to `api.example.com`

#### Scenario: Custom header on a port

- **GIVEN** `ACME_KEY=k3` and `CLAUDE_DOCKER_SECRET_ACME='api.example.com:8443 header=X-Api-Key ACME_KEY'`
- **WHEN** the user runs `claude-docker --secrets ~/repo`
- **THEN** the sidecar serves `api.example.com:8443` and sets `X-Api-Key: k3` on requests to it

### Requirement: An invalid secret configuration is fatal

Under `--secrets`, `run.sh` SHALL exit 1 before creating any container resource, with a message that names the `CLAUDE_DOCKER_SECRET_<NAME>` variable and the rule it breaks, when:

- `NAME` does not match `[A-Z0-9_]+`;
- the value is not three fields, or `VAR`, `USERVAR` or `Header-Name` does not match its grammar;
- the scheme is not `bearer`, `basic` or `header=<Header-Name>`;
- `VAR`, or under `basic` `USERVAR`, is unset or empty, or the value of `USERVAR` contains `:`;
- the host is a URL (an `http://` URL SHALL be named as such), an IP address in any spelling, `localhost`, a model provider's host, or not a hostname with an optional port;
- the hostname, whatever its port, is that of another secret, or is `github.com`, `api.github.com` or `uploads.github.com` under `--gh`, the proxied GitLab host under `--glab`, or `claude-docker-api-proxy` under `--api`;
- the port is 80, or 8080 under `--api`;
- a `USERVAR` is also the `VAR` of any secret, or is `GH_TOKEN`, `GITHUB_TOKEN`, `GITLAB_TOKEN`, `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN`, or a `VAR` is a variable another opt-in forwards into the agent container by name.

The message SHALL NOT contain the variable's value or the value of any variable it names, except that a host SHALL be printed once the whole value has passed the grammar.

#### Scenario: The key where the variable name belongs

- **GIVEN** `CLAUDE_DOCKER_SECRET_ACME='api.example.com bearer sk-live-1234'`
- **WHEN** the user runs `claude-docker --secrets ~/repo`
- **THEN** `run.sh` exits 1 naming `CLAUDE_DOCKER_SECRET_ACME`
- **AND** the output does not contain `sk-live-1234`

#### Scenario: A name that is no shell identifier

- **GIVEN** the environment holds `CLAUDE_DOCKER_SECRET_MY-KEY='api.example.com bearer K'`
- **WHEN** the user runs `claude-docker --secrets ~/repo`
- **THEN** `run.sh` exits 1 saying the name is not valid, and no container starts

#### Scenario: A token variable as the Basic user

- **GIVEN** `GH_TOKEN=t`, `K=k` and `CLAUDE_DOCKER_SECRET_ACME='api.example.com basic GH_TOKEN:K'`
- **WHEN** the user runs `claude-docker --gh --secrets ~/repo`
- **THEN** `run.sh` exits 1 naming `CLAUDE_DOCKER_SECRET_ACME` and `GH_TOKEN`, and no container starts

#### Scenario: Empty key

- **GIVEN** `ACME_KEY=` and `CLAUDE_DOCKER_SECRET_ACME='api.example.com bearer ACME_KEY'`
- **WHEN** the user runs `claude-docker --secrets ~/repo`
- **THEN** `run.sh` exits 1 saying the variable it names is unset or empty, and no container starts

#### Scenario: Plain http

- **GIVEN** `ACME_KEY=k` and `CLAUDE_DOCKER_SECRET_ACME='http://api.example.com bearer ACME_KEY'`
- **WHEN** the user runs `claude-docker --secrets ~/repo`
- **THEN** `run.sh` exits 1 with a message containing `http://`

#### Scenario: IP address

- **GIVEN** `ACME_KEY=k` and `CLAUDE_DOCKER_SECRET_ACME='10.0.0.5:8443 bearer ACME_KEY'`
- **WHEN** the user runs `claude-docker --secrets ~/repo`
- **THEN** `run.sh` exits 1 saying the host is an IP address

#### Scenario: Two secrets on one host

- **GIVEN** `A=k`, `B=k`, `CLAUDE_DOCKER_SECRET_ONE='api.example.com bearer A'` and `CLAUDE_DOCKER_SECRET_TWO='api.example.com:8443 header=X-Api-Key B'`
- **WHEN** the user runs `claude-docker --secrets ~/repo`
- **THEN** `run.sh` exits 1 naming both variables

#### Scenario: A host --glab already proxies

- **GIVEN** `GITLAB_TOKEN=t`, `GITLAB_HOST=gitlab.example.com`, `ACME_KEY=k` and `CLAUDE_DOCKER_SECRET_ACME='gitlab.example.com bearer ACME_KEY'`
- **WHEN** the user runs `claude-docker --glab --secrets ~/repo`
- **THEN** `run.sh` exits 1 naming `CLAUDE_DOCKER_SECRET_ACME` and `--glab`, and no container starts

#### Scenario: Port 8080 next to --api

- **GIVEN** `ACME_KEY=k` and `CLAUDE_DOCKER_SECRET_ACME='api.example.com:8080 bearer ACME_KEY'`
- **WHEN** the user runs `ANTHROPIC_AUTH_TOKEN=t claude-docker --api --secrets ~/repo`
- **THEN** `run.sh` exits 1 naming port 8080

#### Scenario: Port 80

- **GIVEN** `ACME_KEY=k` and `CLAUDE_DOCKER_SECRET_ACME='api.example.com:80 bearer ACME_KEY'`
- **WHEN** the user runs `claude-docker --secrets ~/repo`
- **THEN** `run.sh` exits 1 naming `CLAUDE_DOCKER_SECRET_ACME` and port 80, and no container starts

#### Scenario: A user variable that is a key elsewhere

- **GIVEN** `A=k`, `B=k`, `CLAUDE_DOCKER_SECRET_ONE='one.example.com bearer A'` and `CLAUDE_DOCKER_SECRET_TWO='two.example.com basic A:B'`
- **WHEN** the user runs `claude-docker --secrets ~/repo`
- **THEN** `run.sh` exits 1, and `A` is not forwarded anywhere

### Requirement: A secret is isolated from the agent container

Under `--secrets`, the value of a secret's `VAR`, and the header value computed from it, SHALL NOT reach the agent container: not as an environment variable, not as a mounted file, and not as an argument of any container-runtime command. `run.sh` SHALL pass the header value to the sidecar as an environment variable by name, never by value on a command line, and SHALL NOT write it to any file. The agent container SHALL receive `VAR` set to the placeholder `claude-docker-secret:<NAME>`. Under `basic`, the agent container SHALL receive `USERVAR` with its host value, forwarded by name.

#### Scenario: Placeholder in the agent container

- **GIVEN** `JIRA_EMAIL=me@example.com`, `JIRA_API_TOKEN=real-token` and `CLAUDE_DOCKER_SECRET_JIRA='api.example.com basic JIRA_EMAIL:JIRA_API_TOKEN'`
- **WHEN** the user runs `claude-docker --secrets ~/repo`
- **THEN** `printenv JIRA_API_TOKEN` in the agent container prints `claude-docker-secret:JIRA`
- **AND** `printenv JIRA_EMAIL` prints `me@example.com`

#### Scenario: Nothing on a command line or in a file

- **GIVEN** the same configuration
- **WHEN** the session starts
- **THEN** no argument of the sidecar's or the agent container's `run` command contains `real-token` or its base64 form
- **AND** no file under the session's stage directory contains either

### Requirement: Each secret host is served by its own sidecar site

For each secret, the session's auth-proxy sidecar SHALL serve one TLS site for `<host>[:port]` with a certificate from the session CA, and the agent container SHALL resolve the hostname to the sidecar through `--add-host` and trust that CA, as under `--gh`. One sidecar SHALL serve the secret sites together with the `--gh`, `--glab` and `--api` sites. On every request the site SHALL remove any `Authorization` header and any header with the configured name the client sent, set the configured header to the secret's value as a literal, and forward the request to `https://<host>[:port]`. A secret's header value SHALL be sent to its own host only. If the sidecar cannot start, `run.sh` SHALL exit 1 and SHALL NOT start the agent container. A `CLAUDE_DOCKER_ADD_HOSTS` entry for a secret host SHALL NOT be passed to the agent container; `run.sh` SHALL print a one-line warning for it.

#### Scenario: Client credentials are replaced

- **GIVEN** `ACME_KEY=k1` and `CLAUDE_DOCKER_SECRET_ACME='api.example.com bearer ACME_KEY'`
- **WHEN** a client in the agent container sends `GET https://api.example.com/v1/items` with `Authorization: Bearer claude-docker-secret:ACME`
- **THEN** `api.example.com` receives `Authorization: Bearer k1`

#### Scenario: A request without credentials

- **GIVEN** the same configuration
- **WHEN** a client sends `GET https://api.example.com/v1/items` with no `Authorization` header
- **THEN** `api.example.com` receives `Authorization: Bearer k1`

#### Scenario: A key with regular-expression characters

- **GIVEN** `ACME_KEY='sk$1-${x}\2'` and `CLAUDE_DOCKER_SECRET_ACME='api.example.com header=X-Api-Key ACME_KEY'`
- **WHEN** a client sends a request to `https://api.example.com/`
- **THEN** `api.example.com` receives `X-Api-Key: sk$1-${x}\2`, byte for byte

#### Scenario: A custom header site drops a client Authorization

- **GIVEN** `ACME_KEY=k3` and `CLAUDE_DOCKER_SECRET_ACME='api.example.com header=X-Api-Key ACME_KEY'`
- **WHEN** a client sends `X-Api-Key: guess` and `Authorization: Bearer other`
- **THEN** `api.example.com` receives `X-Api-Key: k3` and no `Authorization` header

#### Scenario: Two secrets

- **GIVEN** secrets for `one.example.com` and `two.example.com`
- **WHEN** a client sends a request to each
- **THEN** each host receives its own header value and never the other's

#### Scenario: Other hosts are untouched

- **GIVEN** a secret for `api.example.com`
- **WHEN** a client sends a request to `https://www.example.com/`
- **THEN** it resolves normally and carries no header from the sidecar

### Requirement: A secret site does not send the credential back

A secret site SHALL answer every `TRACE` and `TRACK` request, in any letter case, with 405 itself, before the configured header is set, and SHALL NOT forward it. A secret site SHALL remove every `Set-Cookie` header from the headers of the final response it passes to the client. A `Set-Cookie` in a `101` or `103` answer or in a trailer is outside this requirement.

#### Scenario: TRACE cannot read the key back

- **GIVEN** `ACME_KEY=k1`, `CLAUDE_DOCKER_SECRET_ACME='api.example.com bearer ACME_KEY'` and an `api.example.com` that answers `TRACE` with the request it got
- **WHEN** a client in the agent container sends `TRACE https://api.example.com/`
- **THEN** the answer is 405 from the sidecar and does not contain `k1`
- **AND** `api.example.com` receives no request

#### Scenario: A session cookie stays in the sidecar

- **GIVEN** the same configuration and an `api.example.com` that answers with `Set-Cookie: SESSION=abc`
- **WHEN** a client sends `GET https://api.example.com/v1/items`
- **THEN** the answer the client gets has no `Set-Cookie` header

### Requirement: Secret site requests are logged without headers

The sidecar SHALL write one access-log entry per request to a secret site, with the host, method, path and status, and SHALL leave request headers out of the entry. The sidecar SHALL leave request headers out of every other log entry about a request too, such as the warning about an answer that breaks off.

#### Scenario: Audit entry

- **GIVEN** `ACME_KEY=k1` and `CLAUDE_DOCKER_SECRET_ACME='api.example.com bearer ACME_KEY'`
- **WHEN** a client sends `GET https://api.example.com/v1/items`
- **THEN** the sidecar's log has an entry with `api.example.com`, `GET` and `/v1/items`
- **AND** the log does not contain `k1`

#### Scenario: An answer that breaks off

- **GIVEN** `ACME_KEY=k3`, `CLAUDE_DOCKER_SECRET_ACME='api.example.com header=X-Api-Key ACME_KEY'` and an `api.example.com` that closes the connection midway through an answer
- **WHEN** a client sends `GET https://api.example.com/v1/items`
- **THEN** the sidecar's log does not contain `k3`
