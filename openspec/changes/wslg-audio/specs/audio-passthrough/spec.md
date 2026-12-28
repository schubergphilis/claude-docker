## ADDED Requirements

### Requirement: Audio is opt-in

`run.sh` SHALL mount no audio server socket and set no `PULSE_SERVER` unless `--audio` is given.

#### Scenario: Default session

- **WHEN** user runs `claude-docker ~/repo`
- **THEN** the `docker run` arguments contain no mount of `/mnt/wslg/PulseServer` and no `PULSE_SERVER`

### Requirement: --audio mounts the WSLg PulseAudio socket

With `--audio` on a WSL2 host where `/mnt/wslg/PulseServer` is a socket, `run.sh` SHALL bind-mount that socket file, and nothing else under `/mnt/wslg`, at `/run/claude-docker/pulse/native`, and SHALL set `PULSE_SERVER=unix:/run/claude-docker/pulse/native` in the container.

#### Scenario: WSLg host

- **GIVEN** the host kernel release names `microsoft` and `/mnt/wslg/PulseServer` is a socket
- **WHEN** user runs `claude-docker --audio ~/repo`
- **THEN** the `docker run` arguments mount `/mnt/wslg/PulseServer` at `/run/claude-docker/pulse/native`
- **AND** they set `PULSE_SERVER=unix:/run/claude-docker/pulse/native`
- **AND** they mount no other path under `/mnt/wslg`

### Requirement: --audio refuses hosts it can't serve

`run.sh` SHALL exit non-zero before starting any container, with an error on stderr, when `--audio` is given and the host kernel release doesn't name `microsoft`, or `/mnt/wslg/PulseServer` isn't a socket.

#### Scenario: Not WSL

- **GIVEN** the host kernel release doesn't name `microsoft`
- **WHEN** user runs `claude-docker --audio ~/repo`
- **THEN** `run.sh` exits non-zero with an error saying `--audio` needs WSL2 with WSLg

#### Scenario: WSLg socket missing

- **GIVEN** the host is WSL2 and `/mnt/wslg/PulseServer` doesn't exist
- **WHEN** user runs `claude-docker --audio ~/repo`
- **THEN** `run.sh` exits non-zero with an error naming `/mnt/wslg/PulseServer`

### Requirement: --audio and --egress-lock are exclusive

`run.sh` SHALL exit non-zero with an error on stderr when `--audio` and `--egress-lock` are both given, because a PulseAudio client can make the server open network connections the egress proxy doesn't see.

#### Scenario: Both flags

- **WHEN** user runs `claude-docker --audio --egress-lock --api ~/repo`
- **THEN** `run.sh` exits non-zero before starting any container, with an error naming both flags

### Requirement: The user is told the session can record

When the socket is mounted, `run.sh` SHALL print one line to stderr at start saying the session can use the microphone and speakers.

#### Scenario: Notice

- **WHEN** user runs `claude-docker --audio ~/repo` on a WSLg host
- **THEN** stderr carries one line saying the session can record from the microphone

### Requirement: The image can record through PulseAudio

The image SHALL include SoX with its PulseAudio format handler (`sox`, `libsox-fmt-pulse`), so `rec` can record from `PULSE_SERVER`.

#### Scenario: SoX present

- **WHEN** the image is built
- **THEN** `rec` is on `PATH` and `sox --help` lists `pulseaudio` among its drivers
