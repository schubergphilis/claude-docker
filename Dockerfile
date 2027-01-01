# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Schuberg Philis
#
# Pinned base image (digest pins all arches via the multi-arch index).
# Bump with: docker buildx imagetools inspect ubuntu:26.04 --format '{{.Manifest.Digest}}'
# Ubuntu (not Debian): only ubuntu:26.04 ships git ≥ 2.48 in its main archive,
# needed for the `extensions.relativeWorktrees` repo extension. Rationale and
# alternatives in openspec/changes/worktree-relative-paths/design.md.
#
# Multi-stage build. Each downloaded tool is fetched, verified and unpacked in
# its own stage, and the final image COPYs only the installed files from it.
# Fetch-only packages (gnupg, unzip, the xz tool) stay in the stages that need
# them and never reach the final image. Stages FROM `base` (the shared Ubuntu
# setup below) build in parallel under BuildKit. The final stage is `base` plus
# the runtime packages and the COPYs, in the same order as the layers they
# replaced.
FROM ubuntu:resolute-20261123@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd AS base

# pipefail propagates failures in RUN ... | ... — without this, a failed curl
# into tee/sha256sum silently succeeds and the build continues with bad data.
# SHELL resets per stage, so every stage below repeats it.
SHELL ["/bin/bash", "-eo", "pipefail", "-c"]

# Make apt runnable under --cap-drop ALL at runtime. Two pieces:
#  1. APT::Sandbox::User "root" stops the http method from setgroups()→_apt
#     (needs CAP_SETGID, dropped at runtime).
#  2. chown archives/partial to root so apt can write it without
#     CAP_DAC_OVERRIDE/CAP_FOWNER — Ubuntu ships it as _apt:root 0700.
#     lists/partial doesn't need chowning: apt re-creates it as root at
#     runtime now that sandbox user is root.
# Safe here: the container itself is the security boundary, not apt's
# internal user split.
RUN echo 'APT::Sandbox::User "root";' > /etc/apt/apt.conf.d/10no-sandbox \
 && chown root:root /var/cache/apt/archives/partial

# Free UID/GID 1000. Ubuntu's base image ships a default `ubuntu` user at
# 1000:1000 — i.e. exactly the typical host UID. The entrypoint creates a
# fresh `claude` user mapped to HOST_UID (useradd -o tolerates a duplicate
# UID); without this step getpwuid(1000) would still resolve to `ubuntu`
# first and GID 1000 would be named `ubuntu`. Reusing the baked-in
# `ubuntu` account would also silently inherit its supplementary
# groups (sudo, adm, plugdev, …). Guarded so a future base image without
# the default user doesn't break the build.
RUN if getent passwd ubuntu >/dev/null; then userdel -r ubuntu; fi \
 && if getent group  ubuntu >/dev/null; then groupdel  ubuntu; fi

# pebble (github.com/canonical/pebble, a service manager) ships as a bare
# /usr/bin/pebble binary baked into Canonical's OCI rootfs — no dpkg package
# owns it (`dpkg -S` finds nothing; its embedded Go module paths are all
# github.com/canonical/pebble/...), so there is nothing for `apt-get purge`
# to remove. It's inert here: no systemd unit or init hook references it,
# the base image's own Cmd is plain /bin/bash, and claude-docker sets its
# own tini + runuser + claude entrypoint regardless. Its statically-linked
# stdlib is the source of all 8 pebble findings; removal is the only fix
# since no rebuild against a patched stdlib exists yet.
RUN ! dpkg -S /usr/bin/pebble >/dev/null 2>&1 && rm -f /usr/bin/pebble

# What every stage needs to fetch and unpack: curl to download, ca-certificates
# for TLS, xz-utils for the Node tarball. Not in the final image's own apt layer
# below, which names curl again (users and scripts need it there).
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl xz-utils \
 && rm -rf /var/lib/apt/lists/*

# ---- Node.js ---------------------------------------------------------------
# Node 24 LTS from the official nodejs.org tarball, sha256-pinned per arch in
# pins/node.env (the same trust model as uv and AWS CLI below): the refresh
# tooling downloads the tarball, hashes it and soaks the version, so the build
# fetches exactly the bytes that were hashed. No NodeSource apt repo, key or
# python3 dependency. The tarball's bundled npm is moved out of the copied tree
# here, since the pinned npm (pins/npm.env) is installed further down, from
# this stage's /opt/npm-bootstrap. Headers (include/node)
# stay so native npm modules still build offline.
FROM base AS node
SHELL ["/bin/bash", "-eo", "pipefail", "-c"]
COPY pins/node.env /tmp/node.env
RUN . /tmp/node.env; set -e; ARCH=$(uname -m); \
    case "$ARCH" in \
      x86_64)  URL="${NODE_URL_X86_64}";  SHA="${NODE_SHA256_X86_64}" ;; \
      aarch64) URL="${NODE_URL_AARCH64}"; SHA="${NODE_SHA256_AARCH64}" ;; \
      *) echo "Unsupported arch: $ARCH" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "$URL" -o /tmp/node.tar.xz \
 && echo "${SHA}  /tmp/node.tar.xz" | sha256sum -c - \
 && mkdir -p /opt/node \
 && tar -xJf /tmp/node.tar.xz -C /opt/node --strip-components=1 \
 && rm -f /tmp/node.tar.xz /tmp/node.env \
 && mv /opt/node/lib/node_modules/npm /opt/npm-bootstrap \
 && rm -f /opt/node/bin/npm /opt/node/bin/npx \
 && rm -f /opt/node/LICENSE /opt/node/README.md /opt/node/CHANGELOG.md \
 && /opt/node/bin/node --version >/dev/null

# ---- GitHub CLI ------------------------------------------------------------
# Floats with Ubuntu's signed repo, as before; only the binary and the repo
# definition (keyring + list) reach the final image, so `apt-get upgrade`
# keeps working for gh exactly as it did.
FROM base AS gh
SHELL ["/bin/bash", "-eo", "pipefail", "-c"]
RUN install -d -m 0755 /etc/apt/keyrings \
 && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
      | tee /etc/apt/keyrings/githubcli-archive-keyring.gpg > /dev/null \
 && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
 && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends gh \
 && rm -rf /var/lib/apt/lists/*

# ---- Task (go-task) --------------------------------------------------------
# The upstream apt instructions are `curl … setup.deb.sh | bash`; that script is
# inlined here instead (fetch key, write sources.list, install), so nothing
# pipes a remote script into a shell at build time. Repo, key and layout are
# exactly what setup.deb.sh produces. Cloudsmith serves one pool under every
# codename path, so $VERSION_CODENAME survives a base-image bump to a release
# the repo has no explicit dist for.
# Version-pinned via TASK_VERSION (unlike `gh` above, which floats): Cloudsmith
# keeps every published version in the pool, so pinning here does not break on
# the next upstream release the way pinning against Ubuntu's own archive would.
FROM base AS task
SHELL ["/bin/bash", "-eo", "pipefail", "-c"]
ARG TASK_VERSION=3.55.0
RUN apt-get update && apt-get install -y --no-install-recommends gnupg \
 && . /etc/os-release \
 && install -d -m 0755 /etc/apt/keyrings \
 && curl -fsSL https://dl.cloudsmith.io/public/task/task/gpg.046FD1186CA342F0.key \
      | gpg --dearmor -o /etc/apt/keyrings/task-archive-keyring.gpg \
 && chmod go+r /etc/apt/keyrings/task-archive-keyring.gpg \
 && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/task-archive-keyring.gpg] https://dl.cloudsmith.io/public/task/task/deb/ubuntu ${VERSION_CODENAME} main" \
      > /etc/apt/sources.list.d/task.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends "task=${TASK_VERSION}" \
 && rm -rf /var/lib/apt/lists/*

# ---- GitLab CLI (glab) -----------------------------------------------------
# Version + download URL + sha256 from the generated pins/glab.env. The URL is
# sourced from the fragment (not rebuilt here), so the pinned sha256 provably
# covers the exact .deb update_pins.py hashed — the two can't drift. The .deb is
# unpacked with dpkg-deb -x rather than installed: glab is one static binary
# with no maintainer scripts, so the final image gets just its files.
FROM base AS glab
SHELL ["/bin/bash", "-eo", "pipefail", "-c"]
COPY pins/glab.env /tmp/glab.env
RUN . /tmp/glab.env; set -e; ARCH=$(dpkg --print-architecture); \
    case "$ARCH" in \
      amd64) URL="${GLAB_DEB_URL_AMD64}"; SHA="${GLAB_DEB_SHA256_AMD64}" ;; \
      arm64) URL="${GLAB_DEB_URL_ARM64}"; SHA="${GLAB_DEB_SHA256_ARM64}" ;; \
      *) echo "Unsupported arch for glab: $ARCH" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "$URL" -o /tmp/glab.deb \
 && echo "${SHA}  /tmp/glab.deb" | sha256sum -c - \
 && mkdir -p /opt/glab \
 && dpkg-deb -x /tmp/glab.deb /opt/glab \
 && rm /tmp/glab.deb /tmp/glab.env

# ---- AWS CLI v2 ------------------------------------------------------------
# Version + download URL + sha256 from the generated pins/awscli.env. URL sourced
# from the fragment so the pinned sha256 covers exactly what is fetched (the URL
# is single-sourced in update_pins.py, not rebuilt here). The installer's default
# layout is what the final image uses: /usr/local/aws-cli is copied, and the
# bin links are made in the final stage.
FROM base AS awscli
SHELL ["/bin/bash", "-eo", "pipefail", "-c"]
RUN apt-get update && apt-get install -y --no-install-recommends unzip \
 && rm -rf /var/lib/apt/lists/*
COPY pins/awscli.env /tmp/awscli.env
RUN . /tmp/awscli.env; set -e; ARCH=$(uname -m); \
    case "$ARCH" in \
      x86_64)  URL="${AWSCLI_URL_X86_64}";  SHA="${AWSCLI_SHA256_X86_64}" ;; \
      aarch64) URL="${AWSCLI_URL_AARCH64}"; SHA="${AWSCLI_SHA256_AARCH64}" ;; \
      *) echo "Unsupported arch: $ARCH" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "$URL" -o /tmp/awscli.zip \
 && echo "${SHA}  /tmp/awscli.zip" | sha256sum -c - \
 && unzip -q /tmp/awscli.zip -d /tmp \
 && /tmp/aws/install \
 && rm -rf /tmp/aws /tmp/awscli.zip /tmp/awscli.env

# ---- uv (Astral) -----------------------------------------------------------
# Pinned version + sha256 verify; uvx ships in the same archive.
# gnu variant: ubuntu is glibc; musl would silently fail at runtime.
# URL + hash pinned in pins/uv.env (not fetched from a .sha256 sidecar) so a CDN
# swap is caught at build time, and the hash provably covers the sourced URL —
# same trust model as the AWS CLI above. ARCH still drives the path *inside*
# the archive (uv-<arch>-unknown-linux-gnu/), which is not a download URL.
FROM base AS uv
SHELL ["/bin/bash", "-eo", "pipefail", "-c"]
COPY pins/uv.env /tmp/uv.env
RUN . /tmp/uv.env; set -e; ARCH=$(uname -m); \
    case "$ARCH" in \
      x86_64)  URL="${UV_URL_X86_64}";  SHA="${UV_SHA256_X86_64}" ;; \
      aarch64) URL="${UV_URL_AARCH64}"; SHA="${UV_SHA256_AARCH64}" ;; \
      *) echo "Unsupported arch: $ARCH" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "$URL" -o /tmp/uv.tar.gz \
 && echo "${SHA}  /tmp/uv.tar.gz" | sha256sum -c - \
 && mkdir -p /tmp/uv \
 && tar -xzf /tmp/uv.tar.gz -C /tmp/uv \
 && install -m 0755 "/tmp/uv/uv-${ARCH}-unknown-linux-gnu/uv" /usr/local/bin/uv \
 && install -m 0755 "/tmp/uv/uv-${ARCH}-unknown-linux-gnu/uvx" /usr/local/bin/uvx \
 && rm -rf /tmp/uv /tmp/uv.tar.gz /tmp/uv.env

# ---- Azure DevOps CLI (az) -------------------------------------------------
# azure-cli-core + the azure-devops extension, not full azure-cli (~500 MB of
# unused service modules). azure-cli-core and every transitive dep come from
# pins/az-requirements.txt (--require-hashes), the lock update_pins.py writes
# with pins/az.env; the build fails if they disagree. Extension wheel pinned by
# sha256 instead of the unpinned extension index. `-I` keeps PYTHONPATH and the
# volume-backed user site out of az. Bundled pip deleted: uv installs, and pip's
# vendored deps are scanner findings. So is ensurepip, which bundles another pip
# wheel, and so are Tcl/Tk, tkinter, IDLE and turtle (~11 MB), a GUI stack az
# never imports. The wrapper forces telemetry off (not relying on bypassing
# azure-cli's __main__), points requests at the system store instead of certifi
# so a --az private CA is trusted, and maps AZURE_DEVOPS_ORG_URL onto the
# extension's default org. The stage copies /opt/az (venv + managed CPython) and
# the wrapper; uv is copied in from the uv stage.
FROM base AS az
SHELL ["/bin/bash", "-eo", "pipefail", "-c"]
COPY --from=uv /usr/local/bin/uv /usr/local/bin/uv
COPY pins/az.env pins/azure-devops.env pins/az-requirements.txt /tmp/
# SC2016: the single-quoted $… lines are the az wrapper's own text, written
# literally into /usr/local/bin/az and expanded when az runs, not at build time.
# hadolint ignore=SC2016
RUN . /tmp/az.env && . /tmp/azure-devops.env \
 && grep -q "^azure-cli-core==${AZ_VERSION} " /tmp/az-requirements.txt \
 && whl="/tmp/${AZURE_DEVOPS_URL##*/}" \
 && curl -fsSL "$AZURE_DEVOPS_URL" -o "$whl" \
 && echo "${AZURE_DEVOPS_SHA256}  ${whl}" | sha256sum -c - \
 && UV_PYTHON_INSTALL_DIR=/opt/az/python uv venv --no-cache --managed-python --python 3.13 /opt/az/venv \
 && rm -rf /opt/az/python/cpython-*/bin/pip* /opt/az/python/cpython-*/lib/python3*/site-packages/pip* \
 && rm -rf /opt/az/python/cpython-*/lib/libtcl* /opt/az/python/cpython-*/lib/libtk* \
      /opt/az/python/cpython-*/lib/tcl9* /opt/az/python/cpython-*/lib/tk9* \
      /opt/az/python/cpython-*/lib/itcl* /opt/az/python/cpython-*/lib/thread* \
      /opt/az/python/cpython-*/lib/python3*/tkinter /opt/az/python/cpython-*/lib/python3*/idlelib \
      /opt/az/python/cpython-*/lib/python3*/turtledemo /opt/az/python/cpython-*/lib/python3*/turtle.py \
      /opt/az/python/cpython-*/lib/python3*/lib-dynload/_tkinter.* \
      /opt/az/python/cpython-*/lib/python3*/ensurepip \
 && ! /opt/az/venv/bin/python -I -c 'import tkinter' 2>/dev/null \
 && uv pip install --no-cache --python /opt/az/venv/bin/python \
      --require-hashes -r /tmp/az-requirements.txt \
 && uv pip install --no-cache --no-deps --python /opt/az/venv/bin/python \
      --target /opt/az/cliextensions/azure-devops "$whl" \
 && printf '%s\n' '#!/bin/sh' \
      'export AZURE_CORE_COLLECT_TELEMETRY=no' \
      'export REQUESTS_CA_BUNDLE="${REQUESTS_CA_BUNDLE:-/etc/ssl/certs/ca-certificates.crt}"' \
      '[ -z "${AZURE_DEVOPS_ORG_URL:-}" ] || export AZURE_DEVOPS_EXT__DEFAULTS_ORGANIZATION="${AZURE_DEVOPS_EXT__DEFAULTS_ORGANIZATION:-$AZURE_DEVOPS_ORG_URL}"' \
      'AZURE_EXTENSION_DIR=/opt/az/cliextensions exec /opt/az/venv/bin/python -I -c "import sys; from azure.cli.core import get_default_cli; sys.exit(get_default_cli().invoke(sys.argv[1:]))" "$@"' \
      > /usr/local/bin/az \
 && chmod 0755 /usr/local/bin/az \
 && AZURE_CONFIG_DIR=/tmp/azcfg az devops -h > /dev/null \
 && rm -rf "$whl" /tmp/azcfg /tmp/az.env /tmp/azure-devops.env /tmp/az-requirements.txt

# ---- tfenv -----------------------------------------------------------------
# pure-bash terraform version manager. Arch-independent (just bash scripts), so
# a single sha256 covers amd64 and arm64. We deliberately ship NO terraform
# binary; the project's `.terraform-version` (or an interactive `tfenv install
# <v>`) fetches the right version from releases.hashicorp.com at runtime, in the
# same runtime-fetch class as `pnpm dlx`/`uvx`. Installed under /opt (not /root)
# so image-level version bumps aren't shadowed by the claude-code-root named
# volume at runtime.
FROM base AS tfenv
SHELL ["/bin/bash", "-eo", "pipefail", "-c"]
COPY pins/tfenv.env /tmp/tfenv.env
RUN . /tmp/tfenv.env \
 && curl -fsSL "$TFENV_URL" -o /tmp/tfenv.tar.gz \
 && echo "${TFENV_SHA256}  /tmp/tfenv.tar.gz" | sha256sum -c - \
 && mkdir -p /opt/tfenv \
 && tar -xzf /tmp/tfenv.tar.gz -C /opt/tfenv --strip-components=1 \
 && ln -s /opt/tfenv/bin/tfenv /usr/local/bin/tfenv \
 && ln -s /opt/tfenv/bin/terraform /usr/local/bin/terraform \
 && rm /tmp/tfenv.tar.gz /tmp/tfenv.env

# ---- Final image -----------------------------------------------------------
FROM base
SHELL ["/bin/bash", "-eo", "pipefail", "-c"]

# Runtime packages from Ubuntu's archive, then the stage outputs. The apt names
# below are the security pins (each one's CVE is in its comment) plus the
# runtime set. Node's tarball links libstdc++ and libgcc; libstdc++6 is named so
# the final image keeps it even if the base stops shipping it.
#
# apt is spelled "apt" (quoted, no '='): bare `apt` next to `apt-get` trips
# dockle DKL-DI-0003 (space-split tokens, quotes kept, any 2 of {apt-get, apt,
# dist-upgrade}); `apt=<ver>` trips CIS-DI-0010 (every NAME=value word is
# FATAL unless on dockle-accept-key, see docker.yml). Only the post-merge
# publish run executes dockle. The shell strips the quotes, so apt-get sees apt.
#
# openssl, libssl3t64 and openssl-provider-legacy are named explicitly so apt
# upgrades them past the base image's 3.5.5-1ubuntu3.3 (CVE-2026-84782, fixed
# in 3.5.5-1ubuntu3.6, which no ubuntu:26.04 tag carries yet) — drop them at
# the next base-image bump that ships the fix.
# libcurl4t64 and libcurl3t64-gnutls (git's libcurl) are named for
# CVE-2026-92392, fixed in 8.18.0-1ubuntu2.8. A fresh build already gets that,
# but CI's gha cache kept serving this layer with 8.18.0-1ubuntu2.7 (see
# .trivyignore); naming them changes the RUN, so the layer is rebuilt. Drop
# them together with the openssl names.
# libbrotli1 (curl's brotli) is named for CVE-2026-111497, fixed in
# 1.2.0-3ubuntu0.1. Same stale-cache pattern: a fresh build gets the fix, CI's
# gha cache served 1.2.0-3build1. Drop at the next base-image bump.
# libc-bin is named for CVE-2026-136270, fixed in 2.43-2ubuntu2.8: the
# resolute-20261123 base still ships 2.43-2ubuntu2.7. Drop at the next
# base-image bump.
# passwd and login.defs (both from shadow) are named for CVE-2026-150246, fixed
# in 1:4.17.4-2ubuntu3.2: the resolute-20261123 base still ships
# 1:4.17.4-2ubuntu3 (#318). Drop at the next base-image bump.
# apt and libapt-pkg7.0 are named for CVE-2026-109518, fixed in
# 3.2.1ubuntu0.1: the digest-pinned base still ships 3.2.0 and CI's gha cache
# kept serving this layer stale. Naming them changes the RUN, so the layer is
# rebuilt against the current archive. Drop at the next base-image bump.
RUN apt-get update && apt-get install -y --no-install-recommends \
    "apt" libapt-pkg7.0 libc-bin passwd login.defs \
    libstdc++6 \
    openssl \
    libssl3t64 \
    openssl-provider-legacy \
    libcurl4t64 \
    libcurl3t64-gnutls \
    libbrotli1 \
    git \
    git-lfs \
    tmux \
    ncurses-term \
    jq \
    less \
    openssh-client \
 && git lfs install --system --skip-repo \
 && git config --system branch.autoSetupMerge false \
 && rm -rf /var/lib/apt/lists/*
# branch.autoSetupMerge=false: a workspace's .git/config is read-only in a
# session (run.sh stage_git_overlays, #1), so creating a branch from a remote
# one would print a failed config write for tracking it can't save. System
# scope, not GIT_CONFIG_* env: a session that exports its own GIT_CONFIG_COUNT
# replaces that whole set. Repo and global config still override it.

# Node.js: the tarball's bin/, lib/, include/ and share/ land in /usr/local. The
# npm that replaces the bundled one is installed in a layer further down.
COPY --from=node /opt/node/ /usr/local/

# gh and task keep their apt repo definitions (keyring + list) so `apt-get
# upgrade` still reaches them, as in the single-stage image. Their binaries are
# copied from the stages.
COPY --from=gh /etc/apt/keyrings/githubcli-archive-keyring.gpg /etc/apt/keyrings/githubcli-archive-keyring.gpg
COPY --from=gh /etc/apt/sources.list.d/github-cli.list /etc/apt/sources.list.d/github-cli.list
COPY --from=gh /usr/bin/gh /usr/bin/gh
COPY --from=task /etc/apt/keyrings/task-archive-keyring.gpg /etc/apt/keyrings/task-archive-keyring.gpg
COPY --from=task /etc/apt/sources.list.d/task.list /etc/apt/sources.list.d/task.list
COPY --from=task /usr/bin/task /usr/bin/task
COPY --from=glab /opt/glab/usr/ /usr/
COPY --from=awscli /usr/local/aws-cli /usr/local/aws-cli
COPY --from=uv /usr/local/bin/uv /usr/local/bin/uv
COPY --from=uv /usr/local/bin/uvx /usr/local/bin/uvx
# Before the npm layers: az moves monthly, claude-code near-daily.
COPY --from=az /opt/az /opt/az
COPY --from=az /usr/local/bin/az /usr/local/bin/az
COPY --from=tfenv /opt/tfenv /opt/tfenv
# These symlinks are made here, not copied: COPY dereferences a symlink that is
# named as its source, so a copied aws or tfenv would sit in /usr/local/bin as a
# plain file. The PyInstaller aws then looks for its libpython beside that file,
# and tfenv finds its helpers under /usr/local/lib. The directories they point
# into are copied above and below, so the links resolve.
RUN ln -s /usr/local/aws-cli/v2/current/bin/aws /usr/local/bin/aws \
 && ln -s /usr/local/aws-cli/v2/current/bin/aws_completer /usr/local/bin/aws_completer \
 && ln -s /opt/tfenv/bin/tfenv /usr/local/bin/tfenv \
 && ln -s /opt/tfenv/bin/terraform /usr/local/bin/terraform

# npm itself, replacing the one the Node tarball bundles. npm vendors its
# dependencies (undici, brace-expansion, tar, …), so their CVEs are cleared only
# by a newer npm release; pinning it in pins/npm.env lets the weekly refresh bump
# it with the same soak, signature audit and version check as the CLIs below.
# Its own layer, ahead of theirs, so an npm bump doesn't rerun the node layers.
# The tarball's npm was moved out of the copied tree by the node stage, so it
# is not in any layer here. It is bind-mounted from that stage for this one
# RUN only, and runs the install through node: the bootstrap is not on PATH
# and leaves no copy behind.
COPY pins/npm.env /tmp/npm.env
RUN --mount=type=bind,from=node,source=/opt/npm-bootstrap,target=/tmp/npm-bootstrap \
    . /tmp/npm.env \
 && node /tmp/npm-bootstrap/bin/npm-cli.js install -g --ignore-scripts "npm@${NPM_VERSION}" \
 && npm cache clean --force \
 && rm /tmp/npm.env

# npm-backed CLIs — pinned versions. Trust = npm's signed dist.integrity;
# run `npm audit signatures <pkg>@<ver>` when bumping.
# --ignore-scripts blocks lifecycle hooks for every package + transitive dep
# (hard security boundary, kept on). Exactly two packages are unusable without
# their own install script, so we invoke those two by hand — named here, each
# platform-detect + file moves only, no network/exec, re-read on each bump.
# Nothing else, and no transitive dep, ever gets a script run.
#  1. claude-code 2.1.x ships its real binary in a per-arch optional-dep
#     package; the launcher's postinstall (install.cjs) copies it over
#     bin/claude.exe. Without it `claude` is a stub that errors at exec.
#     Audit-verified for 2.1.131.
#  2. pnpm 12.x ships bin.pnpm as a shebang-less placeholder; install.js
#     hard-links the platform binary from the @pnpm/exe.linux-* optional dep
#     over it (copyFileSync fallback if the link fails). Its only spawnSync is
#     inside relinkNpmWindowsShims(), which returns unless platform is win32.
#     It branches on npm_lifecycle_event, unset here, so a manual call takes
#     the setup() path that does the linking. Skipping it *degrades* rather
#     than breaks: the placeholder execs bin/pnpm.mjs, paying a node startup
#     per call, nagging on stderr whenever stderr is a TTY, and — if the
#     optional dep were ever absent — downloading an unpinned binary from the
#     registry on first use. Hence the assertion below, which is the only
#     thing that can catch that state: pnpm prints its correct version and
#     exits 0 either way, and the nag is TTY-gated, so CI's version probe
#     (docker run, no TTY) cannot tell the two apart. Assert on ELF magic, not
#     on link count — a copyFileSync fallback is healthy with nlink 1.
# `npm root -g` over a hardcoded path so we don't break on a different prefix.
# npm tools carry version-only pins (no sha256): npm install verifies the
# registry-advertised dist.integrity (registry-integrity, not provenance; CI
# runs `npm audit signatures`). All three share this layer, so they share a COPY.
# Both npm layers end with `npm cache clean --force`: npm keeps every tarball it
# fetched under /root/.npm/_cacache, about 200 MB here (the claude-code
# platform package alone is 110 MB), which nothing in the image reads again.
COPY pins/claude-code.env pins/openspec.env pins/pnpm.env /tmp/
RUN . /tmp/claude-code.env && . /tmp/openspec.env && . /tmp/pnpm.env \
 && npm install -g --ignore-scripts \
      "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
      "@fission-ai/openspec@${OPENSPEC_VERSION}" \
      "pnpm@${PNPM_VERSION}" \
 && node "$(npm root -g)/@anthropic-ai/claude-code/install.cjs" \
 && node "$(npm root -g)/pnpm/install.js" \
 && magic=$(od -An -tx1 -N4 "$(npm root -g)/pnpm/pnpm" | tr -d ' \n') \
 && if [ "$magic" != "7f454c46" ]; then \
      echo "pnpm ${PNPM_VERSION}: bin.pnpm is not a native binary (magic ${magic});" >&2; \
      echo "install.js did not replace the placeholder — pnpm would run through node." >&2; \
      exit 1; \
    fi \
 && npm cache clean --force \
 && rm /tmp/claude-code.env /tmp/openspec.env /tmp/pnpm.env

# Plain `tmux` mode swallows Shift+Enter so Claude's prompt sees only Enter,
# forcing users to type `\` for a literal newline. `always` is required
# (not `on`) because Claude does not send the kitty activation request that
# `on` waits for — see claude-code#26629. /etc/tmux.conf, not
# /root/.tmux.conf, because /root is masked by the claude-code-root named
# volume at runtime. Harmless under tmux -CC: iTerm2 control mode bypasses
# tmux's input layer. Placed after npm install so edits don't invalidate
# the heavy AWS CLI / uv / glab / npm download layers above.
RUN cat > /etc/tmux.conf <<'EOF'
set -s extended-keys always
set -as terminal-features "*:extkeys"
EOF

# Ghostty sets TERM=xterm-ghostty, which run.sh forwards. ncurses-term ships
# Ghostty's entry only as `ghostty` (Debian's build has no xterm-ghostty
# alias), so tput, less and tmux would fail to look up the terminal. Link
# the name to the packaged entry rather than vendoring Ghostty's own
# terminfo: the bytes stay those of the signed Ubuntu package. infocmp fails
# the build if the lookup doesn't resolve. Late layer so it doesn't
# invalidate the downloads above.
RUN ln -sfn ../g/ghostty /usr/share/terminfo/x/xterm-ghostty \
 && infocmp xterm-ghostty >/dev/null

# DISABLE_AUTOUPDATER=1 keeps the pinned CLAUDE_CODE_VERSION authoritative —
# without it, claude auto-replaces itself at runtime, defeating the
# --ignore-scripts supply-chain pinning above. Bump the image to upgrade.
# No TASK_X_REMOTE_TASKFILES here: go-task's `includes:` from a remote URL left
# experimental in 3.53.1, so the feature is on by default and setting the opt-in
# makes every `task` invocation warn that the experiment is released. It stays a
# runtime code-fetch primitive in the same class as `pnpm dlx`/`uvx`;
# task still prompts before trusting a new remote Taskfile checksum.
# PATH: /root/.local/bin (the pip --user / `uv tool install` prefix) is appended
# LAST on purpose: it lives in the persistent claude-code-root volume and is
# writable by the session, so a binary one session drops there must never be
# able to shadow a system binary (git, gh, aws, …) on a later run. Tools
# installed into it stay runnable by name; only deliberate overrides are given
# up. This covers binary shadowing only — rc/config files on the same volume
# still carry a compromise into later sessions (docs/security.md "Threat model").
ENV CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1 \
    DISABLE_AUTOUPDATER=1 \
    IS_SANDBOX=1 \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    PATH="${PATH}:/root/.local/bin"

# Container starts as root so the entrypoint can chown /root to the host
# UID, then drops privileges via runuser. Steady-state, claude runs as the
# host user with no effective / permitted / ambient capabilities — the
# kernel clears those on the UID→non-zero transition; the bounding set
# retains the setup caps but is inert under `no-new-privileges`. Do not
# add a `USER` directive here: the entrypoint expects to start as root so
# it can perform the chown.
# See entrypoint.sh and run.sh's --cap-add lines for the full picture.

WORKDIR /workspaces

COPY --chmod=0755 entrypoint.sh session-registry.sh /usr/local/bin/

# What entrypoint.sh prints at startup (#337). Last, so a new version or commit
# rebuilds nothing above. No '=' in the RUN: dockle flags NAME=value words, and
# the two ARG names are on docker.yml's dockle-accept-key.
ARG CLAUDE_DOCKER_VERSION=dev
ARG CLAUDE_DOCKER_REVISION=
RUN printf 'version %s\nrevision %s\nbuilt %s\n' \
      "${CLAUDE_DOCKER_VERSION}" "${CLAUDE_DOCKER_REVISION}" "$(date -u +%F)" \
      > /etc/claude-docker-build

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["claude"]
