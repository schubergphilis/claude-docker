## MODIFIED Requirements

### Requirement: Session registry in the shared volume

Unless `--no-session-registry` or `--ephemeral` is passed, the agent container SHALL run a background process as the session user that, every 2 seconds, copies each `*.json` record in `/root/.claude/sessions` whose process is alive, under its own filename, to `/root/.claude/sessions.d/<container-id>/` by write-and-rename, removes copies whose record is gone or dead, and rewrites `.heartbeat.json` there as `{"v":1,"container":"<container-id>","ts":<unix seconds>}`. The process is the record's `pid` field, or a numeric filename when the record has none.

#### Scenario: A live session is listed

- **GIVEN** a session running in container `abc123`
- **WHEN** a reader lists `/root/.claude/sessions.d/*/` within 2 seconds of its start
- **THEN** `abc123/<pid>.json` holds the session's record and `abc123/.heartbeat.json` is less than 10 seconds old

#### Scenario: A record not named by PID

- **GIVEN** a record `/root/.claude/sessions/<session-id>.json` whose `pid` field is a live process
- **WHEN** the registry runs a pass
- **THEN** `/root/.claude/sessions.d/<container-id>/<session-id>.json` holds a copy of it

#### Scenario: Opting out

- **WHEN** the user runs `claude-docker --no-session-registry ~/repo`
- **THEN** nothing is written under `/root/.claude/sessions.d/`
