## Why

Claude Code's voice dictation (`/voice`) records through SoX. In the
container it fails with "could not find a working audio recorder": the
image has no SoX, and the container has no audio server to reach. On WSL2,
WSLg runs a PulseAudio server at `/mnt/wslg/PulseServer`, but `run.sh` has no
way to mount it, and a child image can't add a mount, so the child-image
route from [Vision and scope](../../../docs/vision-and-scope.md) doesn't
cover it.

## What Changes

- New opt-in wrapper flag `--audio`. On a WSL2 host with WSLg, `run.sh`
  bind-mounts the WSLg PulseAudio socket (the socket file only, not
  `/mnt/wslg`, which also holds the X11 and Wayland sockets) at
  `/run/claude-docker/pulse/native` and sets
  `PULSE_SERVER=unix:/run/claude-docker/pulse/native`.
- `--audio` stops the launch with an error when the host isn't WSL2, or WSLg's
  socket isn't there. Native Linux PulseAudio/PipeWire and macOS are out of
  scope for now (see design).
- `--audio` with `--egress-lock` stops the launch: a PulseAudio client can ask
  the server to load a network tunnel module, which would carry data past the
  egress proxy.
- `run.sh` prints one stderr line at start saying the session can record from
  the microphone.
- The image installs `sox` and `libsox-fmt-pulse`. Without the socket they
  can reach no audio device.
- Docs: `docs/usage.md` (how to use it), `docs/security.md` (what the socket
  grants), help text.

## Capabilities

### New Capabilities

- `audio-passthrough`: the `--audio` flag, its host check, the socket mount,
  the egress-lock refusal and the start notice.

### Modified Capabilities

- `cli-help`: a new requirement that the help output describes `--audio`.

## Impact

- `run.sh` (`parse_args`, `validate_opts`, new `build_audio_args`, `main`,
  `print_help`), `Dockerfile`, `tests/bats/run.bats`, `docs/usage.md`,
  `docs/security.md`, `docs/vision-and-scope.md`.
- Image size grows by SoX and its PulseAudio format library. Their CVEs
  become part of the image scan.
- Default sessions are unchanged: no socket, no `PULSE_SERVER`.
