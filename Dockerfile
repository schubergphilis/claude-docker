# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Schuberg Philis
#
# Pinned base image (digest pins all arches via the multi-arch index).
# Bump with: docker buildx imagetools inspect ubuntu:26.04 --format '{{.Manifest.Digest}}'
# Ubuntu (not Debian): only ubuntu:26.04 ships git ≥ 2.48 in its main archive,
# needed for the `extensions.relativeWorktrees` repo extension. Rationale and
# alternatives in openspec/changes/worktree-relative-paths/design.md.
FROM ubuntu:resolute-20261123@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd

# pipefail propagates failures in RUN ... | ... — without this, a failed curl
# into tee/sha256sum silently succeeds and the build continues with bad data.
SHELL ["/bin/bash", "-eo", "pipefail", "-c"]

# nodejs stays a MANUAL pin: NodeSource's apt repo is signed, and its publish
# dates aren't cleanly machine-readable for the soak, so update_pins.py leaves
# it alone and only reminds the operator to check it.
# NODE_VERSION format is NodeSource's: <upstream>-1nodesource1.
# Bump with: curl -fsSL https://deb.nodesource.com/node_24.x/dists/nodistro/main/binary-amd64/Packages.gz | gunzip | grep -E '^(Package|Version):' | head -4
ARG NODE_VERSION=24.22.1-1nodesource1

# task (go-task) is the same class of MANUAL pin as nodejs above: it installs from
# a signed apt repo (Cloudsmith), and update_pins.py only knows how to pin direct
# downloads by URL + sha256, so it never rewrites this ARG. It does REPORT on it:
# each run reads the same Packages index as the command below (for the suite the
# FROM tag names) and flags the pin when a newer version has been published. That
# report is the only thing watching this pin — Cloudsmith retains every published
# version, so a stale pin keeps building successfully and forever.
# Bump with (stanza-scoped and sorted, so it agrees with update_pins.py rather
# than trusting the index's happens-to-be-newest-first order):
# Bump with: curl -fsSL https://dl.cloudsmith.io/public/task/task/deb/ubuntu/dists/resolute/main/binary-amd64/Packages.gz | gunzip | awk '/^Package: task$/{t=1} /^Version:/{if(t){print $2; t=0}} /^$/{t=0}' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1
ARG TASK_VERSION=3.53.1

# Go is the other MANUAL pin (ARG GO_VERSION + per-arch sha256, see its block
# below): go.dev's release feed has no publish dates, so update_pins.py can't
# soak-gate it and only reports how the pin compares to the latest stable.
#
# Every other tool's version (and per-arch sha256) is a GENERATED pin under
# pins/<tool>.env — NOT an ARG. Each install RUN below COPYs and sources its
# fragment, so `docker build .` is reproducible from the committed lockfile with
# no --build-arg. Refresh them with uv run scripts/update_pins.py (see
# docs/maintenance.md): it selects the newest stable version already past its
# soak window (7 days; 1 day for claude-code) and recomputes the hashes. The
# soak policy that used to be hand-applied here now lives in that script. To
# override a single tool: uv run scripts/update_pins.py --pin <tool>=<version>.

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

# NodeSource ships Node 24 LTS pinned to upstream releases — Ubuntu's archive
# `nodejs` tracks an older minor and isn't LTS-pinned. `nodistro` is
# NodeSource's distro-independent codename (works on any Debian/Ubuntu).
# The npm NodeSource bundles is replaced by a pinned one further down (see the
# npm layer before the npm-backed CLIs).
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
# apt and libapt-pkg7.0 are named for CVE-2026-109518, fixed in
# 3.2.1ubuntu0.1: the digest-pinned base still ships 3.2.0 and CI's gha cache
# kept serving this layer stale. Naming them changes the RUN, so the layer is
# rebuilt against the current archive. Drop at the next base-image bump.
# apt is spelled "apt" (quoted, no '='): bare `apt` next to `apt-get` trips
# dockle DKL-DI-0003 (space-split tokens, quotes kept, any 2 of {apt-get, apt,
# dist-upgrade}); `apt=<ver>` trips CIS-DI-0010 (every NAME=value word is
# FATAL unless on dockle-accept-key, see docker.yml). Only the post-merge
# publish run executes dockle. The shell strips the quotes, so apt-get sees apt.
RUN apt-get update && apt-get install -y --no-install-recommends \
    "apt" libapt-pkg7.0 libc-bin \
    ca-certificates curl gnupg \
 && install -d -m 0755 /etc/apt/keyrings \
 && curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
      | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg \
 && chmod go+r /etc/apt/keyrings/nodesource.gpg \
 && echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_24.x nodistro main" \
      > /etc/apt/sources.list.d/nodesource.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      "nodejs=${NODE_VERSION}" \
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
      unzip \
 && git lfs install --system --skip-repo \
 && git config --system branch.autoSetupMerge false \
 && rm -rf /var/lib/apt/lists/*
# branch.autoSetupMerge=false: a workspace's .git/config is read-only in a
# session (run.sh stage_git_overlays, #1), so creating a branch from a remote
# one would print a failed config write for tracking it can't save. System
# scope, not GIT_CONFIG_* env: a session that exports its own GIT_CONFIG_COUNT
# replaces that whole set. Repo and global config still override it.

# GitHub CLI (keyring fetched at build; TODO: commit the keyring to the repo)
RUN install -d -m 0755 /etc/apt/keyrings \
 && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
      | tee /etc/apt/keyrings/githubcli-archive-keyring.gpg > /dev/null \
 && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
 && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends gh \
 && rm -rf /var/lib/apt/lists/*

# Task (go-task) — the upstream apt instructions are `curl … setup.deb.sh | bash`;
# that script is inlined here instead (fetch key, write sources.list, install), so
# nothing pipes a remote script into a shell at build time. Repo, key and layout
# are exactly what setup.deb.sh produces. Cloudsmith serves one pool under every
# codename path, so $VERSION_CODENAME survives a base-image bump to a release the
# repo has no explicit dist for.
# Version-pinned via TASK_VERSION (unlike `gh` above, which floats): Cloudsmith
# keeps every published version in the pool, so pinning here does not break on the
# next upstream release the way pinning against Ubuntu's own archive would.
RUN . /etc/os-release \
 && install -d -m 0755 /etc/apt/keyrings \
 && curl -fsSL https://dl.cloudsmith.io/public/task/task/gpg.046FD1186CA342F0.key \
      | gpg --dearmor -o /etc/apt/keyrings/task-archive-keyring.gpg \
 && chmod go+r /etc/apt/keyrings/task-archive-keyring.gpg \
 && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/task-archive-keyring.gpg] https://dl.cloudsmith.io/public/task/task/deb/ubuntu ${VERSION_CODENAME} main" \
      > /etc/apt/sources.list.d/task.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends "task=${TASK_VERSION}" \
 && rm -rf /var/lib/apt/lists/*

# GitLab CLI (glab) — version + download URL + sha256 from the generated
# pins/glab.env. The URL is sourced from the fragment (not rebuilt here), so the
# pinned sha256 provably covers the exact .deb update_pins.py hashed — the two
# can't drift. COPY sits immediately before its RUN so a glab pin bump only
# rebuilds this layer and those after it, not the apt/gh layers above.
COPY pins/glab.env /tmp/glab.env
RUN . /tmp/glab.env; set -e; ARCH=$(dpkg --print-architecture); \
    case "$ARCH" in \
      amd64) URL="${GLAB_DEB_URL_AMD64}"; SHA="${GLAB_DEB_SHA256_AMD64}" ;; \
      arm64) URL="${GLAB_DEB_URL_ARM64}"; SHA="${GLAB_DEB_SHA256_ARM64}" ;; \
      *) echo "Unsupported arch for glab: $ARCH" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "$URL" -o /tmp/glab.deb \
 && echo "${SHA}  /tmp/glab.deb" | sha256sum -c - \
 && apt-get install -y --no-install-recommends /tmp/glab.deb \
 && rm /tmp/glab.deb /tmp/glab.env

# AWS CLI v2 — version + download URL + sha256 from the generated pins/awscli.env.
# URL sourced from the fragment so the pinned sha256 covers exactly what is
# fetched (the URL is single-sourced in update_pins.py, not rebuilt here).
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

# uv (Astral) — pinned version + sha256 verify; uvx ships in the same archive.
# gnu variant: ubuntu is glibc; musl would silently fail at runtime.
# URL + hash pinned in pins/uv.env (not fetched from a .sha256 sidecar) so a CDN
# swap is caught at build time, and the hash provably covers the sourced URL —
# same trust model as the AWS CLI block above. ARCH still drives the path *inside*
# the archive (uv-<arch>-unknown-linux-gnu/), which is not a download URL.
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

# Go toolchain — the official tarball from go.dev, unpacked into /usr/local/go
# exactly as https://go.dev/doc/install prescribes (no apt: Ubuntu's golang-go
# tracks an older release and splits GOROOT across paths the upstream installer
# assumes are one tree).
# MANUAL pin, like NODE_VERSION above and NOT a pins/ fragment: go.dev's release
# JSON carries no publish dates, so update_pins.py cannot evaluate its soak
# window for Go — it only reminds the operator to look. 1.26.11 was pinned on
# 2026-11-21, 11 days after its release on 2026-11-10 and so past the 7-day
# soak. It fixes eight High stdlib CVEs (CVE-2026-97033 to 97039 and
# CVE-2026-97043) that fail the grype gate. Both hashes were checked against
# locally downloaded tarballs.
# Bump with (version + both hashes in one shot):
#   curl -fsSL 'https://go.dev/dl/?mode=json' | jq -r '.[] | select(.stable) |
#     .version, (.files[] | select(.os=="linux" and .kind=="archive" and
#     (.arch=="amd64" or .arch=="arm64")) | "  " + .arch + " " + .sha256)'
# Confirm a bump the way these two hashes were produced: download both tarballs
# and sha256sum them locally rather than trusting the JSON's advertised digest.
# Placed before the npm layers on purpose — the tarball is ~64 MB and Go moves far
# less often than the claude-code pin, so a weekly claude-code bump does not
# re-download it.
# api/ (the stdlib API compatibility lists for Go's own release checks), test/
# (the compiler's regression suite) and every src/**/testdata are only read by
# tests of Go itself, never by building or testing user code, so they go.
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

# Azure DevOps CLI: azure-cli-core + the azure-devops extension, not full
# azure-cli (~500 MB of unused service modules). azure-cli-core and every
# transitive dep come from pins/az-requirements.txt (--require-hashes), the lock
# update_pins.py writes with pins/az.env; the build fails if they disagree.
# Extension wheel pinned by sha256 instead of the unpinned extension index.
# `-I` keeps PYTHONPATH and the volume-backed user site out of az. Bundled pip
# deleted: uv installs, and pip's vendored deps are scanner findings. So is
# ensurepip, which bundles another pip wheel, and so are Tcl/Tk, tkinter, IDLE
# and turtle (~11 MB), a GUI stack az never imports. The
# wrapper forces telemetry off (not relying on bypassing azure-cli's __main__),
# points requests at the system store instead of certifi so a --az private CA
# is trusted, and maps AZURE_DEVOPS_ORG_URL onto the extension's default org.
# Before the npm layers: az moves monthly, claude-code near-daily.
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

# npm itself, replacing the one NodeSource bundles with nodejs. npm vendors its
# dependencies (undici, brace-expansion, tar, …), so their CVEs are cleared only
# by a newer npm release; pinning it in pins/npm.env lets the weekly refresh bump
# it with the same soak, signature audit and version check as the CLIs below.
# Its own layer, ahead of theirs, so an npm bump doesn't rerun the apt layer.
COPY pins/npm.env /tmp/npm.env
RUN . /tmp/npm.env \
 && npm install -g --ignore-scripts "npm@${NPM_VERSION}" \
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

# tfenv — pure-bash terraform version manager. Arch-independent (just
# bash scripts), so a single sha256 covers amd64 and arm64. We deliberately
# ship NO terraform binary; the project's `.terraform-version` (or an
# interactive `tfenv install <v>`) fetches the right version from
# releases.hashicorp.com at runtime, in the same runtime-fetch class as
# `pnpm dlx`/`uvx`. Installed under /opt (not /root) so image-level
# version bumps aren't shadowed by the claude-code-root named volume.
# Placed after the heavier npm install so a tfenv version bump doesn't
# invalidate that layer's cache (tfenv pins move far less often than the
# claude-code/openspec/pnpm pins above).
COPY pins/tfenv.env /tmp/tfenv.env
RUN . /tmp/tfenv.env \
 && curl -fsSL "$TFENV_URL" -o /tmp/tfenv.tar.gz \
 && echo "${TFENV_SHA256}  /tmp/tfenv.tar.gz" | sha256sum -c - \
 && mkdir -p /opt/tfenv \
 && tar -xzf /tmp/tfenv.tar.gz -C /opt/tfenv --strip-components=1 \
 && ln -s /opt/tfenv/bin/tfenv /usr/local/bin/tfenv \
 && ln -s /opt/tfenv/bin/terraform /usr/local/bin/terraform \
 && rm /tmp/tfenv.tar.gz /tmp/tfenv.env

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

# Go environment. Spelled with a literal /root rather than ${HOME}: Docker does
# not define HOME during the build, so "${HOME}/go" would expand to "/go". /root
# is correct for both paths through the entrypoint — the legacy root fallback,
# and the dropped-privilege user, whose passwd entry is created with -d /root.
# GOROOT is already baked into the go.dev tarball; set explicitly so scripts that
# read the variable directly (rather than `go env GOROOT`) see it too.
# GOBIN is spelled out rather than written as ${GOPATH}/bin for the same class of
# reason: Docker resolves a variable against the value from *before* the current
# instruction, so ${GOPATH}/bin inside this ENV would yield "/bin".
ENV GOBIN=/root/go/bin \
    GOPATH=/root/go \
    GOROOT=/usr/local/go

# DISABLE_AUTOUPDATER=1 keeps the pinned CLAUDE_CODE_VERSION authoritative —
# without it, claude auto-replaces itself at runtime, defeating the
# --ignore-scripts supply-chain pinning above. Bump the image to upgrade.
# No TASK_X_REMOTE_TASKFILES here: go-task's `includes:` from a remote URL left
# experimental in 3.53.1, so the feature is on by default and setting the opt-in
# makes every `task` invocation warn that the experiment is released. It stays a
# runtime code-fetch primitive in the same class as `pnpm dlx`/`uvx`/`go install`;
# task still prompts before trusting a new remote Taskfile checksum.
# PATH: /usr/local/go/bin comes first — the go.dev-prescribed entry for the
# toolchain, ahead of the system paths so the image's pinned Go wins.
# /root/.local/bin (the pip --user / `uv tool install` prefix) and /root/go/bin
# (the GOPATH default, where `go install` writes) are appended LAST on purpose:
# both live in the persistent claude-code-root volume and are writable by the
# session, so a binary one session drops there must never be able to shadow a
# system binary (git, gh, aws, …) on a later run. Tools installed into either
# stay runnable by name; only deliberate overrides are given up. This covers
# binary shadowing only — rc/config files on the same volume still carry a
# compromise into later sessions (docs/security.md "Threat model").
ENV CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1 \
    DISABLE_AUTOUPDATER=1 \
    IS_SANDBOX=1 \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    PATH="/usr/local/go/bin:${PATH}:/root/.local/bin:/root/go/bin"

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

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["claude"]
