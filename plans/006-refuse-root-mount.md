# Plan 006: A mount rooted at / is a configuration error

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/assets/path.odin src/modules/path.odin src/pages/path.odin tests/unit/assets tests/unit/modules tests/unit/pages`
> On a mismatch, STOP.

## Status

- **Priority**: P1
- **Effort**: S
- **Risk**: LOW
- **Depends on**: none
- **Category**: security
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:opus` — the path jail is the boundary; the same edit must land in three copies
- **Fallback executor**: `codex`

## Why this matters

Each mount checks containment with `has_prefix(resolved, trim_right(root, "/") + "/")`. `trim_right("/", "/")` is empty, so the prefix is `/` and every absolute path matches. A mount whose canonical directory is `/`, or a symlink to `/`, can serve any regular file the process can read, subject only to `module_relative_ok`. Production preload may still hit its file caps. Per-request module reads and `serve_file_stream` will not.

## Current state

The same function is copied in:

- `src/assets/path.odin`
- `src/modules/path.odin`
- `src/pages/path.odin`

`module_file` around line 26:

```odin
if !strings.has_prefix(resolved, fmt.tprintf("%s/", strings.trim_right(root, "/"))) {
    return "", false, false
}
```

`root_directory` returns `filepath.abs` of a directory. Callers pass that absolute path as `root`.

Do not merge the three files in this plan. Edit all three. Tabs. No odinfmt.

Existing tests for FIFO, symlink, and `..` live under `tests/unit/assets`, `tests/unit/modules`, and `tests/unit/pages`. Extend those. Do not weaken them.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Path suites | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/assets unit/modules unit/pages -- -define:ODIN_TEST_THREADS=1` | exit 0, `N of N suites passed` |

If the compiler path is missing, STOP.

## Scope

**In scope**

- The three `path.odin` files
- One test file in each of `tests/unit/assets`, `tests/unit/modules`, `tests/unit/pages` (extend an existing `*_test.odin` that already calls `module_file` or `root_directory`)

**Out of scope**

- Deduplicating the three copies
- `O_NOFOLLOW` / `openat` (that is plan 011)
- Changing `module_relative_ok`

## Git workflow

- Branch: `advisor/006-refuse-root-mount`
- Commit: `fix(assets): a mount rooted at / is refused`
- Do not push

## Steps

### Step 1: Refuse a root of /

In each `root_directory`, after `filepath.abs` succeeds, if the result is `/` or `strings.trim_right(result, "/")` is empty, return `"", .Invalid_Dir` (the error this function already returns when the path is not a directory).

In each `module_file`, if `strings.trim_right(root, "/")` is empty, return `"", false, false` before the prefix check. That covers a caller that did not go through `root_directory`.

**Verify**: `rg "trim_right\\(root" src/assets/path.odin src/modules/path.odin src/pages/path.odin` still shows the prefix check, and each file has the empty-root refusal.

### Step 2: Tests

In each package's existing path test, add:

- `root_directory` of `/` returns an error, when the process can stat `/`. If the sandbox cannot stat `/`, skip that one case with the file's existing skip style, and still test `module_file("/", "etc/passwd", allocator)` returns `allowed == false`.
- A normal directory root still allows a relative file inside it and rejects `../`.

**Verify**: the three unit suites exit 0.

## Test plan

Three copies of the same two cases, in the test files that already import the path helpers. Do not add a shared test package.

## Done criteria

- [ ] All three `path.odin` files refuse an empty trimmed root
- [ ] `task test -- unit/assets unit/modules unit/pages` exits 0
- [ ] Existing symlink and `..` tests still pass
- [ ] `plans/README.md` row updated

## STOP conditions

- The three `module_file` bodies have diverged so the same edit does not apply. STOP and report the diff. Do not invent a fourth policy.
- Refusing `/` breaks a test that intentionally mounts `/`. Change the test only if it was asserting the hole. If it was a supported configuration, STOP and report.

## Maintenance notes

Plan 011 will open files from this root. It should call `root_directory` and inherit this refusal. A later deduplication of the three files must keep the `/` check.
