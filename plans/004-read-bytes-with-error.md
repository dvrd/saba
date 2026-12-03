# Plan 004: A read that returns bytes and an error keeps the bytes

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/core/connection.odin src/core/server.odin src/core/http2.odin src/websocket/websocket.odin tests/unit/core/https80_transport_test.odin tests/integration/core/http1_hardening_test.odin`
> On a mismatch with the excerpts, STOP.

## Status

- **Priority**: P1
- **Effort**: M
- **Risk**: MED
- **Depends on**: none
- **Category**: bug
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:opus` — byte-then-error ordering; dropping either one breaks keep-alive or accepts a truncated request
- **Fallback executor**: `codex`

## Why this matters

`transport_read` can return a positive count and a non-nil error together. That happens when a finished TLS read delivers its last plaintext and the completion error (EOF, peer close, timeout). HTTP/2 applies the count, then handles the error. HTTP/1 header, body, chunked-body, and idle reads, and the WebSocket read, return on the error and ignore the count. A last record that finishes a request is closed or answered 400. A last WebSocket frame is reported as a transport failure.

## Current state

`src/core/connection.odin` `transport_read`, the TLS `read_done` path around 1272, copies `count` bytes out and, once the plaintext buffer is consumed, returns `count, tls_translate(state.read.result.err)`. Both can be non-zero.

`src/core/http2.odin` `h2_read` around 647 is the pattern to copy:

```odin
n, error := transport_read(task, session.ingress[session.ingress_len:], session.read_deadline)

if n > 0 && !session.failed {
    session.ingress_len += n
    session.idle_deadline = time.tick_add(time.tick_now(), task.runtime.timeouts.idle)
}

if error == .Pending {
    return n > 0, true
}
```

HTTP/1 in `src/core/server.odin` `handle_http`:

- `.Idle` around 187: `if err != nil || n == 0 { return .Done }` before `keep_alive_begin_request(task, n)`.
- `.Headers` around 246: on timeout, queues 408 and `continue`s without adding `n`. On any other error, returns `.Done` without adding `n`. `task.header_used += n` is only reached when `err == nil`.
- `.Body` around 317: on timeout, queues 408 without `task.body_used += n`. On EOF or peer close, queues 400 without adding `n`.
- `.Chunked_Body` around 364: on error, does not append `n` to the chunk decoder.

`src/websocket/websocket.odin` around 401:

```odin
n, error := core.upgrade_read(io._transport, destination, deadline)
if error == .Pending {
    return .Waiting
}
if error != nil || n == 0 {
```

`upgrade_read` must be checked. If it can also return `n > 0` with an error, commit `n` before the failure branch. If it cannot, say so in the commit and still fix HTTP/1.

Do not change `transport_read`'s return shape. Do not change HTTP/2. Tabs. No odinfmt of the whole file.

An incomplete message that then hits EOF must still fail. A body that becomes complete because of `n` must dispatch, including when the error is EOF.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Core | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/core integration/core -- -define:ODIN_TEST_THREADS=1` | exit 0, `N of N suites passed` |

If the compiler path is missing, STOP. `integration/core` is one suite name under `tests/integration/core`. Pass both selectors.

## Scope

**In scope**

- `src/core/server.odin` the four read sites in `handle_http` listed above
- `src/websocket/websocket.odin` the `upgrade_read` site, only if that call can return bytes with an error
- A new or extended test under `tests/unit/core/` or `tests/integration/core/`

**Out of scope**

- `src/core/connection.odin` (`transport_read` stays)
- `src/core/http2.odin`
- Timeouts that fire with `n == 0` (keep today's 408)

## Git workflow

- Branch: `advisor/004-read-bytes-with-error`
- Commit: `fix(core): a read that finishes with an error keeps the bytes it returned`
- Do not push

## Steps

### Step 1: Commit n, then handle the error

For each HTTP/1 site, structure the read as HTTP/2 does:

1. Call `transport_read`.
2. If `n > 0`, apply those bytes with the same updates the success path uses today (`header_used`, `body_used`, `transfer_progress`, chunk decoder input, idle `keep_alive_begin_request`).
3. If the bytes complete the header or the body, take the existing completion path (`prepare_request`, dispatch) even when `err` is EOF or peer close.
4. If `err == .Pending`, return `.Waiting` after the bytes are applied.
5. If `err` is a timeout or EOF and the message is still incomplete, keep today's 408 or 400.
6. If `err != nil` and the message is incomplete and the error is not timeout or EOF, return `.Done` as today.

For chunked body, feed `n` into the decoder before deciding the error. If that completes the body, dispatch.

For idle: if `n > 0`, call `keep_alive_begin_request(task, n)` before treating EOF as connection end. If that begins a request, continue the state machine. If `n == 0` or the error is a timeout with no bytes, keep closing quietly.

**Verify**: `task test -- unit/core integration/core` exits 0.

### Step 2: WebSocket

Read `upgrade_read`. If its implementation can return `n > 0` and a non-nil error, append those `n` bytes to the frame buffer before the `error != nil || n == 0` branch, then decode. If the frame is now complete, process it. If `upgrade_read` never returns both, do not change the WebSocket file.

**Verify**: `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/websocket integration/core -- -define:ODIN_TEST_THREADS=1` exits 0.

### Step 3: Regression test

Add one test that drives `transport_read`'s TLS completion shape, or the HTTP/1 header phase, with a count and an EOF together, and expects the completed request to dispatch rather than 400. Prefer extending an existing HTTPS or HTTP/1 test in `tests/unit/core` or `tests/integration/core` over a new harness. If you cannot build that fixture without a new public test hook, add a package-level test in `tests/unit/core` that calls the same phase function the server uses. If that function is not callable without a live socket, STOP and report the gap rather than weakening the production code to make the test possible.

**Verify**: the new test name is in the passing `unit/core` or `integration/core` output.

## Test plan

One regression: bytes that complete a header (or a fixed-length body) plus EOF are dispatched. One preserved case: EOF with `n == 0` on an incomplete body is still 400. Pattern: nearby tests in the file you extend.

## Done criteria

- [ ] The four HTTP/1 sites apply `n` before branching on `err`
- [ ] Incomplete EOF is still a failure
- [ ] `task test -- unit/core integration/core` exits 0
- [ ] WebSocket suite exits 0 if that file changed
- [ ] `plans/README.md` row updated

## STOP conditions

- `transport_read` no longer returns a positive count with an error (the bug is gone).
- Applying `n` on `.Pending` double-counts because the bytes were already buffered. Stop and report the site.
- A test requires editing async.

## Maintenance notes

Any new `transport_read` caller must commit `n` before handling `err`. Reviewers should watch the idle path: a timeout with `n == 0` must still close without starting a request.
