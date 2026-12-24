# Proposal

## Why

The only way to use a Claude Code plugin in the container today is through a marketplace: declare it in `settings.docker.json` and let Claude Code clone it onto the `claude-code-home` volume. For a plugin hosted on a private forge, that clone needs the VPN and a forge credential inside the container. It also needs them again whenever the volume is wiped, whenever the pinned ref changes, and on every start under `--ephemeral`. The clone also sits on a volume a session can write, so a session can plant code in a marketplace plugin that every later session runs. The `settings.docker.json` reseed does not stop that.

The host already has the credentials, the network, and a checkout of the plugin at the commit the user wants. claude-docker already copies host config read-only into the container (`agents/`, `skills/`, `commands/`, `themes/`). Plugins are the one kind of Claude config it can't forward.

Plugins are not like the other items, though. A plugin's hooks, MCP, LSP and monitor processes start without a permission prompt and see every credential the session's opt-ins expose. A plugin whose files a session could change on the host becomes a way for one session to run code in every later one, `--ephemeral` included. Forwarding plugins is only safe if what gets loaded is what the user approved.

## What Changes

- `run.sh` copies a new host config item, `<config-dir>/plugins.docker/`, into the stage directory under the same symlink rules as `skills/`. Each entry is one plugin, usually a symlink to a checkout elsewhere on the host.
- **Approval on the host.** `run.sh` hashes each staged plugin and compares it with the hash the user last approved, kept in host state outside the config dir. A new or changed plugin is loaded only after the user approves it at a terminal prompt that lists the changed files and marks hooks, MCP/LSP config and executables. Without a terminal it is left out.
- **Refused when it overlaps a writable workspace.** A plugin whose checkout or git directory is, lies inside, or contains a writable workspace of the session is left out with a warning. The same holds for every plugin when `plugins.docker/`, the config dir or the approval store overlaps one.
- Approved plugins are mounted read-only at `/run/claude-docker/plugins`, outside `/root`, and loaded with `claude --plugin-dir /run/claude-docker/plugins`.
- Each forwarded plugin's data directory (`${CLAUDE_PLUGIN_DATA}`) is a per-session tmpfs, so nothing about it persists on the volume.
- **The entrypoint checks every mount landed where `run.sh` put it.** A symlink a session leaves at a mount destination on a volume would move that mount (a plugin data tmpfs over the settings seed). The entrypoint refuses to start such a session and removes the link. This also covers the existing credential masks under `/root`.
- The folder is named `plugins.docker`, not `plugins`. The host's `~/.claude/plugins/` is Claude Code's own marketplace and cache state: it holds absolute host paths and plugins built for the host OS, and claude-docker keeps not forwarding it.
- The spec's "host hooks are not carried over" rule gets a clarification: it covers the host's own `hooks/` and `settings.json` `hooks` key, not hooks of a plugin the user approved for the container.
- Docs: `docs/usage.md` (parity table, a Plugins section, developing a plugin with `-- --plugin-dir`), `docs/security.md` (persistence paragraph corrected: the reseed doesn't cover marketplace plugin hooks on the volume, and forwarded plugins depend on approval), `--help`, `examples/`. The marketplace route stays as the alternative.

No change for users without `plugins.docker/`.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `host-config-parity`: adds `plugins.docker/` to the copied host items; adds loading forwarded plugins, host-side approval, refusal inside writable workspaces, and a per-session plugin data directory; clarifies the hooks exclusion.

## Impact

- `run.sh`: `stage_host_config` (new item, approval, workspace check), approval state under `$XDG_STATE_HOME/claude-docker/` (default `~/.local/state/claude-docker/`), `build_cmd` (one `--plugin-dir`), a `--tmpfs` per forwarded plugin's data dir, `--help`.
- Host tools: a SHA-256 tool (`sha256sum` or `shasum -a 256`), present on Linux, macOS and Git Bash.
- `entrypoint.sh`: a mount check before seeding settings, fed by `CLAUDE_DOCKER_MOUNTS` from `run.sh`.
- Tests: `tests/bats/run.bats` for staging, approval, refusal and flags; `tests/smoke` for the read-only mount and the tmpfs data dir.
- Launch: one prompt per new or changed plugin; copy and hash time grows with plugin size, as copying `skills/` already does.
