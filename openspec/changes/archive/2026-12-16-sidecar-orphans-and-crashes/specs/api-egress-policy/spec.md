## ADDED Requirements

### Requirement: Orphaned egress proxies are reaped

The startup prune SHALL remove a running `claude-egress-proxy-*` container under the auth-proxy sidecar's orphan rule: nothing but session sidecars attached to its networks, and its `run.sh` no longer running on this host or, if started from another host, over 30 minutes old. The proxy SHALL carry the same owner and start-time labels.

#### Scenario: Proxy of a killed session is removed

- **GIVEN** a running `claude-egress-proxy-<id>` whose `run.sh` on this host was killed and whose agent container is gone
- **WHEN** `run.sh` starts
- **THEN** that proxy is removed

### Requirement: An egress proxy exit during the session is reported

While the agent container runs, an exit of the `--egress-lock` proxy SHALL be reported on stderr. When the session ends with the proxy stopped, its exit code and last log lines SHALL be printed before the proxy is removed.

#### Scenario: Proxy crash is reported

- **GIVEN** an `--egress-lock` session whose proxy exits mid-session
- **WHEN** the proxy stops
- **THEN** the terminal shows that the egress proxy stopped and outbound connections now fail
