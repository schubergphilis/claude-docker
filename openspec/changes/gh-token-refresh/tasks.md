# Tasks

Commits follow the groups: 1 → 2 → 3 → 4. Each group carries its own tests and docs.

## 1. Fail closed on an empty token

- [x] 1.1 In `validate_opts`, under `--gh`, `--gh=…` and `--gh-direct`, exit non-zero when `GH_TOKEN` or `GITHUB_TOKEN` is set but empty, naming the variable, before any container exists. Verify with BATS cases in `tests/bats/run.bats`: an empty `GH_TOKEN` exits 1 and a stub `gh` on PATH is never called; an empty `GITHUB_TOKEN` alongside a non-empty `GH_TOKEN` also exits 1; an unset pair still reaches the `gh auth token` stub.
- [x] 1.2 Document it in `docs/auth.md` (GitHub section): the `GH_TOKEN=$(cmd) && export GH_TOKEN` pattern and why. Note in the PR description that an intentionally empty export now errors (BREAKING for that case). Verify that `lychee` passes on `docs/auth.md`.

## 2. Say which token, warn on mixed owners

- [x] 2.1 Record the token source in `discover_tokens` (`env`, `gh-cli`, `none`). Print one stderr line before launch for `gh-cli` (the broad, non-expiring GitHub CLI token) and for `none` (no GitHub access). Verify with BATS: each case prints exactly its line, and an exported token prints neither.
- [x] 2.2 Add a helper that returns the GitHub owner of a workspace's `origin` (https, scp-style and `ssh://` forms, host compared case-insensitively, owner lowercased, empty for non-GitHub remotes), reading the config as the `--glab` discovery does. Verify with BATS cases for each URL form, a GitLab remote, and a workspace without `.git`.
- [x] 2.3 Warn on stderr when the GitHub owners across workspaces differ: "warning" for a narrow session, "note" for a broad one. Verify with BATS: two owners warn, one owner is silent, and non-GitHub workspaces are ignored.
- [x] 2.4 Document the token-source lines and the one-org-per-narrow-session rule in `docs/auth.md`. Verify with `lychee`.

## 3. User-Agent marker

- [x] 3.1 Derive `CLAUDE_DOCKER_UA_VERSION` from the `vX.Y.Z` tag of `CLAUDE_DOCKER_IMAGE` (with or without `@sha256:`), else `dev`. Add `header_up User-Agent "{http.request.header.User-Agent} claude-docker/{$CLAUDE_DOCKER_UA_VERSION}"` to every gh `reverse_proxy`, the release-asset `HEAD` handle included. Verify with `tests/test_auth_proxy_caddyfile.py`: every gh `reverse_proxy` carries the line. Add a unit check of the version derivation for a tag, a tag plus digest, and a local tag.
- [x] 3.2 Verify in `tests/integration/gh-proxy-integration.sh` that the mock upstream sees `User-Agent` ending in ` claude-docker/dev` on an api, a git and an uploads request.
- [x] 3.3 Document the marker in `docs/auth.md` (what it's for: telling agent traffic apart in the audit log). Verify with `lychee`.

## 4. Token from tmpfs, org and kind, `--gh-refresh`

- [x] 4.1 Change the gh Caddy sites to `{file./run/claude-docker-gh/bearer}` / `{file./run/claude-docker-gh/basic}`. Drop `GH_PROXY_BEARER` / `GH_PROXY_BASIC` from the sidecar env. Verify with `tests/test_auth_proxy_caddyfile.py` (no `{env.GH_PROXY_BEARER}` / `{env.GH_PROXY_BASIC}` left; every injecting gh handle uses the files) and by `grep -n GH_PROXY_B run.sh` showing no `-e` for them.
- [x] 4.2 Give the sidecar `--tmpfs /run/claude-docker-gh:mode=0700,size=64k` when the gh site is active. Add a helper that validates a token (decision 2), computes both header values and writes them by `exec -i … sh -c 'umask 077; cat > f.new && mv f.new f'`. Call it at start, after `run -d` and before readiness completes, with a failed write treated as a startup failure. Verify with the integration harness: authenticated requests still pass, `inspect` of the sidecar shows no token in `Config.Env` or `Args`, and a proxy image without `sh` fails startup with teardown.
- [x] 4.3 Parse `--gh=<org>` (sets `WITH_GH`) and `--gh=any`. Reject `--gh=` and `--gh=…` combined with `--gh-direct`. Derive the org (explicit, else the first workspace's GitHub owner via 2.2) and the kind (`broad` for `any` or source `gh-cli`, else `narrow`). Set the sidecar labels `io.github.schubergphilis.claude-docker.gh-org`, `…gh-kind` and `…gh-workspace`. Verify with BATS for parsing and derivation, and with the integration harness that `inspect` shows the labels.
- [x] 4.4 Implement the `--gh-refresh <org>` / `--gh-refresh=<org>` mode. It must be alone, run after runtime detection, create no stage, read stdin to EOF, validate, find sidecars by label, write the narrow ones, report updated and skipped sessions, and exit as in design decision 6. Verify with the integration harness: two `acme` sessions and one `other` session, where the refresh changes the token the mock sees for both `acme` sessions only, with no restart (`RestartCount` and `StartedAt` unchanged); empty input exits 1 and changes nothing; a broad session is skipped and reported; no match exits 1; the token is absent from `ps` output during the refresh.
- [x] 4.5 In `claude-docker.ps1`, forward `$input` to bash only when `$MyInvocation.ExpectingInput`. Verify with a `tests/test_windows_host.py` case (piped input reaches `run.sh`'s stdin, and an interactive launch is unchanged), and by hand on Windows if available, or say in the PR that it wasn't.
- [x] 4.6 Help text: `--gh=ORG`, `--gh=any`, `--gh-refresh` per the `cli-help` delta. Verify with the existing help test, extended for the new flags and the `--gh-refresh` stdin wording.
- [x] 4.7 Docs: `docs/auth.md` gets a "Short-lived tokens" section (the `&&` export, `--gh=<org>` / `--gh=any`, `--gh-refresh` with a generic `my-token-command` example (no internal tool names), refresh on 401, the proxy-image `sh` requirement, `--gh-direct` not refreshable). Also update `docs/usage.md` and `docs/security.md` (token no longer in the sidecar env). Verify with `lychee` and `grep -rn 'GH_PROXY_BEARER' docs` returning nothing.

## 5. Integration checks

- [ ] 5.1 Run the local checks from CONTRIBUTING.md (shellcheck, hadolint, `python3 -m unittest discover -s tests`, `bats tests/bats`, the smoke cell) and `openspec validate gh-token-refresh --strict`. All must pass; any check that can't run in this environment is named in the PR description.
- [ ] 5.2 A manual run on a host with real Docker and a real token: start a `--gh=<org>` session, revoke or replace the token, refresh, and confirm `gh api /user` works again in the same conversation. Record the result in the PR description.

## Workflow follow-up

- Archive the change (`/opsx:archive`) once the PR is approved, so `openspec/specs/` syncs, and include the archive in the PR.
- `auth-proxy-glab-api` also modifies `gh-auth-proxy` (different requirements). Whichever archives second re-checks its delta against the synced spec.
- After release: tell the gatekeeper side (plan-v2 A5) and comment on #290 (plan-v2 D).
