# host-config-parity

## Purpose

Make the container feel like the user's host Claude Code: same statusline, skills, agents, commands, global preferences, and a container-specific `settings.docker.json` when the user provides one — without copying macOS-only configuration or host-filesystem hooks that would misfire inside the Linux container.

The host config directory defaults to `~/.claude` but is configurable via `--claude-dir=PATH` or the `CLAUDE_DOCKER_CONFIG_DIR` env var. This supports users who maintain multiple Claude profiles (e.g. one for API key usage, one for a Claude Enterprise subscription), each with its own config directory, OAuth token, and conversation history.

## Requirements

### Requirement: Configurable host config directory

`run.sh` SHALL read all host config items from a single base directory. The base directory defaults to `~/.claude` and MAY be overridden with `--claude-dir=PATH` (flag) or `CLAUDE_DOCKER_CONFIG_DIR` (env var). When both are provided, the flag takes precedence.

#### Scenario: Alternate config dir is used

- **GIVEN** `~/.claude-anthropic/` contains a `commands/` directory with custom slash commands
- **WHEN** user runs `claude-docker --claude-dir=~/.claude-anthropic ~/repo`
- **THEN** `/root/.claude/commands/` in the container contains the commands from `~/.claude-anthropic/commands/`

#### Scenario: Env var sets the config dir

- **GIVEN** `CLAUDE_DOCKER_CONFIG_DIR=~/.claude-anthropic` is set in the environment
- **WHEN** user runs `claude-docker ~/repo`
- **THEN** config items are loaded from `~/.claude-anthropic/` as if `--claude-dir=~/.claude-anthropic` had been passed

### Requirement: Bind-mount host Claude config items

`run.sh` SHALL copy the following host items (when present) into the stage directory and bind-mount the copies read-only into the container at the equivalent `/root/.claude/` path: `agents/`, `skills/`, `commands/`, `themes/`, `CLAUDE.md`, `statusline-command.sh` (mounted as `statusline-command.original.sh` behind the wrapper). `plugins.docker/` is copied the same way and mounted read-only at `/run/claude-docker/plugins` instead (see "Load forwarded plugins"). No host path of these items SHALL be bind-mounted directly. Symlinks are handled at three levels:

1. **Item**: `$CLAUDE_CONFIG_DIR/<item>` may be one symlink. Its target, with trailing slashes removed, is used when it exists, does not end in `.` or `..`, and is not itself a symlink; otherwise the item is skipped with a warning.
2. **Entry**: each entry directly inside `agents/`, `skills/`, `commands/`, `themes/` or `plugins.docker/` may likewise be one symlink, to a directory or a file, which is copied in its place. When the item itself is a symlink, its entries SHALL get no hop of their own and SHALL be treated as rule 3 treats links inside a copied entry: the item's target may be a directory a session can write, so a link there may not be the user's.
3. **Inside a copied entry**: no symlink SHALL be followed. A symlink SHALL be kept as a symlink only when its target is relative, consists of leading `../` components (no more than its depth below the entry) followed by plain names, and so resolves inside the copied entry; any other symlink SHALL be skipped with a warning. A `.git` entry inside a copied entry SHALL NOT be copied.

Every file and directory SHALL be read without following a symlink that was swapped in while `run.sh` reads it: each directory is entered and checked to be the inode `lstat` names, and each file is opened and checked to be the inode `lstat` names. A session can write any workspace, and link targets often live in a repo the user also opens as one, so following a link there could copy another host file into the container.

The stage directory MUST reside under `$HOME` (e.g. `$HOME/.cache/claude-docker/host.XXXXXX`). Colima's default mount config exposes only `$HOME` (`/Users/$USER`) to its Linux VM — `/tmp` and `$TMPDIR` are NOT shared. A bind-mount sourced from outside `$HOME` starts without error but silently yields an empty mountpoint inside the container under Colima. Docker Desktop also shares `$HOME` (under `/Users`), so `$HOME` is the one stage location that works on both runtimes.

Host `hooks/` and the `hooks` settings key are intentionally NOT carried over — host hooks exist to protect the host filesystem, which Docker already isolates. Hooks declared by a plugin loaded from `plugins.docker/` are not host hooks: the user approved that plugin to run in the container, so its hooks run as the plugin defines them.

The host's `plugins/` directory is NOT carried over: it is Claude Code's own marketplace and cache state, records absolute host paths, and holds plugins installed for the host OS.

`themes/` is mounted read-only like the other directory items, not seed-copied like `settings.json`: selecting a theme writes `settings.json`, which is already writable, while saving a theme from Claude Code's in-session theme editor writes into `themes/` and SHALL fail rather than silently diverge from the host copy. Themes are edited on the host.

#### Scenario: Skills via symlinks resolve in container

- **GIVEN** `~/.claude/skills/create-team` is a symlink to `~/repos/shared-config/skills/create-team`
- **WHEN** user runs `claude-docker`
- **THEN** `/root/.claude/skills/create-team/` in the container contains the skill files (not a dangling symlink)

#### Scenario: Top-level directory symlink resolves in container

- **GIVEN** `~/.claude-anthropic/commands` is a symlink to `~/claude-config/commands`
- **WHEN** user runs `claude-docker --claude-dir=~/.claude-anthropic ~/repo`
- **THEN** `/root/.claude/commands/` in the container contains the files from `~/claude-config/commands/`

#### Scenario: Custom theme via symlinked themes dir resolves in container

- **GIVEN** `~/.claude/themes` is a symlink to a real directory containing `my-theme.json`
- **AND** `~/.claude/settings.docker.json` sets `"theme": "custom:my-theme"`
- **WHEN** user runs `claude-docker` and `claude` starts
- **THEN** `/root/.claude/themes/my-theme.json` in the container is a regular file with the host theme's contents
- **AND** the custom theme applies in the session

#### Scenario: Plugin checkout via symlink is copied without its git history

- **GIVEN** `~/.claude/plugins.docker/my-plugin` is a symlink to a git checkout `~/git-work/my-plugin` that overlaps no writable workspace
- **AND** the user has approved its current contents
- **WHEN** user runs `claude-docker`
- **THEN** `/run/claude-docker/plugins/my-plugin/` in the container is a read-only copy of the checkout's files
- **AND** it contains no `.git` entry

#### Scenario: Host plugin state is not forwarded

- **GIVEN** the host has `~/.claude/plugins/` with installed marketplace plugins
- **WHEN** user runs `claude-docker`
- **THEN** nothing from the host `~/.claude/plugins/` is copied or mounted into the container

#### Scenario: Statusline renders in container

- **GIVEN** host has `~/.claude/statusline-command.sh`
- **WHEN** user runs `claude-docker` and `claude` starts
- **THEN** the statusline renders using a copy of the host-provided script

#### Scenario: Relative links inside a linked skill are kept

- **GIVEN** `~/.claude/skills/foo` links to `~/repos/x/skills/foo`, which contains `entry -> lib/run.sh` and `lib/up -> ../SKILL.md`
- **WHEN** user runs `claude-docker`
- **THEN** both links exist in `/root/.claude/skills/foo/` and resolve to the copied files

#### Scenario: A link planted inside a linked skill is not followed

- **GIVEN** `~/.claude/skills/foo` links to `~/repos/x/skills/foo`, and a session has added `key -> ~/.ssh/id_ed25519`, `rel -> ../../../.ssh/id_ed25519` and `lib/root -> ../..` there
- **WHEN** user runs `claude-docker`
- **THEN** none of those links, nor the key's contents, appear in the stage directory or the container
- **AND** `run.sh` prints a `claude-docker: skipping` warning naming each skipped link

#### Scenario: A link planted in a linked item's target is not followed

- **GIVEN** `~/.claude/skills` is a symlink to `~/dotfiles/claude/skills`, and `~/dotfiles` is open as a workspace
- **AND** a session has created `~/dotfiles/claude/skills/x` as a symlink to `~/.ssh`
- **WHEN** user next runs `claude-docker`
- **THEN** `x` is skipped with a warning
- **AND** nothing from `~/.ssh` is copied into the container

#### Scenario: A link chain is refused

- **GIVEN** `~/.claude/skills` is a symlink to `~/hop`, itself a symlink to a directory; or `~/.claude/skills/foo` links to a path (with or without a trailing slash) a session has replaced with a symlink; or `~/.claude/CLAUDE.md` links to a file that is a symlink
- **WHEN** user runs `claude-docker`
- **THEN** that item or entry is not copied or mounted, and `run.sh` prints a `claude-docker: skipping` warning

### Requirement: Container-specific settings file

When `$CLAUDE_CONFIG_DIR/settings.docker.json` exists, `run.sh` SHALL copy it into the stage directory under the same symlink rules as `CLAUDE.md` (at most one symlink, to a regular file) and bind-mount the copy read-only at the seed path `/run/claude-docker/settings.json`, and `entrypoint.sh` SHALL copy the seed to `/root/.claude/settings.json` at container start. The container-side `settings.json` MUST be a regular file, not a mountpoint: Claude Code persists settings by renaming a tmp file over `settings.json`, and `rename()` over a mountpoint fails with `EBUSY`, which would break every in-session settings change. In-session changes therefore save successfully, last for that container run, and are overwritten from the host file on the next start; nothing is ever written back to the host. When absent, no settings file is seeded and any `settings.json` already in the persistent home volume is left as-is. The regular `settings.json` is never forwarded automatically — users maintain `settings.docker.json` explicitly to prevent silent drift between host and container behaviour.

#### Scenario: Container uses dedicated settings file

- **GIVEN** `~/.claude/settings.docker.json` contains `{"effortLevel": "high"}`
- **WHEN** user runs `claude-docker`
- **THEN** `/root/.claude/settings.json` in the container is a writable copy of that file

#### Scenario: In-session settings change saves without EBUSY

- **GIVEN** the container started with a seeded `/root/.claude/settings.json`
- **WHEN** Claude Code renames a tmp file over `/root/.claude/settings.json` (e.g. the user changes effort or model in-session)
- **THEN** the rename succeeds and the change applies for the rest of the run
- **AND** the host `settings.docker.json` is unchanged
- **AND** the next container start re-seeds `settings.json` from the host file

#### Scenario: Alternate config dir with settings.docker.json

- **GIVEN** `~/.claude-anthropic/settings.docker.json` exists
- **WHEN** user runs `claude-docker --claude-dir=~/.claude-anthropic ~/repo`
- **THEN** `/root/.claude/settings.json` in the container is a copy of `~/.claude-anthropic/settings.docker.json`

#### Scenario: No settings file

- **GIVEN** `settings.docker.json` does not exist in the config dir
- **WHEN** user runs `claude-docker`
- **THEN** the container starts without a host-derived `settings.json` seed and Claude uses defaults (or whatever a previous run persisted in the home volume)

### Requirement: IS_SANDBOX env for root + dangerous-skip-permissions

The image SHALL set `IS_SANDBOX=1` so `claude --dangerously-skip-permissions` (and the `--yolo` shortcut) work in the legacy `HOST_UID=0` fall-through path where the entrypoint does not drop privileges. In steady state the entrypoint drops the container to the host UID before exec'ing claude, so the root-user check does not trigger and `IS_SANDBOX=1` is not load-bearing. The container narrows blast radius compared to using the flag on the host, but is not a full sandbox — see the project's threat-model documentation.

#### Scenario: YOLO works in container

- **WHEN** user runs `claude-docker --yolo`
- **THEN** `claude --dangerously-skip-permissions` launches without the root refusal error

### Requirement: Forward terminal colour capability

`run.sh` SHALL forward the host's `COLORTERM` to the container alongside `TERM`, when it is set. Claude Code picks truecolor or 256-colour output from these variables; without `COLORTERM` it falls back to 256 colours in the container and renders custom theme colours rounded to the nearest palette entry, so a theme looks different from the host. When `COLORTERM` is unset on the host it SHALL stay unset in the container.

#### Scenario: Truecolor terminal renders exact theme colours

- **GIVEN** the host terminal sets `COLORTERM=truecolor`
- **WHEN** user runs `claude-docker`
- **THEN** `COLORTERM=truecolor` is set in the container
- **AND** Claude Code renders custom theme colours as 24-bit escape sequences, as it does on the host

### Requirement: Ghostty terminal type resolves in the container

The image SHALL resolve `TERM=xterm-ghostty`, the value Ghostty sets and `run.sh` forwards, to a terminfo entry. The entry SHALL come from the image's `ncurses-term` package: the build SHALL alias `xterm-ghostty` to the package's `ghostty` entry. The build SHALL fail if `infocmp xterm-ghostty` does not resolve.

#### Scenario: ncurses programs recognise Ghostty

- **GIVEN** the host terminal is Ghostty, with `TERM=xterm-ghostty`
- **WHEN** user runs `claude-docker` and, inside the container, `tput colors`
- **THEN** `tput` succeeds instead of failing with `unknown terminal "xterm-ghostty"`

#### Scenario: Entry comes from the image's package

- **WHEN** a reader inspects how the image provides `xterm-ghostty`
- **THEN** it is a link to the `ghostty` entry shipped by `ncurses-term`
- **AND** no terminfo source is downloaded or vendored into the repository

### Requirement: Load forwarded plugins

When a plugin from `plugins.docker/` is approved, `run.sh` SHALL mount the staged copies of the approved ones read-only at `/run/claude-docker/plugins.src`, pass their approved manifest hashes to the entrypoint, and pass `--plugin-dir /run/claude-docker/plugins` to `claude`. Loading SHALL need no marketplace, clone or forge credential. When no plugin is mounted, `run.sh` SHALL add no `--plugin-dir`. `--plugin-dir` flags the user gives after `--` SHALL still be passed.

#### Scenario: Forwarded plugin is available in the session

- **GIVEN** `~/.claude/plugins.docker/my-plugin` holds an approved plugin with a `hello` skill
- **WHEN** user runs `claude-docker ~/repo`
- **THEN** `claude` is started with `--plugin-dir /run/claude-docker/plugins`
- **AND** the skill `my-plugin:hello` is available in the session

#### Scenario: Forwarded plugin loads without a forge credential or open egress

- **GIVEN** `~/.claude/plugins.docker/` holds an approved plugin whose source repository needs a forge credential to clone
- **WHEN** user runs `claude-docker --ephemeral --egress-lock --egress-allowlist=<empty file> ~/repo` with no credential flags
- **THEN** the plugin loads in the session

#### Scenario: No folder, no flag

- **GIVEN** `~/.claude/plugins.docker/` does not exist, or none of its plugins is approved
- **WHEN** user runs `claude-docker ~/repo`
- **THEN** `claude` is started without a `--plugin-dir` flag added by `run.sh`

#### Scenario: User plugin-dir flags are kept

- **GIVEN** `~/.claude/plugins.docker/` holds an approved plugin
- **WHEN** user runs `claude-docker ~/repo -- --plugin-dir /workspaces/repo/my-plugin`
- **THEN** `claude` is started with both `--plugin-dir /run/claude-docker/plugins` and `--plugin-dir /workspaces/repo/my-plugin`

### Requirement: The entrypoint loads only a verified copy

The entrypoint SHALL copy each plugin `run.sh` lists, and nothing else, from `/run/claude-docker/plugins.src` into `/run/claude-docker/plugins` on the container's own filesystem, outside `/root` and owned by root. It SHALL keep a plugin there only when its copy's manifest hashes to the approved hash. A plugin that doesn't match SHALL be left out with an error, and the session SHALL start without it.

#### Scenario: The loaded plugin cannot be changed from the session

- **GIVEN** a plugin was loaded from `/run/claude-docker/plugins/` in a session running as a non-root user
- **WHEN** the session tries to write a file under `/run/claude-docker/plugins/`
- **THEN** the write fails

#### Scenario: The stage folder changes after approval

- **GIVEN** the user approved `my-plugin` at the prompt
- **WHEN** a file in its staged copy on the host is changed, added or removed before the entrypoint copies it
- **THEN** the entrypoint does not put `my-plugin` in `/run/claude-docker/plugins/`, prints an error naming it, and the session starts without it

### Requirement: Forwarded plugins need approval on the host

`run.sh` SHALL hash each staged plugin over its relative paths, entry types, executable bits, and file contents or link targets, and mount it only if that matches the contents the user last approved. Approval state SHALL be kept on the host under `$XDG_STATE_HOME/claude-docker/` (default `~/.local/state/claude-docker/`; a relative `XDG_STATE_HOME` is refused), per config dir and plugin, and SHALL NOT be mounted. A plugin that is not mounted SHALL NOT be passed to `claude`.

#### Scenario: Unchanged approved plugin loads without a prompt

- **GIVEN** the user approved `my-plugin` at a previous launch and its files have not changed
- **WHEN** user runs `claude-docker ~/repo`
- **THEN** the plugin is mounted and loaded without a prompt

#### Scenario: Changed plugin is listed and needs approval

- **GIVEN** the user approved `my-plugin`, and since then `hooks/hooks.json` was changed and `scripts/new.sh` added
- **WHEN** user runs `claude-docker ~/repo` at a terminal
- **THEN** `run.sh` names the plugin, says how many files differ and how many may run code, lists `hooks/hooks.json` as changed and `scripts/new.sh` as added, both marked as files that may run code, and asks whether to load it, defaulting to no
- **AND** on yes the plugin loads and the new contents are recorded as approved
- **AND** on any other answer the plugin is not mounted, and the next launch asks again

#### Scenario: New plugin needs approval

- **GIVEN** a directory `x/` holding a plugin manifest and hooks has appeared in `~/.claude/plugins.docker/`
- **WHEN** user runs `claude-docker ~/repo` at a terminal
- **THEN** `run.sh` lists its files and asks before loading it

#### Scenario: No terminal, no unapproved plugin

- **GIVEN** a plugin in `~/.claude/plugins.docker/` is new or changed
- **WHEN** `claude-docker` runs without a terminal on stdin or stderr
- **THEN** that plugin is not mounted, and `run.sh` prints a warning saying how to approve it
- **AND** approved, unchanged plugins still load

#### Scenario: Approval is per config dir

- **GIVEN** the user approved `my-plugin` under `~/.claude`
- **WHEN** user runs `claude-docker --claude-dir=~/.claude-work ~/repo` and `~/.claude-work/plugins.docker/my-plugin` exists
- **THEN** that plugin needs its own approval

### Requirement: The approval prompt shows every change truthfully

The approval prompt SHALL list changed folders as well as files, mark every changed file as one that may run code except a non-executable image or a file named exactly `README`, `LICENSE`, `LICENCE`, `COPYING`, `NOTICE` or `CHANGELOG` (bare, `.md` or `.txt`), list those first, print at most 40 entries with a count of the rest, and name the staged copy to review. A plugin with a file name holding anything but printable ASCII, or a backslash, SHALL be left out with a warning and never listed.

#### Scenario: Escape sequence in a file name

- **GIVEN** a session has added a file whose name holds a terminal escape sequence to a plugin's checkout
- **WHEN** user runs `claude-docker ~/repo` at a terminal
- **THEN** that plugin is not mounted or loaded, no prompt is shown for it, and `run.sh` prints a warning

#### Scenario: Control or bidi character in a file name

- **GIVEN** a plugin's checkout has a file whose name holds a C1 control character or a right-to-left override
- **WHEN** user runs `claude-docker ~/repo` at a terminal
- **THEN** that plugin is not mounted or loaded, no prompt is shown for it, and `run.sh` prints a warning

#### Scenario: Skill files may run code

- **GIVEN** a plugin update changes `skills/x/SKILL.md` and `README.md`
- **WHEN** user runs `claude-docker ~/repo` at a terminal
- **THEN** the prompt marks `skills/x/SKILL.md` as a file that may run code, and does not mark `README.md`

#### Scenario: A script named like a README

- **GIVEN** a plugin update adds `hooks/README.sh`
- **WHEN** user runs `claude-docker ~/repo` at a terminal
- **THEN** the prompt marks `hooks/README.sh` as a file that may run code

#### Scenario: Only a folder changed

- **GIVEN** the only change to an approved plugin is a new empty folder `empty/`
- **WHEN** user runs `claude-docker ~/repo` at a terminal
- **THEN** the prompt lists `empty/` as added, and says 1 entry differs and none may run code

#### Scenario: Long change list

- **GIVEN** a plugin update changes 51 files, one of them a script
- **WHEN** user runs `claude-docker ~/repo` at a terminal
- **THEN** the prompt says 51 entries differ and 1 may run code, lists the script first, and ends with a count of the entries not listed

### Requirement: No forwarded plugin from a writable workspace

`run.sh` SHALL leave out, with a warning, any plugin whose resolved target overlaps a writable workspace of the session (is one, lies inside one, or contains one), whose git directory or common git directory overlaps one, or whose `.git` can't be resolved. Every plugin SHALL be left out when the `plugins.docker` folder, the config dir or the approval store overlaps one. Directories SHALL be compared by device and inode. There SHALL be no override.

#### Scenario: Plugin checkout open as a workspace

- **GIVEN** `~/.claude/plugins.docker/my-plugin` links to `~/git-work/my-plugin`
- **WHEN** user runs `claude-docker ~/git-work/my-plugin`, `claude-docker ~/git-work`, or `claude-docker ~/git-work/my-plugin/hooks`
- **THEN** the plugin is not mounted or loaded, and `run.sh` prints a warning naming it and the workspace

#### Scenario: Read-only workspace does not count

- **GIVEN** `~/.claude/plugins.docker/my-plugin` links to `~/git-work/my-plugin`
- **WHEN** user runs `claude-docker ~/repo --ro=~/git-work/my-plugin`
- **THEN** the plugin is approved or prompted for as usual and loads when approved

#### Scenario: Worktree of a workspace repository

- **GIVEN** `~/.claude/plugins.docker/p` links to a git worktree whose common git directory is inside the writable workspace `~/git-work/p-main`
- **WHEN** user runs `claude-docker ~/git-work/p-main`
- **THEN** the plugin is not mounted or loaded, and `run.sh` prints a warning

#### Scenario: Approvals in a writable workspace

- **GIVEN** `~/.local` holds the approval store
- **WHEN** user runs `claude-docker ~/.local`
- **THEN** `run.sh` does not start the session, and says which workspace overlaps which folder (see "No session can reach the stage or state folders")

#### Scenario: Path written in another case

- **GIVEN** a case-insensitive host filesystem, and `~/.claude/plugins.docker/p` links to `~/git-work/p`
- **WHEN** user runs `claude-docker ~/Git-Work/P`
- **THEN** the plugin is not mounted or loaded

### Requirement: No session can reach the stage or state folders

`run.sh` SHALL refuse to start a session when a writable workspace overlaps (is, lies inside, or contains) the stage root `~/.cache/claude-docker` or the state folder `$XDG_STATE_HOME/claude-docker` (default `~/.local/state/claude-docker`), compared by device and inode, before anything is staged. It SHALL also refuse when either folder is a symlink, or exists and is not a directory owned by the user. A read-only workspace SHALL NOT count. There SHALL be no override.

#### Scenario: Home folder as a writable workspace

- **WHEN** user runs `claude-docker ~`
- **THEN** `run.sh` does not start the session, names the workspace and the folder it overlaps, and suggests a narrower folder or `--ro=PATH`

#### Scenario: Home folder read-only

- **WHEN** user runs `claude-docker ~/repo --ro=~`
- **THEN** the session starts

#### Scenario: Planted stage root link

- **GIVEN** `~/.cache/claude-docker` is a symlink
- **WHEN** user runs `claude-docker ~/repo`
- **THEN** `run.sh` does not start the session, and says the folder must be a directory owned by the user

### Requirement: Per-session data for forwarded plugins

For each plugin it mounts, `run.sh` SHALL mount an empty tmpfs at the data directory Claude Code gives it: `/root/.claude/plugins/data/<id>-inline`, where `<id>` is the plugin's top-level `name` with every character other than a letter, digit, `_` or `-` replaced by `-`. A plugin without exactly one top-level `name` matching `^[a-z0-9][a-z0-9._-]*$`, with a JSON escape in a top-level key, or with the same name as one already mounted, SHALL be left out with a warning.

#### Scenario: Plugin data does not persist

- **GIVEN** a forwarded plugin's hook writes a file to `${CLAUDE_PLUGIN_DATA}`
- **WHEN** the session ends and the user starts a new one
- **THEN** the file is not there, and nothing under `/root/.claude/plugins/data/` on the volume changed

#### Scenario: Dotted plugin name

- **GIVEN** a forwarded plugin named `my.plug_x`
- **WHEN** user runs `claude-docker ~/repo`
- **THEN** a tmpfs is mounted at `/root/.claude/plugins/data/my-plug_x-inline`

#### Scenario: Nested names are ignored

- **GIVEN** a plugin whose `plugin.json` has `"name": "demo"` and `"author": {"name": "ada"}`
- **WHEN** user runs `claude-docker ~/repo`
- **THEN** the plugin's data dir is `/root/.claude/plugins/data/demo-inline`

#### Scenario: Unreadable or duplicate manifest name

- **GIVEN** a plugin whose `plugin.json` has no top-level `name`, a name with `/` or a JSON escape in it, a top-level key such as `"na\u006de"` that is `name` once unescaped, or the same name as another plugin in the folder
- **WHEN** user runs `claude-docker ~/repo`
- **THEN** that plugin is not mounted or loaded, and `run.sh` prints a warning

### Requirement: Mounts land where run.sh put them

`run.sh` SHALL pass the container paths of its `-v` and `--tmpfs` mounts to the entrypoint. Before it seeds settings or starts `claude`, the entrypoint SHALL refuse to start the session when any of those paths has a symlink in it or is not a mountpoint, and SHALL remove such a symlink when it is under `/root` (on the volumes) so the next start works; a symlink elsewhere, in a host bind mount, SHALL be reported and left unchanged.

#### Scenario: Planted link at a plugin data dir

- **GIVEN** a session replaced `/root/.claude/plugins/data/demo-inline` on the volume with a symlink to `/run/claude-docker`
- **WHEN** user next runs `claude-docker ~/repo` with plugin `demo` forwarded
- **THEN** the session does not start, the entrypoint names the symlink and removes it, and `settings.json` is not seeded
- **AND** the start after that runs normally

#### Scenario: Planted link at a credential mask

- **GIVEN** a session replaced `/root/.aws/cli/cache` on the volume with a symlink
- **WHEN** user next runs `claude-docker --aws ~/repo`
- **THEN** the session does not start, and the entrypoint names the symlink and removes it

#### Scenario: Link in a host bind mount is left alone

- **GIVEN** another session swapped a workspace's `.git` for a symlink after `run.sh` checked it
- **WHEN** the container starts
- **THEN** the session does not start, and the entrypoint names the symlink but neither removes it nor changes its folder's owner
