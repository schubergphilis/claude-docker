## MODIFIED Requirements

### Requirement: Build consumes fragments without hand-authored pins

The Dockerfile SHALL obtain every automated tool's version (and, for binary tools, the per-architecture download URL and sha256) by `COPY`ing and sourcing its `pins/<tool>.env` fragment, and SHALL NOT carry hand-authored version, URL, or sha256 `ARG` values for those tools. For binary tools, the build SHALL download the artifact from the URL recorded in the fragment rather than reconstructing that URL inline, so the pinned sha256 verifies the exact artifact the refresh tooling hashed and the two cannot drift apart. Each fragment SHALL be copied immediately before the build step that consumes it so that changing one tool's pin does not invalidate unrelated build layers.

#### Scenario: no inline pins for automated tools

- **WHEN** the Dockerfile is inspected
- **THEN** it contains no literal version, download URL, or sha256 value for any automated tool
- **AND** each automated tool's version/URL/sha originates from a sourced fragment

#### Scenario: npm itself is installed from its own fragment

- **WHEN** the image is built
- **THEN** the npm that replaces the one bundled with the Node.js tarball is installed at the version sourced from `pins/npm.env`, in its own layer before the npm-backed CLIs
- **AND** the Dockerfile carries no literal npm version

#### Scenario: build downloads from the fragment's pinned URL

- **GIVEN** a `pins/uv.env` recording a per-architecture download URL and its sha256
- **WHEN** the image is built
- **THEN** the build downloads the `uv` artifact from the URL sourced from the fragment, not from a URL reassembled in the Dockerfile
- **AND** verifies it against the sha256 paired with that URL before installing

#### Scenario: build verifies the fragment hash

- **GIVEN** a `pins/uv.env` whose recorded sha256 does not match the downloaded artifact
- **WHEN** the image is built
- **THEN** the build fails sha256 verification before installing that tool

#### Scenario: changing one pin spares unrelated layers

- **GIVEN** a build cache populated from a prior build
- **WHEN** only `pins/tfenv.env` changes and the image is rebuilt
- **THEN** the npm and npm-backed CLI install layers are served from cache and not re-run

#### Scenario: an npm bump spares the apt layer

- **GIVEN** a build cache populated from a prior build
- **WHEN** only `pins/npm.env` changes and the image is rebuilt
- **THEN** the Node.js stage that unpacks the tarball is served from cache and not re-run


### Requirement: Operator report

The refresh tooling SHALL print a report describing the outcome for every tool: each updated tool's previous and new version with the new version's age, each `held` tool with the in-soak version that was withheld, and explicit reminders for every residual manual pin (the `task` version and the ubuntu base-image digest). The report SHALL indicate when the base-image tag's currently-resolved digest differs from the pinned digest.

#### Scenario: report shows updates, holds, and reminders

- **WHEN** the operator runs the refresh script
- **THEN** the report lists per-tool `old → new` versions with ages
- **AND** lists any `held` tools with the withheld version and its age
- **AND** lists `task` and the base-image digest as manual
  reminders
- **AND** does not list `nodejs`, which is an automated pin

#### Scenario: base digest drift surfaced

- **GIVEN** the ubuntu base tag now resolves to a digest different from the pinned one
- **WHEN** the operator runs the refresh script
- **THEN** the report flags the base-image digest as differing and needing review


### Requirement: the task pin is manual and surfaced as an operator reminder

`update_pins.py` SHALL NOT resolve, rewrite, or soak-gate the `task` (go-task)
pin: the tool installs from a signed apt repo whose Debian `Packages` index
carries no publish dates, so the soak window that governs the `pins/` fragments
cannot be evaluated for `task` from that source. `task` SHALL therefore stay
pinned in the Dockerfile (not under `pins/`) and SHALL appear in the script's
manual-pin reminder block alongside the base-image digest,
reporting the pinned version against the newest version published in the apt
repo the build installs from. When the two differ, the reminder SHALL say so and
SHALL name the newest published version.

#### Scenario: reminder reports drift from the newest published version

- **GIVEN** the Dockerfile pins `TASK_VERSION=3.53.1` and the apt repo's newest
  published version is `3.54.0`
- **WHEN** the operator runs `uv run scripts/update_pins.py`
- **THEN** the manual-pin reminder block reports the pinned version, the newest
  published version, and that the two differ
- **AND** no `pins/*.env` fragment is created for `task`

#### Scenario: reminder confirms an up-to-date pin

- **GIVEN** the pinned `TASK_VERSION` is the newest version published in the apt
  repo
- **WHEN** the operator runs `uv run scripts/update_pins.py`
- **THEN** the reminder reports the pinned version and that it matches the newest
  published version

#### Scenario: refresh run never edits the task pin

- **WHEN** `update_pins.py` completes a refresh run
- **THEN** the Dockerfile is unmodified, including `ARG TASK_VERSION`

#### Scenario: prerelease and non-semver entries are ignored

- **GIVEN** the apt repo's index lists `3.53.1` alongside a non-stable entry such
  as `3.54.0-beta.1`
- **WHEN** the reminder resolves the newest published version
- **THEN** it reports `3.53.1` as the newest and does not offer the non-stable
  entry


### Requirement: the task reminder's version resolution is best-effort

Resolving the newest published `task` version SHALL be best-effort: a network,
decompression, or parse failure SHALL degrade to a reminder stating that the
newest version could not be resolved, and SHALL NOT fail the refresh run or
change the status it exits on. Decompression of the fetched index SHALL be
bounded, so an oversized payload degrades the same way rather than exhausting
memory.

This states the rule for `task` only. The base-image digest is
reported from its own pin and needs no network resolution of a newest version.

#### Scenario: reminder degrades gracefully without network

- **GIVEN** the apt repo is unreachable
- **WHEN** the operator runs `uv run scripts/update_pins.py`
- **THEN** the `task` reminder states that the newest published version could not
  be resolved, and still reports the pinned version
- **AND** the run continues and exits on the same status it otherwise would

#### Scenario: unparseable index does not fail the run

- **GIVEN** the apt repo returns content that is not a readable package index
- **WHEN** the operator runs `uv run scripts/update_pins.py`
- **THEN** the `task` reminder states that the newest published version could not
  be resolved
- **AND** every automated tool's pin is refreshed exactly as it otherwise would be

#### Scenario: oversized index degrades instead of exhausting memory

- **GIVEN** the fetched index decompresses to far more than a package index
  plausibly holds
- **WHEN** the reminder resolves the newest published version
- **THEN** it reports that the newest version could not be resolved
- **AND** the run does not decompress the payload in full


### Requirement: Every automated pin is verified at runtime, not just at install

For every tool pinned by an automated `pins/<tool>.env` fragment, the build pipeline SHALL execute that tool inside the image it just built and SHALL require the version the tool reports to equal its pinned version. Coverage SHALL be every automated tool, not a subset: a tool that gains an automated pin SHALL become verified without any edit to the pipeline. A reported version that differs from the pin, a tool that cannot be executed, and a tool whose version cannot be read from its output SHALL each fail the pipeline before merge. Manual pins (`task`, the base-image digest) are outside this requirement; they remain operator reminders.

This closes the gap between "the tool installed" and "the tool works": an install step exiting zero says nothing about whether the resulting executable runs or which version it is.

#### Scenario: pin bumped but image still carries the old version

- **GIVEN** an automated pin was bumped and the image's installed tool still reports the previous version
- **WHEN** the pipeline runs against the built image
- **THEN** the pipeline fails, naming the tool, the pinned version, and the reported version
- **AND** the failure surfaces in CI before merge

#### Scenario: installed but non-functional executable

- **GIVEN** a tool whose install step exited zero but whose executable errors when invoked
- **WHEN** the pipeline probes that tool for its version
- **THEN** the pipeline fails rather than treating an unreadable version as a pass

#### Scenario: coverage follows the pin set

- **GIVEN** a tool that is added to or removed from the set of automated pins
- **WHEN** the pipeline runs
- **THEN** the set of tools it verifies matches the set of automated pins
- **AND** no pipeline definition was edited to achieve that

#### Scenario: every tool reporting its pinned version passes

- **GIVEN** an image in which every automated tool reports exactly its pinned version
- **WHEN** the pipeline verifies them
- **THEN** every tool passes and the pipeline reports each tool's pinned and reported version


## ADDED Requirements

### Requirement: Node.js is an automated pin installed from the nodejs.org tarball

The Node.js runtime SHALL be installed from the official nodejs.org binary tarball for each published architecture, not from an apt repository. Its version, per-architecture download URL and sha256 SHALL be recorded in `pins/node.env`, written by the refresh tooling like the other binary tools. The build SHALL verify the downloaded tarball against that sha256 before unpacking it. The refresh tooling SHALL select the newest LTS release of the pinned major line that is past the soak window, using the release dates in the nodejs.org release index. The image SHALL NOT carry the NodeSource apt repository, its signing key, or a Python interpreter installed as a dependency of Node.js. The npm bundled with the tarball SHALL be removed by the build, so the npm pinned in `pins/npm.env` is the only npm in the image.

#### Scenario: fragment records the tarball and its hashes

- **GIVEN** the refresh tooling resolves Node.js version V
- **WHEN** it writes `pins/node.env`
- **THEN** the file records `NODE_VERSION=V` and, for x86_64 and aarch64, the tarball URL and the sha256 of that URL's bytes

#### Scenario: build verifies the tarball before unpacking

- **GIVEN** a `pins/node.env` whose sha256 does not match the downloaded tarball
- **WHEN** the image is built
- **THEN** the build fails before the tarball is unpacked

#### Scenario: a newer Node.js release soaks like the other tools

- **GIVEN** a newer LTS release of the pinned major line was published less than seven days ago
- **WHEN** the refresh runs
- **THEN** the newer release is held and the pin stays on the newest soaked release

#### Scenario: no apt Node.js in the image

- **WHEN** the image is built
- **THEN** no NodeSource apt source, keyring or `nodejs` package is present
- **AND** no Python interpreter is installed as a dependency of Node.js
- **AND** the npm bundled with the tarball is removed before the pinned npm is installed
