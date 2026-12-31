## Context

Measured in the image (npm 12.2.3, pnpm 12.27/12.29, uv 0.13.13) or taken from the upstream docs of those versions.

- **npm:** reads a global config at `$PREFIX/etc/npmrc` (`/usr/etc/npmrc`). Precedence is cli > env > project > user > global. `min-release-age` (days):
  - applies to `npm install` and `npx`; a fresh exact pin fails with `ETARGET`, a package with no old enough version with `ENOVERSIONS`;
  - leaves `npm ci` alone when the lockfile has `resolved` URLs, and fails it with `ETARGET` on a fresh version when it doesn't (`omit-lockfile-registry-resolved`);
  - keeps versions that have no publish time.
- **pnpm:** 11+ reads no system-wide config. `PNPM_CONFIG_*` env vars outrank `pnpm-workspace.yaml`. Defaults block dependency builds and hold back day-old releases, though `pnpm add pkg@<fresh version>` still installs.
- **uv:** `exclude-newer` is recorded in `uv.lock`. In a project whose lock lacks the same window, `uv sync --locked` fails and plain `uv sync` rewrites the lock.

## Goals / Non-Goals

**Goals:** let a user turn on a release-age window for npm; document the runtime install policy.

**Non-Goals:** enforcing anything against a session that wants to bypass it (that is `--egress-allowlist`); a uv window; changing `--registry`.

## Decisions

### 1. Opt-in flag, not an image default

`AGENTS.md` and [Vision and scope](../../../../docs/vision-and-scope.md) require a new default to land as an option rather than a change to the default. A default-on window changes what every existing session resolves, and every child-image build. The cost of opt-in: an unconfigured auto-mode session, the case in #178, stays as it was.

- **Alternative: on by default** (`/usr/etc/npmrc` written at build time), matching pnpm's own default. Rejected for the rule above.
- **Alternative: leave it to a child image.** It works (`echo min-release-age=1 >>/usr/etc/npmrc`), but it asks each user who wants the window to build and maintain an image.

### 2. The entrypoint writes npm's global config

`run.sh` passes `CLAUDE_DOCKER_NPM_COOLDOWN=1`, and the entrypoint appends `min-release-age=1` to `/usr/etc/npmrc` as root, before the privilege drop.

- The global file is the lowest-precedence layer, so a project or user `.npmrc` that sets the key still wins.
- `npm_config_min_release_age=1` in the environment would outrank a project's own window. Rejected.
- A value already in the file (from a child image) is kept.
- The session fails to start if the file can't be written.

### 3. One day

It matches pnpm's default. A longer window makes `npx <tool>` fail more often; a team can set one in a child image or its own config.

### 4. pnpm, uv and `ignore-scripts`: no change

pnpm has no system-level config and its env vars would override projects. A uv window breaks locked projects. `ignore-scripts=true` would also disable the project's own `pre`/`post` hooks, while dependency scripts are already blocked.

## Risks / Trade-offs

- [The window blocks a fix published today, including through `npm audit fix`] → documented, with the one-off override.
- [A feed without publish times gets no window] → documented.
- [Users read it as protection] → the docs state it is not a boundary.

## Migration Plan

Ships with the next release. Nothing changes without the flag. Rollback: remove the flag.
