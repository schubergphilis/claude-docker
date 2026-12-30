## 1. --npm-cooldown

- [x] 1.1 `run.sh`: parse the flag, document it in `--help`, pass `CLAUDE_DOCKER_NPM_COOLDOWN=1` and tag the session `npm-cooldown`.
- [x] 1.2 `entrypoint.sh`: append `min-release-age=1` to `/usr/etc/npmrc` unless it sets the key already; fail the start if it can't.
- [x] 1.3 BATS tests for both, and smoke assertions with and without the flag; add the opt-in to a CI cell.

## 2. Documentation

- [x] 2.1 "Runtime package installs" in the threat model in `docs/security.md`.
- [x] 2.2 The flag in the Session flags table in `docs/usage.md`.
