## Why

The session registry (#306) only copied records named `<pid>.json` and took the PID from the filename; the resume guard only read `[0-9]*.json`. Claude Code's record naming is internal, and upstream proposes naming records by session ID (anthropics/claude-code#108495). After such a rename the registry would publish nothing and the guard would protect nothing, silently.

## What Changes

- The registry copies any `*.json` record in `~/.claude/sessions`, keeps Claude Code's own filename, and takes the PID for its liveness check from the record's `pid` field (a numeric filename is the fallback).
- The resume guard reads every `*.json` record in a registry directory.

## Impact

- `session-registry.sh`, `entrypoint.sh` (`resume_guard`), `docs/usage.md`.
- Spec: `persistent-session-storage`, requirement "Session registry in the shared volume".
