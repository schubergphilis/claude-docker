## Why

Claude Code 2.1.355 adds a `CLAUDE_CODE_USE_GATEWAY_AUTH` switch. The precedence test fails the pin refresh (#327) until someone classifies it, as the spec asks.

The switch is undocumented: neither the changelog nor the env-vars page mentions it. Probed against the 2.1.355 binary with `--network none`:

- With `ANTHROPIC_AUTH_TOKEN` set, `CLAUDE_CODE_USE_GATEWAY=1` makes `claude auth status` report the `gateway` provider. `CLAUDE_CODE_USE_GATEWAY_AUTH=1` leaves it at `firstParty`, and the model request is the same as without the switch.
- `CLAUDE_CODE_USE_GATEWAY` still selects gateway mode, with `CLAUDE_CODE_USE_GATEWAY_AUTH` at `0` too, so the new switch does not replace it.
- With the endpoint pinned, a project that sets the new switch does not move the traffic.

So it selects no backend on its own. The probe can't rule out an effect in combination with other state, so it is pinned off instead of listed as harmless. That is how `CLAUDE_CODE_USE_GATEWAY`, no bypass by itself either, is treated: a project has no reason to set it.

## What Changes

- The `--egress-lock` managed settings also set `CLAUDE_CODE_USE_GATEWAY_AUTH` to `0`.
- The precedence test gains a `gateway-auth` case.

## Capabilities

### Modified Capabilities

- `api-egress-policy`: *The gateway auth switch is pinned off* added. It is a requirement of its own because the one that lists the backend switches is already over `--strict`'s length limit.

## Impact

- Changed: `run.sh`, `tests/bats/run.bats`, `tests/smoke/assert-in-container.sh`, `tests/integration/precedence-in-container.sh`.
- Sessions without `--egress-lock` don't change.
