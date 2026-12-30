## Why

Issue #178: in auto mode, an agent in claude-docker installed packages from the public npm registry to build a throwaway test harness. The issue assumed nothing in the image hardens such runtime installs. An analysis of the package managers pinned at the time (npm 12.2.3, pnpm 12.29.0, uv 0.13.16; some facts were measured on an earlier build, see design.md) shows that is only partly true:

- npm 12 and pnpm 12 already block dependency install scripts by default. npm skips any dependency not approved in `allowScripts`. pnpm fails with `ERR_PNPM_IGNORED_BUILDS` (`strictDepBuilds`).
- pnpm 12 already holds back releases younger than one day by default (`minimumReleaseAge: 1440`, non-strict).
- **npm has no release-age default** (`min-release-age = null`). `npm install` and `npx` resolve a version published minutes ago, so a freshly compromised release reaches the session before the registry can pull it.
- uv has no cooldown either, but an image-wide uv cooldown would break locked projects (see design.md).
- `docs/security.md` doesn't say what the package managers already refuse or allow at runtime, so users can't judge the gap.

## What Changes

- The image ships a global npm config (`$PREFIX/etc/npmrc`, root-owned) that sets `min-release-age=1`, matching pnpm's built-in one-day window. It covers `npm install`, `npm exec` / `npx`, and other resolving commands. Installs from an existing `package-lock.json` (`npm ci`) are unaffected. A user `~/.npmrc` (including one mounted by `--registry`), a project `.npmrc`, an env var or a CLI flag can relax or tighten it, as in npm's normal precedence. **BREAKING (minor):** `npm install <pkg>` and `npx <pkg>` no longer pick a release published in the last 24 hours. They fall back to the newest older version, or fail with `ENOVERSIONS` when there is none.
- No image-level change for pnpm. Upstream defaults already cover lifecycle scripts and release age, pnpm 11+ reads no system-wide config file, and a `PNPM_CONFIG_*` env var would override a project's own `pnpm-workspace.yaml`.
- No image-level change for uv. A global `exclude-newer` makes `uv sync --locked` fail, and makes plain `uv sync` rewrite `uv.lock`, in every project not locked with the same window.
- No global `ignore-scripts`. Dependency scripts are already blocked; the flag would also suppress the project's own `pre`/`post` scripts and `npm run` hooks.
- `docs/security.md` gets a runtime package-install section. It covers:
  - what npm, pnpm and uv refuse by default;
  - what still runs: the project's own scripts, a `pnpm dlx` package's own build, and uv sdist builds;
  - that every one of these is a default the session can change, not an enforcement boundary;
  - how a team gets "only our private feed" or a cooldown for uv: `--registry` with host config, a child image, or `--egress-allowlist`, which is the only one that enforces.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `package-managers`: adds a requirement for the npm release-age default and its precedence. It also adds requirements that the image defaults leave locked installs intact and that the runtime install policy is documented.

## Impact

- `Dockerfile`: a late layer writes `/usr/etc/npmrc` after every build-time `npm install -g`, so fresh pins don't trip the window at build time.
- `tests/smoke/assert-in-container.sh`: assertions on the default and on lockfile installs.
- `docs/security.md` (threat model, runtime package installs), `docs/auth.md` (private registries: precedence with a mounted `~/.npmrc`) and `docs/usage.md` (extending the image).
- Child images inherit the window: a build-time `npm install -g <pkg>@<version>` fails for a version published less than a day ago unless it passes `--min-release-age=0`.
- No change to `run.sh` flags, `--registry` mounts or pins.
- Follow-up: #178 closes with this change. Per-project uv/pnpm cooldowns stay the project's own choice.
