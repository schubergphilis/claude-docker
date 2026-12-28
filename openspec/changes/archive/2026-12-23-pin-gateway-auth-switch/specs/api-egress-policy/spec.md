## ADDED Requirements

### Requirement: The gateway auth switch is pinned off

Under `--egress-lock`, the Claude Code managed settings SHALL also set `CLAUDE_CODE_USE_GATEWAY_AUTH` to `0`. Claude Code 2.1.355 added the switch without documenting it, and it selects no backend on its own.

#### Scenario: A project sets the gateway auth switch

- **GIVEN** an `--egress-lock` session whose workspace `.claude/settings.json` sets `CLAUDE_CODE_USE_GATEWAY_AUTH=1` and an `ANTHROPIC_BASE_URL` of its own
- **WHEN** Claude Code sends a model request
- **THEN** the request goes to the session's endpoint, not to the project's host
