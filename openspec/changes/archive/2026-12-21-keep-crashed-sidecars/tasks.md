## 1. Prune

- [x] 1.1 Keep a stopped sidecar while an agent container is attached to one of its networks, or when the lookup fails
- [x] 1.2 Save a labelled stopped egress proxy's log before removing it; keep it when saving fails
- [x] 1.3 BATS cases: kept while attached, kept on a failed lookup, log saved before removal, kept when the log can't be saved

## 2. Docs

- [x] 2.1 `docs/auth.md`: stopped sidecars in the leftover sidecars section
