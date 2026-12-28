## ADDED Requirements

### Requirement: Help output describes --audio

The help output SHALL list `--audio` among the wrapper flags, with a description stating that it needs WSL2 with WSLg and that the session can then record from the microphone.

#### Scenario: --audio documented

- **WHEN** user runs `claude-docker --help`
- **THEN** the output contains `--audio`, followed on the same or next lines by a description naming WSLg and the microphone
