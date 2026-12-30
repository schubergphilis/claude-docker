# Spec Delta

## ADDED Requirements

### Requirement: Help lists the banner switch

The help output SHALL describe the `CLAUDE_DOCKER_NO_BANNER` environment variable.

#### Scenario: The variable is listed

- **WHEN** user runs `claude-docker --help`
- **THEN** the output names `CLAUDE_DOCKER_NO_BANNER` and says it turns the startup banner off
