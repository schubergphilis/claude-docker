## ADDED Requirements

### Requirement: A stopped sidecar is kept while its session is open

At startup `run.sh` SHALL remove a stopped `claude-auth-proxy-*` container only when no container other than a session sidecar is attached to its networks. It SHALL keep one when that cannot be determined. The owner label SHALL NOT be used for stopped containers.

#### Scenario: Crashed sidecar of an open session is kept

- **GIVEN** a stopped `claude-auth-proxy-<id>` whose agent container is still attached to its network
- **WHEN** another `run.sh` starts
- **THEN** that sidecar is kept
- **AND** its exit code and last log lines are printed when its own session ends
