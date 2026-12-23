## Context

`/voice` in Claude Code records with SoX (`rec`). On WSL2 the host side is
WSLg's PulseAudio server, a Unix socket at `/mnt/wslg/PulseServer` in every
WSL distro, served from WSLg's system distro. Docker Desktop's WSL
integration and Docker CE inside the distro can both bind-mount it.

## Goals / Non-Goals

**Goals:** dictation works in a session started with `--audio` on WSL2 + WSLg.
Default sessions gain no access.

**Non-Goals:** native Linux, macOS, Git Bash / PowerShell launches. Native
Linux PulseAudio runs as the user on the host, and a client can load modules
there (`module-ladspa-sink` loads a shared object from a path, and the session
can write such a file into a workspace), which is code execution as the host
user. That needs its own design (PipeWire's `pipewire-pulse` access rules, or
a filtering proxy). macOS Docker has no audio path short of a TCP PulseAudio
server on the host.

## Decisions

- **Mount the socket file, not `/mnt/wslg`.** The directory also holds the
  X11 and Wayland sockets, which would let the session read and inject input
  into Windows-side GUI apps launched through WSLg.
- **No `:ro` on the socket mount.** It would add nothing: connecting to a
  socket isn't a write to the mount, and the server, not the file, is what is
  reached.
- **SoX in the base image.** A child image can add it, but then `--audio`
  alone would fail with the same error the user started with. The packages are
  inert without the socket.
- **Refuse rather than warn** on a non-WSL host, a missing socket, and with
  `--egress-lock`, as `run.sh` does for other flag combinations it can't
  honour safely.
- **Host detection** reads `/proc/sys/kernel/osrelease` for `microsoft` and
  checks that `/mnt/wslg/PulseServer` is a socket. Both paths are plain
  globals so the BATS tests can point them at fixtures.

## Risks / Trade-offs

- With `--audio`, anything in the container can record the microphone and
  play sound, for the whole session, not only while `/voice` is on.
- A PulseAudio client can load modules into WSLg's audio server. That server
  runs in WSLg's system distro, not the user's, but it does have network
  access, hence the `--egress-lock` refusal. The flag is documented as
  granting control of the audio server, not just the microphone.
- The socket is bind-mounted by inode: if WSLg restarts its audio server
  during a session, audio stops until the next session.
- Not tested on a real WSLg host in CI; the smoke tests can't provide one.
