# Spec Delta

## MODIFIED Requirements

### Requirement: Composes with the --gh auth-proxy sidecar

When `--egress-lock` is passed and the auth-proxy sidecar is active (for `--gh`, `--glab`, `--api`, `--jira` or `--confluence`), the sidecar SHALL additionally be attached to the session's internal network, and the agent container SHALL NOT be attached to the sidecar's own network. The agent container's `--add-host` entries for the names the sidecar serves (`github.com`, `api.github.com` and `uploads.github.com` under `--gh`, the proxied GitLab host under `--glab`, `claude-docker-api-proxy` under `--api`, the Jira host under `--jira`, the Confluence host under `--confluence`) SHALL point at the sidecar's address on that network. The egress proxy SHALL resolve the same names to that address, and SHALL allow the sidecar's own ports for those names only: 8080 for `claude-docker-api-proxy`, the proxied GitLab host's port when it has one, and the Jira and the Confluence host's port when it has one. Proxied traffic thus reaches the sidecar and still carries the injected credential. `CLAUDE_DOCKER_ADD_HOSTS` entries SHALL be given to the egress proxy too, except those for names the sidecar serves.

#### Scenario: GitHub API through both sidecars

- **GIVEN** `--gh --api --egress-lock` with a host token
- **WHEN** `curl --cacert <session CA> https://api.github.com/user` runs in the agent container without an `Authorization` header
- **THEN** TLS verifies against the sidecar's session CA
- **AND** GitHub answers for the host token, not for an anonymous request, which proves the sidecar injected the credential and forwarded the request upstream

#### Scenario: Model traffic through both sidecars

- **GIVEN** `--api --egress-lock`
- **WHEN** Claude Code sends a model request to `http://claude-docker-api-proxy:8080`
- **THEN** the egress proxy forwards it to the auth-proxy sidecar on the internal network and logs it
- **AND** the sidecar forwards it to the host's `ANTHROPIC_BASE_URL` with the real credential

#### Scenario: A Jira host through both sidecars

- **GIVEN** `--api --jira --egress-lock` with `JIRA_URL=https://jira.example.com:8443` and `JIRA_API_TOKEN` set
- **WHEN** a client in the agent container requests `https://jira.example.com:8443/rest/api/2/myself` through the egress proxy
- **THEN** the egress proxy connects to the auth-proxy sidecar on the internal network and logs the request
- **AND** the sidecar forwards it upstream with the Jira token

### Requirement: --gh and --glab need their sidecar's hosts in the file

Under `--egress-allowlist`, when the auth-proxy sidecar runs for `--gh` or `--glab` (a token was found) or for `--jira` or `--confluence`, `run.sh` SHALL exit 1 before creating any container resource, naming the missing hosts, if any of `github.com`, `api.github.com` and `uploads.github.com`, the proxied GitLab host, the Jira host or the Confluence host, is not covered by an entry. An exact entry or a covering `.suffix`, with or without a port, SHALL count.

#### Scenario: GitLab host missing

- **GIVEN** `GITLAB_TOKEN=t`, `GITLAB_HOST=gitlab.corp.example` and an empty `$HOME/team.allow`
- **WHEN** the user runs `ANTHROPIC_BASE_URL=https://gw.example.eu ANTHROPIC_AUTH_TOKEN=t claude-docker --api --glab --egress-lock --egress-allowlist=$HOME/team.allow ~/repo`
- **THEN** `run.sh` exits 1 naming `gitlab.corp.example`, and no container starts

#### Scenario: Entries that don't cover GitHub

- **GIVEN** `GH_TOKEN=t` and `$HOME/team.allow` listing `.github.io`, `notgithub.com` and `uploads.github.com`
- **WHEN** the user runs `ANTHROPIC_BASE_URL=https://gw.example.eu ANTHROPIC_AUTH_TOKEN=t claude-docker --api --gh --egress-lock --egress-allowlist=$HOME/team.allow ~/repo`
- **THEN** `run.sh` exits 1 naming `github.com` and `api.github.com` only

#### Scenario: One GitHub host missing

- **GIVEN** `GH_TOKEN=t` and `$HOME/team.allow` listing `github.com` and `api.github.com`
- **WHEN** the user runs `ANTHROPIC_BASE_URL=https://gw.example.eu ANTHROPIC_AUTH_TOKEN=t claude-docker --api --gh --egress-lock --egress-allowlist=$HOME/team.allow ~/repo`
- **THEN** `run.sh` exits 1 naming `uploads.github.com` only

#### Scenario: GitHub covered by a suffix

- **GIVEN** `GH_TOKEN` holds a valid token and `$HOME/team.allow` lists `.github.com`
- **WHEN** an `--api --gh --egress-lock --egress-allowlist=$HOME/team.allow` session clones a repository over HTTPS
- **THEN** the clone succeeds through the sidecar

#### Scenario: GitLab host on its own port

- **GIVEN** `GITLAB_TOKEN=t`, `GITLAB_HOST=gitlab.corp.example:8443` and `$HOME/team.allow` listing `.corp.example`
- **WHEN** a `--api --glab --egress-lock --egress-allowlist=$HOME/team.allow` session requests `https://gitlab.corp.example:8443/`
- **THEN** it is allowed, and `https://gitlab.corp.example:9443/` is refused

#### Scenario: Jira host missing

- **GIVEN** `JIRA_URL=https://acme.atlassian.net`, `JIRA_API_TOKEN=t` and an empty `$HOME/team.allow`
- **WHEN** the user runs `ANTHROPIC_BASE_URL=https://gw.example.eu ANTHROPIC_AUTH_TOKEN=t claude-docker --api --jira --egress-lock --egress-allowlist=$HOME/team.allow ~/repo`
- **THEN** `run.sh` exits 1 naming `acme.atlassian.net`, and no container starts

### Requirement: Allowlist ports

Under `--egress-allowlist`, every name on the effective allowlist SHALL be reachable on 80 and 443, with `CONNECT` only to 443, plus: the endpoint host on the endpoint's port, `claude-docker-api-proxy` on 8080, the `--glab` host on its own port, the Jira and the Confluence host on their own port, and, for an entry written with `:port`, that port for the names the entry covers. No other port SHALL be reachable.

#### Scenario: Listed host on its own port

- **GIVEN** `$HOME/team.allow` lists `git.corp.example:8443`
- **WHEN** the session requests `https://git.corp.example:8443/`, `https://git.corp.example/`, `https://git.corp.example:9443/` and `https://example.com:8443/`
- **THEN** the first two are allowed and the last two are refused

#### Scenario: Suffix with a port

- **GIVEN** `$HOME/team.allow` lists `.corp.example:8443`
- **WHEN** the session requests `https://git.corp.example:8443/` and `https://git.corp.example:9443/`
- **THEN** the first is allowed and the second is refused

#### Scenario: Confluence host on its own port

- **GIVEN** `CONFLUENCE_URL=https://wiki.corp.example:8443`, `CONFLUENCE_API_TOKEN=t` and `$HOME/team.allow` listing `.corp.example`
- **WHEN** a `--api --confluence --egress-lock --egress-allowlist=$HOME/team.allow` session requests `https://wiki.corp.example:8443/` and `https://wiki.corp.example:9443/`
- **THEN** the first is allowed and the second is refused
