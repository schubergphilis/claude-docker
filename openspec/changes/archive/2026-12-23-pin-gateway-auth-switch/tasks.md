## 1. Managed settings

- [x] 1.1 `gen_egress_managed_settings` pins `CLAUDE_CODE_USE_GATEWAY_AUTH` off
- [x] 1.2 The bats and smoke assertions on the generated settings include it

## 2. Precedence test

- [x] 2.1 `gateway-auth` case, in the control and the managed run
- [x] 2.2 The precedence test passes with Claude Code 2.1.355
