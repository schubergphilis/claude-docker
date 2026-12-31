# Show the image version when a session starts

## Why

Nothing in a session's startup output says which image is running, so a bug report or a pasted boot log does not say what produced it (#337). Published images carry the version as OCI labels, which a container cannot read from inside, and local builds carry none. Version skew detection (#11) needs the same identifier first.

## What Changes

- The image records its version, commit and build date in `/etc/claude-docker-build`. `CLAUDE_DOCKER_VERSION` (default `dev`) and `CLAUDE_DOCKER_REVISION` are build arguments.
- The release pipeline passes the tag and commit to the build.
- `entrypoint.sh` prints the identifier on stderr before anything else. On a terminal it shows it inside an ASCII banner.
- `CLAUDE_DOCKER_NO_BANNER` turns the banner off. `run.sh` passes it on, and also sets it when its own stdout or stderr is not a terminal, which the container cannot see.

## Capabilities

### New Capabilities

- `image-identification`: the recorded build identifier, the startup line and the banner.

### Modified Capabilities

- `cli-help`: a new requirement lists `CLAUDE_DOCKER_NO_BANNER`.

## Non-goals

- Comparing the image with the wrapper, and printing a wrapper version (#11).
- A `--version` flag. The image's arguments are the command to run, so it would shadow `claude --version`.
- Colour in the banner.

## Impact

`Dockerfile`, `entrypoint.sh`, `run.sh`, `.github/workflows/docker.yml`, `.github/workflows/ci.yml`, BATS tests, `README.md` and `docs/`.
