## Why

The startup prune removed every stopped `claude-*-proxy-*` container
unconditionally. A sidecar that crashes in a session that is still open is a
stopped container, so any other `run.sh` start deleted it. The crash report
promised at session end then found nothing, and an `--egress-lock` proxy's
log, the session's egress evidence, was lost (review of #317).

## What Changes

- A stopped sidecar is removed only when no container other than a session
  sidecar is attached to its networks, and kept when that lookup fails. The
  owner PID is not used: stopped containers survive reboots, after which
  PIDs are reused.
- A stopped `claude-egress-proxy-*` with a `claude-docker.log` label has its
  log saved first, as for a running orphan, and is kept when that fails.
  This also covers a host reboot or engine restart, which stops the proxy
  and kills `run.sh` at once.
- Stopped sidecars without labels (older versions) are still removed once
  nothing is attached.

## Impact

- `run.sh`: `prune_stale_auth_proxy` calls `remove_stopped_sidecar`; the
  attachment lookup is shared with `reap_orphaned_sidecars`.
- Specs: `gh-auth-proxy` (added requirement), `api-egress-policy` (prune
  sentence of the fail-closed lifecycle, added requirement).
- `docs/auth.md`: leftover sidecars section.
