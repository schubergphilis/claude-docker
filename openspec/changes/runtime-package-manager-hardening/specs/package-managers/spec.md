## ADDED Requirements

### Requirement: npm holds back releases younger than one day by default

The image SHALL ship npm's global config file (`$PREFIX/etc/npmrc`), owned by root, so a non-root session user cannot write it, setting `min-release-age=1`. Where the registry reports publish times, a version npm resolves at runtime SHALL then be one published more than a day earlier. The file SHALL NOT be in effect during the image build, so freshly pinned tools still install.

#### Scenario: a fresh release is not resolved

- **GIVEN** a package whose newest version was published less than 24 hours ago
- **WHEN** the session runs `npm install <pkg>` or `npx <pkg>` with no other release-age config
- **THEN** npm resolves the newest version published more than 24 hours ago
- **AND** if no such version exists, the command fails with `ENOVERSIONS` instead of installing the fresh one

#### Scenario: the default is visible and root-owned

- **WHEN** the session runs `npm config get min-release-age` with no user, project or env override
- **THEN** it prints `1`
- **AND** `$(npm config get globalconfig)` is owned by root
- **AND** it is not writable when the session runs as a non-root user

#### Scenario: the build is not affected

- **GIVEN** a pin in `pins/claude-code.env`, `pins/openspec.env` or `pins/pnpm.env` that was published less than 24 hours before the build
- **WHEN** the image builds
- **THEN** the build-time `npm install -g` installs exactly that pinned version

### Requirement: npm's release-age default follows npm's own precedence

The image default SHALL be an ordinary global-level npm setting. A user `~/.npmrc` (including one mounted by `--registry`), a project `.npmrc`, an `npm_config_*` env var or a CLI flag SHALL be able to override it in either direction. A user `~/.npmrc` that doesn't set the key SHALL leave the default in force.

#### Scenario: a mounted host npmrc without the key keeps the default

- **GIVEN** the host `~/.npmrc` sets only `registry=` and an auth token
- **WHEN** the user runs `claude-docker --registry ~/repo` and the session runs `npm config get min-release-age`
- **THEN** it prints `1`

#### Scenario: a project relaxes the window

- **GIVEN** a workspace whose `.npmrc` sets `min-release-age=0`
- **WHEN** the session runs `npm config get min-release-age` in that workspace
- **THEN** it prints `0`
- **AND** `npm install` there resolves the newest release

#### Scenario: a one-off override

- **WHEN** the session runs `npm install --min-release-age=0 <pkg>`
- **THEN** npm may resolve a release published in the last 24 hours

### Requirement: image package-manager defaults leave locked installs intact

Any default the image sets for npm, pnpm or uv SHALL NOT change the outcome of an install from an existing lockfile. A project that installs cleanly from its lockfile in a container without these defaults SHALL install the same versions with them, and SHALL NOT have its lockfile rewritten. For this reason the image SHALL NOT set a uv `exclude-newer` value at system level or through `UV_EXCLUDE_NEWER`.

#### Scenario: npm ci ignores the window

- **GIVEN** a project whose `package-lock.json` pins a version published less than 24 hours ago
- **WHEN** the session runs `npm ci`
- **THEN** npm installs the locked version and exits 0

#### Scenario: uv sync --locked is unaffected

- **GIVEN** a uv project whose `uv.lock` was written with no `exclude-newer` option
- **WHEN** the session runs `uv sync --locked`
- **THEN** it succeeds
- **AND** `uv.lock` is unchanged

#### Scenario: no uv cooldown is configured image-wide

- **WHEN** the session runs `uv pip install --show-settings` (or any uv command with `--show-settings`) outside a project, with no user uv config
- **THEN** `exclude_newer` shows no global cutoff and no span

### Requirement: runtime package-install policy documented in the threat model

The threat-model documentation SHALL describe, per package manager, what is refused by default at runtime and what still runs, and SHALL state that each of these is a default the session can change, not an enforcement boundary. It SHALL name the routes a team can use for stricter policy and identify which of them enforces.

These scenarios describe what the documentation says, not which file says it.

#### Scenario: default refusals are listed

- **WHEN** a reader looks up runtime package installs in the threat model
- **THEN** it states that npm and pnpm skip or refuse dependency install scripts that the project hasn't approved
- **AND** it states the release-age defaults: one day for npm (set by the image) and for pnpm (upstream default, lenient unless a project sets it), and none for uv
- **AND** it states why the image sets no uv cooldown: it would break `uv sync --locked` in projects locked without one

#### Scenario: what still runs is listed

- **WHEN** a reader looks for code that runs during installs despite those defaults
- **THEN** the documentation names the project's own lifecycle scripts, scripts the project has approved (`allowScripts`, `allowBuilds`), the build of the package `pnpm dlx` executes, and uv building an sdist through its PEP 517 backend
- **AND** it names `no-build` / `--only-binary :all:` as the uv setting that refuses sdist builds

#### Scenario: defaults are not presented as a boundary

- **WHEN** a reader looks for whether the session can bypass these defaults
- **THEN** the documentation states that the session controls its environment, its home directory and the workspace's config files, so it can override any of them
- **AND** it names `--egress-allowlist` as the layer that enforces which registries are reachable, with `--registry` and a child image (system-level `$PREFIX/etc/npmrc`, `/etc/uv/uv.toml`) as defaults a team can roll out
