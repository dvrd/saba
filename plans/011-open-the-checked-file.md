# Plan 011: A served file is the inode that was checked

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 9628c5e..HEAD -- src/assets/assets.odin src/assets/read.odin src/assets/path.odin src/modules/modules.odin tests/unit/assets`
> The worktree is `advisor/011-open-the-checked-file` and already contains plan 006 at `9628c5e`. An empty diff is the expected start. On any other mismatch, STOP.

## Status

- **Priority**: P2
- **Effort**: M
- **Risk**: MED
- **Depends on**: plans/006-refuse-root-mount.md
- **Category**: security
- **Planned at**: commit `9628c5e` (plan 006 on `6eaa651`), amended 2026-12-02 after `F_GETPATH` was confirmed missing from `core:sys/posix`
- **Executor**: `claude:opus` — openat and the path of an fd are easy to get wrong and the jail depends on them
- **Fallback executor**: `codex`

## Why this matters

`module_file` checks the path with `lstat` and `filepath.abs`, then `serve_file_stream` and `read_limited` open that string. A directory entry replaced between the check and the open is what gets read. `serve_file_stream` uses a blocking `os.open`, so a FIFO planted in that window stalls a worker. Symlinks that `module_file` allows today, because they resolve inside the root, must keep working.

## Current state

`src/assets/assets.odin` `serve_file_stream` around 405 calls `module_file`, then `os.open(path)` with no extra flags, then `os.fstat` and requires a regular file.

`src/assets/read.odin` `read_limited` opens with `{.Read, .Non_Blocking}` and rejects a non-regular `fstat`. Module bodies go through `read_limited` (`src/modules/modules.odin` around line 83).

`root_directory` and `module_file` live in `src/assets/path.odin`. Plan 006 makes a root of `/` fail. Call `root_directory` so that refusal applies. Do not copy a new prefix check.

Darwin can name an fd with `fcntl(F_GETPATH)`. Linux can `readlink` `/proc/self/fd/N`. This project runs on macOS in development and the code already uses `core:sys/posix`.

`core:sys/posix` does not declare `F_GETPATH`. On this compiler, `FCNTL_Cmd` in `core/sys/posix/fcntl.odin` stops at `F_SETOWN`. Darwin's `<sys/fcntl.h>` defines `F_GETPATH` as 50 (`return the full path of the fd`). The compiler's own `core/os/file_posix_darwin.odin` uses a file-local `F_GETPATH :: 50` and `posix.fcntl(fd, posix.FCNTL_Cmd(F_GETPATH), &buf)`. Copy that. Do not add a C file. Do not pick any other command number. `os.fstat` copies the name passed to `open`; it is not the fd path.

In-root symlinks are allowed after `realpath`. `O_NOFOLLOW` on the last component would reject them. Do not use `O_NOFOLLOW` on a path `module_file` has already resolved. Do open with `O_NONBLOCK` so a FIFO cannot block, then require `fstat` to say regular file, then require the fd's path to stay under the root.

Tabs. No whole-file odinfmt.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Assets | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/assets unit/modules -- -define:ODIN_TEST_THREADS=1` | exit 0 |

If the compiler path is missing, STOP.

## Scope

**In scope**

- `src/assets/read.odin` `read_limited`
- `src/assets/assets.odin` `serve_file_stream`'s open
- `src/assets/path.odin` only to add a helper those two call, if one procedure is cleaner than two copies
- Tests in `tests/unit/assets` (and `tests/unit/modules` if module reads do not go through `read_limited`)

**Out of scope**

- `src/modules/path.odin` and `src/pages/path.odin` except if they call `os.open` on a `module_file` result. If they do, include those opens. If they only call into `read_limited`, leave them.
- Rewriting `module_file`
- The three-copy dedup

## Git workflow

- Branch: `advisor/011-open-the-checked-file`
- Commit: `fix(assets): open the file that containment already checked`
- Do not push

## Steps

### Step 1: Open non-blocking and check the fd path

Add one procedure in `src/assets/path.odin`, for example `open_contained(root, path) -> (os.Handle, bool)`, that:

1. Opens `path` read-only and non-blocking.
2. `fstat`s it and returns not-allowed unless it is a regular file.
3. Reads the fd's path. On Darwin, declare `F_GETPATH :: 50` in this file and call `posix.fcntl(fd, posix.FCNTL_Cmd(F_GETPATH), &buf)` into a `[posix.PATH_MAX]byte`, the same way `core/os/file_posix_darwin.odin` does. On Linux, `readlink` of `/proc/self/fd/<n>`. If the platform is neither, STOP and report. Do not pretend the string `path` is enough. Do not add a C file.
4. Accepts the fd only when that path has the same prefix `module_file` requires (`root` trimmed of trailing slashes, plus `/`). A root that plan 006 refuses never reaches here if callers use `root_directory` first. Still reject an empty trimmed root.
5. Closes the fd and returns not-allowed on any failure.

Use it from `read_limited` and from `serve_file_stream` instead of `os.open`. `read_limited` may then `read` the handle it got. Do not open twice.

**Verify**: `task test -- unit/assets unit/modules` exits 0.

### Step 2: Tests

Extend the asset path tests:

- A regular file inside the root is read.
- A symlink inside the root to a regular file inside the root is read.
- A symlink to a file outside the root is not read. The existing symlink test may already cover this; do not delete it.
- If the test can replace a directory entry after `module_file` returns, do that and expect the outside file not to be served. If the race cannot be made deterministic, do not add a flaky test. The fd-path check is the assertion you can make by opening a symlink that changes... skip the racy case and cover the symlink cases only.

**Verify**: the same suites exit 0.

## Test plan

Pattern: the existing FIFO and symlink tests in `tests/unit/assets`. Do not start a real server.

## Done criteria

- [ ] `serve_file_stream` and `read_limited` do not call `os.open` on the path string
- [ ] Opens are non-blocking
- [ ] An outside symlink is rejected
- [ ] An inside symlink to a regular file still works
- [ ] The unit suites exit 0
- [ ] `plans/README.md` row updated

## STOP conditions

- Plan 006 is not in the tree and `root_directory` still accepts `/`. Land 006 first or STOP. This branch starts at `9628c5e`, which is that plan.
- You need a command number other than 50, or `posix.fcntl` rejects `posix.FCNTL_Cmd(50)`. STOP and report the compiler error. Do not add a C file. Do not invent a second constant.
- The fd path check rejects every in-root symlink on Darwin because `F_GETPATH` returns a path `module_file` would have allowed. Fix the prefix compare. If you cannot see why, STOP.

## Maintenance notes

Page and module copies of `module_file` must use this opener if they grow their own `os.open`. Reviewers should check a FIFO returns an error instead of blocking: `O_NONBLOCK` plus `S_ISREG`.
