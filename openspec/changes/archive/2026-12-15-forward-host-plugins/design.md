# Design

## Context

See proposal.md for the motivation. Relevant current state:

- `stage_host_config` in `run.sh` copies `agents/`, `commands/`, `skills/` and `themes/` with `copy_tree_nofollow` and mounts each copy read-only at `/root/.claude/<item>`. The symlink rules, the `.git` exclusion and the swap-safe reads all live in that copy.
- `build_cmd` assembles `claude` plus `--add-dir` per extra workspace, then `add_claude_flags` appends the user's flags from after `--`.
- `run.sh` already has `file_id` (device:inode) and `git_dirs_owned` (follows a `.git` pointer file to its gitdir and commondir), and adds `--tmpfs` mounts for unused credential dirs.
- Claude Code 2.1.322 has `--plugin-dir <path>`: "a folder of plugins loads each child". A plugin's hooks, MCP, LSP and monitor (`monitors/monitors.json`) processes start without a permission prompt; `--bare` and `--safe-mode` are the modes that skip them.
- Checked on 8 Dec 2026: `claude -p --plugin-dir <folder>` with a local plugin as a child of a write-protected folder listed its skill, and a `find` before and after showed no file created in the folder.
- Checked on 13 Dec 2026: the volume has `~/.claude/plugins/data/<name>-inline/` from an earlier `--plugin-dir` run. So Claude Code gives a `--plugin-dir` plugin a data directory named `<id>-inline` under `~/.claude/plugins/data/`, which is on `claude-code-home`. The security review of the implementation found that `<id>` is the manifest name with every character outside `[A-Za-z0-9_-]` replaced by `-` (a plugin named `my.plug_x` gets `my-plug_x-inline`).
- Reviews of the first draft (a generalist and a security review, on PR #309) found that a plugin's source on the host is a persistence path that a "where does it live" warning cannot close. This design is the result. A second pair of reviews, of the implementation, led to the scanner for the top-level name, data-dir naming, refusing control characters in file names, the mount outside `/root`, checking overlap in both directions, and checking the approval store. A third pair found that a symlink a session plants at a mount destination on a volume moves that mount (runc follows it), which led to the entrypoint's mount check, and tightened the prompt.

## Goals / Non-Goals

**Goals:**
- A plugin checked out on the host works in every session, including `--ephemeral` and a fresh volume, with no forge credential or VPN in the container.
- What a session loads is exactly what the user approved on the host. A session cannot get its own code into a later session through a forwarded plugin without the user approving that change.
- Nothing about forwarded plugins persists on the volume.

**Non-Goals:**
- Installing a plugin's runtime dependencies. A plugin that needs a tool the image doesn't ship still needs a child image.
- Forwarding the host's `~/.claude/plugins/`, or the host's `enabledPlugins`.
- Changing or hardening the marketplace route. It stays as the alternative; its volume exposure is documented, not fixed here.
- Defending against a session that can write the approval state itself. That needs `$HOME` or `~/.local` as a writable workspace, which already exposes everything (`docs/security.md`).
- Making MCP servers opt-in per plugin (`--plugin-dir-no-mcp`). Users can pass flags after `--`; a default can follow if asked for.
- Fixing `--egress-lock` replacing a child image's managed settings. That predates this change and is tracked separately.

## Decisions

**Load with `--plugin-dir` on the folder, not a local marketplace.** One flag loads every approved plugin. A local `directory` marketplace would write marketplace and install state to the volume, need each plugin in `enabledPlugins`, and have `run.sh` edit the user's settings copy.

**Copy, then hash the copy, then decide.** The plugin is copied with `copy_tree_nofollow` like `skills/`, and the hash is taken over the staged copy: for each entry in sorted order, its relative path, type, executable bit, and the SHA-256 of its contents or its link target. Hashing the copy rather than the source means what was approved is what gets mounted; a file swapped on the host after hashing is not in the copy. A plugin that is not approved has its staged copy deleted and is never mounted.

**Approval state on the host, outside anything the container sees.** For each approved plugin `run.sh` keeps a manifest (the per-file lines that make up the hash) under `$XDG_STATE_HOME/claude-docker/plugins/` (default `~/.local/state/claude-docker/plugins/`). This follows the egress logs' location. It is keyed by the config dir's path and the entry name, so `--claude-dir` profiles don't share approvals. Not in `~/.claude` (the config dir can be a link into a workspace) and not in the stage dir (discarded per launch). The manifest, not just the hash, is kept so the prompt can list what changed.

**Prompt only when something changed, and only at a terminal.** If the staged manifest matches the approved one, the plugin loads silently. Otherwise, when stdin and stderr are terminals, `run.sh` prints the plugin name, how many files were added, removed or changed since approval and how many may run code, then up to 40 of them, code first, and asks `Load it? [y/N]`. Every file but a README, licence, notice, changelog or image counts as code: `plugin.json` can point hooks, MCP, LSP and monitor config at any path, a hook can run any file with an interpreter, and a `SKILL.md` can declare hooks and shell commands, so a list of known code paths would leave dangerous files unmarked. Changed folders are listed too, so a prompt never says nothing changed. The prompt names the staged copy to review, since a running session can change the checkout back after the copy is taken. A plugin with anything but printable ASCII or a backslash in a file name is refused before any listing, so a name can't redraw or reorder the prompt. `stage_plugins` runs right after the stage dir is created, before any sidecar starts. Yes stores the new manifest; anything else leaves the plugin out for this launch. Without a terminal (scripts, CI, `--tmux` panes started detached) unapproved plugins are left out with a warning naming the command to run interactively. Alternatives rejected: a warning only (fires in the wrong session and can't see earlier ones); a fixed allowlist of names (stops new plugins but not changed ones); pinning to a git commit (a session with the checkout open can commit, and `.git` is not copied).

**Refuse a plugin that overlaps a writable workspace, by inode.** Before copying, `run.sh` resolves the entry's target and checks it against each writable workspace in both directions: walking up from the target (the workspace is it or above it) and walking up from the workspace (the workspace is inside it), comparing `file_id`. If the target has a `.git` pointer file, its gitdir and commondir are checked the same way, so a worktree of a repo open as a workspace is caught; a `.git` that can't be resolved fails closed. The same check runs on the `plugins.docker` folder's resolved target, the config dir and the approval store; a relative `XDG_STATE_HOME` is refused. A hit leaves the plugin out with a warning, and there is no override: to work on a plugin, open its checkout as a workspace and load the live copy with `-- --plugin-dir /workspaces/<name>`, which the docs describe. This check protects the session that has the checkout open; approval covers sessions that had it open earlier. Comparing inodes, unlike the existing `--ro` nesting check's path strings, also catches case and symlink aliases on macOS.

**Per-session data directory.** For each loaded plugin, `run.sh` reads the top-level `name` from the staged `.claude-plugin/plugin.json` with a small awk scanner that tracks nesting (the host may lack `jq`), so an `author.name` or a nested MCP server name is never taken for it. It needs exactly one top-level name matching `^[a-z0-9][a-z0-9._-]*$` with no JSON escapes, and no escape in any top-level key (`"na\u006de"` is `name` to Node), and adds `--tmpfs /root/.claude/plugins/data/<id>-inline` with Claude Code's sanitizing applied. Two entries with the same name are refused before any prompt: they would share a data dir, and docker refuses two mounts at one path.

**Mount read-only at `/run/claude-docker/plugins`, name the host folder `plugins.docker`.** The host name follows `settings.docker.json`. The container path is outside `/root` because Node looks for a `require`d module in every parent directory's `node_modules`, and `/root/.claude/node_modules` and `/root/node_modules` are on volumes a session can write. Nothing above `/run/claude-docker/plugins` is writable by the session.

**Check in the entrypoint that every mount landed where it was meant to.** The data tmpfs sits on `claude-code-home`, and the runtime follows a symlink at a mount destination. A session that replaces `plugins/data/<id>-inline` with a link to `/run/claude-docker` makes the next session's tmpfs hide the settings seed, so the planted `settings.json` hooks survive. The credential masks under `/root` had the same gap before this change. `run.sh` passes every `-v` and `--tmpfs` destination in `CLAUDE_DOCKER_MOUNTS`; the entrypoint, as root and before seeding, refuses to start when a destination has a symlink in its path or is missing from `/proc/self/mountinfo`, and removes the link so the next start works. Alternatives rejected: checking the volume from the host (Docker Desktop keeps volumes in its VM) and moving the data dir off the volume (Claude Code picks its path).

**Plugin hooks run.** The host-hooks exclusion is about hooks that guard the host filesystem. An approved plugin is there to run in the container, and many plugins are mostly hooks. The spec says so, so the two rules don't read as a conflict.

## Risks / Trade-offs

- [Approval fatigue: users press `y` without reading] → The prompt lists only what changed since the last approval and marks the files that run code, so a routine update shows a short list. Plants in hook files stand out. Not a full defence; the docs say so.
- [A forwarded plugin's commands can still reach writable state at run time: `${CLAUDE_PLUGIN_ROOT}/..`, `/workspaces/...`, `npx foo@latest`, Python user site-packages under `/root/.local`] → The read-only copy fixes the plugin's files, not its behaviour. The docs say "read-only files". The volume plants it can reach exist today; approval at least makes the plugin's own code visible.
- [Plugin hooks see every credential the session's opt-ins expose] → Same as marketplace plugin hooks and `settings.docker.json` hooks today. Approval is what makes forwarded plugins no worse than those, and the security docs state it.
- [The same plugin is both forwarded and enabled from a marketplace] → Docs tell users to drop the marketplace entries when they switch. Checked on 15 Dec 2026 (task 5.2): with both, `/plugin` lists only the forwarded copy, once, marked `inline`.
- [Agent-team teammates may not get `--plugin-dir`; re-attaching to an existing `--tmux` session doesn't pick up changes] → Checked on 15 Dec 2026 (task 5.3): a `--tmux` teammate has the forwarded plugin. Re-attach is documented.
- [Launch time and disk: large trees are copied and hashed every start, and a session can make a writable checkout huge] → A writable checkout is refused by the workspace check, so the size is under the user's control. Docs note the cost next to the existing 3 s per 500 files.

## Migration Plan

Additive: no change for users without `plugins.docker/`. A user moving from the marketplace route links the checkout into `~/.claude/plugins.docker/`, approves it at the first interactive launch, removes the plugin's `extraKnownMarketplaces` and `enabledPlugins` entries from `settings.docker.json`, and runs `/plugin uninstall` once to drop the volume copy. Rollback is removing the folder; approval state can be deleted at any time and only causes a fresh prompt.
