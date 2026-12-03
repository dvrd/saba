# Plan 016: A coded response still charges the plain body it replaced

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/core/server.odin src/core/http2.odin src/core/content_coding.odin src/core/request_heap.odin tests/integration/core/content_coding_test.odin`
> On a mismatch, STOP.

## Status

- **Priority**: P2
- **Effort**: M
- **Risk**: MED
- **Depends on**: none. Land it on its own. Plan 002 is a different allocator bug. If plan 012 later encodes on a worker, that path must call the helper this plan adds.
- **Category**: bug
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:sonnet` — one lease beside the lease that already covers a heap body the server keeps
- **Fallback executor**: `codex`

## Why this matters

`request_keeps_body` charges a response body that still lives on the request heap, so a slow reader cannot pile up uncounted copies. After gzip or Brotli, the bytes the server sends are a new arena buffer. `request_keeps_body` sees that buffer, returns at the arena check, and never charges the plain block. The plain block stays in `heap.live` until `request_heap_release`. Many such responses sit outside the operation budget. This plan leases the plain block until the request frees it. It does not free that block early.

## Current state

`content_coding_prepare` (`src/core/content_coding.odin`, about 857) compresses a buffered body with `request.allocator` and then assigns `response.body = encoded` (about 933–935). `request.allocator` is the request arena. The handler allocated the plain body with `context.allocator`, which is the request heap (`request_heap.odin`).

Callers, both before `resource_copy_response`:

- `src/core/server.odin` about 1023–1025, `queue_response`
- `src/core/http2.odin` about 1977–1978, `h2_queue_response`

`request_keeps_body` (`server.odin` about 1807):

```odin
request_keeps_body :: proc(task: ^Connection_Task, body: []u8) -> bool {
    if len(body) == 0 || arena_owns(&task.arena, body) {
        return true
    }
    // ...
    if !request_heap_owns(task, body) {
        return false
    }
    lease, refused := budget.reserve(task.resource_operation, {bytes = u64(len(body))})
    if refused != .None {
        return false
    }
    budget.release(&task.heap.body_lease)
    task.heap.body_lease = lease
    return true
}
```

The encoded slice is arena-owned, so this returns true and leaves `body_lease` untouched. The plain slice is still in `heap.live` (`request_heap_serve` records it and does not reserve a budget on alloc).

`Request_Heap` has one `body_lease`. `request_heap_release` releases it and then frees every live block. `finish_operation_resources` also releases `body_lease` when `task.heap` is still non-nil. `release_task_storage` calls `request_heap_release` before `finish_operation_resources`.

`content_coding_prepare` receives `^Request`, not `^Connection_Task`. `Request` has no back-pointer. Do not invent one. The two callers have the task.

HTTP/3 does not call `content_coding_prepare` today. Do not add that call. Plan 012 owns HTTP/3 coding.

Do not free the plain slice. The handler may still hold the pointer. `request_heap_release` already frees whatever remains in `heap.live` at the end of the request.

`budget.reserve` returns `(Lease, Scope_Error)`. Compare the error with `!= .None`. A `:=` inside an `if` shadows the outer name. Do not do that.

Tabs. No whole-file `odinfmt`. Compiler: `/Users/kakurega/dev/oss/Odin/odin`. If it is missing, STOP.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Coding and budget | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- integration/core -- -define:ODIN_TEST_THREADS=1` | exit 0 |

## Scope

**In scope**

- `src/core/request_heap.odin` — a second lease field, released next to `body_lease`
- `src/core/server.odin` — the helper, called from `queue_response` immediately after `content_coding_prepare`
- `src/core/http2.odin` — the same call immediately after `content_coding_prepare`
- `tests/integration/core/content_coding_test.odin` — or `tests/integration/core/resources_test.odin` if the budget fixture there is the smaller place to assert the lease

**Out of scope**

- Freeing or alias-tracking the plain body
- `content_coding_prepare`'s signature, unless both call sites cannot see the pre-encode slice (they can: copy `prepared.body` first)
- HTTP/3 (`src/core/http3.odin`)
- Changing `request_keeps_body`'s arena short-circuit
- Plan 002's allocator switch around `exchange_release_body`

## Git workflow

- Branch: `advisor/016-charge-plain-body`
- One commit: `fix(core): a coded response charges the plain body it replaced`
- Do not push.
- Do not mention an AI tool in the commit message. Do not add a Co-Authored-By or Generated-with trailer.

## Steps

### Step 1: Lease the replaced heap body

Add `plain_lease: budget.Lease` on `Request_Heap`, next to `body_lease`. Release it in `request_heap_release` and in `finish_operation_resources`, in the same places those procedures release `body_lease`. Releasing a zero lease is a no-op. Follow the existing `budget.release` call.

Add `charge_replaced_body(task: ^Connection_Task, plain, current: []u8) -> bool` in `server.odin`:

- If `raw_data(plain) == raw_data(current)`, or `len(plain) == 0`, or `!request_heap_owns(task, plain)`, return true. Coding did not replace a heap block.
- Otherwise `budget.reserve(task.resource_operation, {bytes = u64(len(plain))})`.
- On `.None`, release any previous `plain_lease` and store the new one. Return true.
- On any other error, return false. Do not `delete` `plain`. Do not clear `heap.live`.

In `queue_response` and `h2_queue_response`, remember `plain := prepared.body` before `content_coding_prepare`. After it returns, if `!charge_replaced_body(task, plain, prepared.body)`, fail the response the same way that function already fails when `request_keeps_body` returns false (`resource_reject` on HTTP/1, `h2_request_emergency` on HTTP/2). Do not send the coded response uncharged.

If `content_coding_prepare` fails and leaves `prepared.body` as `plain`, the helper returns true and `request_keeps_body` charges that body as it does today. Do not charge twice.

**Verify**: `rg "charge_replaced_body" src/core/server.odin src/core/http2.odin` shows the definition and both call sites. `rg "content_coding_prepare" src/core/http3.odin` is empty.

### Step 2: Test the lease

Add a test next to the coding tests in `tests/integration/core/content_coding_test.odin`, using the budget setup style of `tests/integration/core/resources_test.odin` (`budget.create_root`, a child operation scope, `request_heap_allocator`).

Cases:

- A heap buffer larger than `GZIP_MIN_BYTES` (1024) is replaced by a different slice. After `charge_replaced_body`, a further `budget.reserve` of the operation's whole remaining byte budget fails, and `request_heap_release` makes that reserve succeed again. That shows the plain length was held and then released.
- The same helper with `plain` and `current` the same slice reserves nothing.
- A slice the heap does not own reserves nothing.
- `reserve` failing (operation budget smaller than `len(plain)`) returns false, and the plain slice is still `request_heap_owns`.

Do not assert by freeing the plain pointer yourself before `request_heap_release`.

**Verify**: `task test -- integration/core` exits 0.

## Test plan

The four cases in Step 2. Pattern: `content_coding_test.odin` for the package and the gzip sizes, `resources_test.odin` for `budget.create_root` and `budget.reserve`.

## Done criteria

- [ ] A heap body replaced by coding holds `plain_lease` until `request_heap_release`
- [ ] An unchanged body does not take `plain_lease`
- [ ] Reserve failure does not free the plain slice and does not send the response
- [ ] HTTP/3 does not call `content_coding_prepare`
- [ ] `task test -- integration/core` exits 0
- [ ] No files outside the in-scope list are modified
- [ ] `plans/README.md` status row updated

## STOP conditions

- `request_keeps_body` already charges the plain block after coding (the encoded slice is not arena-owned, or the plain pointer is what `request_keeps_body` receives). Report that and do not add a second charge.
- Either caller no longer has the pre-encode slice.
- The fix seems to require freeing the plain body, or a back-pointer from `Request` to `Connection_Task`.
- `integration/core` fails only inside aws (`parse_error.kind`). This suite is `package saba_core` and must not import aws. A failure in your test is yours. An aws failure means the suite was pointed at the wrong package. STOP.

## Maintenance notes

Plan 012, if it encodes an HTTP/3 body off the listener, must call `charge_replaced_body` for a heap body it replaces. The arena clone of a previous page generation is unrelated. `body_lease` remains the lease of the body the server is sending when that body itself is on the heap.
