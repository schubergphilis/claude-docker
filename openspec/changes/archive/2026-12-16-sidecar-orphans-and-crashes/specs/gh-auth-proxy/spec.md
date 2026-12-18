## ADDED Requirements

### Requirement: Orphaned sidecars are reaped

At startup `run.sh` SHALL remove a running `claude-auth-proxy-*` container whose session is gone: no container other than a session sidecar is attached to its networks, and either its `run.sh` is no longer running in this host's PID namespace, or it was started from another host or PID namespace and is over 30 minutes old. Owner and start time come from labels `run.sh` sets on the sidecar. A sidecar without them, or one that is only old, SHALL NOT be removed.

#### Scenario: Sidecar of a killed session is removed

- **GIVEN** a running `claude-auth-proxy-<id>` whose `run.sh` on this host was killed and whose agent container is gone
- **WHEN** `run.sh` starts
- **THEN** that sidecar is removed

#### Scenario: Live long-running session is spared

- **GIVEN** a running `claude-auth-proxy-<id>` started days ago whose agent container is still attached to its network
- **WHEN** `run.sh` starts
- **THEN** that sidecar keeps running

#### Scenario: Session still starting is spared

- **GIVEN** a running `claude-auth-proxy-<id>` with no agent attached yet, whose `run.sh` on this host is still running
- **WHEN** another `run.sh` starts
- **THEN** that sidecar keeps running

#### Scenario: A PID from another namespace is not trusted

- **GIVEN** a running `claude-auth-proxy-<id>` with no agent attached yet, started 2 minutes ago by `run.sh` in another WSL distro on the same Windows machine (same host name, separate PIDs)
- **WHEN** `run.sh` starts
- **THEN** that sidecar keeps running

### Requirement: A sidecar exit during the session is reported

While the agent container runs, `run.sh` SHALL watch the auth-proxy sidecar and, if it exits, print one line to stderr naming the sidecar and the services that stop working. When the session ends with the sidecar no longer running, `run.sh` SHALL print its exit code and last log lines before the EXIT trap removes it. `run.sh` SHALL NOT restart the sidecar.

#### Scenario: Crash is named, not just connection refused

- **GIVEN** a `claude-docker --gh` session whose sidecar exits mid-session
- **WHEN** the sidecar stops
- **THEN** the terminal shows that the auth-proxy sidecar stopped and GitHub access through it now fails
- **AND** at session end the sidecar's exit code and last log lines are printed
