# Maintenance

[← Back to the README](../README.md)

## Releasing

A merge to `main` doesn't release anything. [`release.yml`](../.github/workflows/release.yml) keeps one draft on the [Releases](https://github.com/schubergphilis/claude-docker/releases) page up to date instead: the next version and its notes, counted from the Conventional Commit titles of the pull requests merged since the highest published release. A `feat` bumps the minor version and any other type the patch. A breaking change bumps the major version: a `!` in the title, or a `BREAKING CHANGE:` footer in the pull request description. A footer inside one of the commits doesn't count on its own, so put it in the description. Below 1.0.0 every bump shifts down one level, so 1.0.0 is never drafted on its own. [`pr-title.yml`](../.github/workflows/pr-title.yml) checks every PR title against Conventional Commits, so a title the draft can't classify fails the *Conventional Commit title* check instead of turning up unnoticed under *Other changes*. It blocks the merge once that check is required on `main`.

To release, open the draft, check the version and the notes, and click **Publish release**. That creates the tag under your account, and `docker.yml` builds, scans and publishes the image for it (see [Prebuilt image from GHCR](installation.md#prebuilt-image-from-ghcr)).

Once a stable tag's image is published, [`readme.yml`](../.github/workflows/readme.yml) opens a `readme/<tag>` pull request that points the README's latest release and its digest-pinned pull command at that image, via [`scripts/update-readme-image.sh`](../scripts/update-readme-image.sh). Merge it so the README names the current version. Like the Homebrew bump, it is a `docs` change, so it adds a patch to the draft but publishes nothing.

- **Another version:** edit the tag in the draft and publish straight away. The next push to `main` redraws the draft and overwrites a hand edit that hasn't been published.
- **Preview:** run the workflow by hand with `gh workflow run release.yml -f dry_run=true`. It writes the version and notes to the run's summary and leaves the draft alone.
- **A draft that opens with a warning:** some merged pull requests could not be read. Their type comes from the merge commit, but a `BREAKING CHANGE:` footer in their description is unknown, so the version may be too low. Re-run the workflow (`gh workflow run release.yml`) and check the draft again before you publish.
- **Only the marked draft is touched:** the workflow recognises its own draft by a marker comment in the body and never changes a published release or a draft you wrote yourself. If two drafts carry the marker, it stops and asks you to delete one.

## Updating pinned tool versions

`uv`, `glab`, `aws-cli`, `tfenv`, and the `azure-devops` extension wheel are downloaded directly from GitHub/GitLab/vendor sites rather than from a language package registry, so nothing else verifies the bytes. Each is pinned to a version **and** a per-architecture sha256 that the Dockerfile checks (`sha256sum -c`) before installing. The PyPI-installed `azure-cli-core` (pin `az`) and every transitive dependency are hash-locked in `pins/az-requirements.txt`, which `update_pins.py` regenerates with `uv pip compile --generate-hashes` whenever it writes `pins/az.env`. The npm-installed tools (`claude-code`, `openspec`, `pnpm`) are pinned by version only — `npm install` already verifies the tarball against the registry's `dist.integrity`, and CI additionally runs `npm audit signatures`. Those checks are about *provenance* — where the bytes came from. Whether the pinned version has a disclosed CVE is a separate question, answered by [Image vulnerability scanning](security.md#image-vulnerability-scanning).

The pins live in version-controlled fragments under [`pins/`](../pins/), one `pins/<tool>.env` per tool, which the Dockerfile `COPY`s and sources at build time — so `docker build` is reproducible from the committed files.

Refresh them with [`scripts/update_pins.py`](../scripts/update_pins.py) (a single stdlib-only Python file, run via `uv`):

```bash
uv run scripts/update_pins.py                      # refresh all tools (per-tool soak)
uv run scripts/update_pins.py --soak 14            # one 14-day soak window for every tool
uv run scripts/update_pins.py --block-major-bumps  # stay within each tool's current major
uv run scripts/update_pins.py --pin uv=0.12.3      # pin one tool to a specific version
```

For each tool it selects the newest stable version older than that tool's soak window, downloads the `amd64` and `arm64` artifacts, computes their sha256s, and rewrites `pins/<tool>.env`. The soak window gives a release time to be vetted (and a bad one pulled) before it enters the image. The window is 7 days for every tool except `claude-code`, which uses 1 day. Claude Code ships almost daily and most of its users update within hours, so a bad release is found and pulled within a day, and a 7-day pin only leaves the image behind. `--soak` sets one window for every tool in that run, `claude-code` included. The script prints a report — each `old → new` bump with its age, a `⬆ MAJOR` marker on major-version jumps, `held` lines for versions still inside the soak window, and `⚠` reminders for the manual pins — then review the diff, build to test, and commit. By default a major-version bump is taken once it has soaked; `--block-major-bumps` keeps a run within each tool's current major. Set `GITHUB_TOKEN` (or `GH_TOKEN`) to avoid GitHub's unauthenticated rate limit.

The script also has a listing mode that exists for CI rather than for you: `--list-tools` prints one row per pinned tool with its pinned version, the command that asks it its version, the rule for reading a version out of the reply, and its kind and package reference (the npm supply-chain audit keeps the `npm` rows). CI's `Docker build` job runs every `--list-tools` probe against the image it just built and fails if a tool reports anything other than its pin — a successful install says nothing about whether the executable actually runs, and until this existed only `claude-code` was checked. Because the tool list and the probes come from the script, adding a tool to `pins/` extends that coverage without editing a workflow file.

A weekly GitHub Actions run does the same thing unattended: [`pins-updater.yml`](../.github/workflows/pins-updater.yml) fires every Monday (and on demand via _Run workflow_, where you can override the soak window or ask for `--block-major-bumps`), runs the same script, and — if any pin moved — force-pushes the `bump/pins` branch and opens (or refreshes) a single PR carrying the script's full report. One long-lived branch on purpose: a stale pins PR proposes versions that the next refresh has already superseded, so the newest run replaces the open PR rather than stacking another one beside it. The workflow invokes the script as `python3 scripts/update_pins.py` on the runner's preinstalled interpreter — it is stdlib-only, so there is nothing for `uv` to resolve and no toolchain to install first. Review the diff and let CI build the image before merging; the manual pins the report flags under `⚠ needs your eyes` still need a separate, hand-written commit.

> **CI on the automated PR needs one click.** The PR is opened with the job's `GITHUB_TOKEN`, so GitHub holds its `pull_request` runs until a maintainer clicks _Approve and run_ on the PR. The required `Validate` and `Docker build (validate, no push)` checks report after that. Review the diff, then approve the run.

`nodejs` (from NodeSource's signed apt repo), `task` (from Cloudsmith's signed apt repo, whose `Packages` index has no publish dates to soak-gate against) and the `ubuntu` base-image digest are pinned manually: the script reports drift for `task` and the base-image digest, only shows the `nodejs` pin, and rewrites none of them, since moving the base OS or a runtime is a deliberate, separately-reviewed change.

`anchore/scan-action` in `ci.yml` and `image-scan.yml` is pinned to the commit that `docker.yml`'s `mcvs-docker-action` runs, so the PR and publish scans run the same grype (see [Image vulnerability scanning](security.md#image-vulnerability-scanning)). Dependabot ignores it; it moves with `mcvs-docker-action`. When that pin moves, [`tests/test_grype_gate.py`](../tests/test_grype_gate.py) fails until you look up the scan-action commit in the new release's `action.yml`, add the pair to the test, and move both workflows to it.

The [GitHub auth proxy](auth.md#github-auth-proxy) sidecar's Caddy image is pinned manually too, but lives outside this whole mechanism: the digest is a default in `run.sh` (`CLAUDE_DOCKER_PROXY_IMAGE`), not a file under `pins/`, and `update_pins.py` never touches it. That's deliberate — a Caddy upgrade can change Caddyfile directive semantics, i.e. the security-critical config this feature generates, so bumping it means reading the changelog and validating the generated Caddyfile against the new version by hand, not taking an automated version bump on faith.

The [API egress lock](auth.md#api-egress-lock)'s proxy image is the same kind of manual pin: `EGRESS_PROXY_BASE` (an Alpine digest) and `EGRESS_PROXY_SQUID_MIN` (a version floor) in `run.sh`. Users build it on first use, and its tag is the checksum of the Containerfile `run.sh` generates, so changing either value builds a new image. Bumping the base means checking the generated squid config against that Alpine release's squid; the `--egress-lock` CI cells do that against the real image.

## Homebrew tap

This repository is its own Homebrew tap: [`Formula/claude-docker.rb`](../Formula/claude-docker.rb) is what `brew install schubergphilis/claude-docker/claude-docker` reads, from `main`. Its `url` and `sha256` name the latest stable release. A release cannot name its own archive's checksum, so the formula moves in a pull request after each release:

1. After `docker.yml` publishes a tag's image, its `homebrew` job calls [`homebrew.yml`](../.github/workflows/homebrew.yml).
2. For a stable `vX.Y.Z` tag, that checks the image is published, rewrites `url` and `sha256` to the tag's source archive, pushes a `homebrew/<tag>` branch and opens a `chore(homebrew): claude-docker <version>` pull request. Any other tag is skipped. Merging it adds a patch to the [release draft](#releasing), as any merge does, so don't publish a draft that holds nothing but the bump: that would only open another one. Bump pull requests for older tags still open are closed as superseded: they edit the same lines, so merging one late would move the formula back. The rewrite is [`scripts/bump-homebrew-formula.sh`](../scripts/bump-homebrew-formula.sh), which `tests/test_homebrew_workflow.py` runs against a copy of the formula.
3. Like the pins refresh, the pull request is opened with `GITHUB_TOKEN`, so its checks wait until a maintainer approves the run. Merge it, and `brew upgrade` picks the release up.

**A release opened no Homebrew pull request.** Check the `homebrew` job of that tag's Docker run:

- **Skipped:** the publishing job failed, so there is no image to point at. Fix that first (see [Prebuilt image from GHCR](installation.md#prebuilt-image-from-ghcr)).
- **Failed:** see its log, then run `gh workflow run homebrew.yml -f tag=<tag>`. Re-running `docker.yml` does not help, since it refuses a tag that is already published. A dispatch never moves the formula backwards, so an old tag is a no-op.

To change the formula itself, such as the launcher or the caveats, test it locally before opening the pull request:

```bash
brew tap <you>/claude-docker-test "$PWD"
brew install <you>/claude-docker-test/claude-docker
brew test claude-docker
brew audit --strict --online <you>/claude-docker-test/claude-docker
brew style <you>/claude-docker-test/claude-docker
brew uninstall claude-docker && brew untap <you>/claude-docker-test
```

`brew tap` reads committed files only, so commit before tapping.

## CI smoke tests

The container's runtime behaviour — privilege-drop, capability set, credential isolation, file ownership — is exercised by a smoke harness ([`tests/smoke/smoke.sh`](../tests/smoke/smoke.sh) + [`tests/smoke/assert-in-container.sh`](../tests/smoke/assert-in-container.sh)), which drives the real `run.sh` with fixture credentials under a fake `$HOME`. It runs in CI on **Linux** on every change (in the `docker-build` job, reusing the built image), across a matrix of cells: host UID 1000 / 501 / 0, cold and warm volumes, the `--aws` / `--glab` / `--tfe` / `--api` / `--az` opt-ins (singly and combined), `--secrets` (in the combined cell only), `--ephemeral`, and `--ro`. Most of the container's behaviour lives inside Docker's Linux VM and is identical regardless of host OS, so Linux CI covers the bulk of it.

Run a cell locally against a built image:

```bash
IMAGE=claude-code:local bash tests/smoke/smoke.sh --uid="$(id -u)" --optins=aws,glab,tfe,api,az,secrets
```

Each cell starts from `env -i` plus an allowlist, so your own `AWS_*`/`GH_TOKEN`/`CLAUDE_DOCKER_*` never reach it. A cell removes its `smoke-test-*` volumes on exit; a run killed with `SIGKILL` can't, so clean up with `docker volume ls -q --filter name=smoke-test- | xargs -r docker volume rm`.

The auth proxy sidecar (see [GitHub auth proxy](auth.md#github-auth-proxy), [GitLab auth proxy](auth.md#gitlab-auth-proxy), [Custom model endpoint](auth.md#custom-model-endpoint)) has its own harness, [`tests/integration/gh-proxy-integration.sh`](../tests/integration/gh-proxy-integration.sh): it drives `run.sh` end-to-end against a mock upstream standing in for GitHub, GitLab and the model gateway, credential-free and CI-runnable, since CI has no real credentials to test against. Without a docker daemon it prints SKIP and exits 0; set `GH_PROXY_IT_REQUIRE_DOCKER=1` to make that a failure instead. The sidecar's Caddy config is also exercised directly by [`tests/test_auth_proxy_caddyfile.py`](../tests/test_auth_proxy_caddyfile.py), which runs run.sh's own staging into a real Caddy when a `caddy` binary is named by `CADDY_BIN` or on `PATH` (use the version `PROXY_IMAGE` pins) and skips otherwise; with `CLAUDE_DOCKER_TEST_REQUIRE_CADDY=1`, as CI's `validate` job sets, a missing binary fails instead.

The [API egress lock](auth.md#api-egress-lock) has its own `run.sh`-driven cell, [`tests/smoke/egress.sh`](../tests/smoke/egress.sh) (`IMAGE=claude-code:local bash tests/smoke/egress.sh [--gh | --endpoint-port]`), which runs in CI. It checks the following:

- a missing, provider-host or config-smuggling `ANTHROPIC_BASE_URL` aborts startup;
- the endpoint and other hosts are reachable, while `api.anthropic.com` is refused;
- a proxy-unaware client has no route out;
- metadata and loopback destinations are denied;
- the session log and `.meta` are saved on the host;
- `--gh` traffic reaches the auth proxy through squid, with the token injected;
- an endpoint on a port other than 80/443 is allowed, for that endpoint only;
- Claude Code's managed settings pin the endpoint and are read-only to the agent;
- squid runs from its own image, and the agent image has none;
- teardown leaves nothing behind.

### Manual fallback checklist (macOS)

There is **no automated macOS CI job**: GitHub-hosted `macos-latest` runners can't reliably provision a Docker daemon (the `vz` VM driver fails to boot under the runner's nested-virtualization limits, and the `qemu` driver hits an upstream Lima crash), so a hosted job can't even reach the assertions — and Colima's file-sharing may not match Docker Desktop's anyway. The one behaviour unique to macOS is **virtiofs collapsing `st_dev` across bind mounts**, which changes how `entrypoint.sh`'s `-xdev` chown-prune treats the `:ro` mounts under `/root` (see `chown_volumes` in `entrypoint.sh`). Verify it by hand on a real Mac with Docker Desktop before shipping changes to `entrypoint.sh` / `run.sh` / `Dockerfile`:

- Run the smoke cells on macOS: `IMAGE=claude-code:local bash tests/smoke/smoke.sh --uid="$(id -u)" --volstate=warm` and `… --ro=1` and `… --optins=aws,glab,tfe,api,az,secrets` — the entrypoint must reach the dropped process with **no spurious `entrypoint: WARN`** despite the `:ro` mounts under `/root`.
- File ownership round-trips to the host user and is editable without `sudo` on a real `~/repo` bind mount.
- macOS Keychain `gh` flow: `--gh` with no `GH_TOKEN`/`GITHUB_TOKEN` exported falls back to `gh auth token`; in-container `gh` is authenticated.
- Real AWS SSO (`--aws`) and Terraform Cloud (`--tfe`) reach their endpoints from inside the container via the mounted config.
- `--iterm` (`tmux -CC`) renders native panes (control mode can't be asserted headlessly).
- After a Claude Code bump, forwarded plugins still keep their data on the per-session tmpfs: with a plugin in `plugins.docker/` whose SessionStart hook writes a file to `${CLAUDE_PLUGIN_DATA}`, that file is under `/root/.claude/plugins/data/<name>-inline`, `grep <name>-inline /proc/self/mountinfo` shows a tmpfs, and nothing new is under `~/.claude/plugins/data/` on the `claude-code-home` volume afterwards. `run.sh`'s `plugin_data_dir` copies Claude Code's naming rule (checked on 2.1.322); if a release changes it, the data lands on the volume and nothing else notices. A plugin you load yourself with `-- --plugin-dir` keeps its data on the volume by design.
- GitHub auth proxy, real credentials: `gh api /user` through the sidecar (`--gh`) returns your real identity while `echo $GH_TOKEN` in the container still shows the placeholder; clone and push a private repo over HTTPS with no credential prompt; `git lfs pull` succeeds through the proxy (batch call on `github.com` gets the injected header, object transfer hits pre-signed hosts unmodified); the statusline tag reads `gh` for a proxied session and `gh-direct` for `--gh-direct`.
- GitLab and model-endpoint proxy, real credentials: under `--glab`, `glab mr list` and a `git push` over HTTPS to a self-hosted GitLab work with no prompt; under `--api`, a Claude Code session through your gateway streams normally; in both, `printenv | grep -E 'GITLAB|ANTHROPIC'` in the container shows only placeholders and the sidecar URL.
- GitHub auth proxy, platform parity _(not macOS-specific — grouped here because it's likewise outside the CI harness)_: under podman, sidecar `network create` / `inspect` (reading the sidecar IP) / `cp` (CA extraction) / `--add-host` behave like their docker equivalents; from Git Bash on Windows, the staged Caddyfile and CA-certificate mounts reach `podman.exe`/`docker.exe` with intact paths (same `hostpath()` translation as the rest of the wrapper).
