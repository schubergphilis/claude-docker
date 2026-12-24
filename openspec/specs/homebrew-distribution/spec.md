# homebrew-distribution Specification

## Purpose
Install the `claude-docker` wrapper with Homebrew, without cloning the repository or building the image. This repository is its own tap: its formula installs `run.sh` from a stable release's sha256-checked source archive behind a launcher that runs the published image of the same version unless `CLAUDE_DOCKER_IMAGE` says otherwise. Each stable release whose image is published opens a `chore` pull request that moves the formula to it, never to an older tag or a release candidate. Building from a clone stays supported and keeps its locally built default.

## Requirements

### Requirement: The wrapper is installable with Homebrew

This repository SHALL be a Homebrew tap with a formula named `claude-docker`, so that
`brew tap schubergphilis/claude-docker https://github.com/schubergphilis/claude-docker`
followed by `brew install schubergphilis/claude-docker/claude-docker` installs a `claude-docker`
command without building the image or keeping a working copy of the repository. The fully
qualified name is required because Homebrew 6 and later refuse to load formulae from an
untrusted tap, and installing by that name trusts only this formula.

The formula SHALL install from the source archive of a stable release tag, verified by its
checksum, and SHALL install the wrapper script from that archive unchanged.

#### Scenario: installing without a checkout

- **GIVEN** a machine with Homebrew and no checkout of this repository
- **WHEN** the user taps this repository and runs `brew install schubergphilis/claude-docker/claude-docker`
- **THEN** `claude-docker` is on the `PATH`
- **AND** no image build took place

#### Scenario: a tampered archive is refused

- **GIVEN** a release archive whose checksum differs from the formula's
- **WHEN** the user installs the formula
- **THEN** the install fails before anything is installed

### Requirement: A Homebrew install defaults to the image published for its version

The installed `claude-docker` command SHALL run the image
`ghcr.io/schubergphilis/claude-docker:v<version>`, where `<version>` is the formula's version,
unless `CLAUDE_DOCKER_IMAGE` is set, in which case that value SHALL be used. The wrapper
script's own default SHALL stay as it is for every other install path.

#### Scenario: the default image matches the formula

- **GIVEN** the formula at version 1.2.3 is installed
- **AND** `CLAUDE_DOCKER_IMAGE` is not set
- **WHEN** the user runs `claude-docker`
- **THEN** the session runs `ghcr.io/schubergphilis/claude-docker:v1.2.3`

#### Scenario: the user's override wins

- **GIVEN** a Homebrew install
- **AND** `CLAUDE_DOCKER_IMAGE=claude-code:local`
- **WHEN** the user runs `claude-docker`
- **THEN** the session runs `claude-code:local`

#### Scenario: a clone is unaffected

- **WHEN** a user runs `run.sh` from a checkout without setting `CLAUDE_DOCKER_IMAGE`
- **THEN** the session runs `claude-code:local`

### Requirement: The formula does not require a particular container runtime

The formula SHALL NOT depend on a container runtime formula, since the wrapper supports
several, and SHALL tell the user after install that one is required.

#### Scenario: installing alongside Docker Desktop or Podman

- **WHEN** the user installs the formula
- **THEN** no container runtime formula is installed with it
- **AND** the install output states that Docker, Colima or Podman is required

### Requirement: The formula's test runs without a container runtime

The formula's test SHALL invoke the installed command's help and check its usage line, and
SHALL pass on a machine with no container runtime.

#### Scenario: `brew test` on a bare machine

- **GIVEN** a machine with no `docker` or `podman` on the `PATH`
- **WHEN** `brew test claude-docker` runs
- **THEN** it passes

### Requirement: Only published stable releases reach the formula

On every stable release tag (`vX.Y.Z`, no pre-release suffix) whose image publish succeeded,
the project's pipeline SHALL open a pull request on this repository that moves the formula to
that release's archive and checksum. It SHALL NOT do so for a pre-release tag, for a tag whose
image publish did not succeed, or for a tag older than the one the formula names. The formula
SHALL be changed only by pull request, and merging a bump SHALL NOT publish a release.
When it opens a bump, the pipeline SHALL close any open bump pull request on this repository
for an older tag. It SHALL NOT push, open or update a bump while a bump pull request on this
repository for a newer tag is open. It SHALL leave pull requests from forks alone, and SHALL
NOT hold a bump back for one.

#### Scenario: a stable release is published

- **GIVEN** a `v1.2.3` tag whose image publish succeeded
- **WHEN** the publish completes
- **THEN** a pull request on this repository moves the formula to `v1.2.3`'s archive and
  checksum
- **AND** merging it publishes no release

#### Scenario: a release candidate is published

- **GIVEN** a `v1.2.3-rc.1` tag whose image publish succeeded
- **WHEN** the publish completes
- **THEN** no formula pull request is opened

#### Scenario: a publish fails

- **GIVEN** a `v1.2.3` tag whose image publish failed
- **THEN** no formula pull request is opened
- **AND** the formula keeps pointing at the previous release

#### Scenario: a bump for an older tag

- **GIVEN** the formula names `v1.2.3`
- **WHEN** the bump runs for `v1.2.2`
- **THEN** the formula is left at `v1.2.3` and no pull request is opened

#### Scenario: a newer release supersedes an open bump

- **GIVEN** an open formula pull request for `v1.2.3`
- **WHEN** the bump for `v1.2.4` opens its pull request
- **THEN** the `v1.2.3` pull request is closed as superseded and its branch deleted

#### Scenario: an older bump runs again while a newer one is open

- **GIVEN** the formula names `v1.1.0`
- **AND** an open formula pull request for `v1.3.0`
- **WHEN** the bump runs again for `v1.2.0`
- **THEN** no `v1.2.0` branch is pushed and no pull request is opened or edited
- **AND** the `v1.3.0` pull request is the only one open

#### Scenario: a fork's pull request from a bump branch

- **GIVEN** an open pull request from a fork whose branch is named `homebrew/v1.2.3`
- **WHEN** the bump runs for `v1.2.3`
- **THEN** the bump opens its own pull request from this repository
- **AND** the fork's pull request is neither edited nor closed

#### Scenario: a fork's newer bump branch

- **GIVEN** an open pull request from a fork whose branch is named `homebrew/v1.3.0`
- **WHEN** the bump runs for `v1.2.0`
- **THEN** the bump opens its pull request for `v1.2.0`

#### Scenario: a missed bump is retried by hand

- **GIVEN** a published stable tag whose formula pull request was not opened
- **WHEN** a maintainer starts the bump workflow for that tag
- **THEN** the pull request is opened
