## Context

The facts below were measured in the current image (npm 12.2.3, pnpm 12.27/12.29, uv 0.13.13) or taken from the upstream docs of those versions. See proposal.md (Why) for motivation.

- **The session user cannot write system locations.** It is the non-root `claude` user with `HOME=/root`, which lives in the persistent `claude-code-root` volume. `/etc` and `/usr` are root-owned.
- **npm:**
  - npm reads a global config at `$PREFIX/etc/npmrc` (`/usr/etc/npmrc`, which doesn't exist today). Precedence is cli > env > project > user > global.
  - `min-release-age` (days) and `min-release-age-exclude` exist. Tested with a temporary global config:
    - `npm install <new-dep>` and `npx` honour it;
    - `npm ci` from an existing lockfile ignores it;
    - a project `.npmrc` overrides it.
  - Dependency install scripts are blocked unless they are in `allowScripts`, and `allow-git` defaults to `none`.
- **pnpm:**
  - pnpm 11 dropped reading `$PREFIX/etc/npmrc` and non-auth settings from any `.npmrc`. Settings live in `~/.config/pnpm/config.yaml` (user, in the volume) or `pnpm-workspace.yaml` (project).
  - `PNPM_CONFIG_*` env vars outrank `pnpm-workspace.yaml`.
  - Defaults:
    - `minimumReleaseAge: 1440`, non-strict: falls back to a too-new version when nothing older matches;
    - `strictDepBuilds: true` with builds blocked unless in `allowBuilds`;
    - `blockExoticSubdeps: true`;
    - `pnpm dlx` honours the release-age settings.
- **uv:**
  - System config is `/etc/uv/uv.toml`. It merges key by key with user config, then project config, then env, then CLI.
  - `exclude-newer` accepts a duration (`7 days`) and `false`.
  - `uv.lock` records the window. In a project whose lock lacks the same window:
    - `uv lock --check`, `uv sync --locked` and `uv run --locked` fail;
    - plain `uv sync` and `uv run` rewrite `uv.lock`;
    - `--frozen` ignores it.

## Goals / Non-Goals

**Goals:**

- Close the one gap that is cheap to close without breaking existing workflows: npm's missing release-age window.
- Document the runtime install policy so users and teams can see what is and isn't covered.

**Non-Goals:**

- **Enforcing anything against a session that wants to bypass it.** Every config layer below the system file is writable by the session, and env vars and flags are under its control.
- **A uv cooldown at image level.**
- **New `run.sh` flags.**
- **Changing `--registry` mounts.**
- **Registry allowlisting.** That is `--egress-allowlist`'s job.

## Decisions

### 1. npm: `min-release-age=1` in `$PREFIX/etc/npmrc`, on by default

- **Why the global file:** it is the lowest-precedence layer. A host `~/.npmrc` mounted by `--registry`, a project `.npmrc`, an env var or a flag still decide when they set the key. Root ownership means the agent can't remove it quietly, though it can override it as above.
- **Why one day:** it matches pnpm's upstream default, so both Node package managers in the image behave alike. Most malicious npm releases are pulled within hours.
- **Alternatives considered:**
  - A longer window, such as 7 days. It catches more, but `npx <tool>` more often fails with `ENOVERSIONS` for tools that release often. A team can lengthen it in a child image or in its own config.
  - An opt-in flag (`--cooldown`). Vision and scope prefers options for new *capability*. This change takes a capability away (resolving brand-new releases), follows an upstream default that pnpm already applies, and is overridable per project. Making it opt-in would leave the issue's scenario, an unconfigured auto-mode session, uncovered.
  - Setting it through `ENV npm_config_min_release_age=1`. Env outranks a project `.npmrc`, so a project that sets its own window would be overridden. Rejected.
- **Where the layer goes:** the file is written in a layer after every build-time `npm install -g`. A pin bumped by the weekly refresh may be under a day old, and the window must not apply to the build.

### 2. pnpm: no change

- There is no system-level config location. A file in `~/.config/pnpm/config.yaml` lands in the volume, where the session owns it. Docker copies it from the image only when the volume is first created, so existing users would never get it.
- `PNPM_CONFIG_MINIMUM_RELEASE_AGE` would override every project's `pnpm-workspace.yaml`, the wrong direction.
- Upstream defaults already cover scripts and release age.
- **Alternative considered:** setting `minimumReleaseAge` explicitly to make it strict. Rejected for the env-precedence reason above.

### 3. uv: no change, documented

- An image-wide `exclude-newer` fails `uv sync --locked` in every project locked without the same span. It also makes plain `uv sync` rewrite `uv.lock` in the workspace, which is a committed file.
- uv has no per-command config, so it can't be limited to `uvx` / `uv tool`.
- Projects can set `[tool.uv] exclude-newer` themselves, and the lock then carries it. Teams can set it in host `uv.toml`, which `--registry` forwards. That carries the same lockfile caveat, and it is their choice.

### 4. No global `ignore-scripts`

- npm 12 and pnpm 12 already block dependency scripts.
- `ignore-scripts=true` would also disable the project's own `pre`/`post` hooks under `npm run`, `npm test` and so on, and break ordinary development.

### 5. Testing

The smoke suite runs offline-safe checks:

- `npm config get min-release-age` prints `1`;
- the global config file is root-owned and not writable by a non-root session user;
- `npm ci` from a lockfile with a local `file:` dependency succeeds;
- `uv --show-settings` outside a project shows no global `exclude-newer`.

The release-age filtering itself is npm's behaviour. It was tested in this analysis, but it isn't reproduced in CI because that needs the network.

## Risks / Trade-offs

- [`npx <tool>@latest` or `npm install <pkg>@latest` for a release under a day old] → npm picks the newest older release, or fails with `ENOVERSIONS`. The docs give the one-off override `--min-release-age=0`.
- [A child image build installs a pin published within the window] → the build fails. `docs/usage.md` gives `--min-release-age=0` and says to append to `/usr/etc/npmrc` instead of overwriting it.
- [`npm audit fix` can't install a fix published within the window, and exits non-zero] → documented. Use `min-release-age-exclude` or a one-off override.
- [A private registry that doesn't publish `time` metadata] → behaviour depends on npm, and resolution may fail. Mitigation: the host `~/.npmrc` forwarded by `--registry` can set `min-release-age=0`. Called out in `docs/auth.md`.
- [Users read the defaults as protection] → the docs state plainly that these are defaults, not a boundary, and point to `--egress-allowlist`.

## Migration Plan

- Ships with the next image release. No user action is needed.
- Rollback: remove the layer. The file holds no state.
