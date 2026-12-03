# Plan 012: Dynamic HTTP/3 bodies are compressed off the listener

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat e1f8ef8..HEAD -- src/core/http3.odin src/core/content_coding.odin src/core/server.odin src/offload/response.odin tests/integration/core/content_coding_test.odin tests/integration/core/http3_response_fields_test.odin`
> This branch is `advisor/012-http3-content-coding` at `e1f8ef8`. It already contains plan 007 (`c767142`) and plan 016 (`charge_replaced_body`, cherry-picked as `fa4f2ee` and `e1f8ef8`). An empty diff is the expected start. On any other mismatch, STOP.

## Status

- **Priority**: P2
- **Effort**: M
- **Risk**: MED
- **Depends on**: plans/007-http3-content-length.md, plans/016-charge-plain-body.md
- **Category**: perf
- **Planned at**: commit `e1f8ef8` (007 and 016 on `6eaa651`), 2026-12-02
- **Executor**: `claude:opus` — compression must not run on the one HTTP/3 listener; a wrong place stalls every connection
- **Fallback executor**: `codex`

## Why this matters

HTTP/1 and HTTP/2 call `content_coding_prepare` after the handler returns. `http3_poll` never does. The README says the server gzip- and Brotli-codes responses. A dynamic HTTP/3 body is sent as identity. `content_coding_prepare` can Brotli-compress up to 1 MiB at level 4 on the calling task. `http3_poll` runs on the one listener task. Calling it inline stalls every HTTP/3 connection.

## Current state

`src/core/server.odin` `queue_response` around 1025 calls `content_coding_prepare` for HTTP/1. `src/core/http2.odin` `h2_queue_response` around 1978 does the same.

`src/core/http3.odin` `http3_poll` calls the handler, stores the response, and later copies headers and `out.body = response.body`. There is no `content_coding` call in that file.

Plan 007 is already on this branch. `http3_skip_response_header` returns true for `content-length`. The header builder writes content-length from `len(response.body)`, or from `response.stream.content_length` when a stream is present (around line 687). Encode before that write, or the length is the plain size.

Plan 016 is already on this branch. `charge_replaced_body` in `src/core/server.odin` reserves `len(plain)` only when the pointer changed, the length is non-zero, and `request_heap_owns`. A failed reserve returns false and does not free the slice. `queue_response` and `h2_queue_response` call it after `content_coding_prepare` and refuse the response when it returns false. The HTTP/3 path must call it on the connection owner after the encoded body is installed and before content-length is written. Do not call `budget.reserve` from the offload worker. Do not send the encoded body if the charge returns false.

`src/offload/response.odin` submits with `async.offload_submit_scoped`. `poll_result` calls `state.build` on the connection owner only after `async.offload_poll` reports success. Put the CPU encode in the offload work. `build` copies the finished response onto the owner. HTTP/3 `c.pool` is not this pool.

`content_coding_prepare` (`src/core/content_coding.odin` around 857) returns immediately for `response.uncoded`, a nil allocator, or a body outside the size window. Prepared assets set `uncoded`. Leave them alone.

`poll_deferred` also runs on whoever calls it. Wrapping the compress in a deferred poll that `http3_poll` invokes still runs Brotli on the listener. That is not acceptable.

`src/offload/response.odin` submits work onto the async offload pool and completes a deferred response later. Read it. HTTP/3 already returns `.Pending` while a deferred response waits (`http3_poll` around 596).

Plan 007 makes HTTP/3 write content-length from the body it is about to send. Coding changes that body, so prepare must run before the length is written.

Do not change HTTP/1 or HTTP/2. Tabs. No whole-file odinfmt.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Named HTTP/3 coding test | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- integration/core -- -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=<the tests you added>` | exit 0, those tests successful |

If the compiler path is missing, STOP. `integration/core` includes the HTTP/3 field tests and the content-coding tests. It does not import the facade.

## Scope

**In scope**

- `src/core/http3.odin`
- `src/core/content_coding.odin` only if a small helper is required to run prepare off the caller
- `tests/integration/core` HTTP/3 coding coverage, new or extended

**Out of scope**

- Calling `content_coding_prepare` directly inside `http3_poll` or `poll_deferred` on the listener
- Prepared-asset levels (Brotli 11, gzip Best)
- HTTP/1 and HTTP/2

## Git workflow

- Branch: `advisor/012-http3-content-coding`
- Commit: `perf(core): HTTP/3 compresses a dynamic body off the listener`
- Do not push

## Steps

### Step 1: Find a worker that is not the listener

Read `src/offload/response.odin` and `start_deferred`. Identify a submit path whose CPU work runs on an offload worker and whose completion wakes the HTTP/3 listener to return `.Pending` until ready.

If that path exists, use it for a buffered body or eligible stream that `content_coding_prepare` would encode: the worker runs `content_coding_prepare`, the listener then builds headers from the prepared response (so content-length matches the encoded body). On the connection owner, after the body pointer has changed and before content-length is written, call `charge_replaced_body(task, plain, encoded)`. It is already defined. Do not write a second lease. If it returns false, fail the response without sending the encoded bytes.

If no such path exists, STOP. Do not compress on the listener. Do not add a thread pool.

**Verify**: `rg "content_coding_prepare" src/core/http3.odin` is empty, or the only reference is a comment that the worker calls it. The function itself is not called from `http3_poll`. `rg "charge_replaced_body" src/core` shows the HTTP/3 owner calling the existing procedure.

### Step 2: Test

Add an integration test beside the HTTP/3 field tests: a handler returns a body larger than `GZIP_MIN_BYTES` (1024) and smaller than 1 MiB, the request sends `Accept-Encoding: gzip`, the response carries `content-encoding: gzip` and a length equal to the encoded body, and a second request with no `Accept-Encoding` stays identity. `uncoded` responses stay identity. Use the suite's existing HTTP/3 client pattern (`H3_Test_Client` values are heap-allocated; two of them on the stack exceed the 256 KiB warning).

**Verify**: the named-test command exits 0. The rest of `integration/core` is not this plan's bar.

## Test plan

One gzip case, one identity case, one `uncoded` case. Pattern: `tests/integration/core/http3_response_fields_test.odin` for the server fixture and `tests/integration/core/content_coding_test.odin` for what gzip looks like.

## Done criteria

- [ ] An eligible HTTP/3 body is encoded when `Accept-Encoding` asks for it
- [ ] `content_coding_prepare` is not invoked on the HTTP/3 listener task
- [ ] Content-Length matches the bytes sent
- [ ] The new HTTP/3 coding tests, run by `ODIN_TEST_NAMES`, exit 0. The whole `integration/core` suite is not required.
- [ ] `plans/README.md` row updated

## STOP conditions

- Plan 007 is not applied, so a handler content-length would still be copied over the encoded length. This branch starts at `e1f8ef8`, which has 007. If `http3_skip_response_header` does not skip `content-length`, STOP.
- `charge_replaced_body` is missing from `src/core/server.odin`. It is on this branch. If it is missing, STOP. Do not reimplement the lease.
- The only way to compress is inside `http3_poll`. STOP.
- The offload pool is the HTTP/3 `c.pool` mutex. It is not. `src/offload` is the pool. If you cannot tell them apart, STOP.
- The full `integration/core` suite fails in `accepted_connections_are_close_on_exec` or in an HTTP/3 test whose message is `Certificate authenticate`. Those failures are already on this base. Do not edit them. Your named test is the bar.

## Maintenance notes

A later change that moves the HTTP/3 handler onto a worker can call `content_coding_prepare` directly, the way HTTP/2 does. Until then the offload hop stays. Reviewers should check `uncoded` assets are not compressed again.
