# Usage

[← Back to the README](../README.md)

## Container runtime

`claude-docker` runs on **docker or podman**. With no configuration it auto-detects the engine, preferring `docker` and falling back to `podman` — so a podman-only host (including Windows via `podman machine` + WSL backend, and podman-as-docker Linux setups) works with zero setup and never hits `docker: command not found`.

To force an engine, set `CLAUDE_DOCKER_RUNTIME`:

```bash
CLAUDE_DOCKER_RUNTIME=podman claude-docker ~/repo
```

The env var is the canonical mechanism: it works everywhere — scripts, CI, editor "run" integrations, and non-interactive shells all inherit it. If you want a shorter interactive spelling, an alias is optional sugar (not a substitute — an alias only resolves at an interactive prompt, so scripts and editors still need the env var):

```bash
alias claude-podman='CLAUDE_DOCKER_RUNTIME=podman claude-docker'
```

Only `docker` and `podman` are accepted; any other value is rejected before anything runs. The image build is the engine's own command — `podman build --build-arg CLAUDE_DOCKER_VERSION="$(git describe --tags --always --dirty)" -t claude-code:local .` on a podman host, mirroring the `docker build` line in the [Quickstart](../README.md#quickstart).

**Windows:** run `claude-docker` from PowerShell (via the [`claude-docker.ps1`](../claude-docker.ps1) launcher), WSL2 or Git Bash — see [Windows](windows.md) for setup and the Git Bash specifics.

## Running claude-docker

```bash
claude-docker                             # current dir as workspace
claude-docker ~/repo-a ~/repo-b           # multi-workspace
claude-docker --yolo ~/repo               # alias for --dangerously-skip-permissions
claude-docker ~/repo -- --resume          # resume a past session (any claude flag goes after --)
```

`claude-docker --help` (or `-h`) prints every wrapper flag with a one-line explanation — the canonical reference.

Credential flags (`--aws`, `--gh`, …) are covered in [Credential opt-in](auth.md#credential-opt-in).

### Session flags

| Flag           | Effect                                                                                                                                               |
| -------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| `--ephemeral`  | Skip the persistent named volumes. No in-container auth state, shell history, or conversation history persists across runs.                          |
| `--ro`         | Mount every workspace read-only. Prevents the agent from modifying your code.                                                                        |
| `--ro=PATH`    | Add PATH as a workspace mounted read-only; the others stay writable. Repeatable. Not isolation for untrusted repos.                                  |
| `--host-paths` | Tell claude which host directory each workspace is mounted from, so it gives host paths when it points you to a file. See [Host paths](#host-paths). |

`--ro` does **not** block credential flags or restrict network egress (only `--egress-lock` and `--egress-allowlist` do, see [API egress lock](auth.md#api-egress-lock) and [Egress allowlist](auth.md#egress-allowlist)) — for an isolated review session, combine `--ephemeral` and `--ro` and pass no credential flags:

```bash
claude-docker --ephemeral --ro ~/untrusted-repo
```

To keep one repo writable and give the agent read-only access to others, pass those as `--ro=PATH`. A `--ro=PATH` counts as a workspace, so `$PWD` is only the default when no workspace is given at all; pass `.` to keep it. The first workspace is the working directory, `--ro=` ones included:

```bash
claude-docker ~/repo --ro=~/shared-modules --ro=~/reference-repo
claude-docker . --ro=../shared-modules    # $PWD writable, shared-modules read-only
claude-docker --ro=. --ro=../shared       # both read-only; $PWD is the working dir
```

A `--ro=PATH` directory inside a writable workspace (`~/repo --ro=~/repo/vendor`), also through a symlink, is still writable through the outer mount; `claude-docker` warns when it sees one. Passing one directory both read-write and read-only (`~/repo --ro=~/repo`, or through a symlink) is refused. So is passing it twice through a symlink in the same mode: workspaces are mounted by their real path, so both would be the same mount. These checks compare paths exactly, so on a case-insensitive filesystem (macOS default) `~/repo --ro=~/Repo/vendor` slips past them: type paths with their real case.

`--ro=PATH` protects that directory, not the rest of the session: the agent can still act on what it reads there by writing to the writable workspaces, including git hooks or an `.envrc` the host later runs. For an untrusted repo, use `--ro` so that every workspace is read-only, or give it a session of its own (`--ephemeral --ro`).

### Host paths

In the container every workspace is `/workspaces/<name>`, so by default the agent names files by a path that doesn't exist on your machine. With `--host-paths` (or `CLAUDE_DOCKER_HOST_PATHS=1` in your shell profile) `claude-docker` adds a few lines to claude's system prompt that map each `/workspaces/<name>` to its absolute host path (`.` becomes the full path; symlinks are kept as you typed them), in Windows form under Git Bash. They tell the agent to keep working through `/workspaces` and to give you the host path when it points you to a file.

- The paths are labels only: nothing more is mounted, and the agent can't reach a host path from inside. They do go to the model provider with every request, and into the session transcript: your username, your directory layout, and directory names such as client names. That is why the flag is opt-in.
- A workspace whose host path or `/workspaces` name contains a control character (a newline, a tab) is left out of the map, with a warning. The `/workspaces` name comes from the resolved directory, so this also covers a symlink to such a directory.
- claude uses only the last `--append-system-prompt` it is given. So your own `--append-system-prompt` after `--` is not passed as a second flag: its text follows the map in the one flag `claude-docker` passes. If you pass it more than once, only the last one counts, as without the wrapper. `--append-system-prompt-file` is passed through unchanged; claude combines it with the map.
- claude records the system prompt when a conversation starts, in the session transcript, and reuses it on resume until the conversation is compacted (observed on Claude Code 2.1.319; see `claude --help`, `--system-prompt-snapshot`). A resumed session keeps the map it started with, even if you resume it with other workspaces or without `--host-paths`.

For `--iterm` / `--tmux` (teammate split panes), see [Split-pane agent teams](#split-pane-agent-teams). In-container YOLO narrows the blast radius compared to running on the host, but see [Threat model](security.md#threat-model) for what it does and doesn't protect.

### Resuming sessions

The container starts `claude` directly, so there is no shell to type `claude --resume` in. Pass the flag through the wrapper instead, after `--`:

```bash
claude-docker ~/repo -- --resume                # pick from this workspace's sessions
claude-docker ~/repo -- --resume <session-id>   # resume a specific session
claude-docker ~/repo -- --continue              # resume the most recent session
```

Inside a running session, `/resume` opens the same picker. In the picker, `Ctrl+A` lists sessions from every workspace you've used, not just the current one.

Sessions are listed per container path, `/workspaces/<basename>` of the first workspace. A session started from `~/repo` shows up without `Ctrl+A` only when you launch with a first workspace named `repo` again; two host directories with the same basename share one list. A workspace passed as a symlink is mounted, and named, as the directory it points to; `claude-docker` says so when it starts.

Conversation history persists in the shared `claude-code-home` volume. Under `--ephemeral` it doesn't, so there is nothing to resume.

### Concurrent sessions

Each container gets its own `~/.claude/sessions`, the directory where Claude Code keeps a record for each running session. PIDs come from each container's own PID namespace, so in a shared directory two sessions would overwrite each other's record (#306). This works around a Claude Code bug, records keyed by PID ([anthropics/claude-code#108495](https://github.com/anthropics/claude-code/issues/108495)), and can go once Claude Code keys them by session ID. As a result, Claude Code in one container can't see the sessions running in others: it doesn't warn about a conversation that is live elsewhere, and session names can repeat across containers.

`claude-docker` makes up for that with its own session registry in the `claude-code-home` volume. While a session runs, its container copies the record to `~/.claude/sessions.d/<container-id>/`, under Claude Code's own filename (`<pid>.json` today), every 2 seconds:

- `.heartbeat.json` next to the records holds `{"v":1,"container":"<container-id>","ts":<unix seconds>}`. Treat a directory whose `ts` is more than 10 seconds old as gone, and one whose `ts` isn't a plain integer or is in the future as having no heartbeat: any session can write it. The next container to start deletes directories over a minute old.
- Only records whose process is alive are copied. The `.key` files beside them, which hold peer-messaging tokens, stay in the container.
- The format is internal and best-effort: read it, for a dashboard say, but don't lock on it. A tool that listed `~/.claude/sessions/` should read `~/.claude/sessions.d/*/*.json` instead.

The registry also guards resuming. A session started with `-- --continue` refuses to start when a session in another container is live in the same working directory, since `--continue` would likely pick that conversation. `-- --resume <session-id>` refuses when that session is live elsewhere. Two sessions writing one transcript corrupt it. To start anyway, add `--fork-session` (a new conversation from the old one) or set `CLAUDE_DOCKER_ALLOW_SHARED_SESSION=1`. The guard can't check `--resume` without an ID (the picker), and two containers that start at the same moment can both pass it. It compares container paths: `~/a/api` and `~/b/api` both mount at `/workspaces/api`, so a live session in one blocks `--continue` in the other. Claude Code files conversations by that same path, so `--continue` would indeed pick that conversation.

`--no-session-registry` turns off the registry and, with it, the guard. `--ephemeral` sessions have neither.

## Image version

Every start prints which image is running, on stderr. On a terminal it comes with a banner:

```
  .--o-------o-------o-------o--.
  |            \ | /            |
  |          '-.\|/.-'          |       claude-docker
  |        ----- * -----        |       Hardened container for Claude Code
  |          .-'/|\'-.          |
  |            / | \            |       image   v2.1.0 (d40882e)
  |          [=][=][=]          |       built   2026-12-28
  ...
```

Without one, it is a single line:

```
claude-docker: image v2.1.0 (d40882e, built 2026-12-28)
```

Set `CLAUDE_DOCKER_NO_BANNER=1` to always get the line. When `claude-docker`'s stdout or stderr is redirected, it prints neither the banner nor the line, so `claude-docker ~/repo -- -p … --output-format json > out.json` leaves a file with only the command's output.

A published image reports its release tag. A local build reports `dev` unless it is given a version, as in the [Quickstart](../README.md#quickstart) command; `--build-arg CLAUDE_DOCKER_REVISION="$(git rev-parse HEAD)"` adds the commit. An image built before the version was recorded prints nothing, and one without `/etc/claude-docker-build` prints `unknown`. A child image reports the version of the image it extends.

## Host config parity

On every run, these items are copied at start and the copies are mounted read-only into the container at the equivalent `/root/.claude/` path:

| Item                              | Purpose                          |
| --------------------------------- | -------------------------------- |
| `~/.claude/agents/`               | custom agent definitions         |
| `~/.claude/skills/`               | custom skills                    |
| `~/.claude/commands/`             | slash commands                   |
| `~/.claude/themes/`               | custom themes                    |
| `~/.claude/plugins.docker/`       | plugins, see [Plugins](#plugins) |
| `~/.claude/CLAUDE.md`             | global preferences (`gprefs`)    |
| `~/.claude/statusline-command.sh` | statusline renderer              |

**Symlinks.** Each item, and each entry directly inside `agents/`, `skills/`, `commands/`, `themes/` or `plugins.docker/`, may be one symlink you made, e.g. `skills/foo -> ~/repos/shared-config/skills/foo`. Its target must not be another symlink. When the item itself is a symlink (`skills -> ~/dotfiles/claude/skills`), the entries in its target get no hop of their own: that directory may be one a session can write. Inside what those reach, a symlink is kept only when it is relative and stays inside the copied entry (`lib/run.sh`, `../SKILL.md`). Anything else is skipped with a `claude-docker: skipping …` warning: a link chain, an absolute link, a link that climbs out of the entry. The reason: the link targets often live in a repo you also open as a workspace, and a session can write there, so following its links could copy another host file into the container.

Because these are copies, edits you make on the host during a session apply from the next start. A `.git` inside a copied entry is left out. The copy starts a few processes per file, so a very large config tree slows launch: about 3 s per 500 files on Linux, more on macOS and Git Bash.

The mounts are read-only. For `themes/` that means you can select a custom theme in the container, but saving one from the `/theme` editor fails with "theme save failed": edit themes on the host and they apply on the next start.

`TERM` and `COLORTERM` are forwarded from the host terminal, so Claude Code renders in truecolor when the host does. Without `COLORTERM` it drops to 256 colours and custom theme colours come out rounded. Ghostty's `TERM=xterm-ghostty` resolves to the `ghostty` terminfo entry from Ubuntu's `ncurses-term`, so `tput`, `less` and `--tmux` recognise the terminal.

For `settings.json`, maintain a dedicated `~/.claude/settings.docker.json` (any valid Claude `settings.json` schema) — when present it's copied to `/root/.claude/settings.json` at container start. A copy rather than a bind mount, because Claude Code saves settings by renaming a tmp file over `settings.json` and `rename()` over a mountpoint fails with `EBUSY` — so in-session settings changes (effort, model, theme) actually save; they last for that container run, are re-seeded from the host file on the next start, and are never written back to the host. Keeping it separate from your host `settings.json` avoids dragging macOS-only keys (`sandbox`, `env.SSL_CERT_FILE`, `enabledPlugins`) or host-filesystem `hooks` into the container. See [`examples/settings.docker.json`](../examples/settings.docker.json) for a starting point. For a starting [auto mode](security.md#auto-mode) policy, see [`examples/settings.docker.auto-mode.json`](../examples/settings.docker.auto-mode.json).

### Plugins

Put a Claude Code plugin you want in every session in `~/.claude/plugins.docker/`, one entry per plugin, usually a symlink to a checkout on the host:

```bash
git clone https://git.example.com/team/my-plugin.git ~/plugins/my-plugin
mkdir -p ~/.claude/plugins.docker
ln -s ~/plugins/my-plugin ~/.claude/plugins.docker/my-plugin
```

At start, each plugin is copied (without `.git`) into a stage folder on the host, and the container's entrypoint copies the approved ones again into the container's own filesystem at `/run/claude-docker/plugins/`, owned by root; claude is started with `--plugin-dir /run/claude-docker/plugins`. That folder is outside `/root` so that nothing a plugin looks up in parent directories (Node's `node_modules` search, for one) lands on a volume a session can write. Each plugin's `.claude-plugin/plugin.json` needs one top-level `name` of lowercase letters, digits, `.`, `_` and `-`; two plugins with the same name, or a plugin with anything but printable ASCII or a backslash in a file name, are skipped. Nothing is cloned in the container, so this works without forge credentials, a VPN or network access, under `--ephemeral` and on a fresh volume. To update a plugin, update the checkout on the host (`git pull`, or check out the commit you want).

**Approval.** A plugin's hooks, MCP, LSP and monitor processes start without a permission prompt and see every credential the session's opt-ins expose. So `claude-docker` hashes each plugin's copy and loads it only when it matches what you last approved. A new or changed plugin is listed at start, before any proxy sidecar starts: how many files and folders were added, removed or changed since your last approval, then the entries themselves, up to 40, with every file marked `(may run code)` and listed first except images and files named exactly `README`, `LICENSE`, `LICENCE`, `COPYING`, `NOTICE` or `CHANGELOG`, bare or ending in `.md` or `.txt` (so `hooks/README.sh` is marked) (a `SKILL.md` can run commands too), and the path of the staged copy that would be loaded, which is the one to review. Answer `y` to load it: the entrypoint then loads the plugin only if its own copy has the same hash as what you approved, so a change to the stage folder after the prompt is left out with an error; anything else leaves it out of this session and asks again next time. Without a terminal (scripts, CI) an unapproved plugin is left out with a warning. Approvals live on the host under `$XDG_STATE_HOME/claude-docker/plugins/` (default `~/.local/state/claude-docker/plugins/`; a relative `XDG_STATE_HOME` is refused), separately for each config dir's physical path (symlinks resolved, so a `--claude-dir` that links to another config dir shares its approvals; the letter case stays as typed, so `~/.Claude` and `~/.claude` on macOS are asked about separately); deleting them only means you are asked again.

**Not from a writable workspace.** A plugin whose checkout overlaps a writable workspace of the session (is one, is inside one, or contains one) is not loaded, and neither is a worktree whose repository is one, or a checkout whose `.git` can't be resolved: the session could change the plugin and the next start would run the change. The same goes for every plugin when `plugins.docker/`, the config dir or the approval store overlaps a writable workspace. Workspaces are compared by inode, so a symlink or a different letter case doesn't hide one. Keep plugin checkouts outside the directories you open, or open them with `--ro=PATH`. No session starts at all when a writable workspace overlaps `~/.cache/claude-docker` (where every session's config and plugins are staged) or `$XDG_STATE_HOME/claude-docker` (plugin approvals and egress evidence), for example `claude-docker ~`: that session could change what other sessions load, or approve a plugin for them. Open a narrower folder, or the same one with `--ro=PATH`. To work on a plugin, open its checkout as a workspace and load the live copy instead: `claude-docker ~/plugins/my-plugin -- --plugin-dir /workspaces/my-plugin`.

**What the copy does and doesn't fix.** The plugin's files can't be changed by the session (a session running as root can change its own container's copy, nothing more), but what its commands reach at run time can: a hook that runs `npx some-package`, or a path under `/workspaces`, runs whatever is there. The plugin's data directory (`${CLAUDE_PLUGIN_DATA}`) is a fresh tmpfs each session, so a plugin that installs dependencies there does so at every start. A plugin that calls its own service needs that host on your [`--egress-allowlist`](auth.md#egress-allowlist). Each start copies and hashes every plugin, so a plugin tree with a large `node_modules` or `.venv` slows launch, as for the other items above. Agent-team teammates in a `--tmux` session get the forwarded plugins too. Re-attaching to a running `--tmux` session keeps the plugins it started with. Under `claude-docker.ps1` on Windows (not tested), an unapproved plugin is left out with a warning if Git Bash doesn't see a terminal. The container also checks each plugin's execute bits against what Git Bash saw on the host; if Docker Desktop shows the files with different modes, every plugin is left out with an error rather than loaded.

**Marketplace plugins.** Declaring a marketplace and plugin in `settings.docker.json` (`extraKnownMarketplaces`, `enabledPlugins`) also works. Claude Code then clones the plugin onto the `claude-code-home` volume: that needs the forge's credentials in the container whenever it clones (first use, a new pin, a fresh volume, every `--ephemeral` start), and the copy on the volume is one a session can change. To switch a plugin to `plugins.docker/`, remove its two entries from `settings.docker.json` and run `/plugin uninstall <plugin>@<marketplace>` once. With both in place, Claude Code (2.1.322) lists only the forwarded copy; removing the entries also stops the marketplace clone.

### Alternate Claude config dirs (`--claude-dir`)

If you keep more than one host Claude config (e.g. a personal `~/.claude/` and a work-only `~/.claude-work/`), point the wrapper at the one you want with `--claude-dir=PATH` or the `CLAUDE_DOCKER_CONFIG_DIR` env var:

```bash
claude-docker --claude-dir=~/.claude-work ~/repo
CLAUDE_DOCKER_CONFIG_DIR=~/.claude-work claude-docker ~/repo
```

The chosen dir takes the place of `~/.claude` for every item in the parity table above (agents, skills, commands, themes, `CLAUDE.md`, statusline, `settings.docker.json`).

### Git identity

`user.name` and `user.email` from your global git config (`~/.gitconfig`) are forwarded automatically, so in-container `git commit` works out of the box with your real identity — no `git -c user.email=...` dance. The entrypoint writes them to the container's system git config (`/etc/gitconfig`), the lowest scope, so a repository that sets its own identity (a work address, say) still commits under it, as on the host. An identity set in the container's own `~/.gitconfig`, which lives on the `claude-code-root` volume, also wins over the forwarded one; the entrypoint warns at start when it differs, with the command to remove it. Not gated by a flag: identity is already public on every commit you've made. Signing keys, credential helpers, aliases, and hooks are NOT forwarded — those are host-specific (keychains, absolute paths) and would misfire inside the container.

### Statusline tag for active opt-ins

`run.sh` exports `CLAUDE_DOCKER_FLAGS` into the container with the comma-separated list of active opt-ins (`aws`, `gh`, `gh-direct`, `glab`, `glab-direct`, `tfe`, `az`, `registry`, `api`, `api-direct`, `secrets`, `egress-lock`, `ephemeral`, `ro`, `ro-partial`) and wraps the host statusline script so a yellow `docker:<flags>` tag is prepended to whatever your personal statusline renders. The variable is set by the wrapper for the statusline to read — not a user-tunable knob. `ro` means every workspace is read-only; `ro-partial` means only the `--ro=PATH` ones are. The tag reports mount flags, not effective protection: a read-only workspace inside a writable one still shows `ro-partial`. `--yolo` / `--dangerously-skip-permissions` is not surfaced here — Claude Code's own mode indicator already makes it obvious. The wrapper is a no-op passthrough when no opt-ins are active, so your statusline looks unchanged on a plain `claude-docker ~/repo`.

The image sets `IS_SANDBOX=1` — historically required to let `--yolo` / `--dangerously-skip-permissions` work when claude ran as root. The entrypoint now drops to the host UID before exec'ing claude, so the root-user check no longer triggers in steady state; `IS_SANDBOX=1` remains as a safety net for the legacy `HOST_UID=0` fall-through path. OS-level hardening comes from `--cap-drop ALL` (with `CHOWN`, `SETUID`, `SETGID`, `DAC_READ_SEARCH` re-added for transient entrypoint use only, and not added at all when you run `claude-docker` as root), `--security-opt no-new-privileges`, the Docker default seccomp profile, `--init` (tini reaps subprocess zombies), and the bind-mount layout. See [File ownership](#file-ownership) below and [Threat model](security.md#threat-model).

### Cost

claude-docker does not add a cost to the statusline. Claude Code passes the session's cost so far to your statusline script as `.cost.total_cost_usd`, in the container as on the host; show it wherever your layout wants it.

For spend across sessions, run [`ccusage`](https://github.com/ryoppippi/ccusage) on demand; the image does not ship it. Run it from `~`, because `pnpm dlx` creates a `.pnpm-store/` in the current directory:

```bash
cd ~ && pnpm dlx ccusage@20.0.26 daily
```

It reads the transcripts in the `claude-code-home` volume, so it reports container sessions only, not host sessions.

### Viewing sessions in AgentsView

[AgentsView](https://github.com/kenn-io/agentsview) on the host misses your claude-docker sessions, so its session list and usage numbers are incomplete. The transcripts are in the `claude-code-home` volume, not in `~/.claude` on the host. The same goes for any other viewer that reads transcripts on the host.

To include them, run a second AgentsView in a container that reads the volume, and let the one on the host pull from it. [#323](https://github.com/schubergphilis/claude-docker/issues/323) has the full steps. Mount only `projects/`, read-only, because the volume also holds your Claude login:

```bash
--mount type=volume,src=claude-code-home,dst=/agents/claude,volume-subpath=projects,readonly
```

Run at least one `claude-docker` session first: the mount fails if `projects/` doesn't exist yet. `volume-subpath` needs Docker Engine 26 or podman 5.4, or later. With the `docker` CLI on a podman socket it needs podman 6.0: older versions ignore the option and mount the whole volume, login included.

`--ephemeral` sessions stay missing, because they don't use the volume. Both AgentsViews keep their own copy of the transcripts, including any secrets in them, and clearing `claude-code-home` doesn't remove those. Remove the reader container before you [clear the volume](security.md#threat-model): `docker volume rm` fails while it exists.

## File ownership

Files created inside the container appear on the host owned by the user who launched `claude-docker`, not by `root`. The wrapper forwards `HOST_UID` / `HOST_GID` and the in-container entrypoint creates a matching passwd entry and drops to it via `runuser` before exec'ing claude. Persistent state in the `claude-code-root` and `claude-code-home` named volumes is chowned on first start, so an existing volume from before this change is fixed up the next time you run `claude-docker`.

Running `claude-docker` as root is the exception: claude then runs as root with no capabilities, and the entrypoint skips the chown. A root run can't use a volume a non-root run has already chowned: it either fails at start or can't read the volume once claude is running. Use one or the other; see [Hardening](security.md#hardening).

Git's ownership check never refuses a workspace you own. `claude-docker` checks on the host that you own each workspace and its git directory (the `.git` directory, or for a worktree or submodule the git directory its `.git` file points to; a `.git` symlink is never trusted), and the entrypoint then trusts it in the container's system git config (`/etc/gitconfig`, `safe.directory = /workspaces/<name>` and the worktrees nested in it). That absorbs an owner the mount misreports, as Windows NTFS mounts always do (there every workspace is trusted, since ownership means nothing). A workspace that belongs to another host user gets no entry, and `claude-docker` says so at start: git refuses it as it would on the host, so another user's hooks or `core.fsmonitor` never run in your session. The exception is such a workspace passed inside one you own: the outer entry covers it, and `claude-docker` warns that it is trusted anyway. Git also still refuses a repository elsewhere in the container whose owner differs. Because the setting lives at system scope, a `GIT_CONFIG_*` export that adds entries doesn't remove it, and neither does a tool running git with a cleaned environment. Only a deliberate reset drops it: `GIT_CONFIG_NOSYSTEM=1`, or an empty `safe.directory` value. Don't add `safe.directory` entries to `~/.gitconfig`. Delete any that older sessions left there (`git config --global --unset-all safe.directory`). That file is in the persistent volume, so an entry such as `*` would keep widening trust beyond `/workspaces` in every later session.

Git in the container compares only a file's mtime and ctime (in whole seconds), size and mode to decide whether it changed: the entrypoint sets `core.checkStat = minimal` in the same system git config. On a virtualised bind mount, such as Docker Desktop's on macOS, the other stat fields can differ between two reads of an untouched file, and `git rebase` or `git cherry-pick` then abort on a clean tree with "Your local changes … would be overwritten" ([#229](https://github.com/schubergphilis/claude-docker/issues/229)). The cost is that git can miss an edit that keeps a file's size and lands in the same second as the last index update. The setting applies on every host and only to git in the container: your repo's `.git/config` and the host's git are untouched. To go back to git's default, run `git config --global core.checkStat default` in the container; it is kept on the `claude-code-root` volume.

## Git worktrees

Git worktrees embed the path between the worktree and its repo's `.git/` in two link files. By default those paths are absolute, so a worktree created on the host breaks inside the container (and vice versa) because the same files sit at different absolute paths in each environment.

**No host config change needed.** For every workspace whose `.git/config` is a regular file (i.e. the main repo, not a worktree pointer), `claude-docker` overlays a container-only copy of `.git/config` that declares `extensions.relativeWorktrees = true` and `worktree.useRelativePaths = true`. The host's on-disk `.git/config` is never touched. Worktrees created inside the container therefore get relative paths, and those link files are then portable to the host without any opt-in. A `.git` or `.git/config` that is a symlink is never followed, including one swapped in while `claude-docker` starts: that workspace gets no overlay, because the workspace is container-writable and following the link could copy a host file from outside it into the container.

This asymmetry is deliberate: the extension flag — when written into the host's `.git/config` — blinds tools that bundle an older libgit2 (notably `gitstatusd`, which powers the Powerlevel10k git prompt), because they refuse to open a v1 repo declaring an extension they don't know. Keeping the flag container-only sidesteps that.

To convert pre-existing absolute-path worktrees, ask Claude to run `git worktree repair --relative-paths <worktree-path>`, or type it yourself as `! git worktree repair --relative-paths <worktree-path>`. New worktrees added in the container get relative paths automatically.

**Repo config is read-only in a session.** The overlay is mounted read-only, so nothing in the container can change a repo's config: git commands that try print `could not write config file .git/config`, and the rest of the command still runs. In practice:

- `git push -u` pushes, but doesn't record the upstream branch. Push with `git push origin HEAD` instead.
- New branches don't track a remote branch: the image sets `branch.autoSetupMerge = false` in its system git config, so git doesn't attempt that write. Your repo or global config still overrides it.
- `git branch -d` deletes the branch, then prints the error while removing its (possibly empty) config section.
- `git remote add`, `git remote set-url`, `git branch --set-upstream-to` and `git config --local` fail. Change repo config on the host: the overlay is copied at start, so the next session sees it.

`claude-docker` prints a line about this at start, and tells Claude the same, so it doesn't try to fix the errors.

**Repo hooks are read-only in a session.** A hook written to `.git/hooks` would run on your host the next time you run git there, with your SSH agent and signing keys. So for each read-write workspace whose `.git` is a directory, `claude-docker` copies `.git/hooks` at start and mounts the copy read-only over it. Existing hooks still run in the container, and the session can't add, change or remove one through that workspace. In practice:

- Hook installers fail in a session: `pre-commit install`, or a `prepare` script that writes `.git/hooks`. Install hooks on the host; the next session copies them. (Husky v9 sets `core.hooksPath` instead, which the read-only repo config already refuses.)
- A hook you add on the host during a session shows up in the next one.
- A repo with no `.git/hooks` gets an empty one, created on the host as you, so the container engine doesn't create it owned by root.
- A hook that is a symlink into the repo (`pre-commit -> ../../scripts/pre-commit`, or an absolute path inside the workspace) is kept as a link, pointing at the same file in the container, so it runs the repo's current script. A link to a file outside the workspace is left out with a warning at start: that file isn't in the container.
- A `.git/hooks` that is a symlink is not followed: that workspace gets no read-only hooks, and `claude-docker` warns at start.
- A repo that is also reachable through another read-write workspace, such as `claude-docker ~/git/repo ~/git`, keeps writable hooks under that other path (`/workspaces/git/repo/.git/hooks`). Pass the repo on its own, or the parent with `--ro`, when that matters.
- A read-only workspace (`--ro`, `--ro=PATH`) is left alone, since it is read-only already.

`claude-docker` prints a line about this at start, and tells Claude the same.

This keeps your repo config and hooks as you left them in the common case. It is a guardrail, not a security boundary: the rest of `.git` stays writable, and a submodule's hooks or config, a nested repository, or the same repo reached through a parent workspace can still run code on the host. Making whole workspaces read-only would close those routes, but at too high a cost for everyday use; use `--ro` where a repo is untrusted. See [Threat model](security.md#threat-model).

**Fallback — `git worktree repair` (no flag):** ask Claude to run it, or type `! git worktree repair`.

Use this when you passed a repo and a _sibling_ worktree as separate workspace args (`claude-docker ~/repo ~/repo-feature`). Sibling-flattened mounts collapse the parent directory, so the relative offset between worktree and repo is not preserved by the bind mount and relative paths can't help.

**A worktree without its main repo:** when you pass a worktree whose main repo isn't one of the workspaces (common with tools that keep worktrees outside the repo, such as `git worktree add ../x`), its `.git` file names a path in the main repo's `.git/` that doesn't exist in the container, and git fails there with `fatal: not a git repository`. `claude-docker` asks at startup whether to mount what git needs from the main repo's `.git` directory, read-only at that same path:

```
claude-docker: '/Users/me/wt' is a git worktree. Mount its repository's .git (/Users/me/repo/.git) read-only? [Y/n]
```

Say yes (or press Enter) and `git status`, `git log` and `git diff` work in the worktree; `git add`, `git commit` and anything else that writes fail, so do those on the host. Claude is told so at start, so it leaves commits to you. What is mounted is `HEAD`, `objects`, `refs` (with `packed-refs`, `reftable` and `shallow` when there) and this worktree's own `worktrees/<name>` entry. The repo's config is replaced by a copy holding only `core.repositoryformatversion` and `extensions.*`, so remote URLs, credentials, hooks and `core.fsmonitor` stay on the host; a `config.worktree` keeps only its sparse-checkout settings. Hooks, reflogs, other worktrees' entries, submodule repos and LFS objects are not mounted, and neither are the main repo's files outside `.git`. Every branch's history is still readable, since it shares the object store. Say no and git keeps failing there, with a warning. `claude-docker` asks once per repo, and only for a worktree whose git directory you own. Set `CLAUDE_DOCKER_WORKTREE_GITDIR` to answer in advance: `ro` mounts without asking, `off` never mounts, `ask` is the default. Without a terminal to ask on (a script, piped input), nothing is mounted unless it is `ro`. The offer is not made on Windows, without `git` on the host, for a worktree whose `.git` file names a relative path, for a submodule, or for a path holding `:`, `,` or a control character. It is also not made unless the pointer leads to a real git directory (with `HEAD`, `objects` and `refs`) through its `worktrees/<name>` entry with no symlink in between, and that entry names this worktree back, so a `.git` file rewritten from inside the container can't get any other host directory mounted. All of that is checked again just before the container starts, along with the repo still being the same directory and nothing mounted being a symlink, so a swap made while you answer is caught. To commit from the container, pass the main repo as a workspace too (see the fallback above).

**Why these parts and not the whole `.git`:** the mount is kept small so that the session gets what git needs to read the worktree and nothing more. It is a mount rather than a copy so that it stays live: `objects`, `refs` and the worktree's entry are directories, so commits, fetches and new branches made on the host show up in the session right away. Mounting the whole `.git` with the cleaned config laid over the real one would keep everything live, but it leaks the real config: git on the host rewrites its config by replacing the file (`git push -u`, `git branch --set-upstream-to`), and the session then sees the real one, tokens included. The cost of mounting files one by one: `packed-refs`, `HEAD` and `shallow` are single files, and when git on the host replaces one, the session loses it. On Docker Desktop the file is then gone from the session; elsewhere the session may keep seeing it as it was. What that does:

- `packed-refs` (replaced by deleting a branch held in it, `git fetch --prune`, `git gc`): the session loses the refs in it, and git there may report `your current branch ... does not have any commits yet`.
- `HEAD`, the main checkout's (replaced by a checkout or switch there): git in the worktree keeps working, since the worktree has its own `HEAD`; only `git worktree list` shows the main checkout as `0000000 (detached HEAD)`, and `git branch` stops marking its branch.
- `shallow`, in a shallow clone (replaced by `git fetch --deepen` or `--depth`): `git log` stops at the old boundary with `Could not read <commit>`.

Nothing on the host is affected, since the mount is read-only. Restart the session to see them again.

**Caveats:**

- The overlay only applies to workspaces whose `.git` is a real directory (the main repo). If you mount only a worktree without its main repo, no config or hooks overlay is created for it: git works there through the read-only mount offered above, but can't commit. Mount the main repo alongside to work in the worktree read-write.
- Relative paths assume the worktree's location relative to the repo's `.git/` is the same in both environments. Nested layouts (e.g. `<repo>/.claude/worktrees/<name>`) always satisfy this; moving a worktree to a totally different parent dir breaks both relative and absolute setups.

## Networks without DNS

The container uses the host's DNS server but not the host's `/etc/hosts`, so a forge reachable on the host only through an `/etc/hosts` entry doesn't resolve inside it, and `git push` over HTTPS, `gh`, `glab` and `az` fail. Set `CLAUDE_DOCKER_ADD_HOSTS` to the same entries, comma-separated:

```bash
export CLAUDE_DOCKER_ADD_HOSTS=gitlab.example.com:10.1.2.3,devops.example.com:10.1.2.4
```

Each entry is passed to the runtime as `--add-host`, and so lands in the container's `/etc/hosts`; the `--gh` auth-proxy sidecar gets them too, and so does the `--egress-lock` proxy, which resolves every name the session connects to. Under `--egress-allowlist` an entry decides where a listed name connects, not whether it may: the name must still be on the [allowlist](auth.md#egress-allowlist), and the session's `.meta` records the entries. Under `--gh`, entries for `github.com`, `api.github.com` and `uploads.github.com` are skipped for the agent container with a warning, since those must resolve to the sidecar. The same holds for an entry for a `--secrets` host. An entry that isn't `host:ip` stops `claude-docker` before any container starts.

## Pasting images

`Cmd-V` to paste a clipboard image doesn't work inside the container — Claude Code reads the macOS clipboard via OS APIs that a Linux container can't reach. Workaround: save the image into any workspace you mounted (e.g. `Cmd-Shift-4` to Desktop, then move it into `~/repo`) and reference it from Claude with `@screenshot.png`.

## Split-pane agent teams

Claude's teammate feature needs tmux. Two modes:

| Flag               | Env var equivalent      | Effect                                                                                                 |
| ------------------ | ----------------------- | ------------------------------------------------------------------------------------------------------ |
| _(none — default)_ | _(unset)_               | No tmux. Teammates fall back to Claude's **in-process** mode; cycle with Shift+Down.                   |
| `--tmux`           | `CLAUDE_DOCKER_TMUX=1`  | Plain tmux. Teammates = tmux splits in one terminal tab; switch with `C-b` + arrow keys. Any terminal. |
| `--iterm`          | `CLAUDE_DOCKER_TMUX=cc` | `tmux -CC` (iTerm2 control mode). Teammates = **native iTerm2 panes/tabs**. macOS + iTerm2 only.       |

The env vars are handy for `export` in your shell rc; the flags are handy for one-offs. Both modes need `teammateMode` set in `settings.docker.json` — see [`examples/settings.docker.json`](../examples/settings.docker.json). The image already bakes in `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1`, so you don't need to add that env var yourself.

### iTerm2 tips for `cc` mode

- Launch from a tab that is **not** already inside a host `tmux -CC` session — nesting degrades the inner server to plain splits.
- iTerm2 → Settings → General → tmux → Attaching → **"When attaching, restore windows as:"** → `Tabs in the attaching window` keeps the gateway and Claude's content inside one iTerm2 window (default is `Native windows`, which spawns a separate window).
- iTerm2 → Settings → General → tmux → **"Automatically bury the tmux client session after connecting"** → hides the `** tmux mode started **` gateway tab on attach so only the Claude tab is visible. Retrieve the gateway later via Session → Buried Sessions if needed.
- The UTF-8 warning from earlier builds is resolved — the image sets `LANG=C.UTF-8` and `run.sh` passes `tmux -u`.

## Extending the image

When a project needs extra tooling (language runtimes, package managers, project-scoped CLIs) that doesn't belong in the base image, build a child image and reuse this wrapper via the `CLAUDE_DOCKER_IMAGE` env var — no need to fork `run.sh`.

In the child repo:

```dockerfile
# .claude-docker/Dockerfile
FROM claude-code:local
RUN ...   # add your extras here
```

```bash
#!/usr/bin/env bash
# claude-docker (project-root entrypoint)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
IMAGE="claude-code-myproject:local"
docker build -t "$IMAGE" "$here/.claude-docker"
CLAUDE_DOCKER_IMAGE="$IMAGE" exec claude-docker "$@"
```

The child Dockerfile uses `FROM claude-code:local` (locally-built tag) — assumes the base has been built once on the host. Every wrapper flag (`--aws`, `--gh`, `--ephemeral`, `--ro`, `--iterm`, …) keeps working because the child script just exec's into this one with a different image tag.

The base image's npm release-age window (see the [threat model](security.md#threat-model)) also applies to a child build: `RUN npm install -g <pkg>@<version>` fails for a version published less than a day ago. Pass `--min-release-age=0` to install such a pin. To keep the window, append to `/usr/etc/npmrc` instead of overwriting it.

### Example: Go

Go is not in the base image: a project's language runtimes are fetched per project or go in a child image. This child image installs a pinned Go toolchain the way the base image once did, from the official `go.dev` tarball with its sha256 checked at build time:

```dockerfile
# .claude-docker/Dockerfile
FROM claude-code:local

# Keep this block above your frequently edited RUN and COPY lines, so the
# Go download stays in the build cache.
#
# Bump the version and both hashes together. Take each sha256 from
# https://go.dev/dl/ and confirm it equals the hash of a tarball you downloaded
# yourself, ideally from another network: neither source alone is independent.
ARG GO_VERSION=1.26.11
ARG GO_SHA256_AMD64=9849f4e04ee35303714e34fbc3ac8ab44ea3e448a95aa182f91e3b9b79c710ec
ARG GO_SHA256_ARM64=6c2f29b458b5add0835f18b776f69c8881a6d88428f1484a6da55755e620757e
RUN ARCH=$(dpkg --print-architecture); \
    case "$ARCH" in \
      amd64) SHA="${GO_SHA256_AMD64}" ;; \
      arm64) SHA="${GO_SHA256_ARM64}" ;; \
      *) echo "Unsupported arch for go: $ARCH" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-${ARCH}.tar.gz" -o /tmp/go.tar.gz \
 && echo "${SHA}  /tmp/go.tar.gz" | sha256sum -c - \
 && tar -C /usr/local -xzf /tmp/go.tar.gz \
 && rm /tmp/go.tar.gz \
 && rm -rf /usr/local/go/api /usr/local/go/test \
 && find /usr/local/go/src -type d -name testdata -prune -exec rm -rf {} + \
 && /usr/local/go/bin/go version

# /usr/local/go/bin is root-owned, so it goes first: the pinned `go` wins over
# anything in /root/.local/bin. /root/go/bin is on the persistent
# claude-code-root volume and agent-writable, so it goes last, after the system
# paths: a binary left there must not shadow git, gh or aws on a later run.
ENV GOROOT=/usr/local/go \
    GOPATH=/root/go \
    GOBIN=/root/go/bin \
    PATH="/usr/local/go/bin:${PATH}:/root/go/bin"
```

The PATH order covers binary shadowing only: the Go module cache (`GOPATH`) and Go's config file (`GOENV`, under `/root/.config/go`) live on the same persistent volume, as the rc files in the [threat model](security.md#threat-model) do. A child image can add `GOTOOLCHAIN=local` and `GOENV=off` to its `ENV` so a planted toolchain or `go env` file cannot take effect; the module cache itself stays on the volume (`go mod verify` checks it).

The pin and its upkeep are the child image's: the base image no longer tracks Go releases or scans for Go CVEs. With `GOTOOLCHAIN` at its default `auto`, a `go.mod` that asks for a newer Go downloads that toolchain at runtime; set `GOTOOLCHAIN=local` to refuse it ([Go toolchains](https://go.dev/doc/toolchain)).

Any extra package managers a child image installs (rustup, go, ruby, etc.) _add_ to the runtime code-fetch surface noted under [Threat model](security.md#threat-model) — they don't replace the existing `npx`/`pnpm dlx`/`uvx` primitives.
