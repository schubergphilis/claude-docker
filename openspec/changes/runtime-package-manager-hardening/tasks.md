## 1. npm release-age default

- [ ] 1.1 Add a Dockerfile layer after the last build-time `npm install -g` that writes `$(npm config get globalconfig)` (`/usr/etc/npmrc`) with `min-release-age=1`, root-owned, mode 0644, with a comment naming #178, the build-order reason and the precedence. Verify with `docker build` and `docker run --rm <img> npm config get min-release-age` → `1`.
- [ ] 1.2 Add smoke assertions in `tests/smoke/assert-in-container.sh`:
  - `npm config get min-release-age` is `1`;
  - the global config file is owned by root and not writable by a non-root session user;
  - a project `.npmrc` with `min-release-age=0` overrides the default;
  - `npm ci` succeeds from a lockfile with a local `file:` dependency.

  Verify with `tests/smoke/smoke.sh` against the built image.
- [x] 1.3 Check the `--registry` precedence by hand. A mounted host `~/.npmrc` without the key leaves `npm config get min-release-age` at `1`; one with `min-release-age=0` prints `0`. Record the result in the PR description.

## 2. Locked installs stay intact

- [ ] 2.1 Add a smoke assertion that `uv` outside a project reports no global `exclude-newer` (`--show-settings`), and that `uv sync --locked` succeeds offline on a no-dependency project fixture. Verify with `tests/smoke/smoke.sh`.

## 3. Documentation

- [x] 3.1 Add a "Runtime package installs" entry to the threat model in `docs/security.md`. It covers:
  - what npm, pnpm and uv refuse by default, and why uv has no cooldown;
  - what still runs (project scripts, approved scripts, the `pnpm dlx` package's own build, uv sdist builds, and `no-build` as the uv refusal setting);
  - that these defaults are not a boundary;
  - the team routes: `--egress-allowlist` enforces, while `--registry` and child-image system config are defaults.

  Link it from the existing runtime code-fetch bullet. Verify that every scenario of "runtime package-install policy documented in the threat model" is covered.
- [x] 3.2 In `docs/auth.md` (Private package registries), note that a forwarded `~/.npmrc` overrides the image's `min-release-age` only when it sets the key. Also note that a feed without publish times may need `min-release-age=0` there. Verify the links with `lychee`.

## 4. Integration

- [ ] 4.1 Run the local checks from CONTRIBUTING.md and `openspec validate runtime-package-manager-hardening --strict`, and confirm both pass.

## Workflow follow-up

- Get the proposal reviewed before implementing: it changes a default for every user.
- Archive the change with `/opsx:archive` and include the synced spec in the PR (`Closes #178`).
