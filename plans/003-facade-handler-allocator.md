# Plan 003: The facade Server passes handler_allocator through

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/saba.odin src/core/connection.odin`
> On a mismatch with the excerpts, STOP.

## Status

- **Priority**: P1
- **Effort**: S
- **Risk**: LOW
- **Depends on**: none
- **Category**: bug
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:sonnet` — one struct field copied through an existing literal
- **Fallback executor**: `codex`

## Why this matters

`core.Server.handler_allocator` is how an application gives handlers the process heap so a cache or session survives the request. The README tells operators to set it. The public `Server` in `src/saba.odin` has no such field, and `serve` builds the core config by hand and never sets it. Facade users always get the request heap. The zero value must stay the request heap.

## Current state

`src/core/connection.odin` around 250:

```odin
// The allocator application code runs with (context.allocator) while it
// serves a request: the handler and the callbacks of its response. Zero
// selects the request's heap, which frees whatever the request left when
// it ends (Request_Heap). Name the process heap here to keep what handlers
// allocate until they free it themselves.
handler_allocator:   mem.Allocator,
```

`src/saba.odin` `Server` starts around line 341. It has `runtime_allocator` and does not have `handler_allocator`. `serve` around 400 builds `application.serve`'s `server = { ... }` literal field by field and omits `handler_allocator`.

`src/core/response.odin` around 777 uses the field only when its procedure is non-nil:

```odin
if task.runtime != nil && task.runtime.config.handler_allocator.procedure != nil {
    return task.runtime.config.handler_allocator
}
```

Copy that zero-means-default behavior. Do not invent a new default.

`tests/integration/core/request_memory_test.odin` already has `handler_allocator_can_be_the_process_heap` against `core.Server`. Do not duplicate that test. A test of the facade struct cannot run today: `src/saba.odin` imports `s3`, which imports aws v0.6.0, and that package does not typecheck (`parse_error.kind`). Do not patch aws or the lock.

Conventions: tabs, field comment style of the `workers` field already on the facade `Server`. Commit style: `fix(server): the facade passes handler_allocator to the core server`.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Core still builds | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/core -- -define:ODIN_TEST_THREADS=1` | exit 0 |

If that compiler path is missing, STOP.

## Scope

**In scope**

- `src/saba.odin` only: the `Server` struct and the composite literal inside `serve`

**Out of scope**

- `src/core/connection.odin`, `src/core/response.odin`, `.krs/packages.json`, aws, surf
- Do not add a `tests/unit/saba` test. It cannot compile until aws does.

## Git workflow

- Branch: `advisor/003-facade-handler-allocator`
- One commit, message above
- Do not push

## Steps

### Step 1: Add the field and copy it

On the facade `Server`, next to `runtime_allocator`, add:

```odin
// Zero selects the request heap. Name the process heap so memory handlers
// allocate with context.allocator lives until they free it. See
// core.Server.handler_allocator.
handler_allocator: mem.Allocator,
```

In the `server = { ... }` literal passed to `application.serve`, add `handler_allocator = config.handler_allocator` beside `runtime_allocator = config.runtime_allocator`.

**Verify**: `rg "handler_allocator" src/saba.odin` prints the struct field and the literal assignment. `task test -- unit/core` exits 0.

## Test plan

No new test. The core behavior is already covered by `handler_allocator_can_be_the_process_heap`. This plan only forwards the field. A facade compile is blocked by aws; that is not a failure of this change.

## Done criteria

- [ ] `src/saba.odin` `Server` has `handler_allocator`
- [ ] `serve`'s core literal sets `handler_allocator = config.handler_allocator`
- [ ] `task test -- unit/core` exits 0
- [ ] No file outside `src/saba.odin` and `plans/README.md` is modified
- [ ] `plans/README.md` row updated

## STOP conditions

- `application.serve`'s config has no `server.handler_allocator` field to assign (the core struct drifted).
- You are tempted to edit `.krs/packages.json` or aws so the facade tests compile.

## Maintenance notes

Every new `core.Server` field that operators set must be added to this hand-written literal. Reviewers should check the zero value is still "request heap".
