# Proposal

## Why

Teams are moving from the GitHub CLI's OAuth token (`gho_`: no expiry, every org) to short-lived tokens, such as 8-hour GitHub App user tokens kept in 1Password and printed by a host command. `--gh` handles them badly today:

- A failed token command still exports an empty `GH_TOKEN`, and `--gh` then falls back to `gh auth token` without a word. The broad token the engineer meant to avoid reaches the session.
- The sidecar takes the token once, as an environment variable, so a long session loses GitHub at expiry. Renewing for one terminal revokes the previous token in every other session, so this can happen well before the 8 hours are up. The only way out is a restart.
- Nothing says which token a session got, or that its workspaces belong to different orgs that one narrow token can't serve.
- Agent traffic is indistinguishable from the engineer's own in GitHub's audit log.

## What Changes

- **Fail closed on an empty token.** Under `--gh` and `--gh-direct`, a `GH_TOKEN` or `GITHUB_TOKEN` that is set but empty stops the launch with an error, instead of falling back to `gh auth token`.
- **Say which token a session uses.** One stderr line before the session starts: when the token came from the `gh auth token` fallback (broad, non-expiring), and when no token was found at all (no GitHub access). Replaces today's silent skip.
- **Warn on mixed owners.** When the GitHub `origin` owners of the workspaces differ, a warning that one narrow token serves one org (a note when the session is broad).
- **The sidecar reads the token from a file.** The Bearer and Basic header values live on a tmpfs inside the sidecar, written through the container runtime's `exec` from stdin, and Caddy reads them on every request. They leave the sidecar's environment.
- **Per-session org and kind.** `--gh=<org>` names the session's org; without it, the org is the first workspace's GitHub `origin` owner. `--gh=any` marks the session broad, as does the `gh auth token` fallback. Both are recorded as labels on the sidecar.
- **`claude-docker --gh-refresh <org>`.** Reads a new token from stdin and writes it into every running `--gh` session whose org label matches, without a restart. It refuses empty input, skips broad sessions, and reports what it updated. It starts no session.
- **Mark agent traffic.** The sidecar appends ` claude-docker/<version>` to the `User-Agent` of every request it forwards to GitHub.
- Docs: `docs/auth.md` covers short-lived tokens, the `&&` export pattern, refreshing, and one org per narrow session.

No automatic refresh: a host loop would lift an expiring token's bound on an unattended agent, keep a password-manager authorisation alive in the background, and raise prompts nobody triggered.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `gh-auth-proxy`: the token reaches the sidecar as files on a tmpfs instead of its environment; an empty token fails closed and the no-token case is announced instead of silent; sessions carry an org and kind and take a new token through `--gh-refresh`; agent traffic carries a `User-Agent` marker; mixed `origin` owners are warned about.
- `cli-help`: the help output lists `--gh=ORG`, `--gh=any` and `--gh-refresh`.

## Impact

- `run.sh`: argument parsing (`--gh=…`, `--gh-refresh`), token discovery, `start_auth_sidecar` (tmpfs, token write, labels), the gh Caddy site, help text.
- `claude-docker.ps1`: stdin must reach `run.sh` for `--gh-refresh`.
- `docs/auth.md`, `docs/usage.md`.
- Tests: `tests/test_auth_proxy_caddyfile.py`, BATS (`tests/bats/run.bats`), the gh integration harness (`tests/integration/`), `tests/test_windows_host.py`.
- Users whose scripts export an empty `GH_TOKEN` on purpose to get the fallback now get an error. **BREAKING** for that case only; unset the variable instead.
