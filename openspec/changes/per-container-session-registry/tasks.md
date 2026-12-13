## 1. Spec

- [x] 1.1 ADDED `persistent-session-storage` *Per-container session records*, *Session registry in the shared volume*, *Session registry expires dead containers*, *Resume guard across containers*, *Resume guard exceptions*
- [x] 1.2 `openspec validate per-container-session-registry --strict` passes

## 2. Wrapper, entrypoint and image

- [x] 2.1 `run.sh`: tmpfs at `/root/.claude/sessions` (also under `--ephemeral`); `--no-session-registry` flag and help; `CLAUDE_DOCKER_SESSION_REGISTRY` and `CLAUDE_DOCKER_RESUME_GUARD` env; `CLAUDE_DOCKER_ALLOW_SHARED_SESSION` override
- [x] 2.2 `session-registry.sh`: prune, copy loop, heartbeat; installed by the `Dockerfile`
- [x] 2.3 `entrypoint.sh`: resume guard before the drop; start the registry as the session user

## 3. Docs

- [x] 3.1 `docs/usage.md`: concurrent sessions, the registry format, the guard and its override
- [x] 3.2 `docs/security.md`: the `.key` tokens no longer persist in the volume

## 4. Verification

- [x] 4.1 BATS: run.sh mounts and env per flag; guard refuses/allows; registry copies, skips dead PIDs, prunes stale dirs, writes the heartbeat
- [x] 4.2 `bats tests/bats`, unittest suite and shellcheck pass locally
- [x] 4.3 End-to-end smoke `tests/smoke/session-registry.sh` (several containers via the real run.sh: records, registry, guard, opt-outs, pruning), in CI for the host UID and root
- [ ] 4.4 Image build, smoke cells and the registry smoke pass on a real engine: not run yet, no container engine in the dev container
