## MODIFIED Requirements

### Requirement: Fail-closed lifecycle

The internal network, the outbound network and the proxy sidecar SHALL be named per session (`claude-egress-<id>`, `claude-egress-out-<id>`, `claude-egress-proxy-<id>`) and removed by the EXIT trap, which SHALL be installed before any of them is created. Failure to build the proxy image, to create either network, to start the proxy, or to detect it accepting connections within 15 seconds, or the proxy exiting during startup, SHALL abort the session before the agent container starts. It SHALL never fall back to unfiltered egress.

#### Scenario: Proxy fails to start

- **WHEN** the proxy sidecar exits during startup
- **THEN** `run.sh` exits non-zero, prints the proxy's last log lines, and never starts the agent container

#### Scenario: Teardown

- **WHEN** an `--egress-lock` session exits
- **THEN** no `claude-egress-*` container or network from that session remains

## ADDED Requirements

### Requirement: A stopped egress proxy is kept while its session is open

The startup prune SHALL remove unused `claude-egress-*` networks. It SHALL remove a stopped `claude-egress-proxy-*` container only when no container other than a session sidecar is attached to its networks, and SHALL keep it when that cannot be determined. A labelled proxy's log SHALL be saved first, as for an orphaned proxy; one whose log can't be saved SHALL be kept.

#### Scenario: Crashed proxy of an open session is kept

- **GIVEN** a stopped `claude-egress-proxy-<id>` whose agent container is still attached to its network
- **WHEN** another `run.sh` starts
- **THEN** that proxy is kept, and its log is saved when its own session ends

#### Scenario: Stopped proxy of an ended session is removed

- **GIVEN** a stopped `claude-egress-proxy-<id>` with no agent attached, left by a host reboot
- **WHEN** `run.sh` starts
- **THEN** its log is saved as `<start>-<id>.log` in the egress log directory
- **AND** that proxy is removed
