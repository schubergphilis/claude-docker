## Why

Claude Code keeps one record per running session in `~/.claude/sessions/<pid>.json`.
Every container mounts the same `claude-code-home` volume there, and PIDs come
from each container's own PID namespace, so two live sessions often share a
filename. They overwrite each other's record, and when one exits it deletes the
other's. Records from containers that died uncleanly are never removed, because
Claude Code turns its dead-record sweep off in containers (#306).

Claude Code reads other sessions' records to avoid resuming a conversation that
is live elsewhere. Across containers that guard is already unreliable, and it
has failed in practice: a second container ran `--continue`, picked a
conversation still live in another container, and the two writers truncated
its transcript.

## What Changes

- `~/.claude/sessions` becomes a per-container tmpfs (mode 0700), also under
  `--ephemeral`. Records, and the `.key` peer-messaging tokens beside them, no
  longer reach the shared volume.
- claude-docker keeps its own session registry in the volume: a background
  loop in the container, running as the session user, copies the live
  `<pid>.json` records every 2 seconds to `~/.claude/sessions.d/<container-id>/`
  with a `.heartbeat.json` (`{"v":1,"container":…,"ts":…}`). It skips records
  whose process is gone. At start it deletes sibling directories whose
  heartbeat is over 60 seconds old. Readers treat a directory whose heartbeat
  is over 10 seconds old as gone. The format is internal and best-effort,
  documented for reading only.
- Before starting claude, the entrypoint refuses `-- --continue` when a live
  registry record has the same working directory, and `-- --resume <id>` when
  one has that session ID. `--fork-session` skips the check.
  `CLAUDE_DOCKER_ALLOW_SHARED_SESSION=1` overrides it.
- `--no-session-registry` turns the registry off, and with it the guard.
  Not offered under `--ephemeral`, which has no volume to keep it in.

## Capabilities

### Modified Capabilities

- `persistent-session-storage`: ADDED *Per-container session records*,
  *Session registry in the shared volume*, *Session registry expires dead containers*, *Resume guard across containers*, *Resume guard exceptions*.

## Impact

- `run.sh` (`build_volume_mounts`, flag parsing, help), `entrypoint.sh`,
  new `session-registry.sh` in the image, `Dockerfile`, `tests/bats`,
  `docs/usage.md`, `docs/security.md`.
- Session names can repeat across containers, and cross-container peer
  messaging stays unavailable (its sockets were already container-local).
- `--resume` without an ID opens a picker, which the guard can't check. Two
  containers starting at the same moment can both pass it.
- Records in the volume's old `sessions/` directory are hidden under the
  tmpfs and no longer read by anything.
