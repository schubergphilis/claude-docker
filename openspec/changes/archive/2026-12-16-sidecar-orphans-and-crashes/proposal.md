## Why

The startup prune removes only *stopped* `claude-auth-proxy-*` and
`claude-egress-proxy-*` containers, so it can never cut off a concurrent
live session. A `run.sh` that is hard-killed (SIGKILL, a closed terminal
whose shell is killed, a crashed host shell) never runs its EXIT trap, so
its auth-proxy sidecar keeps running indefinitely, holding the real GitHub,
GitLab and model-endpoint credentials (#9, point 1).

A sidecar that crashes mid-session fails confusingly: `gh`, `glab`, `git` or
Claude Code get `connection refused`, because `--add-host` still points at
the dead address, while `gh` believes it is authenticated. Nothing says the
sidecar is the cause (#9, point 2).

## What Changes

- Both sidecars get two labels at `run` time: `claude-docker.started` (Unix
  seconds) and `claude-docker.owner` (`<uname -n>:<PID namespace>:<run.sh
  PID>`). The namespace key matters on Windows: WSL2 distros and Git Bash
  all report the Windows host name but have separate PID spaces. The egress
  proxy also gets `claude-docker.log`, its session's evidence base name.
- The startup prune also removes a **running** labelled sidecar when its
  session is gone: no container other than a session sidecar is attached to
  any of its networks, **and** either its owner `run.sh` is in this host's
  PID namespace and no longer running, or (owner elsewhere) it started over
  30 minutes ago. An egress proxy's log is saved first; one whose log can't
  be saved is kept. Age alone is never enough: sessions run for days. Attachment alone is
  not enough either: the agent joins last, after image pulls and the egress
  image build. Unlabelled sidecars (older versions) stay manual.
- While the agent container runs, `run.sh` watches each sidecar
  (`<runtime> wait`). If one exits, it prints one line to the terminal
  saying which one stopped and what now fails. When the session ends, it
  prints the sidecar's exit code and last log lines before teardown removes
  it.
- No `--restart` policy: a restarted container is not guaranteed its old
  address on the session network, and the agent's `--add-host` entries
  would then point nowhere, giving the same failure with less signal.
- Docs: the mid-session failure mode and the manual cleanup commands.

## Capabilities

### Modified Capabilities

- `gh-auth-proxy`: ADDED *Orphaned sidecars are reaped* and *A sidecar
  exit during the session is reported*.
- `api-egress-policy`: ADDED *Orphaned egress proxies are reaped* and *An
  egress proxy exit during the session is reported*.

## Impact

- `run.sh` (`prune_stale_auth_proxy`, `start_auth_sidecar`,
  `start_egress_sidecar`, `create_stage` EXIT trap, `main`),
  `tests/bats/run.bats`, `docs/auth.md`.
- A sidecar of a session that is still starting on another host sharing the
  engine (remote `DOCKER_HOST`) is safe for 30 minutes; a start slower than
  that would lose it and fail with `connection refused`.
