# Plan 001: An HTTP/1.1 absolute-form target and Host name one host

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/core/request.odin tests/unit/core/request_test.odin`
> If any in-scope file changed since this plan was written, compare the
> "Current state" excerpts against the live code before proceeding; on a
> mismatch, treat it as a STOP condition.

## Status

- **Priority**: P1
- **Effort**: S
- **Risk**: LOW
- **Depends on**: none
- **Category**: security
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:opus` — host matching is a trust boundary; a wrong compare accepts a split request
- **Fallback executor**: `codex`

## Why this matters

On HTTP/1.1 the locked codec accepts an absolute-form request-target, stores its authority, and still keeps a `Host` header that can name a different host. Saba's `parse_request` drops that authority, and handlers read `Host`. Routing then uses the target's path while application code and the development reload origin check use a different host. HTTP/2 already rejects that split. After this plan the handler sees one host, and a mismatch is a 400.

## Current state

- `src/core/request.odin` — builds the `Request` handlers see. `parse_request` copies the decoded head and does not read `head.authority`.
- `tests/unit/core/request_test.odin` — package `saba_core`, white-box. This is the test to extend.
- The codec lives in the locked async package, not in this repo. Do not edit it. Its `Request_Head.authority` comment says the absolute-form authority replaces `Host`. Its field loop still appends a `Host` header when authority is already set, and only fills `authority` from `Host` when `authority` is empty.

Excerpt, `src/core/request.odin:29-41`:

```odin
head, status := http1.request_head_decode_framed(raw, storage[:min(len(storage), REQUEST_HEADER_COUNT_LIMIT)])

return Request {
        method = head.method,
        path = head.path,
        query = head.query,
        version = head.version,
        headers = head.headers,
        content_length = head.content_length,
        has_content_length = head.has_content_length,
        chunked = head.chunked,
        _expect_continue = head.expect_continue,
    },
    status
```

`header_value` (`src/core/request.odin:91`) returns the first matching header. `reload_origin_allowed` in `src/development/development.odin` compares the WebSocket `Origin` to that host. Leave that function alone; fixing the request view fixes it.

Conventions: Odin, tabs, errors as the `HTTP_Status` this function already returns. Match `tests/unit/core/request_test.odin`. Do not mention an AI tool in the commit message.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Tests | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/core -- -define:ODIN_TEST_THREADS=1` | exit 0, a line `N of N suites passed`, no `failed:` |

If that `ODIN` binary is missing, STOP. Do not compile with upstream Odin.

## Scope

**In scope**

- `src/core/request.odin`
- `tests/unit/core/request_test.odin`

**Out of scope**

- Anything under the async checkout, `.krs/packages.json`, `src/development/development.odin`, HTTP/2 and HTTP/3 header builders.
- Do not odinfmt the file.

## Git workflow

- Branch from `6eaa651`: `advisor/001-absolute-form-host`
- One commit: `fix(core): an absolute-form target and Host name one host`
- Do not push or open a PR.

## Steps

### Step 1: Reject a mismatch and publish one Host

In `parse_request`, after a successful `request_head_decode_framed` (status is `.None` or whatever the decoder returns for success — read the call; do not treat a decoder failure as success):

1. If `head.authority` is non-empty, scan `head.headers` for `Host` (ASCII case-insensitive). If any value, trimmed of leading and trailing SP and HTAB, differs from `head.authority` by ASCII case-insensitive compare, return `{}, .Bad_Request`.
2. If `head.authority` is non-empty, build the header slice the `Request` keeps so that it contains exactly one `Host` whose value is `head.authority`. Drop every other `Host`. Reuse `storage` when it has room; if it does not, return `.Request_Header_Fields_Too_Large` rather than allocating.
3. If `head.authority` is empty, leave the headers as the decoder returned them.

Compare the way the rest of this file compares header names (`strings.equal_fold`). Do not strip userinfo yourself; the codec already parsed `authority`.

**Verify**: `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/core -- -define:ODIN_TEST_THREADS=1` → exit 0.

### Step 2: Tests

Add tests in `tests/unit/core/request_test.odin`, next to the existing `parse_request` calls:

- `GET http://a.example/path HTTP/1.1` with `Host: a.example` parses, `header_value` is `a.example`, and the header list contains one `Host`.
- The same target with `Host: b.example` returns `.Bad_Request`.
- `GET /path HTTP/1.1` with `Host: a.example` is unchanged (origin-form).
- Absolute-form with no `Host` header still yields `header_value(request, "Host") == head authority`.

**Verify**: the same `task test -- unit/core` command → exit 0, and the new test names appear in the Odin output.

## Test plan

Pattern: `tests/unit/core/request_test.odin`. Cases are listed in step 2.

## Done criteria

- [ ] `task test -- unit/core` as above exits 0
- [ ] `parse_request` no longer returns a header list that can contain a `Host` different from `head.authority` when authority is set
- [ ] `git status` shows only the in-scope files plus `plans/README.md`
- [ ] `plans/README.md` status row updated

## STOP conditions

- `Request_Head` has no `authority` field on the locked async.
- The decoder already returns `.Bad_Request` for a mismatched `Host` (the bug is gone). Report that and stop.
- The unit/core suite fails in a test this plan did not touch, twice, after you have only changed the new tests.
- The fix seems to require editing async.

## Maintenance notes

A future HTTP/1 header rewrite must keep a single `Host` equal to the absolute-form authority. Reviewers should check origin-form requests with no authority still pass the existing request tests.
