# Plan 014: HTTP/3 early-data admission has tests

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/core/http3.odin tests/unit/core`
> On a mismatch, STOP.

## Status

- **Priority**: P2
- **Effort**: S
- **Risk**: LOW
- **Depends on**: none
- **Category**: tests
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:sonnet` — four in-process cases around one existing procedure
- **Fallback executor**: `codex`

## Why this matters

`http3_allow_early` is the only gate between a TLS ticket's early data and the application policy. Nothing in the tree calls it from a test. A later edit can drop early data that the application accepted, or hand the application a request whose header view was never built. This plan locks the four outcomes. It does not add a 0-RTT client.

## Current state

`src/core/http3.odin`:

```odin
early_request_policy:    proc(_: rawptr, _: ^Request) -> bool,
```

Inside `http3_listen`, the engine callback is installed only when the application set one:

```odin
early_policy: http3.Early_Request_Policy
if state.config.early_request_policy != nil {
    early_policy = http3_allow_early
}
```

That value is stored on `state.live.config.early_request_policy` (about line 276). A nil application policy leaves the engine callback nil. The engine then drops ticket early data. Do not install `http3_allow_early` when the application policy is nil.

`http3_create_request` copies `wire.early` onto `request.early_data` (about line 478). `http3_poll` copies it again (about line 558).

```odin
http3_allow_early :: proc(data: rawptr, wire: ^http3.Server_Request) -> bool {
    owner := cast(^Http3)data
    if owner.config.early_request_policy == nil {
        return false
    }
    state := cast(^Http3_Request)wire.user_data
    if state == nil {
        state = http3_create_request(owner, wire)
        if state == nil {
            return false
        }
        wire.user_data = state
    }
    if state.failed {
        return false
    }
    return owner.config.early_request_policy(owner.config.early_request_data, &state.connection.request)
}
```

No test file names `early_request_policy`, `early_data`, or `http3_allow_early`.

`tests/unit/core` is `package saba_core`. The runner copies it into `src/core`, so the test can call `http3_allow_early`. Do not open a socket and do not construct a QUIC client.

Tabs. No whole-file `odinfmt`. Compiler: `/Users/kakurega/dev/oss/Odin/odin`. If that binary is missing, STOP.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| New tests | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/core -- -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=saba_core.http3_early_data_admission` | exit 0 |

If the runner ignores the name filter and runs all of `unit/core`, that is success when the suite exits 0.

## Scope

**In scope**

- `tests/unit/core/http3_early_data_test.odin` (create)
- `src/core/http3.odin` only if a test cannot reach `http3_allow_early` without a one-line test seam that production code never calls. Prefer no production edit.

**Out of scope**

- A 0-RTT or ticketed client
- Changing when the engine callback is installed
- `http3_create_request` beyond what the tests observe through `http3_allow_early`

## Git workflow

- Branch: `advisor/014-early-data-admission`
- One commit: `test(core): HTTP/3 early data is admitted only by the application policy`
- Do not push.
- Do not mention an AI tool in the commit message. Do not add a Co-Authored-By or Generated-with trailer.

## Steps

### Step 1: Write the four cases

Create `tests/unit/core/http3_early_data_test.odin` as `package saba_core`. One test procedure, `http3_early_data_admission`.

Build the smallest values that reach each branch. Do not call `http3_listen`.

1. `Http3.config.early_request_policy` is nil. `http3_allow_early` returns false. The nil check returns before `wire` is read, so a nil wire is acceptable here.
2. Policy is non-nil and counts calls. `wire.user_data` is an `Http3_Request` with `failed == true`. The result is false and the counter stays 0. Do not let this case call `http3_create_request`.
3. `failed == false` and `connection.request.early_data == true`. The policy returns true only when `request.early_data` is true. The result is true and the policy saw `early_data == true`.
4. The same request with the policy returning false. The result is false.

Heap-allocate any `Http3_Request` you put on a wire. Do not put two large connection objects on the stack if the compiler warns about the stack.

**Verify**: the command in the table exits 0, and `rg "http3_allow_early" tests/unit/core/http3_early_data_test.odin` shows the four calls.

## Test plan

The four cases above are the whole test. No new production behavior.

## Done criteria

- [ ] The four cases exist and pass under `task test -- unit/core`
- [ ] No QUIC client and no socket was added
- [ ] `http3_listen` still assigns `http3_allow_early` only when `config.early_request_policy != nil`
- [ ] No files outside the in-scope list are modified
- [ ] `plans/README.md` status row updated

## STOP conditions

- `http3_allow_early` no longer returns false for a nil policy, or no longer returns false when `state.failed` is set, before you have added tests. The production rule changed. Report that instead of rewriting the tests to match a new rule.
- Exercising the policy requires `http3_create_request` or a live listener. STOP rather than standing up UDP.
- The name filter cannot select the test and the rest of `unit/core` fails for a reason outside this file. Report the failure. Do not weaken other tests.

## Maintenance notes

A future 0-RTT interop test belongs in `tests/interop/http3` after these cases exist. Nil policy must remain "engine drops early data", not "Saba accepts it".
