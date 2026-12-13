## Why

A session can write `<workspace>/.git/hooks/*`. Those hooks run on the host
the next time the owner runs git in that checkout (`git commit`, `git pull`,
`git push`, and `post-index-change` on a plain `git status`), as the owner,
with the owner's SSH agent, signing keys and tokens. The read-only
`.git/config` overlay already stops a session from setting `core.hooksPath`
or `core.fsmonitor` for the host to pick up; `.git/hooks/` was the matching
half left open (#308).

## What Changes

- For each read-write workspace whose `.git` is a directory, `run.sh` copies
  `.git/hooks` into the stage directory and mounts the copy read-only over
  `/workspaces/<name>/.git/hooks`. The copy follows no symlink: `run.sh`
  enters `.git` and checks it is the directory `lstat` named, then copies
  `hooks` with `copy_tree_nofollow`, as for the `.git/config` overlay
  (#211). Mounting the host directory itself would let a link swapped in
  during launch expose another host directory to the container.
- When `.git/hooks` doesn't exist, `run.sh` creates it empty on the host, as
  the user, before mounting the empty copy. Otherwise the engine would create
  the mount point itself, owned by root on a Linux host.
- A `.git/hooks` that is a symlink gets no mount and a warning: a mount at a
  link lands on its target, and the link itself stays replaceable.
- A link inside `.git/hooks` is copied as a link and never read through, since
  a session may have planted it to pull a host file into the container. A
  relative link that stays inside the workspace is kept as is and resolves
  through the workspace mount; an absolute one into the workspace is
  rewritten to `/workspaces/<name>/...`; any other link is left out with a
  warning.
- A write error in the stage directory during the copy stops the launch, as
  for the `.git/config` overlay, instead of mounting a copy missing hooks.
- A repo also reachable through another read-write workspace (a parent passed
  too) keeps writable hooks under that path. This is accepted: the mount is a
  guardrail, and making whole workspaces read-only costs too much usability.
- A read-only workspace (`--ro`, `--ro=PATH`) gets no hooks mount; it is
  read-only already.
- When any hooks mount is made, `run.sh` prints one line at start, and the
  repository note for `claude` says hooks are read-only and hook installers
  such as `pre-commit install` fail.
- Docs: `docs/usage.md` and `docs/security.md` (`.git/hooks/` is no longer an
  open route; `core.hooksPath` into the workspace, submodule hooks under
  `.git/modules/`, nested repositories and a repo reached through a parent
  workspace still are).

## Capabilities

### Modified Capabilities

- `multi-workspace-mounts`: new requirements for the read-only hooks mount,
  its no-follow copy, links in hooks, stage write errors, hooks reached
  through another workspace, a missing hooks directory, and the session notice;
  the appended-text requirement lists the hooks note after the config note.

## Impact

- `run.sh` (`stage_git_overlays`, `add_claude_flags`), `tests/bats/run.bats`,
  `tests/smoke/assert-in-container.sh`, `docs/usage.md`, `docs/security.md`.
- In-container hook installers (`pre-commit install`, a husky `prepare` that
  writes `.git/hooks`) now fail. Install hooks on the host; the next session
  copies them. Husky v9 sets `core.hooksPath`, which the read-only config
  already refused.
- Hooks added on the host during a session aren't seen until the next one.
