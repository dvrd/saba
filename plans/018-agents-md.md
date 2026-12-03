# Plan 018: AGENTS.md names the toolchain and the decisions that drift

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- AGENTS.md README.md tests/README.md`
> On a mismatch, STOP. If `AGENTS.md` already exists, STOP. Do not merge
> another author's file.

## Status

- **Priority**: P3
- **Effort**: S
- **Risk**: LOW
- **Depends on**: none
- **Category**: dx
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:haiku` — create one file with the text in this plan
- **Fallback executor**: `claude:sonnet`

## Why this matters

The tree has no `AGENTS.md`. The facts a later edit has to get right — which Odin, which test selector, which documents lag — are scattered, and two of them (`--package ui`, the old idle figures) are already wrong in other docs. A short file at the root points at the README instead of copying numbers that drift.

## Current state

There is no `AGENTS.md`, `CLAUDE.md`, or `CONTRIBUTING`.

The README is the operator document. `tests/README.md` is the test document. `task test` copies the checkout, then `krs install --frozen`. Selectors are a kind or a suite path: `unit/core`, `integration/core`, `e2e/ui_store`, `browser`, `javascript`. `tests/run.odin` does not treat `--package ui` as a suite. Flags after `--` go to Odin.

The browser suite is Chromium plus Firefox and WebKit through Playwright (`tests/browser/engines.odin` lines 11–18). Benchmarks stay on Chromium.

Odin sources use tabs. Do not run `odinfmt` across the tree.

`develop` merges to `main` by pull request. Observed subjects look like `fix(core): an idle HTTP/2 connection holds 200 KiB, down from 284`.

`aws` v0.6.0 in `.krs/packages.json` does not typecheck against this lock (`parse_error.kind` on the HTTP error union). Do not tell a later editor to patch aws, surf, or the lock.

Compiler used for this tree when the plan was written: `/Users/kakurega/dev/oss/Odin/odin`, the dvrd fork. Upstream Odin does not build Saba.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| File exists | `test -f AGENTS.md` | exit 0 |
| No copied idle figures | `rg "74 KiB|196 KiB|25 KiB" AGENTS.md` | no matches |
| Points at the README | `rg "README.md" AGENTS.md` | at least one match |

No test suite.

## Scope

**In scope**

- `AGENTS.md` (create at the repository root)

**Out of scope**

- Editing `README.md`, `docs/system.html`, `docs/SABA_UI_ROADMAP.md`, or `docs/WEBTOOLS_DISTRIBUTION.md`
- Adding `CLAUDE.md`
- Copying protocol limits, idle-byte numbers, or HTTP/3 defaults into `AGENTS.md`

## Git workflow

- Branch: `advisor/018-agents-md`
- One commit: `docs: add AGENTS.md for the toolchain and the settled rules`
- Do not push.
- Do not mention an AI tool in the commit message. Do not add a Co-Authored-By or Generated-with trailer.

## Steps

### Step 1: Write AGENTS.md

Create `AGENTS.md` with exactly this body. Do not add sections.

```markdown
# Agents

Saba is an Odin HTTP/1.1, HTTP/2 and HTTP/3 server and a build-time JSX UI. It builds only with the dvrd Odin fork, not upstream Odin.

## Toolchain

- Compiler: set `ODIN` to the dvrd fork. On this machine that is `/Users/kakurega/dev/oss/Odin/odin` when that binary exists.
- Dependencies: `krs install --frozen` from `.krs/packages.json`. Do not edit that lock unless the operator asked.
- Tests: `ODIN=... task test -- <selector> -- -define:ODIN_TEST_THREADS=1`
- Selectors are kinds or suite paths: `unit/core`, `integration/core`, `e2e/ui_store`, `browser`, `javascript`. There is no `--package ui`.
- `WEBTOOLS_SHARED` or `task test -- --shared PATH` uses an existing collection.
- Browser suite: Chromium, plus Firefox and WebKit through Playwright. `SABA_CHROME`, `SABA_NODE`.
- Do not run `odinfmt` across the tree. Odin sources use tabs.

## Behavior that is decided

- Handlers must not block a worker.
- `context.allocator` in a handler is the request heap unless `handler_allocator` is set on the core server. The facade must pass that field through.
- A final response carries Date unless the handler set one.
- HTTP/3 zero on retry, request-idle, response min-rate, and unproductive frames means the engine default. Negative turns that limit off.
- Upstream refuses non-global-unicast addresses unless the application sets another policy.
- aws v0.6.0 does not typecheck against this lock (`parse_error.kind`). Do not patch aws, surf, or the lock to hide that.
- Operator truth is README.md and tests/README.md. docs/WEBTOOLS_DISTRIBUTION.md and parts of docs/system.html and docs/SABA_UI_ROADMAP.md can lag.

## Git

- Commit subjects look like `fix(core): an idle HTTP/2 connection holds 200 KiB, down from 284`.
- Do not mention an AI tool, and do not add a Co-Authored-By or Generated-with trailer.
- `develop` merges to `main` by pull request.
```

**Verify**: the three commands in the table succeed.

## Test plan

No runtime test. The rg checks are the verification.

## Done criteria

- [ ] `AGENTS.md` exists and matches the body above
- [ ] It contains no idle-byte figures. It does contain the sentence `There is no --package ui`.
- [ ] It links the reader to `README.md` and `tests/README.md`
- [ ] No other file is modified
- [ ] `plans/README.md` status row updated

## STOP conditions

- `AGENTS.md` or `CLAUDE.md` already exists.
- The operator-truth sentence would require copying numbers out of the README. Do not copy them. STOP if the body above no longer matches a fact you can see in `README.md` or `tests/README.md` (for example the test selector list).

## Maintenance notes

When an idle figure or an HTTP/3 default changes, edit the README. Do not edit this file to match. Edit this file when the toolchain or a decided rule changes.
