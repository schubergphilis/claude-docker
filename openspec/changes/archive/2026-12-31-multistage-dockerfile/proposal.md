## Why

The Dockerfile is a single stage. Node.js comes from NodeSource's apt repo, which
drags in a system Python 3.14 (about 17 MB) and a bundled npm that the pinned npm
then replaces. Fetch-only packages (`gnupg`, `unzip`) stay in the final image, and
the tools build one after another although most do not depend on each other.

## What Changes

- The Dockerfile becomes multi-stage. Each downloaded tool (node, gh, task, glab,
  AWS CLI, uv, az, tfenv) is fetched, verified and unpacked in its own stage, and
  the final image COPYs only the installed files. Fetch-only packages stay in the
  stages.
- Node.js is installed from the nodejs.org tarball, sha256-pinned per architecture
  in `pins/node.env`, instead of NodeSource apt. The tarball's bundled npm is
  dropped; headers are kept so native npm modules still build offline.
- `node` becomes an automated pin in `update_pins.py` (LTS release index, soaked
  like the other tools), so the runtime version check covers it. It stops being a
  manual reminder.

The final image keeps the same tools, versions and paths on PATH. `/usr/bin/node`
and `/usr/bin/npm` move to `/usr/local/bin`, where the npm layers resolve them.

## Impact

- Specs: `version-pin-refresh` (Node.js is an automated pin; it is no longer a
  manual reminder).
- Code: `Dockerfile`, `pins/node.env`, `scripts/update_pins.py`,
  `tests/test_update_pins.py`, docs on the pin workflow.
- Behaviour: no Python 3 comes with Node.js any more. Native npm builds that need
  `python3` for node-gyp must find one elsewhere (the base image or a child image).
