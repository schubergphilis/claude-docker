# Tasks

## 1. Stage the plugins.docker folder

- [x] 1.1 Add `plugins.docker` as a directory item in `stage_host_config` (`run.sh`), copied with `copy_tree_nofollow` like `skills/`, but staged per entry so each plugin can be dropped on its own; do not mount yet. Verify with `run.bats`: a linked checkout is staged without its `.git`; a link chain under `plugins.docker/` is refused with the usual warning; a missing folder stages nothing.
- [x] 1.2 Confirm no code path stages or mounts the host `plugins/` directory, and add a `run.bats` test that a host `$CLAUDE_CONFIG_DIR/plugins/` produces no mount arg.

## 2. Refuse plugins inside writable workspaces

- [x] 2.1 Before copying an entry, walk its resolved target and each parent comparing `file_id` with every writable workspace root (not `--ro=PATH` ones); follow a `.git` pointer file to its gitdir and commondir and check those too (reuse the parsing in `git_dirs_owned`). Run the same check on the folder's resolved target and on `$CLAUDE_CONFIG_DIR`. Verify with `run.bats`: checkout as workspace, parent as workspace, worktree of a workspace repo, folder inside a workspace, and a `--ro` workspace (allowed) each behave as the spec says, with the warning text asserted.
- [x] 2.2 Verify the case-alias scenario on a case-insensitive filesystem (macOS host) by hand, and record the result in the PR. Done 14 Dec on macOS (APFS, case-insensitive): `~/Git-Work/Demo-Plugin` as a workspace refused the plugin linked from `~/git-work/demo-plugin`; the checkout itself refused; as `--ro` it loads.
- [x] 2.4 Check overlap in both directions (a writable workspace inside a plugin counts), fail closed on a `.git` that can't be resolved, and run the check on the approval store as well; refuse a relative `XDG_STATE_HOME`. Verify with `run.bats`: workspace inside the plugin, unresolvable gitdir, relative `XDG_STATE_HOME`, approval store inside a workspace.
- [x] 2.3 Under `claude-docker.ps1` (Git Bash from a Windows console), check that the approval prompt sees a terminal; if `[ -t 0 ]` is false there, unapproved plugins are always left out, so document it or fix the terminal check. Record the result in the PR. Documented, not tested (no Windows host): without a terminal, an unapproved plugin is left out with a warning, which is the safe side; approved, unchanged plugins load.

## 3. Approval

- [x] 3.1 Compute a per-plugin manifest over the staged copy (sorted relative path, type, executable bit, SHA-256 of contents or link target) with `sha256sum` or `shasum -a 256`, whichever exists; refuse to forward plugins, with a warning, when neither does. Verify with `run.bats` that the manifest changes on a content edit, a mode change, a rename and a link-target change, and not on a `.git` change.
- [x] 3.2 Store approved manifests under `$XDG_STATE_HOME/claude-docker/plugins/` (default `~/.local/state/claude-docker/plugins/`), keyed by config dir path and entry name, written atomically. Verify with `run.bats` that two config dirs keep separate approvals and that the state dir is never in `MOUNT_ARGS`.
- [x] 3.3 On a mismatch with a terminal on stdin and stderr, print the plugin name and added/removed/changed files, mark `hooks/`, `.mcp.json`, `.lsp.json`, `.claude-plugin/` and executable files, and ask `[y/N]`; without a terminal, leave the plugin out with a warning naming how to approve it. Drop the staged copy of every plugin that is not approved. Verify with `run.bats` (feeding answers through a pty helper or a test seam for the terminal check): yes loads and records, no and empty leave out and ask again next time, no terminal leaves out and keeps approved plugins loading.

- [x] 3.4 Refuse a plugin with a control character or backslash in any file name before listing it; hash files in batches; record link targets for names starting with `-`; list files that may run code first (everything but documentation and images), at most 40, with a summary line and a count of the rest. Verify with `run.bats`: escape-sequence name, `-`-prefixed link, 51-file change list.

- [x] 3.5 After the second implementation reviews: refuse any file name outside printable ASCII (C1 controls, bidi overrides), list changed folders, mark everything but READMEs, licences, notices, changelogs and images as may run code (a `SKILL.md` can run commands), name the staged copy to review, and refuse a JSON escape in a top-level key of `plugin.json`. Verify with `run.bats`: C1 and bidi names, a re-approval with an edit, a removal and a new folder, a folder-only change, an escaped `name` key.

## 4. Load and isolate

- [x] 4.1 Mount the remaining staged plugins read-only at `/run/claude-docker/plugins`, and add `--plugin-dir /run/claude-docker/plugins` in `build_cmd` before the user's flags when at least one is mounted. Verify with `run.bats`: flag present only then; a user's `-- --plugin-dir X` still follows it.
- [x] 4.2 Read the top-level `name` from each staged `.claude-plugin/plugin.json` with a nesting-aware awk scanner, refuse anything but exactly one name matching `^[a-z0-9][a-z0-9._-]*$` without JSON escapes, refuse a second plugin with the same name before any prompt, and add `--tmpfs /root/.claude/plugins/data/<id>-inline` with Claude Code's sanitizing. Verify with `run.bats`: a valid name next to `author.name` and nested MCP names, minified JSON, a JSON escape, two top-level names, a dotted name, duplicate plugins, a missing name and a name with `/`; and four real plugin manifests.
- [x] 4.3 Smoke: add a fixture plugin (manifest and one skill; no hook, since the smoke cell runs its assertions in place of `claude`, so no hook would run) to the smoke harness's fake config dir, pre-approved in its fake state dir, and assert in `tests/smoke/assert-in-container.sh` that `/run/claude-docker/plugins/<fixture>` exists, a write there fails, and `/root/.claude/plugins/data/<name>-inline` is a tmpfs. (The smoke harness replaces `claude` with its test entry, so the `--plugin-dir` flag is covered by bats, not here.) Verify by running the smoke cell from CONTRIBUTING.md. Done: CI smoke cells pass `plugin-present`, `plugin-ro`, `plugin-data` and `plugin-data-write`, with the data dir in the tmpfs mask set.

## 5. Behaviour checks on a real session

- [x] 5.1 With a built image, link a host checkout of a plugin into `~/.claude/plugins.docker/`, approve it, and start `claude-docker --ephemeral --egress-lock --egress-allowlist=<empty>` with no credential flags. Verify `/plugin` lists it, its skill is available, `${CLAUDE_PLUGIN_DATA}` is `/root/.claude/plugins/data/<name>-inline`, and `find /root/.claude/plugins` shows no change on the volume. Record the results in the PR. Done 14 Dec on macOS with a demo plugin (skill plus SessionStart hook), on the persistent volumes without `--egress-lock`: `/plugin` listed it, the skill answered, the hook wrote to the `-inline` tmpfs, and nothing reached `claude-code-home`. Also checked: no terminal leaves it out, a declined change is not loaded, an approved one is.
- [x] 5.2 With the same plugin also enabled through a marketplace in `settings.docker.json`, record which copy Claude Code loads, or whether it warns. Done 15 Dec on macOS: with a plugin both forwarded and enabled from its marketplace, `/plugin` lists it once, marked `inline` (the forwarded copy), with no warning.
- [x] 5.3 In a `--tmux` agent-team session, check whether a teammate has the forwarded plugin. If not, narrow the "Load forwarded plugins" requirement to the lead session before archiving. Done 15 Dec on macOS: a teammate in a `--tmux` agent team has the forwarded plugin, so the requirement stays as written.

## 6. Docs

- [x] 6.1 `docs/usage.md`: add `plugins.docker/` to the host config parity table and a Plugins section: one entry per plugin, approval prompt and where approvals live, refusal inside writable workspaces, developing a plugin with `-- --plugin-dir /workspaces/<name>`, read-only files but not fixed behaviour, data dir per session, runtime hosts on `--egress-allowlist`, duplicate-plugin note from 5.2, teammates from 5.3, `--tmux` re-attach not picking up changes, launch cost of large trees, and the marketplace route as the alternative with how to switch. Verify links with `lychee` as CI does.
- [x] 6.2 `docs/security.md`: in the persistence paragraph (line 22), correct "closes the hooks path" (marketplace plugin hooks on the volume are not covered) and add that forwarded plugins run only after host approval and never from a writable workspace. Verify those two statements are in the paragraph and match the spec.
- [x] 6.3 `--help` (next to the `settings.docker.json` note, under `--claude-dir` and `XDG_STATE_HOME`): `plugins.docker/` and approval. Verify `claude-docker --help` prints it and the `cli-help` bats test passes. (No `examples/` file: `examples/` holds a JSON settings file, and the runnable setup is in `docs/usage.md`.)

## 7. Checks

- [x] 7.1 Run the local checks from CONTRIBUTING.md (`shellcheck`, `bats tests/bats`, the smoke cell) and `openspec validate forward-host-plugins --strict`. Verify no new findings compared with `main`. Done: 563 bats tests, shellcheck without new findings, the smoke cells in CI, and `openspec validate --strict`.

## Workflow follow-up

- Open an issue for `--egress-lock` replacing a child image's `/etc/claude-code/managed-settings.json` (found in the security review; predates this change).
- Archive the change with `/opsx:archive` once implemented, and update PR #309 with the code, the archived change and the synced spec, `OpenSpec` section filled in.
