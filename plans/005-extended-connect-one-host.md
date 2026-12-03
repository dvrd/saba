# Plan 005: HTTP/2 extended CONNECT keeps a single Host

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/core/http2.odin src/websocket/websocket.odin tests/unit/websocket/extended_connect_test.odin`
> On a mismatch with the excerpts, STOP.

## Status

- **Priority**: P1
- **Effort**: S
- **Risk**: LOW
- **Depends on**: none
- **Category**: bug
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:sonnet` — copy the existing has-host check into the upgrade builder
- **Fallback executor**: `codex`

## Why this matters

A normal HTTP/2 request adds `Host` only when the fields did not already contain one. Extended CONNECT copies every regular field and then always appends another `Host` from `:authority`. `request_fields` rejects a second `Host` with 400, so a client that sent both never completes the WebSocket handshake.

## Current state

`src/core/http2.odin` `h2_upgrade_open`, the field loop around 1316, copies every non-pseudo field, then:

```odin
headers[count] = {"host", authority}
count += 1
```

There is no `has_host` check and no `REQUEST_HEADER_COUNT_LIMIT` check on that path.

The ordinary decode around 2466 counts fields, sets `has_host` when a field is `host`, and adds one to the count only when `!has_host && authority != ""`. It rejects the request when `regular > REQUEST_HEADER_COUNT_LIMIT` (`REQUEST_HEADER_COUNT_LIMIT` is 128, defined in `src/core/request.odin`).

`src/websocket/websocket.odin` `request_fields` around 877:

```odin
if strings.equal_fold(header.name, "Host") {
    if host_seen || !codec.upgrade_host_valid(value) {
        return {}, {kind = .Invalid_Request, status = .Bad_Request}
    }
    host_seen = true
}
```

Do not change `request_fields`. Do not change the ordinary decode. Tabs. No whole-file odinfmt.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| WebSocket unit | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/websocket -- -define:ODIN_TEST_THREADS=1` | exit 0, `N of N suites passed` |
| HTTP/2 | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- integration/core -- -define:ODIN_TEST_THREADS=1` | exit 0 |

If the compiler path is missing, STOP.

## Scope

**In scope**

- `src/core/http2.odin` `h2_upgrade_open` only
- `tests/unit/websocket/extended_connect_test.odin` or `tests/integration/core` if a test already builds an extended CONNECT request. Prefer extending `tests/unit/websocket/extended_connect_test.odin` if it can see `h2_upgrade_open`. If that test is package `saba_websocket` and cannot call `h2_upgrade_open`, add the test in `tests/integration/core` or `tests/unit/core` (package `saba_core`).

**Out of scope**

- HTTP/3 request building (it already drops `Host` when `:authority` is set)
- `request_fields`
- WebSocket version acceptance (13, 8, and 7 stay)

## Git workflow

- Branch: `advisor/005-extended-connect-one-host`
- Commit: `fix(core): extended CONNECT keeps the Host the client sent`
- Do not push

## Steps

### Step 1: Match the ordinary Host rule

In `h2_upgrade_open`, while copying fields, remember whether a `host` field was copied (`strings.equal_fold`). After the loop, append `{"host", authority}` only when no host was copied and `authority != ""`. If the resulting count is greater than `REQUEST_HEADER_COUNT_LIMIT`, fail the upgrade the same way this function already fails an allocation (`h2_upgrade_release` and `return false`). Do not append past the slice you allocated (`len(summary.fields) + 1` is the current size; a host that was already present means you must not need the extra slot).

**Verify**: `task test -- integration/core` exits 0.

### Step 2: Test

Add a test where the extended-CONNECT field list already contains `host` equal to the authority. The `Request` passed to the handler (or to `request_fields`) has one `Host`. A second case with no `host` field still gets one `Host` from the authority.

**Verify**: `task test -- unit/websocket` and, if the new test lives in core, `task test -- unit/core` or `integration/core`, exit 0.

## Test plan

Two cases: host already present; host absent. Pattern: `tests/unit/websocket/extended_connect_test.odin`.

## Done criteria

- [ ] `h2_upgrade_open` appends `Host` only when the client did not send one
- [ ] Count above `REQUEST_HEADER_COUNT_LIMIT` fails the upgrade
- [ ] The targeted suites exit 0
- [ ] `plans/README.md` row updated

## STOP conditions

- The upgrade path's `summary.fields` never contains `host` because the engine strips it. In that case the append is the only host. Confirm by reading the engine type or a test. If hosts are stripped before this function, STOP and report; do not add a second check that cannot fire.
- The excerpts moved.

## Maintenance notes

The two HTTP/2 request builders must keep one Host rule. A change to `h2_request_decode`'s host logic belongs in `h2_upgrade_open` in the same commit.
