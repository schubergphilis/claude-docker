## Why

The image gate fails on CVE-2026-150246 in `passwd` and `login.defs` (shadow).
The Dockerfile now installs `1:4.17.4-2ubuntu3.2`, which Ubuntu marks as the
released fix for resolute (#318). Grype's database still lists the CVE as
unfixed there, so it flags the fixed package, and the gate fails every PR
until grype's data catches up, at a time we can't predict.

The spec allows a suppression that names a vulnerability identifier only when
the distribution marks the package not-affected. The objections to identifier
scoping don't apply to a rule that is also limited to the exact version the
distribution says fixes the CVE. A newer version would make the rule match
nothing, which is harmless and does not let anything through. And because the
rule covers that one finding in that one version, any other CVE in the
package, or the same CVE in any other version, stays enforced.

## What Changes

- **image-distribution**: *Accepted scanner findings are recorded and scoped*
  allows a second identifier-scoped exception: a finding in the exact package
  version the distribution marks as fixing it, while the scanner's database
  still lists it as unfixed. The rule names the identifier, the package, its
  type and that version, and records the distribution's fixed version.
- `.grype.yaml` gains that rule for CVE-2026-150246 in `passwd` and
  `login.defs` at `1:4.17.4-2ubuntu3.2`.
- `docs/security.md` and `docs/installation.md` describe the exception.

## Capabilities

### Modified Capabilities

- `image-distribution`: *Accepted scanner findings are recorded and scoped*.

## Impact

- Changed: `.grype.yaml`, `docs/security.md`, `docs/installation.md`.
- No change to Trivy, which already sees the fixed version as fixed.
