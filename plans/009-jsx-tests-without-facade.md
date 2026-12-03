# Plan 009: The JSX emission tests compile without the facade

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- tests/unit/saba/jsx_test.odin tests/unit/jsx src/jsx/jsx.odin tests/run.odin`
> On a mismatch, STOP.

## Status

- **Priority**: P2
- **Effort**: S
- **Risk**: LOW
- **Depends on**: none
- **Category**: tests
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:sonnet` — move one test file onto the package it already calls
- **Fallback executor**: `codex`

## Why this matters

`tests/unit/saba/jsx_test.odin` is `package server`. The runner copies it into `src/`, which imports `s3`, which imports aws v0.6.0. That package does not typecheck against this lock, so the JSX emission tests never run. `transform_jsx` is defined in `src/jsx/jsx.odin` (`package saba_jsx`) and re-exported by the facade. The tests can live in `package saba_jsx` and stage into `src/jsx`.

## Current state

`tests/run.odin` `private_target`: a `unit/<name>` suite is copied into `src/<name>` when both directories' first package clause match. `unit/saba` is special-cased into `src/` (`package server`). `unit/jsx` would copy into `src/jsx` when the test package is `saba_jsx`.

`tests/unit/saba/jsx_test.odin` starts:

```odin
package server

import jsx "shared:saba/jsx"
```

The tests call `transform_jsx(...)`, which inside `package server` is the re-export at `src/saba.odin:477`. Inside `package saba_jsx` it is the procedure itself.

Do not edit `.krs/packages.json`. Do not edit aws. Leave every other file in `tests/unit/saba/` where it is. Those suites stay red until aws builds. That is expected.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| JSX tests | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/jsx -- -define:ODIN_TEST_THREADS=1` | exit 0, `1 of 1 suites passed` |

If the compiler path is missing, STOP.

## Scope

**In scope**

- Move `tests/unit/saba/jsx_test.odin` to `tests/unit/jsx/jsx_test.odin`
- Change its package clause and drop the facade import

**Out of scope**

- Other `tests/unit/saba` files
- `src/saba.odin`, `src/jsx/jsx.odin` unless a test calls a symbol that is not visible in `saba_jsx` (then STOP)
- The lock file

## Git workflow

- Branch: `advisor/009-jsx-tests-without-facade`
- Commit: `test(jsx): emission tests build without the facade`
- Use `git mv` so history follows the file
- Do not push

## Steps

### Step 1: Move the file

```sh
mkdir -p tests/unit/jsx
git mv tests/unit/saba/jsx_test.odin tests/unit/jsx/jsx_test.odin
```

Change the first line to `package saba_jsx`. Remove `import jsx "shared:saba/jsx"` if nothing in the file uses the `jsx.` prefix. If a call uses `jsx.transform_jsx`, change it to `transform_jsx`. Keep the other imports the tests use (`core:fmt`, `core:testing`, and so on).

Search the moved file for `server.` and for symbols that exist only on the facade (`load_environment_file`, `Server`, `serve`). If any call is not in `package saba_jsx`, STOP and list it. Do not re-import `shared:saba`.

**Verify**: `task test -- unit/jsx` exits 0. `task test -- unit/saba` may still fail inside aws. Do not try to fix that failure.

## Test plan

No new cases. The existing expectations must pass as `package saba_jsx`.

## Done criteria

- [ ] `tests/unit/jsx/jsx_test.odin` is `package saba_jsx`
- [ ] `tests/unit/saba/jsx_test.odin` is gone
- [ ] `task test -- unit/jsx` exits 0
- [ ] `.krs/packages.json` is unchanged
- [ ] `plans/README.md` row updated

## STOP conditions

- The moved file needs a symbol that is not in `package saba_jsx`.
- `unit/jsx` is staged into the wrong directory (the runner prints a package mismatch or compiles `package server`). Fix the package clause; do not change `private_target` unless the clause is `saba_jsx` and the runner still refuses. If you must change `private_target`, STOP and report first.

## Maintenance notes

New JSX emission tests belong in `tests/unit/jsx`, not `tests/unit/saba`. Plan 010's CI list includes `unit/jsx` and excludes `unit/saba`.
