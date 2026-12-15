## 1. Implementation

- [x] 1.1 `session-registry.sh`: copy any `*.json` record; PID from the `pid` field, a numeric filename as fallback
- [x] 1.2 `entrypoint.sh`: the resume guard reads every `*.json` record
- [x] 1.3 `docs/usage.md`: copies keep Claude Code's own filename

## 2. Verification

- [x] 2.1 BATS: a record named by session ID is copied and guarded; the `pid` field wins over the filename; a string `pid` is accepted
- [x] 2.2 `bats tests/bats` and shellcheck pass locally
