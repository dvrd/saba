# Plan 019: HTTP/2 and HTTP/3 drop a bad trailer section the same way

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/core/response.odin src/core/http2.odin src/core/http3.odin src/core/server.odin tests/integration/core/http3_semantics_test.odin tests/integration/core/http2_wire_test.odin`
> On a mismatch, STOP.

## Status

- **Priority**: P3
- **Effort**: S
- **Risk**: MED
- **Depends on**: none
- **Category**: bug
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:sonnet` — one rule copied onto the HTTP/3 loop that already skips forbidden fields
- **Fallback executor**: `codex`

## Why this matters

The comment on `trailer_field_forbidden` says HTTP/2 and HTTP/3 drop a forbidden trailer and send the rest. Both do that. They do not agree after that. HTTP/2 drops the whole trailer section when one name or value is illegal, or when the section does not fit the field cap. HTTP/3 skips the illegal field and sends the others, and it has no trailer cap. A handler that emits one bad trailer gets a different section on each protocol. This plan makes both protocols use HTTP/2's rule, including the same cap.

## Current state

`src/core/response.odin` lines 16–21:

```odin
// A response trailer field a handler may not send. The shared lists cover the
// fields RFC 9110 section 6.5.1 keeps out of trailers and the connection-specific
// fields HTTP/2 and HTTP/3 never send, including a pseudo-header. Both protocols
// drop these and send the rest, so a handler sees the same result on either.
trailer_field_forbidden :: proc(lower: string) -> bool {
```

`src/core/http2.odin`:

- `H2_FIELD_CAP :: REQUEST_HEADER_COUNT_LIMIT + 8` (line 66). `REQUEST_HEADER_COUNT_LIMIT` is 128, so the cap is 136.
- `h2_append_response_fields` (about 1537) skips `trailer_field_forbidden` when `trailers` is true, and returns false when the name or value is illegal or when `count == len(fields)`.
- `h2_request_headers` (about 2114–2118), when that returns false for trailers, sets `request.response.trailers = nil` and returns `Limit_Exceeded`. The caller ends the stream with DATA and does not send the fields already copied. A prefix is not sent.

`src/core/http3.odin` about 754–771 walks `response.trailers`, skips a forbidden or illegal field with `continue`, and appends the rest. There is no count cap. `HTTP3_RESPONSE_FIELDS` (63) is the response header cap, not a trailer cap. Do not reuse it for trailers.

`src/core/server.odin` about 1040 refuses trailers on HTTP/1 outright (`queue_handler_fault`, "trailers are not supported on HTTP/1 responses"). That refusal stays.

The rule to implement, on both protocols:

- Forbidden field: skip that field, keep the rest.
- Illegal name or value: drop the entire trailer section. Send no trailers.
- More than `H2_FIELD_CAP` trailers that would otherwise be sent: drop the entire trailer section. Do not send the first 136.
- HTTP/1: unchanged.

Tabs. No whole-file `odinfmt`. Compiler: `/Users/kakurega/dev/oss/Odin/odin`. If it is missing, STOP.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Both protocols | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- integration/core -- -define:ODIN_TEST_THREADS=1` | exit 0 |

## Scope

**In scope**

- `src/core/http3.odin` — the trailer loop in `http3_poll`
- `src/core/http2.odin` — only if the cap is not already `H2_FIELD_CAP` for trailers (it is; do not restructure the HPACK writer unless a shared helper is the way you keep one rule)
- `src/core/response.odin` — one sentence on the comment so it mentions the illegal-field and cap rule
- `tests/integration/core/http3_semantics_test.odin` and, if HTTP/2 has no case for a bad trailer, `tests/integration/core/http2_wire_test.odin`

**Out of scope**

- HTTP/1 trailer refusal (`server.odin` about 1040)
- Request trailers
- `HTTP3_RESPONSE_FIELDS`
- The forbidden-field lists in async

## Git workflow

- Branch: `advisor/019-trailer-rule`
- One commit: `fix(core): HTTP/2 and HTTP/3 drop a bad trailer section`
- Do not push.
- Do not mention an AI tool in the commit message. Do not add a Co-Authored-By or Generated-with trailer.

## Steps

### Step 1: Make HTTP/3 drop the section

In the HTTP/3 trailer loop, keep the `continue` for `trailer_field_forbidden` only.

If `!http.header_name_valid(name) || !http.header_value_valid(value)`, set the trailer output to an empty slice and stop the loop.

Count fields you would keep. The cap is `H2_FIELD_CAP` from `http2.odin` (136). `http3.odin` is the same package, so the constant is in scope. If the next kept field would make the count exceed `H2_FIELD_CAP`, set the output to an empty slice and stop. Do not send a prefix.

A section of only forbidden fields stays empty, as it does today, without taking the "drop everything" path. A section of one good field and one forbidden field still sends the good field.

Update the comment on `trailer_field_forbidden` so it still says forbidden fields are skipped, and add that an illegal name or value, or a section over `H2_FIELD_CAP`, drops the whole trailer section on HTTP/2 and HTTP/3. Do not claim HTTP/1 sends trailers.

**Verify**: `rg "continue" src/core/http3.odin` still shows the forbidden-field skip. An illegal field does not `continue`.

### Step 2: Test both protocols

Extend `http3_response_trailers_are_lowercased_and_head_keeps_the_length` in `tests/integration/core/http3_semantics_test.odin`, or add a sibling test in that file, following its server fixture.

Cases for HTTP/3:

- One valid trailer and one forbidden trailer (`transfer-encoding` or `connection`): the valid trailer is present, the forbidden one is not.
- One valid trailer and one illegal value (a newline in the value): the response has no trailers.
- `H2_FIELD_CAP + 1` valid trailers: the response has no trailers.

Add the same illegal-value case to HTTP/2 if `h2_response_trailers_follow_the_body` does not already cover it. HTTP/2's existing "clear the slice and return Limit_Exceeded" path is the behavior. Do not weaken it into "send the valid prefix".

**Verify**: `task test -- integration/core` exits 0.

## Test plan

Three HTTP/3 cases and one HTTP/2 illegal-value case if it is missing. Pattern: `tests/integration/core/http3_semantics_test.odin` and `tests/integration/core/http2_wire_test.odin`.

## Done criteria

- [ ] Forbidden trailers are still skipped on both protocols, and the other trailers are still sent
- [ ] An illegal name or value drops the whole section on HTTP/2 and HTTP/3
- [ ] More than `H2_FIELD_CAP` kept trailers drops the whole section on HTTP/3, as HTTP/2 already does
- [ ] HTTP/1 still refuses trailers
- [ ] `task test -- integration/core` exits 0
- [ ] No files outside the in-scope list are modified
- [ ] `plans/README.md` status row updated

## STOP conditions

- HTTP/2 currently sends the valid prefix of a bad trailer section. The excerpt is then wrong. STOP and report. Do not invent a third rule.
- Applying the cap requires raising `HTTP3_RESPONSE_FIELDS` or changing response headers.
- The HTTP/1 path would have to start accepting trailers for the tests to compile.

## Maintenance notes

`H2_FIELD_CAP` is the trailer cap for both protocols after this plan. If the HPACK scratch shrinks, HTTP/3 must use the same number. A reviewer should check that a mixed section (good, forbidden, good) still sends both good fields, and that a mixed section (good, illegal) sends none.
