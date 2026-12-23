## 1. Spec

- [x] 1.1 ADDED `audio-passthrough` requirements
- [x] 1.2 ADDED `cli-help` *Help output describes --audio*
- [x] 1.3 `openspec validate wslg-audio --strict` passes

## 2. Image

- [x] 2.1 `Dockerfile`: install `sox` and `libsox-fmt-pulse`

## 3. Wrapper

- [x] 3.1 `run.sh` `parse_args`: `--audio`
- [x] 3.2 `run.sh` `validate_opts`: refuse `--audio` with `--egress-lock`
- [x] 3.3 `run.sh` `build_audio_args`: WSL and socket checks, mount, `PULSE_SERVER`, start notice
- [x] 3.4 `run.sh` `print_help`: `--audio`

## 4. Docs

- [x] 4.1 `docs/usage.md`: dictation on WSL2
- [x] 4.2 `docs/security.md`: what `--audio` grants
- [x] 4.3 `docs/vision-and-scope.md`: options list

## 5. Verification

- [x] 5.1 BATS: mount and env on WSLg; refused off WSL, without the socket, and with `--egress-lock`; nothing added without the flag; help lists it
- [ ] 5.2 `bats tests/bats`, `shellcheck`, `hadolint` pass
- [ ] 5.3 Manual: `/voice` records on a WSL2 + WSLg host
