## 1. Spec

- [x] 1.1 ADDED `gh-auth-proxy` *Orphaned sidecars are reaped*
- [x] 1.2 ADDED `gh-auth-proxy` *A sidecar exit during the session is reported*
- [x] 1.3 ADDED `api-egress-policy` *Orphaned egress proxies are reaped* and *An egress proxy exit during the session is reported*
- [x] 1.4 `openspec validate sidecar-orphans-and-crashes --strict` passes

## 2. Wrapper

- [x] 2.1 `start_auth_sidecar` / `start_egress_sidecar`: `claude-docker.started` and `claude-docker.owner` (host, PID namespace, PID) labels; `claude-docker.log` on the egress proxy
- [x] 2.2 `prune_stale_auth_proxy`: reap running labelled sidecars with nothing else attached whose owner is dead (same host and PID namespace) or that are past the grace (elsewhere); save an orphaned egress proxy's log first, keep it if that fails
- [x] 2.3 `watch_sidecars` before `run_container`: one-line notice when a sidecar exits; the EXIT trap stops the watchers, then reports the exit code and last log lines before removal

## 3. Docs

- [x] 3.1 `docs/auth.md`: orphan reaping, mid-session crash behaviour, manual cleanup commands

## 4. Verification

- [x] 4.1 BATS: reap on dead owner; keep on live owner, attached agent, unlabelled, young foreign or other-namespace sidecar; reap old foreign one; egress log saved before removal, kept on failure; labels on `run`; crash report and no report for a running sidecar; EXIT trap kills watchers first and reports before removal
- [x] 4.2 `bats tests/bats/run.bats` passes; `shellcheck run.sh` clean
