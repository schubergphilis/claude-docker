## Why

Issue #178: in auto mode, an agent in claude-docker installed packages from the public npm registry to build a throwaway test harness. An analysis of the package managers pinned at the time (npm 12.2.3, pnpm 12.29.0, uv 0.13.16) shows the gap is narrower than the issue assumed:

- npm 12 and pnpm 12 already block dependency install scripts by default.
- pnpm 12 already holds back releases younger than one day (`minimumReleaseAge: 1440`, non-strict).
- **npm has no release-age window** (`min-release-age = null`), so `npm install` and `npx` resolve a version published minutes ago.
- uv has none either, but an image-wide uv window would break locked projects (see design.md).
- `docs/security.md` doesn't say what the package managers refuse or allow at runtime.

## What Changes

- A new opt-in flag, `--npm-cooldown`, sets `min-release-age=1` in npm's global config for that session. Without the flag npm behaves as before.
- No change for pnpm (upstream defaults already cover it) or uv.
- No global `ignore-scripts`.
- `docs/security.md` gets a runtime package-install section.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `package-managers`: adds the `--npm-cooldown` opt-in and requires the runtime install policy to be documented.

## Impact

- `run.sh` and `entrypoint.sh`: the flag, and the global npm config the entrypoint writes before dropping privileges.
- `tests/`: BATS tests and smoke assertions with and without the flag.
- `docs/security.md`, `docs/usage.md`.
- The image and child-image builds are unaffected.
