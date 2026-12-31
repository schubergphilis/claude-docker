## Context

The single-stage Dockerfile carries fetch-only packages and the NodeSource apt
trust root into the final image. Issue #184 proposes a multi-stage build and the
nodejs.org tarball. Merged work (#181, #185, #186) already trimmed npm caches, Go
and az's Python.

## Decisions

- **Stages per tool, shared `base`.** `base` holds the Ubuntu setup that every
  stage needs (apt sandbox, `ubuntu` user removal, pebble removal, curl, TLS roots,
  xz). Tool stages `FROM base`, so BuildKit builds them in parallel. The final
  stage is `FROM base` plus the runtime packages and the COPYs.
- **Stages keep the verify step.** Binary tools keep their sha256 check; gh and
  task keep their signed apt repo, with the keyring and sources list copied into
  the final image so `apt-get upgrade` still reaches them.
- **Node tarball, not apt.** The tarball is extracted in the `node` stage to
  `/opt/node`, and the final image COPYs it to `/usr/local`. Its bundled npm and
  the LICENSE/README files are removed; `include/node` (headers) is kept, so
  native modules build offline as before.
- **Node pin as a fragment.** `pins/node.env` is written by `update_pins.py` with
  the same per-arch URL and sha256 layout as uv. The soak uses the release dates in
  `nodejs.org/dist/index.json` (LTS only, pinned major line). The dates carry no
  time of day, so the soak counts from midnight UTC; that can be up to one day
  early, which is harmless at a 7-day window.
- **glab via dpkg-deb -x.** glab is one static binary with no maintainer scripts,
  so the stage unpacks the .deb and the final image COPYs its files. The dpkg
  database no longer lists glab.
- **python3 is not kept.** NodeSource's package depended on it; the tarball does
  not. node-gyp needs one for native builds, so that is a behaviour change to
  review (see the PR).

## Not done here

- Go is already gone from the image (removed in an earlier change).
- Node headers are kept (57 MB). Dropping them would make node-gyp download them
  on demand; that is a separate decision.
- The Node version is held at 24.22.1, the version the image already ships. The
  weekly refresh moves it to the newest soaked LTS release.
