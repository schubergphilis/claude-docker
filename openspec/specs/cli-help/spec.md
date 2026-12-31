# cli-help

## Purpose

Let users discover every `claude-docker` wrapper flag directly from the terminal instead of reading `run.sh` or the README. `-h`/`--help` prints a self-contained per-flag reference and exits before any Docker or filesystem side effects, while preserving the `--` passthrough contract so `claude-docker -- --help` still forwards `--help` to `claude`.

## Requirements

### Requirement: Help flag prints usage and exits

`run.sh` SHALL recognise `-h` and `--help` as wrapper flags. When either appears in the argument list before the `--` separator, `run.sh` MUST print usage to stdout and exit 0 without starting a Docker container and without creating the host-config staging directory.

#### Scenario: --help alone

- **WHEN** user runs `claude-docker --help`
- **THEN** usage text is printed to stdout and the process exits 0 with no `docker run` invocation

#### Scenario: -h alone

- **WHEN** user runs `claude-docker -h`
- **THEN** usage text is printed to stdout and the process exits 0 with no `docker run` invocation

#### Scenario: --help mixed with other wrapper flags

- **WHEN** user runs `claude-docker --aws --gh --help ~/repo`
- **THEN** usage text is printed to stdout and the process exits 0 with no `docker run` invocation and no `mktemp` staging directory left on disk

### Requirement: Help output enumerates every wrapper flag

The help output SHALL include a one-line description for each of the following, grouped so wrapper flags are visually distinct from the `--` passthrough contract:

- Wrapper flags: `--yolo`, `--ephemeral`, `--ro`, `--ro=PATH`, `--aws`, `--gh`, `--glab`, `--api`, `--secrets`, `--egress-lock`, `--egress-allowlist`, `--az`, `--iterm`, `--tmux`, `--host-paths`, `--claude-dir`, `-h`/`--help`. The `--secrets` description SHALL name `CLAUDE_DOCKER_SECRET_<NAME>` and state that the agent gets a placeholder. The `--egress-lock` description SHALL state that it requires `--api` or `--api-direct` and `ANTHROPIC_BASE_URL`, locks model traffic to that endpoint and logs every connection its proxy carries. The `--egress-allowlist` description SHALL state that it requires `--egress-lock`, takes `=FILE` or `CLAUDE_DOCKER_EGRESS_ALLOWLIST`, and refuses every host except the model endpoint and the hosts in the file. The `--host-paths` description SHALL state that the host paths are sent to the model.
- The `--` separator and its passthrough semantics for `claude` flags.
- Positional workspace arguments and the default-to-`$PWD` behaviour.
- The `CLAUDE_DOCKER_TMUX` environment variable and its accepted values (`1`, `cc`).
- The `CLAUDE_DOCKER_CONFIG_DIR` environment variable and its relationship to `--claude-dir`.
- The `CLAUDE_DOCKER_HOST_PATHS` environment variable and its relationship to `--host-paths`.
- The `CLAUDE_DOCKER_API_CA` environment variable and its relationship to `--api`.
- The `CLAUDE_DOCKER_AZ_CA` environment variable and its relationship to `--az`.
- The `CLAUDE_DOCKER_ADD_HOSTS` environment variable and its `host:ip` format.
- The `CLAUDE_DOCKER_SECRET_<NAME>` environment variables, their relationship to `--secrets`, and the three schemes (`bearer`, `basic`, `header=`).
- The `CLAUDE_DOCKER_EGRESS_ALLOWLIST` environment variable and its relationship to `--egress-allowlist`.
- The `XDG_STATE_HOME` environment variable as the location of the saved `--egress-lock` logs.
- A brief note that `settings.docker.json` is mounted as `settings.json` in the container.

#### Scenario: All wrapper flags documented

- **WHEN** user runs `claude-docker --help`
- **THEN** the output contains each of `--yolo`, `--ephemeral`, `--ro`, `--ro=PATH`, `--aws`, `--gh`, `--glab`, `--api`, `--secrets`, `--egress-lock`, `--egress-allowlist`, `--az`, `--iterm`, `--tmux`, `--host-paths`, `--claude-dir`, `-h`, `--help`, `--`, `CLAUDE_DOCKER_SECRET_<NAME>`, `CLAUDE_DOCKER_TMUX`, `CLAUDE_DOCKER_CONFIG_DIR`, `CLAUDE_DOCKER_HOST_PATHS`, `CLAUDE_DOCKER_API_CA`, `CLAUDE_DOCKER_AZ_CA`, `CLAUDE_DOCKER_ADD_HOSTS`, `CLAUDE_DOCKER_EGRESS_ALLOWLIST`, `XDG_STATE_HOME`, and `settings.docker.json`

#### Scenario: Each wrapper flag has an explanation

- **WHEN** user runs `claude-docker --help`
- **THEN** every wrapper flag listed in the output is followed on the same or next line by a human-readable description of what it does (not just the flag name)

#### Scenario: Allowlist flag states its dependency

- **WHEN** user runs `claude-docker --help`
- **THEN** the `--egress-allowlist` description mentions `--egress-lock`, `=FILE` and `CLAUDE_DOCKER_EGRESS_ALLOWLIST`

#### Scenario: Secrets flag names its variable

- **WHEN** user runs `claude-docker --help`
- **THEN** the `--secrets` description mentions `CLAUDE_DOCKER_SECRET_<NAME>` and the placeholder
- **AND** the `CLAUDE_DOCKER_SECRET_<NAME>` entry mentions `--secrets` and the schemes `bearer`, `basic` and `header=`

### Requirement: Flags after `--` are not intercepted

The `--` separator contract SHALL take precedence over help detection. Any occurrence of `-h` or `--help` after `--` MUST be forwarded verbatim to the `claude` binary inside the container.

#### Scenario: --help after separator passes through

- **WHEN** user runs `claude-docker -- --help`
- **THEN** `run.sh` launches the container and invokes `claude --help`, and does NOT print `run.sh`'s own usage text

#### Scenario: -h after separator passes through

- **WHEN** user runs `claude-docker ~/repo -- -h`
- **THEN** `run.sh` launches the container and invokes `claude -h`

### Requirement: Help invocation has no side effects

When help is printed, `run.sh` SHALL NOT default an empty workspace list to `$PWD`, create a staging directory via `mktemp`, copy host Claude config, or invoke Docker. The only observable effect MUST be the stdout write and a zero exit status.

#### Scenario: No staging dir created

- **WHEN** user runs `claude-docker --help`
- **THEN** no `host.*` directory is left under `$HOME/.cache/claude-docker/` after the command returns

#### Scenario: No docker process spawned

- **WHEN** user runs `claude-docker --help` on a host with no `docker` binary on PATH
- **THEN** the command still succeeds with exit 0

### Requirement: Help lists the banner switch

The help output SHALL describe the `CLAUDE_DOCKER_NO_BANNER` environment variable.

#### Scenario: The variable is listed

- **WHEN** user runs `claude-docker --help`
- **THEN** the output names `CLAUDE_DOCKER_NO_BANNER` and says it turns the startup banner off
