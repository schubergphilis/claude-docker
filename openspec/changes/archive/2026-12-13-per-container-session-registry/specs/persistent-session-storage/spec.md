## ADDED Requirements

### Requirement: Per-container session records

`run.sh` SHALL mount a tmpfs with mode 0700 at `/root/.claude/sessions` in every agent container, including under `--ephemeral`, so Claude Code's per-session records and messaging keys stay private to the container and never reach the `claude-code-home` volume.

#### Scenario: Two containers with the same PID

- **GIVEN** two concurrent sessions whose `claude` processes have the same PID in their own containers
- **WHEN** one session exits
- **THEN** the other session's `/root/.claude/sessions/<pid>.json` still exists

### Requirement: Session registry in the shared volume

Unless `--no-session-registry` or `--ephemeral` is passed, the agent container SHALL run a background process as the session user that, every 2 seconds, copies each `<pid>.json` record whose process is alive from `/root/.claude/sessions` to `/root/.claude/sessions.d/<container-id>/` by write-and-rename, removes copies whose record is gone or dead, and rewrites `.heartbeat.json` there as `{"v":1,"container":"<container-id>","ts":<unix seconds>}`.

#### Scenario: A live session is listed

- **GIVEN** a session running in container `abc123`
- **WHEN** a reader lists `/root/.claude/sessions.d/*/` within 2 seconds of its start
- **THEN** `abc123/<pid>.json` holds the session's record and `abc123/.heartbeat.json` is less than 10 seconds old

#### Scenario: Opting out

- **WHEN** the user runs `claude-docker --no-session-registry ~/repo`
- **THEN** nothing is written under `/root/.claude/sessions.d/`

### Requirement: Session registry expires dead containers

Readers SHALL treat a registry directory whose heartbeat is more than 10 seconds old as gone. When the registry process starts, it SHALL delete sibling directories whose heartbeat is more than 60 seconds old, or that have none and were last modified more than 60 seconds ago.

#### Scenario: A container that died is cleaned up

- **GIVEN** a registry directory whose heartbeat is 5 minutes old
- **WHEN** a new agent container starts with the registry on
- **THEN** that directory is deleted

### Requirement: Resume guard across containers

Before starting the session, the entrypoint SHALL exit non-zero, with a message naming the other container, when the claude flags include `--continue` (or `-c`) and a live registry record from another container has the same working directory, or include `--resume <session-id>` (or `-r`) and a live registry record from another container has that session ID. A record is live when its directory's heartbeat is at most 10 seconds old.

#### Scenario: Continue while the conversation is live elsewhere

- **GIVEN** a live session in another container with working directory `/workspaces/repo`
- **WHEN** the user runs `claude-docker ~/repo -- --continue`
- **THEN** the container exits non-zero before claude starts, naming the other container

#### Scenario: Resume by ID while live elsewhere

- **GIVEN** a live session with ID `0b4e…` in another container
- **WHEN** the user runs `claude-docker ~/repo -- --resume 0b4e…`
- **THEN** the container exits non-zero before claude starts

### Requirement: Resume guard exceptions

The resume guard SHALL be skipped when the claude flags include `--fork-session`, under `--no-session-registry` or `--ephemeral`, and when `CLAUDE_DOCKER_ALLOW_SHARED_SESSION=1` is set on the host.

#### Scenario: Override

- **GIVEN** a live session in another container with working directory `/workspaces/repo`
- **WHEN** the user runs `CLAUDE_DOCKER_ALLOW_SHARED_SESSION=1 claude-docker ~/repo -- --continue`
- **THEN** claude starts

#### Scenario: Forking is allowed

- **GIVEN** the same live session
- **WHEN** the user runs `claude-docker ~/repo -- --continue --fork-session`
- **THEN** claude starts

#### Scenario: Another host user's session is not seen

- **GIVEN** a live session in a container run by a different host user on the same volume, whose registry directory this container can't read
- **WHEN** the user runs `claude-docker ~/repo -- --continue`
- **THEN** claude starts: the guard assumes one host user per volume
