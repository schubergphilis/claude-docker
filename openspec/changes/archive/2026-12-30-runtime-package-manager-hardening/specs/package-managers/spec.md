## ADDED Requirements

### Requirement: --npm-cooldown opts in to a one-day npm release-age window

Without `--npm-cooldown` the image and `run.sh` SHALL set no release-age window for npm. With it, the entrypoint SHALL set `min-release-age=1` in npm's global config file (`$PREFIX/etc/npmrc`, root-owned) before the session starts, keeping a value already set there, and SHALL NOT start the session if it can't write the file. The image build SHALL NOT be affected.

#### Scenario: no flag, no window

- **WHEN** the session runs without `--npm-cooldown` and runs `npm config get min-release-age` with no user, project or env setting
- **THEN** it prints `null`

#### Scenario: the flag sets the window

- **WHEN** the user runs `claude-docker --npm-cooldown ~/repo` and the session runs `npm config get min-release-age` with no user, project or env override
- **THEN** it prints `1`
- **AND** `$(npm config get globalconfig)` is owned by root and not writable by a non-root session user

#### Scenario: a fresh release is not resolved

- **GIVEN** `--npm-cooldown` and a registry that reports publish times
- **WHEN** the session runs `npm install <pkg>` for a package whose newest version was published less than 24 hours ago
- **THEN** npm resolves the newest version published more than 24 hours ago, or fails when there is none

### Requirement: the npm release-age window follows npm's own precedence

The window SHALL be an ordinary global-level npm setting: a user `~/.npmrc`, a project `.npmrc`, an `npm_config_*` env var or a CLI flag SHALL be able to override it. A `~/.npmrc` mounted by `--registry` that doesn't set the key SHALL leave the window in force.

#### Scenario: a project overrides the window

- **GIVEN** `--npm-cooldown` and a workspace whose `.npmrc` sets `min-release-age=0`
- **WHEN** the session runs `npm config get min-release-age` in that workspace
- **THEN** it prints `0`

#### Scenario: a locked install with resolved URLs is unaffected

- **GIVEN** `--npm-cooldown` and a `package-lock.json` with `resolved` URLs that pins a version published less than 24 hours ago
- **WHEN** the session runs `npm ci`
- **THEN** npm installs the locked version

### Requirement: runtime package-install policy documented in the threat model

The threat-model documentation SHALL describe, per package manager, what is refused by default at runtime and what still runs, and SHALL state that each of these is a default the session can change, not an enforcement boundary. It SHALL name the routes a team can use for stricter policy and identify which of them enforces.

These scenarios describe what the documentation says, not which file says it.

#### Scenario: default refusals are listed

- **WHEN** a reader looks up runtime package installs in the threat model
- **THEN** it states that npm and pnpm skip or refuse dependency install scripts that the project hasn't approved
- **AND** it states the release-age defaults: one day for pnpm (upstream, lenient unless a project sets it), none for npm unless `--npm-cooldown` is passed, and none for uv
- **AND** it states why there is no uv window: it would break `uv sync --locked` in projects locked without one

#### Scenario: what still runs is listed

- **WHEN** a reader looks for code that runs during installs despite those defaults
- **THEN** the documentation names the project's own lifecycle scripts, scripts the project has approved (`allowScripts`, `allowBuilds`), the build of the package `pnpm dlx` executes, and uv building an sdist through its PEP 517 backend
- **AND** it names `no-build` / `--only-binary :all:` as the uv setting that refuses sdist builds

#### Scenario: defaults are not presented as a boundary

- **WHEN** a reader looks for whether the session can bypass these defaults
- **THEN** the documentation states that the session controls its environment, its home directory and the workspace's config files, so it can override any of them
- **AND** it names `--egress-allowlist` as the layer that enforces which registries are reachable
