## ADDED Requirements

### Requirement: Repo hooks are read-only in a session

For every read-write workspace whose `.git` is a directory, `run.sh` SHALL copy `<ws>/.git/hooks` into the `$stage` directory and bind-mount the copy read-only (`:ro`) over `/workspaces/<name>/.git/hooks`, so the session can't add, change or remove a hook there that host git would later run. A read-only workspace, and a workspace whose `.git` is a pointer file (worktree, submodule), SHALL get no hooks mount.

#### Scenario: Hooks mounted read-only

- **GIVEN** `~/repo` is a git repository whose `.git/hooks` holds an executable `pre-commit`
- **WHEN** user runs `claude-docker ~/repo`
- **THEN** `/workspaces/repo/.git/hooks` is a read-only mount holding an executable `pre-commit` with the same contents
- **AND** writing a file under it fails in the container

#### Scenario: Read-only workspace

- **WHEN** user runs `claude-docker --ro=~/repo`
- **THEN** no bind mount is created at `/workspaces/repo/.git/hooks`

### Requirement: The hooks copy follows no symlink

`run.sh` SHALL enter `.git` and check it is the directory `lstat` named, then copy `hooks` without following links in it. A `.git` or `.git/hooks` that is a symbolic link, or a copy that fails its identity check, SHALL get no hooks mount, and `run.sh` SHALL warn on stderr for the latter two.

#### Scenario: Symlinked hooks directory

- **GIVEN** `~/repo/.git/hooks` is a symbolic link to a directory
- **WHEN** user runs `claude-docker ~/repo`
- **THEN** no bind mount is created at `/workspaces/repo/.git/hooks`, nothing from the link's target is copied, and stderr carries a warning naming it

### Requirement: Hook links resolve in the container

`run.sh` SHALL copy a link in `.git/hooks` as a link, never reading through it. A relative link that stays inside the workspace SHALL be kept unchanged, and an absolute one under the workspace's host path SHALL be rewritten to the same path under `/workspaces/<name>`. Any other link SHALL be left out with a warning on stderr.

#### Scenario: Hook linked into the repo

- **GIVEN** `~/repo/.git/hooks/pre-commit` is a symbolic link to `../../scripts/pre-commit`, and `~/repo/.git/hooks/post-merge` one to `~/repo/scripts/post-merge`
- **WHEN** user runs `claude-docker ~/repo`
- **THEN** the copy holds `pre-commit` as a link to `../../scripts/pre-commit`, and `post-merge` as a link to `/workspaces/repo/scripts/post-merge`

#### Scenario: Hook linked out of the repo

- **GIVEN** `~/repo/.git/hooks/pre-commit` is a symbolic link to a file outside `~/repo`
- **WHEN** user runs `claude-docker ~/repo`
- **THEN** the copy holds no `pre-commit`, nothing from the link's target is copied, and stderr carries a warning naming it

### Requirement: A stage write error stops the hooks copy

A write error in the stage directory while copying `.git/hooks` (disk full, `EACCES`) SHALL stop the launch, as it does for the `.git/config` overlay, instead of mounting a copy that lacks some hooks.

#### Scenario: Stage not writable

- **GIVEN** `~/repo/.git/hooks` holds a hook, and the stage copy of it cannot be written
- **WHEN** user runs `claude-docker ~/repo`
- **THEN** `run.sh` exits non-zero without the "no read-only .git/hooks" warning

### Requirement: Hooks reached through another workspace stay writable

The read-only hooks mount is a guardrail, not a boundary. A repository also reachable through another read-write workspace keeps writable hooks under that path; `run.sh` SHALL NOT make the other workspace read-only for it.

#### Scenario: Repo and its parent

- **WHEN** user runs `claude-docker ~/git/repo ~/git`
- **THEN** `/workspaces/repo/.git/hooks` is a read-only mount
- **AND** no hooks mount is created at `/workspaces/git/repo/.git/hooks`

### Requirement: A missing hooks directory is created on the host

When `<ws>/.git/hooks` does not exist, `run.sh` SHALL create it as an empty directory on the host, as the user running it, and mount the empty copy. The engine would otherwise create the mount point itself, owned by root on a Linux host.

#### Scenario: Missing hooks directory

- **GIVEN** `~/repo/.git` is a directory with no `hooks` in it
- **WHEN** user runs `claude-docker ~/repo`
- **THEN** `~/repo/.git/hooks` exists on the host as an empty directory owned by the user
- **AND** an empty read-only copy is mounted over `/workspaces/repo/.git/hooks`

### Requirement: The session is told that repo hooks are read-only

When `run.sh` mounts at least one read-only `.git/hooks`, it SHALL print one line to stderr at start saying hooks are read-only and are installed on the host, and give `claude` a note under its own heading, in the same `--append-system-prompt` as the repo config note and after it, saying that hook installers such as `pre-commit install` fail and that hooks are left to the user on the host. With no hooks mounted, neither SHALL appear.

#### Scenario: A repository workspace

- **GIVEN** `~/repo` is a git repository
- **WHEN** user runs `claude-docker ~/repo`
- **THEN** stderr carries the one-line hooks notice, once
- **AND** the `claude` command carries the hooks note in its one `--append-system-prompt`

#### Scenario: No repository

- **GIVEN** `~/notes` is not a git repository
- **WHEN** user runs `claude-docker ~/notes`
- **THEN** stderr carries no hooks notice and `claude` gets no hooks note

## MODIFIED Requirements

### Requirement: Host path map keeps the user's append

`claude` uses only the last `--append-system-prompt` it is given. `run.sh` SHALL pass its text (the host path map, repo config note and repo hooks note that apply, in that order, a blank line apart) in one `--append-system-prompt`, followed after a blank line by the last value the user gave it after `--`, in either spelling, and SHALL remove the user's others. A bare trailing `--append-system-prompt`, every `--append-system-prompt-file`, and all user flags when `run.sh` adds no text SHALL pass through unchanged.

#### Scenario: Both spellings, repeated

- **WHEN** user runs `claude-docker --host-paths ~/repo -- --append-system-prompt "A" --append-system-prompt=B`
- **THEN** the `claude` command carries exactly one `--append-system-prompt`, whose value is `run.sh`'s text followed by `B`

#### Scenario: File form untouched

- **WHEN** user runs `claude-docker --host-paths ~/repo -- --append-system-prompt-file p.md`
- **THEN** `--append-system-prompt-file p.md` reaches `claude` unchanged, next to `run.sh`'s text

#### Scenario: Map and repo config note share the flag

- **GIVEN** `~/repo` is a git repository
- **WHEN** user runs `claude-docker --host-paths ~/repo -- --append-system-prompt "mine"`
- **THEN** the `claude` command carries exactly one `--append-system-prompt`: the map, then the repo config note, then the repo hooks note, then `mine`
