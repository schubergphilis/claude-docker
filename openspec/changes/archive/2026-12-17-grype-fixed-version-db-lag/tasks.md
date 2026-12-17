## 1. Spec

- [x] 1.1 MODIFIED `image-distribution`: *Accepted scanner findings are recorded and scoped*
- [x] 1.2 `openspec validate grype-fixed-version-db-lag --strict` passes

## 2. Config and docs

- [x] 2.1 `.grype.yaml`: CVE-2026-150246 rules for `passwd` and `login.defs`, type `deb`, version `1:4.17.4-2ubuntu3.2`, with their reason
- [x] 2.2 `docs/security.md` and `docs/installation.md` describe the exception

## 3. Archive

- [x] 3.1 Archive the change (syncs `openspec/specs/`)
