# Plan 002: Stream chunk release runs under the request allocator

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/core/response.odin src/core/http2.odin src/core/http3.odin src/core/content_coding.odin tests/unit/core/stream_test.odin tests/integration/core/content_coding_test.odin`
> On a mismatch with the excerpts, STOP.

## Status

- **Priority**: P1
- **Effort**: S
- **Risk**: MED
- **Depends on**: none
- **Category**: bug
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:opus` — the allocator around a free is a double-free if it is wrong
- **Fallback executor**: `codex`

## Why this matters

Handlers and the callbacks of a response are documented to run with the request heap as `context.allocator`. `produce_stream` sets that allocator around `producer.next`. `drop_response_stream` sets it around `producer.drop`. The release of a submitted chunk does not. The chunk test allocates 8 bytes on the request heap inside `next`, then `delete`s them from the release callback. That `delete` hits whatever allocator is current, the tracking allocator reports a bad free, and the suite still passes. On a worker the current allocator is the process heap, so the block is freed once by `delete` and again by `request_heap_release`.

## Current state

`src/core/response.odin` `produce_stream` (around 603):

```odin
{
    context.allocator = request_default_allocator(task)
    step = state.producer.next(state.producer.data, &io)
}
```

`drop_response_stream` (around 330):

```odin
if producer.drop != nil {
    context.allocator = request_default_allocator(task)
    producer.drop(producer.data)
}
```

`stream_write_complete` (around 684) calls `async.exchange_release_body(&state.exchange)` with no allocator switch.

The same call releases the producer chunk at:

- `src/core/http2.odin` around 2302, on `task.streaming.exchange`, after a full chunk is copied into the send path
- `src/core/http3.odin` `http3_stream_next` around 869, on `stream.exchange`

`src/core/content_coding.odin` around 683 calls `async.exchange_release_body(&state.side)`. That exchange may be the encoder's buffer, not the application's chunk. Read the callback before changing it.

`tests/unit/core/stream_test.odin` `stream_test_next` (around 55) does `make([]u8, 8, context.allocator)` and the release proc calls `delete(storage)`. The test never calls `request_heap_release`.

`request_default_allocator` is the helper both switched sites already use. Match them. Odin tabs. Do not odinfmt the whole file.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Unit | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/core -- -define:ODIN_TEST_THREADS=1` | exit 0, `N of N suites passed` |
| Coding | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- integration/core -- -define:ODIN_TEST_THREADS=1` | exit 0, `N of N suites passed` |

If `/Users/kakurega/dev/oss/Odin/odin` is missing, STOP.

`task test` copies the tree and installs the lock. It does not modify the working tree. A `[WARN] bad free` line is a failure of this plan even if the process exits 0.

## Scope

**In scope**

- `src/core/response.odin`
- `src/core/http2.odin` only at the `exchange_release_body` on `task.streaming.exchange`
- `src/core/http3.odin` only at the `exchange_release_body` on `stream.exchange`
- `src/core/content_coding.odin` only if step 2 shows the callback is application code
- `tests/unit/core/stream_test.odin`
- `tests/integration/core/content_coding_test.odin` only if it `delete`s a request-heap chunk from a release callback

**Out of scope**

- `tests/run.odin` (do not turn on `ODIN_TEST_FAIL_ON_BAD_MEMORY` globally)
- `src/core/request_heap.odin`
- `.krs/packages.json`

## Git workflow

- Branch: `advisor/002-stream-release-allocator`
- Commit: `fix(core): a stream chunk is released with the request allocator`
- Do not push.

## Steps

### Step 1: Set the allocator before each producer-chunk release

Immediately before `async.exchange_release_body` on the producer exchange in `stream_write_complete`, the HTTP/2 send path, and `http3_stream_next`, set:

```odin
context.allocator = request_default_allocator(task)
```

Use the `Connection_Task` those functions already hold (`http3_stream_next` has `task := &state.connection` nearby; use that task). Restore nothing; the surrounding code does not rely on the previous allocator after the release. Do not set it around a call that only frees encoder-owned memory.

**Verify**: `task test -- unit/core` as above. The stream test may still warn until step 3. A compile error is a failure.

### Step 2: Coding exchange

Read the release callback stored on `state.side` in `src/core/content_coding.odin`. If it is the application's chunk release (it calls user code or `delete`s through `context.allocator`), set `context.allocator` the same way, using the task that owns the stream. If the callback frees with an allocator it captured itself, leave the call unchanged and say so in the commit body.

**Verify**: `task test -- integration/core` exits 0.

### Step 3: Make the stream test assert the heap

In `stream_test_driver` (the test that calls `stream_write_complete` and expects `releases == 1`):

- After the last `drop_response_stream`, call `request_heap_release(&task)` if a heap was created.
- `testing.expect_value(t, request_heap_bytes(&task), 0)` after that release. Call the bytes check before release as well if the chunk should still be tracked until release: before `stream_write_complete` that runs the release, `request_heap_bytes` is 8; after the release callback, it is 0 because `delete` went through the request heap.

If `delete` inside the request heap removes the block from `heap.live`, bytes drop at release time, not at `request_heap_release`. Assert the live bytes are 0 after the release callback and that `request_heap_release` is safe to call.

**Verify**: `task test -- unit/core` exits 0 and the output contains no `bad free`.

## Test plan

Extend `tests/unit/core/stream_test.odin`. Do not add a new file. The regression is: a chunk allocated in `next` with `context.allocator` is freed in the release callback with `delete`, and the request heap's byte count is 0 afterward.

## Done criteria

- [ ] `task test -- unit/core` exits 0 with no `bad free`
- [ ] `task test -- integration/core` exits 0
- [ ] `stream_write_complete`, the HTTP/2 streaming release, and `http3_stream_next` set `context.allocator` before releasing the producer exchange
- [ ] `tests/run.odin` is unchanged
- [ ] `plans/README.md` row updated

## STOP conditions

- `request_default_allocator` does not exist or does not return the request heap when `handler_allocator` is nil.
- Setting the allocator makes `integration/core` fail in a coding test because the encoder frees with the wrong heap. Revert the coding-site change only, report, and leave the three producer sites fixed.
- The excerpts do not match.

## Maintenance notes

Any new `exchange_release_body` on a producer chunk must set the request allocator first. Do not enable `ODIN_TEST_FAIL_ON_BAD_MEMORY` in the runner until a full `task test` of the compiling suites is clean; that flag is a follow-up, not this plan.
