## 1. Spec

- [x] 1.1 ADDED `multi-workspace-mounts` *Repo hooks are read-only in a session*
- [x] 1.2 ADDED `multi-workspace-mounts` *The session is told that repo hooks are read-only*
- [x] 1.3 MODIFIED `multi-workspace-mounts` *Host path map keeps the user's append*: the hooks note shares the flag, after the config note
- [x] 1.4 `openspec validate readonly-git-hooks --strict` passes
- [x] 1.5 ADDED *Hook links resolve in the container*, *A stage write error stops the hooks copy*, *Hooks reached through another workspace stay writable* (review of #310)

## 2. Wrapper

- [x] 2.1 `run.sh` `stage_git_overlays`: stage `.git/hooks` without following links, create a missing one, mount `:ro`, skip read-only workspaces, warn on a link, set `GIT_HOOKS_RO`, one stderr line
- [x] 2.2 `run.sh` `add_claude_flags`: the hooks line in the repository note
- [x] 2.3 `run.sh` `copy_git_hooks`/`copy_tree_nofollow`: keep links that stay in the workspace (relative as is, absolute rewritten to the mount); return 2 on a stage write error and stop the launch; a generic warning when the copy fails

## 3. Docs

- [x] 3.1 `docs/usage.md`: hooks are read-only; install them on the host
- [x] 3.2 `docs/security.md`: `.git/hooks/` no longer an open route; what still is

## 4. Verification

- [x] 4.1 BATS: copy mounted `:ro` with executable bit kept; missing dir created; link refused with warning; `.git` link refused; read-only workspace skipped; notice once; note line
- [x] 4.2 Smoke (Docker): hooks mount is `ro`, writing a hook fails (every cell)
- [x] 4.3 `bats tests/bats/run.bats` passes locally; `shellcheck` clean
