## 1. Spec

- [x] 1.1 MODIFIED `image-distribution`: *Accepted scanner findings are recorded and scoped* refers to the two exceptions
- [x] 1.2 ADDED *A finding the distribution rules out is suppressed by identifier*, with a boundary scenario
- [x] 1.3 ADDED *A fixed version the scanner still flags is suppressed by identifier and version*
- [x] 1.4 `openspec validate grype-fixed-version-db-lag --strict` passes

## 2. Image, config and docs

- [x] 2.1 Dockerfile: name `passwd` and `login.defs` in the first apt layer so they upgrade to `1:4.17.4-2ubuntu3.2`
- [x] 2.2 `.grype.yaml`: CVE-2026-150246 rules for `passwd` and `login.defs`, type `deb`, version `1:4.17.4-2ubuntu3.2`, with their reason
- [x] 2.3 `docs/security.md` and `docs/installation.md` describe the exception

## 3. Archive

- [x] 3.1 Archive the change (syncs `openspec/specs/`)
