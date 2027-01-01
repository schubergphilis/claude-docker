# claude-docker

[![GitHub release](https://img.shields.io/github/v/release/schubergphilis/claude-docker)](https://github.com/schubergphilis/claude-docker/releases)
[![License](https://img.shields.io/github/license/schubergphilis/claude-docker)](LICENSE)
[![CI](https://github.com/schubergphilis/claude-docker/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/schubergphilis/claude-docker/actions/workflows/ci.yml?query=branch%3Amain)

<img src="./assets/logos/claude-docker.png" width="250"></a>

**claude-docker runs [Claude Code](https://code.claude.com/docs) in a container on your machine.** Claude Code works on the repositories you pass in, with your model backend (the Anthropic API, or a gateway such as LiteLLM) and your Git forge. Your Claude Code setup (statusline, skills, agents, slash commands) comes along read-only, and the image ships `gh`, `glab`, `aws`, `az` with the `azure-devops` extension, `openspec`, `uv`, `pnpm`, `tfenv`, `git-lfs` and `task`; `tfenv` and `uv` fetch your project's Terraform and Python on demand. The container narrows what the agent can reach: it sees only the directories you pass in, gets host credentials (`gh`, `glab`, `aws`, `tfe`, `az`) only with a [flag](docs/auth.md#credential-opt-in), and is removed when the session ends. That makes it a safer place to let the agent work unattended than `claude --yolo` on your host, though not a full sandbox: see the [threat model](docs/security.md#threat-model) and [Vision and scope](docs/vision-and-scope.md).

<img src="./assets/architecture.svg" alt="claude-docker architecture: you give a task to Claude Code, which runs in the claude-docker container on your machine with your mounted workspace and opt-in config. It talks to one model backend (a gateway such as LiteLLM via --api, or the Anthropic API directly) and to your Git forge (Azure DevOps via --az, GitLab via --glab, GitHub via --gh). The container sees only the directories you pass in, gets host credentials only with an opt-in flag, and is removed when the session ends." width="800">

## Quickstart

With Homebrew on macOS or Linux, there is nothing to build:

```bash
brew tap schubergphilis/claude-docker https://github.com/schubergphilis/claude-docker
brew install schubergphilis/claude-docker/claude-docker
claude-docker ~/repo
```

Use the full name: Homebrew 6 refuses the short `brew install claude-docker` from an untrusted tap. The first run pulls the published image of the installed version. See [Homebrew](docs/installation.md#homebrew) for upgrades, which image that is, and how to run another one.

### From a checkout

```bash
# Build the image from your checkout (one-time; rerun after Dockerfile or tool pins change)
docker build --build-arg CLAUDE_DOCKER_VERSION="$(git describe --tags --always --dirty)" -t claude-code:local .

# Put on your PATH (create ~/bin if it doesn't exist)
mkdir -p ~/bin
ln -s "$(pwd)/run.sh" ~/bin/claude-docker
```

Then run it against a workspace:

```bash
claude-docker ~/repo
```

The build needs BuildKit — on a Homebrew `docker` CLI with Colima, see [BuildKit on Colima](docs/installation.md#buildkit-on-colima) first. On podman, see [Container runtime](docs/usage.md#container-runtime).

### Prebuilt image

Building from your checkout stays fully supported, and `run.sh` still defaults to `claude-code:local`. Released versions are also published to `ghcr.io/schubergphilis/claude-docker` for `linux/amd64` and `linux/arm64`; point the wrapper at one with the `CLAUDE_DOCKER_IMAGE` override.

The latest release is **v2.3.0**. Pull it by its digest, which names one exact image on both architectures, so what you run is what this README shows:

```bash
docker pull ghcr.io/schubergphilis/claude-docker:v2.3.0@sha256:93c65d327a333e887b1c7dee027b212bdec26cc2357ed73ef744ae98eda73069
export CLAUDE_DOCKER_IMAGE=ghcr.io/schubergphilis/claude-docker:v2.3.0@sha256:93c65d327a333e887b1c7dee027b212bdec26cc2357ed73ef744ae98eda73069
```

Keep the full `v`-prefixed tag in the reference: it tells you the version, and Docker pulls by the digest after the `@`. There is no `latest` and no `:2.3`. This README is updated for each new stable release. Only `linux/amd64` passes the publish pipeline's dockle, dive and grype scans; `linux/arm64` is published without them. See [Prebuilt image from GHCR](docs/installation.md#prebuilt-image-from-ghcr) for release candidates and the scan-coverage detail.

## Documentation

- [Vision and scope](docs/vision-and-scope.md) — what claude-docker is for, its principles, defaults and options
- [Installation](docs/installation.md) — Homebrew, BuildKit on Colima, prebuilt image from GHCR
- [Usage](docs/usage.md) — container runtime, session flags, resuming sessions, host config parity, worktrees, split panes, extending the image
- [Auth model](docs/auth.md) — credential opt-in flags, AWS SSO, GitHub auth proxy, Terraform Cloud, private registries, custom model endpoint, API egress lock, egress allowlist, secret sites, Azure DevOps Server CA
- [Security](docs/security.md) — threat model, auto mode policy, image vulnerability scanning
- [Maintenance](docs/maintenance.md) — updating pinned tool versions, CI smoke tests, Homebrew tap
- [Windows](docs/windows.md) — PowerShell, WSL2 and Git Bash hosts
- [Scope](docs/scope.md) — what claude-docker deliberately does not do
- [License](docs/license.md) — Apache 2.0 terms and warranty disclaimer

Behavioural requirements live in [`openspec/specs/`](openspec/specs/); change history in [`openspec/changes/archive/`](openspec/changes/archive/).
