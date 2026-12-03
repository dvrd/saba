# Plan 007: HTTP/3 writes Content-Length from the body

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/core/http3.odin src/core/http2.odin tests/integration/core/http3_response_fields_test.odin`
> On a mismatch, STOP.

## Status

- **Priority**: P1
- **Effort**: S
- **Risk**: MED
- **Depends on**: none
- **Category**: bug
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:sonnet` — the HTTP/2 length rule is already in the file to copy
- **Fallback executor**: `codex`

## Why this matters

HTTP/2 drops a handler `content-length` and writes the real body or stream length. HTTP/1 rejects a length that is not the body. HTTP/3 copies the handler field unchanged and synthesizes a length only for `HEAD` when the handler omitted one. A short handler length is what the peer will trust. This plan makes HTTP/3 write the length the server is actually sending. It does not add gzip or Brotli; that is plan 012, which must land after this one.

## Current state

`src/core/http2.odin`:

```odin
h2_skip_response_header :: proc(name: string) -> bool {
    return name == "content-length" || http.response_header_forbidden_h2_h3(name)
}
```

Later, `h2_request_headers` writes `content-length` from `len(request.response.body)`, or from `streaming.producer.content_length` when that is `>= 0`.

`src/core/http3.odin` `http3_skip_response_header` returns only `http.response_header_forbidden_h2_h3(lower)`. The field loop copies a handler `content-length`. For `HEAD` only, when no content-length was copied, it appends one from `len(response.body)` or `response.stream.content_length`.

`tests/integration/core/http3_response_fields_test.odin` around line 49:

```odin
testing.expect(t, !http3_skip_response_header("content-length"))
```

That assertion becomes false when content-length is skipped. Update it. The test also checks that `connection`, `transfer-encoding`, and `:status` are skipped. Keep those.

Date on final responses stays. Do not skip `date`. Do not change the 500 wipe that sets the field count to 0. Tabs. No whole-file odinfmt.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| HTTP/3 fields | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- integration/core -- -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=saba_core.http3_connection_specific_and_unrepresentable_response_headers_stay_stream_local` | exit 0 |

The name filter is forwarded to Odin after `--`. If the runner does not filter and runs the whole `integration/core` suite, that is acceptable when it exits 0. If the compiler path is missing, STOP.

## Scope

**In scope**

- `src/core/http3.odin` response header construction in `http3_poll` and `http3_skip_response_header`
- `tests/integration/core/http3_response_fields_test.odin`

**Out of scope**

- `content_coding_prepare` (plan 012)
- HTTP/2 and HTTP/1
- Request-header `content-length` on the way in (`http3_create_request` sets `has_content_length = true` from `len(wire.body)`; leave that)

## Git workflow

- Branch: `advisor/007-http3-content-length`
- Commit: `fix(core): HTTP/3 sets Content-Length from the body it sends`
- Do not push

## Steps

### Step 1: Skip the handler length and write the real one

Make `http3_skip_response_header` also return true for `content-length`, matching `h2_skip_response_header`.

After the field loop, for any response that today may carry a body length (the existing `HEAD` condition, plus a non-HEAD response whose status allows a body), set `content-length` from `len(response.body)` when there is no stream, and from `response.stream.content_length` when there is a stream and that value is `>= 0`. Omit the field when the length is unknown (`< 0`), as HTTP/2 does. Keep the field count inside `HTTP3_RESPONSE_FIELDS` (63). If adding the length would exceed that cap, take the existing unrepresentable path (500, count 0) rather than dropping Date or overflowing.

Do not leave the handler's original content-length in the list.

**Verify**: the integration command above exits 0 after step 2.

### Step 2: Update the test

Change the content-length expectation to `http3_skip_response_header("content-length")` being true. Add a case on the existing fields server: a handler that sets `Content-Length: 1` and a body `plain` (or a longer body) results in a wire content-length equal to the body, not 1. Use the suite's existing client. If the suite has no response-header reader you can call, assert through the same helper the HEAD case would use. If you cannot observe the wire value without a new peer, assert the header slice `http3_poll` writes by calling the poll with a fake request if that is how other tests in the file work. Read the file before inventing a client.

**Verify**: the command exits 0.

## Test plan

Update `http3_response_fields_test.odin`. One case: handler length differs from `len(body)` and the outgoing field matches `len(body)`. One case: unknown stream length omits content-length. Pattern: the `/hop` handler already in that file.

## Done criteria

- [ ] Handler `content-length` is not copied
- [ ] A known body length is written by the server
- [ ] The fields test exits 0
- [ ] Date behavior is unchanged
- [ ] `plans/README.md` row updated

## STOP conditions

- The HTTP/3 engine rejects a response that omits content-length on a stream of unknown length. STOP and report the engine error. Do not put the handler's length back.
- The 63-field cap cannot hold Date plus content-length for a normal response that previously fit. STOP rather than dropping Date.

## Maintenance notes

Plan 012 will run content coding before this length is written, so the length must be computed from the body after coding, not from the handler's original slice. If 012 is not merged yet, this plan uses the body `http3_poll` is about to send.
