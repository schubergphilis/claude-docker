# Spec Delta

## MODIFIED Requirements

### Requirement: Help output enumerates every wrapper flag

The help output SHALL include a one-line description for each of the following, grouped so wrapper flags are visually distinct from the `--` passthrough contract:

- Wrapper flags: `--yolo`, `--ephemeral`, `--ro`, `--ro=PATH`, `--aws`, `--gh`, `--glab`, `--api`, `--jira`, `--confluence`, `--egress-lock`, `--egress-allowlist`, `--az`, `--iterm`, `--tmux`, `--host-paths`, `--claude-dir`, `-h`/`--help`. The `--jira` description SHALL name `JIRA_URL`, `JIRA_API_TOKEN` and `JIRA_EMAIL` and state that deletion is blocked. The `--egress-lock` description SHALL state that it requires `--api` or `--api-direct` and `ANTHROPIC_BASE_URL`, locks model traffic to that endpoint and logs every connection its proxy carries. The `--egress-allowlist` description SHALL state that it requires `--egress-lock`, takes `=FILE` or `CLAUDE_DOCKER_EGRESS_ALLOWLIST`, and refuses every host except the model endpoint and the hosts in the file. The `--host-paths` description SHALL state that the host paths are sent to the model.
- The `--` separator and its passthrough semantics for `claude` flags.
- Positional workspace arguments and the default-to-`$PWD` behaviour.
- The `CLAUDE_DOCKER_TMUX` environment variable and its accepted values (`1`, `cc`).
- The `CLAUDE_DOCKER_CONFIG_DIR` environment variable and its relationship to `--claude-dir`.
- The `CLAUDE_DOCKER_HOST_PATHS` environment variable and its relationship to `--host-paths`.
- The `CLAUDE_DOCKER_API_CA` environment variable and its relationship to `--api`.
- The `CLAUDE_DOCKER_AZ_CA` environment variable and its relationship to `--az`.
- The `CLAUDE_DOCKER_ADD_HOSTS` environment variable and its `host:ip` format.
- The `JIRA_URL`, `JIRA_API_TOKEN` and `JIRA_EMAIL` environment variables and their relationship to `--jira`, and `CONFLUENCE_URL`, `CONFLUENCE_API_TOKEN` and `CONFLUENCE_EMAIL` and theirs to `--confluence`.
- The `CLAUDE_DOCKER_EGRESS_ALLOWLIST` environment variable and its relationship to `--egress-allowlist`.
- The `XDG_STATE_HOME` environment variable as the location of the saved `--egress-lock` logs.
- A brief note that `settings.docker.json` is mounted as `settings.json` in the container.

#### Scenario: All wrapper flags documented

- **WHEN** user runs `claude-docker --help`
- **THEN** the output contains each of `--yolo`, `--ephemeral`, `--ro`, `--ro=PATH`, `--aws`, `--gh`, `--glab`, `--api`, `--jira`, `--confluence`, `--egress-lock`, `--egress-allowlist`, `--az`, `--iterm`, `--tmux`, `--host-paths`, `--claude-dir`, `-h`, `--help`, `--`, `JIRA_URL`, `JIRA_API_TOKEN`, `JIRA_EMAIL`, `CONFLUENCE_URL`, `CONFLUENCE_API_TOKEN`, `CONFLUENCE_EMAIL`, `CLAUDE_DOCKER_TMUX`, `CLAUDE_DOCKER_CONFIG_DIR`, `CLAUDE_DOCKER_HOST_PATHS`, `CLAUDE_DOCKER_API_CA`, `CLAUDE_DOCKER_AZ_CA`, `CLAUDE_DOCKER_ADD_HOSTS`, `CLAUDE_DOCKER_EGRESS_ALLOWLIST`, `XDG_STATE_HOME`, and `settings.docker.json`

#### Scenario: Each wrapper flag has an explanation

- **WHEN** user runs `claude-docker --help`
- **THEN** every wrapper flag listed in the output is followed on the same or next line by a human-readable description of what it does (not just the flag name)

#### Scenario: Allowlist flag states its dependency

- **WHEN** user runs `claude-docker --help`
- **THEN** the `--egress-allowlist` description mentions `--egress-lock`, `=FILE` and `CLAUDE_DOCKER_EGRESS_ALLOWLIST`

#### Scenario: Jira and Confluence flags name their variables

- **WHEN** user runs `claude-docker --help`
- **THEN** the `--jira` description mentions `JIRA_URL`, `JIRA_API_TOKEN` and `JIRA_EMAIL`
- **AND** the `--confluence` description mentions `CONFLUENCE_URL`, `CONFLUENCE_API_TOKEN` and `CONFLUENCE_EMAIL`
