## 1. Pin tooling

- [x] 1.1 Register `node` as a `nodejs`-kind tool in `scripts/update_pins.py`, with its LTS candidates and fragment lines
- [x] 1.2 Generate `pins/node.env` (24.22.1, both architectures)
- [x] 1.3 Drop the `nodejs` manual reminder; update `tests/test_update_pins.py`

## 2. Dockerfile

- [x] 2.1 Split the image into per-tool stages FROM a shared `base`
- [x] 2.2 Install Node.js from the verified nodejs.org tarball; remove NodeSource and its python3 dependency
- [x] 2.3 COPY only installed files into the final image; keep the apt security pins in the final apt layer

## 3. Docs and spec

- [x] 3.1 Update `docs/maintenance.md`, `docs/security.md` and the pins-updater report text
- [x] 3.2 Write the `version-pin-refresh` deltas and validate with `openspec validate multistage-dockerfile --strict`
- [x] 3.3 Archive the change so the synced specs ship in the PR

## 4. Verification

- [x] 4.1 `hadolint --config .hadolint.yaml Dockerfile` (no new findings)
- [x] 4.2 `python3 -m unittest discover -s tests -p 'test_*.py'`
- [ ] 4.3 `docker build` and `tests/smoke/smoke.sh` (not run: no Docker daemon in the authoring environment; CI runs them)
