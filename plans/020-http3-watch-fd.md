# Plan 020: Confirm the HTTP/3 watch fd is closed on a failed adopt

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/core/http3.odin`
> On a mismatch, STOP.

## Status

- **Priority**: P3
- **Effort**: S
- **Risk**: LOW
- **Depends on**: none
- **Category**: bug
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:sonnet` — read `adopt_udp` before touching a descriptor; a second close is worse than the leak this plan was opened for
- **Fallback executor**: `codex`

## Why this matters

`http3_watch` duplicates the listener socket and hands the duplicate to `async.adopt_udp`. On failure it returns false and does not call `posix.close` itself. If adopt left the duplicate open, one descriptor leaks per failed watch, and the caller (`http3_wait`) sets `_polled` and does not try again. Closing a descriptor that adopt already closed is a double close. This plan closes the duplicate only on an error path that did not close it.

## Current state

`src/core/http3.odin` `http3_watch`, about lines 418–435:

```odin
http3_watch :: proc(state: ^Http3) -> bool {
    socket, bound := http3.listener_socket(&state.live)
    if !bound {
        return false
    }
    duplicate := posix.fcntl(posix.FD(socket), .DUPFD_CLOEXEC, i32(0))
    if duplicate < 0 {
        return false
    }
    watch, error := async.adopt_udp(&state.runtime.executor, &state.task, net.UDP_Socket(duplicate))
    if error != nil {
        return false
    }
    state._watch = watch
    return true
}
```

`http3_wait` (about 363–365) sets `_watched` from the result and `_polled = !state._watched`. A failed watch is not retried.

At async v0.12.0, pinned in `.krs/packages.json`, `adopt_udp` is in `shared/async/runtime/socket.odin`. Every error return found there closes the socket first:

- `adopt_udp`: `r == nil` closes; `!udp_supported()` closes; otherwise it calls `adopt_socket`.
- `adopt_socket`: not initialized, reactor disabled, `set_blocking` failure, admission failure, and `reactor_kernel_attach` failure each call `net.close(socket)` before returning the error. Success stores the socket in the reactor slot and does not leave it for the caller to close.

That was read from the frozen tree at plan time. The executor must read the copy this checkout actually compiles, after `krs install --frozen` or via `WEBTOOLS_SHARED`. Do not trust this excerpt if the installed file differs.

`src/core/signals.odin` uses `posix.close` on descriptors this package still owns. Match that only for a descriptor adopt did not take.

Do not edit `.krs/packages.json`. Do not patch async.

Compiler: `/Users/kakurega/dev/oss/Odin/odin`. If it is missing, STOP.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Read adopt | `rg -n "net.close" shared/async/runtime/socket.odin` in the installed collection | a close on every error return of `adopt_udp` and `adopt_socket`, or a gap you can name |
| Core suite, only if you edit http3.odin | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- integration/core -- -define:ODIN_TEST_THREADS=1` | exit 0 |

The installed collection is the one `task test` uses, or `$WEBTOOLS_SHARED`. `shared/async` is not inside this repository.

## Scope

**In scope**

- `src/core/http3.odin` `http3_watch`, and only if Step 1 finds an error return that does not close the duplicate

**Out of scope**

- `shared/async` and `.krs/packages.json`
- Closing the listener's own socket
- Retrying a failed watch
- A test that fails adopt by racing the reactor

## Git workflow

- Branch: `advisor/020-http3-watch-fd`
- If you change code, one commit: `fix(core): a failed HTTP/3 watch closes the socket it duplicated`
- If you change nothing, do not commit. Set this plan's status to `REJECTED` with the reason `adopt_udp already closes the fd on every error`.
- Do not push.
- Do not mention an AI tool in the commit message. Do not add a Co-Authored-By or Generated-with trailer.

## Steps

### Step 1: Read the installed adopt_udp

Open `adopt_udp` and `adopt_socket` in the installed `shared/async/runtime/socket.odin`. List every `return` that reports an error. Next to each, note whether `net.close` (or an equivalent close) ran on that socket.

If every error return closes the socket, do not edit `http3.odin`. A `posix.close` after `adopt_udp` returns an error would close a descriptor the process may already have reused. Mark the plan `REJECTED` as the git section says. That is a successful execution of this plan.

If one error return does not close, edit only `http3_watch`: on that error, `posix.close(posix.FD(duplicate))` before `return false`. Do not close after a successful adopt. Do not close when `duplicate < 0`. Do not close on an error whose path you just saw call `net.close`.

**Verify**: if you edited, `rg "posix.close" src/core/http3.odin` shows the new close only on the path you named, and `task test -- integration/core` exits 0. If you did not edit, `git status` shows no change under `src/`.

## Test plan

No new test if adopt already closes. Do not add a flaky adopt-failure test. If you added a close, the integration suite is the regression net; it does not have to force `adopt_udp` to fail.

## Done criteria

- [ ] You read the installed `adopt_udp` and `adopt_socket`, not only this plan
- [ ] Either `src/core/http3.odin` is unchanged and the status is `REJECTED` with the reason above, or the one non-closing error path now closes the duplicate and `integration/core` exits 0
- [ ] No successful adopt is followed by `posix.close` of that fd
- [ ] async and the lock are unmodified
- [ ] `plans/README.md` status row updated

## STOP conditions

- You cannot find `adopt_udp` in the installed collection. Do not guess from this plan's excerpt. STOP.
- An error path closes through a wrapper whose body you cannot see. STOP rather than adding a second close.
- The fix seems to require editing async.

## Maintenance notes

`http3_wait` treats a failed watch as permanent (`_polled`). A reviewer should confirm a failed adopt does not both leak and get retried, and does not get closed twice. If a later async stops closing on error, the close belongs in `http3_watch` and only on that new path.
