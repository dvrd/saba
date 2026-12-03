# Plan 021: A finished HTTP/2 stream is reaped or the reap queue grows

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/core/http2.odin tests/unit/core`
> On a mismatch, STOP.

## Status

- **Priority**: P2
- **Effort**: M
- **Risk**: MED
- **Depends on**: none
- **Category**: bug
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:opus` — the queue's overflow is a lifecycle bug; a reap from the wrong place re-enters the event pump
- **Fallback executor**: `codex`

## Why this matters

`h2_remember` records a finished stream so `h2_settle` can pass it to `connection_reap`. When the slice is full it returns without recording the handle. That handle is never reaped. The slice is sized at twice the stream allowance so a grace period can outlive the lease. This plan finds whether a real pass can exceed that size and, if it can, keeps the handle. It does not change the reset budget.

## Current state

`src/core/http2.odin`:

Capacity, about line 243, while the session is created:

```odin
capacity := max(2, 2 * allowance)
session.reap, reap_error = make([]h2.Stream_Handle, capacity, allocator)
```

`allowance` is the number of concurrent streams the connection accepts. There are `allowance` request slots and `allowance` upgrade slots.

```odin
h2_remember :: proc(session: ^HTTP2_Session, handle: h2.Stream_Handle) {
    if session == nil || handle.stream_id == 0 {
        return
    }
    for index in 0 ..< session.reap_count {
        if session.reap[index] == handle {
            return
        }
    }
    if session.reap_count >= len(session.reap) {
        return
    }
    session.reap[session.reap_count] = handle
    session.reap_count += 1
}
```

The `return` when the slice is full drops the handle.

`h2_settle` (about 362–396) calls `h2.connection_reap`. On `Invalid_State` it keeps the handle in the slice. The comment above it says the grace barrier can outlive the lease and the spare slots cover that.

Callers of `h2_remember`: lines about 445 (refused new stream), 480 (`Reset_Event`), 489 (`Not_Processed_Event`), 1233 (`h2_upgrade_release`), 1818 (`h2_request_release`). The release helpers free the request or upgrade after remembering. They cannot retry later.

`h2_step` (about 1068–1104) calls `h2_settle` at the start of each pass, then pumps events and finishes requests, then calls `h2_settle` again when `h2_requests_finish` is true. One `h2_pump_events` loop can remember many handles before the next settle.

`unproductive_frames` stays at the engine default `H2_RESET_BURST` (200). `unproductive_refund` stays 0. Do not set either from this plan.

`connection_reap` lives in the pinned async package, not in this repository. Read it in the installed collection before calling it from `h2_remember`.

Tabs. No whole-file `odinfmt`. Compiler: `/Users/kakurega/dev/oss/Odin/odin`. If it is missing, STOP.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Core | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/core integration/core -- -define:ODIN_TEST_THREADS=1` | exit 0 |
| Budget untouched | `rg "unproductive_frames|unproductive_refund" src/core/http2.odin` | the same assignments as before your edit |

## Scope

**In scope**

- `src/core/http2.odin` — `h2_remember` and, if a caller must hear about failure, `h2_request_release` and `h2_upgrade_release`
- `tests/unit/core/` — one test that fills the slice

**Out of scope**

- `unproductive_frames`, `unproductive_refund`, `H2_RESET_BURST`
- The async engine's `connection_reap` implementation
- Growing the slice without a demonstrated overflow

## Git workflow

- Branch: `advisor/021-reap-queue`
- If you change code, one commit: `fix(core): a finished HTTP/2 stream stays on the reap queue`
- If Step 1 cannot show an overflow, do not commit a code change. Set this plan's status to `REJECTED` with the reason `reap capacity covers the burst`.
- Do not push.
- Do not mention an AI tool in the commit message. Do not add a Co-Authored-By or Generated-with trailer.

## Steps

### Step 1: Show the overflow, or stop

Read `h2_step`, `h2_pump_events`, `h2_settle`, and every `h2_remember` caller. Answer, in a short note in your report:

Can one pass call `h2_remember` for more new handles than `len(session.reap) - session.reap_count` after the opening `h2_settle` has kept every handle that returned `Invalid_State`?

The path to check: `h2_settle` leaves `Invalid_State` handles in the slice (lines 383–385). A later finish of every live request and every live upgrade calls `h2_remember` once each. Request slots plus upgrade slots is `2 * allowance`, which equals capacity only when the slice was empty. Any kept grace handle makes that finish burst overflow, and the full-slice `return` drops the new handle.

If that path is not reachable — for example `h2_settle` always clears `Invalid_State` before releases, or releases cannot run while grace handles are queued — STOP. Set the status to `REJECTED` as the git section says. Do not grow the queue "just in case".

If the path is reachable, continue.

**Verify**: your report names the functions in the burst and the line where a handle would be dropped. If you rejected the plan, `git status` shows no change under `src/`.

### Step 2: Keep the handle

Change `h2_remember` so a handle that is not already recorded is either stored or reaped before it returns. Do not return while the handle is untracked.

When the slice is full:

- If `session.engine_ready` is false, do not call `connection_reap`. Grow the slice with `session.allocator` (double, at least one extra slot) and store the handle.
- If `session.engine_ready` is true, first read `connection_reap` in the installed async. If calling it from `h2_remember` can re-enter `h2_remember` or `h2_pump_events` on the same session, do not call it. Grow the slice instead.
- If it cannot re-enter, you may reap the oldest stored handle once. If that returns nil, store the new handle in the freed slot. If it returns `Invalid_State` or any other error, grow and store. The old handle stays in the slice.

If the grow fails, `h2_remember` must not look like success. Return false. `h2_request_release` and `h2_upgrade_release` must not `free` the request or upgrade after a false return; fail the session the way an allocation failure already fails it during session setup (search `reap_error` near line 244). The event-loop callers (reset, not-processed, refused stream) must not ignore a false return either: mark `session.failed` the way `Terminal_Event` does.

Do not drop a handle to make room.

**Verify**: `rg "reap_count >= len\\(session.reap\\)" src/core/http2.odin` no longer shows a bare `return` that skips the handle. `rg "unproductive_refund :=" src/core/http2.odin` is unchanged. If you are unsure the refund line's spelling, `git diff -U0 -- src/core/http2.odin | rg unproductive` prints nothing.

### Step 3: Test the grow path

Add `tests/unit/core/http2_reap_queue_test.odin`, `package saba_core`.

Build an `HTTP2_Session` with `engine_ready = false`, a heap allocator, and `reap` filled to its length with distinct non-zero `Stream_Handle` values. Call `h2_remember` with one more handle.

Expect `reap_count == old count + 1`, the new handle stored, and every previous handle still stored.

A second call with the same handle does not grow again.

Do not call `connection_reap` in the test. The `engine_ready = false` path must not call it.

**Verify**: `task test -- unit/core integration/core` exits 0.

## Test plan

The two assertions in Step 3. No wire test that tries to force `Invalid_State`. The overflow proof is the reading in Step 1; the regression is the grow.

## Done criteria

- [ ] Either the plan is `REJECTED` because the burst cannot happen, with no source edit, or a full reap slice grows (or reaps) instead of dropping the handle
- [ ] `connection_reap` is not called from `h2_remember` if that call can re-enter `h2_remember`
- [ ] A failed grow does not free the request and does not report the handle as remembered
- [ ] `unproductive_frames` and `unproductive_refund` are unchanged
- [ ] The suites in the table exit 0 when code changed
- [ ] No files outside the in-scope list are modified
- [ ] `plans/README.md` status row updated

## STOP conditions

- You cannot show a burst that overflows `2 * allowance` after the opening settle. STOP. Do not edit.
- `connection_reap` from inside `h2_remember` re-enters `h2_remember` and you were about to call it anyway. STOP and grow instead, or STOP and report if you cannot grow without that call.
- The fix seems to require editing async, or setting `unproductive_frames` to 0.

## Maintenance notes

The spare factor of 2 is the grace budget, not a license to drop. A reviewer should check the `engine_ready = false` path does not touch the engine, and that `h2_request_release` cannot free a request whose handle was not stored. A later change to `h2_step`'s settle points has to keep the "no silent return" property.
