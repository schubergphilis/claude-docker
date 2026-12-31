# image-identification Specification

## Purpose

Say which claude-docker image a session runs, so that a boot log or a bug report names what produced it.

## Requirements

### Requirement: The image records its build identifier

The image SHALL record its version, commit and build date in `/etc/claude-docker-build`. The version SHALL come from the build argument `CLAUDE_DOCKER_VERSION`, `dev` when not given, and the commit from `CLAUDE_DOCKER_REVISION`, empty when not given. The publish pipeline SHALL pass the version tag and the commit as these arguments.

#### Scenario: A published image

- **WHEN** the pipeline publishes the image for tag `v2.2.0`
- **THEN** the file in that image names version `v2.2.0`, the tagged commit and the build date

#### Scenario: A local build without arguments

- **WHEN** a user runs `docker build -t claude-code:local .`
- **THEN** the build succeeds and the file names version `dev`

### Requirement: The entrypoint prints the identifier at startup

`entrypoint.sh` SHALL print the image's identifier on stderr before it runs the command, however the container was started, unless `run.sh` set `CLAUDE_DOCKER_NO_VERSION` because the host's output is redirected. The commit is shortened to seven characters and left out when unknown. A missing or unreadable file SHALL print `unknown` and SHALL NOT stop the start.

#### Scenario: Version and commit known

- **WHEN** a container starts without a terminal from an image built as `v2.1.0`
- **THEN** stderr carries `claude-docker: image v2.1.0 (d40882e, built 2026-12-28)`

#### Scenario: No identifier

- **WHEN** the file is absent
- **THEN** stderr carries `claude-docker: image unknown` and the command runs

#### Scenario: Redirected output

- **WHEN** `claude-docker`'s stdout or stderr is not a terminal, so `run.sh` sets `CLAUDE_DOCKER_NO_VERSION`
- **THEN** the container prints neither the identifier nor the banner, and `claude-docker ~/repo -- -p … --output-format json > out.json` leaves a file holding only the command's output

### Requirement: A banner on a terminal

When the container's stderr is a terminal and `CLAUDE_DOCKER_NO_BANNER` is unset or empty, the entrypoint SHALL print an ASCII banner carrying the version, commit and build date in place of the plain line. The banner SHALL be plain ASCII and at most 80 columns wide. `run.sh` SHALL set `CLAUDE_DOCKER_NO_BANNER` in the container when the user set it, or when its own stdout or stderr is not a terminal. In that redirected case it SHALL also set `CLAUDE_DOCKER_NO_VERSION`, which silences the plain line as well.

#### Scenario: Interactive start

- **WHEN** the user starts `claude-docker` in a terminal
- **THEN** the banner is shown with the image version

#### Scenario: Banner turned off

- **WHEN** the user starts `claude-docker` with `CLAUDE_DOCKER_NO_BANNER=1`
- **THEN** only the plain line is printed

#### Scenario: Redirected output

- **WHEN** `claude-docker`'s stdout is not a terminal
- **THEN** no banner is printed
