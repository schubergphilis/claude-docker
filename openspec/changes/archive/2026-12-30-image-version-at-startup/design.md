# Design

## The identifier is a file

A label is not readable inside the container. A file is, and unlike `ENV` it adds nothing to the session's environment. It holds one `<key> <value>` line each for `version`, `revision` and `built`: no `=`, because the publish pipeline's dockle scan treats every `NAME=value` word in the layer history as a secret. The two build argument names do appear that way, so they are added to `dockle-accept-key`.

The `RUN` that writes it is the last layer that does work, so a new version rebuilds nothing above it. The build date is taken in that `RUN`; a fully cached rebuild keeps the earlier date, as it keeps the earlier image.

## The banner depends on the wrapper for one thing

`run.sh` always starts the agent with `-it`, so inside the container stderr is a terminal even when the host redirects stdout. The entrypoint's own `-t 2` test covers a container started without a terminal; `run.sh` covers host redirection by setting `CLAUDE_DOCKER_NO_BANNER` and `CLAUDE_DOCKER_NO_VERSION`; the latter silences the plain line too, since the `-t` terminal would otherwise write it into a redirected file.

The banner replaces the plain line, as it carries the same version, commit and date.

## Consequence

Under `-it` the plain line is part of the terminal stream, so `claude-docker <repo> -- -p … > file` puts it in the file, as entrypoint warnings already are.
