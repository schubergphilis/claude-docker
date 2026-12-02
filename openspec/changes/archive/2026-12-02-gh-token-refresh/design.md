# Design

## Context

See proposal.md for the motivation. Today `discover_tokens` picks `GH_TOKEN`, else `GITHUB_TOKEN`, else `gh auth token`, testing each with `${VAR:-}`, so an empty export falls through. `start_auth_sidecar` computes `GH_PROXY_BEARER` / `GH_PROXY_BASIC` on the host and passes them to the sidecar by name (`-e NAME`). The gh Caddy sites read them with `{env.…}`, fixed for the container's life. Caddy runs with `admin off`, so there is no reload path.

A test on the pinned image (`caddy:2.11.4@sha256:844f…`, with the sidecar's `--cap-drop ALL`, `no-new-privileges` and read-only Caddyfile) showed that a `header_up Authorization "{file./run/…}"` placeholder is read on **every request**. Replacing the file by an atomic `mv` through `docker exec -i` was used on the next request, with no restart or reload. A trailing newline is trimmed. A missing file yields an empty header and an error line naming the path, not the content.

## Goals / Non-Goals

**Goals:**
- One code path for the token at start and on refresh.
- No secret in the sidecar's environment, any argv, or on the host disk, at any point.
- `--gh-refresh` needs nothing running beyond the sessions themselves: no daemon, no socket, no host loop.

**Non-Goals:**
- Automatic refresh (see proposal.md).
- Per-request routing of several tokens in one session. GraphQL bodies carry no owner (`submitPullRequestReview` takes only a node ID), so a mixed-org narrow session can't be made to work in the proxy.
- `--glab` / `--api` token refresh. The mechanism carries over, but it's out of scope here.
- `--gh-direct` sessions: they have no sidecar, so `--gh-refresh` can't reach them.

## Decisions

**1. Token files on a sidecar tmpfs, read by `{file.*}`.**
- The sidecar gets `--tmpfs /run/claude-docker-gh:mode=0700,size=64k`.
- The gh sites read `{file./run/claude-docker-gh/bearer}` and `{file./run/claude-docker-gh/basic}`, which hold the complete header values (`Bearer …`, `Basic …`).
- The values are computed on the host, as today, and written with `$RUNTIME exec -i <sidecar> sh -c 'umask 077; cat > f.new && mv f.new f'`, the secret on stdin.
- At start the write happens once the readiness wait has succeeded, so a Caddy that exits on a bad config is still reported as itself, and before the agent container starts. A failed write is a startup failure (teardown, actionable error), like a missing CA.
- On Git Bash, `--gh-refresh` turns off MSYS argv conversion as a session launch does (`detect_msys`), so the sidecar-side path in the `exec` argv stays verbatim.
- A narrow session started with an exported token but without an org (no `github.com` origin, no `--gh=ORG`) gets a note at start that `--gh-refresh` can't reach it.

Alternatives considered:
- `{env.…}` (today): frozen.
- The admin API on a socket: it reopens the control surface that `admin off` closes, and a reload restarts listeners.
- A bind-mounted host file: puts the token on the host disk.
- `docker cp` from stdin: it doesn't write into tmpfs mounts.

The cost is that the proxy image needs `sh`, `cat` and `mv`. The pinned image has them; `CLAUDE_DOCKER_PROXY_IMAGE` overrides must too, which the docs will say.

**2. Validate the token's characters.** At start and in `--gh-refresh`, after stripping one trailing `\n` and any `\r` (PowerShell pipes CRLF), the token must be non-empty printable ASCII with no spaces (`[!-~]+`). Anything else is refused. This keeps a pasted multi-line value out of a header file.

**3. Empty means error; unset means fallback.**
- `validate_opts` checks `${GH_TOKEN+set}` / `${GITHUB_TOKEN+set}` against emptiness under `--gh`, `--gh=…` and `--gh-direct`, before any container exists.
- One set-but-empty variable is an error even when the other holds a token. "I exported it and it came out empty" is the failure to catch, and a fall-through to the other variable hides it as well.

**4. Token source lines.**
- `discover_tokens` records the source as `env`, `gh-cli` or `none`.
- The `gh-cli` and `none` lines are printed with the other pre-launch notices on stderr, before `docker run -it`, so the TUI is untouched.

**5. Org and kind as sidecar labels.**
- Two labels on the sidecar: `io.github.schubergphilis.claude-docker.gh-org` (lowercased owner, possibly empty) and `…gh-kind` (`narrow` | `broad`), plus `…gh-workspace` (the first workspace's base name) for the refresh report.
- Labels are not secret and are visible to anyone who can already `exec` into the sidecar.
- Org from origin reuses the `--glab` approach: the common git dir's `config`, read through `cat_nofollow`, then `git config --file - --get remote.origin.url`. A new helper parses `https://github.com/O/…`, `git@github.com:O/…` and `ssh://git@github.com/O/…` (host compared case-insensitively). The same helper feeds the mixed-owner check over every workspace.

**6. `--gh-refresh <org>` is a separate mode.**
- `parse_args` accepts `--gh-refresh <org>` and `--gh-refresh=<org>`. Combined with any other flag or a workspace, it's a usage error.
- The mode runs after runtime detection and before staging, so it creates nothing.
- It reads stdin to EOF, then validates as in decision 2.
- It lists sidecars with `$RUNTIME ps --filter label=…gh-org=<org>` and splits them by kind.
- It writes both files into each narrow one, as at start. Broad ones are reported as skipped.
- It exits 0 when at least one session was updated and none failed. Otherwise it exits 1 and names each failure.

**7. Windows launcher forwards piped input.** `claude-docker.ps1` passes `$input` to bash only when `$MyInvocation.ExpectingInput` is true. An interactive launch keeps the console as stdin, which the TUI needs.

**8. User-Agent marker.**
- Every gh `reverse_proxy` gets `header_up User-Agent "{http.request.header.User-Agent} claude-docker/{$CLAUDE_DOCKER_UA_VERSION}"`. That includes the release-asset `HEAD` handle, which deletes only `Authorization`.
- The version is the `vX.Y.Z` tag of `CLAUDE_DOCKER_IMAGE` (with or without an `@sha256:` suffix). Otherwise it is `dev`.
- It's a non-secret value, so it is passed as env at config load.

## Risks / Trade-offs

- [Caddy changes `{file.*}` semantics in a pin bump] → An integration case asserts a token change between two requests. A pin bump that breaks it fails CI.
- [A refresh with the wrong org's token] → The sessions get 401/404 until the next correct refresh. It can't widen access, and the report names what was updated.
- [A refresh races a session's own start write] → The start write may land last and restore the older token. The window is under a second, and a second refresh fixes it. Not worth locking.
- [Anyone with access to the container runtime can `exec` into the sidecar and read the token] → Unchanged in substance: today `inspect` shows it in the env, and after this change it doesn't.
- [Breaking: an empty exported `GH_TOKEN` used to fall back] → Called out in the release notes. Unsetting the variable restores the fallback.
- [The sidecar's error log on a missing file names the path] → No secret in it.

## Migration Plan

Nothing to migrate. Sessions started by an older `run.sh` have no labels and env-based tokens, so `--gh-refresh` doesn't see them. They end as before. Rolling back is reverting the release.
