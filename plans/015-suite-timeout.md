# Plan 015: The suite cap outlives the test's own timeout

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- tests/run.odin tests/e2e/keep_alive/keep_alive_test.odin tests/e2e/drain/drain_test.odin tests/e2e/offload/offload_test.odin tests/unit/core/stream_test.odin`
> On a mismatch, STOP.

## Status

- **Priority**: P2
- **Effort**: S
- **Risk**: LOW
- **Depends on**: none
- **Category**: tests
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:sonnet` — one deadline constant and three assertions whose expected outcome is already the surrounding checks
- **Fallback executor**: `codex`

## Why this matters

`run_suite` SIGKILLs a child after 5 minutes and returns 124. Several tests call `testing.set_fail_timeout` with 10 minutes, so a slow assertion dies as a runner timeout and Odin never prints the failure. The same files also fail a correct run when a wall clock exceeds a fraction of a second. This plan makes the runner wait longer than the longest test timeout, and it stops those tests from treating a sub-second elapsed time as the protocol result.

## Current state

`tests/run.odin` `run_suite`, about line 447:

```odin
deadline := time.tick_add(time.tick_now(), 5 * time.Minute)
```

On expiry it SIGKILLs the process group and returns 124.

`testing.set_fail_timeout(t, 10 * time.Minute)` is the longest value in `tests/`. It is used by the e2e keep-alive, streaming, ui_store receipt, resources, and offload suites, by `tests/integration/core/stream_wait_stress_test.odin`, and by other e2e suites. Browser engine timeouts are 60 and 90 seconds. No `set_fail_timeout` in the tree is longer than 10 minutes. Re-grep before editing. If you find a longer one, the cap is that duration plus 2 minutes.

Wall-clock assertions this plan changes:

- `tests/e2e/keep_alive/keep_alive_test.odin` `idle_inherits_budget`, about line 393: `elapsed > 40 * time.Millisecond && elapsed < 600 * time.Millisecond`. The idle budget under test is 100 ms. The lower bound shows the socket did not close immediately. The 600 ms ceiling is the flake.
- The same file, `drain_wakes_idle`, about line 492: `elapsed < 200 * time.Millisecond` after `expect_closed`.
- `tests/e2e/drain/drain_test.odin`, about line 153: `elapsed >= 150 * time.Millisecond && elapsed < 900 * time.Millisecond`. The lower bound shows a second drain did not cut the first deadline short.
- `tests/e2e/offload/offload_test.odin`, about line 55: `time.tick_since(began) < 500 * time.Millisecond` around `cheap()`, which already checks the route's response.

Do not edit `tests/unit/core/stream_test.odin` around lines 283–296. That test arms a real 50 ms timer and fails only when the wake is 10 seconds late.

A longer runner cap only delays a hang. It does not make a stuck suite pass.

The keep-alive e2e program `tests/fixtures/apps/keep_alive` imports the facade. `aws` v0.6.0 in `.krs/packages.json` does not typecheck (`parse_error.kind`). Do not edit the lock, aws, or surf. A failure that is only that aws error is pre-existing.

Tabs. No whole-file `odinfmt`. Compiler: `/Users/kakurega/dev/oss/Odin/odin`. If it is missing, STOP.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Runner still works | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/websocket -- -define:ODIN_TEST_THREADS=1` | exit 0 |
| Cap | `rg "12 \\* time.Minute" tests/run.odin` | one match |
| No new short ceiling | `rg "600 \\* time.Millisecond|200 \\* time.Millisecond|900 \\* time.Millisecond|500 \\* time.Millisecond" tests/e2e/keep_alive/keep_alive_test.odin tests/e2e/drain/drain_test.odin tests/e2e/offload/offload_test.odin` | no matches |

## Scope

**In scope**

- `tests/run.odin` — the suite deadline only
- `tests/e2e/keep_alive/keep_alive_test.odin` — the two elapsed ceilings named above
- `tests/e2e/drain/drain_test.odin` — the 900 ms ceiling named above
- `tests/e2e/offload/offload_test.odin` — the 500 ms ceiling named above

**Out of scope**

- `tests/unit/core/stream_test.odin`
- Raising or lowering any `set_fail_timeout`
- `.krs/packages.json`, aws, surf
- Turning the 5-minute cap into "no cap"

## Git workflow

- Branch: `advisor/015-suite-timeout`
- One commit: `test: the suite cap is longer than the test timeout`
- Do not push.
- Do not mention an AI tool in the commit message. Do not add a Co-Authored-By or Generated-with trailer.

## Steps

### Step 1: Raise the runner cap

In `run_suite`, replace `5 * time.Minute` with `12 * time.Minute`. Add a one-line comment that the cap must stay strictly above every `testing.set_fail_timeout` in `tests/` (10 minutes today) so Odin reports the failure.

Grep `set_fail_timeout` first. If the longest is not 10 minutes, use longest + 2 minutes and say the number in the comment. Do not set the cap equal to the longest timeout.

**Verify**: `rg "12 \\* time.Minute" tests/run.odin` matches, or your longer value matches, and `5 * time.Minute` is gone from `run_suite`.

### Step 2: Drop sub-second ceilings

- `idle_inherits_budget`: keep `elapsed > 40 * time.Millisecond`. Remove the `< 600 * time.Millisecond` conjunct. `expect_closed` stays.
- `drain_wakes_idle`: delete the `elapsed < 200 * time.Millisecond` expectation. Keep `expect_closed` and the event check.
- `drain_test.odin`: keep `elapsed >= 150 * time.Millisecond`. Remove `< 900 * time.Millisecond`.
- `offload_test.odin`: delete the `< 500 * time.Millisecond` expectation. Keep the `cheap()` status checks.

Do not replace any of those with a new bound under one second. The suite cap and `set_fail_timeout` are the hang detectors.

**Verify**: the rg command in the table finds none of those four ceilings. `task test -- unit/websocket` exits 0.

Run `task test -- e2e/drain` and `task test -- e2e/offload` as well. If the only compiler error is `parse_error.kind` inside aws, stop retrying and record that in the commit body is not required — record it in your report. Do not "fix" aws. If the error is in a file you edited, fix that file.

## Test plan

No new test. The runner change is verified by an existing short suite completing under the new cap. The assertion edits are verified by the rg checks. `stream_test.odin` stays as it is.

## Done criteria

- [ ] `run_suite` waits 12 minutes, or longest `set_fail_timeout` plus 2 minutes if that is longer
- [ ] The four sub-second ceilings listed above are gone
- [ ] The 40 ms and 150 ms lower bounds remain
- [ ] `stream_test.odin` is unmodified
- [ ] `task test -- unit/websocket` exits 0
- [ ] No files outside the in-scope list are modified
- [ ] `plans/README.md` status row updated

## STOP conditions

- `run_suite` no longer uses a single deadline around `os.process_wait`.
- A lower bound you were told to keep is the assertion that fails on a correct run. Report it. Do not delete a lower bound to make a suite green.
- The fix seems to require editing `set_fail_timeout` call sites or `stream_test.odin`.

## Maintenance notes

A new `set_fail_timeout` longer than 10 minutes must move this cap with it. The cap is a hang detector, not a performance budget.
